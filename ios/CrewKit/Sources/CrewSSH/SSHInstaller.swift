import CrewKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Installs (or updates) `crewd` on a remote computer over ssh by piping
/// `crewd-bundle.tar.gz` into `crewd/install.sh`, the same way Crew desktop
/// does (`src/host.cpp`).
public final class SSHCrewdInstaller {
    public enum Step: Equatable, Sendable {
        case sending
        case building
        case installing
    }

    public enum InstallError: Error, Equatable, Sendable, LocalizedError {
        case missingBundle
        case noCompiler(platform: String)
        case restrictedKey
        case timedOut
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .missingBundle:
                return "This build doesn't include a crewd installer bundle."
            case .noCompiler(let platform):
                return "Crew has no ready-made crewd for \(platform), and there's no C++ compiler there to build one. Install gcc or clang there, then try again."
            case .restrictedKey:
                return "This phone's ssh key is restricted to running crewd, so Crew couldn't auto-install crewd. Re-add the key without a forced command, or install crewd there first."
            case .timedOut:
                return "Installing crewd took too long."
            case .failed(let message):
                return message
            }
        }
    }

    /// Shell command run on the remote host: unpacks stdin (`crewd-bundle.tar.gz`)
    /// into a temp dir and execs `crewd/install.sh` (which cleans up on exit).
    public static func remoteCommand(replace: Bool = false) -> String {
        let suffix = replace ? " replace" : ""
        return #"sh -c 'd=$(mktemp -d "${TMPDIR:-/tmp}/crewd.XXXXXX") && cd "$d" && tar xzf - && exec sh crewd/install.sh\#(suffix)'"#
    }

    private let lock = NSLock()
    private var root: Channel?
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        let root = self.root
        lock.unlock()
        root?.close(promise: nil)
    }

    /// Uploads `bundle` (`crewd-bundle.tar.gz`) over ssh and runs `crewd/install.sh`.
    public func install(
        endpoint: SSHEndpoint,
        key: NIOSSHPrivateKey,
        bundle: Data,
        replace: Bool = false,
        timeoutSeconds: Int64 = 180,
        group: EventLoopGroup? = nil,
        checkHostKey: @escaping SSHTransport.HostKeyCheck,
        onProgress: @escaping @Sendable (Step) -> Void,
        completion: @escaping @Sendable (Result<Void, InstallError>) -> Void
    ) {
        guard !bundle.isEmpty else {
            completion(.failure(.missingBundle))
            return
        }

        let finishLock = NSLock()
        var completed = false
        let finish: @Sendable (Result<Void, InstallError>) -> Void = { [weak self] result in
            finishLock.lock()
            guard !completed else {
                finishLock.unlock()
                return
            }
            completed = true
            finishLock.unlock()
            self?.cancel()
            completion(result)
        }

        onProgress(.sending)

        let eventGroup = group ?? MultiThreadedEventLoopGroup.singleton
        let auth = PublicKeyAuth(user: endpoint.user, key: key)
        auth.onRefused = { finish(.failure(.failed(SSHTransport.Failure.refused.description))) }
        let hostKeys = HostKeyValidator(check: checkHostKey)

        let bootstrap = ClientBootstrap(group: eventGroup)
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
                        Failures(),
                    ])
                }
            }

        let command = Self.remoteCommand(replace: replace)
        bootstrap.connect(host: endpoint.host, port: endpoint.port).flatMap { root -> EventLoopFuture<Channel> in
            self.lock.lock()
            let wasCancelled = self.cancelled
            self.root = root
            self.lock.unlock()
            if wasCancelled {
                root.close(promise: nil)
                return root.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
            }

            let timeoutTask = root.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) {
                finish(.failure(.timedOut))
            }
            root.closeFuture.whenComplete { _ in
                timeoutTask.cancel()
                let fallback = Failures.reason(of: root) ?? auth.failure ?? hostKeys.failure
                    ?? "The connection closed while installing crewd."
                finish(.failure(.failed(fallback)))
            }

            let child = root.eventLoop.makePromise(of: Channel.self)
            return root.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                ssh.createChannel(child, channelType: .session) { channel, type in
                    guard type == .session else {
                        return channel.eventLoop.makeFailedFuture(ChannelError.badInterfaceAddressFamily)
                    }
                    let exec = InstallExecHandler(
                        command: command,
                        bundle: bundle,
                        onProgress: onProgress,
                        onComplete: { result in
                            timeoutTask.cancel()
                            finish(result)
                        }
                    )
                    return channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                        channel.pipeline.addHandler(exec)
                    }
                }
                return child.futureResult
            }
        }.whenFailure { error in
            if let reason = hostKeys.failure ?? auth.failure {
                finish(.failure(.failed(reason)))
            } else {
                finish(.failure(.failed(SSHTransport.describe(error))))
            }
        }
    }
}

/// Exec channel handler that runs `crewd/install.sh`, pipes `crewd-bundle.tar.gz`
/// to stdin, closes stdin (SSH EOF), and parses `crew: <step>` stdout lines.
private final class InstallExecHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private let bundle: Data
    private let onProgress: @Sendable (SSHCrewdInstaller.Step) -> Void
    private let onComplete: @Sendable (Result<Void, SSHCrewdInstaller.InstallError>) -> Void

    private var stdoutLineBuffer = ""
    private var sawDone = false
    private var noCompilerPlatform: String?
    private var stderrText = ""
    private var exitStatus: Int?
    private var sentBundle = false

    init(
        command: String,
        bundle: Data,
        onProgress: @escaping @Sendable (SSHCrewdInstaller.Step) -> Void,
        onComplete: @escaping @Sendable (Result<Void, SSHCrewdInstaller.InstallError>) -> Void
    ) {
        self.command = command
        self.bundle = bundle
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        let promise = context.eventLoop.makePromise(of: Void.self)
        context.triggerUserOutboundEvent(exec, promise: promise)
        promise.futureResult.whenComplete { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.sendBundle(context: context)
            case .failure(let error):
                if self.stderrText.isEmpty {
                    self.stderrText = SSHTransport.describe(error)
                }
                context.close(promise: nil)
            }
        }
    }

    private func sendBundle(context: ChannelHandlerContext) {
        guard !sentBundle else { return }
        sentBundle = true
        let chunkSize = 16_384
        var offset = bundle.startIndex
        while offset < bundle.endIndex {
            let end = bundle.index(offset, offsetBy: chunkSize, limitedBy: bundle.endIndex) ?? bundle.endIndex
            let slice = bundle[offset..<end]
            var buf = context.channel.allocator.buffer(capacity: slice.count)
            buf.writeBytes(slice)
            context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: nil)
            offset = end
        }
        context.flush()
        context.close(mode: .output, promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = message.data else { return }
        switch message.type {
        case .channel:
            if let chunk = buffer.readString(length: buffer.readableBytes) {
                stdoutLineBuffer += chunk
                consumeStdoutLines()
            }
        case .stdErr:
            if let chunk = buffer.readString(length: buffer.readableBytes), stderrText.count < 8192 {
                stderrText += chunk
            }
        default:
            break
        }
    }

    private func consumeStdoutLines() {
        while let newline = stdoutLineBuffer.firstIndex(of: "\n") {
            let line = stdoutLineBuffer[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)
            stdoutLineBuffer.removeSubrange(...newline)
            processLine(line)
        }
    }

    private func processLine(_ line: String) {
        if line == "crew: building" {
            onProgress(.building)
        } else if line == "crew: installing" {
            onProgress(.installing)
        } else if line == "crew: done" {
            sawDone = true
        } else if line.hasPrefix("crew: no-compiler ") {
            noCompilerPlatform = String(line.dropFirst("crew: no-compiler ".count)).trimmingCharacters(in: .whitespaces)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case ChannelEvent.inputClosed:
            context.close(promise: nil)
        case is ChannelFailureEvent:
            if stderrText.isEmpty { stderrText = "The computer refused to run the crewd installer." }
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !stdoutLineBuffer.isEmpty {
            processLine(stdoutLineBuffer.trimmingCharacters(in: .whitespacesAndNewlines))
            stdoutLineBuffer.removeAll()
        }
        if exitStatus == 0 && sawDone {
            onComplete(.success(()))
        } else if let platform = noCompilerPlatform {
            onComplete(.failure(.noCompiler(platform: platform)))
        } else if crewdIsMissing(stderrText) {
            onComplete(.failure(.restrictedKey))
        } else {
            let lines = stderrText
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let detail = lines.last ?? (exitStatus.map { "Installer exited with code \($0)." } ?? "Couldn't install crewd.")
            onComplete(.failure(.failed(detail)))
        }
        context.fireChannelInactive()
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if stderrText.isEmpty { stderrText = SSHTransport.describe(error) }
        context.close(promise: nil)
    }
}
