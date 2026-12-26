import CrewKit
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// A computer to reach over ssh.
public struct SSHEndpoint: Equatable, Sendable {
    public var host: String
    public var port: Int
    public var user: String

    public init(host: String, port: Int = 22, user: String) {
        self.host = host
        self.port = port
        self.user = user
    }

    /// Reads `user@host`, `user@host:port` or `user@[v6]:port`.
    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let at = trimmed.lastIndex(of: "@") else { return nil }
        let user = String(trimmed[..<at])
        var rest = String(trimmed[trimmed.index(after: at)...])
        var port = 22
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":") { port = Int(after.dropFirst()) ?? -1 }
            rest = String(rest[rest.index(after: rest.startIndex)..<close])
        } else if let colon = rest.lastIndex(of: ":"), rest.firstIndex(of: ":") == colon {
            port = Int(rest[rest.index(after: colon)...]) ?? -1
            rest = String(rest[..<colon])
        }
        guard !user.isEmpty, !rest.isEmpty, (1...65535).contains(port) else { return nil }
        self.init(host: rest, port: port, user: user)
    }

    public var description: String {
        let host = self.host.contains(":") ? "[\(self.host)]" : self.host
        return port == 22 ? "\(user)@\(host)" : "\(user)@\(host):\(port)"
    }
}

public enum SSHKeys {
    /// A public key as a line of `authorized_keys`.
    public static func authorizedKey(_ key: NIOSSHPublicKey, comment: String = "crew-iphone") -> String {
        String(openSSHPublicKey: key) + " " + comment
    }

    /// A key's fingerprint as OpenSSH shows it: "SHA256:…".
    public static func fingerprint(_ key: NIOSSHPublicKey) -> String {
        fingerprint(openSSH: String(openSSHPublicKey: key))
    }

    public static func fingerprint(openSSH: String) -> String {
        let fields = openSSH.split(separator: " ")
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return "" }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    /// The shell command that authorizes `authorizedKey` on a computer,
    /// restricted to running `crewd --stdio` with a PATH-safe forced command
    /// and safe `~/.ssh` permissions.
    public static func installCommand(for authorizedKey: String) -> String {
        let cmd = #"restrict,command="sh -lc '\''PATH=$HOME/.local/bin:/Applications/Crew.app/Contents/MacOS:$PATH exec crewd --stdio'\''" \#(authorizedKey)"#
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(cmd)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    }

    /// The shell command that authorizes `authorizedKey` on a computer
    /// without command restrictions, with safe `~/.ssh` permissions.
    public static func unrestrictedInstallCommand(for authorizedKey: String) -> String {
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(authorizedKey)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    }
}

/// Runs a command on a computer over ssh, and is its stdin and stdout: by
/// default `crewd --stdio`, as the window runs it.
///
/// One connection per transport: SwiftNIO SSH's client, with one exec
/// channel.
public final class SSHTransport: Transport {
    public enum Failure: Error, CustomStringConvertible {
        case hostKeyChanged(presented: String)
        case refused

        public var description: String {
            switch self {
            case .hostKeyChanged(let presented):
                return "The computer's host key isn't the one it had (\(SSHKeys.fingerprint(openSSH: presented))). If you replaced it, remove the computer and add it again."
            case .refused:
                return "The computer didn't accept this phone's key."
            }
        }
    }

    /// Decides whether to trust the host key a computer presents, as an
    /// `authorized_keys`-style line ("ecdsa-sha2-nistp256 AAAA…").
    public typealias HostKeyCheck = (_ presented: String) -> Bool

    private let endpoint: SSHEndpoint
    private let key: NIOSSHPrivateKey
    private let command: String
    private let checkHostKey: HostKeyCheck
    private let group: EventLoopGroup

    private let lock = NSLock()
    private var channel: Channel?
    private var pending: [[UInt8]] = []
    private var closed = false
    private var onClose: ((String?) -> Void)?
    private var root: Channel?

    /// `group` defaults to NIO's shared one.
    public init(endpoint: SSHEndpoint, key: NIOSSHPrivateKey, command: String = crewdRemoteCommand,
                group: EventLoopGroup? = nil, checkHostKey: @escaping HostKeyCheck) {
        self.endpoint = endpoint
        self.key = key
        self.command = command
        self.checkHostKey = checkHostKey
        self.group = group ?? MultiThreadedEventLoopGroup.singleton
    }

    public func start(onReceive: @escaping ([UInt8]) -> Void, onClose: @escaping (String?) -> Void) {
        lock.lock()
        self.onClose = onClose
        lock.unlock()

        let auth = PublicKeyAuth(user: endpoint.user, key: key)
        auth.onRefused = { [weak self] in self?.finish(SSHTransport.Failure.refused.description) }
        let hostKeys = HostKeyValidator(check: checkHostKey)
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSHHandler(
                            role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: hostKeys)),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil),
                        Keepalive(),
                        Failures(),
                    ])
                }
            }

        let command = self.command
        bootstrap.connect(host: endpoint.host, port: endpoint.port).flatMap { root -> EventLoopFuture<Channel> in
            self.lock.lock()
            self.root = root
            self.lock.unlock()
            root.closeFuture.whenComplete { _ in
                self.finish(Failures.reason(of: root) ?? auth.failure ?? hostKeys.failure)
            }
            let child = root.eventLoop.makePromise(of: Channel.self)
            return root.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                ssh.createChannel(child, channelType: .session) { channel, type in
                    guard type == .session else {
                        return channel.eventLoop.makeFailedFuture(ChannelError.badInterfaceAddressFamily)
                    }
                    let exec = ExecHandler(command: command, onReceive: onReceive) { [weak self] reason in
                        self?.finish(reason)
                    }
                    return channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                        channel.pipeline.addHandler(exec)
                    }
                }
                return child.futureResult
            }
        }.whenComplete { result in
            switch result {
            case .success(let channel):
                self.lock.lock()
                self.channel = channel
                let waiting = self.pending
                self.pending.removeAll()
                let isClosed = self.closed
                self.lock.unlock()
                if isClosed {
                    channel.close(promise: nil)
                    return
                }
                for bytes in waiting { self.write(bytes, to: channel) }
            case .failure(let error):
                self.finish(hostKeys.failure ?? auth.failure ?? SSHTransport.describe(error))
            }
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? Failure { return error.description }
        if let error = error as? NIOConnectionError {
            if let dns = error.dnsAError ?? error.dnsAAAAError { return "Couldn't find the computer: \(dns)" }
            if let first = error.connectionErrors.first { return "Couldn't connect: \(first.error)" }
        }
        if error is ChannelError, case .connectTimeout = error as! ChannelError { return "Connecting took too long." }
        return String(describing: error)
    }

    private func write(_ bytes: [UInt8], to channel: Channel) {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        channel.writeAndFlush(buffer, promise: nil)
    }

    public func send(_ bytes: [UInt8]) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        guard let channel else {
            pending.append(bytes)
            lock.unlock()
            return
        }
        lock.unlock()
        write(bytes, to: channel)
    }

    public func close() {
        lock.lock()
        let root = self.root
        lock.unlock()
        finish(nil, report: false)
        root?.close(promise: nil)
    }

    private func finish(_ reason: String?, report: Bool = true) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let onClose = self.onClose
        self.onClose = nil
        let root = self.root
        lock.unlock()
        root?.close(promise: nil)
        if report { onClose?(reason) }
    }
}

// MARK: Handlers

/// Offers the one key, once.
final class PublicKeyAuth: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    let key: NIOSSHPrivateKey
    private var offered = false
    private(set) var failure: String?
    /// Called when there's nothing left to offer: SwiftNIO SSH would wait.
    var onRefused: (() -> Void)?

    init(user: String, key: NIOSSHPrivateKey) {
        self.user = user
        self.key = key
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !offered, availableMethods.contains(.publicKey) else {
            failure = SSHTransport.Failure.refused.description
            nextChallengePromise.succeed(nil)
            onRefused?()
            return
        }
        offered = true
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate {
    let check: SSHTransport.HostKeyCheck
    private(set) var failure: String?

    init(check: @escaping SSHTransport.HostKeyCheck) { self.check = check }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = String(openSSHPublicKey: hostKey)
        if check(presented) {
            validationCompletePromise.succeed(())
        } else {
            let error = SSHTransport.Failure.hostKeyChanged(presented: presented)
            failure = error.description
            validationCompletePromise.fail(error)
        }
    }
}

/// Sends a keepalive every 10 seconds and closes the socket if no reply comes
/// back within 12 seconds, so dead cellular/Wi-Fi links are noticed quickly.
private final class Keepalive: ChannelInboundHandler {
    typealias InboundIn = Any
    private var task: RepeatedTask?

    func channelActive(context: ChannelHandlerContext) {
        let handler = NIOLoopBound(context, eventLoop: context.eventLoop)
        task = context.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(10), delay: .seconds(10)) { _ in
            let context = handler.value
            context.channel.pipeline.handler(type: NIOSSHHandler.self).whenSuccess { ssh in
                // Cancelling a forward that was never asked for: the
                // server refuses, and any answer, even a refusal, says the
                // connection is alive. (SwiftNIO SSH doesn't let a client
                // send OpenSSH's keepalive@openssh.com.)
                let promise = context.eventLoop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
                ssh.sendTCPForwardingRequest(.cancel(host: "localhost", port: 1), promise: promise)
                let timeout = context.eventLoop.scheduleTask(in: .seconds(12)) { context.close(promise: nil) }
                promise.futureResult.whenComplete { _ in timeout.cancel() }
            }
        }
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        context.fireChannelInactive()
    }
}

/// Keeps the first error, to say why the connection closed.
final class Failures: ChannelInboundHandler {
    typealias InboundIn = Any
    var error: Error?

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if self.error == nil { self.error = error }
        context.close(promise: nil)
    }

    static func reason(of channel: Channel) -> String? {
        guard let handler = try? channel.pipeline.syncOperations.handler(type: Failures.self), let error = handler.error else {
            return nil
        }
        return SSHTransport.describe(error)
    }
}

/// The exec channel: runs the command, passes its stdout on, keeps its
/// stderr to say why it ended.
private final class ExecHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private let onReceive: ([UInt8]) -> Void
    private let onEnd: (String?) -> Void
    private var errors = ""
    private var exitStatus: Int?

    init(command: String, onReceive: @escaping ([UInt8]) -> Void, onEnd: @escaping (String?) -> Void) {
        self.command = command
        self.onReceive = onReceive
        self.onEnd = onEnd
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(exec).whenFailure { _ in context.close(promise: nil) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = message.data else { return }
        switch message.type {
        case .channel:
            if let bytes = buffer.readBytes(length: buffer.readableBytes) { onReceive(bytes) }
        case .stdErr:
            if let text = buffer.readString(length: buffer.readableBytes), errors.count < 8192 { errors += text }
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case ChannelEvent.inputClosed:
            context.close(promise: nil)
        case is ChannelFailureEvent:
            if errors.isEmpty { errors = "The computer wouldn't run crewd." }
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let text = errors.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            onEnd(text)
        } else if let exitStatus, exitStatus != 0 {
            onEnd("crewd stopped, with exit code \(exitStatus).")
        } else {
            onEnd(nil)
        }
        context.fireChannelInactive()
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if errors.isEmpty { errors = SSHTransport.describe(error) }
        context.close(promise: nil)
    }
}

/// Trust on first use: the first host key a computer presents is kept, and
/// from then on only that one is accepted. Safe to check from NIO's threads.
public final class HostKeyPin: @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private let onLearn: (String) -> Void

    /// `onLearn` is called, on some thread, with the key the first time.
    public init(_ key: String?, onLearn: @escaping (String) -> Void) {
        self.key = key
        self.onLearn = onLearn
    }

    public var pinned: String? {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    public func check(_ presented: String) -> Bool {
        lock.lock()
        guard let key else {
            self.key = presented
            lock.unlock()
            onLearn(presented)
            return true
        }
        lock.unlock()
        return key == presented
    }
}
