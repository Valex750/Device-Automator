import CoreGraphics
import Foundation

/// Accessibility frames are boxes, not tappable areas. A SwiftUI `.menu` Picker
/// in a List reports one Button spanning the whole row, but only its trailing
/// value opens the menu; a `.plain` List row Button has a Spacer gap at its
/// center. Xcode still reports the box center as `hitPoint`, so agents tap dead
/// space. A List Toggle is the same: a row-wide Switch whose center misses both
/// the label and the inner Switch, and only the inner Switch toggles. When a
/// Button/Cell/Link/Switch center misses every descendant, move its hitPoint to
/// a visible descendant of the same type (the real control) if there is one,
/// otherwise to the first visible descendant.
///
/// A row can also hold a smaller control with its own action, such as a menu button
/// in a row that opens a detail screen. A point on that control would do something
/// else than the element says, so the hitPoint never moves there, and it moves away
/// when the center happens to lie on it.
///
/// Rows scrolled under a NavigationBar/TabBar/Toolbar, or off the window, keep
/// their frames in the tree but cannot be tapped. Such hitPoints get
/// `hiddenBy: <bar>` (or `offscreen`) so agents scroll before tapping. Only
/// content inside a scroll container can slide under a bar, and only bars in the
/// same Window outside that container count. Sheets and menus hide what is
/// underneath from accessibility, so their bars never cover the presenter.
enum TapTargets {
    static let header = "# Device Automator: a Button/Cell/Link/Switch whose box center misses all its children, or lies on a smaller control with another label, has hitPoint moved onto a visible child (a same-type child first); boxCenter is the original. hiddenBy marks a hitPoint under a bar or offscreen, on the element and on each of its children: scroll the row into view before tapping any of them.\n"

    private static let adjustable: Set<String> = ["Button", "Cell", "Link", "Switch"]
    private static let bars: Set<String> = ["NavigationBar", "TabBar", "Toolbar"]
    /// Only scrolled content can slide under a bar.
    private static let scrollers: Set<String> = ["ScrollView", "Table", "CollectionView", "WebView"]
    /// SwiftUI often reports full-screen hosting views as Toolbar; real bars are
    /// at most a large-title NavigationBar (about 160pt) tall.
    private static let maxBarHeight: CGFloat = 200
    /// Element types an agent taps; containers such as Other or ScrollView are not marked.
    private static let tappable: Set<String> = [
        "Button", "Cell", "Link", "Switch", "Toggle", "StaticText", "Image", "Icon",
        "TextField", "SecureTextField", "SearchField", "TextView", "Slider", "Stepper",
        "SegmentedControl", "Picker", "PickerWheel", "MenuItem",
    ]

    /// Writes an adjusted sibling copy of the dump and returns its path, or
    /// `path` unchanged when nothing needed changing or the file is unreadable.
    static func adjustFile(atPath path: String) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return path }
        let adjusted = adjust(text)
        guard adjusted != text else { return path }
        let url = URL(fileURLWithPath: path)
        let base = url.deletingPathExtension().lastPathComponent
        let out = url.deletingLastPathComponent().appendingPathComponent("\(base)-taps.\(url.pathExtension.isEmpty ? "txt" : url.pathExtension)")
        do {
            try (header + adjusted).write(to: out, atomically: true, encoding: .utf8)
            return out.path
        } catch {
            EngineLog.write("tap-targets: could not write \(out.path): \(error.localizedDescription)")
            return path
        }
    }

    static func adjust(_ text: String) -> String {
        var lines = HierarchyNode.records(in: text)
        let nodes = lines.map { HierarchyNode(record: $0) ?? HierarchyNode(indent: 0, type: "") }
        let parents = HierarchyNode.parentIndices(nodes)
        // Index one past each node's subtree.
        var subtreeEnd = Array(repeating: nodes.count, count: nodes.count)
        for index in nodes.indices {
            var next = index + 1
            while next < nodes.count, nodes[next].indent > nodes[index].indent { next += 1 }
            subtreeEnd[index] = next
        }
        func window(of index: Int) -> Int? {
            var current = parents[index]
            while let i = current {
                if nodes[i].type == "Window" { return i }
                current = parents[i]
            }
            return nil
        }
        let barIndices = nodes.indices.filter {
            bars.contains(nodes[$0].type) && (nodes[$0].frame.map { $0.height <= maxBarHeight } ?? false)
        }
        func scroller(of index: Int) -> Int? {
            var current = parents[index]
            while let i = current {
                if scrollers.contains(nodes[i].type) { return i }
                if nodes[i].type == "Window" { return nil }
                current = parents[i]
            }
            return nil
        }
        func hiddenBy(_ point: CGPoint, node index: Int) -> String? {
            guard let windowIndex = window(of: index), let bounds = nodes[windowIndex].frame else { return nil }
            if !bounds.contains(point) { return "offscreen" }
            guard let scroll = scroller(of: index) else { return nil }
            for bar in barIndices where window(of: bar) == windowIndex {
                let barInsideScroller = scroll < bar && bar < subtreeEnd[scroll]
                guard !barInsideScroller, let barFrame = nodes[bar].frame else { continue }
                // Content scrolls under a NavigationBar up to the window top (status
                // bar area), and under a TabBar/Toolbar down to the window bottom.
                let covered = nodes[bar].type == "NavigationBar"
                    ? CGRect(x: barFrame.minX, y: bounds.minY, width: barFrame.width, height: barFrame.maxY - bounds.minY)
                    : CGRect(x: barFrame.minX, y: barFrame.minY, width: barFrame.width, height: bounds.maxY - barFrame.minY)
                if covered.contains(point) { return nodes[bar].type }
            }
            return nil
        }

        /// Descendants of `index` that are controls of their own. One with no label, with a label the
        /// element repeats, or about as large as the element is the element's own control or content.
        func separateControls(in index: Int) -> [Int] {
            guard let frame = nodes[index].frame else { return [] }
            let said = [nodes[index].label, nodes[index].value].compactMap { $0 }
            return ((index + 1)..<subtreeEnd[index]).filter { child in
                guard adjustable.contains(nodes[child].type), nodes[child].type != "Cell",
                      let label = nodes[child].label, !label.isEmpty, let childFrame = nodes[child].frame else { return false }
                return !said.contains { $0.contains(label) }
                    && childFrame.width * childFrame.height < frame.width * frame.height / 2
            }
        }

        for index in nodes.indices {
            let node = nodes[index]
            guard tappable.contains(node.type), var target = node.hitPoint else { continue }
            var original: Substring?
            if adjustable.contains(node.type), let frame = node.frame {
                let descendants = (index + 1)..<subtreeEnd[index]
                let childFrames = descendants.compactMap { nodes[$0].frame }.filter { $0.width > 0 && $0.height > 0 }
                // A Cell is only a container: what is inside it is listed on its own.
                let separate = node.type == "Cell" ? [] : separateControls(in: index)
                func isOnSeparateControl(_ point: CGPoint) -> Bool {
                    separate.contains { nodes[$0].frame?.contains(point) ?? false }
                }
                if !childFrames.isEmpty, !childFrames.contains(where: { $0.contains(target) }) || isOnSeparateControl(target) {
                    let candidates = descendants.filter { child in
                        guard !separate.contains(where: { $0 <= child && child < subtreeEnd[$0] }) else { return false }
                        guard let point = nodes[child].hitPoint, let childFrame = nodes[child].frame,
                              childFrame.width > 0, childFrame.height > 0 else { return false }
                        return frame.contains(point) && !isOnSeparateControl(point) && hiddenBy(point, node: child) == nil
                    }
                    if let pick = candidates.first(where: { nodes[$0].type == node.type }) ?? candidates.first,
                       let point = nodes[pick].hitPoint {
                        let line = lines[index]
                        if let range = line.range(of: #"hitPoint: \{[^}]*\}"#, options: .regularExpression) {
                            original = line[range].dropFirst("hitPoint: ".count)
                        }
                        target = point
                    }
                }
            }
            let hidden = hiddenBy(target, node: index)
            guard original != nil || hidden != nil else { continue }
            let line = lines[index]
            guard let range = line.range(of: #"hitPoint: \{[^}]*\}"#, options: .regularExpression) else { continue }
            var replacement = original.map { "hitPoint: \(format(target)), boxCenter: \($0)" } ?? String(line[range])
            if let hidden { replacement += ", hiddenBy: \(hidden)" }
            lines[index] = line.replacingCharacters(in: range, with: replacement)
        }
        return lines.joined(separator: "\n")
    }

    private static func format(_ point: CGPoint) -> String {
        String(format: "{%.1f, %.1f}", point.x, point.y)
    }
}

/// One element of a hierarchy dump, such as
/// `  Button, {{16.0, 208.3}, {370.0, 65.7}}, identifier: 'x', label: 'y', value: z, Selected, hitPoint: {201.0, 241.2}`.
struct HierarchyNode {
    var indent: Int
    var type: String
    var frame: CGRect?
    var identifier: String?
    var label: String?
    var placeholder: String?
    var value: String?
    var flags: [String] = []
    var hitPoint: CGPoint?
    var hiddenBy: String?

    init(indent: Int, type: String) {
        self.indent = indent
        self.type = type
    }

    /// Nil for anything that is not an element, such as the dump's header.
    init?(record: String) {
        guard let start = Self.match(Self.startPattern, in: record) else { return nil }
        self.init(indent: start[1]?.count ?? 0, type: start[2] ?? "")
        let numbers = (3...6).compactMap { start[$0].flatMap(Double.init) }
        if numbers.count == 4 { frame = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]) }

        // Quoted fields come first, in this order. What follows the last one is unquoted.
        var rest = String(record.dropFirst(start[0]?.count ?? 0))
        func quoted(_ pattern: NSRegularExpression) -> String? {
            guard let found = Self.match(pattern, in: rest), let whole = found[0] else { return nil }
            rest = String(rest.dropFirst(whole.count))
            return found[1]
        }
        identifier = quoted(Self.identifierPattern)
        _ = quoted(Self.titlePattern)
        label = quoted(Self.labelPattern)
        placeholder = quoted(Self.placeholderPattern)

        guard let tail = Self.match(Self.tailPattern, in: rest) else { return }
        value = tail[1]
        flags = (tail[2] ?? tail[3] ?? "").components(separatedBy: ", ").filter { !$0.isEmpty }
        if let x = tail[4].flatMap(Double.init), let y = tail[5].flatMap(Double.init) { hitPoint = CGPoint(x: x, y: y) }
        hiddenBy = tail[6]
    }

    /// Splits a dump into its header lines and one string per element. A label can contain line
    /// breaks, so an element may span several lines. Joining with a line break restores the dump.
    static func records(in text: String) -> [String] {
        var records: [String] = []
        var isInsideTree = false
        for line in text.components(separatedBy: "\n") {
            if match(startPattern, in: line) != nil {
                isInsideTree = true
                records.append(line)
            } else if isInsideTree {
                records[records.count - 1] += "\n" + line
            } else {
                records.append(line)
            }
        }
        return records
    }

    static func parentIndices(_ nodes: [HierarchyNode]) -> [Int?] {
        var stack: [Int] = []
        var parents: [Int?] = []
        for (index, node) in nodes.enumerated() {
            while let last = stack.last, nodes[last].indent >= node.indent { stack.removeLast() }
            parents.append(stack.last)
            stack.append(index)
        }
        return parents
    }

    private static let number = #"(-?[\d.]+)"#
    /// A value is unquoted and can contain commas, so only these names end it.
    private static let flagNames = "Selected|Disabled|Keyboard Focused|Focused"
    /// Without a value there is nothing to confuse a flag with, so an unknown one is accepted too.
    private static let anyFlag = #"[A-Z][\w ]*"#
    private static let startPattern = regex(#"^( *)([A-Z]\w*), (?:\{\{\#(number), \#(number)\}, \{\#(number), \#(number)\}\}|pid: \d+)"#)
    private static let identifierPattern = quotedPattern("identifier")
    private static let titlePattern = quotedPattern("title")
    private static let labelPattern = quotedPattern("label")
    private static let placeholderPattern = quotedPattern("placeholderValue")
    private static let tailPattern = regex(
        #"^(?:, value: (.*?)((?:, (?:\#(flagNames)))*)|((?:, \#(anyFlag))*))(?:, hitPoint: \{\#(number), \#(number)\}(?:, boxCenter: \{[^}]*\})?(?:, hiddenBy: (\w+))?)?\s*$"#
    )

    /// Dumps do not escape apostrophes, so a quote only ends the field when another field, a flag or
    /// the end of the element follows.
    private static func quotedPattern(_ key: String) -> NSRegularExpression {
        regex(#"^, \#(key): '(.*?)'(?=, (?:title|label|placeholderValue|value|hitPoint): |, \#(anyFlag)(?:,|\s*$)|\s*$)"#)
    }

    /// `$` is the end of the element, not of a line inside a label.
    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators)
    }

    private static func match(_ pattern: NSRegularExpression, in text: String) -> [String?]? {
        guard let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { i in Range(match.range(at: i), in: text).map { String(text[$0]) } }
    }
}
