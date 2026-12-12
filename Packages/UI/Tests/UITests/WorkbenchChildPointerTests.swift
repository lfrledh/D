import AppKit
import SwiftUI
import Testing
@testable import UI

/// Actual hosted surface, layout-derived coordinates and AppKit responder routing.
/// These are test-process events, not evidence of OS mouse delivery to the signed app.
@Suite(.serialized) @MainActor struct WorkbenchChildPointerTests {
    private struct Underlay: NSViewRepresentable {
        let control: NSButton
        func makeNSView(context: Context) -> NSButton { control }
        func updateNSView(_ view: NSButton, context: Context) {}
    }

    @Test func hostedWindowMountsPanelsAndMenusOutsideManagedChildren() async throws {
        let control = NSButton(title: "Background", target: nil, action: nil)
        let prefs = ChatDisplayPreferencesState()
        func root(_ show: Bool, _ label: String) -> some View {
            Underlay(control: control)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .workbenchSheet(isPresented: .constant(show), title: "Settings") { Text(label) }
                .environment(\.workbenchAppearanceState, prefs)
                .workbenchPanelLayer()
        }
        let controller = NSHostingController(rootView: root(false, "A"))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        WorkbenchChildPanels.registerOwner(window)
        window.setContentSize(.init(width: 1080, height: 740))
        func layout() async {
            for _ in 0..<8 { controller.view.layoutSubtreeIfNeeded(); await Task.yield() }
        }
        await layout()
        let layer = try #require(WorkbenchChildPanels.panelContainer(on: window))
        #expect(layer !== controller.view && layer.isDescendant(of: controller.view))
        func hit() -> NSView? {
            let center = control.convert(CGPoint(x: control.bounds.midX, y: control.bounds.midY), to: controller.view.superview)
            return controller.view.hitTest(center)
        }
        #expect(hit() === control)
        func openMenu() -> WorkbenchPopupOverlay? {
            WorkbenchPopupOverlay.present(from: control, contextID: "main", title: "Menu",
                items: [.init(id: "choice", title: "Choice", action: {})],
                style: .init(owner: nil, palette: .defaultLight, strength: 0.55, drawsGlass: true,
                             legacyFill: nil, readability: .init()), validContext: { true })
        }
        let backgroundMenu = try #require(openMenu())
        controller.rootView = root(true, "A")
        await layout()
        let panel = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        #expect(panel.superview === layer)
        #expect(backgroundMenu.superview == nil && !WorkbenchPopupOverlay.isPresented(on: window))
        let previous = window.firstResponder
        #expect(openMenu() == nil)
        #expect(window.firstResponder === previous)
        controller.rootView = root(true, "B")
        window.setContentSize(.init(width: 1250, height: 800))
        await layout()
        #expect(WorkbenchChildPanels.frontmostSurface(on: window) === panel)
        #expect(panel.superview === layer && panel.frame == layer.bounds)
        #expect(layer.bounds.size == controller.view.bounds.size)
        #expect(hit()?.isDescendant(of: panel) == true)
        controller.rootView = root(false, "B")
        await layout()
        #expect(panel.superview == nil && hit() === control)
        let popup = try #require(openMenu())
        #expect(popup.superview === layer)
        popup.cancel(restoreFocus: false)
        #expect(hit() === control)
    }

    private final class FocusWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func replacingMenuWithPanelPreservesEditorSelection() async throws {
        let window = FocusWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 740),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        let editor = NSTextView(frame: content.bounds)
        content.addSubview(editor)
        editor.string = "Keep the selection"
        try #require(window.makeFirstResponder(editor))
        let range = NSRange(location: 5, length: 3)
        editor.setSelectedRange(range)
        let popup = try #require(WorkbenchPopupOverlay.present(from: editor, contextID: "editor", title: "Menu",
            items: [.init(id: "choice", title: "Choice", action: {})],
            style: .init(owner: nil, palette: .defaultLight, strength: 0.55, drawsGlass: true,
                         legacyFill: nil, readability: .init()), validContext: { true }))
        try #require(window.firstResponder === popup)
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Settings",
            content: AnyView(Text("Settings")), preferences: ChatDisplayPreferencesState(), language: nil))
        await Task.yield()
        #expect(popup.superview == nil)
        panel.close()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange() == range)
    }

    private func fixture() throws -> (NSWindow, WorkbenchChildPanelHandle, WorkbenchChildHostingView, URL) {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 740),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = ChildBackgroundReceiver()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-child-pointer-" + UUID().uuidString)
        let content = AnyView(VStack { Text("Static heading"); Divider(); ScrollView { Text("One row"); Spacer(minLength: 100) }; Spacer() }.padding(16))
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Model selection", content: content,
            preferences: ChatDisplayPreferencesState(appearanceDirectory: root), language: nil))
        let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        overlay.layoutSubtreeIfNeeded()
        let host = try #require(overlay.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        host.layoutSubtreeIfNeeded()
        return (window, panel, host, root)
    }
    private func event(_ point: CGPoint, window: NSWindow, type: NSEvent.EventType = .leftMouseDown, clicks: Int = 1) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0))
    }
    private func route(_ point: CGPoint, window: NSWindow) throws -> NSView {
        let frame = try #require(window.contentView?.superview)
        let hit = try #require(frame.hitTest(frame.superview?.convert(point, from: nil) ?? point))
        hit.mouseDown(with: try event(point, window: window))
        hit.mouseUp(with: try event(point, window: window, type: .leftMouseUp))
        return hit
    }

    @Test func titleDragClampsRemembersAndDoubleClickCenters() throws {
        let (window, panel, host, root) = try fixture()
        defer { panel.close(); window.close(); try? FileManager.default.removeItem(at: root) }
        let surface = try #require(host.superview)
        func titlePoint(_ view: NSView) throws -> CGPoint {
            let parent = try #require(view.superview)
            return parent.convert(CGPoint(x: view.frame.midX, y: view.frame.minY + 22), to: nil)
        }
        func target(_ point: CGPoint) throws -> NSView {
            let parent = try #require(surface.superview)
            return try #require(surface.hitTest(parent.convert(point, from: nil)))
        }
        for dx in [-1.0, 1.0] { for dy in [-1.0, 1.0] {
            let start = try titlePoint(host)
            let destination = surface.convert(CGPoint(x: dx * 3000, y: dy * 3000), to: nil)
            let hit = try target(start)
            #expect(hit === surface)
            hit.mouseDown(with: try event(start, window: window))
            hit.mouseDragged(with: try event(destination, window: window, type: .leftMouseDragged))
            hit.mouseUp(with: try event(destination, window: window, type: .leftMouseUp))
            #expect((dx < 0 ? host.frame.minX : surface.bounds.width - host.frame.maxX) == 8)
            #expect((dy < 0 ? host.frame.minY : surface.bounds.height - host.frame.maxY) == 8)
        } }
        let close = surface.convert(CGPoint(x: host.frame.maxX - 32, y: host.frame.minY + 26), to: nil)
        let closeTarget = try target(close)
        #expect(closeTarget !== surface)
        let saved = host.frame.origin
        panel.close()
        let next = try #require(WorkbenchChildPanelHandle(owner: window, title: "Second", content: AnyView(Text("Second")),
            preferences: ChatDisplayPreferencesState(appearanceDirectory: root), language: nil))
        defer { next.close() }
        let mounted = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        mounted.layoutSubtreeIfNeeded()
        let child = try #require(mounted.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        child.layoutSubtreeIfNeeded()
        #expect(child.frame.origin == saved)
        window.setContentSize(CGSize(width: 900, height: 680))
        window.contentView?.layoutSubtreeIfNeeded(); mounted.layoutSubtreeIfNeeded()
        #expect(mounted.bounds.insetBy(dx: 8, dy: 8).contains(child.frame))
        let point = try titlePoint(child)
        mounted.mouseDown(with: try event(point, window: window, clicks: 2))
        #expect(child.frame.midX == mounted.bounds.midX && child.frame.midY == mounted.bounds.midY)
    }

    @Test func visibleBlankAreasAndForwardedEventsAreInternalAfterResize() throws {
        let (window, panel, host, root) = try fixture()
        defer { panel.close(); window.close(); try? FileManager.default.removeItem(at: root) }
        let gate = host.closeGate
        gate.update(dirty: true, busy: false, save: nil)
        for size in [CGSize(width: 1080, height: 740), CGSize(width: 1400, height: 900)] {
            window.setContentSize(size)
            let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
            overlay.layoutSubtreeIfNeeded(); host.layoutSubtreeIfNeeded()
            let b = host.bounds
            for p in [CGPoint(x:b.midX,y:26), CGPoint(x:b.midX,y:52), CGPoint(x:b.midX,y:b.midY),
                      CGPoint(x:1,y:b.midY), CGPoint(x:b.maxX-1,y:b.midY),
                      CGPoint(x:b.midX,y:1), CGPoint(x:b.midX,y:b.maxY-1), CGPoint(x:2,y:2)] {
                let point = host.convert(p, to:nil)
                _ = try route(point, window:window)
                #expect(panel.isVisible && !gate.asksToClose, "Internal blank/edge at \(p) must not request close")
                gate.keepEditing()
                // An unhandled NSView mouseDown can arrive through the responder
                // chain even when hit testing originally selected an inner view.
                overlay.mouseDown(with: try event(point, window:window))
                #expect(!gate.asksToClose, "Forwarded internal event must remain internal")
                gate.keepEditing()
            }
        }
    }

    @Test func outsideClickConsumesOnlyTopSurfaceAndKeepsFailedSave() async throws {
        let (window, panel, host, root) = try fixture()
        defer { panel.close(); window.close(); try? FileManager.default.removeItem(at: root) }
        let gate = host.closeGate
        var saves = 0
        gate.update(dirty:true,busy:false,save:{ saves += 1; throw NSError(domain:"controlled",code:1) })
        let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on:window))
        let outside = overlay.convert(CGPoint(x:4,y:4),to:nil)
        let hit = try route(outside,window:window)
        #expect(hit === overlay && gate.asksToClose && panel.isVisible)
        gate.saveAndClose()
        for _ in 0..<10 { await Task.yield() }
        #expect(saves == 1 && gate.failure != nil && panel.isVisible && gate.dirty)
        gate.keepEditing()
        let start = host.convert(CGPoint(x:host.bounds.midX,y:26),to:nil)
        let frame = try #require(window.contentView?.superview)
        let insideHit = try #require(frame.hitTest(frame.superview?.convert(start,from:nil) ?? start))
        insideHit.mouseDown(with:try event(start,window:window))
        insideHit.mouseDragged(with:try event(outside,window:window,type:.leftMouseDragged))
        insideHit.mouseUp(with:try event(outside,window:window,type:.leftMouseUp))
        #expect(!gate.asksToClose && panel.isVisible)
        let nested = try #require(WorkbenchChildPanelHandle(owner:window,title:"Nested",content:AnyView(Text("Child")),
            preferences:ChatDisplayPreferencesState(appearanceDirectory:root),language:nil))
        WorkbenchChildPanels.frontmostSurface(on:window)?.layoutSubtreeIfNeeded()
        overlay.mouseDown(with:try event(outside,window:window))
        #expect(panel.isVisible && nested.isVisible && !gate.asksToClose)
        _ = try route(outside,window:window)
        #expect(!nested.isVisible && panel.isVisible && !gate.asksToClose)
        let background = try #require(window.contentView as? ChildBackgroundReceiver)
        #expect(background.downs == 0 && background.ups == 0)
    }

    @Test func childMenuRemainsAboveUpdatedPanelAndConsumesItsOutsideClick() throws {
        let (window, panel, host, root) = try fixture()
        defer { panel.close(); window.close(); try? FileManager.default.removeItem(at: root) }
        let surface = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        let popup = try #require(WorkbenchPopupOverlay.present(from: host, contextID: "child-material",
            title: "Material", items: [.init(id: "glass", title: "Glass", action: {})],
            style: .init(owner: nil, palette: .defaultLight, strength: 0.55, drawsGlass: true,
                         legacyFill: nil, readability: .init()), validContext: { true }))
        #expect(popup.superview === surface && surface.subviews.last === popup)
        panel.setTitle("Updated panel")
        window.setContentSize(.init(width: 1200, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        surface.layoutSubtreeIfNeeded()
        #expect(host.superview === surface && window.firstResponder === popup)
        #expect(popup.convert(popup.bounds, to: nil) == surface.convert(surface.bounds, to: nil))
        let outside = surface.convert(CGPoint(x: 4, y: 4), to: nil)
        let hit = try route(outside, window: window)
        #expect(hit === popup && !WorkbenchPopupOverlay.isPresented(on: window))
        #expect(panel.isVisible && !host.closeGate.asksToClose)
        let background = try #require(window.contentView as? ChildBackgroundReceiver)
        #expect(background.downs == 0 && background.ups == 0)
    }

    @Test func foreignWindowAndOwnedMenuDoNotCloseParent() throws {
        let (window, panel, host, root) = try fixture()
        let other = NSWindow(contentRect:window.frame,styleMask:[.titled],backing:.buffered,defer:false)
        other.isReleasedWhenClosed = false
        defer { panel.close(); window.close(); other.close(); try? FileManager.default.removeItem(at:root) }
        let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on:window))
        overlay.mouseDown(with:try event(.init(x:4,y:4),window:other))
        #expect(panel.isVisible)
        let popup = try #require(WorkbenchPopupOverlay.present(from:host,contextID:"child-pointer-menu",title:"Menu",
            items:[.init(id:"one",title:"One",action:{})],
            style:.init(owner:nil,palette:.defaultLight,strength:0.55,drawsGlass:true,legacyFill:nil,readability:.init()),validContext:{true}))
        overlay.mouseDown(with:try event(overlay.convert(.init(x:4,y:4),to:nil),window:window))
        #expect(panel.isVisible && WorkbenchPopupOverlay.isPresented(on:window))
        let escape = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53))
        popup.keyDown(with:escape)
    }
}

@MainActor private final class ChildBackgroundReceiver: NSView {
    var downs = 0, ups = 0
    override func mouseDown(with event: NSEvent) { downs += 1 }
    override func mouseUp(with event: NSEvent) { ups += 1 }
}
