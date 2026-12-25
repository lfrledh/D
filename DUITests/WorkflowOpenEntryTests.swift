import AppKit
import Foundation
import XCTest

/// Opt-in interaction with two dedicated, named QA projects in an explicitly selected ordinary candidate.
final class WorkflowOpenEntryTests: XCTestCase {
    @MainActor func testFinderDoubleClicksInAutomaticAndNamedWorkbenchMatchOpenMenu() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["D_F3_APP"] != nil else { throw XCTSkip("Select a dedicated F3 candidate and QA pair.") }
        let fixture = try F3Fixture(env)
        let app = try fixture.coldOpen(automatic: true)
        let originalWindow = try fixture.warmAutomaticWindow(app)
        guard let finderPID = Int32(env["D_F3_FINDER_PID"] ?? ""), finderPID > 1,
              let finderWindow = Int(env["D_F3_FINDER_CGID"] ?? ""), finderWindow > 0 else {
            throw F3Error("The QA driver must supply its dedicated Finder window")
        }
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        var finderResult = ""
        for target in [fixture.a, fixture.b] {
            let start = try fixture.doubleClick(target, in: finder, owner: finderPID, windowID: finderWindow)
            let deadline = start + (target.instanceID == fixture.a.instanceID ? 5 : 20)
            try fixture.waitForFront(until: deadline)
            finderResult = try fixture.readSelectedGraph(app, project: target, windowID: originalWindow, deadline: deadline)
        }
        // Re-establish A, then open B with the same menu command exposed through Command-O.
        try fixture.pick(fixture.a, app)
        _ = try fixture.readSelectedGraph(app, project: fixture.a, windowID: originalWindow,
                                          deadline: ProcessInfo.processInfo.systemUptime + 20)
        try fixture.pick(fixture.b, app)
        let menuResult = try fixture.readSelectedGraph(app, project: fixture.b, windowID: originalWindow,
                                                       deadline: ProcessInfo.processInfo.systemUptime + 20)
        XCTAssertEqual(menuResult, finderResult)
    }

    @MainActor func testSixEntriesAndFiveReopens() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["D_F3_APP"] != nil else { throw XCTSkip("Select a dedicated F3 candidate and QA pair.") }
        let fixture = try F3Fixture(env)
        let app = try fixture.coldOpen()
        var expected = fixture.a
        func run(_ label: String, setup: () throws -> Void, automaticAllowed: Bool = false) {
            XCTContext.runActivity(named: label) { activity in
                do {
                    try setup()
                    let state = try fixture.waitForCanvas(app, project: expected, automaticAllowed: automaticAllowed)
                    let note = XCTAttachment(string: state)
                    note.name = label + " — owner and terminal canvas"
                    note.lifetime = .keepAlways
                    activity.add(note)
                    XCTAssertTrue(state.hasPrefix("canvas:"), "\(label) reached \(state)")
                    if label == "02-command-o", state.hasPrefix("canvas:") {
                        let image = XCTAttachment(screenshot: try fixture.window(app).screenshot())
                        image.name = "Command-O exact named project"
                        image.lifetime = .keepAlways
                        activity.add(image)
                    }
                } catch { XCTFail("\(label) did not complete: \(error)") }
            }
        }
        run("01-finder-cold-open-document") { try fixture.mode("workflow", app) }
        run("02-command-o") { try fixture.pick(fixture.a, app); try fixture.mode("workflow", app) }
        expected = fixture.b
        run("05-A-to-B") {
            try fixture.requireNamed(fixture.a)
            try fixture.pick(fixture.b, app)
            try fixture.mode("workflow", app)
        }
        expected = fixture.a
        run("03-file-recent") {
            try fixture.requireNamed(fixture.b)
            try fixture.menu([["File", "文件", "ファイル"], ["Recent Projects", "最近项目"], [fixture.a.name]], app)
            try fixture.awaitNamed(fixture.a)
            try fixture.mode("workflow", app)
        }
        run("04-workbench-window-reopen", setup: {
            try fixture.requireNamed(fixture.a)
            try fixture.closeWindow(app)
            try fixture.menu([["Window", "窗口", "ウインドウ"], ["Show Workbench", "显示工作台"]], app)
            try fixture.mode("workflow", app)
        }, automaticAllowed: true)
        run("06-quick-workflow") {
            if !(try fixture.locks()).contains(fixture.a.lock) { try fixture.pick(fixture.a, app) }
            try fixture.mode("quick", app)
            try fixture.mode("workflow", app)
        }
        for i in 1...5 {
            run("07-close-open-\(i)") {
                try fixture.requireNamed(fixture.a)
                try fixture.closeWindow(app)
                try fixture.pick(fixture.a, app)
                try fixture.mode("workflow", app)
            }
        }
        // Leave this exact process available for the Lead's save/normal-quit and cold-reopen
        // check. No synthetic document contents are entered into either the app or its automatic project.
    }
}

private struct F3Error: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

private struct F3Project {
    let url: URL
    let name: String
    let graph: String
    let instanceID: UUID
    var lock: String { url.appendingPathComponent(".project.lock").path }

    init(_ path: String, root: URL) throws {
        url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.deletingLastPathComponent().path == root.path, url.pathExtension == "dproject" else { throw F3Error("Project leaves QA directory") }
        struct Manifest: Decodable {
            struct Snapshot: Decodable { let generation: UUID }
            let name: String
            let instanceID: UUID
            let workflowSnapshot: Snapshot
        }
        struct Archive: Decodable {
            struct Graph: Decodable { let name: String }
            let graphs: [Graph]
        }
        let bytes = try Data(contentsOf: url.appendingPathComponent("project.json"))
        let saved = try JSONDecoder().decode(Manifest.self, from: bytes)
        let file = url.appendingPathComponent("Workflows/\(saved.workflowSnapshot.generation.uuidString).json")
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
        guard let first = archive.graphs.first, !first.name.isEmpty else { throw F3Error("QA project must have a distinct named graph") }
        name = saved.name
        instanceID = saved.instanceID
        graph = first.name
    }
}

@MainActor private final class F3Fixture {
    let appURL: URL
    private let candidate: Bundle
    let quickLock: String
    let a: F3Project
    let b: F3Project
    private var instance: NSRunningApplication?
    private var pid: pid_t { instance?.processIdentifier ?? 0 }

    init(_ env: [String: String]) throws {
        func arg(_ key: String) throws -> String {
            guard let v = env[key], !v.isEmpty else { throw F3Error("Missing \(key)") }
            return v
        }
        appURL = URL(fileURLWithPath: try arg("D_F3_APP")).standardizedFileURL.resolvingSymlinksInPath()
        guard let bundle = Bundle(url: appURL), bundle.declaresWorkbenchCanvas,
              let id = bundle.bundleIdentifier, !id.isEmpty, id != "first-test.D",
              let info = bundle.infoDictionary,
              info["DSourceCommit"] as? String == (try arg("D_F3_SOURCE")),
              info["DBuildConfiguration"] as? String == "Release" else { throw F3Error("Unexpected candidate identity") }
        candidate = bundle
        let root = URL(fileURLWithPath: try arg("D_F3_QA_ROOT")).standardizedFileURL.resolvingSymlinksInPath()
        a = try F3Project(try arg("D_F3_A"), root: root)
        b = try F3Project(try arg("D_F3_B"), root: root)
        let quickURL = URL(fileURLWithPath: try arg("D_F3_QUICK_LOCK")).standardizedFileURL.resolvingSymlinksInPath()
        guard a.instanceID != b.instanceID, a.graph != b.graph, a.name != b.name,
              (root.lastPathComponent == "QA" || (root.deletingLastPathComponent().lastPathComponent == "QA" && root.lastPathComponent.hasPrefix("h2-xc-"))),
              quickURL.lastPathComponent == ".project.lock", quickURL.deletingLastPathComponent().lastPathComponent == "Quick Creations.dproject" else {
            throw F3Error("Unqualified project identities")
        }
        quickLock = quickURL.path
    }

    private func process(_ tool: String, args: [String]) throws -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = pipe
        try p.run()
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw F3Error("Command \(tool) returned \(p.terminationStatus)") }
        return String(decoding: d, as: UTF8.self)
    }

    private func wait(_ seconds: TimeInterval, _ predicate: () throws -> Bool) throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try predicate() { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12))
        } while ProcessInfo.processInfo.systemUptime < end
        throw F3Error("Precondition not fulfilled in \(seconds)s")
    }

    func windowNumber(_ app: XCUIApplication) throws -> Int {
        _ = try window(app)
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ids = info.compactMap { item -> Int? in
            guard item[kCGWindowOwnerPID as String] as? Int == Int(pid),
                  item[kCGWindowLayer as String] as? Int == 0 else { return nil }
            return item[kCGWindowNumber as String] as? Int
        }
        guard ids.count == 1, let id = ids.first else { throw F3Error("Cannot identify one ordinary main window") }
        return id
    }

    func warmAutomaticWindow(_ app: XCUIApplication) throws -> Int {
        let workbench = try window(app)
        let chooser = workbench.descendants(matching: .any)["chat-model-picker"].firstMatch
        let workflow = workbench.descendants(matching: .any)["workbench-entry-workflow"].firstMatch
        try wait(12) {
            guard chooser.exists && chooser.isHittable && workflow.exists && workflow.isHittable else { return false }
            return try locks() == [quickLock]
        }
        return try windowNumber(app)
    }

    private func requireFinderWindow(owner: pid_t, number: Int) throws {
        guard NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.finder" else {
            throw F3Error("The Finder process that owns the fixture window changed")
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = windows.first { row in
            row[kCGWindowOwnerPID as String] as? Int == Int(owner) && row[kCGWindowLayer as String] as? Int == 0
        }
        guard front?[kCGWindowNumber as String] as? Int == number else {
            throw F3Error("Another Finder window precedes the dedicated test window")
        }
    }

    func doubleClick(_ target: F3Project, in finder: XCUIApplication, owner: pid_t, windowID: Int) throws -> TimeInterval {
        try assertFront()
        let directory = target.url.deletingLastPathComponent()
        guard directory.lastPathComponent.hasPrefix("h2-xc-"),
              directory.deletingLastPathComponent().lastPathComponent == "QA",
              a.url.deletingLastPathComponent() == directory, b.url.deletingLastPathComponent() == directory,
              NSWorkspace.shared.urlForApplication(toOpen: target.url)?.resolvingSymlinksInPath().path == appURL.path else {
            throw F3Error("Finder requires this test's dedicated folder and the exact Release as this file's handler")
        }
        // The outer driver created this window and owns its cleanup. Never reveal into a user's Finder window.
        try requireFinderWindow(owner: owner, number: windowID)
        finder.activate()
        try requireFinderWindow(owner: owner, number: windowID)
        let candidates = finder.windows.matching(NSPredicate(format: "title == %@", directory.lastPathComponent))
        guard candidates.firstMatch.waitForExistence(timeout: 5), candidates.count == 1 else {
            throw F3Error("Could not identify the dedicated Finder window")
        }
        let names = [target.url.lastPathComponent, target.url.deletingPathExtension().lastPathComponent]
        let predicate = NSPredicate(format: "label IN %@ OR title IN %@ OR value IN %@", names, names, names)
        for type in [XCUIElement.ElementType.icon, .cell, .tableRow, .staticText, .textField] {
            let matches = candidates.firstMatch.descendants(matching: type).matching(predicate)
            guard matches.count == 1, matches.firstMatch.isHittable else { continue }
            try requireFinderWindow(owner: owner, number: windowID)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                throw F3Error("Finder lost focus before double-click")
            }
            let start = ProcessInfo.processInfo.systemUptime
            matches.firstMatch.doubleClick()
            return start
        }
        throw F3Error("No unique visible Finder item for the target QA project")
    }

    func waitForFront(until deadline: TimeInterval) throws {
        try wait(max(0, deadline - ProcessInfo.processInfo.systemUptime)) {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == self.pid
        }
    }

    func readSelectedGraph(_ app: XCUIApplication, project: F3Project, windowID: Int, deadline: TimeInterval) throws -> String {
        let control = app.windows["workbench"].descendants(matching: .any)["workflow-management-menu"].firstMatch
        var selected = ""
        try wait(max(0, deadline - ProcessInfo.processInfo.systemUptime)) {
            let locks = try self.locks()
            let other = project.lock == a.lock ? b.lock : a.lock
            guard locks.contains(project.lock), !locks.contains(other), control.exists, control.isHittable else { return false }
            // The accessibility title can contain both the graph name and its save status.
            for label in [control.label, control.title] {
                if label == project.graph || ["、", ", ", " · "].contains(where: { label.hasPrefix(project.graph + $0) }) {
                    selected = project.graph
                    return true
                }
            }
            return false
        }
        guard try windowNumber(app) == windowID, ProcessInfo.processInfo.systemUptime <= deadline else {
            throw F3Error("Late graph or replacement workbench window")
        }
        return selected
    }

    private func isWorkbench(_ running: NSRunningApplication) -> Bool {
        if let id = running.bundleIdentifier,
           id == candidate.bundleIdentifier || id == "first-test.D"
            || id.hasPrefix("first-test.D.preview.") || id.hasPrefix("first-test.D.review.") {
            return true
        }
        guard let url = running.bundleURL else { return false }
        if url.standardizedFileURL.path == appURL.path { return true }
        // A renamed build with a different identifier still exports the canvas type.
        return running.activationPolicy == .regular && Bundle(url: url)?.declaresWorkbenchCanvas == true
    }

    func coldOpen(automatic: Bool = false) throws -> XCUIApplication {
        guard !NSWorkspace.shared.runningApplications.contains(where: { self.isWorkbench($0) }) else {
            throw F3Error("Existing D instance; no launch or input")
        }
        // Launch Services sends the same open-document event as Finder › Open With.
        _ = try process("/usr/bin/open", args: ["-a", appURL.path] + (automatic ? [] : [a.url.path]))
        try wait(12) {
            let matches = NSWorkspace.shared.runningApplications.filter { self.isWorkbench($0) }
            guard matches.count == 1, let hit = matches.first, hit.matchesWorkbench(self.candidate) else { return false }
            self.instance = hit
            return true
        }
        let app = XCUIApplication(url: appURL)
        try wait(12) { try !self.locks().isEmpty }
        app.activate()
        try assertFront()
        return app
    }

    func locks() throws -> Set<String> {
        guard let instance, pid > 0, NSRunningApplication(processIdentifier: pid) == instance,
              instance.matchesWorkbench(candidate) else {
            throw F3Error("Candidate PID/bundle mismatch; no further input")
        }
        let data = try process("/usr/sbin/lsof", args: ["-nP","-a","-p",String(pid),"-Fn"])
        let locks = Set(data.split(separator:"\n").filter { $0.hasPrefix("n/") && $0.hasSuffix("/.project.lock") }.map { String($0.dropFirst()) })
        guard locks.isSubset(of: Set([quickLock, a.lock, b.lock])) else { throw F3Error("Unknown named project open; no further input") }
        return locks
    }

    func requireNamed(_ p: F3Project) throws {
        let set = try locks()
        guard set.contains(p.lock), !set.contains(p.lock == a.lock ? b.lock : a.lock) else { throw F3Error("Wrong named-project owner") }
    }

    func awaitNamed(_ p: F3Project) throws {
        try wait(8) { try self.locks().contains(p.lock) }
        try requireNamed(p)
    }

    private func assertFront() throws {
        _ = try locks()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw F3Error("Foreground owner changed") }
    }

    func window(_ app: XCUIApplication) throws -> XCUIElement {
        try assertFront()
        let hits = app.windows.matching(identifier: "workbench")
        guard hits.firstMatch.waitForExistence(timeout: 5), hits.count == 1 else { throw F3Error("Unqualified workbench window") }
        return hits.firstMatch
    }

    func mode(_ name: String, _ app: XCUIApplication) throws {
        let hit = try window(app).descendants(matching: .any)["workbench-entry-" + name].firstMatch
        guard hit.waitForExistence(timeout: 4), hit.isEnabled, hit.isHittable else { throw F3Error("Mode control unavailable") }
        hit.click()
    }

    func pick(_ target: F3Project, _ app: XCUIApplication) throws {
        try assertFront()
        app.typeKey("o", modifierFlags: .command)
        let dialog = app.descendants(matching: .any)["open-panel"].firstMatch
        guard dialog.waitForExistence(timeout: 5) else { throw F3Error("No open panel") }
        app.typeKey("g", modifierFlags: [.command,.shift])
        app.typeText(target.url.path)
        app.typeKey(.return, modifierFlags: [])
        let ok = dialog.descendants(matching: .any)["OKButton"].firstMatch
        try wait(6) {
            let name = target.url.lastPathComponent
            return ok.exists && ok.isEnabled && dialog.descendants(matching: .any).matching(
                NSPredicate(format: "value == %@ OR label == %@", name, name)
            ).firstMatch.exists
        }
        try assertFront()
        ok.click()
        try awaitNamed(target)
    }

    func menu(_ path: [[String]], _ app: XCUIApplication) throws {
        try assertFront()
        guard let first = path.first else { throw F3Error("Empty menu path") }
        let titleMatch = NSPredicate(format: "title IN %@ OR label IN %@", first, first)
        var item = app.menuBars.menuBarItems.matching(titleMatch).firstMatch
        guard item.exists, item.isEnabled else { throw F3Error("Application menu not available") }
        item.click()
        for (i, titles) in path.dropFirst().enumerated() {
            let next = item.menus.firstMatch.children(matching: .menuItem).matching(NSPredicate(format: "title IN %@ OR label IN %@", titles, titles)).firstMatch
            guard next.waitForExistence(timeout: 3), next.isEnabled else { app.typeKey(.escape, modifierFlags: []); throw F3Error("Unavailable menu item in specified path") }
            try assertFront()
            if i == path.count-2 { next.click() } else { next.hover() }
            item = next
        }
    }

    func closeWindow(_ app: XCUIApplication) throws {
        _ = try window(app)
        app.typeKey("w", modifierFlags: .command)
        try wait(8) {
            let set = try self.locks()
            return !app.windows["workbench"].exists && !set.contains(self.a.lock) && !set.contains(self.b.lock)
        }
    }

    func waitForCanvas(_ app: XCUIApplication, project p: F3Project, automaticAllowed: Bool, timeout: TimeInterval = 20) throws -> String {
        let win = try window(app)
        let all = win.descendants(matching: .any)
        let select = all["workflow-management-menu"].firstMatch
        let timer = ProcessInfo.processInfo.systemUptime
        var summary = "Never saw the correct named canvas"
        repeat {
            let locks = try self.locks()
            let named = locks.contains(p.lock) && !locks.contains(p.lock == a.lock ? b.lock : a.lock)
            let automatic = automaticAllowed && locks == Set([quickLock])
            if named || automatic {
                let failure = all.matching(NSPredicate(format:"label CONTAINS %@ OR label CONTAINS %@", "Couldn't open this project's workflow", "未能打开这个项目的工作流")).firstMatch
                if failure.exists { return "failure-state (" + (named ? "named" : "automatic") + ")" }
                if select.exists && automatic {
                    return "canvas: automatic workspace after genuine window closure; named project was released"
                }
                if select.exists && named {
                    let expected = p.graph
                    let graphElement = all.matching(NSPredicate(format:"label == %@ OR value == %@", expected, expected)).firstMatch
                    if select.label.contains(expected) || select.title.contains(expected) || graphElement.exists {
                        return "canvas: named project \(p.instanceID), graph \(expected)"
                    }
                    summary = "Canvas visible; exact graph missing"
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.16))
        } while ProcessInfo.processInfo.systemUptime-timer < timeout
        throw F3Error(summary + " at the configured time bound")
    }
}
