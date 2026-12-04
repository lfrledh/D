import AppKit
import Darwin
import XCTest

/// Native UI exercises use a DEBUG-only isolated settings/library session. Fixture
/// projects contain CPU-created PNGs and open through the normal NSOpenPanel path.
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
        let host = try XCTUnwrap(NSWorkspace.shared.frontmostApplication)
        XCTAssertEqual(host.bundleURL?.lastPathComponent, "D.app")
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
        let empty = labeled(app.staticTexts, "No matching models", "没有匹配模型")
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertTrue(add.isEnabled)
        XCTAssertTrue(catalog.isEnabled)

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
                return control.isHittable && control.isEnabled
                    && abs(frame.midY - titleFrame.midY) <= 2 && frame.maxX >= titleFrame.maxX
            }
            XCTAssertEqual(matches.count, 1)
            return try XCTUnwrap(matches.first)
        }
        try toggleForExactModel().click()
        let review = labeled(app.buttons, "Review Download Details (1)", "查看下载信息（1 项）")
        XCTAssertTrue(review.isEnabled)
        review.click()
        XCTAssertTrue(labeled(app.staticTexts, "mzbac/FLUX.2-klein-4B-q8", "mzbac/FLUX.2-klein-4B-q8").waitForExistence(timeout: 8))
        XCTAssertTrue(labeled(app.buttons, "Change…", "更改…").exists)
        XCTAssertTrue(labeled(app.staticTexts,
            "Limited testing on M4 / 16 GiB; approximately 8 GiB budget per task.",
            "M4 / 16 GiB 上已有有限实测；约需 8 GiB 单任务预算。").exists)
        XCTAssertFalse(app.checkBoxes.matching(NSPredicate(format:
            "label BEGINSWITH %@ OR label BEGINSWITH %@", "Use this model for", "将此模型用于")).firstMatch.exists)
        XCTAssertFalse(labeled(app.buttons, "Use for the Specified Target", "用于已指定的目标").exists)
        recordScreenshot(app, name: "Exact Klein model and destination with no open project")
        labeled(app.buttons, "Back to Selection", "返回选择").click()
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        try toggleForExactModel().click()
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
        let empty = labeled(app.staticTexts, "No matching models", "没有匹配模型")
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertTrue(add.isEnabled)
        add.click()
        let folder = labeled(app.buttons, "Choose Model Folder…", "选择模型文件夹…")
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.click()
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
            let app = launchWithoutRestoringProject(sessionID: token)
            defer { if app.state != .notRunning { app.terminate() } }
            try openFixture(fixture, in: app)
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

    private let fixtureFirstDocument = "10000000-0000-0000-0000-000000000001"
    private let fixtureSecondDocument = "10000000-0000-0000-0000-000000000002"
    private let fixtureFirstAsset = "20000000-0000-0000-0000-000000000001"
    private let fixtureSecondAsset = "20000000-0000-0000-0000-000000000002"

    @MainActor
    private func makeExplorationFixture() throws -> URL {
        // The UI runner is sandboxed. This tiny CPU fixture must start in its own
        // temporary container; the app receives access through the normal open panel.
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("D-UI-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent("Exploration.dproject", isDirectory: true)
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
            "name": "Exploration", "createdAt": date, "updatedAt": date, "activeDocumentID": fixtureFirstDocument,
            "documents": [["id": fixtureFirstDocument, "name": "Landscape study", "draft": draft, "selectedAssetID": fixtureFirstAsset],
                ["id": fixtureSecondDocument, "name": "Another study", "draft": draft]], "jobs": jobs, "assets": assets]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: project.appendingPathComponent("project.json"))
        return project
    }

    private func readFixtureManifest(_ project: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: project.appendingPathComponent("project.json"))) as? [String: Any])
    }

    @MainActor
    private func openFixture(_ url: URL, in app: XCUIApplication) throws {
        XCTAssertTrue(app.windows["workbench"].waitForExistence(timeout: 10))
        app.typeKey("o", modifierFlags: .command)
        let panel = try nativePanel(in: app, identifier: "open-panel")
        // First navigate to the runner's temporary directory. The Go To panel
        // stopped after a prefix of the UUID in the original recording. Select
        // both remaining path components from the real panel instead.
        let folder = url.deletingLastPathComponent()
        let container = folder.deletingLastPathComponent()
        XCTAssertEqual(container.standardizedFileURL.path, FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let goTo = app.descendants(matching: .any).matching(identifier: "GoToWindow").firstMatch
        let path = goTo.textFields["PathTextField"]
        XCTAssertTrue(path.waitForExistence(timeout: 8))
        path.click()
        app.typeKey("a", modifierFlags: .command)
        path.typeText(container.path)
        let completePath = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", container.path), object: path)
        XCTAssertEqual(XCTWaiter.wait(for: [completePath], timeout: 8), .completed)
        let suggestion = goTo.descendants(matching: .any).matching(identifier: container.path)
        XCTAssertEqual(suggestion.count, 1, "The system panel must offer this exact directory.")
        // The selected breadcrumb belongs to the system Open panel. Confirm via
        // its focused path field; clicking the breadcrumb can select its text.
        path.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(goTo.waitForNonExistence(timeout: 8))

        func item(named name: String) -> XCUIElement {
            panel.descendants(matching: .any).matching(
                NSPredicate(format: "value == %@ OR label == %@ OR title == %@", name, name, name)
            ).firstMatch
        }
        let directory = item(named: folder.lastPathComponent)
        XCTAssertTrue(directory.waitForExistence(timeout: 8))
        directory.doubleClick()
        // Finder can hide filename extensions. This unique fixture directory
        // has one visible item, which must be the original project package.
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        XCTAssertEqual(contents.map(\.lastPathComponent), [url.lastPathComponent])
        let fullName = item(named: url.lastPathComponent)
        let package = fullName.exists ? fullName : item(named: FileManager.default.displayName(atPath: url.path))
        XCTAssertTrue(package.waitForExistence(timeout: 8))
        package.click()
        XCTAssertTrue(panel.buttons["OKButton"].isEnabled)
        panel.buttons["OKButton"].click()
        guard panel.waitForNonExistence(timeout: 8) else {
            recordScreenshot(app, name: "Project open panel remained visible")
            XCTFail("Native project panel did not close.\n\(app.debugDescription)")
            throw NativePanelError.notFound
        }
        XCTAssertTrue(app.windows["workbench"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func launchWithUnavailableAutomaticProject() throws -> XCUIApplication {
        let sessionID = UUID().uuidString
        let app = launchWithoutRestoringProject(sessionID: sessionID)
        var recoveryReady = false
        defer { if !recoveryReady && app.state != .notRunning { app.terminate() } }
        XCTAssertTrue(app.buttons["workbench-entry-quick"].waitForExistence(timeout: 12))
        let host = try XCTUnwrap(NSWorkspace.shared.frontmostApplication)
        XCTAssertEqual(host.bundleURL?.lastPathComponent, "D.app")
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
        recoveryReady = true
        return app
    }

    @MainActor
    private func launchWithoutRestoringProject(sessionID: String = UUID().uuidString) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["D_UI_TEST_SESSION"] = sessionID
        // Argument-domain overrides do not modify the persistent defaults domain.
        // A string intentionally cannot decode as bookmark Data.
        app.launchArguments = [
            "-workbench.projectBookmark.v1", "UI-test-no-project",
            "-ApplePersistenceIgnoreState", "YES"
        ]
        app.launch()
        return app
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
