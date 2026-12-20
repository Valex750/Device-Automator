import Foundation

/// Xcode often reports `applicationState: NotRun` even when the hierarchy dump
/// is a live app tree. Agents then call `install_and_run` and poison the session.
/// Also drops the artifact paths agents do not need, which are most of the result.
enum ObserveNormalization {
    /// `includeScreenshot` is true for `observe` only: a gesture result leaves out `screenshotPath`.
    static func rewrite(_ text: String, includeScreenshot: Bool) -> String {
        var overlayShown = false
        return rewrite(text, includeScreenshot: includeScreenshot, overlayShown: &overlayShown)
    }

    /// `overlayShown` says whether the previous result carried `unreadableOverlay`;
    /// it is updated from this result so the next one can say `overlayCleared`.
    static func rewrite(_ text: String, includeScreenshot: Bool, overlayShown: inout Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if looksLikeJSONObject(trimmed),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            if let string = serialize(rewriteValue(json, includeScreenshot: includeScreenshot, overlayShown: &overlayShown)) {
                return string
            }
        }
        return rewriteRawText(text)
    }

    private static func rewriteValue(_ value: Any, includeScreenshot: Bool, overlayShown: inout Bool) -> Any {
        if var dict = value as? [String: Any] {
            var overlay: UnreadableOverlay.Finding?
            var scan = UnreadableOverlay.Scan.noTree
            if let path = dict["hierarchyPath"] as? String,
               !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scan = UnreadableOverlay.scan(fileAt: path)
                if case .overlay(let finding) = scan { overlay = finding }
            }
            dict["logsPath"] = nil
            dict["thumbnailScreenshotPath"] = nil
            // The overlay can only be read from the screenshot, so a gesture keeps it then.
            if !includeScreenshot, overlay == nil { dict["screenshotPath"] = nil }
            for (key, nested) in dict {
                dict[key] = rewriteValue(nested, includeScreenshot: includeScreenshot, overlayShown: &overlayShown)
            }
            if let path = dict["hierarchyPath"] as? String,
               !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dict["hierarchyPath"] = TapTargets.adjustFile(atPath: path)
                switch scan {
                case .overlay(let finding):
                    dict["unreadableOverlay"] = UnreadableOverlay.warning(for: finding)
                    overlayShown = true
                case .clear where overlayShown:
                    dict["overlayCleared"] = UnreadableOverlay.clearedNotice
                    overlayShown = false
                case .clear, .noTree:
                    break
                }
            }
            if shouldSuppressNotRun(in: dict) {
                dict["applicationState"] = inferredState(in: dict)
            }
            return dict
        }
        if let array = value as? [Any] {
            return array.map { rewriteValue($0, includeScreenshot: includeScreenshot, overlayShown: &overlayShown) }
        }
        if let text = value as? String, looksLikeJSONObject(text) {
            if let data = text.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                if let string = serialize(rewriteValue(json, includeScreenshot: includeScreenshot, overlayShown: &overlayShown)) {
                    return string
                }
            }
            return rewriteRawText(text)
        }
        return value
    }

    /// Slashes stay unescaped so `hierarchyPath` can be copied straight into a search.
    private static func serialize(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasLiveApplication(in text: String) -> Bool {
        if text.range(of: #"Application,\s*pid:\s*[1-9]"#, options: .regularExpression) != nil {
            return true
        }
        // A hierarchyPath key with a non-blank value, not any mention of the word.
        if text.range(of: #"hierarchyPath"?[ \t]*[:=][ \t]*"?[ \t]*[^\s",}]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    private static func shouldSuppressNotRun(in dict: [String: Any]) -> Bool {
        guard let state = dict["applicationState"] as? String,
              state.compare("NotRun", options: .caseInsensitive) == .orderedSame else {
            return false
        }
        return hasHierarchyEvidence(dict)
    }

    private static func hasHierarchyEvidence(_ dict: [String: Any]) -> Bool {
        if let path = dict["hierarchyPath"] as? String,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let hierarchy = dict["hierarchy"] as? String, hasLiveApplication(in: hierarchy) { return true }
        for nested in dict.values {
            if let nestedDict = nested as? [String: Any], hasHierarchyEvidence(nestedDict) {
                return true
            }
            if let text = nested as? String, hasLiveApplication(in: text) {
                return true
            }
        }
        return false
    }

    private static func inferredState(in dict: [String: Any]) -> String {
        if let path = dict["hierarchyPath"] as? String,
           let contents = try? String(contentsOfFile: path, encoding: .utf8),
           hasLiveApplication(in: contents) {
            return "Running"
        }
        return "Running"
    }

    private static func rewriteRawText(_ text: String) -> String {
        guard text.localizedCaseInsensitiveContains("NotRun") else { return text }
        guard hasLiveApplication(in: text) else { return text }
        return text.replacingOccurrences(
            of: #""applicationState"\s*:\s*"NotRun""#,
            with: "\"applicationState\":\"Running\"",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func looksLikeJSONObject(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first == "{" && trimmed.last == "}"
    }
}
