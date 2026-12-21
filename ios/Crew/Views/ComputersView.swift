import CrewKit
import CrewSSH
import SwiftUI
import UserNotifications

/// The computers, and this phone's key.
struct ComputersView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.computers) { computer in
                        NavigationLink {
                            ComputerDetail(id: computer.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(computer.name)
                                Text(computer.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { model.remove(model.computers[index].id) }
                    }
                    .onMove { model.move(from: $0, to: $1) }
                    Button("Add a computer", systemImage: "plus") { adding = true }
                }
                SyncSection()
                PhoneKeySection()
            }
            .navigationTitle("Computers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { EditButton() }
            }
            .sheet(isPresented: $adding) { AddComputerView() }
        }
    }
}

/// Syncs the computer directory with a Crew hub.
struct SyncSection: View {
    @Environment(SyncModel.self) private var sync
    @State private var showingToken = false
    @State private var token = ""
    @State private var sendingTestPush = false
    @State private var testPushStatus: String?

    private var pushStatusLabel: String {
        let push = PushModel.shared
        if push.authorizationStatus == .denied {
            return "Denied in Settings"
        }
        if push.registrationError != nil {
            return "APNs error"
        }
        if sync.pushRegistrationError != nil {
            return "Upload failed"
        }
        if let token = push.deviceTokenHex, !token.isEmpty {
            if sync.pushRegisteredAt != nil {
                return "Registered (\(token.prefix(6))…)"
            }
            return "Token ready, uploading…"
        }
        return "Waiting for APNs"
    }

    var body: some View {
        @Bindable var sync = sync
        Section {
            if sync.isSignedIn {
                LabeledContent("Hub", value: sync.parsedHubURL?.host ?? sync.hubURLText)
                LabeledContent("Account", value: sync.email.isEmpty ? "Bearer token" : sync.email)
                if sync.isSyncing {
                    HStack {
                        Text("Status")
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                } else if let syncedAt = sync.lastSyncedAt {
                    LabeledContent("Last synced", value: syncedAt.formatted(date: .omitted, time: .shortened))
                }
                LabeledContent("Push", value: pushStatusLabel)
                if sync.canUploadExisting {
                    Button("Upload existing computers", systemImage: "icloud.and.arrow.up") {
                        sync.uploadExistingComputers()
                    }
                    .disabled(sync.isSyncing)
                }
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                    Task {
                        PushModel.shared.syncRegistrationIfReady(force: true)
                        await sync.syncNow()
                    }
                }
                .disabled(sync.isSyncing)
                Button {
                    guard !sendingTestPush else { return }
                    sendingTestPush = true
                    testPushStatus = nil
                    Task {
                        testPushStatus = await sync.sendTestPush()
                        sendingTestPush = false
                    }
                } label: {
                    HStack {
                        Label("Send test push", systemImage: "bell.badge")
                        if sendingTestPush {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(sendingTestPush)
                Button("Sign out", role: .destructive) {
                    sync.signOut()
                }
            } else {
                TextField("Hub URL, e.g. https://hub.example.com", text: $sync.hubURLText)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textContentType(.URL)
                Button {
                    sync.signInWithBrowser()
                } label: {
                    HStack {
                        Label("Sign in with browser", systemImage: "safari")
                        if sync.isAuthenticating {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(sync.parsedHubURL == nil || sync.isAuthenticating)

                DisclosureGroup("Use a bearer token", isExpanded: $showingToken) {
                    SecureField("Paste bearer token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(connectWithToken)
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            token = SyncStore.cleanToken(pasted)
                        }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                    Button("Connect with token", action: connectWithToken)
                        .disabled(sync.parsedHubURL == nil || SyncStore.cleanToken(token).isEmpty)
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let error = sync.lastError {
                    Text(error).foregroundStyle(.orange)
                }
                if let apnsError = PushModel.shared.registrationError {
                    Text("APNs: \(apnsError)").foregroundStyle(.orange)
                }
                if let pushUploadError = sync.pushRegistrationError {
                    Text("Push upload: \(pushUploadError)").foregroundStyle(.orange)
                }
                if let testPushStatus {
                    Text(testPushStatus).foregroundStyle(.secondary)
                }
                if sync.canUploadExisting {
                    Text("The hub directory is empty. Upload this phone's computers to share them with your other devices.")
                } else if sync.isSignedIn {
                    Text("Only computer names and SSH addresses are synced. Host keys stay pinned on this phone.")
                } else {
                    Text("Syncs your list of computers across your Mac, Linux windows, and iPhone. Terminal traffic and host keys never go through the hub.")
                }
            }
        }
    }

    private func connectWithToken() {
        let cleaned = SyncStore.cleanToken(token)
        guard sync.parsedHubURL != nil, !cleaned.isEmpty else { return }
        sync.connectWithToken(cleaned)
        token = ""
        showingToken = false
    }
}

/// This phone's public key, to put on each computer.
struct PhoneKeySection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let key = model.key {
                Text(key.authorizedKey)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Button("Copy setup command", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = key.unrestrictedInstallCommand
                }
                ShareLink(item: key.unrestrictedInstallCommand) { Label("Share setup command", systemImage: "square.and.arrow.up") }
                Button("Copy crewd-only restricted command", systemImage: "lock") {
                    UIPasteboard.general.string = key.installCommand
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else {
                Text(model.keyError ?? "There's no key.").foregroundStyle(.red)
            }
        } header: {
            Text("This phone's key")
        } footer: {
            if let key = model.key {
                Text("Run the command on each computer, as the user Crew's agents run as. "
                     + (key.inSecureEnclave
                        ? "The key was made in this phone's Secure Enclave, and never leaves it."
                        : "This device has no Secure Enclave: the key is kept in its keychain."))
            }
        }
    }
}

struct ComputerDetail: View {
    let id: String
    @Environment(AppModel.self) private var model
    @State private var name = ""

    var body: some View {
        if let computer = model.computers.first(where: { $0.id == id }), let host = model.host(id) {
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                        .onSubmit { model.rename(id, to: name) }
                        .onAppear { name = computer.name }
                        .onDisappear { model.rename(id, to: name) }
                }
                Section {
                    LabeledContent("Address", value: computer.address)
                    LabeledContent("Status", value: status(host))
                    if let welcome = host.connection.welcome {
                        LabeledContent("crewd", value: welcome.crewdVersion.isEmpty ? "before 0.3.0" : welcome.crewdVersion)
                        LabeledContent("Hostname", value: welcome.host)
                    }
                }
                Section {
                    Text(computer.hostKeyFingerprint ?? "Not connected yet")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text("Host key")
                } footer: {
                    Text("Kept from the first connection. If the computer's key changes, Crew won't connect: remove the computer and add it again.")
                }
                Section {
                    if host.isInstalling {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(host.installProgress ?? "Installing crewd…")
                                .foregroundStyle(.secondary)
                        }
                    } else if host.canInstallCrewd {
                        Button(host.isIncompatibleCrewd ? "Update crewd on \(computer.name)" : "Install crewd on \(computer.name)") {
                            host.installCrewd()
                        }
                    }
                    Button("Connect again") { host.connect() }
                        .disabled(host.isInstalling)
                }
            }
            .navigationTitle(computer.name)
        }
    }

    private func status(_ host: HostModel) -> String {
        if let progress = host.installProgress { return progress }
        switch host.state {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Not connected"
        default: return host.problem ?? "Not connected"
        }
    }
}

struct AddComputerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name, such as Hetzner", text: $name)
                    TextField("user@host or user@host:port", text: $address)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } footer: {
                    if !address.isEmpty && SSHEndpoint(parsing: address) == nil {
                        Text("Write it as user@host, or user@host:port.").foregroundStyle(.red)
                    } else {
                        Text("Crew connects over ssh and automatically installs crewd on first connect if it isn't there yet.")
                    }
                }
                PhoneKeySection()
            }
            .navigationTitle("Add a computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        _ = model.add(name: name.trimmingCharacters(in: .whitespaces),
                                      address: address.trimmingCharacters(in: .whitespaces))
                        dismiss()
                    }
                    .disabled(SSHEndpoint(parsing: address) == nil || model.key == nil)
                }
            }
        }
    }
}
