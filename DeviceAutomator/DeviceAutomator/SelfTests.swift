import CoreGraphics
import Darwin
import Foundation

enum SelfTests {
    static func run() throws {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }

        var minted = Set<String>()
        for _ in 0..<20 {
            let id = SessionIdentity.mint(excluding: minted)
            expect(!id.isEmpty, "minted identifier should not be empty")
            expect(id != "default", "must never mint 'default'")
            expect(id != "Device Automator", "must never mint the bare leftover name")
            expect(id.hasPrefix("Device Automator "), "identifier should be Title Case with unique suffix: \(id)")
            expect(!minted.contains(id), "minted identifiers must be unique: \(id)")
            minted.insert(id)
        }

        expect(
            SessionFailure.classify("This session identifier is currently in use or was recently used. To recover, try a different one.") == .identifierInUse,
            "in-use classification"
        )
        expect(
            SessionFailure.classify("Session not found. It may have already been closed, or the identifier is wrong") == .sessionNotFound,
            "session-not-found classification"
        )
        expect(SessionFailure.classify("IDEKit.IDEStatefulActionError") == .statefulAction, "stateful classification")
        expect(
            SessionFailure.classify("Xcode started a device session but returned no session key.") == .missingKey,
            "missing-key classification"
        )
        expect(SessionFailure.isRecoverableStartFailure("currently in use or was recently used"), "in-use is recoverable")

        let inUseResult: [String: Any] = [
            "isError": true,
            "content": [[
                "type": "text",
                "text": "This session identifier is currently in use or was recently used.",
            ]],
        ]
        expect(!MCPResult.isUnavailable(inUseResult), "identifier-in-use must not look like a missing tool")
        expect(
            MCPResult.isUnavailable([
                "isError": true,
                "content": [["type": "text", "text": "Tool 'XcodeListWorkspaces' is not enabled."]],
            ]),
            "not-enabled is unavailable"
        )

        let liveJSON = """
        {"applicationState":"NotRun","hierarchyPath":"/tmp/hierarchy.txt","pid":62609}
        """
        let rewritten = ObserveNormalization.rewrite(liveJSON, includeScreenshot: true)
        expect(rewritten.contains("\"applicationState\" : \"Running\"") || rewritten.contains("\"applicationState\":\"Running\""), "NotRun with hierarchyPath becomes Running: \(rewritten)")
        expect(!rewritten.localizedCaseInsensitiveContains("NotRun"), "rewritten live observe must not say NotRun")

        let liveTree = """
        {"applicationState":"NotRun","hierarchy":"Application, pid: 62609, label: 'MyApp'"}
        """
        let treeRewritten = ObserveNormalization.rewrite(liveTree, includeScreenshot: true)
        expect(!treeRewritten.localizedCaseInsensitiveContains("NotRun"), "live hierarchy text must not stay NotRun: \(treeRewritten)")

        let actuallyNotRun = """
        {"applicationState":"NotRun"}
        """
        expect(
            ObserveNormalization.rewrite(actuallyNotRun, includeScreenshot: true).contains("NotRun"),
            "NotRun without hierarchy evidence is kept"
        )

        expect(ObserveNormalization.hasLiveApplication(in: "Application, pid: 62609, label: 'MyApp'"), "pid evidence")
        expect(!ObserveNormalization.hasLiveApplication(in: "Observe failed: missing hierarchyPath"), "a bare hierarchyPath mention is not evidence")
        expect(!ObserveNormalization.hasLiveApplication(in: #"{"hierarchyPath":"","applicationState":"NotRun"}"#), "an empty hierarchyPath is not evidence")
        expect(ObserveNormalization.hasLiveApplication(in: #"{"hierarchyPath" : "/tmp/h.txt"}"#), "a hierarchyPath value is evidence")
        expect(
            ObserveNormalization.rewrite(#"{"applicationState":"NotRun","hierarchyPath":"   "}"#, includeScreenshot: true).contains("NotRun"),
            "a whitespace-only hierarchyPath keeps NotRun"
        )
        expect(!ObserveNormalization.hasLiveApplication(in: "Application, pid: 0, label: 'None'"), "pid 0 is not live")

        // Same shape and path length as a real result; slashes arrive escaped.
        let artifacts = "/var/folders/ab/c01d23e4567_fg89hij0k1lmno2p0000gn/T/ActionArtifacts/default/DeviceInteractionSynthesize/Device Automator 0A1B2C3D-10_20_30_405"
        let escapedArtifacts = artifacts.replacingOccurrences(of: "/", with: #"\/"#)
        let fullResult = """
        {"applicationState":"Running","hierarchyPath":"\(escapedArtifacts)-hierarchy.txt","logsPath":"\(escapedArtifacts)-logs.txt","screenshotPath":"\(escapedArtifacts)-screenshot.png","thumbnailScreenshotPath":"\(escapedArtifacts)-thumbnailScreenshot.png"}
        """
        let gestureResult = ObserveNormalization.rewrite(fullResult, includeScreenshot: false)
        let gestureFields = (try? JSONSerialization.jsonObject(with: Data(gestureResult.utf8))) as? [String: String]
        expect(
            gestureFields == ["applicationState": "Running", "hierarchyPath": "\(artifacts)-hierarchy.txt"],
            "a gesture returns only the state and hierarchyPath: \(gestureResult)"
        )
        expect(gestureResult.contains("\"\(artifacts)-hierarchy.txt\""), "hierarchyPath is usable as printed: \(gestureResult)")
        expect(gestureResult.count < 300, "a gesture result stays under 300 characters: \(gestureResult.count)")
        let observeResult = ObserveNormalization.rewrite(fullResult, includeScreenshot: true)
        let observeFields = (try? JSONSerialization.jsonObject(with: Data(observeResult.utf8))) as? [String: String]
        expect(
            observeFields == [
                "applicationState": "Running",
                "hierarchyPath": "\(artifacts)-hierarchy.txt",
                "screenshotPath": "\(artifacts)-screenshot.png",
            ],
            "observe also keeps screenshotPath: \(observeResult)"
        )

        // The same result as a JSON string inside another object.
        if let wrapped = try? JSONSerialization.data(withJSONObject: ["type": "result", "data": fullResult]) {
            for includeScreenshot in [false, true] {
                let outer = ObserveNormalization.rewrite(String(decoding: wrapped, as: UTF8.self), includeScreenshot: includeScreenshot)
                let outerFields = (try? JSONSerialization.jsonObject(with: Data(outer.utf8))) as? [String: String]
                let innerFields = (try? JSONSerialization.jsonObject(with: Data((outerFields?["data"] ?? "").utf8))) as? [String: String]
                expect(innerFields == (includeScreenshot ? observeFields : gestureFields), "a nested result is slimmed too: \(outer)")
                expect(outer.contains("\(artifacts)-hierarchy.txt"), "a nested hierarchyPath is usable as printed: \(outer)")
            }
        } else {
            expect(false, "could not build the nested fixture")
        }

        // A Passwords sheet as Xcode dumps it: SpringBoard, bare Others under a status bar.
        let overlay = """
        Application bundle identifier: com.apple.springboard
        Application UI orientation: Portrait
        Application, pid: 23881, label: ' '
         Window, {{0.0, 0.0}, {402.0, 874.0}}, identifier: 'SBTransientOverlayWindow', hitPoint: {201.0, 437.0}
          Other, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
           StatusBar, {{0.0, 0.0}, {402.0, 54.0}}, hitPoint: {201.0, 27.0}
            StaticText, {{58.0, 21.7}, {47.7, 21.7}}, label: '12:36', hitPoint: {81.8, 32.5}
           Other, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
            Other, {{0.0, 0.0}, {804.0, 1748.0}}, hitPoint: {201.0, 437.0}
        """
        let finding = UnreadableOverlay.detect(in: overlay)
        expect(finding?.window == "SBTransientOverlayWindow", "bare SpringBoard overlay is unreadable: \(String(describing: finding))")
        expect(finding?.size == CGSize(width: 402, height: 874), "overlay size comes from its Window frame")
        let alert = overlay.replacingOccurrences(
            of: "    Other, {{0.0, 0.0}, {804.0, 1748.0}}",
            with: "    Button, {{20.0, 780.0}, {362.0, 50.0}}, label: 'Allow'"
        )
        expect(UnreadableOverlay.detect(in: alert) == nil, "a SpringBoard alert with readable buttons is not flagged")
        let appTree = """
        Application bundle identifier: com.example.app
        Application, pid: 62609, label: 'MyApp'
         Window, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
          Button, {{20.0, 100.0}, {100.0, 44.0}}, label: 'Log In', hitPoint: {70.0, 122.0}
         Window, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
          Other, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
        """
        expect(UnreadableOverlay.detect(in: appTree) == nil, "an app's own empty spare window is not flagged")
        expect(
            UnreadableOverlay.detect(in: " Other, {{0.0, 0.0}, {10.0, 10.0}}, isRemoteLeafPlaceholder: true") != nil,
            "Xcode's remote placeholder marker is flagged"
        )

        let dumps = FileManager.default.temporaryDirectory.appendingPathComponent("device-automator-selftest-\(getpid())")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dumps) }
        let overlayFile = dumps.appendingPathComponent("overlay-hierarchy.txt")
        let appFile = dumps.appendingPathComponent("app-hierarchy.txt")
        try overlay.write(to: overlayFile, atomically: true, encoding: .utf8)
        try appTree.write(to: appFile, atomically: true, encoding: .utf8)
        var overlayShown = false
        let warned = ObserveNormalization.rewrite(#"{"hierarchyPath":"\#(overlayFile.path)"}"#, includeScreenshot: true, overlayShown: &overlayShown)
        expect(warned.contains("unreadableOverlay") && overlayShown, "an overlay tree carries unreadableOverlay: \(warned)")
        let missingFile = dumps.appendingPathComponent("missing-hierarchy.txt").path
        expect(UnreadableOverlay.scan(fileAt: missingFile) == .noTree, "a missing dump is a read failure, not clear")
        let emptyFile = dumps.appendingPathComponent("empty-hierarchy.txt")
        let partialFile = dumps.appendingPathComponent("partial-hierarchy.txt")
        try "".write(to: emptyFile, atomically: true, encoding: .utf8)
        try "Device orientation: Unknown\n------------------------\nApplication bundle identifier: com.example.app\n"
            .write(to: partialFile, atomically: true, encoding: .utf8)
        expect(UnreadableOverlay.scan(fileAt: appFile.path) == .clear, "a dump with an Application and a Window is clear")
        for file in [emptyFile, partialFile] {
            expect(UnreadableOverlay.scan(fileAt: file.path) == .noTree, "\(file.lastPathComponent) is not clear")
            let rewritten = ObserveNormalization.rewrite(#"{"hierarchyPath":"\#(file.path)"}"#, includeScreenshot: true, overlayShown: &overlayShown)
            expect(
                !rewritten.contains("overlayCleared") && overlayShown,
                "\(file.lastPathComponent) during an overlay does not clear it: \(rewritten)"
            )
        }
        let unread = ObserveNormalization.rewrite(#"{"hierarchyPath":"\#(missingFile)"}"#, includeScreenshot: true, overlayShown: &overlayShown)
        expect(
            !unread.contains("overlayCleared") && !unread.contains("unreadableOverlay") && overlayShown,
            "an unreadable dump during an overlay neither clears nor re-warns: \(unread)"
        )
        let cleared = ObserveNormalization.rewrite(#"{"hierarchyPath":"\#(appFile.path)"}"#, includeScreenshot: true, overlayShown: &overlayShown)
        expect(cleared.contains("overlayCleared") && !overlayShown, "the first tree after an overlay carries overlayCleared: \(cleared)")
        let quiet = ObserveNormalization.rewrite(#"{"hierarchyPath":"\#(appFile.path)"}"#, includeScreenshot: true, overlayShown: &overlayShown)
        expect(!quiet.contains("overlayCleared") && !quiet.contains("unreadableOverlay"), "later trees carry neither field")

        // A gesture drops screenshotPath, except while an overlay is up: it is the only way to read it.
        var gestureOverlay = false
        let overlayGesture = ObserveNormalization.rewrite(
            #"{"hierarchyPath":"\#(overlayFile.path)","screenshotPath":"/tmp/shot.png"}"#,
            includeScreenshot: false, overlayShown: &gestureOverlay
        )
        expect(overlayGesture.contains(#""screenshotPath" :"#) && gestureOverlay, "a gesture keeps screenshotPath during an overlay: \(overlayGesture)")
        let clearGesture = ObserveNormalization.rewrite(
            #"{"hierarchyPath":"\#(appFile.path)","screenshotPath":"/tmp/shot.png"}"#,
            includeScreenshot: false, overlayShown: &gestureOverlay
        )
        expect(
            !clearGesture.contains(#""screenshotPath" :"#) && clearGesture.contains("overlayCleared"),
            "a gesture drops screenshotPath again once the overlay is cleared: \(clearGesture)"
        )
        let overlayReading = ScreenReading(result: warned)
        let overlayText = overlayReading.screen?.text(fields: overlayReading.fields, previous: nil, targetBundleID: "com.example.app") ?? ""
        expect(overlayText.contains("unreadableOverlay: "), "the screen text carries the overlay warning: \(overlayText)")
        expect(!overlayText.contains("still be loading"), "an overlay is not reported as a loading screen: \(overlayText)")

        let twoWindows = """
        * tabIdentifier: windowtab1, workspacePath: /Users/me/Other/Other.xcodeproj
        * tabIdentifier: windowtab2, workspacePath: /Users/me/App/App.xcodeproj
        """
        expect(
            MCPResult.matchingIdentifier(in: twoWindows, pathHint: "/Users/me/App/App.xcodeproj") == "windowtab2",
            "workspace match uses the identifier from the matching window"
        )
        expect(
            MCPResult.matchingIdentifier(in: twoWindows, pathHint: "/Users/me/Missing/Missing.xcodeproj") == nil,
            "no match across several windows returns nil"
        )
        expect(
            MCPResult.matchingIdentifier(
                in: "tabIdentifier: windowtab1, workspacePath: /x/y.xcodeproj",
                pathHint: "/Users/me/App/App.xcodeproj"
            ) == nil,
            "a single window reporting a different workspace path is rejected"
        )
        expect(
            MCPResult.matchingIdentifier(in: "tabIdentifier: windowtab1", pathHint: "/Users/me/App/App.xcodeproj") == "windowtab1",
            "a single window with no path data is still used"
        )
        let jsonWindows: [String: Any] = ["content": [["type": "text", "text": """
        {"windows":[{"tabIdentifier":"a","workspacePath":"/p/One.xcodeproj"},{"tabIdentifier":"b","workspacePath":"/p/Two/Two.xcodeproj"}]}
        """]]]
        expect(
            MCPResult.matchingIdentifier(in: jsonWindows, pathHint: "/p/Two/Two.xcodeproj") == "b",
            "JSON workspace records match per record"
        )

        let menuPickerRow = """
                        Other, {{23.4, 521.0}, {355.3, 49.9}}, hitPoint: {201.0, 545.9}
                         Button, {{38.7, 529.6}, {324.5, 33.0}}, label: 'Muscle Group, All Muscles', hitPoint: {201.0, 546.1}
                          StaticText, {{264.7, 536.3}, {82.9, 19.5}}, label: 'All Muscles', hitPoint: {306.1, 546.1}
                         StaticText, {{38.7, 536.2}, {102.1, 19.5}}, label: 'Muscle Group', hitPoint: {89.8, 545.9}
                         Button, {{23.4, 793.7}, {355.3, 49.9}}, label: 'Clear All Filters', hitPoint: {201.0, 818.6}
                          StaticText, {{140.0, 808.0}, {122.0, 20.0}}, label: 'Clear All Filters', hitPoint: {201.0, 818.0}
                        Cell, {{23.4, 587.9}, {355.3, 38.7}}, hitPoint: {201.0, 607.2}
                         Other, {{23.4, 587.9}, {355.3, 38.7}}, hitPoint: {201.0, 607.2}
                        Button, {{10.0, 900.0}, {40.0, 40.0}}, identifier: 'plus', hitPoint: {30.0, 920.0}
                        Switch, {{23.4, 710.1}, {355.3, 49.9}}, label: 'Show Favorites Only', value: 0, hitPoint: {201.0, 735.1}
                         StaticText, {{38.7, 725.3}, {148.2, 19.5}}, label: 'Show Favorites Only', hitPoint: {112.8, 735.1}
                         Switch, {{304.7, 721.7}, {60.5, 26.9}}, value: 0, hitPoint: {334.9, 735.1}
        """
        let adjustedTree = TapTargets.adjust(menuPickerRow).components(separatedBy: "\n")
        expect(
            adjustedTree[1].contains("hitPoint: {306.1, 546.1}, boxCenter: {201.0, 546.1}"),
            "menu Picker row Button moves onto its value text: \(adjustedTree[1])"
        )
        expect(adjustedTree[4].hasSuffix("hitPoint: {201.0, 818.6}"), "a Button whose center hits its label is unchanged")
        expect(adjustedTree[6].hasSuffix("hitPoint: {201.0, 607.2}"), "a Cell covered by a child is unchanged")
        expect(adjustedTree[8].hasSuffix("hitPoint: {30.0, 920.0}"), "a Button with no children is unchanged")
        expect(
            adjustedTree[9].contains("hitPoint: {334.9, 735.1}, boxCenter: {201.0, 735.1}"),
            "a List Toggle row moves onto its inner Switch, not its label: \(adjustedTree[9])"
        )
        expect(adjustedTree[11].hasSuffix("hitPoint: {334.9, 735.1}"), "the inner Switch itself is unchanged")
        expect(
            TapTargets.adjust(menuPickerRow).components(separatedBy: "boxCenter").count == 3,
            "only the dead-center Button and Switch are rewritten"
        )

        let rowsWithMenus = TapTargets.adjust("""
         Button, {{0.0, 0.0}, {400.0, 70.0}}, label: 'First, Big', hitPoint: {200.0, 35.0}
          Image, {{10.0, 10.0}, {50.0, 50.0}}, label: 'icon', hitPoint: {35.0, 35.0}
          StaticText, {{70.0, 10.0}, {90.0, 20.0}}, label: 'First', hitPoint: {115.0, 20.0}
          Button, {{70.0, 40.0}, {120.0, 20.0}}, label: 'Kind: A', hitPoint: {130.0, 50.0}
           Button, {{70.0, 40.0}, {120.0, 20.0}}, hitPoint: {130.0, 50.0}
         Button, {{0.0, 100.0}, {400.0, 70.0}}, label: 'Second', hitPoint: {200.0, 135.0}
          StaticText, {{70.0, 110.0}, {90.0, 20.0}}, label: 'Second', hitPoint: {115.0, 120.0}
          Button, {{70.0, 125.0}, {180.0, 20.0}}, label: 'Kind: B', hitPoint: {160.0, 135.0}
         Button, {{0.0, 200.0}, {400.0, 40.0}}, label: 'Set 1, 5 kg', hitPoint: {200.0, 220.0}
          Image, {{190.0, 210.0}, {20.0, 20.0}}, label: 'Trash', hitPoint: {200.0, 220.0}
          Button, {{0.0, 200.0}, {400.0, 40.0}}, label: '1, 5 kg, next', hitPoint: {200.0, 220.0}
         Button, {{0.0, 300.0}, {400.0, 40.0}}, label: 'Theme, Dark', hitPoint: {200.0, 320.0}
          StaticText, {{10.0, 310.0}, {60.0, 20.0}}, label: 'Theme', hitPoint: {40.0, 320.0}
          Button, {{330.0, 310.0}, {60.0, 20.0}}, label: 'Dark', hitPoint: {360.0, 320.0}
         Button, {{0.0, 400.0}, {400.0, 40.0}}, label: 'Only', hitPoint: {200.0, 420.0}
          Button, {{330.0, 410.0}, {60.0, 20.0}}, label: 'Info', hitPoint: {360.0, 420.0}
        """).components(separatedBy: "\n")
        expect(rowsWithMenus[0].contains("hitPoint: {35.0, 35.0}, boxCenter"), "a row does not take the point of a control with another action: \(rowsWithMenus[0])")
        expect(rowsWithMenus[5].contains("hitPoint: {115.0, 120.0}, boxCenter"), "a center on such a control moves off it: \(rowsWithMenus[5])")
        expect(rowsWithMenus[8].hasSuffix("hitPoint: {200.0, 220.0}"), "a full-size inner button is the row itself: \(rowsWithMenus[8])")
        expect(rowsWithMenus[11].contains("hitPoint: {360.0, 320.0}, boxCenter"), "an inner button the row names is still preferred: \(rowsWithMenus[11])")
        expect(rowsWithMenus[14].hasSuffix("hitPoint: {200.0, 420.0}"), "with only another control inside, the center stays: \(rowsWithMenus[14])")

        let scrolledList = """
         Window, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
          Toolbar, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
          Other, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
           NavigationBar, {{0.0, 62.0}, {402.0, 54.0}}, identifier: 'Exercise Library', hitPoint: {201.0, 89.0}
            Button, {{15.9, 62.0}, {44.2, 44.0}}, identifier: 'BackButton', label: 'Back', hitPoint: {38.0, 84.0}
           Button, {{151.0, 58.0}, {100.0, 24.0}}, label: 'Sheet Grabber', hitPoint: {201.0, 70.0}
           ScrollView, {{0.0, 0.0}, {402.0, 874.0}}, hitPoint: {201.0, 437.0}
            Button, {{16.0, -45.7}, {370.0, 68.0}}, label: 'Dumbbell Bench Press, Dumbbell', hitPoint: {201.0, 11.2}
             Image, {{28.0, -33.7}, {44.0, 44.0}}, label: 'chest', hitPoint: {50.0, 5.2}
            Button, {{16.0, 486.3}, {370.0, 68.0}}, label: 'Pec Deck, Cable', hitPoint: {201.0, 520.3}
             Image, {{28.0, 498.3}, {44.0, 44.0}}, label: 'chest', hitPoint: {50.0, 520.3}
            Button, {{16.0, 769.3}, {370.0, 68.0}}, label: 'Barbell Shrugs, Barbell', hitPoint: {201.0, 803.3}
             Image, {{28.0, 781.3}, {44.0, 44.0}}, label: 'shoulders', hitPoint: {50.0, 803.3}
            StaticText, {{84.0, 874.0}, {31.0, 13.3}}, label: 'Cable', hitPoint: {99.5, 874.5}
           TabBar, {{0.0, 791.0}, {402.0, 83.0}}, label: 'Tab Bar', hitPoint: {201.0, 832.5}
            Button, {{110.7, 795.0}, {95.0, 54.0}}, label: 'Exercises', hitPoint: {158.2, 822.0}
        """
        let scrolled = TapTargets.adjust(scrolledList).components(separatedBy: "\n")
        expect(
            scrolled[7].hasSuffix("hitPoint: {201.0, 11.2}, hiddenBy: NavigationBar"),
            "a row scrolled under the NavigationBar is not moved onto a hidden child and is marked: \(scrolled[7])"
        )
        expect(scrolled[8].hasSuffix("hiddenBy: NavigationBar"), "a child under the NavigationBar is marked")
        expect(
            scrolled[9].hasSuffix("hitPoint: {50.0, 520.3}, boxCenter: {201.0, 520.3}"),
            "a visible dead-center row still moves onto its icon: \(scrolled[9])"
        )
        expect(
            scrolled[11].hasSuffix("hitPoint: {201.0, 803.3}, hiddenBy: TabBar"),
            "a row under the TabBar keeps its hitPoint and is marked: \(scrolled[11])"
        )
        expect(scrolled[13].hasSuffix("hiddenBy: offscreen"), "a point below the window is offscreen: \(scrolled[13])")
        expect(!scrolled[4].contains("hiddenBy"), "a bar's own buttons are not hidden by it")
        expect(!scrolled[5].contains("hiddenBy"), "a non-scrolling control over the NavigationBar is not hidden")
        expect(!scrolled[15].contains("hiddenBy"), "tab bar buttons are not hidden")
        expect(
            !scrolled[9].contains("hiddenBy"),
            "a full-screen Toolbar hosting view does not count as a bar: \(scrolled[9])"
        )

        expect(EngineDaemon.isVersion("0.2.10", newerThan: "0.2.9"), "versions compare numerically")
        expect(EngineDaemon.isVersion("0.3", newerThan: "0.2.9"), "a shorter newer version wins")
        expect(!EngineDaemon.isVersion("0.2.8", newerThan: "0.2.9"), "an older version is not newer")
        expect(!EngineDaemon.isVersion("0.2.9", newerThan: "0.2.9.0"), "equal versions are not newer")

        func displays(_ rows: String) -> String { #"{"result":{"displays":[\#(rows)]}}"# }
        let coverLit = #"{"active":true,"primary":true,"uniqueId":"COVER"}"#
        let coverOff = #"{"active":false,"primary":true,"uniqueId":"COVER"}"#
        let innerLit = #"{"active":true,"primary":false,"uniqueId":"INNER"}"#
        let innerOff = #"{"active":false,"primary":false,"uniqueId":"INNER"}"#
        expect(
            DeviceControl.parseActiveDisplayID(displays("\(coverLit),\(innerOff)")) == "COVER",
            "a folded Duo captures the lit cover display"
        )
        expect(
            DeviceControl.parseActiveDisplayID(displays("\(coverOff),\(innerLit)")) == "INNER",
            "an unfolded Duo captures the lit inner display even when it is not primary"
        )
        expect(
            DeviceControl.parseActiveDisplayID(displays("\(innerLit),\(coverLit)")) == "COVER",
            "with two lit displays the primary wins"
        )
        expect(
            DeviceControl.parseActiveDisplayID(displays("\(coverOff),\(innerOff)")) == nil,
            "no active display leaves the choice to devicectl"
        )
        expect(
            DeviceControl.parseActiveDisplayID(displays(coverLit)) == nil,
            "a single display needs no override"
        )
        expect(DeviceControl.parseActiveDisplayID("not json") == nil, "malformed output falls back to devicectl")
        expect(DeviceControl.parseActiveDisplayID(#"{"result":{}}"#) == nil, "a missing display list falls back to devicectl")

        expect(FoldControl.parsePosition("closed") == 0, "closed is hinge 0")
        expect(FoldControl.parsePosition(" Open ") == 1, "open is hinge 1, ignoring case and spaces")
        expect(abs((FoldControl.parsePosition("book") ?? 0) - 0.5556) < 0.0001, "book is about 100 of 180 degrees")
        expect(FoldControl.parsePosition("0.25") == 0.25, "a number in range is taken as is")
        for bad in ["1.5", "-0.1", "nan", "inf", "wide", ""] {
            expect(FoldControl.parsePosition(bad) == nil, "'\(bad)' is not a hinge position")
        }

        let duoJSON = #"""
        {"result":{"displays":[
        {"active":true,"primary":true,"uniqueId":"COVER","nativeSize":[1398,2034],"type":{"integrated":{}}},
        {"active":false,"primary":false,"uniqueId":"INNER","nativeSize":[2007,2853],"type":{"integrated":{}}},
        {"active":false,"primary":false,"uniqueId":"EXT","nativeSize":[1920,1080],"type":{"external":{}}}]}}
        """#
        let duo = DeviceControl.parseDisplays(duoJSON)
        expect(duo.count == 3, "all display rows are parsed")
        expect(duo.filter(\.integrated).count == 2, "external displays are not built-in")
        expect(duo.first?.width == 1398 && duo.first?.height == 2034, "native size is parsed")
        expect(FoldControl.litDisplayDescription(duo) == "cover (1398x2034)", "the smaller built-in display is the cover")
        let duoInnerLit = duo.map { row -> DisplayInfo in
            var row = row
            row.active = row.uniqueId == "INNER"
            return row
        }
        expect(FoldControl.litDisplayDescription(duoInnerLit) == "inner (2007x2853)", "the larger built-in display is the inner one")
        expect(
            FoldControl.litDisplayDescription(duo.map { var row = $0; row.active = false; return row }) == "none reported",
            "no lit display is reported as such"
        )
        let bookMessage = FoldControl.unavailableMessage(position: "Book", target: FoldControl.bookPosition, displays: duo)
        expect(bookMessage.contains("Requested: book (hinge 0.56)."), "a named position is echoed with its hinge value: \(bookMessage)")
        expect(bookMessage.contains("Lit display now: cover (1398x2034)."), "the lit display is reported")
        expect(bookMessage.contains("Nothing was changed."), "the message says nothing changed")
        expect(
            FoldControl.unavailableMessage(position: "0.3", target: 0.3, displays: duo).contains("Requested: hinge 0.30."),
            "a numeric position is echoed as a hinge value"
        )
        expect(
            FoldControl.unavailableMessage(position: nil, target: nil, displays: duo).contains("Requested: swap to the other display."),
            "no position means swap displays"
        )
        expect(
            FoldControl.notFoldableMessage(device: "X", displays: []).contains("could not list the displays"),
            "an unreadable display list is explained"
        )
        expect(
            FoldControl.notFoldableMessage(device: "X", displays: [duo[0]]).contains("not a foldable"),
            "a single-display device is not a foldable"
        )
        do {
            _ = try FoldControl.setFold(device: "no-such-device", position: "sideways")
            expect(false, "an invalid position must throw")
        } catch {
            expect(
                error.localizedDescription.hasPrefix("Invalid position 'sideways'."),
                "an invalid position is rejected before any device call: \(error.localizedDescription)"
            )
        }

        let rejection = #"{"data":"Cannot select specified device. To recover, pick from a list of eligible devices:\nname: iPhone 18 Pro","type":"error"}"#
        expect(SessionFailure.classify(rejection) == .deviceRejected, "Xcode refusing the device is its own failure")
        expect(!SessionFailure.isRecoverableStartFailure(rejection), "a rejected device is not retried with new identifiers")
        expect(
            SessionFailure.classify("The device you are targeting is not supported for Device Interaction. Supported: iOS") == .deviceRejected,
            "an unsupported current device is a rejection"
        )
        expect(
            SessionFailure.classify("This session identifier is currently in use") == .identifierInUse,
            "identifier-in-use is unchanged"
        )

        // The exact texts Xcode and mcpbridge send.
        let expired = #"{"data":"Session with that key doesn't exist. To recover, start a new session by calling DeviceInteractionStartWorkspaceSession","type":"error"}"#
        let unreachable = "The Xcode this bridge is pinned to (pid 4242) is no longer reachable. Restart this MCP connection."
        let mismatch = #"{"data":"Target device doesn't match the requested session, likely modified by a concurrent agent. To recover, close the session and start a new one for that device.","type":"error"}"#
        expect(SessionFailure.classify(expired) == .sessionNotFound, "an expired session key is session-not-found")
        expect(SessionFailure.classify(unreachable) == .bridgeLost, "a pinned Xcode that quit is a lost bridge")
        expect(SessionFailure.classify(mismatch) == .deviceMismatch, "a session for another device is a mismatch")
        expect(SessionFailure.classify("Xcode MCP is not connected. Open Xcode and enable Intelligence → Allow external agents.") == .bridgeLost, "a dead bridge process is a lost bridge")
        for text in ["Xcode MCP closed the connection.", "Xcode MCP timed out after 90s.", "Xcode MCP read failed (5)."] {
            expect(SessionFailure.classify(text) == .interrupted, "a request cut off mid-call is interrupted: \(text)")
        }
        let launchMissing = #"{"type":"error","data":"Launch session has not been found. Make sure the project builds."}"#
        expect(SessionFailure.classify(launchMissing) == .other, "a missing launch session is not a missing DeviceInteraction session")
        expect(SessionFailure.isRecoverableStartFailure(mismatch), "a mismatch is cured by a new session")
        expect(!SessionFailure.isRecoverableStartFailure(unreachable), "new identifiers cannot revive a lost Xcode")

        for text in [expired, unreachable, mismatch] {
            let kind = SessionFailure.classify(text)
            expect(SessionFailure.recovery(for: kind, command: "t 10 20") == .resend, "a gesture that never reached the app is resent: \(kind)")
            expect(SessionFailure.recovery(for: kind, command: "") == .resend, "observe is resent: \(kind)")
        }
        for kind in [SessionFailureKind.interrupted, .statefulAction, .identifierInUse] {
            expect(SessionFailure.recovery(for: kind, command: "t 10 20") == .observeOnly, "a gesture that may have landed is never resent: \(kind)")
            expect(SessionFailure.recovery(for: kind, command: "") == .resend, "observe is always safe to repeat: \(kind)")
        }
        for kind in [SessionFailureKind.other, .deviceRejected, .missingKey] {
            expect(SessionFailure.recovery(for: kind, command: "") == .none, "an unrelated failure is reported: \(kind)")
        }
        expect(
            SessionFailure.installFallbackNote(for: .sessionNotFound)
                == "Session had expired; rebuilt with xcodebuild.",
            "an expired session gives one short install line"
        )
        for kind in [SessionFailureKind.deviceMismatch, .bridgeLost, .interrupted] {
            let note = SessionFailure.installFallbackNote(for: kind)
            expect(note != nil && note?.contains("\n") == false, "a finished session gives one short install line: \(kind)")
        }
        expect(SessionFailure.installFallbackNote(for: .other) == nil, "an unrecognised install failure keeps its full text")

        expect(InteractionEngine.isLive(hasKey: true, bridgeRunning: true, xcodePID: getpid()), "a session in a running Xcode is live")
        expect(InteractionEngine.isLive(hasKey: true, bridgeRunning: true, xcodePID: nil), "a headless Xcode is trusted until it errors")
        expect(!InteractionEngine.isLive(hasKey: true, bridgeRunning: false, xcodePID: nil), "a dead bridge has no live session")
        expect(!InteractionEngine.isLive(hasKey: false, bridgeRunning: true, xcodePID: nil), "no key means no session")
        let quit = Process()
        quit.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        if (try? quit.run()) != nil {
            quit.waitUntilExit()
            expect(!InteractionEngine.isLive(hasKey: true, bridgeRunning: true, xcodePID: quit.processIdentifier), "a session dies with its Xcode even while mcpbridge runs")
        }

        let twoSims = [
            DeviceSummary(name: "Phone A", identifier: "AAAA", udid: "AAAA"),
            DeviceSummary(name: "Phone B", identifier: "BBBB", udid: "BBBB"),
            DeviceSummary(name: "Twin", identifier: "CCCC", udid: "CCCC"),
            DeviceSummary(name: "Twin", identifier: "DDDD", udid: "DDDD"),
        ]
        expect(DeviceSummary.sameDevice("aaaa", "AAAA", in: []), "a device selector ignores case")
        expect(DeviceSummary.sameDevice("Phone A", "AAAA", in: twoSims), "a name and a UDID can name one device")
        expect(!DeviceSummary.sameDevice("AAAA", "BBBB", in: twoSims), "two UDIDs are two devices")
        expect(!DeviceSummary.sameDevice("Twin", "CCCC", in: twoSims), "a shared name does not identify a device")
        expect(!DeviceSummary.sameDevice("X", "Y", in: twoSims), "unknown devices are not the same device")

        let xcode270 = XcodeInstall(appPath: "/Applications/Xcode.app", iosVersion: "27.0", runningPID: nil)
        let xcode271 = XcodeInstall(appPath: "/Applications/Xcode_27.1.app", iosVersion: "27.1", runningPID: 4242)
        let xcode280 = XcodeInstall(appPath: "/Applications/Xcode-beta.app", iosVersion: "28.0", runningPID: nil)
        let system = "/Applications/Xcode.app"
        expect(
            XcodeToolchain.choose(osVersion: "27.1", from: [xcode270, xcode271], systemSelected: system) == xcode271,
            "an iOS 27.1 device needs the Xcode 27.1 SDK even though 27.0 is xcode-select'ed"
        )
        expect(
            XcodeToolchain.choose(osVersion: "27.0", from: [xcode270, xcode271], systemSelected: system) == xcode271,
            "an open Xcode that covers the device beats a stopped system one"
        )
        expect(
            XcodeToolchain.choose(osVersion: "27.1", from: [xcode270], systemSelected: system) == xcode270,
            "with no covering Xcode the device is still tried on what exists, so Xcode reports the mismatch"
        )
        var stopped271 = xcode271
        stopped271.runningPID = nil
        expect(
            XcodeToolchain.choose(osVersion: "27.0", from: [xcode270, stopped271], systemSelected: system) == xcode270,
            "with nothing open the system-selected Xcode wins among those that cover the device"
        )
        expect(
            XcodeToolchain.choose(osVersion: "27.1", from: [xcode270, stopped271], systemSelected: system) == stopped271,
            "a stopped Xcode is chosen when only it covers the device"
        )
        expect(
            XcodeToolchain.choose(osVersion: "28.0", from: [xcode270, xcode271, xcode280], systemSelected: system) == xcode280,
            "a future iOS needs no code change: the Xcode that covers it is picked"
        )
        expect(
            XcodeToolchain.choose(osVersion: "27.0.1", from: [xcode270], systemSelected: system) == xcode270,
            "a point release is covered by its major.minor SDK"
        )
        expect(
            XcodeToolchain.choose(osVersion: nil, from: [xcode270, xcode271], systemSelected: system) == xcode271,
            "an unknown device version prefers the open Xcode"
        )
        expect(
            XcodeToolchain.choose(osVersion: "27.1", from: [xcode270, xcode271], systemSelected: system, override: system) == xcode270,
            "the override wins over every other rule"
        )
        expect(XcodeToolchain.choose(osVersion: "27.1", from: [], systemSelected: nil) == nil, "no Xcode means no choice")
        expect(XcodeToolchain.sdkCovers("27.1", "27.0"), "a newer SDK covers an older iOS")
        expect(!XcodeToolchain.sdkCovers("27.0", "27.1"), "an older SDK does not cover a newer iOS")
        expect(XcodeToolchain.sdkCovers("27.0", "27.0.2"), "the patch component is ignored")
        expect(!XcodeToolchain.sdkCovers("27.9", "28.0"), "a new major is not covered by the old one")
        expect(
            XcodeToolchain.appPath(fromDeveloperDir: "/Applications/Xcode_27.1.app/Contents/Developer/") == "/Applications/Xcode_27.1.app",
            "a Developer directory maps to its app"
        )
        expect(
            XcodeToolchain.appPath(fromDeveloperDir: "/Applications/Xcode.app") == "/Applications/Xcode.app",
            "an app path is kept"
        )
        expect(
            XcodeToolchain.appPath(fromDeveloperDir: "/Library/Developer/CommandLineTools") == nil,
            "Command Line Tools have no iOS simulator SDK"
        )
        let ps = """
          501 /sbin/launchd
        37372 /Applications/Xcode_27.1.app/Contents/MacOS/Xcode
        37384 /Applications/Xcode_27.1.app/Contents/SharedFrameworks/DVTFoundation.framework/Versions/A/XPCServices/com.apple.dt.Xcode.DeveloperSystemPolicyService.xpc/Contents/MacOS/com.apple.dt.Xcode.DeveloperSystemPolicyService
         1733 /Applications/Xcode.app/Contents/Developer/Library/Xcode/Agents/Xcode Service.app/Contents/MacOS/Xcode Service
        40001 /Users/me/Apps/Xcode Beta.app/Contents/MacOS/Xcode -NSDocumentRevisionsDebugMode YES
        """
        let running = XcodeToolchain.parseRunningXcodes(psOutput: ps)
        expect(running.count == 2, "only Xcode GUI processes are found, not its helpers: \(running)")
        expect(running.first?.pid == 37372 && running.first?.appPath == "/Applications/Xcode_27.1.app", "the GUI app path and pid are parsed")
        expect(running.last?.appPath == "/Users/me/Apps/Xcode Beta.app", "an app path with a space and launch arguments is parsed")
        expect(XcodeToolchain.isTrustedBundle(owner: 0, mode: 0o755, currentUID: 501), "a root-owned Xcode is trusted")
        expect(XcodeToolchain.isTrustedBundle(owner: 501, mode: 0o755, currentUID: 501), "an Xcode this user owns is trusted")
        expect(!XcodeToolchain.isTrustedBundle(owner: 502, mode: 0o755, currentUID: 501), "another user's Xcode is not trusted")
        expect(!XcodeToolchain.isTrustedBundle(owner: 501, mode: 0o775, currentUID: 501), "a group-writable Xcode is not trusted")
        expect(!XcodeToolchain.isTrustedBundle(owner: 0, mode: 0o757, currentUID: 501), "a world-writable Xcode is not trusted")
        expect(!XcodeToolchain.isTrustedBundle(atPath: "/nonexistent/Xcode.app", currentUID: 501), "a missing bundle is not trusted")

        let deviceJSON = #"""
        {"result":{"devices":[
        {"identifier":"BC492A4D","properties":{"hardware":{"marketingName":"iPhone Duo","udid":"BC492A4D-UDID","platform":"iOS"},
         "software":{"osVersionNumber":{"stringValue":"27.1"}},"state":{"name":"iPhone Duo"}}},
        {"identifier":"CORE-UUID","properties":{"hardware":{"udid":"00008130-REAL","platform":"iOS"},
         "software":{"osVersionNumber":{"stringValue":"27.0.1"}},"state":{"name":"Test Phone"}}}]}}
        """#
        let parsedDevices = (try? DeviceControl.parseDeviceList(deviceJSON)) ?? []
        expect(parsedDevices.count == 2, "devices are parsed")
        expect(parsedDevices.first?.osVersion == "27.1", "the OS version comes from CoreDevice")
        expect(parsedDevices.last?.osVersion == "27.0.1", "a point release is kept as reported")
        expect(parsedDevices.last?.matches("00008130-real") == true, "a device matches its UDID, ignoring case")
        expect(parsedDevices.last?.matches("CORE-UUID") == true, "a device matches its CoreDevice identifier")
        expect(parsedDevices.last?.matches("Test Phone") == true, "a device matches its name")
        expect(parsedDevices.first?.matches("Test Phone") == false, "another device's name does not match")

        let windowArguments = InteractionEngine.workspaceArguments(for: "windowtab-rVkISwhVUE")
        expect(
            windowArguments.count == 1 && windowArguments["tabIdentifier"] as? String == "windowtab-rVkISwhVUE",
            "an open Xcode window is addressed by tab only: \(windowArguments)"
        )
        let headlessArguments = InteractionEngine.workspaceArguments(for: "workspace-fNWTijhDiN")
        expect(
            headlessArguments["tabIdentifier"] as? String == "workspace-fNWTijhDiN"
                && headlessArguments["workspaceIdentifier"] as? String == "workspace-fNWTijhDiN",
            "a headless workspace id fills both slots: \(headlessArguments)"
        )

        ProcessRunner.developerDir = "/Applications/Xcode_27.1.app/Contents/Developer"
        let spawned = try? ProcessRunner.run(executable: "/usr/bin/env", arguments: [])
        ProcessRunner.developerDir = nil
        expect(
            spawned?.stdout.contains("DEVELOPER_DIR=/Applications/Xcode_27.1.app/Contents/Developer") == true,
            "spawned tools run under the chosen Xcode"
        )
        let unpinned = try? ProcessRunner.run(executable: "/usr/bin/env", arguments: [], extraEnvironment: ["DEVICE_AUTOMATOR_PROBE": "1"])
        expect(unpinned?.stdout.contains("DEVICE_AUTOMATOR_PROBE=1") == true, "extra environment still reaches the tool")

        checkScreenSummary(expect)
        checkLaunchWatch(expect)

        func swipe(_ arguments: [String: Any]) -> String {
            do { return try MCPRuntime.swipeCommand(arguments) } catch { return error.localizedDescription }
        }
        let canonicalSwipe: [String: Any] = ["from_x": 1, "from_y": 2.5, "to_x": 3, "to_y": 4]
        let aliasSwipe: [String: Any] = ["x": 10, "y": 20, "x2": 30, "y2": 40]
        expect(swipe(canonicalSwipe) == "t 1 2.5 f 3 4", "swipe with the documented names")
        expect(swipe(aliasSwipe) == "t 10 20 f 30 40", "swipe accepts x, y, x2, y2")
        expect(
            swipe(aliasSwipe.merging(["duration": 0.5]) { $1 }) == "t 10 20 f 30 40 0.5",
            "swipe aliases keep the duration"
        )
        expect(swipe(canonicalSwipe.merging(aliasSwipe) { $1 }) == "t 1 2.5 f 3 4", "the documented names win over aliases")
        expect(swipe(["from_x": 1, "from_y": 2, "x2": 30, "y2": 40]) == "t 1 2 f 30 40", "swipe names can be mixed")
        expect(
            swipe(aliasSwipe.merging(["from_x": NSNull()]) { $1 }) == "t 10 20 f 30 40",
            "a null documented name falls back to its alias"
        )
        expect(
            swipe(aliasSwipe.merging(["from_x": "left"]) { $1 }).hasPrefix("Missing required argument 'from_x'."),
            "an unusable documented name is reported, not replaced by its alias"
        )
        expect(
            swipe(["x": 10]) == "Missing required arguments 'from_y', 'to_x', 'to_y'. swipe takes numbers from_x, from_y, to_x, to_y.",
            "every missing swipe argument is listed at once: \(swipe(["x": 10]))"
        )

        var negative = Data("Content-Length: -5\r\n\r\n{}".utf8)
        expect((try? JSONRPC.extractContentLength(from: &negative)) == nil, "negative Content-Length is rejected")

        if failures.isEmpty {
            FileHandle.standardOutput.write(Data("self-test: ok\n".utf8))
            return
        }
        let report = "self-test: \(failures.count) failed\n" + failures.map { "- \($0)\n" }.joined()
        throw DeviceAutomatorError.commandFailed(report)
    }

    /// Synthetic dumps only: never paste a real app's tree here.
    private static func checkLaunchWatch(_ expect: (Bool, String) -> Void) {
        let app = "com.example.demo"
        func screen(_ rows: String, app: String = app) -> ScreenSummary {
            ScreenSummary(dump: "Application bundle identifier: \(app)\nApplication, pid: 4242, label: 'Demo'\n\(rows)")
        }
        let home = screen("  Button, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Demo', hitPoint: {1.0, 2.0}", app: ScreenSummary.springBoard)
        let alert = screen("  Alert, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Allow?', hitPoint: {1.0, 2.0}", app: ScreenSummary.springBoard)
        let splash = screen("  StaticText, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Demo', hitPoint: {1.0, 2.0}")
        let spinner = screen("  ActivityIndicator, {{0.0, 0.0}, {9.0, 9.0}}, value: 1, hitPoint: {1.0, 2.0}")
        let empty = screen("  Other, {{0.0, 0.0}, {9.0, 9.0}}, hitPoint: {1.0, 2.0}")
        let ready = screen("  Button, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Go', hitPoint: {1.0, 2.0}")
        let loading = screen("""
              Button, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Go', hitPoint: {1.0, 2.0}
              ActivityIndicator, {{0.0, 20.0}, {9.0, 9.0}}, value: 1, hitPoint: {1.0, 25.0}
            """)

        /// Samples one second apart, until the first step that ends the wait.
        func run(_ screens: [ScreenSummary?], pid: Int32? = nil, alive: Set<Int32> = [4242], state: String = "Running") -> [LaunchWatch.Step] {
            var watch = LaunchWatch(bundleID: app, pid: pid)
            var steps: [LaunchWatch.Step] = []
            for (second, screen) in screens.enumerated() {
                let step = watch.step(screen, appPID: screen?.frontApp == app ? 4242 : 1, state: state, elapsed: TimeInterval(second), isRunning: alive.contains)
                steps.append(step)
                if step != .wait, step != .relaunch { break }
            }
            return steps
        }
        func check(_ steps: [LaunchWatch.Step], _ wanted: [LaunchWatch.Step], _ message: String) {
            expect(steps == wanted, "launch: \(message): \(steps)")
        }
        let forever = 12
        check(run([ready, ready]), [.wait, .settled], "two equal screens with a control are enough")
        check(run([ready, loading, ready, ready]), [.wait, .wait, .wait, .settled], "a changing screen is not ready")
        check(run([loading, loading]), [.wait, .settled], "a spinner beside usable controls does not block")
        check(run([splash, ready, ready]), [.wait, .wait, .settled], "a splash is waited out")
        check(run([splash, splash, splash, splash]), [.wait, .wait, .wait, .settled], "an app without controls settles after a pause")
        check(run([home, home, home, home, home, ready, ready]), [.wait, .wait, .wait, .relaunch, .wait, .wait, .settled], "relaunched once when another app stays in front")
        check(run([alert, alert]), [.wait, .settled], "a system alert is returned, not relaunched over")
        check(run(Array(repeating: home, count: forever)), Array(repeating: .wait, count: 3) + [.relaunch] + Array(repeating: .wait, count: 6) + [.timedOut], "one relaunch, then the limit")
        for (name, stuck) in [("spinner", spinner), ("empty screen", empty), ("unreadable dump", nil)] as [(String, ScreenSummary?)] {
            check(run(Array(repeating: stuck, count: forever)), Array(repeating: .wait, count: 10) + [.timedOut], "\(name) until the limit")
        }
        check(run([home], pid: 77), [.crashed], "a launched process that is gone")
        check(run([splash, home], alive: []), [.wait, .crashed], "an app that was in front and is gone")
        check(run([home], state: "Crashed"), [.crashed], "Xcode reports the crash of an app no sample showed")
        check(run([home, ready, ready], pid: 77, alive: [77]), [.wait, .wait, .settled], "a slow start is no crash")

        expect(ScreenReading.appPID(in: "x\nApplication, pid: 4242, label: 'Demo'") == 4242, "pid from the dump")
        expect(DeviceControl.parseLaunchedPID(#"{"result":{"process":{"processIdentifier":12}}}"#) == 12, "pid from a launch")
        expect(DeviceControl.parseLaunchedPID("not json") == nil, "no pid from other output")
        expect(DeviceControl.parseProcessIDs(#"{"result":{"runningProcesses":[{"processIdentifier":1},{"processIdentifier":12}]}}"#) == [1, 12], "running pids")
    }

    private static func checkScreenSummary(_ expect: (Bool, String) -> Void) {
        func dump(_ rows: String, app: String = "com.example.demo") -> String {
            """
            Device orientation: Unknown
            ------------------------
            Application bundle identifier: \(app)
            Application UI orientation: Portrait
            Application, pid: 4242, label: 'Demo'
             Window, {{0.0, 0.0}, {400.0, 800.0}}, hitPoint: {200.0, 400.0}

            """ + rows
        }
        func screen(_ rows: String, app: String = "com.example.demo") -> ScreenSummary {
            ScreenSummary(dump: TapTargets.adjust(dump(rows, app: app)))
        }
        func text(_ screen: ScreenSummary, previous: ScreenSummary? = nil) -> String {
            screen.text(fields: [("hierarchyPath", "/tmp/x.txt")], previous: previous, targetBundleID: "com.example.demo")
        }
        func same(_ screen: ScreenSummary, _ lines: [String], _ message: String) {
            expect(screen.lines == lines, "\(message): \(screen.lines)")
        }

        same(screen("""
              StaticText, {{0.0, 100.0}, {200.0, 20.0}}, label: 'Pick this week's plan, then go', hitPoint: {100.0, 110.0}
              Button, {{0.0, 140.0}, {200.0, 20.0}}, identifier: 'owner's.button', label: 'Sam's list', value: On, off, Selected, hitPoint: {100.0, 150.0}
              StaticText, {{0.0, 180.0}, {200.0, 20.0}}, label: 'Line one
            Line two', hitPoint: {100.0, 190.4}
              Button, {{0.0, 220.0}, {200.0, 20.0}}, label: 'After', Disabled, hitPoint: {100.0, 230.0}
            """), [
            "Text 'Pick this week's plan, then go' @100,110",
            "Button 'Sam's list' #owner's.button =On, off [Selected] @100,150",
            "Text 'Line one Line two' @100,190",
            "Button 'After' [Disabled] @100,230",
        ], "apostrophes, commas and line breaks in labels")
        same(screen("""
              SearchField, {{0.0, 60.0}, {300.0, 40.0}}, label: 'Find', placeholderValue: 'Find', Keyboard Focused, hitPoint: {150.0, 80.0}
              TextField, {{0.0, 160.0}, {300.0, 40.0}}, placeholderValue: 'Name', value: Ann, Lee, Keyboard Focused, hitPoint: {150.0, 180.0}
              Button, {{0.0, 260.0}, {300.0, 40.0}}, label: 'Odd', Some New Flag, hitPoint: {150.0, 280.0}
              StaticText, {{0.0, 360.0}, {300.0, 40.0}}, label: ' ', hitPoint: {150.0, 380.0}
            """), [
            "SearchField 'Find' [Focused] @150,80",
            "TextField placeholder 'Name' =Ann, Lee [Focused] @150,180",
            "Button 'Odd' [Some New Flag] @150,280",
        ], "focused fields, an unknown flag and a blank label")
        let wrapped = screen("""
              NavigationBar, {{0.0, 50.0}, {400.0, 50.0}}, identifier: 'List', hitPoint: {200.0, 75.0}
              ScrollView, {{0.0, 0.0}, {400.0, 800.0}}, hitPoint: {200.0, 400.0}
               Button, {{0.0, 60.0}, {400.0, 30.0}}, label: 'Under the bar', hitPoint: {200.0, 75.0}
                Other, {{0.0, 60.0}, {400.0, 30.0}}, label: 'Under the bar', hitPoint: {200.0, 75.0}
               Button, {{0.0, 200.0}, {400.0, 30.0}}, label: 'Kind: A', hitPoint: {200.0, 215.0}
                Other, {{0.0, 200.0}, {400.0, 30.0}}, label: 'Kind: A', hitPoint: {200.0, 215.0}
            """)
        same(wrapped, ["Nav #List @200,75", "Button 'Kind: A' @200,215"], "an Other that repeats its button")
        expect(wrapped.hiddenCount == 1, "a wrapper does not bring a hidden button back")
        let broken = dump("  StaticText, {{0.0, 0.0}, {9.0, 9.0}}, label: 'a\n\nb', hitPoint: {1.0, 2.0}\n")
        expect(TapTargets.adjust(broken) == broken, "a label with line breaks leaves the dump unchanged")

        let list = screen("""
              NavigationBar, {{0.0, 50.0}, {400.0, 50.0}}, identifier: 'Settings', hitPoint: {200.0, 75.0}
               StaticText, {{150.0, 60.0}, {100.0, 20.0}}, label: 'Settings', hitPoint: {200.0, 70.0}
              CollectionView, {{0.0, 0.0}, {400.0, 800.0}}, hitPoint: {200.0, 400.0}
               Other, {{370.0, 100.0}, {30.0, 600.0}}, label: 'Vertical scroll bar, 2 pages', value: 0%, hitPoint: {385.0, 400.0}
               Cell, {{0.0, 100.0}, {400.0, 50.0}}, hitPoint: {200.0, 125.0}
                Button, {{0.0, 100.0}, {400.0, 50.0}}, label: 'Units, Metric', hitPoint: {200.0, 125.0}
                 StaticText, {{10.0, 110.0}, {60.0, 20.0}}, label: 'Units', hitPoint: {40.0, 120.0}
                 StaticText, {{300.0, 110.0}, {60.0, 20.0}}, label: 'Metric', hitPoint: {330.0, 120.0}
               Switch, {{0.0, 200.0}, {400.0, 50.0}}, label: 'Fill 1 of 1 slots', value: 1, hitPoint: {200.0, 225.0}
                StaticText, {{10.0, 210.0}, {60.0, 20.0}}, label: 'Fill 1 of 1 slots', hitPoint: {40.0, 220.0}
                Switch, {{300.0, 210.0}, {60.0, 30.0}}, value: 1, hitPoint: {330.0, 225.0}
               Button, {{0.0, 300.0}, {400.0, 50.0}}, label: 'Row, 15 reps', hitPoint: {200.0, 325.0}
                StaticText, {{10.0, 310.0}, {300.0, 30.0}}, label: '1', hitPoint: {160.0, 325.0}
                Button, {{350.0, 310.0}, {30.0, 30.0}}, label: 'Row', hitPoint: {365.0, 325.0}
                Image, {{320.0, 310.0}, {20.0, 20.0}}, identifier: 'chevron.forward', hitPoint: {330.0, 320.0}
               TextField, {{0.0, 360.0}, {400.0, 30.0}}, placeholderValue: 'Notes', hitPoint: {200.0, 375.0}
               Stepper, {{0.0, 400.0}, {400.0, 50.0}}, label: 'Sets: 2', value: 2, hitPoint: {200.0, 425.0}
                StaticText, {{10.0, 410.0}, {60.0, 20.0}}, label: 'Sets: 2', hitPoint: {40.0, 420.0}
                Button, {{150.0, 410.0}, {90.0, 30.0}}, identifier: 'Decrement', label: 'Decrement', Disabled, hitPoint: {195.0, 425.0}
                Button, {{250.0, 410.0}, {50.0, 30.0}}, identifier: 'Increment', label: 'Increment', hitPoint: {275.0, 425.0}
               Button, {{0.0, 750.0}, {400.0, 40.0}}, label: 'Below, hidden', hitPoint: {200.0, 770.0}
                StaticText, {{10.0, 755.0}, {300.0, 30.0}}, label: 'Below', hitPoint: {160.0, 770.0}
               StaticText, {{0.0, 900.0}, {400.0, 40.0}}, label: 'Offscreen', hitPoint: {200.0, 920.0}
              TabBar, {{0.0, 740.0}, {400.0, 60.0}}, label: 'Tab Bar', hitPoint: {200.0, 770.0}
               Button, {{0.0, 740.0}, {200.0, 60.0}}, label: 'Home', Selected, hitPoint: {100.0, 770.0}
               Button, {{200.0, 740.0}, {200.0, 60.0}}, label: 'More', hitPoint: {300.0, 770.0}
            """)
        same(list, [
            "Nav #Settings @200,75",
            "Button 'Units, Metric' @40,120",
            "Switch 'Fill 1 of 1 slots' =1 @330,225",
            "Button 'Row, 15 reps' @200,325",
            "Text '1' @160,325",
            "Button 'Row' @365,325",
            "TextField placeholder 'Notes' @200,375",
            "Stepper 'Sets: 2' @200,425",
            "Button 'Decrement' [Disabled] @195,425",
            "Button 'Increment' @275,425",
            "TabBar",
            "Button 'Home' [Selected] @100,770",
            "Button 'More' @300,770",
        ], "a list: folded text, corrected hit points, nested controls, a stepper, tabs")
        expect(list.hiddenCount == 2, "hidden rows are counted once each: \(list.hiddenCount)")
        expect(text(list).hasPrefix("Screen: Settings\nhierarchyPath: /tmp/x.txt\nNav #Settings"), "header: \(text(list).prefix(80))")
        expect(text(list).hasSuffix("\n(2 hidden offscreen or under bars)"), "hidden elements are mentioned last")

        let alert = screen("""
              Alert, {{50.0, 300.0}, {300.0, 200.0}}, label: 'Delete it?', hitPoint: {200.0, 400.0}
               StaticText, {{60.0, 310.0}, {280.0, 20.0}}, label: 'Delete it?', hitPoint: {200.0, 320.0}
               StaticText, {{60.0, 340.0}, {280.0, 20.0}}, label: 'This cannot be undone.', hitPoint: {200.0, 350.0}
               Button, {{60.0, 400.0}, {130.0, 40.0}}, label: 'Delete', hitPoint: {125.0, 420.0}
            """)
        same(alert, [
            "Alert 'Delete it?' @200,400", "Text 'This cannot be undone.' @200,350", "Button 'Delete' @125,420",
        ], "an alert")
        expect(text(alert, previous: list).hasPrefix("Screen: Delete it? (was: Settings)\n"), "a new screen names the old one")
        expect(text(alert, previous: alert).hasPrefix("Screen: Delete it? (no change)\n"), "the same screen")
        var ticked = list
        ticked.lines[2] = "Switch 'Fill 1 of 1 slots' =0 @330,225"
        expect(text(ticked, previous: list).hasPrefix("Screen: Settings (changed)\n"), "the same screen with other content")
        expect(alert.needsSecondSample(after: alert) && !alert.needsSecondSample(after: list) && !alert.needsSecondSample(after: nil),
               "only an unchanged screen is sampled again")

        let splash = screen("""
              StaticText, {{100.0, 400.0}, {200.0, 30.0}}, label: 'Demo', hitPoint: {200.0, 415.0}
              ActivityIndicator, {{190.0, 500.0}, {20.0, 20.0}}, label: 'In progress', value: 1, hitPoint: {200.0, 510.0}
               ActivityIndicator, {{190.0, 500.0}, {20.0, 20.0}}, value: 1, hitPoint: {200.0, 510.0}
            """)
        expect(splash.hasSpinner && splash.needsSecondSample(after: nil), "a spinner is sampled again")
        expect(splash.lines.prefix(2) == ["Text 'Demo' @200,415", "Spinner 'In progress' @200,510"], "a splash screen: \(splash.lines)")
        expect(text(splash).hasPrefix("Screen: untitled\n"), "a screen without a title")

        let home = screen("""
              StatusBar, {{0.0, 0.0}, {400.0, 50.0}}, hitPoint: {200.0, 25.0}
               StaticText, {{60.0, 20.0}, {40.0, 20.0}}, label: '9:41', hitPoint: {80.0, 30.0}
              Icon, {{20.0, 100.0}, {60.0, 60.0}}, identifier: 'Maps', label: 'Maps', hitPoint: {50.0, 130.0}
            """, app: "com.apple.springboard")
        same(home, ["Icon 'Maps' @50,130"], "the Home Screen without its status bar")
        expect(text(home).hasPrefix("Screen: SpringBoard\nThe app is not in front: SpringBoard is"), "SpringBoard is called out: \(text(home))")
        expect(text(screen("", app: "com.example.other")).contains("\nThe app is not in front: com.example.other is."), "another app is called out")

        let opening = screen("  Other, {{0.0, 0.0}, {400.0, 800.0}}, identifier: 'card:com.example.demo:x', label: 'Demo', hitPoint: {200.0, 400.0}", app: "com.apple.springboard")
        expect(opening.needsSecondSample(after: home) && !home.needsSecondSample(after: opening), "an app that is still opening is sampled again")

        let blank = screen("  Other, {{0.0, 0.0}, {400.0, 800.0}}, hitPoint: {200.0, 400.0}")
        expect(text(blank).contains("nothing labelled on screen") && blank.needsSecondSample(after: nil), "a tree without content is not silent")
        expect(text(ScreenSummary(dump: "")).contains("no elements could be read"), "an empty dump is not silent")
        expect(text(ScreenSummary(dump: "something else\n")).contains("no elements could be read"), "an unknown format is not silent")

        let crowded = screen((0..<90).map { row in
            let y = Double(row) * 8
            return """
                  Button, {{0.0, \(y)}, {40.0, 8.0}}, label: 'Button number \(row)', hitPoint: {20.0, \(y + 4)}
                  StaticText, {{50.0, \(y)}, {40.0, 8.0}}, label: 'Some text in row \(row)', hitPoint: {70.0, \(y + 4)}
                  Other, {{90.0, \(y)}, {40.0, 8.0}}, label: 'Some other element in row \(row)', hitPoint: {110.0, \(y + 4)}
                """
        }.joined(separator: "\n"))
        let capped = text(crowded)
        expect(capped.count <= ScreenSummary.maxCharacters, "the cap holds: \(capped.count)")
        expect(crowded.lines.count == 270 && capped.contains("more lines omitted: search hierarchyPath"), "the cap is mentioned")
        expect(capped.components(separatedBy: "'Button number").count == 91, "no control is dropped while text is left to drop")
        expect(text(screen("  StaticText, {{0.0, 0.0}, {9.0, 9.0}}, label: '\(String(repeating: "long ", count: 2_000))', hitPoint: {1.0, 2.0}")).count < 500,
               "a very long label is cut")

        let missing = ScreenReading(result: #"{"hierarchyPath":"/nonexistent/x.txt"}"#)
        expect(missing.screen == nil && missing.result.contains("/nonexistent/x.txt"), "an unreadable dump returns the result as it is")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("device-automator-self-test-\(getpid()).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try? dump("  Button, {{0.0, 0.0}, {9.0, 9.0}}, label: 'Go', hitPoint: {1.0, 2.0}").write(to: file, atomically: true, encoding: .utf8)
        for result in [
            #"{"screenshotPath":"/s.png","hierarchyPath":"\#(file.path)","applicationState":"Running","note":"kept"}"#,
            #"{"result":"{\"screenshotPath\":\"/s.png\",\"hierarchyPath\":\"\#(file.path)\",\"applicationState\":\"Running\",\"note\":\"kept\"}"}"#,
        ] {
            let reading = ScreenReading(result: result)
            let shown = reading.screen?.text(fields: reading.fields, previous: nil, targetBundleID: nil)
            expect(
                shown == "Screen: untitled\napplicationState: Running\nhierarchyPath: \(file.path)\nscreenshotPath: /s.png\nnote: kept\nButton 'Go' @1,2",
                "the result keeps every field name: \(shown ?? "nil")"
            )
        }
    }
}
