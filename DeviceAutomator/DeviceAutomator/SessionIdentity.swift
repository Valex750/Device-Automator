import Darwin
import Foundation

/// Unique Title Case identifiers for Xcode DeviceInteraction.
/// Xcode refuses to reuse a name that is live or in a short "recently used" cooldown.
enum SessionIdentity {
    static let cooldown: TimeInterval = 45

    static func mint(excluding used: Set<String> = [], now: Date = Date()) -> String {
        var blocked = used
        blocked.formUnion(CooldownStore.active(now: now))
        blocked.insert("default")
        blocked.insert("Device Automator")
        for _ in 0..<32 {
            let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).uppercased()
            let identifier = "Device Automator \(token)"
            if !blocked.contains(identifier) {
                return identifier
            }
        }
        return "Device Automator \(UUID().uuidString)"
    }

    static func remember(_ identifier: String, now: Date = Date()) {
        CooldownStore.remember(identifier, until: now.addingTimeInterval(cooldown))
    }
}

enum SessionFailureKind: Equatable {
    case identifierInUse
    case sessionNotFound
    case missingKey
    case statefulAction
    /// Xcode will not drive the device at all (version, form factor, platform).
    case deviceRejected
    /// The live session drives another device, or someone repointed it.
    case deviceMismatch
    /// The Xcode behind mcpbridge is gone, so the session is too. Nothing was sent.
    case bridgeLost
    /// Xcode stopped answering after the request went out. It may have been carried out.
    case interrupted
    case other
}

enum SessionFailure {
    static func classify(_ text: String) -> SessionFailureKind {
        let lowered = text.lowercased()
        if lowered.contains("cannot select specified device")
            || lowered.contains("not supported for device interaction")
            || lowered.contains("none of the available devices are supported")
            || lowered.contains("no devices are eligible") {
            return .deviceRejected
        }
        if lowered.contains("currently in use") || lowered.contains("recently used") {
            return .identifierInUse
        }
        if lowered.contains("match the requested session") {
            return .deviceMismatch
        }
        if lowered.contains("is no longer reachable") || lowered.contains("xcode mcp is not connected") {
            return .bridgeLost
        }
        if lowered.contains("xcode mcp timed out")
            || lowered.contains("xcode mcp closed the connection")
            || lowered.contains("xcode mcp read failed") {
            return .interrupted
        }
        if lowered.contains("session not found")
            || lowered.contains("session with that key")
            || lowered.contains("already been closed")
            || lowered.contains("identifier is wrong") {
            return .sessionNotFound
        }
        if lowered.contains("idestatefulactionerror") || lowered.contains("stateful action") {
            return .statefulAction
        }
        if lowered.contains("returned no session key") || lowered.contains("no session key") {
            return .missingKey
        }
        return .other
    }

    static func isRecoverableStartFailure(_ text: String) -> Bool {
        switch classify(text) {
        case .identifierInUse, .sessionNotFound, .missingKey, .statefulAction, .deviceMismatch:
            return true
        case .deviceRejected, .bridgeLost, .interrupted, .other:
            return false
        }
    }

    enum Recovery: Equatable {
        /// Not a session problem: report the error.
        case none
        /// Start a new session and send the same command again.
        case resend
        /// Start a new session, but only look at the screen: the gesture may have landed.
        case observeOnly
    }

    /// A gesture is sent again only when the error proves Xcode never carried it out.
    /// An empty command (observe) changes nothing, so repeating it is always safe.
    static func recovery(for kind: SessionFailureKind, command: String) -> Recovery {
        switch kind {
        case .sessionNotFound, .deviceMismatch, .bridgeLost:
            return .resend
        case .identifierInUse, .statefulAction, .interrupted:
            return command.isEmpty ? .resend : .observeOnly
        case .missingKey, .deviceRejected, .other:
            return .none
        }
    }

    /// Why an install could not use the live session, when that session is finished.
    /// nil for any other failure: the session may still be fine, and the caller reports the error.
    static func installFallbackNote(for kind: SessionFailureKind) -> String? {
        let reason: String
        switch kind {
        case .sessionNotFound: reason = "Session had expired"
        case .deviceMismatch: reason = "Session no longer matched the device"
        case .bridgeLost: reason = "Xcode had quit or restarted"
        case .interrupted: reason = "Xcode stopped answering"
        case .identifierInUse, .missingKey, .statefulAction, .deviceRejected, .other: return nil
        }
        return "\(reason); rebuilt with xcodebuild. The next observe reconnects by itself."
    }

    static let mayHaveLandedNote =
        "Xcode did not confirm this gesture, so it may have landed. It was not sent again; check the screen below before repeating it."
}

enum CooldownStore {
    static func active(now: Date) -> Set<String> {
        let records = load().filter { $0.expiry > now.timeIntervalSince1970 }
        save(records)
        return Set(records.map(\.identifier))
    }

    static func remember(_ identifier: String, until: Date) {
        var records = load().filter { $0.expiry > Date().timeIntervalSince1970 }
        records.removeAll { $0.identifier == identifier }
        records.append(Record(identifier: identifier, expiry: until.timeIntervalSince1970))
        save(records)
    }

    private struct Record: Codable {
        var identifier: String
        var expiry: TimeInterval
    }

    private static func load() -> [Record] {
        guard let url = try? AppSupport.identifierCooldown(),
              let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            return []
        }
        return records
    }

    private static func save(_ records: [Record]) {
        guard let url = try? AppSupport.identifierCooldown() else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

struct PersistedSession: Codable, Equatable {
    var identifier: String
    var key: String
    var workspaceID: String?
    var ownerPID: Int32
    var updatedAt: TimeInterval
    /// The Xcode app that holds the session. Absent in files written before Xcode selection.
    var xcodePath: String?
}

enum PersistedSessionStore {
    static func load() -> PersistedSession? {
        guard let url = try? AppSupport.persistedSession(),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(PersistedSession.self, from: data)
    }

    static func save(_ session: PersistedSession) {
        guard let url = try? AppSupport.persistedSession() else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(session) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clear() {
        guard let url = try? AppSupport.persistedSession() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

enum ProcessLiveness {
    static func isAlive(_ pid: Int32) -> Bool {
        if pid <= 0 { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
