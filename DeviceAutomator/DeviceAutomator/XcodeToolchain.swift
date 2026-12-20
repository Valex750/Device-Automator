import Foundation

/// One Xcode on this Mac and the newest iOS its simulator SDK targets.
struct XcodeInstall: Equatable, Sendable {
    /// The app bundle, e.g. /Applications/Xcode_27.1.app.
    var appPath: String
    /// iPhoneSimulator SDK version, e.g. "27.1".
    var iosVersion: String
    /// The Xcode GUI process, when it is open.
    var runningPID: Int32?

    var developerDir: String { appPath + "/Contents/Developer" }

    var summary: String {
        "\(URL(fileURLWithPath: appPath).lastPathComponent) (iOS \(iosVersion) SDK)"
    }
}

/// Chooses which Xcode drives a device. An Xcode only drives iOS versions up to its own
/// SDK, so one Mac with Xcode 27.0 and 27.1 needs 27.1 for an iOS 27.1 device whichever
/// is `xcode-select`ed. Nothing here names a version: any Xcode that covers the device works.
enum XcodeToolchain {
    /// Pins every device to one Xcode: an Xcode.app (or its Contents/Developer) path.
    static let overrideVariable = "DEVICE_AUTOMATOR_XCODE"

    private static let versionCacheLifetime: TimeInterval = 600
    private static var versionCache: [String: (version: String, fetched: Date)] = [:]

    /// The Xcode to drive `device` with. nil when no Xcode with an iOS SDK is installed.
    static func select(forDevice device: String?) -> XcodeInstall? {
        var found = installs()
        let override = ProcessInfo.processInfo.environment[overrideVariable]
            .flatMap { appPath(fromDeveloperDir: $0) }
        if let override, !found.contains(where: { $0.appPath == override }),
           let extra = install(atAppPath: override, runningPID: nil) {
            found.append(extra)
        }
        let version = device.flatMap { osVersion(ofDevice: $0) }
        return choose(osVersion: version, from: found, systemSelected: systemSelectedAppPath(), override: override)
    }

    /// Pure choice. `override` wins when it is installed. Otherwise the Xcodes whose SDK
    /// covers `osVersion` (major.minor) compete: running beats stopped, the system selection
    /// beats others, then the newer SDK. With no covering Xcode, all compete so Xcode itself
    /// reports the mismatch.
    static func choose(
        osVersion: String?,
        from installs: [XcodeInstall],
        systemSelected: String?,
        override: String? = nil
    ) -> XcodeInstall? {
        if let override, let match = installs.first(where: { $0.appPath == override }) {
            return match
        }
        let covering = osVersion.map { os in installs.filter { sdkCovers($0.iosVersion, os) } } ?? installs
        let pool = covering.isEmpty ? installs : covering
        func rank(_ install: XcodeInstall) -> Int {
            (install.runningPID != nil ? 2 : 0) + (install.appPath == systemSelected ? 1 : 0)
        }
        return pool.max { lhs, rhs in
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            return EngineDaemon.isVersion(rhs.iosVersion, newerThan: lhs.iosVersion)
        }
    }

    /// True when an SDK at `sdk` can drive `os`. Point releases share their SDK: a 27.0.1
    /// device is covered by the 27.0 SDK.
    static func sdkCovers(_ sdk: String, _ os: String) -> Bool {
        !EngineDaemon.isVersion(majorMinor(os), newerThan: majorMinor(sdk))
    }

    static func majorMinor(_ version: String) -> String {
        version.split(separator: ".").prefix(2).joined(separator: ".")
    }

    /// Every Xcode with an iOS SDK: the open ones, `xcode-select`'s, DEVELOPER_DIR's, and
    /// any Xcode*.app in /Applications. An open Xcode counts only when this user runs it and
    /// its bundle is safe to run tools from (see `isTrustedBundle`): its tools run as this user,
    /// so another account's process or a bundle someone else can change must not pick them.
    static func installs() -> [XcodeInstall] {
        var running: [String: Int32] = [:]
        let uid = getuid()
        if let result = try? ProcessRunner.run(
            executable: "/bin/ps",
            arguments: ["-U", String(uid), "-o", "pid=,command="]
        ) {
            for entry in parseRunningXcodes(psOutput: result.stdout) {
                let path = canonical(entry.appPath)
                guard running[path] == nil, isTrustedBundle(atPath: path, currentUID: uid) else { continue }
                running[path] = entry.pid
            }
        }

        var paths = Array(running.keys)
        if let selected = systemSelectedAppPath() { paths.append(selected) }
        if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], let path = appPath(fromDeveloperDir: env) {
            paths.append(path)
        }
        let applications = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        for name in applications.sorted() where name.hasPrefix("Xcode") && name.hasSuffix(".app") {
            paths.append(canonical("/Applications/" + name))
        }

        var seen = Set<String>()
        return paths.compactMap { path in
            guard seen.insert(path).inserted else { return nil }
            return install(atAppPath: path, runningPID: running[path])
        }
    }

    static func install(atAppPath path: String, runningPID: Int32?) -> XcodeInstall? {
        guard let version = iosSDKVersion(appPath: path) else { return nil }
        return XcodeInstall(appPath: path, iosVersion: version, runningPID: runningPID)
    }

    /// The Xcode `xcode-select` points at (DEVELOPER_DIR included), when it is an Xcode app.
    static func systemSelectedAppPath() -> String? {
        guard let result = try? ProcessRunner.run(executable: "/usr/bin/xcode-select", arguments: ["-p"]),
              result.succeeded else { return nil }
        return appPath(fromDeveloperDir: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// "/Applications/Xcode.app/Contents/Developer" or "/Applications/Xcode.app" -> the app.
    /// nil for a Developer directory that is not inside an app (Command Line Tools).
    static func appPath(fromDeveloperDir path: String) -> String? {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.hasSuffix("/Contents/Developer") {
            trimmed = String(trimmed.dropLast("/Contents/Developer".count))
        }
        guard trimmed.hasSuffix(".app") else { return nil }
        return canonical(trimmed)
    }

    /// `ps -o pid=,command=` rows that are an Xcode GUI process, with the app they run from.
    static func parseRunningXcodes(psOutput: String) -> [(pid: Int32, appPath: String)] {
        guard let pattern = try? NSRegularExpression(
            pattern: #"^\s*(\d+)\s+(/.+?\.app)/Contents/MacOS/Xcode(?:\s|$)"#
        ) else { return [] }
        return psOutput.split(whereSeparator: \.isNewline).compactMap { line in
            let text = String(line)
            let whole = NSRange(text.startIndex..., in: text)
            guard let match = pattern.firstMatch(in: text, range: whole),
                  let pidRange = Range(match.range(at: 1), in: text),
                  let appRange = Range(match.range(at: 2), in: text),
                  let pid = Int32(text[pidRange]) else { return nil }
            let app = String(text[appRange])
            // Helpers nested in an app ("Xcode.app/…/Xcode Service.app") are not the Xcode GUI.
            return app.contains(".app/") ? nil : (pid, app)
        }
    }

    /// True when the app bundle at `path` is owned by root or `currentUID` and no other
    /// account can write to it, so its tools are the ones its owner put there.
    static func isTrustedBundle(atPath path: String, currentUID: uid_t) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value,
              let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value else { return false }
        return isTrustedBundle(owner: owner, mode: mode, currentUID: currentUID)
    }

    /// Pure check behind `isTrustedBundle(atPath:currentUID:)`.
    static func isTrustedBundle(owner: uid_t, mode: UInt16, currentUID: uid_t) -> Bool {
        let ownedSafely = owner == 0 || owner == currentUID
        let writableByOthers = mode & 0o022 != 0
        return ownedSafely && !writableByOthers
    }

    static func iosSDKVersion(appPath: String) -> String? {
        let settings = appPath
            + "/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk/SDKSettings.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settings)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["Version"] as? String
    }

    /// The device's iOS version from CoreDevice. Cached: observe/tap resolve the device on every call.
    static func osVersion(ofDevice selector: String, now: Date = Date()) -> String? {
        if let hit = versionCache[selector], now.timeIntervalSince(hit.fetched) < versionCacheLifetime {
            return hit.version
        }
        guard let devices = try? DeviceControl.listDevices(),
              let version = devices.first(where: { $0.matches(selector) })?.osVersion else { return nil }
        versionCache[selector] = (version, now)
        return version
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
