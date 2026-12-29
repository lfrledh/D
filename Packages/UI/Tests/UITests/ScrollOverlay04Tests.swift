import DTestSupport
import AppKit
import QuartzCore
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import UI

@Suite("D-CLOSE-04 scroll overlays")
@MainActor struct ScrollOverlay04Tests {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private final class TilingScroll: NSScrollView {
        var tilings = 0
        override func tile() {
            tilings += 1
            super.tile()
        }
    }

    private let always = WorkbenchScrollStyle(ink: .black, persistent: true, reduceMotion: true)
    private let automatic = WorkbenchScrollStyle(ink: .white, persistent: false, reduceMotion: true)

    private func fixture(_ size: CGSize, native: Bool = true) -> TilingScroll {
        let scroll = TilingScroll(frame: CGRect(x: 0, y: 0, width: 260, height: 120))
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.scrollerStyle = .legacy
        scroll.hasVerticalScroller = native
        scroll.hasHorizontalScroller = native
        scroll.documentView = Document(frame: CGRect(origin: .zero, size: size))
        scroll.tile()
        return scroll
    }

    private func bars(_ overlay: WorkbenchScrollOverlay) -> [NSScroller] {
        overlay.subviews.compactMap { $0 as? NSScroller }.filter { !$0.isHidden }
    }

    @Test func visibleDocumentEdgesInAWindow() async throws {
        for kind in ["scroll", "editor", "prebuilt"] {
            let frame = CGRect(x: 0, y: 0, width: 260, height: 120)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.backgroundColor = .white
            window.hasShadow = false
            defer { window.close() }
            let scroll: NSScrollView
            var early: WorkbenchScrollOverlay?
            if kind == "editor" {
                let host = NSHostingView(rootView:
                    TextEditor(text: .constant(String(repeating: "X\n", count: 70)))
                        .scrollContentBackground(.hidden).frame(width: frame.width, height: frame.height))
                host.frame = frame
                window.contentView = host
                window.orderFront(nil)
                try await host.waitForTestLayout { find(host) != nil }
                func find(_ view: NSView) -> NSScrollView? {
                    if let target = view as? NSScrollView, target.documentView is NSTextView { return target }
                    for child in view.subviews { if let result = find(child) { return result } }
                    return nil
                }
                scroll = try #require(find(host))
            } else {
                scroll = fixture(CGSize(width: 260, height: 900), native: false)
                if kind == "prebuilt" { early = WorkbenchScrollOverlay(scroll, style: always) }
                window.contentView?.addSubview(scroll)
                window.orderFront(nil)
            }
            scroll.drawsBackground = false
            let clip = scroll.contentView
            let document = try #require(scroll.documentView)
            if let text = document as? NSTextView {
                text.drawsBackground = true
                text.backgroundColor = .black
            } else {
                document.wantsLayer = true
                document.layer?.backgroundColor = NSColor.black.cgColor
            }
            let overlay = early ?? WorkbenchScrollOverlay(scroll, style: always)
            defer { overlay.detach() }
            let content = try await SCShareableContent.current
            let id = CGWindowID(window.windowNumber)
            let target = try #require(content.windows.first { $0.windowID == id })
            let filter = SCContentFilter(desktopIndependentWindow: target)
            let config = SCStreamConfiguration()
            config.width = 260
            config.height = 120
            config.ignoreShadowsSingleWindow = true
            config.showsCursor = false
            for fraction in [CGFloat(0), 0.5, 1] {
                let end = document.frame.height - clip.bounds.height
                #expect(end > 0)
                clip.scroll(to: CGPoint(x: 0, y: end * fraction))
                scroll.reflectScrolledClipView(clip)
                overlay.refresh(always)
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(90))
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let pixels = NSBitmapImageRep(cgImage: image)
                func white(_ y: Int) throws -> CGFloat {
                    let color = try #require(pixels.colorAt(x: 140, y: y)?.usingColorSpace(.deviceRGB))
                    return color.redComponent
                }
                let top = try white(2), mid = try white(60), bottom = try white(117)
                let info = "\(kind) \(fraction) rgb \(top) \(mid) \(bottom) flip \(clip.isFlipped) layer \(String(describing: clip.layer?.isGeometryFlipped)) start \(String(describing: (clip.layer?.mask as? CAGradientLayer)?.startPoint.y))"
                #expect(mid < 0.15, "\(info)")
                #expect(fraction == 0 ? top < 0.15 : top > 0.55, "\(info)")
                #expect(fraction == 1 ? bottom < 0.15 : bottom > 0.55, "\(info)")
            }
        }
    }

    @Test func settingsUseExplicitChoiceRegardlessOfDevice() {
        #expect(WorkbenchScrollStyle.isPersistent("Always"))
        for preference in [nil, "Automatic", "WhenScrolling", ""] {
            #expect(!WorkbenchScrollStyle.isPersistent(preference))
        }
        #expect(WorkbenchScrollStyle.thickness(near: false) == 4)
        #expect(WorkbenchScrollStyle.thickness(near: true) == 7)
        #expect(WorkbenchScrollStyle.opacity(near: false) == 0.30)
        #expect(WorkbenchScrollStyle.opacity(near: true) == 0.42)
    }

    @Test func clipRangeAccountsForInsetFlippingAndBounce() throws {
        for length: CGFloat in [0, 100, 100.5, .infinity, .nan] {
            #expect(WorkbenchScrollRange(start: 0, length: length, viewport: 100, origin: 0) == nil)
        }
        for reversed in [false, true] {
            let range = try #require(WorkbenchScrollRange(start: -10, length: 500, viewport: 100,
                                                         origin: 90, reversed: reversed))
            #expect(range.proportion == 0.2)
            #expect(range.fraction == (reversed ? 0.75 : 0.25))
            #expect(range.origin(for: range.fraction) == 90)
            #expect(range.origin(for: -2) == (reversed ? 390 : -10))
            #expect(range.origin(for: 2) == (reversed ? -10 : 390))
        }
        #expect(WorkbenchScrollRange(start: 0, length: 400, viewport: 90, origin: -42)?.fraction == 0)
        #expect(WorkbenchScrollRange(start: 0, length: 400, viewport: 90, origin: 360)?.fraction == 1)
    }

    @Test func nativeIdentityNoGutterNoRetileAndReversibleMasks() throws {
        let scroll = fixture(CGSize(width: 800, height: 1000))
        let clip = scroll.contentView, document = scroll.documentView
        let native = try #require(scroll.verticalScroller)
        let target = native.target, action = native.action
        let overlay = WorkbenchScrollOverlay(scroll, style: always)
        scroll.layoutSubtreeIfNeeded()
        #expect(scroll.scrollerStyle == .overlay)
        #expect(scroll.contentView === clip && scroll.documentView === document)
        #expect(scroll.verticalScroller === native)
        #expect(native.target === target && native.action == action)
        #expect(scroll.hasVerticalScroller && scroll.hasHorizontalScroller)
        #expect(clip.frame.size == scroll.bounds.size)
        #expect(bars(overlay).count == 2)
        #expect(overlay.hitTest(CGPoint(x: 80, y: 60)) == nil)
        clip.scroll(to: .zero)
        let gradient = try #require(clip.layer?.mask as? CAGradientLayer)
        let atTop = try #require(gradient.colors as? [CGColor])
        #expect(atTop.first?.alpha == 1 && atTop.last?.alpha == 0)
        scroll.tilings = 0
        for step in 1...30 {
            clip.scroll(to: CGPoint(x: step, y: step * 2))
            scroll.reflectScrolledClipView(clip)
        }
        #expect(scroll.tilings == 0)
        #expect(clip.layer?.mask === gradient)
        let middle = try #require(gradient.colors as? [CGColor])
        #expect(middle.first?.alpha == 0 && middle.last?.alpha == 0)
        clip.scroll(to: CGPoint(x: 0, y: 1000 - clip.bounds.height))
        let bottom = try #require(gradient.colors as? [CGColor])
        #expect(bottom.first?.alpha == 0 && bottom.last?.alpha == 1)
        overlay.detach()
        #expect(clip.layer?.mask == nil)
        #expect(scroll.scrollerStyle == .legacy)
        #expect(scroll.verticalScroller === native)
        #expect(overlay.superview == nil)
    }

    @Test func emptyEditorAndShortDocumentNeverReserveATrack() {
        let scroll = fixture(CGSize(width: 240, height: 80))
        let overlay = WorkbenchScrollOverlay(scroll, style: always)
        defer { overlay.detach() }
        #expect(bars(overlay).isEmpty)
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 260, height: 180))
        scroll.documentView = editor
        overlay.refresh(always)
        #expect(bars(overlay).isEmpty)
        #expect(scroll.contentView.layer?.mask == nil)
        #expect(overlay.hitTest(CGPoint(x: 255, y: 40)) == nil)
        editor.string = "a"
        editor.setFrameSize(CGSize(width: 260, height: 360))
        overlay.refresh(always)
        #expect(bars(overlay).count == 1)
        editor.string = ""
        NotificationCenter.default.post(name: NSText.didChangeNotification, object: editor)
        #expect(bars(overlay).isEmpty)
        #expect(scroll.documentView === editor)
    }

    @Test func hiddenIndicatorAxesKeepTheirPolicyAndScrollWithNativeActions() throws {
        let scroll = fixture(CGSize(width: 900, height: 120), native: false)
        let overlay = WorkbenchScrollOverlay(scroll, style: always)
        defer { overlay.detach() }
        let bar = try #require(bars(overlay).first)
        #expect(bar.frame.width > bar.frame.height)
        #expect(scroll.contentView.layer?.mask == nil)
        #expect(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller)
        bar.doubleValue = 0.5
        #expect(bar.sendAction(bar.action, to: bar.target))
        #expect(abs(scroll.contentView.bounds.minX - 320) < 1)
        #expect(scroll.contentView.bounds.minY == 0)
        scroll.documentView?.setFrameSize(CGSize(width: 180, height: 110))
        #expect(bars(overlay).isEmpty)
    }

    @Test func scrollRevealsHoverExpandsAndIdleFadesWithoutMovingContent() async throws {
        let scroll = fixture(CGSize(width: 260, height: 600))
        let overlay = WorkbenchScrollOverlay(scroll, style: automatic)
        defer { overlay.detach() }
        let bar = try #require(bars(overlay).first)
        let thumb = try #require(bar.layer?.sublayers?.first { $0.name == "workbench-scroll-thumb" })
        let size = scroll.contentSize
        #expect(thumb.opacity == 0)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 80))
        #expect(thumb.opacity == 1)
        #expect(thumb.frame.width == 4)
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        bar.mouseEntered(with: event)
        #expect(thumb.frame.width == 7)
        bar.mouseExited(with: event)
        #expect(thumb.frame.width == 4)
        try await waitForTestState(.milliseconds(1250)) { thumb.opacity == 0 }
        #expect(thumb.opacity == 0)
        overlay.refresh(always)
        #expect(thumb.opacity == 1)
        #expect(scroll.contentSize == size)
        #expect(scroll.contentView.bounds.minY == 80)
    }

    @Test func preservesExistingClipMask() {
        let scroll = fixture(CGSize(width: 260, height: 600))
        scroll.contentView.wantsLayer = true
        let owned = CALayer()
        scroll.contentView.layer?.mask = owned
        let overlay = WorkbenchScrollOverlay(scroll, style: always)
        #expect(scroll.contentView.layer?.mask === owned)
        overlay.detach()
        #expect(scroll.contentView.layer?.mask === owned)
    }

    @Test func canvasTracksFollowShellWithoutChangingEitherScrollRange() throws {
        let scroll = fixture(CGSize(width: 900, height: 600), native: false)
        let clip = scroll.contentView
        let marker = WorkbenchCanvasScrollGeometry.Marker()
        let center = CGRect(x: 30, y: 20, width: 160, height: 95)
        let area = WorkbenchCanvasScrollGeometry.tracks(in: center, above: 100)
        #expect(area.maxY == 100 - WorkbenchDesign.Space.gap)
        marker.update(scroll, area: area)
        let overlay = WorkbenchScrollOverlay(scroll, style: always)
        defer { overlay.detach() }
        let vertical = try #require(bars(overlay).first { $0.frame.height > $0.frame.width })
        let horizontal = try #require(bars(overlay).first { $0.frame.width > $0.frame.height })
        #expect(vertical.frame.minY == area.minY && vertical.frame.maxX == area.maxX)
        #expect(horizontal.frame.minX == area.minX && horizontal.frame.maxY == area.maxY)
        #expect(vertical.frame.maxY == horizontal.frame.minY && horizontal.frame.maxX == vertical.frame.minX)
        #expect(overlay.hitTest(CGPoint(x: 255, y: 60)) == nil)
        vertical.doubleValue = 0.25
        #expect(vertical.sendAction(vertical.action, to: vertical.target))
        horizontal.doubleValue = 0.5
        #expect(horizontal.sendAction(horizontal.action, to: horizontal.target))
        #expect(clip.bounds == CGRect(x: 320, y: 120, width: 260, height: 120))
        let before = clip.bounds
        marker.update(scroll, area: center)
        #expect(horizontal.frame.maxY == center.maxY)
        marker.update(scroll, area: WorkbenchCanvasScrollGeometry.tracks(in: center, above: 12))
        #expect(bars(overlay).isEmpty)
        marker.update(nil, area: .zero)
        #expect(vertical.frame.maxX == overlay.bounds.maxX)
        #expect(horizontal.frame.maxY == overlay.bounds.maxY)
        #expect(clip.bounds == before)
    }

    private func thumb(_ bar: NSScroller) throws -> CALayer {
        try #require(bar.layer?.sublayers?.first { $0.name == "workbench-scroll-thumb" })
    }

    @Test func hoverRequiresTheFrontmostHitEvenWhileInsideTheSameTrack() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 280),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        let scroll = fixture(CGSize(width: 260, height: 600), native: false)
        root.addSubview(scroll)
        let overlay = WorkbenchScrollOverlay(scroll, style: automatic)
        defer { overlay.detach() }
        let bar = try #require(bars(overlay).first)
        let ink = try thumb(bar)
        let point = bar.convert(CGPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        let button = NSButton(frame: bar.convert(bar.bounds, to: root))
        root.addSubview(button, positioned: .above, relativeTo: scroll)
        bar.mouseEntered(with: event)
        bar.mouseExited(with: event)
        #expect(ink.opacity == 0)
        button.isHidden = true
        bar.mouseMoved(with: event)
        #expect(ink.opacity == 1 && ink.frame.width == 7)
        button.isHidden = false
        bar.mouseMoved(with: event)
        #expect(ink.frame.width == 4)
    }

    @Test func presentationImmediatelyHidesBackgroundEvenWithAlwaysShow() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1080, height: 740),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        let scroll = fixture(CGSize(width: 260, height: 600), native: false)
        root.addSubview(scroll)
        let anchor = ScrollOverlayRegistration(frame: .zero)
        anchor.style = always
        root.addSubview(anchor)
        defer { anchor.removeFromSuperview() }
        await settle()
        let overlay = try #require(scroll.subviews.compactMap { $0 as? WorkbenchScrollOverlay }.first)
        let bar = try #require(bars(overlay).first)
        let ink = try thumb(bar)
        #expect(ink.opacity == 1)
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Panel",
            content: AnyView(Text("Content")), preferences: ChatDisplayPreferencesState(), language: nil))
        defer { panel.close() }
        #expect(ink.opacity == 0)
        #expect(overlay.hitTest(CGPoint(x: 255, y: 60)) == nil)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 30))
        overlay.refresh(always)
        #expect(ink.opacity == 0)
        let surface = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        let inner = fixture(CGSize(width: 260, height: 600), native: false)
        surface.addSubview(inner)
        NotificationCenter.default.post(name: NSView.didUpdateTrackingAreasNotification, object: inner)
        await settle()
        let innerOverlay = try #require(inner.subviews.compactMap { $0 as? WorkbenchScrollOverlay }.first)
        let innerBar = try #require(bars(innerOverlay).first)
        let innerInk = try thumb(innerBar)
        #expect(innerInk.opacity == 1)
        let menu = try #require(WorkbenchPopupOverlay.present(from: inner, contextID: "scroll", title: "Menu",
            items: [.init(id: "one", title: "One", action: {})],
            style: .init(owner: nil, palette: .defaultLight, strength: 0.55, drawsGlass: true,
                         legacyFill: nil, readability: .init()), validContext: { true }))
        #expect(innerInk.opacity == 0 && ink.opacity == 0)
        menu.cancel()
        #expect(innerInk.opacity == 1 && ink.opacity == 0)
        panel.close()
        #expect(ink.opacity == 1 && scroll.contentView.bounds.minY == 30)
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: window)
        #expect(ink.opacity == 0)
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
        #expect(ink.opacity == 1)
    }

    @Test func windowRegistrationCoalescesRootsAndFindsLateNestedContent() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        let scroll = fixture(CGSize(width: 500, height: 800))
        root.addSubview(scroll)
        let anchors = [ScrollOverlayRegistration(frame: .zero), ScrollOverlayRegistration(frame: .zero)]
        for anchor in anchors {
            anchor.style = always
            root.addSubview(anchor)
        }
        await settle()
        let installed = scroll.subviews.compactMap { $0 as? WorkbenchScrollOverlay }
        #expect(installed.count == 1)
        let overlay = try #require(installed.first)
        anchors[1].removeFromSuperview()
        #expect(overlay.superview === scroll)
        let nested = fixture(CGSize(width: 800, height: 120), native: false)
        scroll.documentView?.addSubview(nested)
        NotificationCenter.default.post(name: NSView.didUpdateTrackingAreasNotification, object: nested)
        await settle()
        #expect(nested.subviews.filter { $0 is WorkbenchScrollOverlay }.count == 1)
        scroll.scrollerStyle = .legacy
        anchors[0].style = automatic
        await settle()
        #expect(scroll.scrollerStyle == .overlay)
        #expect(overlay.superview === scroll)
        anchors[0].removeFromSuperview()
        #expect(overlay.superview == nil)
        #expect(nested.subviews.allSatisfy { !($0 is WorkbenchScrollOverlay) })
    }

    @Test func modifierReachesBothHostedAndNativeScrollers() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: VStack {
            WorkbenchScrollView { Color.clear.frame(height: 900) }
            ScrollView(.horizontal) { Color.clear.frame(width: 1000, height: 28) }
                .scrollIndicators(.hidden)
            NativeTextEditor(value: "", editEpoch: 0, isEditable: true,
                             onEdit: { _ in }, contentHeight: 32...100)
        }.frame(width: 420, height: 360).workbenchScrollOverlays())
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await settle()
        host.layoutSubtreeIfNeeded()
        await settle()
        var pending: [NSView] = [host]
        var panels: [WorkbenchScrollOverlay] = []
        while let view = pending.popLast() {
            if let panel = view as? WorkbenchScrollOverlay { panels.append(panel) }
            pending.append(contentsOf: view.subviews)
        }
        #expect(panels.contains { bars($0).contains { $0.frame.height > $0.frame.width } })
        #expect(panels.contains { bars($0).contains { $0.frame.width > $0.frame.height } })
        let editor = try #require(panels.first { ($0.superview as? NSScrollView)?.documentView is NSTextView })
        #expect(bars(editor).isEmpty)
    }

    private func settle() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
