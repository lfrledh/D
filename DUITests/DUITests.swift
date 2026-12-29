import AppKit
import Darwin
import XCTest

extension Bundle {
    // The transfer type is shared by ordinary, isolated and renamed builds.
    var declaresWorkbenchCanvas: Bool {
        let types = infoDictionary?["UTExportedTypeDeclarations"] as? [[String: Any]]
        return types?.contains { $0["UTTypeIdentifier"] as? String == "org.d-workbench.canvas-item" } == true
    }
}

extension NSRunningApplication {
    func matchesWorkbench(_ bundle: Bundle) -> Bool {
        guard !isTerminated, let identifier = bundle.bundleIdentifier, !identifier.isEmpty,
              bundleIdentifier == identifier, let executable = bundle.executableURL else { return false }
        return bundleURL?.resolvingSymlinksInPath().path == bundle.bundleURL.resolvingSymlinksInPath().path
            && executableURL?.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path
    }
}

/// Native UI exercises use a DEBUG-only isolated settings/library session. Fixture
/// projects contain CPU-created PNGs and open through the system document URL event.
final class DUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testWelcomeOffersProjectActionsInResizableNativeWindow() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["new-project"].isEnabled)
        XCTAssertTrue(app.buttons["open-project"].isEnabled)
        XCTAssertTrue(app.buttons["open-model-library"].isEnabled)
        XCTAssertGreaterThanOrEqual(window.frame.width, 860)
        XCTAssertGreaterThanOrEqual(window.frame.height, 580)
        XCTAssertTrue(app.menuBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["generate"].exists, "Generation requires an open project.")
        recordScreenshot(app, name: "D native Liquid Glass welcome")
    }

    @MainActor
    func testNewProjectPanelCanBeCancelledWithoutChangingWelcome() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 10))

        app.buttons["new-project"].click()
        let panel = try nativePanel(in: app, identifier: "save-panel")
        recordScreenshot(app, name: "D native new-project panel")
        app.typeKey(.escape, modifierFlags: [])

        XCTAssertTrue(panel.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["new-project"].isEnabled)
        XCTAssertTrue(app.buttons["open-project"].isEnabled)
        XCTAssertFalse(app.buttons["generate"].exists)
    }

    @MainActor
    func testNativeNewAndOpenKeyboardCommandsPresentCancellablePanels() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 10))

        // These are the actual File menu commands; no test-only app action is installed.
        for shortcut in ["n", "o"] {
            app.typeKey(shortcut, modifierFlags: .command)
            let panel = try nativePanel(in: app, identifier: shortcut == "n" ? "save-panel" : "open-panel")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(panel.waitForNonExistence(timeout: 8))
            XCTAssertTrue(app.buttons["new-project"].isEnabled)
            XCTAssertTrue(app.buttons["open-project"].isEnabled)
        }
    }

    @MainActor
    func testClosingWelcomeWindowKeepsHostAliveAndModelManagerCanReopen() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 10))
        let host = try frontmostTestHost(app)
        let processID = host.processIdentifier

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 8))
        // Observe the process before sending any reopening command. activate()/launch()
        // would hide an unintended app termination by starting a replacement process.
        XCTAssertFalse(app.wait(for: .notRunning, timeout: 1))
        XCTAssertNotEqual(app.state, .notRunning)
        XCTAssertFalse(host.isTerminated)

        app.typeKey("m", modifierFlags: [.command, .shift])
        let done = app.buttons["child-panel-close"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, processID)
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["new-project"].isEnabled)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertFalse(host.isTerminated)
    }

    @MainActor
    func testModelManagerWorksWithoutProjectAndKeepsProjectCommandsModal() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["open-model-library"].waitForExistence(timeout: 10))
        app.buttons["open-model-library"].click()

        let done = app.buttons["child-panel-close"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let add = labeled(app.buttons, "Add Local Model…", "添加本地模型…")
        let catalog = labeled(app.buttons, "New Download…", "新建下载…")
        let empty = labeled(app.staticTexts, "No models yet", "还没有模型")
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertTrue(add.isEnabled)
        XCTAssertTrue(catalog.isEnabled)

        // An empty library offers onboarding. An empty search offers a way to clear it.
        // SwiftUI exposes the manager's identifier on the embedded native field.
        let resourceSearch = app.textFields.matching(NSPredicate(format: "placeholderValue IN %@",
            ["Search models", "搜索模型"])).firstMatch
        XCTAssertTrue(resourceSearch.waitForExistence(timeout: 5))
        resourceSearch.click()
        resourceSearch.typeText("Klein")
        resourceSearch.typeKey(.return, modifierFlags: [])
        let noMatch = labeled(app.staticTexts, "No matching models", "没有匹配模型")
        XCTAssertTrue(noMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(empty.exists)
        resourceSearch.typeKey("a", modifierFlags: .command)
        resourceSearch.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(noMatch.exists)

        let windows = app.windows.count
        let dialogs = app.dialogs.count
        let sheets = app.sheets.count
        // New/Open must not place another native picker over the model manager.
        for shortcut in ["n", "o"] {
            app.typeKey(shortcut, modifierFlags: .command)
            XCTAssertEqual(app.windows.count, windows)
            XCTAssertEqual(app.dialogs.count, dialogs)
            XCTAssertEqual(app.sheets.count, sheets)
            XCTAssertTrue(done.isEnabled)
        }
        catalog.click()
        let search = app.textFields.matching(NSPredicate(format: "placeholderValue IN %@",
            ["Search supported models", "搜索支持的模型"])).firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.click()
        let modelName = "FLUX.2 Klein 4B · Q8"
        // Commit marked text before inspecting results when a composing input source is active.
        search.typeText("Klein")
        search.typeKey(.return, modifierFlags: [])
        let title = labeled(app.staticTexts, modelName, modelName)
        func toggleForExactModel() throws -> XCUIElement {
            XCTAssertTrue(title.waitForExistence(timeout: 8))
            let titleFrame = title.frame
            let toggles = app.switches.allElementsBoundByIndex + app.checkBoxes.allElementsBoundByIndex
            let matches = toggles.filter { control in
                let frame = control.frame
                return control.isEnabled && (control.label == modelName
                    || (abs(frame.midY - titleFrame.midY) <= 2 && frame.minX >= titleFrame.maxX - 1))
            }
            XCTAssertEqual(matches.count, 1, "Title \(titleFrame), choices \(toggles.map { $0.frame })")
            return try XCTUnwrap(matches.first)
        }
        try clickCenter(toggleForExactModel(), in: app)
        let review = labeled(app.buttons, "Review Download Details (1)", "查看下载信息（1 项）")
        XCTAssertTrue(review.isEnabled)
        review.click()
        XCTAssertTrue(labeled(app.buttons, "Change…", "更改…").waitForExistence(timeout: 8))
        // Details are behind the per-model disclosure, not on the summary row.
        let details = app.descendants(matching: .disclosureTriangle).matching(NSPredicate(format:
            "label BEGINSWITH %@ OR label BEGINSWITH %@", "License: ", "许可：")).firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        try clickCenter(details, in: app)
        let repository = "mzbac/FLUX.2-klein-4B-q8"
        XCTAssertTrue(labeled(app.staticTexts, repository, repository).waitForExistence(timeout: 8))
        XCTAssertEqual((details.value as? NSNumber)?.boolValue, true)
        XCTAssertTrue(labeled(app.staticTexts,
            "Limited testing on M4 / 16 GiB; approximately 8 GiB budget per task.",
            "M4 / 16 GiB 上已有有限实测；约需 8 GiB 单任务预算。").exists)
        let useTarget = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@",
                                    "Use this model for", "将此模型用于")
        XCTAssertFalse(app.checkBoxes.matching(useTarget).firstMatch.exists)
        XCTAssertFalse(app.switches.matching(useTarget).firstMatch.exists)
        XCTAssertFalse(labeled(app.buttons, "Use for the Specified Target", "用于已指定的目标").exists)
        recordScreenshot(app, name: "Exact Klein model and destination with no open project")
        labeled(app.buttons, "Back to Selection", "返回选择").click()
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        try clickCenter(toggleForExactModel(), in: app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 8))
        recordScreenshot(app, name: "D model manager without an open project")
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["new-project"].isEnabled)

        app.typeKey("m", modifierFlags: [.command, .shift])
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testExistingModelPickerCancelReturnsToManagerWithoutRegistration() throws {
        let app = try launchWithUnavailableAutomaticProject()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["open-model-library"].waitForExistence(timeout: 10))
        app.buttons["open-model-library"].click()
        let add = labeled(app.buttons, "Add Local Model…", "添加本地模型…")
        let empty = labeled(app.staticTexts, "No models yet", "还没有模型")
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertTrue(add.isEnabled)
        add.click()
        let folder = labeled(app.buttons, "Choose Model Folder…", "选择模型文件夹…")
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        // Element.click tries to auto-scroll the entire modal ScrollView on macOS.
        // Hit the actual button centre within the visible host, then require the native panel.
        try clickCenter(folder, in: app)
        let picker = try nativePanel(in: app, identifier: "open-panel")
        XCTAssertFalse(folder.isEnabled && folder.isHittable)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(picker.waitForNonExistence(timeout: 8))
        XCTAssertTrue(folder.isEnabled)
        XCTAssertFalse(labeled(app.buttons, "Add Model", "添加模型").exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(folder.waitForNonExistence(timeout: 8))
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertTrue(add.isEnabled)
        let close = app.buttons["child-panel-close"].firstMatch
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
    }

    private func labeled(_ elements: XCUIElementQuery, _ english: String, _ chinese: String) -> XCUIElement {
        let names = [english, chinese]
        return elements.matching(NSPredicate(format: "label IN %@ OR title IN %@ OR value IN %@", names, names, names)).firstMatch
    }

    @MainActor
    func testNamedProjectReopensInWorkbenchWithOriginalAssetsAndDraftsIntact() throws {
        let fixture = try makeExplorationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let original = try readFixtureManifest(fixture)
        let priorAssets = try XCTUnwrap(original["assets"] as? [[String: Any]])
        let originalMedia = try priorAssets.map { asset in
            let relative = try XCTUnwrap(asset["relativePath"] as? String)
            return try Data(contentsOf: fixture.appendingPathComponent(relative))
        }
        let token = UUID().uuidString
        for _ in 0..<2 {
            let app = configuredApp(sessionID: token)
            XCTAssertEqual(app.state, .notRunning)
            app.open(fixture)
            defer { if app.state != .notRunning { app.terminate() } }
            let window = app.windows["workbench"]
            XCTAssertTrue(window.waitForExistence(timeout: 10))
            // The window appears with the automatic workspace first. Opening the menu before
            // the project arrives shows that workspace's commands, so wait for the project.
            let opened = window.descendants(matching: .any).matching(identifier: "workbench-project-menu")
                .matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", "Exploration", "Exploration", "Exploration")).firstMatch
            XCTAssertTrue(opened.waitForExistence(timeout: 20), "The window never showed the opened project")
            let file = app.menuBars.firstMatch.menuBarItems.matching(NSPredicate(
                format: "title IN %@ OR label IN %@", ["File", "文件"], ["File", "文件"])).firstMatch
            XCTAssertTrue(file.waitForExistence(timeout: 8))
            file.click()
            let labels = ["Project Files and Backups…", "项目文件与备份…"]
            let command = file.menuItems.matching(NSPredicate(
                format: "title IN %@ OR label IN %@", labels, labels)).firstMatch
            XCTAssertTrue(command.waitForExistence(timeout: 8))
            XCTAssertTrue(command.isEnabled)
            command.click()
            // Project Files names the actual assets from the currently displayed project's store.
            for name in ["Warm candidate", "Cool candidate"] {
                XCTAssertTrue(app.staticTexts[name].firstMatch.waitForExistence(timeout: 10))
            }
            app.typeKey(.escape, modifierFlags: [])
            app.typeKey("q", modifierFlags: .command)
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 12))
            let saved = try readFixtureManifest(fixture)
            XCTAssertEqual(saved["id"] as? String, original["id"] as? String)
            let documents = try XCTUnwrap(saved["documents"] as? [[String: Any]])
            XCTAssertEqual(Set(documents.compactMap { $0["id"] as? String }), [fixtureFirstDocument, fixtureSecondDocument])
            let first = try XCTUnwrap(documents.first { $0["id"] as? String == fixtureFirstDocument })
            XCTAssertEqual((first["draft"] as? [String: Any])?["prompt"] as? String, "An unfinished draft")
            XCTAssertEqual(first["selectedAssetID"] as? String, fixtureFirstAsset)
            let assets = try XCTUnwrap(saved["assets"] as? [[String: Any]])
            XCTAssertEqual(Set(assets.compactMap { $0["id"] as? String }), [fixtureFirstAsset, fixtureSecondAsset])
            for (originalAsset, bytes) in zip(priorAssets, originalMedia) {
                let saved = try XCTUnwrap(assets.first { $0["id"] as? String == originalAsset["id"] as? String })
                let path = try XCTUnwrap(saved["relativePath"] as? String)
                XCTAssertEqual(try Data(contentsOf: fixture.appendingPathComponent(path)), bytes)
            }
        }
    }

    /// R001: a double-clicked project that cannot open must say so, never just leave the
    /// previous workspace on screen. The next project then still opens in the same window.
    @MainActor
    func testUnreadableProjectFromFinderReportsTheFailureThenAnotherOpens() async throws {
        let fixture = try makeExplorationFixture()
        let folder = fixture.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("Broken.dproject", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: false)
        let bytes = Data("not a project".utf8)
        try bytes.write(to: broken.appendingPathComponent("project.json"))
        let app = configuredApp(sessionID: UUID().uuidString)
        app.open(broken)
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["workbench"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let titles = ["Action Not Completed", "操作未完成"]
        let failure = app.descendants(matching: .any).matching(NSPredicate(
            format: "label IN %@ OR title IN %@ OR value IN %@", titles, titles, titles)).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 20), "The failed open left no message")
        recordScreenshot(app, name: "Unreadable project message")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "{cause}", "{cause}"))
            .firstMatch.exists, "The message shows a placeholder instead of the reason")
        labeled(app.buttons, "Done", "完成").click()
        XCTAssertTrue(failure.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: broken.appendingPathComponent("project.json")), bytes)
        try await openInRunningApp(fixture, host: frontmostTestHost(app))
        let opened = window.descendants(matching: .any).matching(identifier: "workbench-project-menu")
            .matching(NSPredicate(format: "label CONTAINS %@", "Exploration")).firstMatch
        XCTAssertTrue(opened.waitForExistence(timeout: 20), "The next project did not open")
    }

    @MainActor
    private func frontmostTestHost(_ app: XCUIApplication) throws -> NSRunningApplication {
        let host = try XCTUnwrap(NSWorkspace.shared.frontmostApplication)
        guard app.state == .runningForeground,
              let token = app.launchEnvironment["D_UI_TEST_SESSION"], UUID(uuidString: token) != nil,
              let url = host.bundleURL, let bundle = Bundle(url: url), bundle.declaresWorkbenchCanvas,
              host.matchesWorkbench(bundle), let identifier = host.bundleIdentifier,
              NSRunningApplication.runningApplications(withBundleIdentifier: identifier) == [host],
              NSWorkspace.shared.frontmostApplication == host else {
            throw TestHostError.unexpectedInstance
        }
        return host
    }

    private enum TestHostError: Error { case unexpectedInstance }

    private nonisolated static func drawnWidth(for pid: Int) -> CGFloat {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              !windows.isEmpty else { return -1 }
        return windows.filter { $0[kCGWindowOwnerPID as String] as? Int == pid && $0[kCGWindowLayer as String] as? Int == 0 }
            .compactMap { ($0[kCGWindowBounds as String] as? [String: CGFloat])?["Width"] }.max() ?? 0
    }

    /// XCUIApplication.open starts a second copy, which the model library lock refuses.
    /// Launch Services delivers the request to the copy already on screen, as Finder does.
    @MainActor
    private func openInRunningApp(_ project: URL, host: NSRunningApplication) async throws {
        guard !host.isTerminated, NSWorkspace.shared.frontmostApplication == host,
              let bundle = host.bundleURL else { throw TestHostError.unexpectedInstance }
        let reused = try await NSWorkspace.shared.open([project], withApplicationAt: bundle, configuration: .init())
        guard reused == host, reused.processIdentifier == host.processIdentifier else {
            throw TestHostError.unexpectedInstance
        }
        // Stage Manager can activate D and still leave its window as a side-strip thumbnail,
        // which accessibility reports at full size. The window server knows the drawn size.
        let pid = Int(reused.processIdentifier)
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in Self.drawnWidth(for: pid) >= 900 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, "The window is not on screen at full size: \(Self.drawnWidth(for: pid))")
    }

    /// R001: the window returns at full size however it was left.
    @MainActor
    func testFinderOpenShowsTheWindowWhenVisibleMinimizedOrClosed() async throws {
        let first = try makeExplorationFixture(), second = try makeExplorationFixture(name: "Another")
        defer {
            for project in [first, second] { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        }
        let app = configuredApp(sessionID: UUID().uuidString)
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["workbench"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        func expectProject(_ name: String, _ state: String) {
            let menu = window.descendants(matching: .any).matching(identifier: "workbench-project-menu")
                .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 20), state)
            XCTAssertEqual(app.windows.matching(identifier: "workbench").count, 1, state)
        }
        XCTAssertTrue(window.descendants(matching: .any)["workbench-entry-workflow"].firstMatch.waitForExistence(timeout: 15))
        let host = try frontmostTestHost(app)
        try await openInRunningApp(first, host: host)
        expectProject("Exploration", "visible")
        let pid = Int(host.processIdentifier)
        app.typeKey("m", modifierFlags: .command)
        let minimized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            Self.drawnWidth(for: pid) == 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [minimized], timeout: 5), .completed, "Window did not minimize")
        try await openInRunningApp(second, host: host)
        expectProject("Another", "minimized")
        window.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 10))
        guard app.state == .runningForeground else { return XCTFail("Closing the window ended D") }
        try await openInRunningApp(first, host: host)
        expectProject("Exploration", "closed")
    }

    /// R001: opening another project from Finder over unsaved workflow edits asks first.
    /// Cancel keeps the edit and the project, Discard writes nothing, Save writes it.
    @MainActor
    func testFinderOpenOverUnsavedWorkflowHonorsCancelDiscardAndSave() async throws {
        let first = try makeExplorationFixture(), second = try makeExplorationFixture(name: "Another")
        defer {
            for project in [first, second] { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        }
        func savedNode() throws -> Bool {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: first, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            return try files.contains { try $0.pathExtension == "json" && String(contentsOf: $0, encoding: .utf8).contains("d.text.template") }
        }
        let app = configuredApp(sessionID: UUID().uuidString)
        app.open(first)
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["workbench"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let all = window.descendants(matching: .any)
        func project(_ name: String) -> XCUIElement {
            all.matching(identifier: "workbench-project-menu").matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        XCTAssertTrue(project("Exploration").waitForExistence(timeout: 20))
        let host = try frontmostTestHost(app)
        let nodes = canvasCards(in: window)
        func addNode() {
            all["workbench-entry-workflow"].firstMatch.click()
            dragTemplateNode(in: window, to: .init(dx: 0.35, dy: 0.4))
            XCTAssertTrue(nodes.firstMatch.waitForExistence(timeout: 5), "The node did not reach the canvas")
        }
        func answer(_ english: String, _ chinese: String) {
            let button = labeled(app.buttons, english, chinese)
            XCTAssertTrue(button.waitForExistence(timeout: 8), "No question before leaving unsaved work")
            recordScreenshot(app, name: "Before " + english)
            button.click()
            XCTAssertTrue(button.waitForNonExistence(timeout: 5))
        }
        addNode()
        XCTAssertFalse(try savedNode())
        try await openInRunningApp(second, host: host)
        answer("Cancel", "取消")
        XCTAssertTrue(project("Exploration").exists && nodes.firstMatch.exists)
        XCTAssertFalse(try savedNode())

        try await openInRunningApp(second, host: host)
        answer("Close Without Saving", "不保存并关闭")
        XCTAssertTrue(project("Another").waitForExistence(timeout: 10))
        XCTAssertFalse(try savedNode())

        try await openInRunningApp(first, host: host)
        XCTAssertTrue(project("Exploration").waitForExistence(timeout: 10), "A clean project must not ask")
        XCTAssertTrue(nodes.firstMatch.waitForNonExistence(timeout: 5), "The discarded node came back")
        addNode()
        try await openInRunningApp(second, host: host)
        answer("Save and Close", "保存并关闭")
        XCTAssertTrue(project("Another").waitForExistence(timeout: 10))
        XCTAssertTrue(try savedNode())
        try await openInRunningApp(first, host: host)
        XCTAssertTrue(project("Exploration").waitForExistence(timeout: 10))
        all["workbench-entry-workflow"].firstMatch.click()
        XCTAssertTrue(nodes.firstMatch.waitForExistence(timeout: 10), "The saved node is missing after reopening")
        recordScreenshot(app, name: "Saved node after reopening")
    }

    /// A card is "workflow-node-" plus its UUID; its ports and actions carry longer names.
    @MainActor
    private func canvasCards(in window: XCUIElement) -> XCUIElementQuery {
        window.descendants(matching: .any).matching(NSPredicate(format: "identifier MATCHES %@", "workflow-node-[0-9A-Fa-f-]{36}"))
    }

    /// A real pointer drag of the Text Template program from the left sidebar to the canvas.
    @MainActor
    private func dragTemplateNode(in window: XCUIElement, to point: CGVector) {
        let all = window.descendants(matching: .any)
        let blank = labeled(all, "Blank Workflow", "空白工作流")
        if blank.exists { blank.click() }
        let programs = all["workflow-left-tab-programs"].firstMatch
        XCTAssertTrue(programs.waitForExistence(timeout: 10))
        programs.click()
        let source = all["shared-library-entry-operation:d.text.template"].firstMatch
        let folder = labeled(all, "Transform and process", "转换与处理")
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        if !source.exists { folder.click() }
        XCTAssertTrue(source.waitForExistence(timeout: 5), "The program is not listed")
        source.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5)).click(forDuration: 0.25,
            thenDragTo: all["workflow-graph-surface"].firstMatch.coordinate(withNormalizedOffset: point))
    }

    /// WP7 M62/M63 on a scene the test stages itself: the run bar and the corner tools keep
    /// the frames that are drawn, including after the canvas has been laid out at other widths.
    @MainActor
    func testRunBarAndCornerToolsReportTheirDrawnFrames() throws {
        let app = configuredApp(sessionID: UUID().uuidString)
        app.launch()
        defer { app.terminate() }
        let window = app.windows["workbench"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let controls = window.descendants(matching: .any)
        let entry = controls["workbench-entry-workflow"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 15))
        entry.click()
        let dock = controls["workflow-run-dock"].firstMatch
        XCTAssertTrue(dock.waitForExistence(timeout: 10))
        var rows: [String] = []
        defer {
            let data = XCTAttachment(string: rows.joined(separator: "\n"))
            data.name = "Run bar frames"; data.lifetime = .keepAlways; add(data)
            recordScreenshot(app, name: "Run bar")
        }
        func measure(_ step: String, after actionApplied: () -> Bool = { true }) {
            let anchors = ["canvas-inspector-toggle-plate", "canvas-library-toggle-plate", "workflow-run-dock",
                           "workflow-records", "workflow-canvas-hand", "workflow-canvas-reset-zoom"]
                .map { controls[$0].firstMatch }
            var prior: [CGRect] = [], stable = 0
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                let current = anchors.map { $0.exists ? $0.frame : .zero }
                stable = current == prior && !current.contains(where: { $0.isEmpty }) && actionApplied() ? stable + 1 : 0
                if stable >= 2 { break }
                prior = current
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            } while ContinuousClock.now < deadline
            XCTAssertGreaterThanOrEqual(stable, 2, step + ": frames did not settle")
            let origin = window.frame.origin
            func box(_ id: String) -> CGRect { controls[id].firstMatch.frame.offsetBy(dx: -origin.x, dy: -origin.y) }
            let left = box("canvas-inspector-toggle-plate"), right = box("canvas-library-toggle-plate")
            let bar = box("workflow-run-dock"), records = box("workflow-records"), summary = box("workflow-run-summary")
            let hand = box("workflow-canvas-hand"), zoom = box("workflow-canvas-reset-zoom")
            rows.append("\(step) window \(window.frame.size) left \(left) right \(right) bar \(bar) summary \(summary) records \(records) hand \(hand) zoom \(zoom)")
            XCTAssertEqual(bar.midX, (left.maxX + right.minX) / 2, accuracy: 0.5, step + ": run bar center")
            XCTAssertEqual(bar.height, 44, accuracy: 1, step)
            XCTAssertEqual(bar.maxX - records.maxX, 6, accuracy: 1, step + ": records button inside the bar")
            XCTAssertEqual(hand.width, 36, accuracy: 1, step); XCTAssertEqual(hand.height, 36, accuracy: 1, step)
            XCTAssertEqual(zoom.height, 36, accuracy: 1, step)
            XCTAssertEqual(zoom.minX - hand.maxX, 8, accuracy: 1, step)
            XCTAssertEqual(right.minX - zoom.maxX, 16, accuracy: 1, step)
            XCTAssertEqual(hand.midY, zoom.midY, accuracy: 0.5, step)
        }
        continueAfterFailure = true
        func toggle(_ id: String, _ step: String) {
            let plate = controls[id + "-plate"].firstMatch
            let before = plate.frame
            XCTAssertFalse(before.isEmpty)
            controls[id].firstMatch.click()
            measure(step) {
                plate.exists && abs(plate.frame.width - before.width) > 1
            }
        }
        measure("first")
        for (name, id) in [("left", "canvas-inspector-toggle"), ("right", "canvas-library-toggle")] {
            toggle(id, name + " toggled")
            toggle(id, name + " restored")
        }
        // Nodes, a run target and the unsaved state each change what the bar contains.
        for (count, point) in [CGVector(dx: 0.6, dy: 0.5), CGVector(dx: 0.35, dy: 0.35)].enumerated() {
            dragTemplateNode(in: window, to: point)
            let cards = canvasCards(in: window)
            let landed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in cards.count == count + 1 }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 5), .completed, "Drop \(count + 1) did not add one node")
            measure("node \(count + 1)")
        }
        app.typeKey("s", modifierFlags: .command)
        measure("saved") {
            let menu = controls["workflow-management-menu"].firstMatch
            let status = controls["workflow-save-status"].firstMatch
            let saved = ["Saved", "已保存"]
            return (menu.exists && saved.contains(menu.value as? String ?? ""))
                || (status.exists && saved.contains(status.label))
        }
        for (name, id) in [("left", "canvas-inspector-toggle"), ("right", "canvas-library-toggle")] {
            toggle(id, "nodes, " + name + " toggled")
        }
    }

    /// R028: after a real drag into the canvas, or one released where nothing accepts it,
    /// each of the next ten clicks must take effect.
    @MainActor
    func testCanvasDragRoutesKeepTheNextTenClicksWorking() throws {
        for language in ["en", "zh-Hans"] {
            let project = try makeExplorationFixture()
            let app = configuredApp(sessionID: UUID().uuidString)
            app.launchArguments += ["-D.UILanguage.Selection", language]
            app.open(project)
            defer { app.terminate(); try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
            let window = app.windows["workbench"], all = window.descendants(matching: .any)
            XCTAssertTrue(all["workbench-project-menu"].firstMatch.waitForExistence(timeout: 20))
            all["workbench-entry-workflow"].firstMatch.click()
            let cards = canvasCards(in: window), surface = all["workflow-graph-surface"].firstMatch
            func landed(_ count: Int, _ route: String) {
                let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in cards.count == count }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 6), .completed, "\(language) \(route): \(cards.count) nodes")
            }
            dragTemplateNode(in: window, to: .init(dx: 0.4, dy: 0.3)); landed(1, "program")
            expectTenClicks(app, language + " program")
            // Released over the sidebar's own tabs, which accept nothing.
            all["shared-library-entry-operation:d.text.template"].firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5))
                .click(forDuration: 0.25, thenDragTo: all["workflow-left-tab-programs"].firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)))
            landed(1, "refused"); expectTenClicks(app, language + " refused")
            all["workflow-left-tab-models"].firstMatch.click()
            recordScreenshot(app, name: language + " models")
            let tree = XCTAttachment(string: window.debugDescription); tree.name = language + " tree"; tree.lifetime = .keepAlways; add(tree)
            let asset = all.matching(NSPredicate(format: "identifier BEGINSWITH 'shared-library-entry-asset'")).firstMatch
            if !asset.exists { all["canvas-library-toggle"].firstMatch.click() }
            XCTAssertTrue(asset.waitForExistence(timeout: 8), language + ": no asset is listed")
            asset.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5)).click(forDuration: 0.25,
                thenDragTo: surface.coordinate(withNormalizedOffset: .init(dx: 0.45, dy: 0.6)))
            landed(2, "asset"); expectTenClicks(app, language + " asset")
            recordScreenshot(app, name: language + " after routes")
        }
    }

    /// R028: drags that change what is on screen while the button is still down.
    @MainActor
    func testCrossPageDragRoutesKeepTheNextTenClicksWorking() throws {
        for language in ["en", "zh-Hans"] {
            let project = try makeExplorationFixture()
            let app = configuredApp(sessionID: UUID().uuidString)
            app.launchArguments += ["-D.UILanguage.Selection", language]
            app.open(project)
            defer { app.terminate(); try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
            let window = app.windows["workbench"], all = window.descendants(matching: .any)
            XCTAssertTrue(all["workbench-project-menu"].firstMatch.waitForExistence(timeout: 20))
            let workflow = all["workbench-entry-workflow"].firstMatch, quick = all["workbench-entry-quick"].firstMatch
            workflow.click()
            let blank = labeled(all, "Blank Workflow", "空白工作流")
            XCTAssertTrue(blank.waitForExistence(timeout: 8)); blank.click()
            let cards = canvasCards(in: window), surface = all["workflow-graph-surface"].firstMatch
            func landed(_ count: Int, _ route: String) {
                let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in cards.count == count }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 6), .completed, "\(language) \(route): \(cards.count) nodes")
            }
            func grab(_ element: XCUIElement) -> CGPoint { CGPoint(x: element.frame.minX + element.frame.width * 0.3, y: element.frame.midY) }
            let model = all.matching(NSPredicate(format: "identifier BEGINSWITH 'model-variant-card-'")).firstMatch
            XCTAssertTrue(model.waitForExistence(timeout: 8), language + ": no model card")
            model.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5)).click(forDuration: 0.25,
                thenDragTo: surface.coordinate(withNormalizedOffset: .init(dx: 0.4, dy: 0.25)))
            landed(1, "model"); expectTenClicks(app, language + " model")

            // The library panel covers the canvas and closes once the drag leaves it.
            all["workbench-global-library"].firstMatch.click()
            let panelRow = app.descendants(matching: .any)["shared-library-results"].firstMatch
                .descendants(matching: .staticText).matching(NSPredicate(format: "value == 'Warm candidate'")).firstMatch
            XCTAssertTrue(panelRow.waitForExistence(timeout: 8), language + ": the library lists no asset")
            // Released over the panel's own details, which accept nothing. The List behind the
            // row must not keep waiting for the button and take the next click.
            let scope = app.descendants(matching: .button).matching(NSPredicate(format: "label IN %@", ["Data resources", "数据资产"]))
            XCTAssertEqual(scope.count, 1, language)
            let panel = app.descendants(matching: .any)["shared-library-results"].firstMatch.frame
            try dragPointer([grab(panelRow), CGPoint(x: panel.maxX + 60, y: panel.midY)], hold: 0.4,
                            then: CGPoint(x: panel.maxX + 80, y: panel.midY))
            scope.firstMatch.click()
            let filtered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in scope.count == 2 }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [filtered], timeout: 4), .completed, language + ": the click after a list drag had no effect")
            app.descendants(matching: .button).matching(NSPredicate(format: "label IN %@", ["All resources", "全部资产"])).firstMatch.click()
            XCTAssertTrue(panelRow.waitForExistence(timeout: 4), language)
            let below = CGPoint(x: window.frame.midX - 60, y: window.frame.maxY - 95)
            try dragPointer([grab(panelRow), below], hold: 0.8, then: CGPoint(x: below.x - 20, y: below.y - 70))
            landed(2, "library panel"); expectTenClicks(app, language + " library panel")

            let asset = all.matching(NSPredicate(format: "identifier BEGINSWITH 'shared-library-entry-asset'")).firstMatch
            if !asset.exists { all["canvas-library-toggle"].firstMatch.click() }
            XCTAssertTrue(asset.waitForExistence(timeout: 8))
            try dragPointer([grab(asset), CGPoint(x: quick.frame.midX, y: quick.frame.midY)], hold: 1.2,
                            then: CGPoint(x: window.frame.midX, y: window.frame.maxY - 30))
            let attached = all.matching(NSPredicate(format: "identifier BEGINSWITH 'chat-attachment-remove-'")).firstMatch
            let reached = attached.waitForExistence(timeout: 6)
            recordScreenshot(app, name: language + " chat")
            XCTAssertTrue(reached, language + ": the asset did not reach the chat input")
            expectTenClicks(app, language + " chat", sides: ["chat-inspector", "chat-sessions"], pages: [workflow, quick])
        }
    }

    /// One mouse press that travels through every point, waits at the last of them, and is
    /// released at `end`. XCUITest's own drag has a single leg, and D opens its other
    /// workbench only while a dragged asset waits over that button.
    @MainActor
    private func dragPointer(_ points: [CGPoint], hold: TimeInterval, then end: CGPoint) throws {
        func new(_ name: String) throws -> AnyObject {
            let type = try XCTUnwrap(NSClassFromString(name) as? NSObject.Type, name)
            return try XCTUnwrap(type.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue())
        }
        func method<T>(_ object: AnyObject, _ name: String, _: T.Type) throws -> T {
            let found = try XCTUnwrap(class_getInstanceMethod(type(of: object), NSSelectorFromString(name)), name)
            return unsafeBitCast(method_getImplementation(found), to: T.self)
        }
        typealias Start = @convention(c) (AnyObject, Selector, CGPoint) -> Unmanaged<AnyObject>
        typealias Button = @convention(c) (AnyObject, Selector, UInt64, Double, UInt64) -> Void
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double, Double) -> Void
        typealias Drag = @convention(c) (AnyObject, Selector, UInt64, CGPoint, Double, Double) -> Void
        let begin = "initForMouseEventsAtLocation:", press = "pressButton:atOffset:clickCount:"
        let release = "releaseButton:atOffset:clickCount:", move = "moveMouseToPoint:atOffset:duration:"
        let drag = "dragWithButton:toPoint:atOffset:duration:"
        let empty = try new("XCPointerEventPath")
        let path = try method(empty, begin, Start.self)(empty, NSSelectorFromString(begin), points[0]).takeUnretainedValue()
        // The start location only describes the pointer; it still has to be moved there.
        try method(path, move, Move.self)(path, NSSelectorFromString(move), points[0], 0, 0.1)
        try method(path, press, Button.self)(path, NSSelectorFromString(press), 1, 0.3, 1)
        var time = 0.6
        let route = points.dropFirst() + [end]
        for (index, point) in route.enumerated() {
            try method(path, drag, Drag.self)(path, NSSelectorFromString(drag), 1, point, time, 0.8)
            time += 0.8 + (index == route.count - 2 ? hold : 0.4)
        }
        try method(path, release, Button.self)(path, NSSelectorFromString(release), 1, time, 1)
        let record = try XCTUnwrap(new("XCSynthesizedEventRecord").perform(NSSelectorFromString("initWithName:"), with: "Drag with a stop")?.takeUnretainedValue())
        _ = record.perform(NSSelectorFromString("addPointerEventPath:"), with: path)
        let synthesizer = try XCTUnwrap(XCUIDevice.shared.perform(NSSelectorFromString("eventSynthesizer"))?.takeUnretainedValue())
        let sent = expectation(description: "Pointer path")
        let completion: @convention(block) (Bool, NSError?) -> Void = { ok, error in
            XCTAssertTrue(ok, String(describing: error)); sent.fulfill()
        }
        _ = synthesizer.perform(NSSelectorFromString("synthesizeEvent:completion:"), with: record, with: completion)
        wait(for: [sent], timeout: time + 10)
    }

    /// Ten clicks with no retry: both sidebars, two mode buttons, and settings.
    @MainActor
    private func expectTenClicks(_ app: XCUIApplication, _ route: String,
                                 sides: [String] = ["canvas-inspector", "canvas-library"], pages: [XCUIElement]? = nil) {
        let window = app.windows["workbench"], all = window.descendants(matching: .any)
        var number = 0
        func click(_ element: XCUIElement, _ changed: @escaping () -> Bool) {
            number += 1
            element.click()
            let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in changed() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 4), .completed, "\(route): click \(number) had no effect")
        }
        func toggle(_ side: String) {
            let plate = all["\(side)-toggle-plate"].firstMatch, wasOpen = plate.frame.width > 100
            click(all["\(side)-toggle"].firstMatch) { (plate.frame.width > 100) != wasOpen }
        }
        for side in sides { toggle(side); toggle(side) }
        let page = all[sides[0] + "-toggle"].firstMatch
        let modes = pages ?? [all["workbench-entry-quick"].firstMatch, all["workbench-entry-workflow"].firstMatch]
        click(modes[0]) { !page.exists }
        click(modes[1]) { page.exists }
        let close = app.descendants(matching: .any)["child-panel-close"].firstMatch
        click(all["workbench-global-settings"].firstMatch) { close.exists }
        click(close) { !close.exists }
        toggle(sides[0]); toggle(sides[0])
        XCTAssertEqual(number, 10)
    }

    private let fixtureFirstDocument = "10000000-0000-0000-0000-000000000001"
    private let fixtureSecondDocument = "10000000-0000-0000-0000-000000000002"
    private let fixtureFirstAsset = "20000000-0000-0000-0000-000000000001"
    private let fixtureSecondAsset = "20000000-0000-0000-0000-000000000002"

    @MainActor
    private func makeExplorationFixture(name: String = "Exploration") throws -> URL {
        // The system denies D writes inside another app's container, and D then opens the
        // project read-only. The runner's entitlement covers only this shared folder, so
        // the normal open event can hand D a project it may save. /private/tmp cannot serve:
        // its public path /tmp is a symbolic link, which D refuses for projects.
        let root = URL(fileURLWithPath: "/Users/Shared/D-UITests", isDirectory: true).appendingPathComponent("D-UI-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent(name + ".dproject", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("Tasks"), withIntermediateDirectories: true)
        let date = Date().timeIntervalSinceReferenceDate
        var assets: [[String: Any]] = []
        var jobs: [[String: Any]] = []
        for index in 0..<2 {
            let job = UUID().uuidString
            let asset = index == 0 ? fixtureFirstAsset : fixtureSecondAsset
            let path = "Tasks/\(job)-\(UUID())/image.png"
            let url = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let width = index == 0 ? 1024 : 768
            let height = index == 0 ? 768 : 1024
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            (index == 0 ? NSColor.systemOrange : NSColor.systemBlue).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
            NSColor.white.setFill()
            NSBezierPath(rect: NSRect(x: 128, y: 128, width: 192, height: 512)).fill()
            NSGraphicsContext.restoreGraphicsState()
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
            assets.append(["id": asset, "jobID": job, "relativePath": path, "mediaType": "image/png", "role": "result",
                "createdAt": date, "metadata": ["width": width, "height": height, "bitDepth": 8],
                "name": index == 0 ? "Warm candidate" : "Cool candidate", "isFavorite": false, "note": ""])
            jobs.append(["id": job, "documentID": fixtureFirstDocument, "createdAt": date, "state": "completed",
                "artifactIDs": [asset], "resultMetadata": [:], "request": ["id": job,
                "model": ["directory": root.absoluteString, "revision": "fixture-only"],
                "input": ["image": ["_0": ["prompt": index == 0 ? "Warm illustrated landscape" : "Cool illustrated landscape",
                    "width": width, "height": height, "steps": 4, "guidanceScale": 1, "seed": index == 0 ? 42 : 99]]]]])
        }
        let draft: [String: Any] = ["prompt": "An unfinished draft", "randomSeed": true, "seedText": "-"]
        let manifest: [String: Any] = ["schemaVersion": 2, "revision": 0, "id": UUID().uuidString,
            "name": name, "createdAt": date, "updatedAt": date, "activeDocumentID": fixtureFirstDocument,
            "documents": [["id": fixtureFirstDocument, "name": "Landscape study", "draft": draft, "selectedAssetID": fixtureFirstAsset],
                ["id": fixtureSecondDocument, "name": "Another study", "draft": draft]], "jobs": jobs, "assets": assets]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: project.appendingPathComponent("project.json"))
        return project
    }

    private func readFixtureManifest(_ project: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: project.appendingPathComponent("project.json"))) as? [String: Any])
    }

    @MainActor
    private func launchWithUnavailableAutomaticProject() throws -> XCUIApplication {
        let sessionID = UUID().uuidString
        let app = launchWithoutRestoringProject(sessionID: sessionID)
        // XCUI can abort a test on a failed interaction before a Swift defer runs.
        addTeardownBlock { @MainActor in
            if app.state != .notRunning { app.terminate() }
        }
        XCTAssertTrue(app.buttons["workbench-entry-quick"].waitForExistence(timeout: 12))
        let host = try frontmostTestHost(app)
        let identifier = try XCTUnwrap(host.bundleIdentifier)
        // Foundation's home can be the UI runner's container. Resolve the
        // account home for this UUID-specific fixture in the target app's container.
        let account = try XCTUnwrap(getpwuid(getuid()))
        let home = String(cString: try XCTUnwrap(account.pointee.pw_dir))
        let project = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Containers/\(identifier)/Data/Library/Application Support/D/UITests/\(sessionID)/Quick Creations.dproject", isDirectory: true)
        let lockFile = project.appendingPathComponent(".project.lock")
        XCTAssertEqual(lockFile.resolvingSymlinksInPath().path, lockFile.path)
        let created = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: lockFile.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 8), .completed,
                       "The target app must create its isolated project's lock before the test takes it.")
        // Only this newly launched UUID's automatic project is made unavailable.
        // ProjectStore checks this advisory lock before opening its snapshot.
        let fd = Darwin.open(lockFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        addTeardownBlock { _ = Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK else {
            XCTFail("The isolated workbench must already own its project lock.")
            throw NativePanelError.notFound
        }
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        app.launch()
        guard app.buttons["new-project"].waitForExistence(timeout: 12) else {
            XCTFail("The locked automatic project must show the recovery chooser.")
            throw NativePanelError.notFound
        }
        return app
    }

    @MainActor
    private func launchWithoutRestoringProject(sessionID: String = UUID().uuidString) -> XCUIApplication {
        let app = configuredApp(sessionID: sessionID)
        app.launch()
        return app
    }

    @MainActor
    private func configuredApp(sessionID: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["D_UI_TEST_SESSION"] = sessionID
        // Argument-domain overrides do not modify the persistent defaults domain.
        // A string intentionally cannot decode as bookmark Data.
        app.launchArguments = [
            "-workbench.projectBookmark.v1", "UI-test-no-project",
            "-ApplePersistenceIgnoreState", "YES"
        ]
        return app
    }

    @MainActor
    private func clickCenter(_ control: XCUIElement, in app: XCUIApplication) throws {
        let target = control.frame
        XCTAssertTrue(control.isEnabled && !target.isEmpty)
        let host = try XCTUnwrap(app.windows.allElementsBoundByIndex.first { $0.frame.contains(target) })
        host.coordinate(withNormalizedOffset: .zero).withOffset(.init(
            dx: target.midX - host.frame.minX, dy: target.midY - host.frame.minY)).click()
    }

    @MainActor
    private func nativePanel(in app: XCUIApplication, identifier: String) throws -> XCUIElement {
        // AppKit supplies these identifiers for both its open and save panels.
        // Matching an exact identifier keeps the query from retargeting the main
        // window or the model-manager sheet once the native panel closes.
        let panel = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        if panel.waitForExistence(timeout: 8) {
            XCTAssertTrue(panel.buttons["CancelButton"].exists)
            XCTAssertTrue(panel.buttons["OKButton"].exists)
            return panel
        }
        recordScreenshot(app, name: "Missing native panel")
        XCTFail("The native \(identifier) panel did not appear.\n\(app.debugDescription)")
        throw NativePanelError.notFound
    }

    @MainActor
    private func recordScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private enum NativePanelError: Error { case notFound }
}
