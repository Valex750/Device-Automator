import Foundation

struct DeviceSummary: Codable, Sendable {
    var name: String?
    var identifier: String?
    var udid: String?
    /// iOS/watchOS version as CoreDevice reports it, e.g. "27.1".
    var osVersion: String?
    var reality: String?
    var deviceType: String?
    var platform: String?
    var bootState: String?
    var connectionState: String?
    var transport: String?

    /// True when `selector` names this device by identifier, UDID, or name.
    func matches(_ selector: String) -> Bool {
        [identifier, udid, name].contains { $0?.caseInsensitiveCompare(selector) == .orderedSame }
    }

    /// True when both selectors name one and the same device. A name shared by several
    /// devices proves nothing, so it does not count.
    static func sameDevice(_ lhs: String, _ rhs: String, in devices: [DeviceSummary]) -> Bool {
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
        let left = devices.indices.filter { devices[$0].matches(lhs) }
        return left.count == 1 && left == devices.indices.filter { devices[$0].matches(rhs) }
    }
}

/// One row of `devicectl device info displays`.
struct DisplayInfo: Equatable, Sendable {
    var uniqueId: String
    var width: Int?
    var height: Int?
    var active: Bool
    var primary: Bool
    var integrated: Bool
}

enum DeviceControl {
    static func listDevices() throws -> [DeviceSummary] {
        let result = try ProcessRunner.xcrun([
            "devicectl", "list", "devices",
            "--json-output", "-",
            "--omit-deprecated-fields-in-json",
        ])
        try result.throwIfFailed(label: "devicectl list devices")
        return try parseDeviceList(result.stdout)
    }

    static func screenshot(device: String, destination: URL) throws -> URL {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        var arguments = [
            "devicectl", "device", "capture", "screenshot",
            "--device", device,
            "--destination", destination.path,
        ]
        // devicectl's default pick on a foldable is the inner display even while it is dark.
        if let display = activeDisplayID(device: device) {
            arguments += ["--display-unique-id", display]
        }
        let result = try ProcessRunner.xcrun(arguments)
        try result.throwIfFailed(label: "devicectl capture screenshot")
        return destination
    }

    /// The display to capture on a multi-display device (iPhone Duo): the one that is lit.
    /// nil leaves the choice to devicectl (one display, query failed, or none reports active).
    static func activeDisplayID(device: String) -> String? {
        activeDisplay(in: displays(device: device))?.uniqueId
    }

    /// Empty when the query fails, so callers fall back instead of erroring.
    static func displays(device: String) -> [DisplayInfo] {
        guard let result = try? ProcessRunner.xcrun([
            "devicectl", "device", "info", "displays",
            "--device", device,
            "--json-output", "-",
            "--quiet",
            "--timeout", "10",
        ]), result.succeeded else {
            return []
        }
        return parseDisplays(result.stdout)
    }

    /// Whether `pid` still runs on the device. nil when the list cannot be read.
    static func isRunning(pid: Int32, device: String) -> Bool? {
        guard let result = try? ProcessRunner.xcrun([
            "devicectl", "device", "info", "processes",
            "--device", device,
            "--json-output", "-",
            "--quiet",
            "--timeout", "10",
        ]), result.succeeded else {
            return nil
        }
        let pids = parseProcessIDs(result.stdout)
        return pids.isEmpty ? nil : pids.contains(pid)
    }

    static func parseProcessIDs(_ json: String) -> Set<Int32> {
        let rows = (parseResult(json)?["runningProcesses"] as? [[String: Any]]) ?? []
        return Set(rows.compactMap { ($0["processIdentifier"] as? NSNumber)?.int32Value })
    }

    /// The process `devicectl device process launch` reports.
    static func parseLaunchedPID(_ json: String) -> Int32? {
        ((parseResult(json)?["process"] as? [String: Any])?["processIdentifier"] as? NSNumber)?.int32Value
    }

    private static func parseResult(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["result"] as? [String: Any]
    }

    static func parseActiveDisplayID(_ json: String) -> String? {
        activeDisplay(in: parseDisplays(json))?.uniqueId
    }

    /// The lit display, primary first if several are lit. nil with one display: nothing to choose.
    static func activeDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        guard displays.count > 1 else { return nil }
        let active = displays.filter(\.active)
        return active.first { $0.primary } ?? active.first
    }

    static func parseDisplays(_ json: String) -> [DisplayInfo] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (object["result"] as? [String: Any])?["displays"] as? [[String: Any]]
        else {
            return []
        }
        return rows.compactMap { row in
            guard let uniqueId = row["uniqueId"] as? String else { return nil }
            let size = (row["nativeSize"] as? [NSNumber])?.map(\.intValue) ?? []
            return DisplayInfo(
                uniqueId: uniqueId,
                width: size.count == 2 ? size[0] : nil,
                height: size.count == 2 ? size[1] : nil,
                active: row["active"] as? Bool == true,
                primary: row["primary"] as? Bool == true,
                integrated: (row["type"] as? [String: Any])?["integrated"] != nil
            )
        }
    }

    static func parseDeviceList(_ json: String) throws -> [DeviceSummary] {
        guard let data = json.data(using: .utf8) else {
            throw DeviceAutomatorError.commandFailed("devicectl produced non-UTF8 JSON.")
        }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let devices = ((object?["result"] as? [String: Any])?["devices"] as? [[String: Any]]) ?? []
        return devices.map(summarize(device:))
    }

    private static func summarize(device: [String: Any]) -> DeviceSummary {
        let properties = device["properties"] as? [String: Any] ?? [:]
        let hardware = properties["hardware"] as? [String: Any] ?? [:]
        let state = properties["state"] as? [String: Any] ?? [:]
        let connection = properties["connection"] as? [String: Any] ?? [:]
        let software = properties["software"] as? [String: Any] ?? [:]
        let identifier = (device["identifier"] as? String)
            ?? (properties["identifier"] as? String)
            ?? (hardware["udid"] as? String)
        return DeviceSummary(
            name: properties["name"] as? String ?? state["name"] as? String ?? hardware["marketingName"] as? String,
            identifier: identifier,
            udid: hardware["udid"] as? String,
            osVersion: (software["osVersionNumber"] as? [String: Any])?["stringValue"] as? String,
            reality: hardware["reality"] as? String,
            deviceType: hardware["deviceType"] as? String,
            platform: hardware["platform"] as? String,
            bootState: state["bootState"] as? String,
            connectionState: connection["state"] as? String,
            transport: connection["transportType"] as? String
        )
    }
}
