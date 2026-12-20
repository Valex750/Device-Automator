import Darwin
import Foundation

/// Apple DeviceInteraction session plus xcodebuild/devicectl fallbacks.
/// Never writes into a target app's source tree.
///
/// One InteractionEngine lives in the Device Automator daemon. MCP stdio
/// processes attach to that daemon instead of each opening their own Xcode session.
final class InteractionEngine {
    private var client: XcodeMCPClient?
    /// The Xcode `client` is bridged to. The live session exists inside that Xcode.
    private var clientInstall: XcodeInstall?
    private(set) var sessionKey: String?
    private var workspaceID: String?
    private var currentIdentifier: String?
    /// The device the live session was started for, as the caller named it.
    private var sessionDevice: String?
    /// What the session last showed, to tell the agent what changed.
    private var lastScreen: ScreenSummary?
    /// Whether the last result returned carried `unreadableOverlay`, so the first readable one after
    /// it says `overlayCleared`. Set only from results that are returned, not from discarded samples.
    private var overlayShown = false

    var hasLiveSession: Bool {
        Self.isLive(
            hasKey: sessionKey != nil,
            bridgeRunning: client?.isConnected == true,
            xcodePID: clientInstall?.runningPID
        )
    }

    /// mcpbridge outlives the Xcode it is pinned to, so a running bridge proves nothing once that
    /// Xcode has quit. A headless Xcode has no known pid; its loss shows up as an error instead.
    static func isLive(hasKey: Bool, bridgeRunning: Bool, xcodePID: Int32?) -> Bool {
        hasKey && bridgeRunning && (xcodePID.map(ProcessLiveness.isAlive) ?? true)
    }

    func endSession(disconnectClient: Bool = false) {
        // Without a live session there is nothing left that could answer an end call.
        if hasLiveSession, let client {
            if let sessionKey {
                _ = try? client.callTool(
                    "DeviceInteractionEndSession",
                    arguments: ["interactionSessionKey": sessionKey],
                    timeout: 30
                )
            }
            if let currentIdentifier, currentIdentifier != sessionKey {
                _ = try? client.callTool(
                    "DeviceInteractionEndSession",
                    arguments: ["interactionSessionKey": currentIdentifier],
                    timeout: 30
                )
            }
        }
        if let currentIdentifier {
            SessionIdentity.remember(currentIdentifier)
        }
        sessionKey = nil
        currentIdentifier = nil
        workspaceID = nil
        sessionDevice = nil
        lastScreen = nil
        PersistedSessionStore.clear()
        if disconnectClient {
            discardClient()
        }
    }

    private func discardClient() {
        client?.disconnect()
        client = nil
    }

    /// Clears a session that failed with `kind`, so the next call starts a fresh one.
    private func dropSession(after kind: SessionFailureKind) {
        // A lost Xcode cannot end its sessions; drop the bridge first so nothing is asked of it.
        if kind == .bridgeLost { discardClient() }
        endSession(disconnectClient: kind == .interrupted)
    }

    /// Ends the live session when it drives a device other than `device`.
    private func endSessionIfForOtherDevice(than device: String) {
        guard hasLiveSession, let current = sessionDevice, current != device else { return }
        if DeviceSummary.sameDevice(current, device, in: (try? DeviceControl.listDevices()) ?? []) {
            sessionDevice = device
            return
        }
        EngineLog.write("session: ending session for '\(current)'; this call drives '\(device)'")
        endSession(disconnectClient: false)
    }

    func resetSession() {
        endSession(disconnectClient: false)
    }

    /// If a previous daemon died while Xcode still held a session, release it
    /// so the next observe can start a *new* identifier immediately.
    func reclaimOrphanedSessionIfNeeded() {
        guard let persisted = PersistedSessionStore.load() else { return }
        if ProcessLiveness.isAlive(persisted.ownerPID), persisted.ownerPID != getpid() {
            return
        }
        EngineLog.write("session: reclaiming orphan '\(persisted.identifier)'")
        SessionIdentity.remember(persisted.identifier)
        // The orphan lives in the Xcode that started it; another Xcode's bridge cannot end it.
        let host = XcodeToolchain.installs().first { $0.appPath == persisted.xcodePath }
            ?? XcodeToolchain.select(forDevice: nil)
        if let client = try? connected(using: host) {
            _ = try? client.callTool(
                "DeviceInteractionEndSession",
                arguments: ["interactionSessionKey": persisted.key],
                timeout: 30
            )
            if persisted.key != persisted.identifier {
                _ = try? client.callTool(
                    "DeviceInteractionEndSession",
                    arguments: ["interactionSessionKey": persisted.identifier],
                    timeout: 30
                )
            }
        }
        PersistedSessionStore.clear()
        sessionKey = nil
        currentIdentifier = nil
        workspaceID = nil
        sessionDevice = nil
    }

    func boot(device: String) throws -> String {
        let result = try ProcessRunner.xcrun(["simctl", "boot", device])
        let combined = (result.stdout + "\n" + result.stderr).lowercased()
        if result.succeeded || combined.contains("already booted") || combined.contains("current state: booted") {
            return "Booted \(device)."
        }
        try result.throwIfFailed(label: "simctl boot")
        return "Booted \(device)."
    }

    func shutdown(device: String) throws -> String {
        let result = try ProcessRunner.xcrun(["simctl", "shutdown", device])
        if result.succeeded || result.stderr.lowercased().contains("already shut down") {
            return "Shut down \(device)."
        }
        try result.throwIfFailed(label: "simctl shutdown")
        return "Shut down \(device)."
    }

    /// Builds, installs and launches, then waits for the app and returns its screen. Opens the one
    /// DeviceInteraction session when none is live; never a second one. Once the app is installed,
    /// nothing that goes wrong with the session or the screen makes the install an error.
    func installAndRun(target: AppTarget, device: String, config: Config) throws -> String {
        endSessionIfForOtherDevice(than: device)
        var note: String?
        if hasLiveSession {
            do {
                let said = try deviceInteractionInstall(target: target, device: device)
                return screenAfterInstall(said, target: target, device: device, pid: nil)
            } catch {
                let kind = SessionFailure.classify(error.localizedDescription)
                if let reason = SessionFailure.installFallbackNote(for: kind) {
                    EngineLog.write("session: install dropped the session (\(kind)): \(error.localizedDescription)")
                    dropSession(after: kind)
                    note = reason
                } else {
                    note = "Apple DeviceInteraction install failed on the existing session (\(error.localizedDescription)). Rebuilt with xcodebuild/devicectl without opening a second session."
                }
            }
        }
        let built = try buildAndInstall(target: target, device: device, config: config)
        // Opening a session can push the app behind SpringBoard, so it comes before the launch.
        var sessionError: Error?
        do { try ensureSession(target: target, device: device) } catch { sessionError = error }
        let pid = try launchApp(bundleId: built.bundleID, device: device)
        let summary = [note, "\(built.summary), launched \(built.bundleID) on \(device)."].compactMap { $0 }.joined(separator: "\n")
        if let sessionError {
            return "\(summary)\n\(Self.noScreenNote(sessionError))"
        }
        return screenAfterInstall(summary, target: target, device: device, pid: pid)
    }

    private static func noScreenNote(_ error: Error) -> String {
        "The app is installed, but its screen could not be read (\(error.localizedDescription)). Call observe."
    }

    private func screenAfterInstall(_ summary: String, target: AppTarget, device: String, pid: Int32?) -> String {
        do {
            return "\(summary)\n\(try waitForApp(target: target, device: device, pid: pid))"
        } catch {
            let kind = SessionFailure.classify(error.localizedDescription)
            EngineLog.write("session: no screen after install (\(kind)): \(error.localizedDescription)")
            if SessionFailure.recovery(for: kind, command: "") != .none { dropSession(after: kind) }
            return "\(summary)\n\(Self.noScreenNote(error))"
        }
    }

    /// Samples the screen until `LaunchWatch` is satisfied. Other agents wait meanwhile, so the
    /// limit is short and a single sample may not take the usual 90 seconds.
    private func waitForApp(target: AppTarget, device: String, pid: Int32?) throws -> String {
        guard let bundleID = target.bundleId else { throw DeviceAutomatorError.missingArgument("bundle_id") }
        var watch = LaunchWatch(bundleID: bundleID, pid: pid)
        var hasRecovered = false
        var samples: [String] = []
        defer { EngineLog.write("launch: \(samples.joined(separator: ", "))") }
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            let reading: ScreenReading
            do {
                let raw = try sendSynthesize(target: target, device: device, command: "", timeout: 30)
                reading = normalize(raw, includeScreenshot: false)
            } catch {
                let kind = SessionFailure.classify(error.localizedDescription)
                guard !hasRecovered, SessionFailure.recovery(for: kind, command: "") != .none else { throw error }
                EngineLog.write("session: recovering after install from \(kind): \(error.localizedDescription)")
                hasRecovered = true
                dropSession(after: kind)
                try ensureSession(target: target, device: device)
                watch.pid = nil
                continue
            }
            let state = reading.fields.first { $0.key == "applicationState" }?.value
            samples.append("\(reading.screen?.frontApp ?? "unreadable") \(state ?? "-")")
            let step = watch.step(
                reading.screen,
                appPID: reading.appPID,
                state: state,
                elapsed: ProcessInfo.processInfo.systemUptime - start,
                isRunning: { DeviceControl.isRunning(pid: $0, device: device) ?? true }
            )
            switch step {
            case .wait:
                Thread.sleep(forTimeInterval: 0.4)
            case .relaunch:
                EngineLog.write("session: \(reading.screen?.frontApp ?? "another app") is in front after install, launching again")
                do {
                    if let pid = try launchApp(bundleId: bundleID, device: device) { watch.pid = pid }
                } catch {
                    EngineLog.write("session: second launch failed: \(error.localizedDescription)")
                }
            case .settled:
                return finish(reading, note: nil, target: target)
            case .crashed:
                return finish(reading, note: "The app quit right after launch and is no longer running, so it probably crashed.", target: target)
            case .timedOut:
                return finish(reading, note: "The screen had not settled after \(Int(LaunchWatch.limit)) s; this is how it looks now.", target: target)
            }
        }
    }

    private func finish(_ reading: ScreenReading, note: String?, target: AppTarget) -> String {
        // A new build starts over, so it is not compared with the screen before it.
        lastScreen = reading.screen
        overlayShown = reading.overlayShown
        let screen = reading.screen?.text(fields: reading.fields, previous: nil, targetBundleID: target.bundleId) ?? reading.result
        return [note, screen].compactMap { $0 }.joined(separator: "\n")
    }

    /// `isObserve` is explicit because `shake` also sends an empty command.
    func synthesize(target: AppTarget, device: String, command: String, isObserve: Bool) throws -> String {
        try ensureSession(target: target, device: device)
        do {
            return try readScreen(target: target, device: device, command: command, isObserve: isObserve)
        } catch {
            let text = error.localizedDescription
            let kind = SessionFailure.classify(text)
            let recovery = SessionFailure.recovery(for: kind, command: command)
            guard recovery != .none else { throw error }
            EngineLog.write("session: recovering from \(kind) (\(recovery)): \(text)")
            dropSession(after: kind)
            guard recovery == .observeOnly else {
                try ensureSession(target: target, device: device)
                return try readScreen(target: target, device: device, command: command, isObserve: isObserve)
            }
            do {
                try ensureSession(target: target, device: device)
                let screen = try readScreen(target: target, device: device, command: "", isObserve: isObserve)
                return "\(SessionFailure.mayHaveLandedNote)\n\(screen)"
            } catch let observeError {
                throw DeviceAutomatorError.commandFailed(
                    "Xcode did not confirm this gesture (\(text)), so it may have landed. It was not sent again, and the screen could not be read: \(observeError.localizedDescription) Call observe before repeating it."
                )
            }
        }
    }

    /// Sends `command` and describes the screen after it. The tree that comes back with a gesture can
    /// be older than its effect, so a gesture that seems to have done nothing, or that left a spinner
    /// or an empty screen, is sampled once more.
    private func readScreen(target: AppTarget, device: String, command: String, isObserve: Bool) throws -> String {
        func sample(_ command: String) throws -> ScreenReading {
            let raw = try sendSynthesize(target: target, device: device, command: command)
            return normalize(raw, includeScreenshot: isObserve)
        }
        var reading = try sample(command)
        if !isObserve, let screen = reading.screen, screen.needsSecondSample(after: lastScreen) {
            Thread.sleep(forTimeInterval: 1.2)
            do {
                let second = try sample("")
                if second.screen != nil { reading = second }
            } catch {
                // The gesture was confirmed, so its own tree is still a valid answer.
                EngineLog.write("session: second sample failed: \(error.localizedDescription)")
            }
        }
        overlayShown = reading.overlayShown
        guard let screen = reading.screen else { return reading.result }
        let previous = lastScreen
        lastScreen = screen
        return screen.text(fields: reading.fields, previous: previous, targetBundleID: target.bundleId)
    }

    /// Rewrites a result against the overlay state of the last returned one. The new state travels
    /// with the reading and is kept only if that reading is returned.
    private func normalize(_ raw: String, includeScreenshot: Bool) -> ScreenReading {
        var shown = overlayShown
        let result = ObserveNormalization.rewrite(raw, includeScreenshot: includeScreenshot, overlayShown: &shown)
        var reading = ScreenReading(result: result)
        reading.overlayShown = shown
        return reading
    }

    /// Simulator only. Posts the Darwin notification the old Simulator "Shake"
    /// menu item used; UIKit turns it into motionBegan/motionEnded(.motionShake).
    func shake(device: String) throws {
        let result = try ProcessRunner.xcrun([
            "simctl", "spawn", device,
            "notifyutil", "-p", "com.apple.UIKit.SimulatorShake",
        ])
        try result.throwIfFailed(label: "simctl spawn notifyutil (shake)")
    }

    func setOrientation(device: String, orientation: String) throws -> String {
        let result = try ProcessRunner.xcrun([
            "devicectl", "device", "orientation", "set",
            "--device", device,
            orientation,
        ])
        if result.succeeded {
            return result.stdout.isEmpty ? "Set orientation to \(orientation)." : result.stdout
        }
        try result.throwIfFailed(label: "devicectl orientation")
        return "Set orientation to \(orientation)."
    }

    func launchInstalled(target: AppTarget, device: String) throws -> String {
        guard let bundleId = target.bundleId else {
            throw DeviceAutomatorError.missingArgument("bundle_id")
        }
        try launchApp(bundleId: bundleId, device: device)
        return "Launched \(bundleId)."
    }

    private func deviceInteractionInstall(target: AppTarget, device: String) throws -> String {
        guard let sessionKey else {
            throw DeviceAutomatorError.commandFailed("No DeviceInteraction session key.")
        }
        let arguments = try appleArguments(target: target, device: device, extra: [
            "interactionSessionKey": sessionKey,
        ])
        let result = try connected().callTool(
            "DeviceInteractionInstallAndRun",
            arguments: arguments,
            timeout: 300
        )
        let text = try MCPResult.flatten(result)
        if let dict = result as? [String: Any], dict["isError"] as? Bool == true {
            throw DeviceAutomatorError.commandFailed(text)
        }
        // Anything else Xcode says is kept: it may be a failure it did not flag as one.
        guard text.contains("Application installed and running") else { return text }
        return "Built, installed and launched \(target.bundleId ?? target.name) on \(device) through the open Xcode session."
    }

    private func sendSynthesize(target: AppTarget, device: String, command: String, timeout: TimeInterval = 90) throws -> String {
        guard let sessionKey else {
            throw DeviceAutomatorError.commandFailed("No DeviceInteraction session key.")
        }
        let arguments = try appleArguments(target: target, device: device, extra: [
            "interactSessionKey": sessionKey,
            "interactionCommand": command,
        ])
        let result = try connected().callTool(
            "DeviceInteractionSynthesize",
            arguments: arguments,
            timeout: timeout
        )
        let text = try MCPResult.flatten(result)
        if let dict = result as? [String: Any], dict["isError"] as? Bool == true {
            throw DeviceAutomatorError.commandFailed(text)
        }
        let kind = SessionFailure.classify(text)
        if kind == .sessionNotFound || kind == .identifierInUse {
            throw DeviceAutomatorError.commandFailed(text)
        }
        return text
    }

    private func ensureSession(target: AppTarget, device: String) throws {
        endSessionIfForOtherDevice(than: device)
        if hasLiveSession { return }
        do {
            try startSession(target: target, device: device)
        } catch {
            // A bridge kept from an earlier session can be pinned to an Xcode that is gone.
            guard SessionFailure.classify(error.localizedDescription) == .bridgeLost else { throw error }
            EngineLog.write("session: start found a lost Xcode, reconnecting: \(error.localizedDescription)")
            discardClient()
            try startSession(target: target, device: device)
        }
    }

    private func startSession(target: AppTarget, device: String) throws {
        let install = XcodeToolchain.select(forDevice: device)
        let client = try connected(using: install)
        if let install {
            EngineLog.write("session: using \(install.summary) at \(install.appPath)\(install.runningPID.map { " pid=\($0)" } ?? " (not open)") for device '\(device)'")
        }
        workspaceID = try resolveWorkspace(client: client, target: target)

        var used = Set<String>()
        var lastError = "Could not start a DeviceInteraction session."
        let delays: [useconds_t] = [0, 400_000, 800_000, 1_500_000, 2_500_000, 4_000_000]
        for (attempt, delay) in delays.enumerated() {
            if delay > 0 {
                EngineLog.write("session: retrying with a new identifier (attempt \(attempt + 1)/\(delays.count))")
                usleep(delay)
            }
            let identifier = SessionIdentity.mint(excluding: used)
            used.insert(identifier)
            do {
                switch try startOnce(client: client, target: target, device: device, identifier: identifier) {
                case .started(let key):
                    sessionKey = key
                    currentIdentifier = identifier
                    sessionDevice = device
                    persist(identifier: identifier, key: key)
                    EngineLog.write("session: ready id='\(identifier)' key='\(key)'")
                    return
                case .rejected(let text):
                    EngineLog.write("session: device '\(device)' rejected by Xcode: \(text)")
                    throw DeviceAutomatorError.commandFailed(Self.deviceRejectedMessage(device: device, install: install, xcodeText: text))
                case .burned(let text):
                    lastError = text
                    bestEffortEnd(client: client, identifier: identifier)
                    EngineLog.write("session: identifier '\(identifier)' burned: \(text)")
                }
            } catch {
                lastError = error.localizedDescription
                if SessionFailure.classify(lastError) == .bridgeLost { throw error }
                bestEffortEnd(client: client, identifier: identifier)
                if !SessionFailure.isRecoverableStartFailure(lastError) {
                    throw error
                }
                EngineLog.write("session: start failed '\(identifier)': \(lastError)")
            }
        }
        throw DeviceAutomatorError.commandFailed(
            "Could not open a DeviceInteraction session after \(delays.count) attempts with new identifiers (Xcode cooldown). Last error: \(lastError)"
        )
    }

    private enum StartResult {
        case started(key: String)
        case burned(String)
        /// Xcode will not drive this device at all. A new identifier cannot change that.
        case rejected(String)
    }

    /// Retrying with new identifiers never fixes this, and "cooldown" would mislead.
    private static func deviceRejectedMessage(device: String, install: XcodeInstall?, xcodeText: String) -> String {
        let osVersion = XcodeToolchain.osVersion(ofDevice: device).map { "iOS \($0)" } ?? "an unknown iOS version"
        let using = install?.summary ?? "the system Xcode"
        let installed = XcodeToolchain.installs().map(\.summary).joined(separator: ", ")
        let said = xcodeText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600)
        return """
        Xcode cannot drive device '\(device)' (\(osVersion)) with \(using). \
        DeviceInteraction runs inside Xcode, so that Xcode has to support the device's iOS version (iOS 27 or later). \
        Open an Xcode whose iOS SDK covers it (installed: \(installed.isEmpty ? "none found" : installed)), \
        or pin one with \(XcodeToolchain.overrideVariable)=/Applications/Xcode.app and restart the MCP server. \
        If `xcrun mcp-server status` shows a headless Xcode server left running by an older Xcode, `xcrun mcp-server stop` ends it. \
        Xcode said: \(said)
        """
    }

    /// One Xcode start per identifier. Never call a second start tool on an id
    /// that may already be live or in cooldown.
    private func startOnce(
        client: XcodeMCPClient,
        target: AppTarget,
        device: String,
        identifier: String
    ) throws -> StartResult {
        _ = target
        SessionIdentity.remember(identifier)
        var startArgs: [String: Any] = [
            "sessionIdentifier": identifier,
        ]
        if let workspaceID {
            startArgs.merge(Self.workspaceArguments(for: workspaceID)) { _, new in new }
        }
        if !device.isEmpty {
            startArgs["deviceIdentifier"] = device
        }

        var workspaceUnavailable = false
        do {
            let workspace = try client.callTool("DeviceInteractionStartWorkspaceSession", arguments: startArgs, timeout: 120)
            if MCPResult.isUnavailable(workspace) {
                workspaceUnavailable = true
            } else {
                return try interpretStart(workspace, identifier: identifier)
            }
        } catch {
            let text = error.localizedDescription
            if SessionFailure.classify(text) == .deviceRejected {
                return .rejected(text)
            }
            if SessionFailure.classify(text) == .bridgeLost { throw error }
            // Any recognized session failure may have created state for this id;
            // only fall back to StartSession when the workspace tool itself failed.
            if SessionFailure.isRecoverableStartFailure(text) {
                return .burned(text)
            }
            workspaceUnavailable = true
            EngineLog.write("session: workspace start threw, trying StartSession: \(text)")
        }

        guard workspaceUnavailable else {
            return .burned("Workspace session start returned no usable key.")
        }

        do {
            let started = try client.callTool("DeviceInteractionStartSession", arguments: startArgs, timeout: 120)
            if MCPResult.isUnavailable(started) {
                return .burned(try MCPResult.flatten(started))
            }
            return try interpretStart(started, identifier: identifier)
        } catch {
            let text = error.localizedDescription
            if SessionFailure.classify(text) == .deviceRejected {
                return .rejected(text)
            }
            if SessionFailure.isRecoverableStartFailure(text) {
                return .burned(text)
            }
            throw error
        }
    }

    private func interpretStart(_ started: Any, identifier: String) throws -> StartResult {
        let text = (try? MCPResult.flatten(started)) ?? String(describing: started)
        if let key = MCPResult.sessionKey(in: started) {
            return .started(key: key)
        }
        switch SessionFailure.classify(text) {
        case .deviceRejected:
            return .rejected(text)
        case .bridgeLost:
            throw DeviceAutomatorError.commandFailed(text)
        case .identifierInUse, .sessionNotFound, .statefulAction, .deviceMismatch:
            return .burned(text)
        case .missingKey, .interrupted, .other:
            // Apple's own skills pass the human-friendly sessionIdentifier as the
            // later interactionSessionKey. Prefer that over leaving an orphan.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .started(key: identifier)
            }
            if SessionFailure.classify(text) == .other, text.count < 400, !text.localizedCaseInsensitiveContains("error") {
                return .started(key: identifier)
            }
            if text.localizedCaseInsensitiveContains("error") || text.localizedCaseInsensitiveContains("failed") {
                return .burned(text)
            }
            return .started(key: identifier)
        }
    }

    private func persist(identifier: String, key: String) {
        PersistedSessionStore.save(
            PersistedSession(
                identifier: identifier,
                key: key,
                workspaceID: workspaceID,
                ownerPID: getpid(),
                updatedAt: Date().timeIntervalSince1970,
                xcodePath: clientInstall?.appPath
            )
        )
    }

    private func bestEffortEnd(client: XcodeMCPClient, identifier: String) {
        _ = try? client.callTool(
            "DeviceInteractionEndSession",
            arguments: ["interactionSessionKey": identifier],
            timeout: 15
        )
        SessionIdentity.remember(identifier)
    }

    /// The client the live session runs through, whichever Xcode it is bridged to.
    private func connected() throws -> XcodeMCPClient {
        if let client, client.isConnected { return client }
        return try openClient(using: clientInstall)
    }

    /// A client bridged to `install`. Switches Xcode, so call it only without a live session:
    /// a session cannot move between Xcodes.
    private func connected(using install: XcodeInstall?) throws -> XcodeMCPClient {
        if let client, client.isConnected, clientInstall == install { return client }
        return try openClient(using: install)
    }

    private func openClient(using install: XcodeInstall?) throws -> XcodeMCPClient {
        client?.disconnect()
        let fresh = XcodeMCPClient()
        try fresh.connect(using: install)
        client = fresh
        clientInstall = install
        return fresh
    }

    private func resolveWorkspace(client: XcodeMCPClient, target: AppTarget) throws -> String {
        if let path = target.projectPath {
            let opened = try? client.callTool(
                "XcodeOpenWorkspace",
                arguments: ["path": path],
                timeout: 60
            )
            Self.logStep("XcodeOpenWorkspace", opened)
            if let opened, !MCPResult.isUnavailable(opened),
               let id = MCPResult.firstString(in: opened, keys: ["workspaceIdentifier", "tabIdentifier", "identifier"]) {
                return id
            }
            var listed = try? client.callTool("XcodeListWorkspaces", timeout: 30)
            Self.logStep("XcodeListWorkspaces", listed)
            if listed == nil || MCPResult.isUnavailable(listed!) {
                listed = try? client.callTool("XcodeListWindows", timeout: 30)
                Self.logStep("XcodeListWindows", listed)
            }
            if let listed, !MCPResult.isUnavailable(listed),
               let id = MCPResult.matchingIdentifier(in: listed, pathHint: path) {
                return id
            }
            return path
        }
        throw DeviceAutomatorError.missingArgument("project_path")
    }

    /// What Xcode answered while the workspace was being found: the first clue when a start fails.
    private static func logStep(_ tool: String, _ result: Any?) {
        let text = result.flatMap { try? MCPResult.flatten($0) } ?? "no result"
        let oneLine = text.replacingOccurrences(of: "\n", with: " | ")
        EngineLog.write("session: \(tool) -> \(oneLine.prefix(400))")
    }

    private func appleArguments(target: AppTarget, device: String, extra: [String: Any]) throws -> [String: Any] {
        var arguments = extra
        if let workspaceID {
            arguments.merge(Self.workspaceArguments(for: workspaceID)) { _, new in new }
        } else if let path = target.projectPath {
            arguments.merge(Self.workspaceArguments(for: path)) { _, new in new }
        }
        _ = device
        return arguments
    }

    /// An open Xcode window is addressed by its tab ("windowtab-…", from XcodeListWindows) alone:
    /// Xcode 27.1's GUI answers IDEStatefulActionError to a start that also names that tab as a
    /// workspace. A headless workspace id or a project path goes in both slots.
    static func workspaceArguments(for id: String) -> [String: Any] {
        if id.hasPrefix("windowtab-") {
            return ["tabIdentifier": id]
        }
        return ["workspaceIdentifier": id, "tabIdentifier": id]
    }

    private func buildAndInstall(target: AppTarget, device: String, config: Config) throws -> (summary: String, bundleID: String) {
        guard let projectPath = target.projectPath, let scheme = target.scheme, let bundleId = target.bundleId else {
            throw DeviceAutomatorError.commandFailed("install_and_run needs project_path, scheme, and bundle_id on the target.")
        }
        let derived = try AppSupport.derivedData(for: target.name)
        try TargetGuard.ensureWriteIsOutsideTargets(destination: derived, config: config)

        var arguments = ["-scheme", scheme, "-destination", "id=\(device)", "-derivedDataPath", derived.path, "-configuration", "Debug", "build"]
        if projectPath.hasSuffix(".xcworkspace") {
            arguments = ["-workspace", projectPath] + arguments
        } else {
            arguments = ["-project", projectPath] + arguments
        }
        let build = try ProcessRunner.run(executable: "/usr/bin/xcodebuild", arguments: arguments)
        try build.throwIfFailed(label: "xcodebuild")

        let app = try Self.findApp(in: derived)
        try TargetGuard.ensureWriteIsOutsideTargets(destination: app, config: config)
        try installApp(app: app, device: device)
        return ("Built \(scheme), installed \(app.lastPathComponent)", bundleId)
    }

    private func installApp(app: URL, device: String) throws {
        let install = try ProcessRunner.xcrun([
            "devicectl", "device", "install", "app",
            "--device", device,
            app.path,
        ])
        if install.succeeded { return }
        let sim = try ProcessRunner.xcrun(["simctl", "install", device, app.path])
        if sim.succeeded { return }
        try install.throwIfFailed(label: "devicectl install app")
    }

    /// Brings the app to the front, starting it if needed. Returns its process id when known.
    @discardableResult
    private func launchApp(bundleId: String, device: String) throws -> Int32? {
        let launch = try ProcessRunner.xcrun([
            "devicectl", "device", "process", "launch",
            "--device", device,
            "--json-output", "-",
            bundleId,
        ])
        if launch.succeeded { return DeviceControl.parseLaunchedPID(launch.stdout) }
        let sim = try ProcessRunner.xcrun(["simctl", "launch", device, bundleId])
        // Prints "<bundle id>: <pid>".
        if sim.succeeded { return Int32(sim.stdout.split(whereSeparator: \.isWhitespace).last ?? "") }
        try launch.throwIfFailed(label: "devicectl process launch")
        return nil
    }

    private static func findApp(in derived: URL) throws -> URL {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: derived, includingPropertiesForKeys: nil) else {
            throw DeviceAutomatorError.commandFailed("Could not search derived data at \(derived.path).")
        }
        var candidates: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            if url.pathExtension == "app", url.path.contains("Build/Products/") {
                candidates.append(url)
            }
        }
        let preferred = candidates.first { $0.path.contains("iphonesimulator") || $0.path.contains("iphoneos") }
        guard let app = preferred ?? candidates.first else {
            throw DeviceAutomatorError.commandFailed("No .app found under \(derived.path) after xcodebuild.")
        }
        return app
    }
}

enum MCPResult {
    static func flatten(_ result: Any) throws -> String {
        if let text = stringifyContent(result) { return text }
        if JSONSerialization.isValidJSONObject(result) {
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            return String(data: data, encoding: .utf8) ?? "{}"
        }
        return String(describing: result)
    }

    /// Xcode reports an unsupported/disabled tool as a normal (non-throwing) result.
    /// Do not treat every `isError` as "tool missing" — identifier-in-use is a
    /// real session failure and must not fall through to a second start on the same id.
    static func isUnavailable(_ result: Any) -> Bool {
        let text = ((try? flatten(result)) ?? "").lowercased()
        if text.contains("is not enabled") { return true }
        if text.contains("tool") && (text.contains("unknown") || text.contains("not available")) {
            return true
        }
        return false
    }

    static func sessionKey(in result: Any) -> String? {
        firstString(in: result, keys: ["interactionSessionKey", "interactSessionKey", "sessionKey", "key"])
    }

    /// Picks the identifier of the workspace/window record that mentions `pathHint`.
    /// Never bind to an unrelated workspace: an unmatched identifier is used only when
    /// the listing has exactly one candidate and no record reports a workspace path.
    static func matchingIdentifier(in result: Any, pathHint: String) -> String? {
        let keys = ["workspaceIdentifier", "tabIdentifier", "identifier"]
        let resolved = URL(fileURLWithPath: pathHint).standardizedFileURL.resolvingSymlinksInPath().path
        let hints = Set([pathHint, resolved].flatMap { [$0, ($0 as NSString).deletingLastPathComponent] })
            .filter { !$0.isEmpty && $0 != "/" }
        var records: [(id: String, text: String)] = []
        collectRecords(in: result, keys: keys, into: &records)
        if let match = records.first(where: { record in hints.contains { record.text.contains($0) } }) {
            return match.id
        }
        if records.contains(where: { reportsWorkspacePath($0.text) }) {
            return nil
        }
        let ids = Set(records.map(\.id))
        return ids.count == 1 ? ids.first : nil
    }

    private static func reportsWorkspacePath(_ text: String) -> Bool {
        text.contains(".xcodeproj") || text.contains(".xcworkspace") || text.localizedCaseInsensitiveContains("workspacePath")
    }

    /// A record is a JSON object carrying an identifier key, or one line of text output.
    private static func collectRecords(in value: Any, keys: [String], into records: inout [(id: String, text: String)]) {
        if let dict = value as? [String: Any] {
            if let content = dict["content"] as? [[String: Any]] {
                for item in content {
                    if let text = item["text"] as? String { collectRecords(in: text, keys: keys, into: &records) }
                }
                return
            }
            if let id = keys.lazy.compactMap({ dict[$0] as? String }).first(where: { !$0.isEmpty }) {
                records.append((id, String(describing: dict)))
                return
            }
            for nested in dict.values { collectRecords(in: nested, keys: keys, into: &records) }
        } else if let array = value as? [Any] {
            for nested in array { collectRecords(in: nested, keys: keys, into: &records) }
        } else if let text = value as? String {
            if let data = text.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data),
               json is [String: Any] || json is [Any] {
                collectRecords(in: json, keys: keys, into: &records)
                return
            }
            for line in text.split(whereSeparator: \.isNewline) {
                let line = String(line)
                if let id = firstString(in: line, keys: keys) { records.append((id, line)) }
            }
        }
    }

    static func firstString(in value: Any, keys: [String]) -> String? {
        if let dict = value as? [String: Any] {
            for key in keys {
                if let string = dict[key] as? String, !string.isEmpty { return string }
            }
            for nested in dict.values {
                if let found = firstString(in: nested, keys: keys) { return found }
            }
        } else if let array = value as? [Any] {
            for nested in array {
                if let found = firstString(in: nested, keys: keys) { return found }
            }
        } else if let text = value as? String {
            for key in keys {
                if let range = text.range(of: "\"\(key)\"\\s*:\\s*\"([^\"]+)\"", options: .regularExpression) {
                    let matched = String(text[range])
                    if let valueRange = matched.range(of: "\"[^\"]+\"$", options: .regularExpression) {
                        return String(matched[valueRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    }
                }
                if let range = text.range(of: "\\b\(key)\\s*:\\s*([^,\\n]+)", options: .regularExpression) {
                    let matched = String(text[range])
                    if let colonRange = matched.range(of: ":") {
                        let value = matched[matched.index(after: colonRange.lowerBound)...]
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { return trimmed }
                    }
                }
            }
        }
        return nil
    }

    private static func stringifyContent(_ result: Any) -> String? {
        guard let dict = result as? [String: Any], let content = dict["content"] as? [[String: Any]] else {
            return nil
        }
        var parts: [String] = []
        for item in content {
            switch item["type"] as? String {
            case "text":
                if let text = item["text"] as? String { parts.append(text) }
            case "image":
                if let data = item["data"] as? String, let url = try? saveImage(data) {
                    parts.append("Saved screenshot to \(url.path)")
                } else {
                    parts.append("Received an image from DeviceInteraction.")
                }
            default:
                if let path = item["path"] as? String ?? item["uri"] as? String {
                    parts.append(path)
                }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func saveImage(_ base64: String) throws -> URL {
        let trimmed = base64.replacingOccurrences(of: "\n", with: "")
        guard let data = Data(base64Encoded: trimmed) else {
            throw DeviceAutomatorError.commandFailed("DeviceInteraction image was not valid base64.")
        }
        let url = try AppSupport.timestampedPNG()
        try data.write(to: url)
        return url
    }
}
