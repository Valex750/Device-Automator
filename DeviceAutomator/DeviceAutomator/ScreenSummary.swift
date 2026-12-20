import CoreGraphics
import Foundation

/// A short text version of a hierarchy dump, returned inline so agents rarely need to open the
/// `.txt`. One line per useful element, with the hit points `TapTargets` corrected.
struct ScreenSummary: Equatable {
    /// Navigation bar title, else the alert or sheet title.
    var name: String?
    var lines: [String] = []
    /// Elements under a bar or off the window. They need scrolling, so only their number is shown.
    var hiddenCount = 0
    var hasSpinner = false
    /// Something visible that can be operated. A splash or a full-screen spinner has none.
    var hasControls = false
    var hasAlert = false
    /// SpringBoard shows an app as a card while it opens or closes, and in the app switcher.
    var showsAppCard = false
    /// Bundle id of the app the dump belongs to.
    var frontApp: String?
    /// False when the text holds no element at all, so it is probably not a dump.
    var hasElements = false

    static let springBoard = "com.apple.springboard"
    static let maxCharacters = 4_000
    private static let maxLabelCharacters = 300

    /// Listed even without a label: they can be tapped, or they tell that the screen is busy.
    private static let controls: Set<String> = [
        "Button", "Link", "Switch", "Toggle", "CheckBox", "RadioButton", "TextField", "SecureTextField",
        "SearchField", "TextView", "Slider", "Stepper", "SegmentedControl", "Picker", "PickerWheel",
        "DatePicker", "MenuItem", "Tab", "TabBar", "Alert", "ActivityIndicator", "ProgressIndicator",
    ]
    private static let passive: Set<String> = ["TabBar", "Alert", "ActivityIndicator", "ProgressIndicator"]
    private static let toggles: Set<String> = ["Switch", "Toggle", "CheckBox", "RadioButton"]
    private static let shortTypes = [
        "StaticText": "Text", "NavigationBar": "Nav", "ActivityIndicator": "Spinner", "ProgressIndicator": "Progress",
    ]

    init() {}

    /// `dump` must already be corrected by `TapTargets`.
    init(dump: String) {
        let nodes = HierarchyNode.records(in: dump).compactMap(HierarchyNode.init(record:))
        let parents = HierarchyNode.parentIndices(nodes)
        frontApp = dump.range(of: #"Application bundle identifier: \S+"#, options: .regularExpression)
            .map { String(dump[$0].split(separator: " ").last ?? "") }
        showsAppCard = frontApp == Self.springBoard && nodes.contains { $0.identifier?.hasPrefix("card:") == true }
        hasElements = nodes.contains { $0.type != "Application" }
        name = Self.screenName(nodes, parents: parents)

        func ancestors(of index: Int) -> [Int] {
            var found: [Int] = []
            var current = parents[index]
            while let i = current {
                found.append(i)
                current = parents[i]
            }
            return found
        }

        /// Elements that got a line or were counted as hidden.
        var listed = Set<Int>()
        for (index, node) in nodes.enumerated() {
            let enclosing = ancestors(of: index)
            guard Self.isUseful(node), !enclosing.contains(where: { nodes[$0].type == "StatusBar" }) else { continue }
            let isHidden = node.hiddenBy != nil
            // A visible child of a row whose center is hidden can still be tapped. `Other` is never
            // marked as hidden, but it only repeats an element at the same point.
            let repeatsAncestor = enclosing.contains { i in
                listed.contains(i) && (nodes[i].hiddenBy == nil || isHidden || node.type == "Other")
                    && Self.isRepeat(node, of: nodes[i])
            }
            if repeatsAncestor { continue }
            if node.type == "Other", Self.hasDescendantSayingTheSame(index, in: nodes) { continue }
            listed.insert(index)
            if isHidden {
                hiddenCount += 1
                continue
            }
            if node.type == "ActivityIndicator", node.value != "0" { hasSpinner = true }
            if node.type == "Alert" { hasAlert = true }
            if Self.controls.contains(node.type), !Self.passive.contains(node.type) { hasControls = true }
            let line = Self.line(for: node)
            if !lines.contains(line) { lines.append(line) }
        }
    }

    /// Whether the tree after a gesture is probably too early to act on.
    func needsSecondSample(after previous: ScreenSummary?) -> Bool {
        self == previous || hasSpinner || showsAppCard || lines.isEmpty
    }

    /// The whole tool result. `previous` is the last screen of the same session.
    func text(fields: [(key: String, value: String)], previous: ScreenSummary?, targetBundleID: String?) -> String {
        var head = ["Screen: \(title)\(changeNote(since: previous))"]
        if let frontApp, frontApp == Self.springBoard {
            head.append("The app is not in front: SpringBoard is (Home Screen, app switcher or a system alert).")
        } else if let frontApp, let targetBundleID, !targetBundleID.isEmpty, frontApp != targetBundleID {
            head.append("The app is not in front: \(frontApp) is.")
        }
        head += fields.map { "\($0.key): \($0.value)" }

        var tail: [String] = []
        if hiddenCount > 0 { tail.append("(\(hiddenCount) hidden offscreen or under bars)") }
        if fields.contains(where: { $0.key == "unreadableOverlay" }) {
            // The overlay is why nothing is listed; its warning already says what to do.
        } else if !hasElements {
            tail.append("(no elements could be read: open hierarchyPath, or call observe again)")
        } else if lines.isEmpty {
            tail.append("(nothing labelled on screen: the app may still be loading; call observe again)")
        }

        let shown = fitting(Self.maxCharacters - (head + tail).reduce(0) { $0 + $1.count + 1 })
        if shown.count < lines.count {
            tail.append("(\(lines.count - shown.count) more lines omitted: search hierarchyPath for them)")
        }
        return (head + shown + tail).joined(separator: "\n")
    }

    /// The lines that fit, in screen order. When there are too many, other elements go first, then
    /// images, then text, so a control is only left out when nothing else is left to drop.
    private func fitting(_ budget: Int) -> [String] {
        var size = lines.reduce(0) { $0 + $1.count + 1 }
        guard size > budget else { return lines }
        let noteReserve = 80
        var dropped = Set<Int>()
        for prefix in ["Other ", "Image ", "Text ", ""] {
            for index in lines.indices.reversed() where !dropped.contains(index) && lines[index].hasPrefix(prefix) {
                if size <= budget - noteReserve { break }
                size -= lines[index].count + 1
                dropped.insert(index)
            }
        }
        return lines.indices.filter { !dropped.contains($0) }.map { lines[$0] }
    }

    private var title: String {
        Self.clean(name ?? (frontApp == Self.springBoard ? "SpringBoard" : "untitled"))
    }

    private func changeNote(since previous: ScreenSummary?) -> String {
        guard let previous else { return "" }
        if previous == self { return " (no change)" }
        return previous.title == title ? " (changed)" : " (was: \(previous.title))"
    }

    // MARK: - Rules

    private static func isUseful(_ node: HierarchyNode) -> Bool {
        let hasLabel = node.label?.contains { !$0.isWhitespace } ?? false
        switch node.type {
        case "Application", "Window", "StatusBar", "Toolbar", "ScrollView", "Table", "CollectionView", "WebView":
            return false
        case "NavigationBar":
            return true
        case "PageIndicator":
            return node.value != nil
        case "Other":
            return hasLabel && !isScrollBar(node)
        default:
            return hasLabel || controls.contains(node.type)
        }
    }

    /// Scroll bars are only recognisable by shape, because their label is localized: a thin strip
    /// with a percentage and no identifier.
    private static func isScrollBar(_ node: HierarchyNode) -> Bool {
        guard node.identifier == nil, node.value?.hasSuffix("%") == true, let frame = node.frame else { return false }
        return min(frame.width, frame.height) <= 30
    }

    /// Text and images repeat an enclosing element when its line already contains theirs. Another
    /// control does only when a tap on it is the very same tap, so different actions never merge.
    private static func isRepeat(_ node: HierarchyNode, of ancestor: HierarchyNode) -> Bool {
        let said = [ancestor.label, ancestor.value, ancestor.type == "NavigationBar" ? ancestor.identifier : nil].compactMap { $0 }
        func isSaid(_ text: String?) -> Bool {
            guard let text, !text.isEmpty else { return true }
            return said.contains { contains($0, text) }
        }
        guard isSaid(node.label) else { return false }
        if node.type == "StaticText" || node.type == "Image" {
            return isSaid(node.value)
        }
        let isSameKind = node.type == "Other" || (node.type == ancestor.type && node.value == ancestor.value)
        return isSameKind && isSaid(node.value) && node.hitPoint.map(coordinates) == ancestor.hitPoint.map(coordinates)
    }

    private static func hasDescendantSayingTheSame(_ index: Int, in nodes: [HierarchyNode]) -> Bool {
        let node = nodes[index]
        for child in nodes[(index + 1)...] {
            if child.indent <= node.indent { return false }
            if child.type != "Other", child.label == node.label, node.value == nil || node.value == child.value,
               child.hiddenBy == nil, isUseful(child) { return true }
        }
        return false
    }

    /// Whole words only, so `1` is not found in `15 reps`.
    private static func contains(_ text: String, _ part: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: part, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let joinsBefore = (before?.isWordCharacter ?? false) && (part.first?.isWordCharacter ?? false)
            let joinsAfter = (after?.isWordCharacter ?? false) && (part.last?.isWordCharacter ?? false)
            if !joinsBefore, !joinsAfter { return true }
            start = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func screenName(_ nodes: [HierarchyNode], parents: [Int?]) -> String? {
        func firstText(inside index: Int) -> String? {
            nodes[(index + 1)...].prefix { $0.indent > nodes[index].indent }
                .first { $0.type == "StaticText" && !($0.label ?? "").isEmpty }?.label
        }
        // The last bar is the frontmost one.
        for index in nodes.indices.reversed() where nodes[index].type == "NavigationBar" {
            if let name = nodes[index].identifier ?? firstText(inside: index), !name.isEmpty { return name }
        }
        for index in nodes.indices.reversed() where ["Alert", "Sheet"].contains(nodes[index].type) {
            if let name = nodes[index].label ?? firstText(inside: index), !name.isEmpty { return name }
        }
        return nil
    }

    private static func line(for node: HierarchyNode) -> String {
        var text = shortTypes[node.type] ?? node.type
        let label = node.label ?? ""
        // The generic "Tab Bar" label is localized and says no more than the type.
        if !label.isEmpty, node.type != "TabBar" { text += " '\(clean(label))'" }
        if let identifier = node.identifier, !identifier.isEmpty, identifier != label { text += " #\(clean(identifier))" }
        if label.isEmpty, let placeholder = node.placeholder, !placeholder.isEmpty {
            text += " placeholder '\(clean(placeholder))'"
        }
        if let value = node.value, !value.isEmpty, node.type != "ActivityIndicator",
           toggles.contains(node.type) || !contains(label, value) {
            text += " =\(clean(value))"
        }
        for flag in node.flags { text += " [\(flag == "Keyboard Focused" ? "Focused" : flag)]" }
        // There is nothing to tap on a tab bar itself, only on its buttons.
        if let point = node.hitPoint, node.type != "TabBar" { text += " @\(coordinates(point))" }
        return text
    }

    private static func coordinates(_ point: CGPoint) -> String {
        "\(Int(point.x.rounded())),\(Int(point.y.rounded()))"
    }

    /// One line per element: line breaks become spaces and very long text is cut.
    private static func clean(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > maxLabelCharacters ? flat.prefix(maxLabelCharacters) + "…" : flat
    }
}

/// A normalized `observe` or gesture result, with the dump it points to already summarized.
struct ScreenReading {
    let result: String
    /// The result's own fields. Known ones come first.
    private(set) var fields: [(key: String, value: String)] = []
    /// Nil when the result names no readable dump; then `result` is all there is to return.
    private(set) var screen: ScreenSummary?
    /// Process of the app the dump belongs to. Not part of the screen: a relaunch does not change it.
    private(set) var appPID: Int32?
    /// Whether `result` carries `unreadableOverlay`, or an overlay before it is not yet cleared.
    var overlayShown = false

    init(result: String) {
        self.result = result
        var found: [String: String] = [:]
        Self.collect(Self.json(result), into: &found)
        guard let path = found["hierarchyPath"],
              let dump = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let known = ["applicationState", "hierarchyPath", "screenshotPath"]
        fields = (known + found.keys.filter { !known.contains($0) }.sorted()).compactMap { key in
            found[key].map { (key, $0) }
        }
        screen = ScreenSummary(dump: dump)
        appPID = Self.appPID(in: dump)
    }

    static func appPID(in dump: String) -> Int32? {
        dump.range(of: #"Application, pid: \d+"#, options: .regularExpression)
            .flatMap { Int32(dump[$0].split(separator: " ").last ?? "") }
    }

    private static func json(_ text: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    /// Flattens nested objects and JSON strings, the two shapes results come in.
    private static func collect(_ value: Any?, into found: inout [String: String]) {
        if let array = value as? [Any] { array.forEach { collect($0, into: &found) } }
        guard let object = value as? [String: Any] else { return }
        for (key, child) in object.sorted(by: { $0.key < $1.key }) {
            if child is [String: Any] || child is [Any] {
                collect(child, into: &found)
            } else if let text = child as? String, let nested = json(text) as? [String: Any] {
                collect(nested, into: &found)
            } else if !(child is NSNull), found[key] == nil {
                found[key] = "\(child)"
            }
        }
    }
}

private extension Character {
    var isWordCharacter: Bool { isLetter || isNumber }
}
