import AppKit
import Darwin
import XCTest

/// Runs against a preopened, named QA project in the ordinary signed app.
@MainActor
final class WorkbenchMenuAcceptanceTests: XCTestCase {
    private var options: [String: String] { ProcessInfo.processInfo.environment }

    private func candidate() throws -> (XCUIApplication, pid_t) {
        guard let path = options["D_MENU_APP"], let pid = options["D_MENU_PID"].flatMap(Int32.init) else {
            throw XCTSkip("Select the ordinary QA candidate and its PID.")
        }
        continueAfterFailure = false
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let process = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        guard process.bundleURL?.standardizedFileURL == url,
              Bundle(url: url)?.object(forInfoDictionaryKey: "DBuildConfiguration") as? String == "Release"
        else { throw NSError(domain: "DMenuNativeQualification", code: 7) }
        let app = XCUIApplication(url: url)
        guard app.state == .runningBackground || app.state == .runningForeground,
              !process.isTerminated else { throw NSError(domain: "DMenuNativeQualification", code: 8) }
        app.activate()
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid)
        return (app, pid)
    }

    private struct NativeShortcutSnapshot: Decodable {
        let pid: Int32
        let source: String
        let language: String
        let menus: [String: [Row]]

        struct Row: Decodable {
            let title: String
            let key: String
            let glyph: Int
            let modifiers: Int
        }
    }

    private func title(of element: XCUIElement) -> String {
        element.title.isEmpty ? element.label : element.title
    }

    func testMenuBarOrderAndShortcuts() throws {
        let (app, pid) = try candidate()
        let en = try XCTUnwrap(options["D_MENU_LANGUAGE"]) == "en"
        func visible(_ identifier: String) -> Bool {
            let control = app.descendants(matching: .any)[identifier].firstMatch
            return control.exists && control.frame.intersects(app.windows["workbench"].frame)
        }
        let inQuick = visible("quick-category-image")
        XCTAssertNotEqual(inQuick, visible("workflow-management-menu"), "Stage one idle workbench")
        let inChat = inQuick && visible("chat-send")
        let send = en ? "Send" : "发送"
        let generate = en ? "Start Generation" : "开始生成"
        let run = en ? "Run…" : "运行…"
        let createAction = inChat ? send : (inQuick ? generate : run)
        // File scope is independent of the selected mode. A named project
        // can itself be called "Independent Workspace".
        let independent = options["D_MENU_INDEPENDENT"] == "1"
        let projectFiles = en ? "Project Files and Backups…" : "项目文件与备份…"
        let workspaceFiles = en ? "Workspace Files and Backups…" : "工作区文件与备份…"
        let destination = en ? "Save Quick Generation To" : "快速生成保存到"
        var files = en ? ["New Project…", "Open Project…", "Recent Projects", "Save Changes"]
            : ["新建项目…", "打开项目…", "最近项目", "保存更改"]
        files.append(independent ? workspaceFiles : projectFiles)
        if inQuick { files.append(destination) }
        files += en ? ["Import Assets…", "Import Conversation…", "Export Selected Assets…", "Close Window"]
            : ["导入资产…", "导入对话…", "导出所选资产…", "关闭窗口"]
        let lists = [
            en ? ["Settings…"] : ["设置…"],
            files,
            en ? ["Node Editing"] : ["节点编辑"],
            en ? ["Quick Generation","Node Workflow","Left Sidebar","Right Sidebar","Zoom In","Zoom Out","Actual Size","Show All Nodes","Type Legend"] : ["快速生成","节点工作流","左边栏","右边栏","放大","缩小","实际大小","显示全部节点","类型图例"],
            en ? [createAction,"Run Settings…","Pause","Continue","Stop","Retry Saving"] : [createAction,"运行设置…","暂停","继续","停止","重试保存"],
            en ? ["Switch Workflow","New Workflow","New from Template","Configure Inputs and Outputs…","Set Export Folder…","Add Current Document to Workflow…","Create Custom Node…","Manage Custom Nodes…"] : ["切换工作流","新建工作流","从模板新建","设置输入与输出…","设置导出文件夹…","将当前文稿添加到工作流…","组合为自定义节点…","管理自定义节点…"],
            en ? ["Show Workbench","Library","Model Library","Downloads"] : ["显示工作台","资源库","模型库","下载"],
            en ? ["Feature Guide","Third-Party Notices","Support the Developer…"] : ["功能指南","第三方声明","支持开发者…"]
        ]
        func normalized(_ title: String) -> String {
            for prefix in ["Show ","Hide ","显示","隐藏"] where title.hasPrefix(prefix) {
                let rest = String(title.dropFirst(prefix.count))
                if ["Left Sidebar","Right Sidebar","左边栏","右边栏"].contains(rest) { return rest }
            }
            return title
        }
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.waitForExistence(timeout: 4))
        let headers = menuBar.menuBarItems.allElementsBoundByIndex
        let names = headers.map(title(of:))
        let start = try XCTUnwrap(names.firstIndex(of: "D"))
        let expectedNames = en
            ? ["D", "File", "Edit", "View", "Create", "Workflow", "Window", "Help"]
            : ["D", "文件", "编辑", "显示", "创作", "工作流", "窗口", "帮助"]
        XCTAssertEqual(Array(names[start...]), expectedNames)

        // XCTest owns the interaction. The native snapshot supplies shortcut attributes that
        // XCUIElement does not expose. It must belong to this exact ordinary app and launch.
        let snapshotPath = try XCTUnwrap(options["D_MENU_SHORTCUT_SNAPSHOT"])
        let data = try Data(contentsOf: URL(fileURLWithPath: snapshotPath))
        let native = try JSONDecoder().decode(NativeShortcutSnapshot.self, from: data)
        let appPath = try XCTUnwrap(options["D_MENU_APP"])
        let source = try XCTUnwrap(Bundle(path: appPath)?.object(forInfoDictionaryKey: "DSourceCommit") as? String)
        XCTAssertEqual(native.pid, pid)
        XCTAssertEqual(native.source, source)
        XCTAssertEqual(native.language, options["D_MENU_LANGUAGE"])
        let owned = Set(lists.flatMap { $0 }).union([projectFiles, workspaceFiles, destination, send, generate, run])
        var seen: [String: String] = [:]
        for ((header, name), expected) in zip(zip(headers.dropFirst(start), expectedNames), lists) {
            header.click()
            defer { app.typeKey(.escape, modifierFlags: []) }
            let menu = header.menus.firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 3), name)
            let rows = menu.children(matching: .menuItem).allElementsBoundByIndex
            let titles = rows.map { normalized(title(of: $0)) }
            if name == (en ? "Window" : "窗口") || name == (en ? "File" : "文件") {
                XCTAssertFalse(titles.contains(en ? "Creations and References" : "创作与资料"), name)
            }
            let actual = titles.filter(owned.contains)
            XCTAssertEqual(actual, expected, name)
            let observed = try XCTUnwrap(native.menus[name]).filter { owned.contains(normalized($0.title)) }
            XCTAssertEqual(observed.map { normalized($0.title) }, actual, name)
            for row in observed where !row.key.isEmpty || row.glyph != 0 {
                let key = row.key.isEmpty ? "glyph\(row.glyph)" : row.key.lowercased()
                let shortcut = "\(row.modifiers):" + key
                XCTAssertNil(seen.updateValue(row.title, forKey: shortcut), "Duplicate shortcut \(shortcut) for \(row.title)")
            }
        }
        let creation = try XCTUnwrap(native.menus[en ? "Create" : "创作"]?.first { $0.title == createAction })
        // DApp leaves the chat send shortcut to the native composer. Outside
        // chat, the Create menu must own Cmd-Return in addition to the seven common shortcuts.
        if inChat {
            XCTAssertTrue(creation.key.isEmpty)
            XCTAssertEqual(creation.glyph, 0)
        } else {
            XCTAssertTrue(creation.key == "\r" || creation.key == "↩" || creation.glyph == 36)
            XCTAssertEqual(creation.modifiers, 0)
        }
        let common = [(en ? "Settings…" : "设置…", "0:,"),
                      (en ? "New Project…" : "新建项目…", "0:n"), (en ? "Open Project…" : "打开项目…", "0:o"),
                      (en ? "Save Changes" : "保存更改", "0:s"), (en ? "Export Selected Assets…" : "导出所选资产…", "1:e"),
                      (en ? "Close Window" : "关闭窗口", "0:w"), (en ? "Model Library" : "模型库", "1:m")]
        for (action, shortcut) in common {
            XCTAssertEqual(seen[shortcut], action)
        }
        XCTAssertGreaterThanOrEqual(seen.count, common.count + (inChat ? 0 : 1))
    }

    private func readNativeQualification(_ request: [String: Any], pid: pid_t) throws -> [String: Any] {
        let directory = URL(fileURLWithPath: try XCTUnwrap(options["D_MENU_HIT_DIR"]), isDirectory: true)
        let nonce = UUID().uuidString
        var payload = request
        payload["nonce"] = nonce
        payload["secret"] = try XCTUnwrap(options["D_MENU_HIT_SECRET"])
        let answer = directory.appendingPathComponent("reply-" + nonce + ".json")
        let runnerID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let session = try XCTUnwrap(options["D_MENU_HIT_RUN"])
        let runID = try XCTUnwrap(UUID(uuidString: session))
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let local = caches.appendingPathComponent("DMenuWitness-" + runID.uuidString, isDirectory: true)
        let candidatePath = try XCTUnwrap(options["D_MENU_APP"])
        let source = try XCTUnwrap(Bundle(path: candidatePath)?.object(forInfoDictionaryKey: "DSourceCommit") as? String)
        // Match the signed test bundle to its own runner, including the isolated
        // START-02 and START-03 hosts. The external witness independently pins that host and PID.
        let suiteID = try XCTUnwrap(Bundle(for: WorkbenchMenuAcceptanceTests.self).bundleIdentifier)
        guard ["first-test.DUITests", "first-test.start02x20261221.DUITests", "first-test.start03x20261222.DUITests"].contains(suiteID),
              runnerID == suiteID + ".xctrunner",
              local.standardizedFileURL.path == local.resolvingSymlinksInPath().path else {
            throw NSError(domain: "DMenuNativeQualification", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unexpected test runner cache"])
        }
        // Each request is created only by this runner. Outside the sandbox it reads only the observer's reply.
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let requestURL = local.appendingPathComponent("request.json")
        defer {
            _ = Darwin.unlink(requestURL.path)
            _ = Darwin.rmdir(local.path)
        }
        payload["pid"] = pid
        payload["runnerPID"] = ProcessInfo.processInfo.processIdentifier
        payload["source"] = source
        payload["runID"] = runID.uuidString
        try JSONSerialization.data(withJSONObject: payload).write(to: requestURL, options: .atomic)
        let sent = XCTAttachment(string: "cache request " + nonce + ", source " + source + ", QA PID " + String(pid) + ", runner PID " + String(ProcessInfo.processInfo.processIdentifier))
        sent.name = "Runner cached request " + String(nonce.prefix(8))
        sent.lifetime = .keepAlways
        add(sent)
        let deadline = Date().addingTimeInterval(16)
        repeat {
            let replyBytes: Data?
            do {
                replyBytes = try Data(contentsOf: answer)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                replyBytes = nil
            }
            if let bytes = replyBytes {
                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let observed = try XCTUnwrap(result["uptime"] as? TimeInterval)
                let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
                attachment.name = "Native QA " + String(nonce.prefix(8))
                attachment.lifetime = .keepAlways
                add(attachment)
                let age = ProcessInfo.processInfo.systemUptime - observed
                guard result["runID"] as? String == runID.uuidString,
                      result["runnerPID"] as? Int32 == ProcessInfo.processInfo.processIdentifier,
                      result["nonce"] as? String == nonce, result["pid"] as? Int32 == pid,
                      result["source"] as? String == source, (0..<1).contains(age),
                      result["ok"] as? Bool == true else {
                    throw NSError(domain: "DMenuNativeQualification", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: result["reason"] as? String ?? "Stale or unqualified QA input point"
                    ])
                }
                return result
            }
            Thread.sleep(forTimeInterval: 0.015)
        } while Date() < deadline
        throw NSError(domain: "DMenuNativeQualification", code: 1, userInfo: [NSLocalizedDescriptionKey: "No current system AX readback"])
    }

    private func qualifiedPoint(in window: XCUIElement, for element: XCUIElement, offsets: [CGVector], pid: pid_t) throws -> XCUICoordinate {
        let frame = element.frame
        let windowFrame = window.frame
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let points = offsets.map { CGPoint(x: frame.minX + frame.width * $0.dx, y: frame.minY + frame.height * $0.dy) }
            .filter { frame.contains($0) && windowFrame.contains($0) }
        XCTAssertFalse(points.isEmpty, element.identifier)
        let coordinates = points.map { origin.withOffset(CGVector(dx: $0.x - windowFrame.minX, dy: $0.y - windowFrame.minY)) }
        let reply = try readNativeQualification(["op": "point", "id": element.identifier, "points": points.map { [$0.x, $0.y] }], pid: pid)
        let index = try XCTUnwrap(reply["index"] as? Int)
        return try XCTUnwrap(coordinates.indices.contains(index) ? coordinates[index] : nil)
    }

    func testWorkflowZoomKeyboardNavigationAndReturnToTrigger() throws {
        let (app, pid) = try candidate()
        let trigger = app.buttons["workflow-canvas-reset-zoom"]
        let menu = app.descendants(matching: .any)["workbench-menu-surface"]
        XCTAssertTrue(trigger.waitForExistence(timeout: 4))
        func key(_ key: XCUIKeyboardKey) { app.typeKey(key, modifierFlags: []) }
        func requireZoom(_ value: String) {
            let change = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: trigger)
            XCTAssertEqual(XCTWaiter.wait(for: [change], timeout: 3), .completed)
        }
        try qualifiedPoint(in: app.windows["workbench"], for: trigger, offsets: [.init(dx: 0.5, dy: 0.5)], pid: pid).click()
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        key(.home); key(.downArrow); key(.downArrow); key(.return)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 3))
        requireZoom("100%")
        try qualifiedPoint(in: app.windows["workbench"], for: trigger, offsets: [.init(dx: 0.5, dy: 0.5)], pid: pid).click()
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        key(.end); key(.home); key(.downArrow); key(.return)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 3))
        requireZoom("83%")
        try qualifiedPoint(in: app.windows["workbench"], for: trigger, offsets: [.init(dx: 0.5, dy: 0.5)], pid: pid).click()
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        key(.home); key(.return)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 3))
        requireZoom("100%")
    }

    func testWorkflowZoomEscapeRestoresSearchFocusAndSelection() throws {
        let (app, pid) = try candidate()
        let window = app.windows["workbench"]
        let trigger = app.buttons["workflow-canvas-reset-zoom"]
        let menu = app.descendants(matching: .any)["workbench-menu-surface"]
        let search = app.textFields.matching(identifier: "shared-library-search").firstMatch
        let center = [CGVector(dx: 0.5, dy: 0.5)]
        XCTAssertTrue(trigger.waitForExistence(timeout: 4))
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        let original = try XCTUnwrap(search.value as? String)
        let searchPoint = try qualifiedPoint(in: window, for: search, offsets: center, pid: pid)
        // A click in a floating sidebar can leave keyboard focus on the canvas. Follow the
        // normal Tab chain before typing; the independent observer only reads the first responder.
        func tabToSearch() throws {
            var stops = Set<String>()
            for step in 0...40 {
                let sample = try readNativeQualification(["op": "tabProbe", "id": search.identifier], pid: pid)
                if sample["atTarget"] as? Bool == true { return }
                let stop = try XCTUnwrap(sample["stop"] as? String)
                guard step < 40, stops.insert(stop).inserted else {
                    throw NSError(domain: "DMenuNativeQualification", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: "The normal Tab chain did not reach the sidebar search field after \(step) Tab steps."
                    ])
                }
                app.typeKey(.tab, modifierFlags: [])
            }
        }
        searchPoint.click()
        try tabToSearch()
        _ = try readNativeQualification(["op": "focus", "id": search.identifier], pid: pid)
        defer {
            // Cleanup runs after all assertions. Never send Select All/Delete to an unverified editor.
            if menu.exists { app.typeKey(.escape, modifierFlags: []) }
            do {
                try tabToSearch()
                app.typeKey("a", modifierFlags: .command)
                if original.isEmpty { app.typeKey(.delete, modifierFlags: []) }
                else { app.typeText(original) }
            } catch { XCTFail("Could not safely restore the owned QA search field: \(error)") }
        }
        app.typeKey("a", modifierFlags: .command)
        // Send actual unmodified keys to the focused search editor. A mixed-case typeText
        // packet was read back with extra spaces before the menu was even opened.
        let fixture = "123456789"
        for digit in fixture { app.typeKey(String(digit), modifierFlags: []) }
        guard search.value as? String == fixture else {
            throw NSError(domain: "DMenuNativeQualification", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "The qualified search field did not read back the nine typed digits."
            ])
        }
        app.typeKey(.leftArrow, modifierFlags: .command)
        for _ in 0..<3 { app.typeKey(.rightArrow, modifierFlags: []) }
        for _ in 0..<3 { app.typeKey(.rightArrow, modifierFlags: .shift) }
        // Qualify the exact range once, before opening the menu. After Escape the focus and
        // replacement-text checks below intentionally execute without another focus operation.
        _ = try readNativeQualification(["op": "initialSelection", "id": search.identifier], pid: pid)

        try qualifiedPoint(in: window, for: trigger, offsets: center, pid: pid).click()
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        app.typeKey(.end, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 3))
        _ = try readNativeQualification(["op": "focus", "id": search.identifier], pid: pid)
        // The next keystroke must replace exactly the pre-click selection, without refocusing.
        app.typeKey("0", modifierFlags: [])
        guard search.value as? String == "1230789" else {
            throw NSError(domain: "DMenuNativeQualification", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Typing after Escape did not replace only the three selected digits."
            ])
        }
    }

    func testMoreAndContextMenuMatchOnSameObject() throws {
        let (app, pid) = try candidate()
        let triggerID = try XCTUnwrap(options["D_MENU_MORE"])
        let targetID = try XCTUnwrap(options["D_MENU_TARGET"])
        let all = app.descendants(matching: .any)
        let button = all.matching(identifier: triggerID).firstMatch
        let target = all.matching(identifier: targetID).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 3))
        target.hover()
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        func rows() throws -> [String] {
            let pane = all.matching(identifier: "workbench-menu-surface").firstMatch
            XCTAssertTrue(pane.waitForExistence(timeout: 3))
            let values = pane.descendants(matching: .menuItem).allElementsBoundByIndex.map {
                [$0.identifier, $0.label, String($0.isEnabled)].joined(separator: "|")
            }
            XCTAssertFalse(values.isEmpty)
            return values
        }
        let window = app.windows["workbench"]
        XCTAssertTrue(window.exists)
        let centers = [CGVector(dx: 0.5, dy: 0.5), .init(dx: 0.42, dy: 0.45), .init(dx: 0.60, dy: 0.55)]
        try qualifiedPoint(in: window, for: button, offsets: centers, pid: pid).click()
        let more = try rows()
        app.typeKey(.escape, modifierFlags: [])
        let pane = all.matching(identifier: "workbench-menu-surface").firstMatch
        XCTAssertTrue(pane.waitForNonExistence(timeout: 3))
        let dx = CGFloat(Double(options["D_MENU_DX"] ?? "") ?? 0.5)
        let dy = CGFloat(Double(options["D_MENU_DY"] ?? "") ?? 0.5)
        var positions = [CGVector(dx: dx, dy: dy)]
        if targetID.hasPrefix("glass-chat-message-") {
            let frame = target.frame
            positions += [CGPoint(x: frame.width / 3, y: 5), .init(x: frame.width - 10, y: 10), .init(x: 5, y: frame.height * 0.5)]
                .map { CGVector(dx: $0.x / frame.width, dy: $0.y / frame.height) }
        } else {
            positions += [.init(dx: dx * 0.85, dy: dy), .init(dx: dx * 0.72, dy: dy)]
        }
        try qualifiedPoint(in: window, for: target, offsets: positions, pid: pid).rightClick()
        let contextual = try rows()
        defer { app.typeKey(.escape, modifierFlags: []) }
        XCTAssertEqual(more, contextual, targetID)
    }
}
