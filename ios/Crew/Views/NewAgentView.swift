import CrewKit
import SwiftUI

/// Starts an agent in a folder on a computer.
struct NewAgentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lastAgent") private var agentKind = "claude"
    @AppStorage("lastComputer") private var lastComputer = ""
    @State private var computer: String?
    @State private var folder = ""
    @State private var name = ""
    @State private var skipPermissions = false
    @State private var suggestions: [String] = []
    @State private var error: String?
    @State private var creating = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Computer", selection: $computer) {
                        ForEach(model.connectedHosts, id: \.computer.id) { host in
                            Text(host.name).tag(Optional(host.computer.id))
                        }
                    }
                    Picker("Agent", selection: $agentKind) {
                        ForEach(Agent.kinds, id: \.self) { kind in
                            Text(Agent.displayName(kind)).tag(kind)
                        }
                    }
                }
                Section {
                    TextField("~/src/project", text: $folder)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(create)
                    ForEach(suggestions, id: \.self) { path in
                        Button {
                            folder = path
                        } label: {
                            Text(path).font(.callout.monospaced()).foregroundStyle(.primary)
                        }
                    }
                } header: {
                    Text("Folder")
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("Empty is the home folder.")
                    }
                }
                Section {
                    TextField(defaultNamePlaceholder, text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(create)
                } header: {
                    Text("Name")
                } footer: {
                    Text("Optional. Defaults to the folder's name.")
                }
                Section {
                    Toggle("Skip permission prompts", isOn: $skipPermissions)
                } footer: {
                    Text("The agent then acts without asking first.")
                }
            }
            .navigationTitle("New agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", action: create)
                        .disabled(host == nil || creating)
                }
            }
            .onAppear {
                let hosts = model.connectedHosts
                computer = hosts.first { $0.computer.id == lastComputer }?.computer.id ?? hosts.first?.computer.id
            }
            .task(id: "\(computer ?? "")|\(folder)") { await suggest() }
        }
    }

    private var host: HostModel? { computer.flatMap { model.host($0) } }

    private var defaultNamePlaceholder: String {
        var path = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty || path == "~" { return "Optional name" }
        return path.split(separator: "/").last.map(String.init) ?? "Optional name"
    }

    /// Recent folders while the field is empty; then what it could go on to.
    private func suggest() async {
        guard let host else { return }
        if folder.isEmpty {
            suggestions = host.recent.map(host.displayPath)
            return
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let found = await host.complete(folder)
        if !Task.isCancelled { suggestions = Array(found.prefix(8)) }
    }

    private func create() {
        guard let host, !creating else { return }
        creating = true
        error = nil
        Task {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = await host.create(agent: agentKind, directory: folder, name: trimmedName, skipPermissions: skipPermissions)
            creating = false
            switch result {
            case .success(let id):
                lastComputer = host.computer.id
                dismiss()
                model.path.append(.agent(AgentRef(computer: host.computer.id, agent: id)))
            case .failure(let problem):
                error = problem.message
            }
        }
    }
}
