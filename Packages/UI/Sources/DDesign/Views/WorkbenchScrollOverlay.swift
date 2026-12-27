import AppKit
import QuartzCore
import SwiftUI

public extension View {
    /// Mount inside the workbench theme at each independently hosted root.
    func workbenchScrollOverlays() -> some View {
        // SwiftUI can reserve a legacy gutter before AppKit switches the scroller
        // to overlay. Only suppress system indicators where D installs its own.
        scrollIndicators(.never)
            .background(ScrollOverlayAnchor().allowsHitTesting(false).accessibilityHidden(true))
    }
}

package struct WorkbenchScrollStyle: Equatable {
    package let ink: NSColor
    package let persistent: Bool
    package let reduceMotion: Bool

    // .legacy also means Automatic with some mice. Only the explicit choice is sticky.
    package static func isPersistent(_ preference: String?) -> Bool { preference == "Always" }
    package static func thickness(near: Bool) -> CGFloat { near ? 7 : 4 }
    package static func opacity(near: Bool) -> CGFloat { near ? 0.42 : 0.30 }
    package init(ink: NSColor, persistent: Bool, reduceMotion: Bool) {
        self.ink = ink
        self.persistent = persistent
        self.reduceMotion = reduceMotion
    }
}

private struct ScrollOverlayAnchor: NSViewRepresentable {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Read only. AppStorage observes changes even if the effective device style stays legacy.
    @AppStorage("AppleShowScrollBars", store: .standard) private var preference: String?

    func makeNSView(context: Context) -> ScrollOverlayRegistration {
        ScrollOverlayRegistration(frame: .zero)
    }

    func updateNSView(_ view: ScrollOverlayRegistration, context: Context) {
        let appearance = preferences.resolvedAppearance
        let palette = appearance.palette(for: preferences.preferredColorScheme ?? scheme)
        view.style = WorkbenchScrollStyle(ink: NSColor(palette.foregroundColor),
            persistent: WorkbenchScrollStyle.isPersistent(preference),
            reduceMotion: reduceMotion || appearance.motion == 0)
    }

    static func dismantleNSView(_ view: ScrollOverlayRegistration, coordinator: ()) { view.detach() }
}

@MainActor package final class ScrollOverlayRegistration: NSView {
    private static let windows = NSMapTable<NSWindow, ScrollOverlayWindow>.weakToWeakObjects()
    // Called synchronously by the panel and popup stacks, including keyboard presentation.
    package static func presentationChanged(on window: NSWindow) {
        windows.object(forKey: window)?.presentationChanged()
    }

    private var registration: ScrollOverlayWindow?
    package var style: WorkbenchScrollStyle? {
        didSet {
            guard oldValue != style else { return }
            if registration == nil { attach() } else { registration?.updateStyle() }
        }
    }

    package override func hitTest(_ point: NSPoint) -> NSView? { nil }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        attach()
    }

    private func attach() {
        guard let window, !(window is NSSavePanel), style != nil else { return }
        let owner = Self.windows.object(forKey: window) ?? ScrollOverlayWindow(window)
        Self.windows.setObject(owner, forKey: window)
        registration = owner
        owner.add(self)
    }

    package func detach() {
        guard let registration else { return }
        self.registration = nil
        registration.remove(self)
    }
}

/// Retained pages, children and popup panes share a single per-window observer.
@MainActor private final class ScrollOverlayWindow: NSObject {
    private weak var window: NSWindow?
    private struct WeakRoot { weak var view: ScrollOverlayRegistration? }
    private var roots: [WeakRoot] = []
    private let overlays = NSMapTable<NSScrollView, WorkbenchScrollOverlay>.weakToWeakObjects()
    private let pending = NSHashTable<NSScrollView>.weakObjects()
    private var style: WorkbenchScrollStyle?
    private var scheduled = false
    private var scan = false
    private var sheetPresented: Bool

    init(_ window: NSWindow) {
        self.window = window
        sheetPresented = window.attachedSheet != nil
        super.init()
        let center = NotificationCenter.default
        for name in [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
            center.addObserver(self, selector: #selector(sheetChanged(_:)), name: name, object: window)
        }
        // Filter by source type before any hierarchy work. No window update or pointer polling.
        for name in [NSView.didUpdateTrackingAreasNotification, NSView.frameDidChangeNotification,
                     NSScrollView.willStartLiveScrollNotification] {
            center.addObserver(self, selector: #selector(discover(_:)), name: name, object: nil)
        }
        for name in [NSScroller.preferredScrollerStyleDidChangeNotification,
                     NSApplication.didBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(preferenceChanged(_:)), name: name, object: nil)
        }
    }

    func add(_ view: ScrollOverlayRegistration) {
        roots.append(WeakRoot(view: view))
        updateStyle()
        scan = true
        schedule()
    }

    func remove(_ view: ScrollOverlayRegistration) {
        roots.removeAll { $0.view == nil || $0.view === view }
        guard roots.isEmpty else { updateStyle(); return }
        NotificationCenter.default.removeObserver(self)
        for case let overlay as WorkbenchScrollOverlay in overlays.objectEnumerator()?.allObjects ?? [] {
            overlay.detach()
        }
        overlays.removeAllObjects()
    }

    func updateStyle() {
        guard let current = roots.compactMap({ $0.view?.style }).first, current != style else { return }
        style = current
        reapply()
    }

    @objc private func preferenceChanged(_ note: Notification) { reapply() }

    @objc private func sheetChanged(_ note: Notification) {
        sheetPresented = note.name == NSWindow.willBeginSheetNotification
        presentationChanged()
    }

    func presentationChanged() {
        for case let overlay as WorkbenchScrollOverlay in overlays.objectEnumerator()?.allObjects ?? [] {
            overlay.setCovered(isCovered(overlay))
        }
    }

    private func isCovered(_ view: NSView) -> Bool {
        guard let window, view.window === window, !sheetPresented else { return true }
        if WorkbenchPopupOverlay.isPresented(on: window) {
            var ancestor = view.superview
            while let current = ancestor {
                if current is WorkbenchPopupOverlay { return false }
                ancestor = current.superview
            }
            return true
        }
        guard let panel = WorkbenchChildPanels.frontmostSurface(on: window) else { return false }
        return !view.isDescendant(of: panel)
    }

    private func reapply() {
        // Let AppKit finish applying the device's preferred style before repairing it.
        for case let scroll as NSScrollView in overlays.keyEnumerator() { pending.add(scroll) }
        schedule()
    }

    @objc private func discover(_ note: Notification) {
        let scroll: NSScrollView?
        switch note.object {
        case let view as NSScrollView: scroll = view
        case let clip as NSClipView: scroll = clip.superview as? NSScrollView
        case let bar as NSScroller where !(bar is ScrollOverlayBar): scroll = bar.superview as? NSScrollView
        case let view as NSView where note.name == NSView.didUpdateTrackingAreasNotification:
            scroll = (view.superview as? NSClipView)?.superview as? NSScrollView
        default: return
        }
        guard let scroll, scroll.window === window else { return }
        if let overlay = overlays.object(forKey: scroll), overlay.matches(scroll) { return }
        pending.add(scroll)
        schedule()
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.install() }
    }

    private func install() {
        scheduled = false
        guard let window, let style, !roots.isEmpty else { return }
        if scan, let root = window.contentView {
            scan = false
            var stack = [root]
            while let view = stack.popLast() {
                if view is WorkbenchScrollOverlay { continue }
                if let scroll = view as? NSScrollView { pending.add(scroll) }
                stack.append(contentsOf: view.subviews)
            }
        }
        let candidates = pending.allObjects
        pending.removeAllObjects()
        for scroll in candidates where scroll.window === window {
            if (scroll.documentView as? NSTextView)?.isFieldEditor == true { continue }
            if let existing = overlays.object(forKey: scroll), existing.superview === scroll {
                existing.setCovered(isCovered(scroll))
                existing.refresh(style)
            } else {
                let overlay = WorkbenchScrollOverlay(scroll, style: style)
                overlay.setCovered(isCovered(scroll))
                overlays.setObject(overlay, forKey: scroll)
            }
        }
    }
}

/// Clip coordinates include magnification. Clamp elastic overscroll for display only.
package struct WorkbenchScrollRange: Equatable {
    package let start: CGFloat
    package let extent: CGFloat
    package let viewport: CGFloat
    package let reversed: Bool
    package let fraction: CGFloat
    package var proportion: CGFloat { viewport / (viewport + extent) }

    package init?(start: CGFloat, length: CGFloat, viewport: CGFloat, origin: CGFloat, reversed: Bool = false) {
        let extent = length - viewport
        guard start.isFinite, length.isFinite, viewport.isFinite, origin.isFinite,
              extent > 0.5, viewport > 0 else { return nil }
        self.start = start
        self.extent = extent
        self.viewport = viewport
        self.reversed = reversed
        let position = min(1, max(0, (origin - start) / extent))
        fraction = reversed ? 1 - position : position
    }

    package func origin(for value: CGFloat) -> CGFloat {
        start + extent * min(1, max(0, reversed ? 1 - value : value))
    }
}

/// A sibling of the clip, never a document child. It follows the clip's frame,
/// leaving the document identity, responder chain and scroll ownership intact.
@MainActor package final class WorkbenchScrollOverlay: NSView {
    private weak var scroll: NSScrollView?
    private weak var clip: NSClipView?
    private weak var document: NSView?
    private var documentID: ObjectIdentifier?
    private let originalStyle: NSScroller.Style
    private weak var attachedWindow: NSWindow?
    private var addedClipLayer = false
    private let vertical = ScrollOverlayBar(vertical: true)
    private let horizontal = ScrollOverlayBar(vertical: false)
    private let edge = CAGradientLayer()
    private var style: WorkbenchScrollStyle
    private var updating = false
    private var lastOrigin: CGPoint?
    private var refreshPending = false
    private var edges: EdgeState?
    private struct EdgeState: Equatable {
        let top: Bool
        let bottom: Bool
        let depth: CGFloat
    }

    package override var isFlipped: Bool { true }

    package init(_ scroll: NSScrollView, style: WorkbenchScrollStyle) {
        self.scroll = scroll
        self.style = style
        originalStyle = scroll.scrollerStyle
        attachedWindow = scroll.window
        super.init(frame: scroll.contentView.frame)
        setAccessibilityElement(false)
        vertical.owner = scroll
        horizontal.owner = scroll
        addSubview(vertical)
        addSubview(horizontal)
        scroll.addSubview(self, positioned: .above, relativeTo: nil)
        refresh(style)
    }

    package required init?(coder: NSCoder) { return nil }

    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A scroll view may be prepared offscreen before joining its first window.
        if attachedWindow == nil, let window {
            attachedWindow = window
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.window === self.attachedWindow else { return }
                self.refresh(self.style)
            }
        } else if window !== attachedWindow {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window !== self.attachedWindow else { return }
                self.detach()
            }
        }
    }

    package func matches(_ scroll: NSScrollView) -> Bool {
        guard superview === scroll, clip === scroll.contentView,
              documentID == scroll.documentView.map(ObjectIdentifier.init) else { return false }
        if isHidden { return scroll.scrollerStyle != .overlay }
        return scroll.scrollerStyle == .overlay &&
            vertical.matches(scroll.verticalScroller) && horizontal.matches(scroll.horizontalScroller)
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self)
        clearEdge()
        if addedClipLayer, clip?.layer?.mask == nil { clip?.wantsLayer = false }
        addedClipLayer = false
    }

    package func refresh(_ style: WorkbenchScrollStyle) {
        guard let scroll, !updating else { return }
        self.style = style
        updating = true
        if scroll.scrollerStyle != .overlay { scroll.scrollerStyle = .overlay }
        if clip !== scroll.contentView || documentID != scroll.documentView.map(ObjectIdentifier.init) {
            stopObserving()
            let center = NotificationCenter.default
            clip = scroll.contentView
            document = scroll.documentView
            documentID = document.map(ObjectIdentifier.init)
            lastOrigin = nil
            // These flags are shared with other observers (including the
            // viewport). Removing our tokens must not silence later observers.
            if !scroll.contentView.postsBoundsChangedNotifications { scroll.contentView.postsBoundsChangedNotifications = true }
            center.addObserver(self, selector: #selector(changed(_:)), name: NSView.boundsDidChangeNotification,
                               object: scroll.contentView)
            let views: [NSView?] = [clip, document, scroll]
            for case let view? in views {
                if !view.postsFrameChangedNotifications {
                    view.postsFrameChangedNotifications = true
                }
                center.addObserver(self, selector: #selector(changed(_:)), name: NSView.frameDidChangeNotification,
                                   object: view)
            }
            if let editor = document as? NSTextView {
                center.addObserver(self, selector: #selector(changed(_:)), name: NSText.didChangeNotification, object: editor)
            }
        }
        // A legacy-only accessory may decline overlay. Never repeatedly re-tile it.
        let accepted = scroll.scrollerStyle == .overlay
        vertical.bind(accepted ? scroll.verticalScroller : nil)
        horizontal.bind(accepted ? scroll.horizontalScroller : nil)
        let hidden = !accepted
        if isHidden != hidden { isHidden = hidden }
        updating = false
        if accepted { render() } else { clearEdge() }
    }

    package func detach() {
        guard let scroll else { return }
        self.scroll = nil
        stopObserving()
        vertical.owner = nil
        horizontal.owner = nil
        vertical.bind(nil)
        horizontal.bind(nil)
        removeFromSuperview()
        if scroll.scrollerStyle == .overlay && originalStyle != .overlay { scroll.scrollerStyle = originalStyle }
    }

    package func setCovered(_ covered: Bool) {
        vertical.setCovered(covered)
        horizontal.setCovered(covered)
    }

    package func trackAreaChanged() {
        guard !updating, !isHidden else { return }
        render()
    }

    @objc private func changed(_ note: Notification) {
        guard !updating, let scroll, !isHidden else { return }
        if !matches(scroll) {
            // This callback can be inside tile(). Never change styles or install
            // replacement scrollers on the sender's layout stack.
            guard !refreshPending else { return }
            refreshPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll = self.scroll else { return }
                self.refreshPending = false
                if !self.matches(scroll) { self.refresh(self.style) }
            }
            return
        }
        render()
    }

    private func render() {
        guard let clip else { return }
        updating = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            updating = false
        }
        if frame != clip.frame { frame = clip.frame }
        let viewport = clip.bounds
        let rect = document?.frame ?? .zero
        let inset = clip.contentInsets
        let empty = document == nil || (document as? NSTextView)?.textStorage?.length == 0
        let y = empty ? nil : WorkbenchScrollRange(
            start: rect.minY - (clip.isFlipped ? inset.top : inset.bottom),
            length: rect.height + inset.top + inset.bottom, viewport: viewport.height,
            origin: viewport.minY, reversed: !clip.isFlipped)
        let x = empty ? nil : WorkbenchScrollRange(
            start: rect.minX - inset.left, length: rect.width + inset.left + inset.right,
            viewport: viewport.width, origin: viewport.minX)
        let moved = lastOrigin != nil && lastOrigin != viewport.origin
        lastOrigin = viewport.origin
        let width = ScrollOverlayBar.trackWidth
        // Only shorten the tracks. The full native clip still owns the range and camera.
        let area = scroll.flatMap { WorkbenchCanvasScrollGeometry.Marker.area(for: $0) } ?? bounds
        let intersection = bounds.intersection(area)
        let tracks = intersection.isEmpty ? CGRect.zero : intersection
        let right = CGRect(x: max(tracks.minX, tracks.maxX - width), y: tracks.minY,
                           width: min(width, tracks.width), height: max(0, tracks.height - (x == nil ? 0 : width)))
        let bottom = CGRect(x: tracks.minX, y: max(tracks.minY, tracks.maxY - width),
                            width: max(0, tracks.width - (y == nil ? 0 : width)), height: min(width, tracks.height))
        vertical.update(y, frame: right, style: style, moved: moved)
        horizontal.update(x, frame: bottom, style: style, moved: moved)
        fade(clip, range: y)
    }

    private func clearEdge() {
        if let layer = clip?.layer, layer.mask === edge { layer.mask = nil }
    }

    private func fade(_ clip: NSClipView, range: WorkbenchScrollRange?) {
        guard let range else { clearEdge(); return }
        if clip.layer == nil && !clip.wantsLayer {
            addedClipLayer = true
            clip.wantsLayer = true
        }
        // Leave other owners' masks intact. Mask only the viewport, never the thumb.
        guard let layer = clip.layer, layer.mask == nil || layer.mask === edge else { return }
        // A scrolling layer can have a nonzero bounds origin. Its mask must
        // stay in the viewport even while both endpoint colors are unchanged.
        if edge.frame != layer.bounds { edge.frame = layer.bounds }
        let state = EdgeState(top: range.fraction * range.extent > 0.5,
                              bottom: (1 - range.fraction) * range.extent > 0.5,
                              depth: min(0.25, 14 / max(1, clip.frame.height)))
        if state != edges {
            edges = state
            edge.locations = [0, NSNumber(value: Double(state.depth)), NSNumber(value: Double(1 - state.depth)), 1]
            let solid = NSColor.black.cgColor, clear = NSColor.clear.cgColor
            edge.colors = [state.top ? clear : solid, solid, solid, state.bottom ? clear : solid]
        }
        // AppKit can move the flip to an ancestor when the clip joins a window.
        // Read the effective orientation even when the colors haven't changed.
        let topY: CGFloat = layer.contentsAreFlipped() ? 0 : 1
        if edge.startPoint.y != topY || edge.endPoint.y != 1 - topY {
            edge.startPoint = CGPoint(x: 0.5, y: topY)
            edge.endPoint = CGPoint(x: 0.5, y: 1 - topY)
        }
        if layer.mask !== edge { layer.mask = edge }
    }
}

/// The scroll view keeps its own scrollers, including their targets, AX objects
/// and native tracking loops. This independent NSScroller supplies a track for
/// SwiftUI's indicator-less axes as well (code blocks, galleries and the graph).
@MainActor private final class ScrollOverlayBar: NSScroller {
    static let trackWidth: CGFloat = 14
    private let vertical: Bool
    private let hiddenInk = CALayer()
    private var addedNativeLayer = false
    private let thumb = CALayer()
    weak var owner: NSScrollView?
    private weak var native: NSScroller?
    private var range: WorkbenchScrollRange?
    private var style: WorkbenchScrollStyle?
    private var paintedExpanded: Bool?
    private var covered = false
    private var near = false
    private var dragging = false
    private var deadline: CFTimeInterval = 0
    private var waiting = false

    init(vertical: Bool) {
        self.vertical = vertical
        let size = vertical ? CGSize(width: Self.trackWidth, height: 100) : CGSize(width: 100, height: Self.trackWidth)
        super.init(frame: CGRect(origin: .zero, size: size))
        scrollerStyle = .legacy // Freestanding track metrics only. Never participates in tiling.
        target = self
        action = #selector(changePosition)
        wantsLayer = true
        thumb.name = "workbench-scroll-thumb"
        thumb.opacity = 0
        layer?.addSublayer(thumb)
        isHidden = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp,
            .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { return nil }
    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {} // Only the thumb layer paints.
    override var acceptsFirstResponder: Bool { false }

    func matches(_ scroller: NSScroller?) -> Bool {
        guard native === scroller else { return false }
        if let layer = scroller?.layer { return layer.mask != nil }
        return true
    }

    func bind(_ scroller: NSScroller?) {
        if native !== scroller {
            if let layer = native?.layer, layer.mask === hiddenInk { layer.mask = nil }
            if addedNativeLayer, native?.layer?.mask == nil { native?.wantsLayer = false }
            addedNativeLayer = false
            native = scroller
        }
        // Preserve the original AX scrollbar. The fallback is an AX scrollbar
        // only on an axis that has no attached system scroller.
        setAccessibilityElement(scroller == nil)
        guard let scroller else { return }
        if scroller.layer == nil && !scroller.wantsLayer {
            addedNativeLayer = true
            scroller.wantsLayer = true
        }
        if let layer = scroller.layer, layer.mask == nil {
            hiddenInk.frame = layer.bounds
            hiddenInk.backgroundColor = NSColor.clear.cgColor
            layer.mask = hiddenInk
        }
    }

    func setCovered(_ value: Bool) {
        guard covered != value else { return }
        covered = value
        near = false
        deadline = 0
        if covered { thumb.removeAnimation(forKey: "fade") }
        paint()
        setVisible(!covered && !isHidden && style?.persistent == true, animated: false)
    }

    func update(_ next: WorkbenchScrollRange?, frame: CGRect, style: WorkbenchScrollStyle, moved: Bool) {
        let styleChanged = self.style != style
        if styleChanged { paintedExpanded = nil }
        self.style = style
        range = next
        guard let next, !frame.isEmpty else {
            if !isHidden { isHidden = true }
            near = false
            deadline = 0
            setVisible(false, animated: false)
            return
        }
        if self.frame != frame {
            self.frame = frame
            // A sidebar can move the track away without a pointer event.
            if near, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                setNear(false)
            }
        }
        if isHidden { isHidden = false }
        if !isEnabled { isEnabled = true }
        if knobProportion != next.proportion { knobProportion = next.proportion }
        if doubleValue != Double(next.fraction) { doubleValue = Double(next.fraction) }
        paint()
        guard !covered else { return }
        if moved { reveal() }
        else if styleChanged || style.persistent { setVisible(style.persistent || near || dragging, animated: false) }
    }

    private func paint() {
        guard let style, let range else { return }
        let expanded = near || dragging
        let width = WorkbenchScrollStyle.thickness(near: expanded)
        let track = vertical ? bounds.height : bounds.width
        // Use the actual tracking knob's length (including AppKit's minimum).
        // Its position can still refer to the previous bounds during a scroll notification.
        let systemKnob = native?.rect(for: .knob) ?? .zero
        let knob = systemKnob.isEmpty ? self.rect(for: .knob) : systemKnob
        let length = min(track, knob.isEmpty ? max(width, track * range.proportion) :
                            (vertical ? knob.height : knob.width))
        let offset = (track - length) * range.fraction
        let rect = vertical
            ? CGRect(x: bounds.midX - width / 2, y: isFlipped ? offset : track - length - offset,
                     width: width, height: length)
            : CGRect(x: offset, y: bounds.midY - width / 2, width: length, height: width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if thumb.frame != rect { thumb.frame = rect }
        if paintedExpanded != expanded {
            paintedExpanded = expanded
            thumb.cornerRadius = width / 2
            thumb.backgroundColor = style.ink.withAlphaComponent(WorkbenchScrollStyle.opacity(near: expanded)).cgColor
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !covered, near || dragging || thumb.opacity > 0 else { return nil }
        return super.hitTest(point)
    }

    // Tracking areas also fire behind siblings. Start at the common presentation
    // root, then stop at the first scroll owner or intervening interactive view.
    private func ownsPointer(at location: NSPoint) -> Bool {
        guard !covered, !isHiddenOrHasHiddenAncestor, let owner else { return false }
        guard let window else { return true }
        guard let content = window.contentView, visibleRect.contains(convert(location, from: nil)) else { return false }
        let root = content.superview ?? content
        var hit = root.hitTest(root.superview?.convert(location, from: nil) ?? location)
        while let view = hit {
            if view === self || view === native || view === owner || view === owner.documentView { return true }
            if view is NSScrollView || view is NSControl || view is NSTextView ||
                view is any WorkbenchScrollEventBoundary { return false }
            hit = view.superview
        }
        return false
    }

    private func setNear(_ value: Bool) {
        guard near != value else { return }
        near = value
        paint()
        reveal()
        if near, native != nil { owner?.flashScrollers() }
    }

    override func mouseEntered(with event: NSEvent) {
        setNear(ownsPointer(at: event.locationInWindow))
    }

    override func mouseMoved(with event: NSEvent) {
        setNear(ownsPointer(at: event.locationInWindow))
    }

    override func mouseExited(with event: NSEvent) {
        setNear(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard !covered, let scroll = owner, range != nil else { return }
        dragging = true
        paint()
        reveal()
        defer {
            dragging = false
            near = ownsPointer(at: event.window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow)
            paint()
            reveal()
        }
        if let native, native.isEnabled, !native.isHidden, native.window === window,
           !native.rect(for: .knob).isEmpty,
           native.bounds.contains(native.convert(event.locationInWindow, from: nil)) {
            scroll.flashScrollers()
            native.mouseDown(with: event)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        owner?.scrollWheel(with: event)
    }

    @objc private func changePosition() {
        guard let range, let scroll = owner else { return }
        let overlap = vertical ? scroll.verticalPageScroll : scroll.horizontalPageScroll
        let page = max(1, range.viewport - overlap) / range.extent
        let value: CGFloat
        switch hitPart {
        case .decrementPage: value = range.fraction - page
        case .incrementPage: value = range.fraction + page
        default: value = CGFloat(doubleValue)
        }
        let clip = scroll.contentView
        var proposed = clip.bounds
        if vertical { proposed.origin.y = range.origin(for: value) }
        else { proposed.origin.x = range.origin(for: value) }
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func setVisible(_ visible: Bool, animated: Bool) {
        let opacity: Float = visible ? 1 : 0
        guard thumb.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumb.removeAnimation(forKey: "fade")
        thumb.opacity = opacity
        if animated && style?.reduceMotion == false {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 1
            animation.toValue = 0
            animation.duration = 0.2
            thumb.add(animation, forKey: "fade")
        }
        CATransaction.commit()
    }

    private func reveal() {
        guard !isHidden, !covered else { return }
        setVisible(true, animated: false)
        guard style?.persistent == false, !near, !dragging else { return }
        deadline = CACurrentMediaTime() + 1
        if !waiting { waitToFade() }
    }

    // At most one outstanding callback per active bar, even during a long fling.
    private func waitToFade() {
        waiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - CACurrentMediaTime())) { [weak self] in
            guard let self else { return }
            self.waiting = false
            guard !self.isHidden, !self.near, !self.dragging, self.style?.persistent == false else { return }
            if CACurrentMediaTime() < self.deadline { self.waitToFade() }
            else { self.setVisible(false, animated: true) }
        }
    }
}
