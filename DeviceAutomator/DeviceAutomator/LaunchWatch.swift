import Foundation

/// Decides when a freshly launched app is ready, from the screens sampled after the launch.
/// `InteractionEngine` does the sampling; this only judges, so it can be tested without a device.
struct LaunchWatch {
    enum Step: Equatable {
        case wait
        /// Another app is still in front: launch once more.
        case relaunch
        case settled
        case crashed
        case timedOut
    }

    static let limit: TimeInterval = 10
    static let relaunchAfter: TimeInterval = 3
    /// A screen without a control is usually a splash, so it has to stay unchanged this long.
    static let splashPause: TimeInterval = 3

    let bundleID: String
    /// The launched process, once known. Clear it when a new session may have ended the process.
    var pid: Int32?
    private var previous: ScreenSummary?
    private var unchangedSince: TimeInterval = 0
    private var hasRelaunched = false

    init(bundleID: String, pid: Int32?) {
        self.bundleID = bundleID
        self.pid = pid
    }

    /// `elapsed` counts from the launch. `isRunning` is asked only while another app is in front.
    mutating func step(_ screen: ScreenSummary?, appPID: Int32?, state: String?, elapsed: TimeInterval, isRunning: (Int32) -> Bool) -> Step {
        let giveUp: Step = elapsed >= Self.limit ? .timedOut : .wait
        guard let screen else { return giveUp }
        let isUnchanged = screen == previous
        if !isUnchanged { unchangedSince = elapsed }
        previous = screen

        guard screen.frontApp == bundleID else {
            // Checked before the relaunch, which would hide the crash. Xcode knows about an app it
            // launched itself even when no sample ever showed it.
            if state == "Crashed" { return .crashed }
            if let pid, !isRunning(pid) { return .crashed }
            // A system alert, such as a permission request, waits for the agent.
            if screen.hasAlert { return isUnchanged ? .settled : giveUp }
            if elapsed >= Self.relaunchAfter, !hasRelaunched {
                hasRelaunched = true
                return .relaunch
            }
            return giveUp
        }

        if let appPID { pid = appPID }
        if isUnchanged {
            if screen.hasControls { return .settled }
            let isBusy = screen.hasSpinner || screen.lines.isEmpty
            if !isBusy, elapsed - unchangedSince >= Self.splashPause { return .settled }
        }
        return giveUp
    }
}
