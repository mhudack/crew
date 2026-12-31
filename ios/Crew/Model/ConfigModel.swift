import CrewKit
import Foundation
import Observation

/// Manages Crew's flat JSON config files (`ios.json` and `config.json`) on iOS,
/// migrates legacy UserDefaults preferences on first launch, syncs both
/// bidirectionally with the Crew Hub, and serves relayed `crewd --config` and
/// Supervisor `config` tool requests live.
@MainActor
@Observable
final class ConfigModel {
    private(set) var desktopConfig: JSON
    private(set) var iosConfig: JSON

    @ObservationIgnored private let store: FlatConfigStore
    @ObservationIgnored weak var sync: SyncModel?
    @ObservationIgnored var onSupervisorConfigChanged: (() -> Void)?

    init(directory: URL? = nil) {
        let dir = directory ?? Self.defaultDirectory()
        store = FlatConfigStore(directory: dir)
        if !store.exists(for: "ios") {
            let migrated = Self.migrateLegacyIOSDefaults()
            store.write(target: "ios", doc: migrated)
        }
        if !store.exists(for: "desktop") {
            store.write(target: "desktop", doc: CrewConfig.defaults(for: "desktop"))
        }
        desktopConfig = store.read(target: "desktop")
        iosConfig = store.read(target: "ios")
    }

    var fontSize: Double {
        get {
            let raw = iosConfig["display"]["fontSize"].number ?? 13
            return min(22, max(8, raw))
        }
        set {
            let clamped = Int(min(22, max(8, newValue.rounded())))
            guard clamped != Int(fontSize) else { return }
            _ = handleRequest(action: "set", target: "ios", key: "display.fontSize", value: .number(Double(clamped)))
        }
    }

    var voiceName: String {
        get {
            if let raw = iosConfig["voice"]["voice"].string, let canonical = CrewConfig.canonicalVoice(raw) {
                return canonical
            }
            return VoiceCatalog.defaultVoice
        }
        set {
            guard newValue != voiceName else { return }
            _ = handleRequest(action: "set", target: "ios", key: "voice.voice", value: .string(newValue))
        }
    }

    /// The computer that keeps the Supervisor's history: its id in the
    /// synced list, or empty for the first one.
    var supervisorPrimary: String {
        get { iosConfig["supervisor"]["primary"].string ?? "" }
        set {
            guard newValue != supervisorPrimary else { return }
            _ = handleRequest(action: "set", target: "ios", key: "supervisor.primary", value: .string(newValue))
            // The computers' windows keep theirs on the same one.
            if !newValue.isEmpty {
                _ = handleRequest(action: "set", target: "desktop", key: "supervisor.primary", value: .string(newValue))
            }
        }
    }

    var supervisorAgent: String {
        get {
            if let raw = iosConfig["supervisor"]["agent"].string,
               let canonical = CrewConfig.canonicalSupervisorAgent(raw) {
                return canonical
            }
            return "claude"
        }
        set {
            guard newValue != supervisorAgent else { return }
            _ = handleRequest(action: "set", target: "ios", key: "supervisor.agent", value: .string(newValue))
            _ = handleRequest(action: "set", target: "desktop", key: "supervisor.agent", value: .string(newValue))
        }
    }

    var supervisorModel: String {
        get { (iosConfig["supervisor"]["model"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean != supervisorModel else { return }
            _ = handleRequest(action: "set", target: "ios", key: "supervisor.model", value: .string(clean))
            _ = handleRequest(action: "set", target: "desktop", key: "supervisor.model", value: .string(clean))
        }
    }

    var voiceLanguage: String {
        get {
            let code = iosConfig["voice"]["language"].string ?? ""
            return CrewConfig.validLanguage(code) ? code : ""
        }
        set {
            guard newValue != voiceLanguage else { return }
            _ = handleRequest(action: "set", target: "ios", key: "voice.language", value: .string(newValue))
        }
    }

    /// Unified handler for relayed `crewd --config` messages and Supervisor `config` tool calls.
    func handleRequest(_ message: JSON) -> JSON {
        handleRequest(
            action: message["action"].string ?? "",
            target: message["target"].string ?? "",
            key: message["key"].string ?? "",
            value: message["value"]
        )
    }

    func handleRequest(action: String, target: String, key: String, value: JSON) -> JSON {
        let outcome = CrewConfig.handleRequest(
            action: action,
            target: target,
            key: key,
            value: value,
            desktop: desktopConfig,
            ios: iosConfig
        )
        if let updatedDesktop = outcome.updatedDesktop {
            desktopConfig = updatedDesktop
            store.write(target: "desktop", doc: updatedDesktop)
            pushTarget("desktop", doc: updatedDesktop)
        }
        if let updatedIos = outcome.updatedIos {
            iosConfig = updatedIos
            store.write(target: "ios", doc: updatedIos)
            pushTarget("ios", doc: updatedIos)
            if key.hasPrefix("supervisor.") {
                onSupervisorConfigChanged?()
            }
        }
        return outcome.response
    }

    /// Applies a config snapshot downloaded from the Hub without bouncing it back.
    func applySynced(_ synced: SyncedConfig) {
        let remoteDesktop = synced.desktop
        let remoteIos = synced.ios
        let desktopEmpty = (remoteDesktop.object ?? [:]).isEmpty
        let iosEmpty = (remoteIos.object ?? [:]).isEmpty

        // Brand-new Hub account with no config stored yet: seed from local flat files once.
        if synced.version == 0 && desktopEmpty && iosEmpty {
            let localDesktop = desktopConfig
            let localIos = iosConfig
            sync?.enqueueConfigMutation { current in
                var map = current.object ?? [:]
                if (map["desktop"]?.object ?? [:]).isEmpty {
                    map["desktop"] = localDesktop
                }
                if (map["ios"]?.object ?? [:]).isEmpty {
                    map["ios"] = localIos
                }
                return .object(map)
            }
            return
        }

        if !desktopEmpty {
            let merged = CrewConfig.mergeDefaults(for: "desktop", remoteDesktop)
            if merged != desktopConfig {
                desktopConfig = merged
                store.write(target: "desktop", doc: merged)
            }
        }
        if !iosEmpty {
            let merged = CrewConfig.mergeDefaults(for: "ios", remoteIos)
            if merged != iosConfig {
                iosConfig = merged
                store.write(target: "ios", doc: merged)
                onSupervisorConfigChanged?()
            }
        }
    }

    private func pushTarget(_ target: String, doc: JSON) {
        sync?.enqueueConfigMutation { current in
            var map = current.object ?? [:]
            map[target] = doc
            return .object(map)
        }
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("crew", isDirectory: true)
    }

    private static func migrateLegacyIOSDefaults() -> JSON {
        var doc = CrewConfig.defaults(for: "ios")
        let defaults = UserDefaults.standard
        if let rawVoice = defaults.string(forKey: "voiceName"),
           case .success(let updated) = CrewConfig.setKey(target: "ios", doc: doc, key: "voice.voice", value: .string(rawVoice)) {
            doc = updated
        }
        if let rawLang = defaults.string(forKey: "voiceLanguage"),
           case .success(let updated) = CrewConfig.setKey(target: "ios", doc: doc, key: "voice.language", value: .string(rawLang)) {
            doc = updated
        }
        if defaults.object(forKey: "fontSize") != nil {
            let size = Int(min(22, max(8, defaults.double(forKey: "fontSize").rounded())))
            if case .success(let updated) = CrewConfig.setKey(target: "ios", doc: doc, key: "display.fontSize", value: .number(Double(size))) {
                doc = updated
            }
        }
        return doc
    }
}
