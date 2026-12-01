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
        func resize(_ width: CGFloat, _ height: CGFloat) throws {
            let size = CGSize(width: width, height: height)
            if window.frame.width != width {
                let right = window.coordinate(withNormalizedOffset: .init(dx: 1, dy: 0.5)).withOffset(.init(dx: -1, dy: 0))
                right.click(forDuration: 0.15, thenDragTo: right.withOffset(.init(dx: width - window.frame.width, dy: 0)))
            }
            if window.frame.height != height {
                let bottom = window.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 1)).withOffset(.init(dx: 0, dy: -1))
                bottom.click(forDuration: 0.15, thenDragTo: bottom.withOffset(.init(dx: 0, dy: height - window.frame.height)))
            }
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
