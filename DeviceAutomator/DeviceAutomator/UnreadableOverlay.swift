import CoreGraphics
import Foundation

/// A system overlay (Passwords/AutoFill sheet, some system alerts) is drawn by a
/// separate process that SpringBoard embeds. Xcode dumps SpringBoard but not the
/// embedded view, so the whole overlay is a stack of bare `Other` nodes: nothing
/// to grep, nothing to tap. Agents then think the screen is blank. Flag it so the
/// agent reads the screenshot for this one overlay, and flag when it is gone so
/// the agent goes back to the hierarchy.
enum UnreadableOverlay {
    /// `noTree` is not `clear`: a missing, empty, or truncated dump says nothing
    /// about the overlay. Only a dump with a live Application and a Window is `clear`.
    enum Scan: Equatable {
        case overlay(Finding)
        case clear
        case noTree
    }

    struct Finding: Equatable {
        let bundleId: String
        let window: String
        let size: CGSize?
    }

    static let clearedNotice = "The system overlay from the previous result is gone and the hierarchy is readable again. Resume the text-first loop: read the screen text and tap its points. Do not Read screenshotPath."

    static func warning(for finding: Finding) -> String {
        let size = finding.size.map { "\(format($0.width))x\(format($0.height)) pt" } ?? "full screen"
        let scale = finding.size.map {
            "x = (fraction of image width) × \(format($0.width)), y = (fraction of image height) × \(format($0.height))"
        } ?? "scale image fractions by the Window frame size in the hierarchy"
        return "A system overlay covers the screen (\(finding.bundleId) window '\(finding.window)', \(size)): for example a permission alert or a Passwords/AutoFill sheet. The hierarchy cannot see inside it, so its text and buttons are missing. Read screenshotPath now to decide how to handle it. Tap its buttons by estimating from the screenshot, in points: \(scale). Use the screenshot only for this overlay. When a result carries overlayCleared, go back to the screen text and its tap points."
    }

    static func scan(fileAt path: String) -> Scan {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .noTree }
        if let finding = detect(in: text) { return .overlay(finding) }
        return hasTree(text) ? .clear : .noTree
    }

    private static func hasTree(_ text: String) -> Bool {
        ObserveNormalization.hasLiveApplication(in: text)
            && text.range(of: #"(?m)^ *Window, \{\{"#, options: .regularExpression) != nil
    }

    static func detect(in text: String) -> Finding? {
        var bundleId = ""
        var lines: [(bundle: String, indent: Int, body: Substring)] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let range = raw.range(of: "Application bundle identifier: ") {
                bundleId = raw[range.upperBound...].trimmingCharacters(in: .whitespaces)
                continue
            }
            let indent = raw.prefix(while: { $0 == " " }).count
            lines.append((bundleId, indent, raw.dropFirst(indent)))
        }

        // Xcode's own marker for an embedded view it could not descend into.
        if let placeholder = lines.first(where: { $0.body.contains("isRemoteLeafPlaceholder: true") }) {
            return Finding(bundleId: placeholder.bundle, window: "remote view", size: nil)
        }

        // Only SpringBoard hosts these overlays. An app's own spare windows (text
        // effects, keyboard) are often empty and must not trigger this.
        let windows = lines.indices.filter { type(of: lines[$0].body) == "Window" }
        let largest = windows.compactMap { frameSize(lines[$0].body) }.map { $0.width * $0.height }.max() ?? 0
        for index in windows where lines[index].bundle == "com.apple.springboard" {
            let size = frameSize(lines[index].body)
            guard let size, size.width * size.height >= largest / 2 else { continue }
            var next = index + 1
            var bare = 0
            var readable = false
            var skipBelow: Int?
            while next < lines.count, lines[next].indent > lines[index].indent {
                let line = lines[next]
                next += 1
                if let limit = skipBelow {
                    if line.indent > limit { continue }
                    skipBelow = nil
                }
                if type(of: line.body) == "StatusBar" {
                    skipBelow = line.indent
                    continue
                }
                if isBare(line.body) { bare += 1 } else { readable = true; break }
            }
            if !readable, bare > 0 {
                let window = identifier(lines[index].body) ?? "Window"
                return Finding(bundleId: "com.apple.springboard", window: window, size: size)
            }
        }
        return nil
    }

    /// An `Other` with no label, identifier, or value carries nothing an agent can use.
    private static func isBare(_ body: Substring) -> Bool {
        guard type(of: body) == "Other" else { return false }
        if body.contains("identifier: '") || body.contains("value: ") { return false }
        if let range = body.range(of: #"label: '([^']*)'"#, options: .regularExpression) {
            let label = body[range].dropFirst("label: '".count).dropLast()
            if !label.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        }
        return true
    }

    private static func type(of body: Substring) -> String {
        body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
    }

    private static func identifier(_ body: Substring) -> String? {
        guard let range = body.range(of: #"identifier: '[^']*'"#, options: .regularExpression) else { return nil }
        return String(body[range].dropFirst("identifier: '".count).dropLast())
    }

    private static func frameSize(_ body: Substring) -> CGSize? {
        guard let range = body.range(of: #"\{\{-?[\d.]+, -?[\d.]+\}, \{[\d.]+, [\d.]+\}\}"#, options: .regularExpression) else { return nil }
        let numbers = body[range].split(whereSeparator: { !"0123456789.-".contains($0) }).compactMap { Double($0) }
        guard numbers.count == 4 else { return nil }
        return CGSize(width: numbers[2], height: numbers[3])
    }

    private static func format(_ value: CGFloat) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}
