import AppKit
import SwiftUI
import CryptoKit
import QuartzCore
import DWorkbench
@testable import UI
@testable import DDesign

private struct Page {
    let c4: Int
    let component: String
    let fixture: String
    init(_ c4: Int, _ component: String, _ fixture: String) {
        self.c4 = c4
        self.component = component
        self.fixture = fixture
    }

    static let all: [Page] = [
        .init(15, "ChatKnowledgePanel", "matching help"),
        .init(16, "ChatKnowledgePanel", "empty personal scope, no provider"),
        .init(19, "ChatFormatPopover", "ChatOutputFormatPanel, automatic"),
        .init(21, "ChatWorkbenchView.assetPreview", "imported PNG, no message"),
        .init(26, "ModelAcquisitionInformation", "bundled disclosure, links vetoed"),
        .init(31, "ModelLibraryView.deleteConfirmation", "paused value only, no resource, delete disabled"),
        .init(33, "ModelLibraryView.setAsideConfirmation", "synthetic ACE record, no journal or identity"),
        .init(36, "ModelReuseForm", "two empty inventories, real ownership conflict"),
        .init(38, "ProjectFilesView", "pending backup, synthetic missing list"),
        .init(39, "ProjectFilesView", "pending restore, no backup files"),
        .init(48, "DualWorkbenchView.pictureConfirmation", "synthetic non-temporary prompt"),
        .init(50, "DualWorkbenchView.previewAsset", "project PNG without chat adoption"),
        .init(52, "QuickGenerationView", "interrupted value only, no history write"),
        .init(54, "QuickPreviewSheet", "project PNG, no generation"),
        .init(55, "WorkbenchModelCard", "catalog draft, no installation"),
        .init(61, "AssetAnnotationEditor", "imported asset, save disabled at endpoint"),
        .init(62, "AssetAnnotationEditor", "runtimeOwnership, synthetic value identity"),
        .init(65, "SharedLibraryBrowser", "organizer, two in-memory tags"),
        .init(67, "SharedLibraryBrowser", "compact program details"),
        .init(68, "SharedLibraryBrowser", "library filters, supplemental"),
        .init(69, "SharedLibraryBrowser", "tag query, two in-memory tags"),
        .init(71, "WorkflowAssetContainerView", "expanded imported asset node"),
        .init(72, "WorkflowCollectionRuleEditor", "filter node draft, no save"),
        .init(73, "WorkflowAssetContainerView", "reject all flag, no pending decision"),
        .init(74, "WorkflowBatchPanel", "two synthetic selection IDs, no stage"),
        .init(76, "WorkflowFixedToolSheet", "node context, same content as 81"),
        .init(80, "WorkflowScopePanel", "through input, no run"),
        .init(81, "WorkflowFixedToolSheet", "inspector context, same content as 76"),
        .init(82, "WorkflowCanvasView.pendingCall", "synthetic call, no retry"),
        .init(83, "AssetAnnotationEditor", "imported asset context, no run"),
        .init(84, "WorkflowAssetPreview", "inspect imported PNG"),
        .init(85, "WorkflowCanvasCornerZoom", "100 percent"),
        .init(87, "LibraryTagButton", "project asset, no edits"),
        .init(88, "WorkflowAssetPreview", "expanded imported PNG"),
        .init(89, "WorkflowResultQueryControls", "one project asset, supplemental"),
        .init(91, "WorkflowViewerCoordinator", "owned viewer handle, imported PNG"),
        .init(0, "WorkbenchPrivacyView", "RC01 only, no configured destinations")
    ]
}

@MainActor private final class ShotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .appKitDefined, .systemDefined, .applicationDefined: super.sendEvent(event)
        default: break
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { true }
}

private struct Options {
    let root: URL
    let revision: String
    let locale: String
    let dark: Bool
    let rect = NSRect(x: 0, y: 0, width: 1280, height: 820)

    init() throws {
        let args = CommandLine.arguments
        guard args.count == 9, args[1].hasPrefix("/Volumes/"),
              ["zh-Hans", "en"].contains(args[3]), ["dark", "light"].contains(args[4]),
              args[2].range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw ShotError("use panels.sh") }
        let folder = URL(fileURLWithPath: args[1], isDirectory: true)
        let parent = folder.deletingLastPathComponent()
        let name = args[3] + "-" + args[4]
        let home = parent.appendingPathComponent("home-" + name)
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        guard parent.lastPathComponent.hasPrefix("rc01-panels-"),
              parent.resolvingSymlinksInPath().path == parent.path,
              folder.lastPathComponent == name, !fm.fileExists(atPath: folder.path),
              parent.appendingPathComponent("build").path == fm.currentDirectoryPath,
              home.resolvingSymlinksInPath().path == home.path,
              env["HOME"] == home.path, env["CFFIXED_USER_HOME"] == home.path,
              env["TMPDIR"] == home.appendingPathComponent("tmp").path + "/",
              NSHomeDirectory() == home.path,
              fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ==
                home.appendingPathComponent("Library/Application Support").path
        else { throw ShotError("unisolated home, working directory or output") }
        root = folder
        revision = args[2]
        locale = args[3]
        dark = args[4] == "dark"
    }
}

@main @MainActor struct PanelShots {
    static func main() {
        let options: Options
        do { options = try Options() }
        catch {
            FileHandle.standardError.write(Data("PanelShots: \(error)\n".utf8))
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.async {
            Task { @MainActor in
                do {
                    try await run(options)
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("PanelShots: \(error)\n".utf8))
                    exit(1)
                }
            }
        }
        app.run()
    }

    private static func run(_ opts: Options) async throws {
        let root = opts.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let manifest = root.appendingPathComponent("manifest.tsv")
        let header = "version\tc4\tpage\tlanguage\ttheme\twidth_pt\theight_pt\ttext_pt\tkind\tcomponent\tfixture\tcapture\tstatus\tpanel_w_pt\tpanel_h_pt\twidth_px\theight_px\tsha256\tfile\terror\n"
        try Data(header.utf8).write(to: manifest, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: manifest)
        defer { try? writer.close() }
        try writer.seekToEnd()
        NSApp.appearance = NSAppearance(named: opts.dark ? .darkAqua : .aqua)
        let base = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        let fixture = try await Fixture(base: base, locale: opts.locale, dark: opts.dark)
        var failures = 0
        for page in Page.all {
            let id = page.c4 == 0 ? "rc01-privacy" : "c4-\(page.c4)"
            let filename = id + ".png"
            var row = [opts.revision, page.c4 == 0 ? "" : String(page.c4), id, opts.locale, opts.dark ? "dark" : "light",
                       "1280", "820", "13", "isolated-component", page.component, page.fixture, "window"]
            do {
                let details = try await show(fixture, page: page, options: opts, output: root.appendingPathComponent(filename))
                row += ["ok"] + details + [filename, ""]
            } catch {
                failures += 1
                row += ["failed", "", "", "", "", "", "", String(describing: error)]
            }
            let line = row.map { $0.replacingOccurrences(of: "[\\t\\r\\n]", with: " ", options: .regularExpression) }
                .joined(separator: "\t") + "\n"
            try writer.write(contentsOf: Data(line.utf8))
            try await Task.sleep(for: .milliseconds(80))
        }
        try await fixture.close()
        if failures > 0 { throw ShotError("\(failures) component capture failures") }
    }

    private static func show(_ f: Fixture, page: Page, options: Options, output: URL) async throws -> [String] {
        let window = ShotWindow(contentRect: options.rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.hasShadow = false
        window.appearance = NSApp.appearance
        window.animationBehavior = .none
        window.title = "RC01-C4-\(page.c4)"
        let root = NSView(frame: options.rect)
        WorkbenchChildPanels.registerOwner(window)
        window.contentView = root
        defer {
            window.orderOut(nil)
            window.close()
            window.contentView = nil
        }
        let component = try await f.content(page.c4)
        let content = component
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(WorkbenchCanvasModifier(state: f.display, stylesWindowTitlebar: true))
            .environment(\.chatDisplayPreferences, f.display.preferences)
            .environment(\.workbenchAppearanceState, f.display)
            .environment(\.dLanguageStore, f.language)
            .environment(\.locale, Locale(identifier: options.locale))
            .environment(\.colorScheme, options.dark ? .dark : .light)
            .environment(\.openURL, OpenURLAction { _ in .discarded })
            .workbenchPanelLayer()
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        root.addSubview(host)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if page.c4 == 91 {
            for _ in 0..<30 {
                if WorkbenchChildPanels.panelContainer(on: window) != nil { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            guard WorkbenchChildPanels.panelContainer(on: window) != nil else {
                throw ShotError("viewer panel layer was not installed")
            }
            try f.viewer.open(.init(title: f.asset.asset.name, subtitle: f.asset.projectName,
                                    value: .asset(f.reference)), model: f.model, language: f.language,
                              ownerWindow: window)
        }
        var last = CGRect.null
        var stable = 0
        for tick in 0..<70 {
            try await Task.sleep(for: .milliseconds(60))
            root.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            guard window.isKeyWindow, window.isVisible, window.contentView === root,
                  root.bounds.size == options.rect.size,
                  let overlay = WorkbenchChildPanels.frontmostSurface(on: window),
                  let child = overlay.subviews.first, !child.isHiddenOrHasHiddenAncestor,
                  let owner = WorkbenchBackgroundOwner.attachedCanvas(in: window),
                  owner.presentationLanguage?.effectiveLanguageIdentifier == options.locale,
                  owner.presentationState?.preferences.textPointSize == 13 else { stable = 0; continue }
            let panel = child.convert(child.bounds, to: root)
            guard panel.width > 60, panel.height > 40, root.bounds.insetBy(dx: -1, dy: -1).contains(panel)
            else { stable = 0; continue }
            stable = panel == last ? stable + 1 : 0
            last = panel
            guard tick >= 12, stable >= 4 else { continue }
            return try autoreleasepool {
                try save(root: root, panel: panel, output: output)
            }
        }
        throw ShotError("no stable, bounded child in the expected key window")
    }

    private static func save(root: NSView, panel: CGRect, output: URL) throws -> [String] {
        // SwiftUI materials live in the compositor and can be empty in
        // cacheDisplay. Only capture this process's own keyed fixture window.
        guard let window = root.window, window.contentView === root, window.isKeyWindow,
              window.windowNumber > 0, NSApp.window(withWindowNumber: window.windowNumber) === window
        else { throw ShotError("no fixture window") }
        let raw = output.deletingLastPathComponent().appendingPathComponent("shot-\(UUID().uuidString).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-t", "png", "-l\(window.windowNumber)", raw.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ShotError("fixture window capture failed") }
        defer { try? FileManager.default.removeItem(at: raw) }
        let bytes = try Data(contentsOf: raw)
        guard let bitmap = NSBitmapImageRep(data: bytes),
              CGFloat(bitmap.pixelsWide) == root.bounds.width * window.backingScaleFactor,
              CGFloat(bitmap.pixelsHigh) == root.bounds.height * window.backingScaleFactor
        else { throw ShotError("unexpected window dimensions") }
        var lo: CGFloat = 1, hi: CGFloat = 0
        var area = panel.insetBy(dx: 6, dy: 6)
        if !root.isFlipped { area.origin.y = root.bounds.height - area.maxY }
        area = root.convertToBacking(area)
        for y in stride(from: Int(area.minY), to: Int(area.maxY), by: 3) {
            for x in stride(from: Int(area.minX), to: Int(area.maxX), by: 3) {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                lo = min(lo, c.greenComponent)
                hi = max(hi, c.greenComponent)
            }
            if hi - lo > 0.22 { break }
        }
        guard hi - lo > 0.22,
              bytes.count < 8 << 20 else { throw ShotError("blank panel or PNG failure") }
        try bytes.write(to: output, options: .withoutOverwriting)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return [String(format: "%.1f", panel.width), String(format: "%.1f", panel.height),
                String(bitmap.pixelsWide), String(bitmap.pixelsHigh), digest]
    }
}
