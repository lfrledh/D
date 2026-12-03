import AppKit
import ApplicationServices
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
        XCTAssertEqual(process.bundleURL?.standardizedFileURL, url)
        let app = XCUIApplication(url: url)
        app.activate()
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid)
        return (app, pid)
    }

    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    func testMenuBarOrderAndShortcuts() throws {
        let (app, pid) = try candidate()
        let en = try XCTUnwrap(options["D_MENU_LANGUAGE"]) == "en"
        let lists = [
            en ? ["Settings…"] : ["设置…"],
            en ? ["New Project…","Open Project…","Recent Projects","Save Changes","Project Files and Backups…","Save Quick Generation To","Import Assets…","Import Conversation…","Export Selected Assets…","Close Window"] : ["新建项目…","打开项目…","最近项目","保存更改","项目文件与备份…","快速生成保存到","导入资产…","导入对话…","导出所选资产…","关闭窗口"],
            en ? ["Node Editing"] : ["节点编辑"],
            en ? ["Quick Generation","Node Workflow","Left Sidebar","Right Sidebar","Zoom In","Zoom Out","Actual Size","Show All Nodes","Type Legend"] : ["快速生成","节点工作流","左边栏","右边栏","放大","缩小","实际大小","显示全部节点","类型图例"],
            en ? ["Start Generation","Run Settings…","Pause","Continue","Stop","Retry Saving"] : ["开始生成","运行设置…","暂停","继续","停止","重试保存"],
            en ? ["Switch Workflow","New Workflow","New from Template","Configure Inputs and Outputs…","Set Export Folder…","Add Current Document to Workflow…","Create Custom Node…","Manage Custom Nodes…"] : ["切换工作流","新建工作流","从模板新建","设置输入与输出…","设置导出文件夹…","将当前文稿添加到工作流…","组合为自定义节点…","管理自定义节点…"],
            en ? ["Show Workbench","Library","Model Library","Downloads","Creations and References"] : ["显示工作台","资源库","模型库","下载","创作与资料"],
            en ? ["Feature Guide","Third-Party Notices","Support the Developer…"] : ["功能指南","第三方声明","支持开发者…"]
        ]
        func normalized(_ title: String) -> String {
            for prefix in ["Show ","Hide ","显示","隐藏"] where title.hasPrefix(prefix) {
                let rest = String(title.dropFirst(prefix.count))
                if ["Left Sidebar","Right Sidebar","左边栏","右边栏"].contains(rest) { return rest }
            }
            return title
        }
        let root = AXUIElementCreateApplication(pid)
        let barValue = try XCTUnwrap(attribute(root, kAXMenuBarAttribute))
        let bar = barValue as! AXUIElement
        let roots = children(bar).filter { attribute($0,kAXRoleAttribute) as? String == "AXMenuBarItem" && (attribute($0,kAXTitleAttribute) as? String)?.isEmpty == false }
        let names = roots.map { attribute($0, kAXTitleAttribute) as? String ?? "" }
        let start = try XCTUnwrap(names.firstIndex(of: "D"))
        let expectedNames = en
            ? ["D", "File", "Edit", "View", "Create", "Workflow", "Window", "Help"]
            : ["D", "文件", "编辑", "显示", "创作", "工作流", "窗口", "帮助"]
        XCTAssertEqual(Array(names[start...]), expectedNames)
        var seen: [String:String] = [:]
        for (entry, expected) in zip(roots[start...], lists) {
            XCTAssertEqual(AXUIElementPerformAction(entry, kAXPressAction as CFString), .success)
            defer { app.typeKey(.escape, modifierFlags: []) }
            let menu = try XCTUnwrap(children(entry).first)
            let rows = children(menu)
            let titles = rows.compactMap { attribute($0,kAXTitleAttribute) as? String }.map(normalized)
            let owned = Set(lists.flatMap { $0 })
            XCTAssertEqual(titles.filter(owned.contains), expected)
            for row in rows {
                guard let title = attribute(row,kAXTitleAttribute) as? String, owned.contains(normalized(title)) else { continue }
                let key = attribute(row,kAXMenuItemCmdCharAttribute) as? String ?? ""
                let glyph = (attribute(row,kAXMenuItemCmdGlyphAttribute) as? NSNumber)?.intValue ?? 0
                guard !key.isEmpty || glyph != 0 else { continue }
                let mods = (attribute(row,kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0
                let shortcut = "\(mods):" + (key.isEmpty ? "glyph\(glyph)" : key.lowercased())
                XCTAssertNil(seen.updateValue(title, forKey: shortcut), "Duplicate shortcut \(shortcut) for \(title)")
            }
        }
        XCTAssertGreaterThanOrEqual(seen.count, 8)
    }

    func testMoreAndContextMenuMatchOnSameObject() throws {
        let (app, _) = try candidate()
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
        button.click()
        let more = try rows()
        app.typeKey(.escape, modifierFlags: [])
        let dx = CGFloat(Double(options["D_MENU_DX"] ?? "") ?? 0.5)
        let dy = CGFloat(Double(options["D_MENU_DY"] ?? "") ?? 0.5)
        target.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).rightClick()
        let contextual = try rows()
        defer { app.typeKey(.escape, modifierFlags: []) }
        XCTAssertEqual(more, contextual, targetID)
    }
}
