import Foundation

/// Validation error for a Crew configuration change.
public struct ConfigError: Error, Equatable, Sendable, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Shared flat-file configuration schema, defaults, validation, and dotted-key
/// manipulation for desktop (`config.json`) and iOS (`ios.json`). Matches
/// `crewd/config.cpp`.
public enum CrewConfig {
    public static func validTarget(_ target: String) -> Bool {
        target == "desktop" || target == "ios"
    }

    public static func fileName(for target: String) -> String {
        target == "ios" ? "ios.json" : "config.json"
    }

    public static func defaults(for target: String) -> JSON {
        if target == "ios" {
            return [
                "display": ["fontSize": 13],
                "voice": ["voice": "Puck", "language": ""],
                "supervisor": ["primary": "", "agent": "claude", "model": ""],
                "agents": ["askBeforeMessages": true],
            ]
        }
        return [
            "display": ["fontSize": 14, "scrollSpeed": 1.0, "tabs": "vertical"],
            "voice": ["voice": "Puck", "language": "", "bargeIn": false],
            "updates": ["channel": "stable", "autoCheck": true],
            "supervisor": ["primary": "", "agent": "claude", "model": ""],
            "agents": ["askBeforeMessages": true],
        ]
    }

    public static func mergeDefaults(for target: String, _ raw: JSON) -> JSON {
        mergeObjects(base: defaults(for: target), override: raw.object != nil ? raw : [:])
    }

    private static func mergeObjects(base: JSON, override: JSON) -> JSON {
        guard case .object(let baseMap) = base else { return override.isNull ? base : override }
        guard case .object(let overMap) = override else { return base }
        var out = baseMap
        for (k, ov) in overMap {
            if let bv = baseMap[k], bv.object != nil, ov.object != nil {
                out[k] = mergeObjects(base: bv, override: ov)
            } else {
                out[k] = ov
            }
        }
        return .object(out)
    }

    public static func canonicalVoice(_ raw: String) -> String? {
        let want = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return VoiceCatalog.voices.first { $0.lowercased() == want }
    }

    public static func canonicalSupervisorAgent(_ raw: String) -> String? {
        let want = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["claude", "codex", "agy"].contains(want) ? want : nil
    }

    public static func validLanguage(_ code: String) -> Bool {
        if code.isEmpty { return true }
        let parts = code.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              (2...3).contains(parts[0].count),
              parts[1].count == 2 else { return false }
        return parts[0].allSatisfy { $0 >= "a" && $0 <= "z" }
            && parts[1].allSatisfy { $0 >= "A" && $0 <= "Z" }
    }

    public static func parseCLIValue(_ raw: String) -> JSON {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .string("") }
        if trimmed == "true" { return .bool(true) }
        if trimmed == "false" { return .bool(false) }
        if trimmed == "null" { return .null }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\"") {
            if let parsed = try? JSON.parse(trimmed) { return parsed }
        }
        if let intVal = Int(trimmed) {
            return .number(Double(intVal))
        }
        if let doubleVal = Double(trimmed), doubleVal.isFinite {
            return .number(doubleVal)
        }
        return .string(raw)
    }

    public static func getKey(_ doc: JSON, key dottedKey: String) -> JSON? {
        let parts = dottedKey.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var cur = doc
        for part in parts {
            guard case .object(let map) = cur, let next = map[part] else { return nil }
            cur = next
        }
        return cur
    }

    public static func setKey(target: String, doc: JSON, key dottedKey: String, value: JSON) -> Result<JSON, ConfigError> {
        guard validTarget(target) else {
            return .failure(ConfigError("target must be 'desktop' or 'ios'"))
        }
        let parts = dottedKey.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
            return .failure(ConfigError("invalid config key"))
        }

        let normalized: JSON
        switch dottedKey {
        case "display.fontSize":
            let minSize = target == "ios" ? 8 : 9
            let maxSize = target == "ios" ? 22 : 32
            guard let intVal = parseInt(value), intVal >= minSize, intVal <= maxSize else {
                return .failure(ConfigError("display.fontSize must be an integer between \(minSize) and \(maxSize)"))
            }
            normalized = .number(Double(intVal))
        case "display.scrollSpeed":
            guard let speed = value.number, speed.isFinite, speed >= 0.25, speed <= 5.0 else {
                return .failure(ConfigError("display.scrollSpeed must be a number between 0.25 and 5.0"))
            }
            normalized = .number(speed)
        case "display.tabs":
            guard target == "desktop" else {
                return .failure(ConfigError("display.tabs is only valid for desktop config"))
            }
            let raw = (value.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard raw == "vertical" || raw == "horizontal" else {
                return .failure(ConfigError("display.tabs must be 'vertical' or 'horizontal'"))
            }
            normalized = .string(raw)
        case "updates.channel":
            guard target == "desktop" else {
                return .failure(ConfigError("updates.channel is only valid for desktop config"))
            }
            let raw = (value.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard raw == "stable" || raw == "edge" else {
                return .failure(ConfigError("updates.channel must be 'stable' or 'edge'"))
            }
            normalized = .string(raw)
        case "updates.autoCheck":
            guard target == "desktop" else {
                return .failure(ConfigError("updates.autoCheck is only valid for desktop config"))
            }
            guard let flag = parseBool(value) else {
                return .failure(ConfigError("updates.autoCheck must be true or false"))
            }
            normalized = .bool(flag)
        case "agents.askBeforeMessages":
            guard let flag = parseBool(value) else {
                return .failure(ConfigError("agents.askBeforeMessages must be true or false"))
            }
            normalized = .bool(flag)
        case "voice.voice":
            guard let raw = value.string, let canonical = canonicalVoice(raw) else {
                return .failure(ConfigError("voice.voice must be one of: \(VoiceCatalog.voices.joined(separator: ", "))"))
            }
            normalized = .string(canonical)
        case "voice.language":
            guard let raw = value.string else {
                return .failure(ConfigError("voice.language must be empty (automatic) or a BCP-47 code like en-US or da-DK"))
            }
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validLanguage(code) else {
                return .failure(ConfigError("voice.language must be empty (automatic) or a BCP-47 code like en-US or da-DK"))
            }
            normalized = .string(code)
        case "voice.bargeIn":
            guard let flag = parseBool(value) else {
                return .failure(ConfigError("voice.bargeIn must be true or false"))
            }
            normalized = .bool(flag)
        case "supervisor.agent":
            guard let raw = value.string, let canonical = canonicalSupervisorAgent(raw) else {
                return .failure(ConfigError("supervisor.agent must be 'claude', 'codex', or 'agy'"))
            }
            normalized = .string(canonical)
        case "supervisor.model":
            guard let raw = value.string else {
                return .failure(ConfigError("supervisor.model must be a string"))
            }
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count <= 128 else {
                return .failure(ConfigError("supervisor.model must be at most 128 characters"))
            }
            normalized = .string(cleaned)
        default:
            normalized = value
        }

        let merged = mergeDefaults(for: target, doc)
        return .success(setPath(merged, parts: parts, index: 0, value: normalized))
    }

    /// Unified `get`/`set` handler shared by the `crewd --config` relay and
    /// the Supervisor `config` tool.
    public static func handleRequest(
        action: String,
        target: String,
        key: String,
        value: JSON,
        desktop: JSON,
        ios: JSON
    ) -> (response: JSON, updatedDesktop: JSON?, updatedIos: JSON?) {
        let desktopMerged = mergeDefaults(for: "desktop", desktop)
        let iosMerged = mergeDefaults(for: "ios", ios)

        switch action {
        case "get":
            if target.isEmpty || target == "all" {
                return (["ok": true, "config": ["desktop": desktopMerged, "ios": iosMerged]], nil, nil)
            }
            guard validTarget(target) else {
                return (["ok": false, "error": "target must be 'desktop', 'ios', or 'all'"], nil, nil)
            }
            let doc = target == "ios" ? iosMerged : desktopMerged
            if !key.isEmpty {
                guard let found = getKey(doc, key: key) else {
                    return (["ok": false, "error": .string("no key '\(key)' in \(target) config")], nil, nil)
                }
                return (["ok": true, "value": found], nil, nil)
            }
            return (["ok": true, "config": doc], nil, nil)

        case "set":
            guard validTarget(target) else {
                return (["ok": false, "error": "target must be 'desktop' or 'ios'"], nil, nil)
            }
            guard !key.isEmpty else {
                return (["ok": false, "error": "key is required"], nil, nil)
            }
            let current = target == "ios" ? iosMerged : desktopMerged
            switch setKey(target: target, doc: current, key: key, value: value) {
            case .failure(let err):
                return (["ok": false, "error": .string(err.message)], nil, nil)
            case .success(let updated):
                if target == "ios" {
                    return (["ok": true, "config": updated], nil, updated)
                } else {
                    return (["ok": true, "config": updated], updated, nil)
                }
            }

        default:
            return (["ok": false, "error": .string("unknown config action '\(action)'")], nil, nil)
        }
    }

    private static func parseInt(_ v: JSON) -> Int? {
        switch v {
        case .number(let n) where n.isFinite && Double(Int(n)) == n:
            return Int(n)
        case .string(let s):
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private static func parseBool(_ v: JSON) -> Bool? {
        switch v {
        case .bool(let b): return b
        case .string(let s):
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off": return false
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func setPath(_ node: JSON, parts: [String], index: Int, value: JSON) -> JSON {
        var map = node.object ?? [:]
        let part = parts[index]
        if index + 1 == parts.count {
            map[part] = value
        } else {
            let child = map[part]?.object != nil ? map[part]! : [:]
            map[part] = setPath(child, parts: parts, index: index + 1, value: value)
        }
        return .object(map)
    }
}

/// Flat-file JSON persistence for `config.json` (desktop) and `ios.json` (iOS).
public final class FlatConfigStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func fileURL(for target: String) -> URL {
        directory.appendingPathComponent(CrewConfig.fileName(for: target))
    }

    public func exists(for target: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: target).path)
    }

    public func read(target: String) -> JSON {
        let url = fileURL(for: target)
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSON.parse(data),
              parsed.object != nil else {
            return CrewConfig.defaults(for: target)
        }
        return CrewConfig.mergeDefaults(for: target, parsed)
    }

    @discardableResult
    public func write(target: String, doc: JSON) -> Bool {
        let merged = CrewConfig.mergeDefaults(for: target, doc)
        let url = fileURL(for: target)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var data = try encoder.encode(merged)
            data.append(0x0A)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: CBOR <-> JSON conversion for crewd config relay

public extension CBOR {
    var mapValue: [String: CBOR]? {
        if case .map(let m) = self { return m }
        return nil
    }

    var json: JSON {
        switch self {
        case .int(let n): return .number(Double(n))
        case .double(let d): return .number(d)
        case .bool(let b): return .bool(b)
        case .text(let s): return .string(s)
        case .bytes(let b): return .string(Data(b).base64EncodedString())
        case .array(let a): return .array(a.map(\.json))
        case .map(let m): return .object(m.mapValues(\.json))
        case .null: return .null
        }
    }

    init(json: JSON) {
        switch json {
        case .null: self = .null
        case .bool(let b): self = .bool(b)
        case .number(let d):
            if d.isFinite, let i = Int64(exactly: d) {
                self = .int(i)
            } else {
                self = .double(d)
            }
        case .string(let s): self = .text(s)
        case .array(let a): self = .array(a.map(CBOR.init(json:)))
        case .object(let o): self = .map(o.mapValues(CBOR.init(json:)))
        }
    }
}
