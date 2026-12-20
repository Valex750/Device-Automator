import Darwin
import Foundation

final class ServerState {
    let store: ConfigStore
    var config: Config
    let engine = InteractionEngine()
    private let lock = NSLock()

    static func load() throws -> ServerState {
        let store = try ConfigStore.default()
        let config = try store.load()
        return ServerState(store: store, config: config)
    }

    private init(store: ConfigStore, config: Config) {
        self.store = store
        self.config = config
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// Minimal MCP server (JSON-RPC, Content-Length framing, NDJSON fallback).
enum MCPRuntime {
    static let version = "0.2.24"

    static func serve(from input: FileHandle, to output: FileHandle, state: ServerState) throws {
        var buffer = Data()
        var framing: JSONRPC.Framing = .contentLength
        while true {
            let chunk = input.availableData
            if chunk.isEmpty {
                break
            }
            buffer.append(chunk)
            while let message = try JSONRPC.extractMessage(from: &buffer, framing: &framing) {
                try state.withLock {
                    try handle(
                        message: message,
                        store: state.store,
                        config: &state.config,
                        engine: state.engine,
                        framing: framing,
                        output: output
                    )
                }
            }
        }
    }

    private static func handle(
        message: Data,
        store: ConfigStore,
        config: inout Config,
        engine: InteractionEngine,
        framing: JSONRPC.Framing,
        output: FileHandle
    ) throws {
        let object = try JSONValue.object(from: message)
        let method = object["method"] as? String
        let id = object["id"]
        let params = object["params"] as? [String: Any] ?? [:]

        if method == "notifications/initialized" {
            // Cursor may cache tools/list across MCP reloads when listChanged is false.
            try write(
                ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"],
                framing: framing,
                output: output
            )
            return
        }
        if method?.hasPrefix("notifications/") == true {
            return
        }

        guard let method else {
            if id != nil {
                try reply(id: id, error: ("Invalid Request", -32600), framing: framing, output: output)
            }
            return
        }

        do {
            let result: Any
            switch method {
            case "initialize":
                let requested = JSONValue.string(params, "protocolVersion") ?? "2025-06-18"
                result = [
                    "protocolVersion": requested,
                    "capabilities": ["tools": ["listChanged": true]],
                    "serverInfo": ["name": "DeviceAutomator", "version": version],
                    "instructions": "Drive a configured iOS app like a person. observe and every gesture return the screen inline: read it first and tap its @x,y. Grep the .txt at hierarchyPath only for what the inline screen is missing, and Read screenshotPath only when that grep cannot answer. Reuse one DeviceInteraction session across rebuilds; do not kill DeviceAutomator or call end_session between observe/tap cycles. If a session is wedged, call reset_session. Never modify the target app source. Prefer iOS shortcuts over repeated scrolling or tapping (search field, status-bar scroll-to-top, edge-swipe back, tab re-tap, clear-text button); tap, swipe, and type list them. A gesture already returns the screen it led to, so do not call observe after it unless that screen looks partial or is still loading. A result with unreadableOverlay is the one screenshot exception: read its screenshotPath for that system overlay only, then return to the screen text once a result carries overlayCleared.",
                ]
            case "ping":
                result = [:]
            case "tools/list":
                result = ["tools": tools]
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                result = try callTool(name, arguments: arguments, store: store, config: &config, engine: engine)
            default:
                try reply(id: id, error: ("Method not found: \(method)", -32601), framing: framing, output: output)
                return
            }
            try reply(id: id, result: result, framing: framing, output: output)
        } catch {
            let text = error.localizedDescription
            if method == "tools/call" {
                try reply(id: id, result: toolResult(text, isError: true), framing: framing, output: output)
            } else {
                try reply(id: id, error: (text, -32000), framing: framing, output: output)
            }
        }
    }

    private static let tools: [[String: Any]] = [
        tool("list_targets", "List configured app targets. Target app source is never modified."),
        tool("get_target", "Show the current app target (project path, scheme, bundle id, device)."),
        tool(
            "set_target",
            "Select which configured app to drive.",
            properties: ["name": stringProperty("Target name, e.g. MyApp")],
            required: ["name"]
        ),
        tool(
            "add_target",
            "Add or update a named app target. Only stores paths/ids; does not edit that app.",
            properties: [
                "name": stringProperty("Short name for this target"),
                "project_path": stringProperty("Absolute path to .xcodeproj or .xcworkspace"),
                "scheme": stringProperty("Xcode scheme name"),
                "bundle_id": stringProperty("App bundle identifier"),
                "device": stringProperty("devicectl device selector (UDID or name)"),
            ],
            required: ["name"]
        ),
        tool(
            "remove_target",
            "Remove a configured app target from Device Automator config (does not delete the app).",
            properties: ["name": stringProperty("Target name")],
            required: ["name"]
        ),
        tool("list_devices", "List simulators and physical devices known to CoreDevice, with each device's osVersion. Any iOS 27+ device works: Device Automator drives it with an installed Xcode whose iOS SDK covers that version, preferring one that is open."),
        tool(
            "boot_simulator",
            "Boot the current target's simulator (or an explicit UDID).",
            properties: ["device": stringProperty("Override device UDID")]
        ),
        tool(
            "shutdown_simulator",
            "Shut down the current target's simulator (or an explicit UDID).",
            properties: ["device": stringProperty("Override device UDID")]
        ),
        tool(
            "screenshot",
            "Capture a PNG of the lit display (on a foldable, the cover or inner screen, whichever is on). Never writes into a target app tree.",
            properties: [
                "device": stringProperty("Override device selector"),
                "destination": stringProperty("Absolute .png path outside any target app project"),
            ]
        ),
        tool(
            "install_and_run",
            "Build, install and launch the current target app, wait until it is ready (up to about 10 s), and return its screen as observe does: do not call observe after it. Uses the live DeviceInteraction session, or opens the one session if none is live; never a second one. Says so when the app quit right after launch or had not settled. Does not modify app source.",
            properties: ["device": stringProperty("Override device selector")]
        ),
        tool(
            "observe",
            "The current screen, one line per element: Type 'label' #identifier =value [Selected] [Disabled] [Focused] @x,y. Tap the @x,y. Text is StaticText, Nav is NavigationBar, Spinner is ActivityIndicator, Progress is ProgressIndicator. Text already in its control's label is not repeated. The first line names the screen and says (was: ...), (changed) or (no change) since the last result. '(N hidden ...)' counts elements under a bar or offscreen: scroll to reach them. hierarchyPath is the full tree (.txt): Grep it only for something missing here, such as unlabelled images, hidden rows (marked hiddenBy) or omitted lines, and tap its hitPoint. Do not Read screenshotPath unless that grep cannot answer (color, overlap, missing label). unreadableOverlay means a system overlay (e.g. a Passwords sheet) covers the screen and its contents are not in the tree: read screenshotPath for that overlay only and tap by the estimate it describes; gestures return screenshotPath too while it is up. The first readable tree after it carries overlayCleared: go back to the screen text and stop reading screenshots. Reuses the live DeviceInteraction session, or starts a new one.",
            properties: ["device": stringProperty("Override device selector")]
        ),
        tool(
            "tap",
            "Tap an @x,y from the latest screen (not screenshot pixels) and return the new screen. Every call sends a fresh touch. (no change) was checked twice, so that point is dead space or the tap has no visible effect: tap a child's hitPoint from hierarchyPath instead of retrying. iOS shortcuts: to scroll the current list to the top, in portrait tap the status bar (about x 80, y 25; it is not listed), in landscape (no status bar) tap empty Nav space, not its title or buttons; tap the selected tab bar item again to pop that tab to its root screen; duration 1 opens a context menu (tap empty space to close it).",
            properties: [
                "x": numberProperty("X coordinate"),
                "y": numberProperty("Y coordinate"),
                "duration": numberProperty("Optional hold duration in seconds"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["x", "y"]
        ),
        tool(
            "double_tap",
            "Double-tap an @x,y from the latest screen and return the new screen.",
            properties: [
                "x": numberProperty("X coordinate"),
                "y": numberProperty("Y coordinate"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["x", "y"]
        ),
        tool(
            "swipe",
            "Swipe from one point to another and return the new screen. iOS shortcuts: back = swipe right from the left edge (from_x 2 to about 300); row actions (Delete, Archive) = swipe a List row left (about x 340 to 120), swipe it right to close; dismiss a sheet = swipe down from its navigation bar to near the bottom. Looking for a named item in a long list? A .searchable SearchField is only listed when the list is at its very top, so scroll to the top (see tap) and search instead of paging.",
            properties: [
                "from_x": numberProperty("Start X"),
                "from_y": numberProperty("Start Y"),
                "to_x": numberProperty("End X"),
                "to_y": numberProperty("End Y"),
                "duration": numberProperty("Optional duration in seconds"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["from_x", "from_y", "to_x", "to_y"]
        ),
        tool(
            "type",
            "Type text into the focused field. Must follow a tap that focused the field. Typing does not replace existing text: to clear or replace a field's content, look for its 'Clear text' button (the X inside the field, a child of the TextField/SearchField when it has text), tap it, then type; focus stays. End the text with \\n to press Return, which submits and dismisses the keyboard. A search field's 'Close'/'Cancel' button leaves search.",
            properties: [
                "text": stringProperty("Literal text to type"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["text"]
        ),
        tool(
            "press_button",
            "Press a hardware button.",
            properties: [
                "button": stringProperty("home, power, volume_up, or volume_down"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["button"]
        ),
        tool(
            "shake",
            "Shake the simulator (motionShake to the foreground app, e.g. shake-to-undo or a debug menu). Simulator only. Returns the new screen like the other gestures.",
            properties: [
                "device": stringProperty("Override device selector"),
            ]
        ),
        tool(
            "set_orientation",
            "Set device orientation. The first tree after rotating can be mid-rotation (wrong Window frame or missing elements): observe again before using its hitPoints.",
            properties: [
                "orientation": stringProperty("portrait, portraitUpsideDown, landscapeLeft, landscapeRight, faceUp, faceDown"),
                "device": stringProperty("Override device selector"),
            ],
            required: ["orientation"]
        ),
        tool(
            "set_fold",
            "Fold, unfold, or partly open a foldable simulator (iPhone Duo). Currently always fails and changes nothing: nothing available to automation can move the hinge, because SpringBoard's fold service accepts Apple-internal callers only. It checks the arguments and the device, then reports which display is lit (cover or inner) and why it cannot proceed. Do not retry: ask the user to move the hinge; screenshot follows the lit display.",
            properties: [
                "position": stringProperty("closed, book (about 100 degrees), open, or a hinge position from 0.0 to 1.0. Omit to swap to the other display."),
                "device": stringProperty("Override device selector"),
            ]
        ),
        tool(
            "end_session",
            "Close the DeviceInteraction session. Optional during a coding loop — leave it open across rebuilds. The next observe/tap starts a new identifier automatically. Prefer reset_session if the session is wedged."
        ),
        tool(
            "reset_session",
            "Release the Xcode DeviceInteraction identifier and clear local session state so the next observe/tap can start clean. Does not kill Device Automator. Use this instead of killing processes."
        ),
    ]

    private static func callTool(
        _ name: String,
        arguments: [String: Any],
        store: ConfigStore,
        config: inout Config,
        engine: InteractionEngine
    ) throws -> [String: Any] {
        // resolveDevice picks the Xcode for the device this call drives; none unless it does.
        ProcessRunner.developerDir = nil
        switch name {
        case "list_targets":
            return try toolResult(JSONValue.encodePretty(config))
        case "get_target":
            return try toolResult(JSONValue.encodePretty(config.resolvedCurrent()))
        case "set_target":
            let targetName = try requireString(arguments, "name")
            guard config.target(named: targetName) != nil else {
                throw DeviceAutomatorError.unknownTarget(targetName)
            }
            config.currentTarget = targetName
            try store.save(config)
            engine.endSession(disconnectClient: false)
            return try toolResult(JSONValue.encodePretty(config.resolvedCurrent()))
        case "add_target":
            let targetName = try requireString(arguments, "name")
            var target = config.target(named: targetName) ?? AppTarget(name: targetName)
            if let projectPath = JSONValue.string(arguments, "project_path") { target.projectPath = projectPath }
            if let scheme = JSONValue.string(arguments, "scheme") { target.scheme = scheme }
            if let bundleId = JSONValue.string(arguments, "bundle_id") { target.bundleId = bundleId }
            if let device = JSONValue.string(arguments, "device") { target.device = device }
            let previous = try? config.resolvedCurrent()
            config.upsert(target)
            try store.save(config)
            endSessionIfCurrentChanged(from: previous, config: config, engine: engine)
            return try toolResult(JSONValue.encodePretty(config))
        case "remove_target":
            let targetName = try requireString(arguments, "name")
            let previous = try? config.resolvedCurrent()
            config.remove(named: targetName)
            try store.save(config)
            endSessionIfCurrentChanged(from: previous, config: config, engine: engine)
            return try toolResult(JSONValue.encodePretty(config))
        case "list_devices":
            return try toolResult(JSONValue.encodePretty(DeviceControl.listDevices()))
        case "boot_simulator":
            return try toolResult(engine.boot(device: try resolveDevice(arguments, config: config)))
        case "shutdown_simulator":
            return try toolResult(engine.shutdown(device: try resolveDevice(arguments, config: config)))
        case "screenshot":
            let device = try resolveDevice(arguments, config: config)
            let destination: URL
            if let raw = JSONValue.string(arguments, "destination"), !raw.isEmpty {
                destination = URL(fileURLWithPath: raw)
            } else {
                destination = try AppSupport.timestampedPNG()
            }
            try TargetGuard.ensureWriteIsOutsideTargets(destination: destination, config: config)
            let url = try DeviceControl.screenshot(device: device, destination: destination)
            return toolResult("Saved screenshot to \(url.path)")
        case "install_and_run":
            let target = try config.resolvedCurrent()
            let device = try resolveDevice(arguments, config: config)
            return try toolResult(engine.installAndRun(target: target, device: device, config: config))
        case "observe":
            return try synthesize("", arguments: arguments, config: config, engine: engine, isObserve: true)
        case "tap":
            let x = try requireDouble(arguments, "x")
            let y = try requireDouble(arguments, "y")
            var command = "t \(format(x)) \(format(y))"
            if let duration = JSONValue.double(arguments, "duration") {
                command += " \(format(duration))"
            }
            return try synthesize(command, arguments: arguments, config: config, engine: engine)
        case "double_tap":
            let x = try requireDouble(arguments, "x")
            let y = try requireDouble(arguments, "y")
            return try synthesize("d \(format(x)) \(format(y))", arguments: arguments, config: config, engine: engine)
        case "swipe":
            return try synthesize(swipeCommand(arguments), arguments: arguments, config: config, engine: engine)
        case "type":
            let text = try requireString(arguments, "text")
            return try synthesize("sender keyboard kbd \(text)", arguments: arguments, config: config, engine: engine)
        case "press_button":
            let button = try requireString(arguments, "button").lowercased()
            let token: String
            switch button {
            case "home", "h": token = "h"
            case "power", "p": token = "p"
            case "volume_up", "volup", "u": token = "u"
            case "volume_down", "voldown", "d": token = "d"
            default:
                throw DeviceAutomatorError.commandFailed("Unknown button '\(button)'. Use home, power, volume_up, volume_down.")
            }
            return try synthesize("b \(token)", arguments: arguments, config: config, engine: engine)
        case "shake":
            // Fail before shaking if the follow-up observe has no target.
            _ = try config.resolvedCurrent()
            let device = try resolveDevice(arguments, config: config)
            try engine.shake(device: device)
            // UIKit delivers the motion event asynchronously; let it land before the dump.
            Thread.sleep(forTimeInterval: 0.5)
            return try synthesize("", arguments: arguments, config: config, engine: engine)
        case "set_orientation":
            let orientation = try requireString(arguments, "orientation")
            let device = try resolveDevice(arguments, config: config)
            do {
                return try toolResult(engine.setOrientation(device: device, orientation: orientation))
            } catch {
                return try synthesize("orientation \(orientation)", arguments: arguments, config: config, engine: engine)
            }
        case "set_fold":
            let device = try resolveDevice(arguments, config: config)
            return toolResult(try FoldControl.setFold(device: device, position: JSONValue.string(arguments, "position")))
        case "end_session":
            engine.endSession(disconnectClient: false)
            return toolResult("Device interaction session closed. The next observe/tap will start a new session identifier. Leave the session open across rebuilds when you can.")
        case "reset_session":
            engine.resetSession()
            return toolResult("Released the Xcode DeviceInteraction identifier. The next observe/tap will start a new session. Device Automator is still running.")
        default:
            throw DeviceAutomatorError.commandFailed("Unknown tool '\(name)'.")
        }
    }

    /// The live session is bound to the current target's workspace and device.
    private static func endSessionIfCurrentChanged(from previous: AppTarget?, config: Config, engine: InteractionEngine) {
        guard let previous else { return }
        if (try? config.resolvedCurrent()) != previous {
            engine.endSession(disconnectClient: false)
        }
    }

    private static func synthesize(
        _ command: String,
        arguments: [String: Any],
        config: Config,
        engine: InteractionEngine,
        isObserve: Bool = false
    ) throws -> [String: Any] {
        let target = try config.resolvedCurrent()
        let device = try resolveDevice(arguments, config: config)
        return try toolResult(engine.synthesize(target: target, device: device, command: command, isObserve: isObserve))
    }

    /// The device selector for this call. Also points every tool this call spawns (simctl,
    /// devicectl, xcodebuild) at the Xcode that supports that device's iOS version.
    private static func resolveDevice(_ arguments: [String: Any], config: Config) throws -> String {
        let device: String
        if let override = JSONValue.string(arguments, "device"), !override.isEmpty {
            device = override
        } else if let configured = try config.resolvedCurrent().device, !configured.isEmpty {
            device = configured
        } else {
            throw DeviceAutomatorError.missingArgument("device")
        }
        ProcessRunner.developerDir = XcodeToolchain.select(forDevice: device)?.developerDir
        return device
    }

    private static func requireString(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = JSONValue.string(arguments, key), !value.isEmpty else {
            throw DeviceAutomatorError.missingArgument(key)
        }
        return value
    }

    private static func requireDouble(_ arguments: [String: Any], _ key: String) throws -> Double {
        guard let value = JSONValue.double(arguments, key) else {
            throw DeviceAutomatorError.missingArgument(key)
        }
        return value
    }

    /// Agents often guess `x`, `y`, `x2`, `y2`, so those work as unadvertised fallbacks. A
    /// `from_`/`to_` name that is present always wins, even when its value is unusable.
    static func swipeCommand(_ arguments: [String: Any]) throws -> String {
        let names = [("from_x", "x"), ("from_y", "y"), ("to_x", "x2"), ("to_y", "y2")]
        var points: [String] = []
        var missing: [String] = []
        for (name, alias) in names {
            let isGiven = arguments[name] != nil && !(arguments[name] is NSNull)
            if let value = JSONValue.double(arguments, isGiven ? name : alias) {
                points.append(format(value))
            } else {
                missing.append("'\(name)'")
            }
        }
        guard missing.isEmpty else {
            throw DeviceAutomatorError.commandFailed(
                "Missing required argument\(missing.count == 1 ? "" : "s") \(missing.joined(separator: ", ")). swipe takes numbers from_x, from_y, to_x, to_y."
            )
        }
        var command = "t \(points[0]) \(points[1]) f \(points[2]) \(points[3])"
        if let duration = JSONValue.double(arguments, "duration") {
            command += " \(format(duration))"
        }
        return command
    }

    private static func format(_ value: Double) -> String {
        // Int(value) traps outside Int's range (e.g. 1e300).
        value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    private static func tool(
        _ name: String,
        _ description: String,
        properties: [String: Any] = [:],
        required: [String] = []
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return [
            "name": name,
            "description": description,
            "inputSchema": schema,
        ]
    }

    private static func stringProperty(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static func numberProperty(_ description: String) -> [String: Any] {
        ["type": "number", "description": description]
    }

    private static func toolResult(_ text: String, isError: Bool = false) -> [String: Any] {
        [
            "content": [["type": "text", "text": text]],
            "isError": isError,
        ]
    }

    private static func reply(id: Any?, result: Any, framing: JSONRPC.Framing, output: FileHandle) throws {
        guard let id else { return }
        try write(["jsonrpc": "2.0", "id": id, "result": result], framing: framing, output: output)
    }

    private static func reply(id: Any?, error: (String, Int), framing: JSONRPC.Framing, output: FileHandle) throws {
        guard let id else { return }
        try write([
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": error.1, "message": error.0],
        ], framing: framing, output: output)
    }

    private static func write(_ payload: [String: Any], framing: JSONRPC.Framing, output: FileHandle) throws {
        output.write(try JSONRPC.encode(payload, framing: framing))
        if output.fileDescriptor == STDOUT_FILENO {
            fflush(stdout)
        }
    }
}
