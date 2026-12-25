import AppKit
import XCTest

/// All coordinates are native accessibility frames relative to the full window.
final class WorkbenchGlassGeometryTests: XCTestCase {
    @MainActor private func awaitValue(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        var consecutive = 0
        repeat {
            consecutive = condition() ? consecutive + 1 : 0
            if consecutive >= 3 { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        return false
    }

    @MainActor func testModelSettingsAlignNotesAndControls() throws {
        continueAfterFailure = false
        for language in ["en", "zh-Hans"] {
            let app = XCUIApplication()
            app.launchEnvironment["D_UI_TEST_SESSION"] = UUID().uuidString
            app.launchArguments = ["-workbench.projectBookmark.v1", "UI-test-no-project",
                                   "-ApplePersistenceIgnoreState", "YES", "-D.UILanguage.Selection", language]
            app.launch()
            defer { app.terminate() }
            let window = app.windows.matching(identifier: "workbench").firstMatch
            let items = window.descendants(matching: .any)
            let settings = items["workbench-global-settings"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            XCTAssertTrue(awaitValue { settings.isEnabled && settings.isHittable })
            settings.click()
            let models = items["settings-models"].firstMatch
            XCTAssertTrue(models.waitForExistence(timeout: 5))
            models.click()

            func frame(_ id: String) -> CGRect {
                let item = items[id].firstMatch
                XCTAssertTrue(item.waitForExistence(timeout: 5), id)
                let frame = item.frame
                XCTAssertFalse(frame.isEmpty, id)
                return frame
            }
            let location = frame("settings-download-location")
            let heading = frame("settings-page-title")
            for id in ["settings-low-memory-note", "settings-download-location-note",
                       "settings-existing-models-note", "settings-credential-note", "settings-credential-file-note"] {
                XCTAssertEqual(frame(id).minX, heading.minX, accuracy: 0.5, id)
            }
            for id in ["add-existing-model", "model-credential-file"] {
                XCTAssertEqual(frame(id).maxX, location.maxX, accuracy: 0.5, id)
            }
            XCTAssertLessThan(frame("settings-low-memory-note").maxX, frame("settings-low-memory-preference").minX)
            XCTAssertLessThan(frame("settings-credential-note").maxX, frame("model-credential-setup").minX)
        }
    }

    @MainActor func testQuickMediaSidebarRoundTrips() throws {
        continueAfterFailure = false
        for language in ["en", "zh-Hans"] {
            let app = XCUIApplication()
            app.launchEnvironment["D_UI_TEST_SESSION"] = UUID().uuidString
            app.launchArguments = ["-workbench.projectBookmark.v1", "UI-test-no-project", "-ApplePersistenceIgnoreState", "YES", "-D.UILanguage.Selection", language]
            app.launch()
            defer { app.terminate() }
            let window = app.windows.matching(identifier: "workbench").firstMatch
            let items = window.descendants(matching: .any)
            XCTAssertTrue(items["workbench-entry-quick"].waitForExistence(timeout: 15))
            items["workbench-entry-quick"].click()
            for category in ["image", "video", "audio"] {
                items["quick-category-" + category].click()
                for name in ["quick-settings-toggle", "quick-assets-toggle"] {
                    let toggle = items[name].firstMatch, plate = items[name + "-plate"].firstMatch
                    XCTAssertTrue(plate.waitForExistence(timeout: 5))
                    @MainActor func check(_ open: Bool) {
                        XCTAssertTrue(awaitValue { toggle.isEnabled && toggle.isHittable && toggle.value as? String == (language == "en" ? (open ? "Expanded" : "Collapsed") : (open ? "已展开" : "已收起")) },
                                      "\(language) \(category) \(name) open=\(open) \(plate.frame)")
                    }
                    if toggle.value as? String == (language == "en" ? "Collapsed" : "已收起") { toggle.click(); check(true) }
                    for _ in 0..<(language == "en" ? 10 : 3) {
                        for next in [false, true, false, true] { toggle.click(); check(next) }
                    }
                    if language == "en" {
                        // The location of the two centres remains fixed across the transition.
                        let point = toggle.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
                        for i in 0..<20 {
                            point.click()
                            RunLoop.main.run(until: Date().addingTimeInterval(i.isMultiple(of: 2) ? 0.08 : 0.36))
                            check(!i.isMultiple(of: 2))
                        }
                    }
                }
            }
        }
    }

    @MainActor func testNativeSidebarAndNavigationGeometry() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["D_UI_TEST_SESSION"] = UUID().uuidString
        app.launchArguments = ["-workbench.projectBookmark.v1", "UI-test-no-project", "-ApplePersistenceIgnoreState", "YES", "-D.UILanguage.Selection", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let window = app.windows.matching(identifier: "workbench").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 12))
        XCTAssertTrue(window.descendants(matching: .any)["workbench-entry-quick"].waitForExistence(timeout: 15))
        var readings = ["measurement\texpected\tobserved\tdelta"]
        defer {
            let attachment = XCTAttachment(string: readings.joined(separator: "\n"))
            attachment.name = "Stop A geometry (pt)"; attachment.lifetime = .keepAlways; add(attachment)
        }
        func control(_ id: String) throws -> XCUIElement {
            let query = window.descendants(matching: .any).matching(identifier: id)
            guard query.firstMatch.exists else {
                throw NSError(domain: "WorkbenchGlassGeometry", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Missing \(id)"])
            }
            return query.firstMatch
        }
        func frame(_ id: String) throws -> CGRect {
            let actual = try control(id).frame
            return actual.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        }
        func value(_ id: String, _ actual: CGFloat, _ expected: CGFloat, accuracy: CGFloat = 1) {
            readings.append("\(id)\t\(expected)\t\(actual)\t\(actual - expected)")
            XCTAssertEqual(actual, expected, accuracy: accuracy, id)
        }
        func rect(_ id: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) throws {
            let actual = try frame(id)
            value(id + ".x", actual.minX, x); value(id + ".y", actual.minY, y)
            value(id + ".w", actual.width, width); value(id + ".h", actual.height, height)
        }
        // The system keeps the first 1 to 6 points of an edge drag to itself, so one drag of the
        // exact distance stops short. Add back what the last drag lost until the edge arrives.
        func drag(_ edge: CGVector, inward: CGVector, remaining: () -> CGFloat) {
            var lost: CGFloat = 0
            for _ in 0..<10 where remaining() != 0 {
                let before = remaining(), distance = before + (before < 0 ? -lost : lost)
                let start = window.coordinate(withNormalizedOffset: edge).withOffset(inward)
                start.click(forDuration: 0.15, thenDragTo: start.withOffset(.init(dx: inward.dx == 0 ? 0 : distance,
                    dy: inward.dy == 0 ? 0 : distance)), withVelocity: 60, thenHoldForDuration: 0.3)
                lost = abs(distance) - abs(before - remaining())
            }
        }
        func resize(_ width: CGFloat, _ height: CGFloat) throws {
            let size = CGSize(width: width, height: height)
            drag(.init(dx: 1, dy: 0.5), inward: .init(dx: -1, dy: 0)) { width - window.frame.width }
            drag(.init(dx: 0.5, dy: 1), inward: .init(dx: 0, dy: -1)) { height - window.frame.height }
            XCTAssertTrue(awaitValue { window.frame.size == size }, "Window \(window.frame) should be \(size)")
        }
        let left = "quick-settings-toggle", right = "quick-assets-toggle"
        try control("workbench-entry-quick").click()
        try control("quick-category-image").click()
        try resize(1280, 800)
        for side in [left, right] {
            if try frame(side + "-plate").width < 100 { try control(side).click() }
            XCTAssertTrue(awaitValue { (try? frame(side + "-plate").width) == 288 })
        }
        try rect("workbench-nav", 485.5, 8, 309, 36)
        try rect("workbench-entry-quick", 489.5, 12, 28, 28)
        try rect("workbench-entry-workflow", 519.5, 12, 28, 28)
        try rect("workbench-nav-context", 558.5, 12, 232, 28)
        for (i, type) in ["text", "image", "video", "audio"].enumerated() {
            try rect("quick-category-" + type, 558.5 + CGFloat(i) * 58.5, 12, 56.5, 28)
        }
        try rect("workbench-global", 1176, 8, 96, 36)
        for (i, action) in ["library", "models", "settings"].enumerated() {
            try rect("workbench-global-" + action, 1180 + 30 * CGFloat(i), 12, 28, 28)
        }
        let close = window.buttons[XCUIIdentifierCloseWindow]
        value("close.x", close.frame.minX - window.frame.minX, 20, accuracy: 2)
        value("close.cy", close.frame.midY - window.frame.minY, 26)
        try rect(left + "-plate", 8, 52, 288, 740); try rect(left, 12, 56, 28, 28)
        try rect(right + "-plate", 984, 52, 288, 740); try rect(right, 1240, 56, 28, 28)
        try rect("quick-model-block", 16, 92, 272, 52)
        for (side, x, cx) in [(left, CGFloat(8), CGFloat(26)), (right, CGFloat(1236), CGFloat(1254))] {
            for expanded in [true, false] {
                if !expanded {
                    try control(side).click()
                    XCTAssertTrue(awaitValue { (try? frame(side + "-plate").size) == CGSize(width: 36, height: 36) })
                    try rect(side + "-plate", x, 52, 36, 36)
                }
                value(side + ".cx", try frame(side).midX, cx, accuracy: 0.5)
                value(side + ".cy", try frame(side).midY, 70, accuracy: 0.5)
            }
            try control(side).click()
        }
        func lane(_ width: CGFloat, _ sides: CGFloat, _ center: CGFloat) throws {
            let l = try frame(left + "-plate"), r = try frame(right + "-plate")
            value("left width at \(width)", l.width, sides)
            value("right width at \(width)", r.width, sides)
            value("center width at \(width)", r.minX - l.maxX - 16, center)
            XCTAssertLessThan(try frame("workbench-nav").maxX, try frame("workbench-global").minX)
        }
        try resize(1100, 700); try lane(1100, 256, 556)
        try resize(1080, 700); try lane(1080, 256, 536)
        for (side, distance) in [(left, CGFloat(200)), (right, CGFloat(-200))] {
            let handle = try control(side + "-resize")
            let start = handle.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            start.click(forDuration: 0.2, thenDragTo: start.withOffset(.init(dx: distance, dy: 0)))
            XCTAssertTrue(awaitValue { (try? frame(side + "-plate").width) == 344 })
        }
        try lane(1080, 344, 360)
        try control("workbench-entry-workflow").click()
        let workflowMenu = window.descendants(matching: .any)["workflow-management-menu"]
        XCTAssertTrue(workflowMenu.waitForExistence(timeout: 8))
        XCTAssertTrue(workflowMenu.isEnabled)
        workflowMenu.click()
        app.typeKey(.escape, modifierFlags: [])
        try control("workbench-entry-quick").click()
        XCTAssertTrue(try control("quick-category-image").exists)
    }
    @MainActor func testClickingBlankSpaceInTheChatComposerStartsTyping() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["D_UI_TEST_SESSION"] = UUID().uuidString
        app.launchArguments = ["-workbench.projectBookmark.v1", "UI-test-no-project",
                               "-ApplePersistenceIgnoreState", "YES", "-D.UILanguage.Selection", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let window = app.windows.matching(identifier: "workbench").firstMatch
        let items = window.descendants(matching: .any)
        XCTAssertTrue(items["workbench-entry-quick"].firstMatch.waitForExistence(timeout: 15))
        items["workbench-entry-quick"].firstMatch.click()
        items["quick-category-text"].firstMatch.click()
        let editor = window.textViews.matching(NSPredicate(format: "identifier BEGINSWITH 'chat-draft-'")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        let box = items["glass-chat-composer"].firstMatch.frame
        let taken = ([editor] + window.buttons.allElementsBoundByIndex + window.popUpButtons.allElementsBoundByIndex
            + window.menuButtons.allElementsBoundByIndex).map(\.frame).filter { $0.intersects(box) }
        // Points inside the rounded outline that no control and no line of text covers.
        let blank = stride(from: box.minY + 4, through: box.maxY - 4, by: 4).flatMap { y in
            stride(from: box.minX + 24, through: box.maxX - 24, by: 12).map { CGPoint(x: $0, y: y) }
        }.filter { point in !taken.contains { $0.insetBy(dx: -2, dy: -2).contains(point) } }
        XCTAssertGreaterThan(blank.count, 3, "\(box) \(taken)")
        var typed = ""
        for (index, point) in [blank[0], blank[blank.count / 2], blank[blank.count - 1]].enumerated() {
            // Leave the text first, so that only the next click can bring typing back.
            items["quick-category-text"].firstMatch.click()
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(.init(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY)).click()
            app.typeText("\(index)")
            typed += "\(index)"
            XCTAssertTrue(awaitValue { (editor.value as? String)?.count == typed.count },
                          "\(point) in \(box): \(String(describing: editor.value))")
        }
    }

    @MainActor func testEnglishCompactWorkflowTabsKeepAllThreeActionsAvailable() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["D_UI_TEST_SESSION"] = UUID().uuidString
        app.launchArguments = ["-workbench.projectBookmark.v1", "UI-test-no-project",
                               "-ApplePersistenceIgnoreState", "YES", "-D.UILanguage.Selection", "en"]
        app.launch()
        defer { app.terminate() }
        let window = app.windows.matching(identifier: "workbench").firstMatch
        let controls = window.descendants(matching: .any)
        let workflow = controls["workbench-entry-workflow"].firstMatch
        XCTAssertTrue(workflow.waitForExistence(timeout: 15))
        workflow.click()
        let toggle = controls["canvas-inspector-toggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        if toggle.value as? String == "Collapsed" { toggle.click() }
        for (tab, name) in [("programs", "Program nodes"), ("configuration", "Properties"), ("models", "Model nodes")] {
            let button = controls["workflow-left-tab-" + tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            XCTAssertEqual(button.label, name)
            button.click()
            XCTAssertTrue(awaitValue { button.exists && button.frame.width > 31 })
            for other in ["models", "programs", "configuration"] where other != tab {
                let iconButton = controls["workflow-left-tab-" + other].firstMatch
                XCTAssertTrue(awaitValue { iconButton.exists && abs(iconButton.frame.width - 31) <= 1 })
            }
            XCTAssertTrue(controls["workflow-left-tab-track"].firstMatch.exists)
        }
    }

}

/// Measures an already open Stop B demo in its ordinary signed candidate. The runner
/// never launches or terminates the app. The project and appearance are staged first.
final class WorkbenchGlassStopBTests: XCTestCase {
    @MainActor func testOrdinaryCandidateScene() throws {
        let env = ProcessInfo.processInfo.environment
        guard let appPath = env["D_STOP_B_APP"], let pidText = env["D_STOP_B_PID"],
              let pid = pid_t(pidText), let scene = env["D_STOP_B_SCENE"] else {
            throw XCTSkip("Select an open ordinary Stop B demo for geometry measurement.")
        }
        let url = URL(fileURLWithPath: appPath).standardizedFileURL
        let running = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        XCTAssertEqual(running.bundleURL?.standardizedFileURL, url)
        guard running.bundleURL?.standardizedFileURL == url else { return }
        let app = XCUIApplication(url: url)
        guard app.state == .runningForeground || app.state == .runningBackground else {
            XCTFail("Expected the prelaunched ordinary QA candidate"); return
        }
        app.activate()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            XCTFail("The selected ordinary candidate is not the active process")
            return
        }
        let window = app.windows.matching(identifier: "workbench").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        var rows = ["measurement\texpected\tobserved\tdelta"]
        defer {
            let readings = XCTAttachment(string: rows.joined(separator: "\n"))
            readings.name = scene + "-geometry"; readings.lifetime = .keepAlways; add(readings)
            let picture = XCTAttachment(screenshot: window.screenshot())
            picture.name = scene; picture.lifetime = .keepAlways; add(picture)
        }
        let controls = window.descendants(matching: .any)
        func rect(_ id: String) throws -> CGRect {
            let items = controls.matching(identifier: id)
            let item = items.firstMatch
            guard item.waitForExistence(timeout: 4), !item.frame.isEmpty else {
                throw NSError(domain: "StopB.Geometry", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "No visible frame for " + id])
            }
            return item.frame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        }
        func check(_ name: String, _ actual: CGFloat, _ expected: CGFloat, _ tolerance: CGFloat = 1) {
            rows.append("\(name)\t\(expected)\t\(actual)\t\(actual - expected)")
            XCTAssertEqual(actual, expected, accuracy: tolerance, name)
        }
        switch scene {
        case "image", "material", "left-closed", "both-closed", "414-fit", "360-fit", "360-1200":
            let input = try rect("glass-quick-composer")
            if scene == "left-closed" || scene == "both-closed" {
                check("M34/35 input.x", input.minX, 64)
                check("M34/35 input.width", input.width, scene == "left-closed" ? 900 : 1152)
                return
            }
            let save = try rect("quick-artwork-save-project")
            let reuse = try rect("quick-artwork-continue")
            let projectAX = try rect("quick-artwork-project")
            // The parent AX width can differ from the visible capsule.
            // Measure both live buttons with the symmetric 4 pt end insets.
            // Keep the AX reading separate so stale metadata remains observable.
            let buttons = save.union(reuse)
            let project = CGRect(x: buttons.minX - 4, y: projectAX.minY,
                                 width: buttons.width + 8, height: projectAX.height)
            rows.append("Project AX width vs live buttons\t\(project.width)\t\(projectAX.width)\t\(projectAX.width - project.width)")
            check("M33 project leading", projectAX.minX, project.minX)
            check("M33 project center", buttons.midY, project.midY)
            let groups = try [rect("quick-artwork-navigation"), rect("quick-artwork-zoom"),
                              project, rect("quick-artwork-actions")]
            let all = groups.reduce(CGRect.null) { $0.union($1) }
            let narrow = scene.contains("-")
            if !narrow {
                check("M30 x", input.minX, 316); check("M30 width", input.width, 648); check("M30 bottom", input.maxY, 792)
                check("M31 height", input.height, scene == "material" ? 118 : 82)
                check("M32 add", try rect("add-material").height, 32); check("M32 generate", try rect("quick-generate").height, 32)
                if scene == "material" {
                    let chip = controls.matching(NSPredicate(format: "identifier BEGINSWITH %@", "material-item-")).firstMatch
                    XCTAssertTrue(chip.exists); check("M32 material", chip.frame.height, 32)
                }
            } else {
                check("M36 center width", input.width + 24, scene == "414-fit" ? 414 : 360)
            }
            for (i, group) in groups.enumerated() { check("M33/36 capsule \(i)", group.height, 36) }
            XCTAssertLessThanOrEqual(save.maxX, reuse.minX)
            for button in [save, reuse] {
                XCTAssertTrue(groups[2].insetBy(dx: -1, dy: -1).contains(button))
                XCTAssertTrue(button.minX >= input.minX && button.maxX <= input.maxX)
            }
            // START-02 §2.5 added a fourth capsule. Check every gap and every
            // row against the available composer width at the current language.
            let top = groups[0].width + 8 + groups[1].width
            let bottom = groups[2].width + 8 + groups[3].width
            let bands = top + 8 + bottom <= input.width ? [[0, 1, 2, 3]]
                : (bottom <= input.width ? [[0, 1], [2, 3]] : [[0, 1], [2], [3]])
            var previous: CGRect?
            for band in bands {
                let bounds = band.reduce(CGRect.null) { $0.union(groups[$1]) }
                XCTAssertLessThanOrEqual(bounds.width, input.width + 1)
                check("M33/36 center", bounds.midX, input.midX, 0.5)
                for (l, r) in zip(band, band.dropFirst()) {
                    check("M33/36 gap \(l)-\(r)", groups[r].minX - groups[l].maxX, 8)
                    check("M33/36 same row", groups[r].midY, groups[l].midY, 0.5)
                }
                if let previous { check("M36 row gap", bounds.minY - previous.maxY, 8) }
                previous = bounds
            }
            check("M33/36 center", all.midX, window.frame.width / 2, 0.5)
            check("M33/36 clearance", input.minY - all.maxY, 12)
            rows.append("M36 total width\t\t\(all.width)\t")
        case "chat":
            let title = try rect("glass-chat-title"), input = try rect("glass-chat-composer")
            check("M40 top", title.minY, 52); check("M40 height", title.height, 36); check("M40 center", title.midX, 640, 0.5)
            check("M41 x", input.minX, 316); check("M41 width", input.width, 648); check("M41 height", input.height, 48); check("M41 bottom", input.maxY, 792)
            let id = try XCTUnwrap(env["D_STOP_B_MESSAGE"])
            check("M42 bubble", try rect("glass-chat-message-" + id).height, 36)
            check("M43 tools", try rect("glass-chat-tools-" + id).height, 30)
            check("M43 button", try rect("chat-message-actions-" + id).height, 24)
            check("M44 search", try rect("glass-chat-search").height, 32)
            check("M44 filter", try rect("chat-history-filter").height, 32)
        case "audio":
            let player = try rect("glass-audio-player"), play = try rect("quick-audio-play")
            check("M50 width", player.width, 560); check("M50 center", player.midX, 640, 0.5)
            check("M51 diameter x", play.width, 44); check("M51 diameter y", play.height, 44)
            check("M52 language", try rect("glass-audio-language").height, 32)
        default: XCTFail("Unknown Stop B measurement scene " + scene)
        }
    }
}

/// Attach to an ordinary candidate and a dedicated, manually staged project. No launch,
/// file mutation, inference, or permission prompts are part of the measurement.
final class WorkbenchGlassWP7Tests: XCTestCase {
    @MainActor func testPreparedWorkflowScene() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["D_WP7_APP"], let pidString = env["D_WP7_PID"],
              let pid = pid_t(pidString), let scene = env["D_WP7_SCENE"] else {
            throw XCTSkip("Stage the ordinary candidate and select a WP7 geometry scene first.")
        }
        continueAfterFailure = false
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let running = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        XCTAssertEqual(running.bundleURL?.standardizedFileURL, url)
        let app = XCUIApplication(url: url)
        XCTAssertTrue(app.state == .runningForeground || app.state == .runningBackground)
        app.activate()
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid)

        let windows = app.windows.matching(identifier: "workbench")
        XCTAssertTrue(windows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(windows.count, 1, "Stage exactly one workbench window in this QA instance.")
        let window = windows.firstMatch
        let controls = window.descendants(matching: .any)
        let origin = window.frame.origin
        var rows = ["measurement\texpected\tobserved\tdelta\ttolerance"]
        var measuredScreenshot: XCUIScreenshot?
        defer {
            let data = XCTAttachment(string: rows.joined(separator: "\n"))
            data.name = "WP7-" + scene + "-geometry-pt"; data.lifetime = .keepAlways; add(data)
            let shot = XCTAttachment(screenshot: measuredScreenshot ?? window.screenshot())
            shot.name = "WP7-" + scene; shot.lifetime = .keepAlways; add(shot)
        }
        func box(_ id: String) throws -> CGRect {
            let matches = controls.matching(identifier: id)
            let element = matches.firstMatch
            guard element.waitForExistence(timeout: 4), matches.count == 1, !element.frame.isEmpty else {
                throw NSError(domain: "WP7.Geometry", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected one visible frame for " + id])
            }
            return element.frame.offsetBy(dx: -origin.x, dy: -origin.y)
        }
        func check(_ name: String, _ actual: CGFloat, _ expected: CGFloat, tolerance: CGFloat = 1) {
            rows.append("\(name)\t\(expected)\t\(actual)\t\(actual - expected)\t\(tolerance)")
            XCTAssertEqual(actual, expected, accuracy: tolerance, name)
        }
        if scene == "resource-tabs-256" || scene == "resource-tabs-288" {
            let narrow = scene == "resource-tabs-256"
            let sidebar = try box("canvas-library-toggle-plate")
            check("right sidebar.width", sidebar.width, narrow ? 256 : 288)
            let pairs = [("all", "All"), ("image", "Images"), ("video", "Video"),
                         ("text", "Text"), ("audio", "Audio"), ("data", "Other")]
            let trackID = "workflow-resource-tab-track"
            for (id, label) in pairs {
                let chosen = controls["workflow-resource-tab-" + id].firstMatch
                XCTAssertTrue(chosen.waitForExistence(timeout: 5))
                XCTAssertEqual(chosen.label, label)
                chosen.click()
                let compactNarrow = narrow && ["image", "video", "audio", "data"].contains(id)
                let unselectedWidth: CGFloat = compactNarrow ? 24 : 31
                func isSettled() -> Bool {
                    guard chosen.isSelected && chosen.frame.width > unselectedWidth + 1 else { return false }
                    return pairs.allSatisfy { other, _ in
                        let item = controls["workflow-resource-tab-" + other].firstMatch
                        return item.exists && (other == id || abs(item.frame.width - unselectedWidth) <= 1)
                    }
                }
                let deadline = Date().addingTimeInterval(5)
                while !isSettled() && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                XCTAssertTrue(isSettled(), label + " did not settle into the expected track")
                let track = try box(trackID)
                check(label + " track.width", track.width, sidebar.width - 16)
                check(label + " track.height", track.height, 28)
                for (other, otherLabel) in pairs {
                    let key = "workflow-resource-tab-" + other
                    XCTAssertEqual(controls[key].firstMatch.label, otherLabel)
                    let item = try box(key)
                    check(label + " / " + otherLabel + " height", item.height, 24)
                    if other != id { check(label + " / " + otherLabel + " width", item.width, unselectedWidth) }
                    XCTAssertTrue(track.insetBy(dx: -1, dy: -1).contains(item))
                }
                if compactNarrow && id == "image" {
                    let picture = XCTAttachment(screenshot: window.screenshot())
                    picture.name = "English-256-Images"; picture.lifetime = .keepAlways; add(picture)
                }
            }
            return
        }
        if scene == "centered-zoom" {
            // Stage the existing fine-zoom popup. Resolve the common ancestor from its
            // controls alone, independently of the expected size and center.
            let close = controls["child-panel-close"].firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            let groups = window.groups.containing(.button, identifier: "child-panel-close")
                .containing(.slider, identifier: nil).allElementsBoundByIndex
            let group = try XCTUnwrap(groups.filter { !$0.frame.isEmpty }.min {
                $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
            })
            let frame = group.frame
            let readout = group.staticTexts.allElementsBoundByIndex.flatMap { text in
                [text.label, text.value as? String].compactMap { $0 }
            }
            XCTAssertTrue(readout.contains { $0.hasPrefix("Fine zoom · ") && $0.hasSuffix("%") })
            check("fine zoom width", frame.width, 560)
            check("fine zoom height", frame.height, 520)
            check("fine zoom center.x", frame.midX, window.frame.midX)
            check("fine zoom center.y", frame.midY, window.frame.midY)
            return
        }
        let empty = scene == "empty-en"
        check("window width", window.frame.width, empty ? 1100 : 1280)
        check("window height", window.frame.height, empty ? 700 : 800)
        let left = try box("canvas-inspector-toggle-plate")
        let right = try box("canvas-library-toggle-plate")
        check("left expanded", left.width, empty ? 256 : 288)
        check("right expanded", right.width, empty ? 256 : 288)

        switch scene {
        case "idle", "save-failed":
            let menu = try box("workflow-management-menu")
            let segment = try box("workbench-nav-context")
            check("M60 context.x", segment.minX, 558.5); check("M60 context.y", segment.minY, 12)
            check("M60 context.width", segment.width, 232); check("M60 context.height", segment.height, 28)
            check("M60 menu.x", menu.minX, segment.minX); check("M60 menu.height", menu.height, 28)
            if scene == "save-failed" {
                let retry = try box("workflow-save-retry")
                check("M61 retry.width", retry.width, 28); check("M61 retry.height", retry.height, 28)
                check("M61 gap", retry.minX - menu.maxX, 2)
                check("M61 total", menu.union(retry).width, 232)
            } else {
                check("M60 idle menu.width", menu.width, 232)
                let dock = try box("workflow-run-dock")
                check("M62 run.height", dock.height, 44); check("M62 run.bottom", dock.maxY, 784)
                check("M62 run.centerX", dock.midX, 640, tolerance: 0.5)
                let hand = try box("workflow-canvas-hand"), zoom = try box("workflow-canvas-reset-zoom")
                check("M63 hand.width", hand.width, 36); check("M63 hand.height", hand.height, 36)
                check("M63 zoom.height", zoom.height, 36); check("M63 tools.gap", zoom.minX - hand.maxX, 8)
                check("M63 tools.right", zoom.maxX, 968); check("M63 tools.bottom", zoom.maxY, 780)
                check("M63 hand.centerY", hand.midY, zoom.midY, tolerance: 0.5)
            }
        case "selected":
            let node = try XCTUnwrap(env["D_WP7_NODE"])
            // At the default 100% zoom this outer group reserves both 11pt port-hit
            // margins. Its children group is the union of controls, not the glass.
            let card = try box("workflow-node-" + node)
            let plate = card.insetBy(dx: 11, dy: 0)
            let actions = try box("workflow-node-actions-" + node)
            check("M64 actions.height", actions.height, 36)
            check("M64 actions.left", actions.minX, plate.minX)
            check("M64 actions.top", actions.minY, plate.maxY + 8)
            for edge in ["input", "output"] {
                let port = try XCTUnwrap(env["D_WP7_" + edge.uppercased()])
                let hit = try box("workflow-node-port-" + node + "-" + edge + "-" + port)
                check("M66 " + edge + ".centerX", hit.midX,
                      edge == "input" ? plate.minX : plate.maxX, tolerance: 0.5)
            }
            // The AX port includes its hit target. Inspect the ink diameter and continuous
            // corner radius in the native screenshot at the selected plate, at 100% zoom.
            rows.append("M66 visible card and ports\t18 pt radius / 10 pt dot\tscreenshot for separate pixel check")
        case "inside-container":
            let location = try box("workflow-body-location")
            check("M65 location.x", location.minX, 312); check("M65 location.y", location.minY, 60)
            check("M65 location.height", location.height, 36)
        case "empty-en":
            XCTAssertEqual(controls["workflow-left-tab-models"].firstMatch.label, "Model nodes")
            let hint = try box("workflow-canvas-empty")
            let available = CGRect(x: left.maxX + 8, y: left.minY,
                                   width: right.minX - left.maxX - 16, height: left.height)
            check("empty visible width", available.width, 556)
            XCTAssertTrue(available.contains(hint), "The full empty-state group should be visible between the sidebars.")

            // ContentUnavailableView includes system spacing in its AX frame. Measure the
            // actual visible symbol, heading and explanation in the staged dark QA window.
            let group = controls["workflow-canvas-empty"].firstMatch
            func textBox(_ value: String) throws -> CGRect {
                let matches = group.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", value, value))
                XCTAssertEqual(matches.count, 1)
                let element = matches.firstMatch
                return element.frame.offsetBy(dx: -origin.x, dy: -origin.y)
            }
            let title = try textBox("Select or Add a Workflow")
            let detail = try textBox("A workflow is committed only when you explicitly save or run it.")
            XCTAssertTrue(hint.contains(title) && hint.contains(detail))
            let screenshot = window.screenshot()
            measuredScreenshot = screenshot
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
            let sx = CGFloat(bitmap.pixelsWide) / window.frame.width
            let sy = CGFloat(bitmap.pixelsHigh) / window.frame.height
            XCTAssertGreaterThanOrEqual(sx, 1)
            XCTAssertEqual(sx, sy, accuracy: 0.01)
            rows.append("Window origin \(origin); screenshot \(bitmap.pixelsWide)×\(bitmap.pixelsHigh); px/pt \(sx), \(sy)")
            func luminance(_ x: Int, _ y: Int) throws -> CGFloat {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                    throw NSError(domain: "WP7.EmptyPromptPixel", code: 1)
                }
                return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
            }
            let scale = CGAffineTransform(scaleX: sx, y: sy)
            let roi = title.union(detail).applying(scale).integral
            let backgroundX = Int(roi.minX - 8 * sx)
            XCTAssertGreaterThanOrEqual(backgroundX, 0)
            var background: CGFloat = 0
            for y in Int(roi.minY)..<Int(roi.maxY) {
                background = max(background, try luminance(backgroundX, y))
            }
            // The dark QA canvas/grid is below 0.14 in the reference. Reject other
            // backgrounds and require agreement at both edges of the antialiasing band.
            XCTAssertLessThan(background, 0.25, "Expected the plain dark QA canvas.")
            rows.append("Adjacent canvas/grid maximum sRGB luma \(background)")
            let labelParts = title.divided(atDistance: title.height / 2, from: .minYEdge)
            for cutoff: CGFloat in [0.35, 0.55] {
                var ink = CGRect.null
                for (name, region) in [("symbol", labelParts.slice), ("heading", labelParts.remainder), ("detail", detail)] {
                    let pixels = region.applying(scale).integral
                    var count = 0
                    for y in Int(pixels.minY)..<Int(pixels.maxY) {
                        for x in Int(pixels.minX)..<Int(pixels.maxX) where try luminance(x, y) > cutoff {
                            ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                            count += 1
                        }
                    }
                    XCTAssertGreaterThan(CGFloat(count) / (sx * sy), 40, "Missing \(name) at cutoff \(cutoff).")
                    rows.append("\(name) \(count) pixels at cutoff \(cutoff)")
                }
                XCTAssertFalse(ink.isNull)
                let visible = ink.applying(scale.inverted())
                rows.append("Visible prompt bounds (pt) \(visible) at cutoff \(cutoff)")
                check("empty visible.centerX", visible.midX, available.midX, tolerance: 0.5)
                check("empty visible.centerY", visible.midY, available.midY, tolerance: 0.5)
            }
        default:
            XCTFail("Unknown WP7 geometry scene: " + scene)
        }
    }
}
