import AppKit
import Darwin
import XCTest

// D-RC-01 D15. Numeric references follow CLOSE-04 review/coverage.tsv, including the header.
@MainActor
final class RC01AccessibilityTests: XCTestCase {
    private enum Failure: Error {
        case refused(String)
        case missing(String)
    }

    private enum Step {
        case click(String), tab(String), see(String), panel(String), settings(String)
        case button(String), popup(String), command([String], String), picker(String)
        case conversation, review, sources, unsavedRename
    }

    private typealias Route = (name: String, steps: [Step])
    private var routes: [Route] {
        let assets: [Step] = [.tab("chat-left-tab-assets"), .see("chat-knowledge-panel")]
        let library: [Step] = [.click("workbench-global-library"), .panel("common.term.library")]
        let downloads: [Step] = [.command(["Window", "窗口"], "common.term.downloads"), .see("model-manager-acquire")]
        let catalog = downloads + [.click("model-manager-acquire"), .panel("modelAcquisition.title")]
        let workflow = ["Workflow", "工作流"]
        var plan: [Route] = [
            ("quick.chat", [.tab("workbench-entry-quick"), .tab("quick-category-text"), .see("chat-send")]),
            ("43.picker.text", [.picker("text")]),
            ("20.chat.rename", [.conversation, .popup("chat.rename"), .panel("close04.chat.rename")]),
            ("20.chat.tags", [.conversation, .popup("chat.editTags"), .panel("canvas.library.editTags")]),
            ("chat.materials", assets),
            ("15.chat.matching", assets + [.button("chat.knowledgePanel.howMatchingWorks"), .panel("chat.knowledgePanel.howMatchingWorks")]),
            ("20.chat.assets", assets + [.click("chat-attachments-sidebar-menu"), .popup("chat.projectAttachments"),
                                         .panel("chat.projectAttachmentSheet.projectAssets")]),
            ("chat.tools", [.tab("chat-left-tab-tools")]),
            ("41.guide", [.command(["Help", "帮助"], "systemMenu.guide"), .panel("childPanel.name.help")])
        ]
        for kind in ["image", "video", "audio"] {
            let select: [Step] = [.tab("quick-category-" + kind), .see("quick-model-block")]
            plan.append(("quick." + kind, select))
            plan.append(("43.picker." + kind, select + [.picker(kind)]))
        }
        for page in ["appearance", "language", "assistance", "defaults", "voice", "files", "models", "network", "about"] {
            plan.append(("42.settings." + page, [.settings(page)]))
        }
        plan += [
            ("45.project.files", [.settings("files"), .click("settings-project-files"), .see("project-files-whole")]),
            ("34.settings.local", [.settings("models"), .click("add-existing-model"), .panel("modelManagement.import")]),
            ("35.settings.token", [.settings("models"), .click("model-credential-setup"), .panel("modelManagement.accessToken")]),
            ("57.settings.help", [.settings("language"), .button("childPanel.name.help"), .panel("childPanel.name.help")]),
            ("C5.privacy", [.settings("about"), .click("settings-privacy"), .see("settings-privacy-policy")]),
            ("56.notices", [.settings("about"), .click("settings-third-party-notices"), .see("settings-notices-scope")]),
            ("59.tips.offline", [.settings("about"), .click("settings-tips"), .see("tip-catalog-status")]),
            ("43.library", library),
            ("63.library.help", library + [.button("childPanel.name.help"), .panel("childPanel.name.help")]),
            ("65.library.organize", library + [.click("shared-library-more"), .popup("consistency.menu.library.manage"), .panel("childPanel.name.organizer")]),
            ("68.library.filters", library + [.click("shared-library-filters-menu"), .popup("library.filter.advancedConditions"), .panel("childPanel.name.filters")]),
            ("69.library.tags", library + [.click("shared-library-filters-menu"), .popup("container.library.tags"), .panel("childPanel.name.tags")]),
            ("64.library.saveFilter", library + [.click("shared-library-filters-menu"), .popup("layoutInteraction.saveFilter"), .panel("childPanel.name.query")]),
            ("46.models", [.click("workbench-global-models"), .see("model-manager-resource-search")]),
            ("30.models.local", [.click("workbench-global-models"), .button("start.picker.add"), .panel("modelManagement.import")]),
            ("46.downloads", downloads),
            ("27.models.help", downloads + [.button("childPanel.name.help"), .panel("childPanel.name.help")]),
            ("29.catalog", catalog),
            ("29.review", catalog + [.review]),
            ("26.sources", catalog + [.review, .sources]),
            ("workflow.start", [.tab("workbench-entry-workflow"), .see("workflow-starter-workflow.start.batch")]),
            ("workflow.canvas", [.click("workflow-starter-workflow.start.batch"), .see("workflow-graph-surface")]),
            ("workflow.nodes", [.tab("workflow-left-tab-models"), .click("workflow-expand-nodes"), .panel("common.term.library")]),
            ("workflow.programs", [.tab("workflow-left-tab-programs"), .click("workflow-expand-nodes"), .panel("common.term.library")]),
            ("workflow.assets", [.click("workflow-expand-assets"), .panel("common.term.library")]),
            ("77.workflow.tools", [.command(workflow, "layoutInteraction.manageNodes"), .panel("workflow.language.tools.title")]),
            ("78.workflow.interface", [.command(workflow, "workflow.language.interface"), .panel("childPanel.name.interface")]),
            ("79.workflow.legend", [.command(["View", "显示"], "refinement.workflow.typeLegend"), .panel("childPanel.name.legend")]),
            ("85.workflow.zoom", [.click("workflow-canvas-reset-zoom"), .popup("workflow.dock.fineZoom"), .panel("childPanel.name.zoom")]),
            ("workflow.runSettings", [.click("workflow-run-settings"), .see("workflow-run-range")]),
            ("chat.unsaved", [.tab("workbench-entry-quick"), .tab("quick-category-text"), .conversation,
                              .popup("chat.rename"), .panel("close04.chat.rename"), .unsavedRename])
        ]
        return plan
    }

    // Missing fixture states, never filters for audit findings.
    private let gaps = [
        "2 3 4 5 6 7 8 12 13 44 58": "Startup, recovery, missing workspace, save or shutdown state required",
        "9 10 11 28 31 32 33 36 37": "Needs installed model, credential challenge, task or interrupted installation",
        "14 17 18 19 20.other 21 48": "No edited artifact, external link, memory, answer, attachment or transfer fixture",
        "16": "Personal collection excluded",
        "22 23 24": "No pending memory, retry or copy decision",
        "30.copy 38 39 40 45.asset": "No external files, backup, restore or asset in isolated workspace",
        "47": "No standalone language request in this launch path",
        "49 50 51 52 53 54 55": "No legacy preview, completed run, selected result, bound model or media",
        "60": "StoreKit disabled, no second payment",
        "61 62 66 67 70": "Needs editable selection, existing tag or compact detail",
        "71 72 73 74 75 76 80 81 82 83 84 86 87 88 89 90 91": "No container review, batch run, custom tool, call, history, viewer or selected result",
        "A1 D1-D12 B11": "No corruption, inference, real projects, drag source, system pickers or permission dialogs"
    ]

    private var host: NSRunningApplication!
    private var app: XCUIApplication!
    private var bundle: Bundle!
    private var launched: Date?
    private var nativeMenuOpen = false
    private var sequence = 0
    private var interrupted = false
    private var labels: [String: String] = [:]
    private var session = ""
    private var prefix: String { "org.d-workbench.rc01.audit.u\(getuid()).s\(session.lowercased())" }
    private var all: XCUIElementQuery { app.descendants(matching: .any) }
    private func item(_ id: String) -> XCUIElement { all.matching(identifier: id).firstMatch }

    private func emit(_ route: String, _ state: String, _ fields: [String: String] = [:]) {
        var event = fields
        sequence += 1
        event["sequence"] = String(sequence)
        event["session"] = session
        event["route"] = route
        event["state"] = state
        event["pid"] = String(host?.processIdentifier ?? 0)
        guard let data = try? JSONEncoder().encode(event) else {
            XCTFail("Could not encode audit event")
            return
        }
        let line = String(decoding: data, as: UTF8.self)
        print("RC01_AX " + line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "RC01_AX-\(route)-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func verifyOwner() throws {
        let pid = host.processIdentifier
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard !interrupted, pid > 1, getuid() == geteuid(), getuid() > 0,
              sysctl(&mib, 4, &proc, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
              proc.kp_proc.p_pid == pid, proc.kp_eproc.e_pcred.p_ruid == getuid(), proc.kp_eproc.e_ucred.cr_uid == getuid(),
              launched != nil, host.launchDate == launched, host.matchesWorkbench(bundle),
              NSRunningApplication(processIdentifier: pid) == host,
              NSRunningApplication.runningApplications(withBundleIdentifier: prefix + ".D").map(\.processIdentifier) == [pid],
              NSWorkspace.shared.frontmostApplication == host, app.state == .runningForeground else {
            throw Failure.refused("Host identity, foreground or interruption gate changed")
        }
    }

    private func verifyInput() throws {
        try verifyOwner()
        guard !app.alerts.firstMatch.exists, !app.sheets.firstMatch.exists, !app.dialogs.firstMatch.exists,
              NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.command, .option, .control, .shift, .function]).isEmpty else {
            throw Failure.refused("Unexpected dialog, held modifier or mouse button")
        }
        try verifyOwner()
    }

    private func waitFor(_ reason: String, seconds: Double = 4, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            try verifyOwner()
            if ready() { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure.missing(reason)
    }

    private func click(_ target: XCUIElement, _ reason: String) throws {
        try waitFor(reason) { target.exists && target.isEnabled && target.isHittable }
        try verifyInput()
        target.click()
    }

    private func label(_ key: String) throws -> String {
        guard let text = labels[key], !text.isEmpty else { throw Failure.missing(key) }
        return text
    }

    private func named(_ query: XCUIElementQuery, _ name: String) -> XCUIElement {
        query.matching(NSPredicate(format: "label == %@ OR title == %@ OR value == %@", name, name, name)).firstMatch
    }

    private func popup(_ key: String) throws {
        let text = try label(key) + (key == "container.library.tags" ? "…" : "")
        let menu = item("workbench-menu-surface")
        try click(named(menu.descendants(matching: .menuItem), text), key)
    }

    private func step(_ action: Step) throws {
        try verifyOwner()
        switch action {
        case .click(let id): try click(item(id), id)
        case .see(let id):
            let target = item(id)
            try waitFor(id) { target.exists && !target.frame.isEmpty }
        case .panel(let key):
            let title = named(all.matching(identifier: "child-panel-title"), try label(key))
            try waitFor(key) { title.exists && !title.frame.isEmpty }
        case .tab(let id):
            let tab = item(id)
            try click(tab, id)
            try waitFor("Selection " + id) {
                tab.exists && (tab.isSelected || (tab.value as? NSNumber)?.boolValue == true || tab.value as? String == "1")
            }
        case .settings(let section):
            try step(.click("workbench-global-settings"))
            let button = item("settings-" + section)
            try click(button, section)
            let title = item("settings-page-title")
            let text = button.label.isEmpty ? button.title : button.label
            try waitFor(section) {
                title.exists && !text.isEmpty && (title.title == text || title.label == text || title.value as? String == text)
            }
        case .button(let key): try click(named(app.buttons, try label(key)), key)
        case .popup(let key): try popup(key)
        case .command(let names, let key):
            let header = app.menuBars.firstMatch.menuBarItems.matching(
                NSPredicate(format: "title IN %@ OR label IN %@", names, names)).firstMatch
            try click(header, key)
            nativeMenuOpen = true
            try click(named(header.menus.firstMatch.children(matching: .menuItem), try label(key)), key)
            nativeMenuOpen = false
        case .picker(let kind):
            try step(.click(kind == "text" ? "chat-model-picker" : "quick-model-block"))
            if item("workbench-menu-surface").waitForExistence(timeout: 0.6) { try popup("consistency.MODEL-CHANGE") }
            try step(.panel("start.picker." + kind))
        case .conversation:
            try click(all.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-session-actions-")).firstMatch, "session actions")
        case .unsavedRename:
            // Change only the new fixture's unsubmitted draft, never the stored conversation.
            let field = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-edit-")).firstMatch
            try click(field, "isolated rename field")
            let original = field.value as? String
            try verifyInput()
            field.typeKey("7", modifierFlags: [])
            try waitFor("rename draft") { field.exists && field.value as? String != original }
            try step(.button("chat.cancel"))
            try step(.panel("childPanel.unsaved"))
        case .review:
            // Only toggle a catalog row on the search page. Never submit a download or agreement.
            let search = try label("modelAcquisition.search")
            let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", search)).firstMatch
            try waitFor(search) { field.exists }
            let toggle = app.checkBoxes.firstMatch.exists ? app.checkBoxes.firstMatch : app.switches.firstMatch
            let container = item("model-acquisition-confirmation")
            guard container.exists, toggle.exists, toggle.frame.minY >= field.frame.maxY,
                  container.frame.contains(toggle.frame) else { throw Failure.missing("catalog checkbox") }
            try click(toggle, "catalog selection")
            let review = try label("modelAcquisition.review").replacingOccurrences(of: "{count}", with: "1")
            try click(named(app.buttons, review), review)
            try waitFor("review disclosure") { !field.exists && self.license.exists }
        case .sources:
            try click(license, "license")
            try click(named(app.buttons, try label("modelAcquisition.sources") + "…"), "sources")
            try step(.panel("modelAcquisition.sources"))
        }
    }

    private var license: XCUIElement {
        let start = labels["start.picker.license"]?.components(separatedBy: "{license}").first ?? "<missing>"
        return app.descendants(matching: .disclosureTriangle).matching(
            NSPredicate(format: "label BEGINSWITH %@ OR title BEGINSWITH %@", start, start)).firstMatch
    }

    private func backToWorkspace() throws {
        for _ in 0..<5 {
            try verifyInput()
            let menu = nativeMenuOpen || item("workbench-menu-surface").exists
            if !menu && !item("child-panel-title").exists && !item("settings-navigation").exists {
                try waitFor("workspace") {
                    let button = self.item("workbench-global-settings")
                    return button.exists && button.isEnabled && button.isHittable
                }
                return
            }
            try verifyInput()
            app.typeKey(.escape, modifierFlags: [])
            nativeMenuOpen = false
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
        }
        throw Failure.refused("Could not return to the idle workspace")
    }

    private func audit(_ route: Route) throws {
        try backToWorkspace()
        for action in route.steps {
            let start = ProcessInfo.processInfo.systemUptime
            try step(action)
            guard ProcessInfo.processInfo.systemUptime - start <= 25 else {
                throw Failure.missing("Navigation over budget: \(action)")
            }
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.35))
        try verifyInput()
        emit(route.name, "started")
        let start = ProcessInfo.processInfo.systemUptime
        var count = 0
        try app.performAccessibilityAudit(for: .all) { issue in
            count += 1
            self.emit(route.name, "issue", [
                "index": String(count), "type": String(issue.auditType.rawValue),
                "compact": issue.compactDescription, "detail": issue.detailedDescription,
                "element": issue.element.map { String(describing: $0) } ?? "<none>"
            ])
            return false // Keep every issue as a native XCTest failure.
        }
        try verifyOwner()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        if case .unsavedRename? = route.steps.last {
            try step(.panel("childPanel.unsaved"))
            try step(.button("childPanel.withoutSaving"))
        }
        guard elapsed <= 60 else { throw Failure.missing("Audit over 60s") }
        emit(route.name, "audited", ["issues": String(count), "seconds": String(elapsed)])
    }

    func testWorkbenchAccessibility() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["D_RC01_AUDIT"] == "1" else { throw XCTSkip("D15 requires the isolated audit.sh launcher") }
        #if DEBUG && RC01_AUDIT
        continueAfterFailure = true
        guard let token = env["D_RC01_SESSION"], UUID(uuidString: token)?.uuidString == token,
              env["D_RC01_UID"] == String(getuid()), getuid() == geteuid(), getuid() > 0 else {
            throw Failure.refused("Missing run identity")
        }
        session = token
        let root = Bundle.main.bundleURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let url = root.appendingPathComponent("RC01AuditHost.app")
        guard root.path == env["D_RC01_DEBUG"], root.lastPathComponent == "Debug",
              Bundle.main.bundleIdentifier == prefix + ".DUITests.xctrunner",
              Bundle(for: Self.self).bundleIdentifier == prefix + ".DUITests",
              let target = Bundle(url: url), target.bundleIdentifier == prefix + ".D",
              target.infoDictionary?["DRC01Session"] as? String == token,
              target.infoDictionary?["CFBundleDocumentTypes"] == nil,
              let texts = target.infoDictionary?["DRC01Labels"] as? [String: String],
              let language = target.infoDictionary?["DRC01Language"] as? String, ["en", "zh-Hans"].contains(language),
              NSRunningApplication.runningApplications(withBundleIdentifier: prefix + ".D").isEmpty else {
            throw Failure.refused("Unexpected build, runner or existing application")
        }
        labels = texts
        bundle = target
        let plan = routes
        for route in plan { emit(route.name, "planned") }
        for (ids, reason) in gaps.sorted(by: { $0.key < $1.key }) {
            for id in ids.split(separator: " ") { emit(String(id), "excluded", ["reason": reason]) }
        }
        let monitor = addUIInterruptionMonitor(withDescription: "Stop on interruptions without dismissing them") { _ in
            self.interrupted = true
            XCTFail("Unexpected interruption, no action on the dialog")
            return true // Block fallback handlers. No interaction with the interrupting UI.
        }
        defer { removeUIInterruptionMonitor(monitor) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.promptsUserIfNeeded = false
        configuration.addsToRecentItems = false
        configuration.environment = ["D_UI_TEST_SESSION": token, "D_STOREKIT_TESTS": "1", "D_STOREKIT_LOCAL_TEST": "0"]
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-workbench.projectBookmark.v1", "UI-test-no-project",
                                   "-AppleLanguages", "(\(language))", "-D.UILanguage.Selection", language]
        // XCUIApplication.launch() may kill an existing instance. Bind only to this launch.
        host = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        launched = host.launchDate
        app = XCUIApplication(url: url)
        guard app.wait(for: .runningForeground, timeout: 15) else { throw Failure.refused("No foreground") }
        try verifyOwner()
        emit("host", "verified", ["uid": String(getuid()), "bundle": prefix + ".D", "language": language])
        try waitFor("workbench startup", seconds: 45) { self.item("workbench-entry-quick").exists }
        for (index, route) in plan.enumerated() {
            var failure: Error?
            XCTContext.runActivity(named: route.name) { _ in
                do { try self.audit(route) } catch { failure = error }
            }
            if let error = failure {
                emit(route.name, "failed", ["reason": String(describing: error)])
                XCTFail("\(route.name) — \(error)")
                if case Failure.refused = error {
                    for remaining in plan.dropFirst(index + 1) {
                        emit(remaining.name, "skipped", ["reason": String(describing: error)])
                    }
                    return
                }
            }
        }
        try backToWorkspace()
        try verifyInput()
        guard host.terminate(), app.wait(for: .notRunning, timeout: 12) else {
            throw Failure.refused("Clean shutdown not confirmed")
        }
        emit("host", "closed")
        #else
        XCTFail("D15 requires a dedicated Debug build")
        #endif
    }
}
