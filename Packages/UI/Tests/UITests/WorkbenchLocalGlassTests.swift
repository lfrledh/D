import DTestSupport
import AppKit
import AVKit
import DInference
@testable import DWorkbench
import ImageIO
import Metal
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import UI
@testable import DDesign
@Suite("D-owned local glass", .serialized)
@MainActor struct WorkbenchLocalGlassTests {
    func temporary() throws -> URL {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let url = URL(fileURLWithPath: base).appendingPathComponent("local-glass-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func pattern(_ variant: Int = 0, width: Int = 160, height: Int = 100, alpha: Bool = false) throws -> CGImage {
        let c = try #require(WorkbenchLocalRenderer.bitmap(width: width, height: height))
        for y in 0..<height { for x in 0..<width {
            let stripe = (x / 4 + y / 7) % 2 == 0
            c.setFillColor(CGColor(srgbRed: variant == 0 ? (stripe ? 0.4 + 0.55 * CGFloat(x) / CGFloat(width) : 0.05 + 0.2 * CGFloat(x) / CGFloat(width)) : 0.1,
                green: CGFloat(y) / CGFloat(height), blue: variant == 1 ? (stripe ? 0.95 : 0.1) : 0.2,
                alpha: alpha && x < width / 3 ? 0 : 1))
            c.fill(CGRect(x: x, y: y, width: 1, height: 1))
        } }
        return try #require(c.makeImage())
    }
    func png(_ image: CGImage, at url: URL) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
    func render(_ image: CGImage?, rect: CGRect = CGRect(x: 20, y: 10, width: 80, height: 60),
                        viewport: CGSize = CGSize(width: 160, height: 100), glass: Bool = true,
                        refract: Bool = true, external: CGColor = CGColor(red: 1, green: 0, blue: 0, alpha: 1)) throws -> [UInt8] {
        let c = try #require(WorkbenchLocalRenderer.bitmap(width: Int(rect.width), height: Int(rect.height)))
        c.setFillColor(external); c.fill(CGRect(origin: .zero, size: rect.size))
        WorkbenchLocalRenderer.draw(in: c, size: rect.size, rect: rect, viewport: viewport, image: image,
            canvas: "#111D1A", panel: "#1D2B25", strength: 0.55, glass: glass, refraction: refract)
        let ptr = try #require(c.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: ptr, count: c.bytesPerRow * c.height))
    }
    func rootPixel(_ canvas: WorkbenchBackgroundNSView, external: CGColor) throws -> [UInt8] {
        let c = try #require(WorkbenchLocalRenderer.bitmap(width: Int(canvas.bounds.width), height: Int(canvas.bounds.height)))
        c.setFillColor(external); c.fill(canvas.bounds)
        c.translateBy(x: 0, y: CGFloat(c.height)); c.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
        canvas.draw(canvas.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let data = try #require(c.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: data, count: c.bytesPerRow * c.height))
    }

    @Test func floatingChromeMovesRealButtonsAndRestoresAfterFailedFullScreen() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentView!.bounds); window.contentView = host
        defer { window.contentView = nil; window.close() }
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let buttons = try types.map { try #require(window.standardWindowButton($0)) }
        let parents = buttons.map(\.superview), frames = buttons.map(\.frame)
        let originalButtonOrder = parents[0]?.subviews.filter { view in buttons.contains { $0 === view } }
        let union = buttons.reduce(CGRect.null) { $0.union($1.convert($1.bounds, to: nil)) }
        let owner = WorkbenchBackgroundOwner()
        let canvas = WorkbenchBackgroundNSView(frame: host.bounds); canvas.owner = owner; owner.root = canvas
        canvas.isCanvas = true; canvas.stylesWindowTitlebar = true; host.addSubview(canvas)
        let controls = WorkbenchWindowControlHost(frame: .init(x: 16, y: host.bounds.height - 40, width: union.width + 16, height: 32))
        controls.owner = owner; host.addSubview(controls); controls.bind()
        let chrome = try #require(canvas.titlebar)
        #expect(window.contentView === host && window.styleMask.contains(.titled) && window.isOpaque)
        #expect(buttons.allSatisfy { $0.superview === controls })
        #expect(zip(types, buttons).allSatisfy { window.standardWindowButton($0) === $1 })
        #expect(controls.measuredSize == CGSize(width: union.width + 16, height: max(32, union.height + 16)))
        #expect(buttons.map { $0.frame.size } == frames.map(\.size))
        #expect(abs(buttons.first!.frame.minX - 8) < 0.1)
        #expect(abs(buttons.last!.frame.maxX - (controls.measuredSize.width - 8)) < 0.1)
        #expect(buttons.allSatisfy { controls.bounds.contains($0.frame) })
        // Model the public effect of AppKit restoring controls during a scene update.
        for (button, parent) in zip(buttons, parents) { parent?.addSubview(button) }
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        #expect(buttons.allSatisfy { $0.superview === controls })
        let restoredFrames = buttons.map(\.frame)
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        #expect(buttons.map(\.frame) == restoredFrames)
        let siblingCount = host.superview?.subviews.count
        chrome.refreshGeometry(); chrome.refreshGeometry()
        #expect(host.superview?.subviews.count == siblingCount, "No full-width titlebar or repeated overlay is mounted")
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        #expect(zip(buttons, parents).allSatisfy { $0.superview === $1 })
        WorkbenchWindowChrome.fullScreenTransitionFailed(window)
        #expect(buttons.allSatisfy { $0.superview === controls })
        var callbacks = 0; controls.changed = { _, _ in callbacks += 1 }
        controls.report(size: CGSize(width: controls.measuredSize.width + 1, height: controls.measuredSize.height), fullScreen: true)
        chrome.detach(controls)
        await Task.yield(); try await Task.sleep(for: .milliseconds(10))
        #expect(callbacks == 0, "Detached host must not deliver stale full-screen state")
        #expect(parents[0]?.subviews.filter { view in buttons.contains { $0 === view } } == originalButtonOrder)
        #expect(zip(buttons, parents).allSatisfy { $0.superview === $1 } && buttons.map(\.frame) == frames)
        #expect(window.standardWindowButton(.closeButton) === buttons[0])
        canvas.releaseTitlebar()
        #expect(!window.titlebarAppearsTransparent && !window.styleMask.contains(.fullSizeContentView))
        // The simulated transition never ends by itself, and until one does SwiftUI ignores
        // clicks in every other window of this process. Close it for the tests that follow.
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                     NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.post(name: name, object: window)
        }
    }

    @Test func chromePropertiesRecoverIndependentlyOfUnchangedButtons() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: window.contentView!.bounds); window.contentView = root
        defer { window.contentView = nil; window.close() }
        let candidate = WorkbenchWindowTitlebar(window: window, invalidate: {})
        let chrome = try #require(candidate)
        defer { chrome.restore() }
        let buttons = [NSWindow.ButtonType.closeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        let frames = buttons.map(\.frame), parents = buttons.map(\.superview)
        for notification in [NSWindow.didUpdateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            window.titlebarAppearsTransparent = false; window.titleVisibility = .visible; window.titlebarSeparatorStyle = .line
            NotificationCenter.default.post(name: notification, object: window)
            #expect(window.titlebarAppearsTransparent && window.titleVisibility == .hidden && window.titlebarSeparatorStyle == .none)
            #expect(buttons.map(\.frame) == frames && zip(buttons, parents).allSatisfy { $0.superview === $1 })
        }
        window.titlebarAppearsTransparent = false
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        #expect(window.titlebarAppearsTransparent)
    }

    @Test func floatingChromeClearanceSurvivesRetainedSidebarAndSmallWindow() async throws {
        var preferences = ChatDisplayPreferences(), appearance = WorkbenchAppearance()
        var local = WorkbenchLocalAppearance(); local.material = .solid
        appearance.local = local; preferences.appearance = appearance
        // Same sidebar geometry; solid exposes our public native shape surface.
        // This is not a native Liquid Glass pixel/appearance assertion.
        func content(height: CGFloat, open: Bool) -> some View {
            VStack(spacing:0) {
                Color.clear.frame(height:52)
                RetainedContentHost(content: WorkbenchSidebar(leading:true,expanded:open,title:"Settings",
                    identifier:"clearance-toggle",hostIdentifier:"clearance-content",toggle:{}) { Text("Retained content") },
                    visible:true,identifier:"clearance-workspace")
            }.environment(\.chatDisplayPreferences,preferences)
                .environment(\.workbenchWindowControlSize,CGSize(width:80,height:height))
        }
        let host = NSHostingView(rootView:content(height:32,open:true))
        let window = NSWindow(contentRect:.init(x:0,y:0,width:1080,height:680),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false; window.contentView=host
        defer { window.contentView=nil; window.close() }
        func children(_ view:NSView)->[NSView] { view.subviews.flatMap { [$0]+children($0) } }
        for size in [CGSize(width:1080,height:680),CGSize(width:1440,height:900)] {
            window.setContentSize(size)
            for height:CGFloat in [32,46] {
                for open in [true,false] {
                    host.rootView=content(height:height,open:open)
                    try await host.waitForTestLayout()
                    let surfaces=children(host).compactMap { $0 as? WorkbenchBackgroundNSView }
                        .filter { $0.surfaceGroup?.hasPrefix("sidebar:")==true && !$0.isHiddenOrHasHiddenAncestor }
                    let surface=try #require(surfaces.max { $0.bounds.width*$0.bounds.height < $1.bounds.width*$1.bounds.height })
                    let rect=host.convert(surface.bounds,from:surface)
                    let top=host.isFlipped ? rect.minY : host.bounds.height-rect.maxY
                    #expect(abs(top - WorkbenchDesign.Shell.panelTop) < 1)
                    #expect(top >= WorkbenchDesign.Shell.stripTop + WorkbenchDesign.Height.bar + 8 - 1)
                }
            }
        }
    }

    @Test func actualWorkbenchTopRowDoesNotRouteDragIntoCanvas() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "D.ChromeTest." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let project = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: LocalGlassNoInference(), backendID: "chrome.fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        await project.createProject(at: directory.appendingPathComponent("Chrome.dproject"))
        await project.enableProjectQuick(); await project.openWorkflow()
        do {
            let quick = try #require(project.projectQuick)
            let model = WorkbenchModel(projectSession: project)
            model.chatDisplaySettings = ChatDisplayPreferencesState(appearanceDirectory: directory.appendingPathComponent("Appearance"))
            let library = ModelLibraryModel(library: try await ModelLibrary(stateDirectory: directory.appendingPathComponent("models")))
            let workspace = DualWorkbenchView(model: model, quickModel: model, quick: quick,
                library: library, nodeTags: ModelNodeTagStore(), metadata: nil)
            var host = NSHostingView(rootView: workspace)
            let window = DragRecordingWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            func children(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + children($0) } }
            try await host.waitForTestLayout()
            // Exercise the measured Quick slot before changing pages. These
            // are real hosting/hit-test coordinates, not a desktop gesture claim.
            for size in [CGSize(width: 1080, height: 680), CGSize(width: 1440, height: 900)] {
                window.setContentSize(size)
                try await host.waitForTestLayout()
                let category = try NativeTabFixture.categories(in: host)
                let slot = category.convert(category.bounds, to: nil)
                let controlHost = try #require(window.standardWindowButton(.closeButton)?.superview as? WorkbenchWindowControlHost)
                let controls = controlHost.convert(controlHost.bounds, to: nil)
                #expect(slot.width == WorkbenchDesign.Shell.navContextWidth)
                #expect(slot.height > 0 && slot.height <= WorkbenchDesign.Height.bar)
                #expect(!slot.intersects(controls))
                #expect(abs(slot.midY - controls.midY) <= 1)
                #expect(!category.mouseDownCanMoveWindow && category.isEnabled)
                let frameView = try #require(host.superview)
                let original = quick.category
                for index in QuickCategory.allCases.indices {
                    let x = slot.minX + (CGFloat(index) + 0.5) * slot.width / CGFloat(category.segmentCount)
                    let point = CGPoint(x: x, y: slot.midY)
                    let hit = try #require(frameView.hitTest(frameView.superview?.convert(point, from: nil) ?? point))
                    try #require(hit === category || hit.isDescendant(of: category))
                    try category.dragSample(at: CGFloat(index))
                    #expect(quick.category == original && window.dragEvents.isEmpty)
                }
                let destination = original == .text ? QuickCategory.image : .text
                try category.sendTabAction(try #require(QuickCategory.allCases.firstIndex(of: destination)))
                #expect(quick.category == destination && window.dragEvents.isEmpty)
            }
            // Test the real canvas hit hierarchy in the same native window.
            // The Xcode UI test exercises the actual mode-button transition.
            host = NSHostingView(rootView: workspace.testingInitialEntry(.workflow))
            window.contentView = host
            try await host.waitForTestLayout()
            let region = try #require(children(host).compactMap { $0 as? WorkbenchWindowDragRegion.View }.first)
            // HIT-01 reserves the full top strip, including its 8 pt top inset.
            #expect(region.bounds.width == host.bounds.width)
            #expect(region.bounds.height == WorkbenchDesign.Shell.stripTop + WorkbenchDesign.Height.bar)
            #expect(region.owner?.root?.titlebar?.window === window)
            let probe = try #require(children(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
            let scroll = try #require(probe.enclosingScrollView)
            try #require(!probe.isHiddenOrHasHiddenAncestor && !scroll.isHiddenOrHasHiddenAncestor && !scroll.visibleRect.isEmpty)
            try #require(probe.navigationAllowed())
            let frameView = try #require(host.superview)
            // The project capsule now sits between the traffic lights and the navigation, so the
            // blank section is on the other side: from the navigation to the library, models and
            // settings capsule. The strip above the project capsule still drags the window.
            let controls = try #require(window.standardWindowButton(.closeButton)?.superview as? WorkbenchWindowControlHost)
            let controlsEnd = region.convert(controls.bounds, from: controls).maxX
            let navigationStart = region.bounds.midX - WorkbenchDesign.Shell.navWidth / 2
            try #require(controlsEnd + 24 < navigationStart)
            let projectX = (controlsEnd + navigationStart) / 2
            let projectPoint = region.convert(CGPoint(x: projectX, y: region.bounds.midY), to: nil)
            #expect(frameView.hitTest(frameView.superview?.convert(projectPoint, from: nil) ?? projectPoint) !== region,
                    "The project capsule keeps its own clicks")
            let navigationEnd = region.bounds.midX + WorkbenchDesign.Shell.navWidth / 2
            let globalWidth = 3 * WorkbenchDesign.Height.control + 2 * WorkbenchDesign.Space.segmentGap + 2 * WorkbenchDesign.Space.compactInset
            let globalStart = region.bounds.maxX - WorkbenchDesign.Space.block - globalWidth
            try #require(navigationEnd + 48 < globalStart)
            let blankX = (navigationEnd + globalStart) / 2
            for local in [CGPoint(x: projectX, y: region.bounds.height - 6), CGPoint(x: blankX - 10, y: 2), CGPoint(x: blankX, y: region.bounds.midY), CGPoint(x: blankX + 10, y: 32)] {
                let point = region.convert(local, to: nil)
                let hit = try #require(frameView.hitTest(frameView.superview?.convert(point, from: nil) ?? point))
                try #require(hit === region)
                let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 1,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                #expect(!probe.routePointer(event))
                hit.mouseDown(with: event)
                #expect(window.dragEvents.last === event)
            }
            #expect(window.dragEvents.count == 4)
        } catch { _ = await project.requestClose(); throw error }
        _ = await project.requestClose()
    }

    @Test func floatingChromeOwnershipIsWindowLocalAndRestoresOnlyOwnedProperties() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 250), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        for w in [window, other, panel] { w.isReleasedWhenClosed = false }
        defer { for w in [window, other, panel] { w.contentView = nil; w.close() } }
        let color = window.backgroundColor, separator = window.titlebarSeparatorStyle, visibility = window.titleVisibility
        let view = WorkbenchBackgroundNSView(frame: .init(x: 0, y: 0, width: 400, height: 250))
        view.isCanvas = true; window.contentView = view
        #expect(view.titlebar == nil && !window.titlebarAppearsTransparent)
        view.stylesWindowTitlebar = true; view.synchronizeTitlebar()
        #expect(view.titlebar?.window === window && window.titlebarAppearsTransparent && window.titleVisibility == .hidden)
        #expect(!other.titlebarAppearsTransparent && !other.styleMask.contains(.fullSizeContentView))
        #expect(WorkbenchWindowTitlebar(window: panel, invalidate: {}) == nil)
        window.contentView = nil; other.contentView = view
        #expect(!window.titlebarAppearsTransparent && !window.styleMask.contains(.fullSizeContentView))
        #expect(window.backgroundColor == color && window.titlebarSeparatorStyle == separator && window.titleVisibility == visibility)
        #expect(view.titlebar?.window === other && other.titlebarAppearsTransparent)
        other.title = "Unrelated new title"; other.backgroundColor = .orange
        view.releaseTitlebar(); view.releaseTitlebar()
        #expect(other.title == "Unrelated new title" && other.backgroundColor == .orange)
        #expect(!other.titlebarAppearsTransparent && !other.styleMask.contains(.fullSizeContentView))
    }

    @Test(arguments: [false, true])
    func inputAppearanceChangesPreserveCompositionUndoFocusAndScroll(composer: Bool) async throws {
        var value = String(repeating: "中文 e\u{301} 👩‍💻 — unchanged paragraph\n", count: 35)
        var preferences = ChatDisplayPreferences(); var appearance = WorkbenchAppearance()
        appearance.local = WorkbenchLocalAppearance(); preferences.appearance = appearance
        var scheme = ColorScheme.light
        func editor() -> some View {
            NativeTextEditor(value: value, editEpoch: 0, isEditable: true, onEdit: { value = $0 },
                             sendsOnReturn: composer, onSubmit: composer ? {} : nil,
                             contentHeight: composer ? 38...160 : nil)
        }
        func content() -> some View {
            editor().workbenchInputSurface().environment(\.chatDisplayPreferences, preferences).environment(\.colorScheme, scheme)
        }
        let host = NSHostingView(rootView: content()); host.frame = CGRect(x: 0, y: 0, width: 420, height: 160)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close() }
        func children(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + children($0) } }
        func settle() async throws {
            try await host.waitForTestLayout()
        }
        try await settle()
        let native = try #require(children(host).compactMap { $0 as? NSTextView }.first)
        #expect(window.makeFirstResponder(native))
        let undo = try #require(native.undoManager)
        undo.beginUndoGrouping(); native.insertText("!", replacementRange: NSRange(location: 0, length: 0)); undo.endUndoGrouping()
        #expect(undo.canUndo)
        native.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: 12, length: 0))
        let composed = Array(native.string.utf8), selected = native.selectedRange(), marked = native.markedRange()
        let scroll = try #require(native.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 60)); scroll.reflectScrolledClipView(scroll.contentView)
        let position = scroll.contentView.bounds.origin
        preferences.appearance?.local?.strength = 0.9; scheme = .dark
        host.rootView = content(); try await settle()
        #expect(children(host).contains { $0 === native })
        #expect(window.firstResponder === native && native.undoManager === undo && undo.canUndo)
        #expect(native.hasMarkedText() && native.markedRange() == marked && native.selectedRange() == selected)
        #expect(Array(native.string.utf8) == composed && scroll.contentView.bounds.origin == position)
        #expect(!native.drawsBackground && !scroll.drawsBackground && !scroll.contentView.drawsBackground)
        #expect(native.textColor == NSColor(WorkbenchPalette.defaultDark.foregroundColor))
        native.unmarkText(); undo.undo()
        #expect(Array(native.string.utf8) != composed, "Native undo remains operational after appearance changes")
    }

    @Test func liquidTransparencyKeepsARealContinuousRange() throws {
        let source = try #require(WorkbenchLocalRenderer.bitmap(width: 100, height: 80))
        source.setFillColor(CGColor(gray: 1, alpha: 1)); source.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        let image = try #require(source.makeImage())
        var levels: [UInt8] = []
        for strength in [0.0, 0.55, 1.0] {
            let c = try #require(WorkbenchLocalRenderer.bitmap(width: 100, height: 80))
            WorkbenchLocalRenderer.draw(in: c, size: CGSize(width: 100, height: 80),
                rect: CGRect(x: 0, y: 0, width: 100, height: 80), viewport: CGSize(width: 100, height: 80),
                image: image, canvas: "#000000", panel: "#000000", strength: strength, glass: true)
            let pixels = try #require(c.data).assumingMemoryBound(to: UInt8.self)
            levels.append(pixels[(40 * 100 + 50) * 4])
            #expect(pixels[(40 * 100 + 50) * 4 + 3] == 255)
        }
        #expect(levels[0] == 0)
        #expect(levels[1] > 100 && levels[1] < 135)
        #expect(levels[2] > 200 && levels[2] < 220)
    }

    @Test func nestedPresentationOwnsItsCanvasAcrossTheRetainedBoundary() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let state = ChatDisplayPreferencesState(appearanceDirectory: root.appendingPathComponent("Appearance"))
        let file = root.appendingPathComponent("source.png"); try png(pattern(), at: file)
        await state.importWallpaper(file)
        let parent = NSHostingView(rootView: Text("Parent").padding(20).workbenchPanel()
            .workbenchPresentation(state: state))
        parent.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        let parentWindow = NSWindow(contentRect: parent.frame, styleMask: [.titled], backing: .buffered, defer: false)
        parentWindow.isReleasedWhenClosed = false; parentWindow.contentView = parent
        try await parent.waitForTestLayout()
        let child = NSHostingView(rootView: RetainedContentHost(content:
            Text("Nested sheet").padding(20).workbenchPanel().workbenchPresentation(), visible: true, identifier: "nested")
                .environment(\.workbenchAppearanceState, state))
        child.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let childWindow = NSWindow(contentRect: child.frame, styleMask: [.titled], backing: .buffered, defer: false)
        childWindow.isReleasedWhenClosed = false; childWindow.contentView = child
        defer { childWindow.contentView = nil; childWindow.close(); parentWindow.contentView = nil; parentWindow.close() }
        // No await or run-loop turn: the sheet must already have pixels when
        // its native canvas is first laid out, not after an appearance task.
        child.layoutSubtreeIfNeeded()
        func views(_ v: NSView) -> [WorkbenchBackgroundNSView] {
            v.subviews.flatMap { ($0 as? WorkbenchBackgroundNSView).map { [$0] } ?? views($0) }
        }
        let parentCanvas = try #require(views(parent).first { $0.isCanvas }), childCanvas = try #require(views(child).first { $0.isCanvas })
        let parentOwner = try #require(parentCanvas.owner), childOwner = try #require(childCanvas.owner)
        #expect(parentOwner !== childOwner)
        #expect(parentOwner.root === parentCanvas && childOwner.root === childCanvas)
        #expect(parentCanvas.window !== childCanvas.window)
        #expect(parentOwner.key == childOwner.key && parentOwner.image != nil && childOwner.image != nil)
        #expect(views(child).allSatisfy { $0.owner === childOwner })
        #expect(parentOwner.decodeCount == 1 && childOwner.decodeCount == 0)
        #expect(parentOwner.image === childOwner.image)
        let bitmap = try #require(childCanvas.bitmapImageRepForCachingDisplay(in: childCanvas.bounds))
        childCanvas.cacheDisplay(in: childCanvas.bounds, to: bitmap)
        #expect(childOwner.drawCount > 0 && childOwner.image != nil)
        childOwner.load(nil) // closing one presentation must not discard the shared wallpaper
        #expect(parentOwner.image != nil && state.backgroundTextures.entry != nil)
        childOwner.load(state.wallpaperURL(), cache: state.backgroundTextures)
        #expect(childOwner.image === parentOwner.image && childOwner.decodeCount == 0)
    }

    @Test func oldNewFutureAndDamagedPreferencesAreDistinct() throws {
        let name = "D.LocalGlassTests." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: name)); defer { settings.removePersistentDomain(forName: name) }
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root).preferences.appearance?.local?.material == .glass)
        var old = ChatDisplayPreferences(); var oldAppearance = WorkbenchAppearance(); oldAppearance.backgroundTransparency = 0.83
        old.appearance = oldAppearance
        let oldBytes = try JSONEncoder().encode(old)
        settings.set(oldBytes, forKey: ChatDisplayPreferences.storageKey)
        let legacy = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root)
        #expect(legacy.preferences.appearance?.local == WorkbenchLocalAppearance())
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == oldBytes)
        let secondOpen = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root)
        #expect(secondOpen.preferences.appearance?.local == WorkbenchLocalAppearance())
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == oldBytes)
        var explicit = old
        var explicitMaterial = WorkbenchLocalAppearance()
        explicitMaterial.material = .solid; explicitMaterial.strength = 0.37
        explicit.appearance?.local = explicitMaterial
        let explicitBytes = try JSONEncoder().encode(explicit)
        settings.set(explicitBytes, forKey: ChatDisplayPreferences.storageKey)
        #expect(ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root).preferences.appearance?.local == explicitMaterial)
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == explicitBytes)
        #expect(legacy.preferences.resolvedAppearance.backgroundTransparency == 0.83)
        var future = old; var local = WorkbenchLocalAppearance(); local.version = 99; future.appearance?.local = local
        let bytes = try JSONEncoder().encode(future); settings.set(bytes, forKey: ChatDisplayPreferences.storageKey)
        let protected = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root)
        #expect(protected.hasInvalidStoredRecord && !protected.update(old))
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == bytes)
        settings.set(Data("broken".utf8), forKey: ChatDisplayPreferences.storageKey)
        #expect(!legacy.update(old))
    }
    @Test func importColdReadReplaceAndRestorePreserveOriginalAndUnknownFiles() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("source.png"); try png(pattern(alpha: true), at: original)
        let originalBytes = try Data(contentsOf: original)
        let owned = root.appendingPathComponent("Appearance"); let state = ChatDisplayPreferencesState(appearanceDirectory: owned)
        await state.importWallpaper(original)
        #expect(!state.wallpaperIssue)
        let a = try #require(state.wallpaperURL()); #expect(a != original)
        #expect(FileManager.default.fileExists(atPath: a.path))
        let unknown = owned.appendingPathComponent("unknown.txt"); try Data("preserve".utf8).write(to: unknown)
        await state.importWallpaper(original)
        let b = try #require(state.wallpaperURL()); #expect(a != b)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(state.restoreSolidCanvas())
        #expect(!FileManager.default.fileExists(atPath: b.path))
        #expect(try Data(contentsOf: original) == originalBytes)
        #expect(try String(contentsOf: unknown, encoding: .utf8) == "preserve")
    }
    @Test(arguments: ["cancel", "change", "invalid", "symlink"])
    func staleOrFailedPreparationDoesNotPublish(mode: String) async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png"); try png(pattern(), at: source)
        let owned = root.appendingPathComponent("Appearance")
        let state = ChatDisplayPreferencesState(appearanceDirectory: owned)
        if mode == "invalid" { try Data("not a PNG".utf8).write(to: source) }
        if mode == "symlink" { try FileManager.default.createSymbolicLink(at: owned, withDestinationURL: root) }
        let task = Task { await state.importWallpaper(source) }
        if mode == "cancel" || mode == "change" {
            while !state.wallpaperPreparing { await Task.yield() }
            if mode == "cancel" { state.cancelWallpaperPreparation() }
            else { var next = state.preferences; next.textPointSize = 19; state.update(next) }
        }
        await task.value
        #expect(state.preferences.appearance?.local?.wallpaper == nil)
        #expect(state.wallpaperURL() == nil)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: root.path)).contains { $0.hasSuffix(".png") && $0 != "source.png" })
    }
    @Test func persistedCopyColdLoadsAndMissingFileFallsBackOnce() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "D.LocalGlassTests." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let source = root.appendingPathComponent("source.png"); try png(pattern(), at: source)
        let state = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root.appendingPathComponent("Appearance"))
        await state.importWallpaper(source)
        let cold = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: state.appearanceDirectory)
        #expect(cold.preferences == state.preferences)
        let url = try #require(cold.wallpaperURL()); try FileManager.default.removeItem(at: url)
        let owner = WorkbenchBackgroundOwner(); var failures = 0; owner.failure = { failures += 1 }
        owner.load(url)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { failures != 0 }
        for _ in 0..<100 { owner.load(url) }
        #expect(failures == 1 && owner.image == nil && owner.retainedBytes == 0)
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) != nil)
    }
    @Test func externalPreferenceChangePreservesOldSelectionAndNoExtraFiles() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "D.LocalGlassTests." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let source = root.appendingPathComponent("source.png"); try png(pattern(), at: source)
        let state = ChatDisplayPreferencesState(settings: settings, appearanceDirectory: root.appendingPathComponent("Appearance"))
        await state.importWallpaper(source)
        let original = try #require(state.wallpaperURL()), bytes = try Data(contentsOf: original)
        let task = Task { await state.importWallpaper(source) }
        while !state.wallpaperPreparing { await Task.yield() }
        settings.set(Data("external damaged record".utf8), forKey: ChatDisplayPreferences.storageKey)
        await task.value
        #expect(state.wallpaperURL() == original)
        #expect(try Data(contentsOf: original) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: original.deletingLastPathComponent().path).count == 1)
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == Data("external damaged record".utf8))
    }
    @Test(arguments: [false, true]) func atomicPublicationOwnsPartialWritesAndRefusesReplacement(partial: Bool) throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent(UUID().uuidString+".png")
        if partial {
            #expect(throws:(any Error).self) {
                try WorkbenchWallpaperPublication.publish(Data("prepared".utf8), to: target) { bytes, url in
                    try bytes.prefix(2).write(to:url); throw WorkbenchWallpaperError.saveFailed
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath:root.path).isEmpty)
        } else {
            try Data("existing".utf8).write(to:target)
            #expect(throws:(any Error).self) { try WorkbenchWallpaperPublication.publish(Data("new".utf8),to:target) }
            #expect(try String(contentsOf:target,encoding:.utf8) == "existing")
            #expect(try FileManager.default.contentsOfDirectory(atPath:root.path).count == 1)
        }
    }
    @Test(arguments: [false, true]) func preferenceFlushFailureRestoresChoiceBeforeRetiringCopy(restore: Bool) async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "D.LocalGlassTests."+UUID().uuidString
        let settings = try #require(UserDefaults(suiteName:suite)); defer { settings.removePersistentDomain(forName:suite) }
        let source = root.appendingPathComponent("source.png"); try png(pattern(),at:source)
        let initial = ChatDisplayPreferencesState(settings:settings,appearanceDirectory:root.appendingPathComponent("Appearance"))
        await initial.importWallpaper(source)
        let old = try #require(initial.wallpaperURL()), oldBytes = try Data(contentsOf:old)
        var flushes = 0
        let failed = ChatDisplayPreferencesState(settings:settings,appearanceDirectory:initial.appearanceDirectory,
            commitAppearance: { _ in flushes += 1; return flushes != 1 })
        let owner = WorkbenchBackgroundOwner(); owner.load(old, cache: failed.backgroundTextures)
        try await waitForTestState(.milliseconds(5000), poll: .milliseconds(10)) { owner.image != nil }
        let prepared = try #require(owner.image)
        if restore { #expect(!failed.restoreSolidCanvas()) }
        else { await failed.importWallpaper(source) }
        owner.load(old, cache: failed.backgroundTextures)
        #expect(owner.image === prepared && owner.decodeCount == 1,
                "A failed save retains the warm original; opening settings must not flash a fallback")
        #expect(flushes == 2 && failed.wallpaperIssue)
        #expect(failed.wallpaperURL() == old)
        #expect(try Data(contentsOf:old) == oldBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath:old.deletingLastPathComponent().path).count == 1)
        #expect(ChatDisplayPreferencesState(settings:settings).preferences == initial.preferences)
    }

    @Test(arguments: [false, true])
    func glassZoomAndRepeatedUpdatesProfile(zooming: Bool) throws {
        let image = try pattern(width: 640, height: 480)
        let size = CGSize(width: 320, height: 240)
        let geometry = WorkbenchLocalRenderer.RefractionGeometry()
        let contour: (CGRect, CGFloat) -> CGPath = { rect, inset in
            RoundedRectangle(cornerRadius: 24, style: .continuous).inset(by: inset).path(in: rect).cgPath
        }
        let context = try #require(WorkbenchLocalRenderer.bitmap(width: 640, height: 480))
        context.scaleBy(x: 2, y: 2)
        let start = Date()
        for tick in 0..<60 {
            let zoom = zooming ? 0.65 + CGFloat(tick % 30) * 0.02 : 1
            WorkbenchLocalRenderer.draw(in: context, size: size,
                rect: CGRect(x: CGFloat(100 + tick), y: 60, width: size.width * zoom, height: size.height * zoom),
                viewport: CGSize(width: 1100, height: 760), image: image,
                canvas: "#111D1A", panel: "#1D2B25", strength: 0.55, glass: true,
                contour: contour, geometry: geometry)
        }
        print("ZOOM_GLASS_PROFILE zooming=\(zooming) frames=60 seconds=\(Date().timeIntervalSince(start))")
        #expect(context.makeImage() != nil)
    }

    @Test func canvasPanKeepsDisabledReadabilityIdle() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pan.png"); try png(pattern(width: 1024, height: 768), at: file)
        let owner = WorkbenchBackgroundOwner()
        let root = WorkbenchBackgroundNSView(frame: CGRect(x: 0, y: 0, width: 1100, height: 760))
        root.isCanvas = true; root.owner = owner; owner.root = root
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        defer { window.contentView = nil; window.close() }
        let scroll = NSScrollView(frame: root.bounds); root.addSubview(scroll)
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 2200, height: 1400)); scroll.documentView = document
        var plates: [WorkbenchBackgroundNSView] = []
        for row in 0..<2 { for column in 0..<2 {
            let plate = WorkbenchBackgroundNSView(frame: CGRect(x: 100 + column * 400, y: 100 + row * 280, width: 320, height: 240))
            plate.owner = owner; plate.contour = { rect, inset in CGPath(roundedRect: rect.insetBy(dx: inset, dy: inset), cornerWidth: 16, cornerHeight: 16, transform: nil) }
            document.addSubview(plate); owner.surfaces.add(plate); plates.append(plate)
        } }
        owner.load(file)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { owner.image != nil }
        let raw = try #require(owner.image)
        owner.setSyntheticGlassSource(try #require(WorkbenchLocalRenderer.blur(raw)))
        window.contentView?.layoutSubtreeIfNeeded()
        let before = owner.readability.geometryUpdates, decode = owner.decodeCount
        let blursBeforePan = WorkbenchBackgroundCounters.snapshot.blurs
        let context = try #require(WorkbenchLocalRenderer.bitmap(width: 640, height: 480))
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        context.scaleBy(x: 2, y: 2)
        let start = Date()
        print("PAN_PROFILE_START pid=\(ProcessInfo.processInfo.processIdentifier)")
        for tick in 1...120 {
            scroll.contentView.scroll(to: CGPoint(x: tick % 60, y: tick % 30))
            for plate in plates { plate.draw(plate.bounds) }
        }
        print("PAN_PROFILE seconds=\(Date().timeIntervalSince(start)) geometry=\(owner.readability.geometryUpdates - before) draws=\(owner.drawCount)")
        #expect(owner.readability.geometryUpdates == before, "Disabled enhancement must not maintain the overlap spatial index while panning")
        #expect(owner.decodeCount == decode && WorkbenchBackgroundCounters.snapshot.blurs == blursBeforePan)
        #expect(plates.allSatisfy { $0.owner === owner && !$0.readability.enabled })
    }

    @Test func reviewSeedIsConsumedAndResetDoesNotResurrectIt() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let suite = "D.LocalGlassTests."+UUID().uuidString
        let settings = try #require(UserDefaults(suiteName:suite)); defer { settings.removePersistentDomain(forName:suite) }
        var seed = ChatDisplayPreferences(); var appearance = WorkbenchAppearance(); appearance.local = WorkbenchLocalAppearance()
        appearance.local?.strength = 0.9; seed.appearance = appearance
        try JSONEncoder().encode(seed).write(to:root.appendingPathComponent("initial-preferences.json"))
        let state = ChatDisplayPreferencesState(settings:settings,appearanceDirectory:root)
        #expect(state.preferences == seed)
        state.reset()
        let cold = ChatDisplayPreferencesState(settings:settings,appearanceDirectory:root)
        #expect(cold.preferences.appearance?.local?.strength == 0.55)
    }

    @Test func localDecorationDoesNotReceiveInputAndBridgeKeepsOwner() {
        let view = WorkbenchBackgroundNSView(frame: CGRect(x:0,y:0,width:100,height:100))
        #expect(view.hitTest(CGPoint(x:50,y:50)) == nil)
        #expect(view.isOpaque)
        let owner = WorkbenchBackgroundOwner()
        let root = RetainedContentRoot(content: Text("unchanged"), lifecycle: MetadataEditorLifecycle(), background: owner)
        #expect(root.background === owner)
    }
}

extension WorkbenchLocalGlassTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func featureGuideOwnsItsWindowGlassAndPreservesSearch(scheme: ColorScheme) async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let state = ChatDisplayPreferencesState(appearanceDirectory: root.appendingPathComponent("Appearance"))
        let source = root.appendingPathComponent("fixture.png"); try png(pattern(), at: source)
        await state.importWallpaper(source)
        let parent = NSHostingView(rootView: Text("Parent").frame(width: 700,height: 500).workbenchPresentation(state: state))
        let main = NSWindow(contentRect: .init(x: 0,y: 0,width: 700,height: 500),styleMask: [.titled],backing: .buffered,defer: false)
        main.isReleasedWhenClosed = false; main.contentView = parent
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        func settle(_ v: NSView) async throws { try await v.waitForTestLayout() }
        try await settle(parent)
        let parentCanvas = try #require(descendants(parent).compactMap { $0 as? WorkbenchBackgroundNSView }.first { $0.isCanvas })
        let parentOwner = try #require(parentCanvas.owner); try #require(parentOwner.image != nil)
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"]), help = WorkbenchHelpStore()
        let presentation = WorkbenchHelpPresentation(featureID: nil, token: nil, context: nil)
        func content() -> some View {
            WorkbenchFeatureGuide(presentation: presentation, store: help)
                .environment(\.workbenchAppearanceState, state).environment(\.workbenchBackground,parentOwner)
                .environment(\.chatDisplayPreferences,state.preferences).environment(\.dLanguageStore,language)
                .environment(\.colorScheme,scheme)
        }
        let host = NSHostingView(rootView: content())
        let window = NSWindow(contentRect: .init(x: 0,y: 0,width: 800,height: 600),styleMask: [.titled],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close(); main.contentView = nil; main.close() }
        try await settle(host)
        let surfaces = descendants(host).compactMap { $0 as? WorkbenchBackgroundNSView }
        let canvas = try #require(surfaces.first { $0.isCanvas })
        let owner = try #require(canvas.owner), image = try #require(owner.image)
        #expect(owner !== parentOwner && owner.root === canvas && owner.root?.window === window)
        #expect(image === parentOwner.image)
        #expect(surfaces.filter { !$0.isGeometryOnly }.allSatisfy { $0.owner === owner })
        let input = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        input.stringValue = "用户说明 / Save"
        for strength in [0.0, 0.55, 1.0] {
            var value = state.preferences; value.appearance?.local?.strength = strength
            try #require(state.update(value)); try language.select(strength == 0 ? "en" : "zh-Hans")
            host.rootView = content()
            try await waitForTestState(.seconds(1)) {
                host.layoutSubtreeIfNeeded()
                // The guide mounts its own canvas even when it has no child plates.
                let live = descendants(host).compactMap { $0 as? WorkbenchBackgroundNSView }.filter { !$0.isGeometryOnly }
                return live.contains { $0 === canvas } && live.allSatisfy { abs($0.strength - strength) < 0.001 }
            }
            let current = descendants(host).compactMap { $0 as? WorkbenchBackgroundNSView }
            #expect(current.contains { $0 === canvas } && owner.image === image && abs(canvas.strength - strength) < 0.001)
            #expect(current.filter { !$0.isCanvas && !$0.isGeometryOnly }.allSatisfy { abs($0.strength - strength)<0.001 })
            #expect(descendants(host).contains { $0 === input } && input.stringValue == "用户说明 / Save")
        }
        #expect(help.presentation == nil && owner.decodeCount == 0 && owner.glassPreparationCount == 0)
    }

}
