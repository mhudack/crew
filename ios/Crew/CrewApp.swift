import SwiftUI

@main
struct CrewApp: App {
    @UIApplicationDelegateAdaptor(CrewAppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var config: ConfigModel
    @State private var voice: VoiceModel
    @State private var sync: SyncModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = AppModel()
        let config = ConfigModel()
        let sync = SyncModel(app: model)
        model.sync = sync
        model.config = config
        sync.config = config
        config.sync = sync
        config.onSupervisorConfigChanged = { [weak model] in
            model?.scheduleShareSnapshotPublish()
        }
        model.publishShareSnapshotNow()
        model.onConfigRequest = { [weak config] req in
            config?.handleRequest(req) ?? ["ok": false, "error": "config isn't available"]
        }
        _model = State(initialValue: model)
        _config = State(initialValue: config)
        _voice = State(initialValue: VoiceModel(app: model, config: config))
        _sync = State(initialValue: sync)
    }

    private var isViewingActiveVoiceTarget: Bool {
        switch voice.voiceTarget {
        case .supervisor:
            return model.isViewingSupervisor
        case .agent(let ref):
            return model.focusedAgent == ref
        }
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $model.path) {
                AgentsView()
                    .navigationDestination(for: AppRoute.self) { route in
                        switch route {
                        case .supervisor:
                            SupervisorChatView()
                        case .agent(let ref):
                            AgentView(ref: ref)
                        }
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !isViewingActiveVoiceTarget {
                    VoiceBar()
                }
            }
            .sheet(isPresented: $voice.showingSettings) { VoiceSettingsSheet() }
            .environment(model)
            .environment(config)
            .environment(voice)
            .environment(sync)
            .tint(.crewAccent)
            .task {
                PushModel.shared.configure(app: model, sync: sync)
                PushModel.shared.requestPermissionAndRegister()
                sync.becameActive()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS closes the connections soon after the app leaves the
            // screen; the agents keep running in crewd either way. Coming
            // back, connect again and catch up. While the voice supervisor
            // is on, the app keeps running (background audio) and keeps
            // its connections, so it can hear and answer the agents.
            switch phase {
            case .active:
                model.connectAll()
                sync.becameActive()
                PushModel.shared.syncRegistrationIfReady()
            case .background:
                model.publishShareSnapshotNow()
                sync.wentToBackground()
                if !voice.voiceOn { model.disconnectAll() }
            default: break
            }
        }
        .onChange(of: voice.voiceOn) { _, on in
            if !on && scenePhase == .background { model.disconnectAll() }
        }
    }
}
