import AppKit
import DCore
import SwiftUI
import Observation

/// A presentation-only gate. Drafts and writes remain owned by the existing editor.
@MainActor @Observable package final class WorkbenchChildCloseGate {
    package var asksToClose = false {
        didSet {
            if oldValue != asksToClose { surface?.promptChanged() }
        }
    }
    fileprivate var showsBack = false
    @ObservationIgnored fileprivate weak var surface: WorkbenchChildOverlay?
    package var saving = false
    package var failure: String?
    package var failureKey: String?
    package var failureArguments: [String: String] = [:]
    package var allowsDiscard = true
    @ObservationIgnored package var dirty = false
    @ObservationIgnored package var busy = false
    @ObservationIgnored package var save: (() async throws -> Void)?
    @ObservationIgnored package var commit: () -> Void = {}
    @ObservationIgnored package var isCurrentSurface: () -> Bool = { true }
    private struct Protection {
        let dirty: Bool; let busy: Bool; let allowsDiscard: Bool
        let save: (() async throws -> Void)?
    }
    @ObservationIgnored private var protections: [UUID: Protection] = [:]
    @ObservationIgnored private var protectionOrder: [UUID] = []
    package func register(_ id: UUID, dirty: Bool, busy: Bool, allowsDiscard: Bool, save: (() async throws -> Void)?) {
        guard active else { return }
        if protections[id] == nil { protectionOrder.append(id) }
        protections[id] = .init(dirty: dirty, busy: busy, allowsDiscard: allowsDiscard, save: save)
        refreshProtections()
    }
    package func unregister(_ id: UUID) {
        protections.removeValue(forKey: id); protectionOrder.removeAll { $0 == id }
        if active { refreshProtections() }
    }
    private func refreshProtections() {
        let records = protectionOrder.compactMap { protections[$0] }, drafts = records.filter(\.dirty)
        let saves = drafts.compactMap(\.save)
        let combined: (() async throws -> Void)? = !drafts.isEmpty && saves.count == drafts.count
            ? { for save in saves { try await save() } } : nil
        update(dirty: !drafts.isEmpty, busy: records.contains(where: \.busy),
               allowsDiscard: drafts.allSatisfy(\.allowsDiscard), save: combined)
    }
    @ObservationIgnored package var afterClose: (() -> Void)?
    @ObservationIgnored private var closeWaiters: [CheckedContinuation<Bool, Never>] = []
    package var hasCloseWaiter: Bool { !closeWaiters.isEmpty }
    @ObservationIgnored private var pendingClose = false
    @ObservationIgnored private var active = true

    package func update(dirty: Bool, busy: Bool, allowsDiscard: Bool = true, save: (() async throws -> Void)?) {
        self.dirty = dirty; self.busy = busy; self.allowsDiscard = allowsDiscard; self.save = save
        if pendingClose && !busy && !saving {
            pendingClose = false
            Task { @MainActor [weak self] in self?.requestClose() }
        }
    }
    package func requestClose() {
        guard active, isCurrentSurface() else { return }
        guard !saving && !busy else { pendingClose = true; return }
        if asksToClose { keepEditing(); return }
        if dirty { asksToClose = true } else { commit() }
    }
    package func keepEditing() { guard !saving && !busy else { return }; asksToClose = false; pendingClose = false; afterClose = nil; resolveClose(false) }
    private func resolveClose(_ value: Bool) { let pending = closeWaiters; closeWaiters = []; for waiter in pending { waiter.resume(returning: value) } }
    package func waitForClose() async -> Bool {
        guard active else { return false }
        return await withCheckedContinuation { continuation in
            let first = closeWaiters.isEmpty
            closeWaiters.append(continuation)
            afterClose = nil // Termination takes priority over a pending navigation.
            if first && !asksToClose { requestClose() }
        }
    }
    package func detach() { active = false; pendingClose = false; commit = {}; save = nil; protections = [:]; protectionOrder = []; isCurrentSurface = { false } }
    package func finishClose() -> (() -> Void)? {
        let navigation = afterClose; afterClose = nil
        resolveClose(true); invalidate(); return navigation
    }
    package func invalidate() { active = false; pendingClose = false; commit = {}; save = nil; afterClose = nil; protections = [:]; protectionOrder = []; isCurrentSurface = { false }; resolveClose(false) }
    package func discard() { guard active && isCurrentSurface() && allowsDiscard && !saving && !busy else { return }; asksToClose = false; commit() }
    package func saveAndClose() {
        guard active, isCurrentSurface(), !saving, !busy, let save else { return }
        saving = true; failure = nil; failureKey = nil; failureArguments = [:]
        Task { @MainActor in
            do { try await save(); guard active else { return }; saving = false; asksToClose = false; pendingClose = false; commit() }
            catch {
                guard active else { return }
                saving = false
                pendingClose = false
                failure = error.localizedDescription
                let issue = (error as? any DIssuePresenting)?.presentation ?? (error as? DIssue)
                failureKey = issue?.code ?? "workflow.status.pendingSave"
                failureArguments = issue?.arguments ?? [:]
            }
        }
    }
    package init() {}
}

private struct ChildCloseKey: EnvironmentKey { static let defaultValue: WorkbenchChildCloseGate? = nil }
extension EnvironmentValues {
    package var workbenchChildClose: WorkbenchChildCloseGate? {
        get { self[ChildCloseKey.self] }
        set { self[ChildCloseKey.self] = newValue }
    }
}

/// Native sheets outside D's own presentation continue to use SwiftUI's dismiss.
@propertyWrapper package struct WorkbenchDismiss: DynamicProperty {
    package init() {}
    @Environment(\.dismiss) private var native
    @Environment(\.workbenchChildClose) private var panel
    package var wrappedValue: @MainActor () -> Void { { if let panel { panel.requestClose() } else { native() } } }
    package var projectedValue: @MainActor () -> Void { { if let panel { panel.commit() } else { native() } } }
}

/// The actual settings view declares its layout even when the startup-recovery
/// entry wraps it in a stack with an error notice. Nested sheets have their own host.
package struct WorkbenchSettingsSheetPreference: PreferenceKey {
    package static let defaultValue = false
    package static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension EnvironmentValues {
    @Entry package var workbenchContentClosesSheet = true
}

// A stable AppKit sibling of the workbench, installed through SwiftUI. Neither
// the system frame nor NSHostingController.view permits adding our own subviews.
private struct WorkbenchPanelLayer: NSViewRepresentable {
    @MainActor final class Surface: NSView {
        override func viewWillMove(toWindow next: NSWindow?) {
            if let window, window !== next, WorkbenchChildPanels.layers.object(forKey: window) === self {
                WorkbenchChildPanels.layers.removeObject(forKey: window)
            }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { WorkbenchChildPanels.layers.setObject(self, forKey: window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }
    }

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }
    func updateNSView(_ view: Surface, context: Context) {}
}

public extension View {
    func workbenchPanelLayer() -> some View {
        overlay { WorkbenchPanelLayer().ignoresSafeArea() }
    }
}

/// Only mounted panels are registered. No global click monitor or background poll.
@MainActor public enum WorkbenchChildPanels {
    // Menu availability observes the same mounted surfaces used for admission.
    // A closed panel must invalidate that projection even when native focus
    // returns to the same hosting view and causes no other SwiftUI update.
    @MainActor @Observable fileprivate final class Registry {
        var mounted: [WeakPanel] = []
    }
    private static let registry = Registry()
    private static let owners = NSHashTable<NSWindow>.weakObjects()
    fileprivate static let layers = NSMapTable<NSWindow, NSView>.weakToWeakObjects()

    package static func panelContainer(on window: NSWindow) -> NSView? {
        if let layer = layers.object(forKey: window), layer.window === window { return layer }
        // Standalone AppKit hosts supply their own content view. Never attach
        // directly to the SwiftUI root of a registered workbench window.
        return isOwner(window) ? nil : window.contentView
    }
    private static var escapeMonitor: Any?
    public static func registerOwner(_ window: NSWindow) { owners.add(window) }
    package static func isOwner(_ window: NSWindow) -> Bool { owners.contains(window) }
    fileprivate final class WeakPanel {
        weak var view: WorkbenchChildOverlay?
        init(_ view: WorkbenchChildOverlay) { self.view = view }
    }
    fileprivate static func add(_ view: WorkbenchChildOverlay) {
        registry.mounted.removeAll { $0.view == nil }; registry.mounted.append(WeakPanel(view))
        revealTop(on: view.window)
        if escapeMonitor == nil {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window === NSApp.keyWindow, RunLoop.current.currentMode != .eventTracking,
                      let gate = orphanedEscapeTarget(event, on: event.window) else { return event }
                gate.requestClose(); return nil
            }
        }
    }
    fileprivate static func remove(_ view: WorkbenchChildOverlay) {
        registry.mounted.removeAll { $0.view == nil || $0.view === view }
        revealTop(on: view.window)
        if registry.mounted.isEmpty, let escapeMonitor { NSEvent.removeMonitor(escapeMonitor); self.escapeMonitor = nil }
    }
    /// Keep the complete parent host mounted (including native editors, undo,
    /// pending draft protections and scroll positions). Only an anchored popup
    /// needs its source page visible. The top barrier owns all commands.
    private static func revealTop(on window: NSWindow?) {
        guard let window else { return }
        let stack = registry.mounted.compactMap(\.view).filter { $0.window === window }
        var visible = true
        for (index, page) in stack.enumerated().reversed() {
            page.gate.showsBack = index > 0
            page.isHidden = !visible
            if page.size != .popover { visible = false }
        }
        ScrollOverlayRegistration.presentationChanged(on: window)
        WorkbenchKeyboardFocus.presentationChanged(on: window)
    }
    /// A removed/folded editor can leave the window/root as responder. Only that
    /// orphaned path needs a fallback; live child controls, menus and composition
    /// keep their own cancellation, with no focus repair or event replay.
    package static func orphanedEscapeTarget(_ event: NSEvent, on window: NSWindow?) -> WorkbenchChildCloseGate? {
        guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let window, event.window === window, window.attachedSheet == nil,
              NSApp.modalWindow == nil, !(NSApp.keyWindow is NSSavePanel), !WorkbenchPopupOverlay.isPresented(on: window), let panel = top(on: window) else { return nil }
        let responder = window.firstResponder
        if let client = responder as? NSTextInputClient, client.hasMarkedText() { return nil }
        if let view = responder as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor {
            if view.isDescendant(of: panel.host) || responder is NSTextInputClient { return nil }
        }
        return panel.gate
    }
    fileprivate static func top(on window: NSWindow?) -> WorkbenchChildOverlay? {
        guard let window else { return nil }
        return registry.mounted.reversed().compactMap(\.view).first { $0.window === window && !$0.isHidden }
    }
    /// Release only the source library surface after a local asset drag leaves it.
    /// Other sheets and dirty/busy editors consume the gesture as before.
    package static func libraryDragExit(from marker: NSView) -> (@MainActor (NSPoint) -> Bool)? {
        guard let window = marker.window, let origin = top(on: window),
              marker.isDescendant(of: origin.host) else { return nil }
        var closing = false
        return { [weak origin, weak window] screen in
            guard let window, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
                  !WorkbenchPopupOverlay.isPresented(on: window) else { return false }
            guard let presented = top(on: window) else { return closing }
            guard let origin, presented === origin, origin.gate.isCurrentSurface(),
                  !origin.gate.asksToClose, !origin.gate.dirty, !origin.gate.busy, !origin.gate.saving,
                  !origin.gate.hasCloseWaiter, origin.gate.afterClose == nil else { return false }
            let point = window.convertPoint(fromScreen: screen)
            guard let content = window.contentView,
                  content.bounds.contains(content.convert(point, from: nil)),
                  !origin.host.bounds.contains(origin.host.convert(point, from: nil)) else { return false }
            if !closing {
                closing = true
                origin.gate.requestClose()
            }
            return true
        }
    }

    public static func isPresented(on window: NSWindow?) -> Bool { top(on: window) != nil }
    /// System navigation is explicit. Close all layers in order, and execute only
    /// after their own draft gates have accepted. Cancelling a gate cancels intent.
    public static func navigate(on window: NSWindow?, perform: @escaping @MainActor () -> Void) {
        guard let window else { perform(); return }
        guard window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        guard let panel = top(on: window) else { perform(); return }
        guard !panel.gate.hasCloseWaiter else { return }
        panel.gate.afterClose = { [weak window] in
            guard let window, window.isKeyWindow else { return }
            navigate(on: window, perform: perform)
        }
        panel.gate.requestClose()
    }

    public static func prepareForClosing(on window: NSWindow?) async -> Bool {
        guard let window else { return true }
        guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        guard let panel = top(on: window) else { return true }
        let approved = await panel.gate.waitForClose()
        guard approved else { return false }
        return await prepareForClosing(on: window)
    }
    package static func restoreFocus(_ responder: NSResponder?, editorDelegate: AnyObject?, on owner: NSWindow?) {
        guard let owner, owner.isKeyWindow, let view = responder as? NSView, view.window === owner,
              !view.isHiddenOrHasHiddenAncestor, (view as? NSControl)?.isEnabled != false, permitsCommands(from: view, on: owner) else { return }
        if let editor = view as? NSTextView, editor.isFieldEditor {
            guard editor.delegate === editorDelegate, let target = editor.delegate as? NSView, target.window === owner,
                  (target as? NSControl)?.isEnabled != false, !target.isHiddenOrHasHiddenAncestor, permitsCommands(from: target, on: owner) else { return }
            owner.makeFirstResponder(target)
        } else { owner.makeFirstResponder(view) }
    }
    package static func frontmostSurface(on window: NSWindow?) -> NSView? { top(on: window) }
    package static func permitsCommands(from view: NSView?, on window: NSWindow?) -> Bool {
        guard let panel = top(on: window) else { return true }
        return view?.isDescendant(of: panel.host) == true && !panel.gate.asksToClose
    }

    @discardableResult public static func requestClose(on window: NSWindow?) -> Bool {
        guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil, !(NSApp.keyWindow is NSSavePanel), let top = top(on: window) else { return false }
        top.gate.requestClose(); return true
    }
}

/// Owns the initial responder before any field is clicked. NSTextView keeps
/// composition handling when it is the responder; this host only handles its own Escape.
@MainActor package final class WorkbenchChildHostingView: NSHostingView<AnyView> {
    package let closeGate: WorkbenchChildCloseGate
    package init(rootView: AnyView, gate: WorkbenchChildCloseGate) {
        closeGate = gate
        super.init(rootView: rootView)
    }
    package required init(rootView: AnyView) { fatalError("Use init(rootView:gate:)") }
    @MainActor package required dynamic init?(coder: NSCoder) { fatalError("init(coder:)") }
    package weak var fileDropTarget: WorkbenchChildFileDrop.Anchor?
    private func fileDrop(_ sender: NSDraggingInfo) -> (WorkbenchChildFileDrop.Anchor, [URL])? {
        guard let window, sender.draggingDestinationWindow === window,
              WorkbenchChildPanels.top(on: window)?.host === self,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !closeGate.saving, !closeGate.asksToClose,
              !WorkbenchPopupOverlay.isPresented(on: window),
              let target = fileDropTarget, target.window === window,
              target.isDescendant(of: self), !target.isHiddenOrHasHiddenAncestor,
              target.bounds.contains(target.convert(sender.draggingLocation, from: nil)),
              sender.draggingSourceOperationMask.contains(.copy), target.enabled else { return nil }
        // Internal references must never reach AppKit's URL/file-promise reader.
        guard !WorkbenchPasteboard.isInternal(sender.draggingPasteboard) else { return nil }
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard urls.count == 1, let file = (urls[0] as NSURL).filePathURL else { return nil }
        return (target, [file])
    }
    package override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDropTarget == nil ? super.draggingEntered(sender) : (fileDrop(sender) == nil ? [] : .copy)
    }
    package override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDropTarget == nil ? super.draggingUpdated(sender) : (fileDrop(sender) == nil ? [] : .copy)
    }
    package override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        fileDropTarget == nil ? super.prepareForDragOperation(sender) : fileDrop(sender) != nil
    }
    package override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard fileDropTarget != nil else { return super.performDragOperation(sender) }
        guard let (target, urls) = fileDrop(sender) else { return false }
        return target.receive(urls)
    }
    package override var acceptsFirstResponder: Bool { true }
    package override func cancelOperation(_ sender: Any?) {
        guard let window, WorkbenchChildPanels.top(on: window)?.host === self,
              window.attachedSheet == nil, NSApp.modalWindow == nil, !(NSApp.keyWindow is NSSavePanel),
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        closeGate.requestClose()
    }
    package override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            cancelOperation(nil)
        } else { super.keyDown(with: event) }
    }
}

/// Opt-in native file destination for a child form. The anchor never intercepts
/// clicks; the mounted host owns AppKit drag delivery and rechecks the live region.
package struct WorkbenchChildFileDrop: NSViewRepresentable {
    package var enabled: Bool
    package var receive: ([URL]) -> Bool
    @MainActor package final class Anchor: NSView {
        package var enabled = false
        package var receive: ([URL]) -> Bool = { _ in false }
        private weak var owner: WorkbenchChildHostingView?
        private var priorTypes: [NSPasteboard.PasteboardType] = []
        package override func hitTest(_ point: NSPoint) -> NSView? { nil }
        package override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        package func attach() {
            var parent = superview
            while let view = parent, !(view is WorkbenchChildHostingView) { parent = view.superview }
            let host = parent as? WorkbenchChildHostingView
            guard host !== owner else { return }
            detach()
            guard let host, window != nil else { return }
            owner = host; priorTypes = host.registeredDraggedTypes
            host.fileDropTarget = self; host.registerForDraggedTypes([.fileURL])
        }
        package func detach() {
            if let owner, owner.fileDropTarget === self {
                owner.fileDropTarget = nil; owner.unregisterDraggedTypes()
                if !priorTypes.isEmpty { owner.registerForDraggedTypes(priorTypes) }
            }
            owner = nil; priorTypes = []
        }
    }
    package func makeNSView(context: Context) -> Anchor { Anchor() }
    package func updateNSView(_ view: Anchor, context: Context) {
        view.enabled = enabled; view.receive = receive; view.attach()
    }
    package static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach(); view.receive = { _ in false } }
    package init(enabled: Bool, receive: @escaping ([URL]) -> Bool) {
        self.enabled = enabled
        self.receive = receive
    }
}

/// Mirrors the title button's actual frame without becoming an event target.
package struct WorkbenchPanelTitleControl: NSViewRepresentable {
    package var titleRegion = false
    package final class Anchor: NSView {
        package var titleRegion = false
        package override func hitTest(_ point: NSPoint) -> NSView? { nil }
        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let panel = view as? WorkbenchChildOverlay {
                    if titleRegion { panel.heading = self } else { panel.controls.add(self) }
                    return
                }
                ancestor = view.superview
            }
        }
    }
    package func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.titleRegion = titleRegion
        return anchor
    }
    package func updateNSView(_ view: Anchor, context: Context) {}
    package init(titleRegion: Bool = false) {
        self.titleRegion = titleRegion
    }
}

/// B is a native hit-test barrier. AppKit keeps the entire mouse gesture here,
/// including a drag out of the parent. C never reaches this view.
@MainActor fileprivate final class WorkbenchChildOverlay: NSView {
    let gate: WorkbenchChildCloseGate
    let host: WorkbenchChildHostingView
    var size: WorkbenchChildPanelSize {
        didSet { if oldValue != size { measurement = nil; needsLayout = true } }
    }
    weak var anchor: NSView?
    private var openingPoint: CGPoint?
    private var measurement: ChildMeasurement?
    private var promptMeasurement: ChildMeasurement?
    private var lastBounds: CGRect?
    private var lastSize: WorkbenchChildPanelSize?
    private var lastFrame: CGRect?
    fileprivate func promptChanged() {
        promptMeasurement = nil
        lastFrame = nil
        needsLayout = true
    }
    fileprivate func fit(_ value: ChildMeasurement, prompt: Bool) {
        guard prompt == gate.asksToClose else { return }
        let previous = prompt ? promptMeasurement : measurement
        guard previous != value else { return }
        if previous == nil || previous?.content.height == 0 { lastFrame = nil }
        if prompt { promptMeasurement = value } else { measurement = value }
        needsLayout = true
    }
    private static var positions: [String: CGPoint] = [:]
    weak var heading: NSView?
    let controls = NSHashTable<NSView>.weakObjects()
    var positionID = "viewer" { didSet { if oldValue != positionID { drag = nil; needsLayout = true } } }
    private var positionKey: String { contentIsSettings || size == .settings ? "settings" : positionID }
    private var drag: (point: CGPoint, origin: CGPoint)?
    var contentIsSettings = false { didSet { if oldValue != contentIsSettings { needsLayout = true } } }
    weak var previousResponder: NSResponder?
    weak var previousEditorDelegate: AnyObject?
    func captureFocus(_ window: NSWindow) {
        if size == .popover, let event = NSApp.currentEvent, event.window === window,
           [.leftMouseUp, .leftMouseDown, .rightMouseUp, .rightMouseDown].contains(event.type) {
            openingPoint = event.locationInWindow
        }
        previousResponder = window.firstResponder
        previousEditorDelegate = (window.firstResponder as? NSTextView)?.delegate
    }
    override var isFlipped: Bool { true }
    init(content: AnyView, gate: WorkbenchChildCloseGate, size: WorkbenchChildPanelSize) {
        self.gate = gate; self.size = size; host = WorkbenchChildHostingView(rootView: content, gate: gate)
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]; host.sizingOptions = []
        addSubview(host)
        gate.surface = self
        gate.isCurrentSurface = { [weak self] in
            guard let self, let window = self.window else { return false }
            return WorkbenchChildPanels.top(on: window) === self && window.attachedSheet == nil && NSApp.modalWindow == nil
        }
        setAccessibilityIdentifier("workbench-child-backdrop")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
    override func layout() {
        super.layout()
        let category: WorkbenchChildPanelSize = gate.asksToClose ? .ask : (contentIsSettings ? .settings : size)
        let current = gate.asksToClose ? promptMeasurement : measurement
        let metrics = current?.category == category ? current : nil
        var resolved = category.resolve(in: bounds.size, content: metrics?.content ?? .zero,
                                        fontSize: metrics?.fontSize ?? WorkbenchDesign.Font.body,
                                        mediaAspectRatio: metrics?.aspect)
        if category == .media {
            // Extreme portrait and panoramic images still need a reachable
            // title bar. Leave the picture's aspect-fit scaling to the viewer.
            let line = metrics?.fontSize ?? WorkbenchDesign.Font.body
            let inset = WorkbenchDesign.Sheet.contentInset
            resolved.width = min(bounds.width - 48, bounds.width * 0.86, max(resolved.width, 8 * line + 2 * inset))
            resolved.height = min(bounds.height - 48, bounds.height * 0.86, max(resolved.height, 6 * line + 2 * inset))
        }
        let samePage = lastBounds == bounds && lastSize == category
        let frame: CGRect
        if category == .popover, let window, let anchor, anchor.window === window {
            let area = convert(window.contentLayoutRect, from: nil).intersection(bounds)
            guard area.width > 0, area.height > 0 else { return }
            let inset = min(WorkbenchDesign.Space.edge, min(area.width, area.height) / 4)
            let available = area.insetBy(dx: inset, dy: inset)
            var trigger = convert(anchor.bounds, from: anchor)
            // Some legacy modifiers are on the whole browser/canvas. Prefer
            // the opening click there, while button anchors follow live layout.
            if trigger.height > available.height / 2 || trigger.width > available.width / 2 {
                let click = openingPoint.map { convert($0, from: nil) }
                let point = click.flatMap { trigger.contains($0) ? $0 : nil } ?? CGPoint(x: trigger.midX, y: trigger.minY)
                let radius = WorkbenchDesign.Height.control / 2
                trigger = CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius)
            }
            frame = WorkbenchChildPanelSize.popoverFrame(size: resolved, anchor: trigger, area: available)
        } else {
            let remembered = gate.asksToClose ? nil : Self.positions[positionKey]
            frame = WorkbenchChildPanelSize.frame(in: bounds, size: resolved,
                top: samePage ? lastFrame?.minY : nil, dragged: remembered)
            if remembered != nil && bounds.width >= 16 && bounds.height >= 16 {
                Self.positions[positionKey] = frame.origin
            }
        }
        guard frame != lastFrame || !samePage else { return }
        let animate = samePage && lastFrame != nil && lastFrame?.size.width == frame.width
            && category != .popover && metrics?.animates == true && !inLiveResize && !isHidden
        lastBounds = bounds
        lastSize = category
        lastFrame = frame
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = WorkbenchDesign.Motion.contentFadeOut
                self.host.animator().frame = frame
            }
        } else {
            host.frame = frame
        }
    }
    private func clamped(_ point: CGPoint, size: CGSize) -> CGPoint {
        WorkbenchChildPanelSize.frame(in: bounds, size: size, dragged: point).origin
    }
    private var canMovePanel: Bool {
        guard size != .popover, let window else { return false }
        return gate.isCurrentSurface() && !gate.asksToClose && !gate.saving && !WorkbenchPopupOverlay.isPresented(on: window)
    }
    // The hosting view can extend beneath the native title bar. SwiftUI places
    // its header below that inset, so use the visible origin for both the hit
    // band and the first drag delta.
    private var visibleOrigin: CGPoint {
        CGPoint(x: host.frame.minX, y: host.frame.minY + host.safeAreaInsets.top)
    }
    private func onTitle(_ point: CGPoint) -> Bool {
        let top = visibleOrigin.y
        guard host.frame.contains(point), point.y >= top else { return false }
        let live = controls.allObjects.filter { $0.window === window && $0.isDescendant(of: host) && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }
        if let heading, heading.window === window, !heading.bounds.isEmpty {
            let titleBounds = convert(heading.bounds, from: heading)
            guard point.y < titleBounds.maxY else { return false }
            // Settings shares the title row with its first navigation item.
            // Only the content column's actual heading can start a drag.
            if contentIsSettings || size == .settings {
                guard titleBounds.contains(point) else { return false }
            }
        } else {
            // Until Settings has measured its heading, keep its navigation clickable.
            guard !contentIsSettings, size != .settings else { return false }
            // Some panels register only title controls, without a heading.
            let bottom = live.map { convert($0.bounds, from: $0).maxY }.max()
            guard let bottom, point.y < max(top + WorkbenchDesign.Height.sheetRow, bottom) else { return false }
        }
        return !live.contains { $0.bounds.contains($0.convert(point, from: self)) }
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard hit === self || hit === host || hit.isDescendant(of: host), canMovePanel,
              onTitle(convert(point, from: superview)) else { return hit }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        drag = nil
        guard let window, event.window === window,
              window.attachedSheet == nil, NSApp.modalWindow == nil, !(NSApp.keyWindow is NSSavePanel),
              WorkbenchChildPanels.top(on: window) === self,
              !WorkbenchPopupOverlay.isPresented(on: window) else { return }
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseDown, canMovePanel, onTitle(point) {
            if event.clickCount == 2 {
                Self.positions.removeValue(forKey: positionKey)
                lastFrame = nil
                needsLayout = true
                layoutSubtreeIfNeeded()
            } else { drag = (point, visibleOrigin) }
            return
        }
        // SwiftUI's noninteractive title/padding can hit this barrier directly,
        // or an inner NSView can forward an unhandled mouseDown here. Neither is
        // an outside click. Use the current hosting surface, not the child hit,
        // and include its corner/padding bounds (but not its external shadow).
        guard bounds.contains(convert(event.locationInWindow, from: nil)),
              !host.bounds.contains(host.convert(event.locationInWindow, from: nil)) else { return }
        gate.requestClose()
    }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) {
        guard let start = drag, event.window === window, canMovePanel else { drag = nil; return }
        let point = convert(event.locationInWindow, from: nil)
        let origin = clamped(CGPoint(x: start.origin.x + point.x - start.point.x,
                                     y: start.origin.y + point.y - start.point.y), size: host.frame.size)
        Self.positions[positionKey] = origin
        host.setFrameOrigin(origin)
        lastFrame = host.frame
    }
    override func mouseUp(with event: NSEvent) { drag = nil }
    override func scrollWheel(with event: NSEvent) {}
}

/// Imperative viewer sessions use the same owned surface and event barrier.
/// Their exact Store/value identity remains in WorkflowViewerSession.
@MainActor package final class WorkbenchChildPanelHandle {
    private let overlay: WorkbenchChildOverlay
    private let content: AnyView
    private var title: String
    private let visualContext: WorkbenchVisualContext
    private var observer: NSObjectProtocol?
    package var didClose: (() -> Void)?
    package var isVisible: Bool { overlay.superview != nil }
    package init?(owner: NSWindow, title: String, content: AnyView, preferences: ChatDisplayPreferencesState, language: UILanguageStore?, size: WorkbenchChildPanelSize = .media) {
        guard let root = WorkbenchChildPanels.panelContainer(on: owner) else { return nil }
        self.content = content; self.title = title
        let visual = WorkbenchVisualContext.child(in: owner, fallbackState: preferences, fallbackLanguage: language)
        visualContext = visual
        let gate = WorkbenchChildCloseGate()
        overlay = WorkbenchChildOverlay(content: AnyView(WorkbenchChildSurface(content: content, gate: gate, title: title, size: size).modifier(WorkbenchVisualBridge(context: visual))), gate: gate, size: size)
        overlay.positionID = size.isAlert ? "alert" : "viewer"
        gate.commit = { [weak self] in self?.close() }
        WorkbenchPopupOverlay.dismissForNewPanel(on: owner)
        overlay.captureFocus(owner)
        overlay.frame = root.bounds
        root.addSubview(overlay, positioned: .above, relativeTo: nil)
        WorkbenchChildPanels.add(overlay); overlay.needsLayout = true
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: owner, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
        DispatchQueue.main.async { [weak self, weak owner] in
            guard let self, let owner, owner.isKeyWindow, WorkbenchChildPanels.top(on: owner) === self.overlay else { return }
            owner.makeFirstResponder(self.overlay.host)
        }
    }
    package func setTitle(_ title: String) {
        self.title = title
        overlay.host.rootView = AnyView(WorkbenchChildSurface(content: content, gate: overlay.gate, title: title, size: overlay.size).modifier(WorkbenchVisualBridge(context: visualContext)))
    }
    package func orderFront() {
        guard let parent = overlay.superview else { return }
        parent.addSubview(overlay, positioned: .above, relativeTo: nil)
        WorkbenchChildPanels.remove(overlay); WorkbenchChildPanels.add(overlay)
    }
    package func close() {
        guard isVisible else { return }
        let owner = overlay.window, responder = overlay.previousResponder, delegate = overlay.previousEditorDelegate
        overlay.gate.detach()
        WorkbenchChildPanels.remove(overlay); overlay.removeFromSuperview()
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        didClose?()
        let gate = overlay.gate
        DispatchQueue.main.async {
            let navigation = gate.finishClose()
            if let navigation { navigation(); return }
            WorkbenchChildPanels.restoreFocus(responder, editorDelegate: delegate, on: owner)
        }
    }
}

private extension EnvironmentValues {
    @Entry var workbenchChoicePrimary: Bool? = nil
}

private enum ChildActionRank: LayoutValueKey {
    static let defaultValue = 1
}

/// A pair shares a baseline and equal hit areas. If the titles cannot fit,
/// switch to the same full-width stack used for three choices.
private struct ChildActionLayout: Layout {
    let form: Bool
    private let gap = WorkbenchDesign.Space.gap

    private func slots(_ views: Subviews, width: CGFloat?) -> (width: CGFloat, height: CGFloat, stacked: Bool) {
        let ideal = views.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let size: WorkbenchChildPanelSize = form ? .form : .ask
        let slot = size.actionSlots(count: views.count, widest: ideal, available: width)
        let height = views.map { $0.sizeThatFits(.init(width: slot.width, height: nil)).height }.max() ?? 0
        return (slot.width, height, slot.stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let slot = slots(subviews, width: proposal.width)
        let count = CGFloat(subviews.count)
        let natural = slot.stacked ? slot.width : (slot.width + gap) * count - gap
        return .init(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? natural,
                     height: slot.stacked ? (slot.height + gap) * count - gap : slot.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let slot = slots(subviews, width: bounds.width)
        let order = subviews.indices.sorted {
            subviews[$0][ChildActionRank.self] < subviews[$1][ChildActionRank.self]
        }
        for (index, id) in order.enumerated() {
            let x = bounds.maxX - slot.width - (slot.stacked ? 0 : CGFloat(index) * (slot.width + gap))
            let y = bounds.minY + (slot.stacked ? CGFloat(index) * (slot.height + gap) : 0)
            subviews[id].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                               proposal: .init(width: slot.width, height: slot.height))
        }
    }
}

/// Keep the original Button action and role. Only the primary, nondestructive
/// choice gets Return, even if the supplied button had a default shortcut.
private struct ChildChoiceStyle: PrimitiveButtonStyle {
    @Environment(\.workbenchChoicePrimary) private var primary
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.workbenchChildClose) private var gate
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let cancel = configuration.role == .cancel || shortcut == .cancelAction
        let destructive = configuration.role == .destructive
        let prominent = !cancel && !destructive && (primary ?? true)
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let ink = prominent ? palette.canvasColor : (destructive ? Color.red : palette.foregroundColor)
        let fill = prominent ? palette.accentColor : palette.ink(WorkbenchDesign.Ink.sheetButton)
        let activation: KeyboardShortcut? = cancel ? .cancelAction : (prominent ? .defaultAction : nil)
        Button(role: configuration.role, action: {
            guard gate?.isCurrentSurface() != false else { return }
            configuration.trigger()
        }) {
            configuration.label
                .fontWeight(prominent ? .semibold : .regular)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, WorkbenchDesign.Space.contentInset)
                .padding(.vertical, WorkbenchDesign.Space.compactInset)
                .frame(maxWidth: .infinity, minHeight: max(WorkbenchDesign.Height.composerControl,
                                                           CGFloat(preferences.textPointSize) * 1.7),
                       maxHeight: .infinity)
                .foregroundStyle(ink)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(ChildChoiceFeedback())
        .keyboardShortcut(activation)
        .layoutValue(key: ChildActionRank.self, value: cancel ? 2 : prominent ? 0 : 1)
    }
}

private struct ChildChoiceFeedback: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(WorkbenchButtonFeedback(shape: Capsule(), isPressed: configuration.isPressed))
            .opacity(enabled ? 1 : WorkbenchDesign.Ink.disabled)
    }
}

/// For pages with a footer. The title stays with the host. The document is
/// measured inside its single scroll view and only the document can shrink.
package struct WorkbenchChildSections<BodyContent: View, Actions: View>: View {
    package var size: WorkbenchChildPanelSize = .form
    @ViewBuilder package let content: BodyContent
    @ViewBuilder package let actions: Actions
    @State private var documentHeight: CGFloat? = nil

    package var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { documentHeight = $0 }
            }
            .frame(idealHeight: documentHeight, maxHeight: documentHeight)
            .scrollBounceBehavior(.basedOnSize)
            ChildActionLayout(form: size == .form) {
                Group(subviews: actions) { buttons in
                    ForEach(buttons) { button in
                        button.environment(\.workbenchChoicePrimary, buttons.count > 2 ? button.id == buttons.first?.id : nil)
                    }
                }
            }
            .buttonStyle(ChildChoiceStyle())
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
        }
    }
    package init(size: WorkbenchChildPanelSize = .form, @ViewBuilder content: () -> BodyContent,
                 @ViewBuilder actions: () -> Actions) {
        self.size = size
        self.content = content()
        self.actions = actions()
    }
}

private struct ChildMeasurement: Equatable, Sendable {
    let category: WorkbenchChildPanelSize
    let content: CGSize
    let fontSize: CGFloat
    let aspect: CGFloat?
    let animates: Bool
}

/// Ask the live view for its ideal height at the actual wrapping width. The
/// second subview is a non-interactive geometry reader, never another editor.
private struct ChildMeasurementLayout: Layout {
    let category: WorkbenchChildPanelSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let page = subviews[0]
        page.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        var measured = CGSize.zero
        if category == .ask || category == .form || category == .read || category == .popover {
            let width = category == .popover ? ceil(page.sizeThatFits(.unspecified).width) : bounds.width
            let ideal = page.sizeThatFits(.init(width: bounds.width, height: nil))
            measured = CGSize(width: width.isFinite ? width : 0, height: ideal.height.isFinite ? ceil(ideal.height) : 0)
            // A flexible native editor, List or GeometryReader can return only
            // a placeholder as its ideal. Offer it the available viewport.
            let minimum = page.sizeThatFits(.init(width: bounds.width, height: 0))
            let placeholder = ProposedViewSize.unspecified.replacingUnspecifiedDimensions().height
            if ideal.height.isFinite, ideal.height <= minimum.height + placeholder,
               page.sizeThatFits(.init(width: bounds.width, height: ideal.height + 1)).height > ideal.height {
                measured.height = 0
                if category == .popover { measured.width = 0 }
            }
        }
        subviews[1].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(measured))
    }
}

private struct ChildMediaAspect: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = value ?? nextValue()
    }
}

extension View {
    /// Supply the displayed picture's width/height once its metadata is known.
    package func workbenchMediaAspectRatio(_ ratio: CGFloat?) -> some View {
        preference(key: ChildMediaAspect.self, value: ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
    }
}

private struct WorkbenchChildSurface: View {
    let content: AnyView
    let gate: WorkbenchChildCloseGate
    let title: String
    let size: WorkbenchChildPanelSize
    var onSettingsLayout: ((Bool) -> Void)?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasSettingsContent = false
    @State private var aspect: CGFloat?
    private var settings: Bool { size == .settings || hasSettingsContent }
    private var hasExit: Bool { !settings && size != .ask && size != .form && size != .popover }
    private let shape = RoundedRectangle(cornerRadius: WorkbenchSurfaceMetrics.childRadius, style: .continuous)
    private func t(_ key: String) -> String { workflowText(language, "childPanel." + key) }

    private var exitButton: some View {
        let back = gate.showsBack
        let label = back ? workflowText(language, "refinement.shell.back") : CommonText.closePanel.text(language)
        let diameter = max(WorkbenchDesign.Height.control, CGFloat(preferences.textPointSize) * 1.6)
        return Button { gate.requestClose() } label: {
            Image(systemName: back ? "chevron.backward" : "xmark")
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(WorkbenchIconButtonStyle(diameter: diameter))
        .accessibilityLabel(back || title.isEmpty ? label : t("closeNamed").replacingOccurrences(of: "{name}", with: title))
        .help(label).accessibilityIdentifier("child-panel-close")
        .background(WorkbenchPanelTitleControl())
    }

    private func heading(_ text: String, category: WorkbenchChildPanelSize, exit: Bool) -> some View {
        // Nested readers and browsers keep the same title edge as their
        // top-level counterparts. Media retains its leading back control.
        let leadingBack = exit && gate.showsBack && category != .read && category != .browse
        return HStack(alignment: .top, spacing: WorkbenchDesign.Space.block) {
            if leadingBack { exitButton }
            Text(verbatim: text)
                .workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold)
                .lineLimit(2).help(text)
                .accessibilityIdentifier("child-panel-title")
                .frame(maxWidth: .infinity, alignment: .leading)
            if exit && !leadingBack { exitButton }
        }
        .padding(.bottom, WorkbenchDesign.Space.block)
        .fixedSize(horizontal: false, vertical: true)
        .background { if !gate.asksToClose { WorkbenchPanelTitleControl(titleRegion: true) } }
        .padding(.leading, category.textInsetWithinPage)
        .padding(.trailing, category == .browse ? 0 : category.textInsetWithinPage)
        .layoutPriority(2)
    }

    private func measured<Page: View>(_ category: WorkbenchChildPanelSize, prompt: Bool,
                                      @ViewBuilder page: () -> Page) -> some View {
        let font = CGFloat(preferences.textPointSize)
        let animate = !reduceMotion && preferences.resolvedAppearance.motion > 0 && !preferences.resolvedAppearance.lightweight
        let ratio = category == .media ? aspect : nil
        return ChildMeasurementLayout(category: category) {
            VStack(alignment: .leading, spacing: 0) { page() }
                .padding(category.pageInset)
                .environment(\.workbenchSheetTextInset, category.textInsetWithinPage)
                // A presenting action can itself be inside a card. Its row
                // context ends here even when the visual bridge inherits it.
                .environment(\.workbenchGroupedRow, false)
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                .onGeometryChange(for: ChildMeasurement.self) { geometry in
                    ChildMeasurement(category: category, content: geometry.size, fontSize: font,
                                     aspect: ratio, animates: animate)
                } action: { value in
                    gate.surface?.fit(value, prompt: prompt)
                }
        }
    }

    var body: some View {
        ZStack {
            measured(settings ? .settings : size, prompt: false) {
                if !settings && (hasExit || !title.isEmpty) { heading(title, category: size, exit: hasExit) }
                content.frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .opacity(gate.asksToClose ? 0 : 1)
            .disabled(gate.asksToClose || gate.saving)
            .allowsHitTesting(!gate.asksToClose)
            .accessibilityHidden(gate.asksToClose)
            .onPreferenceChange(WorkbenchSettingsSheetPreference.self) { preference in
                guard preference != hasSettingsContent else { return }
                hasSettingsContent = preference
                onSettingsLayout?(preference)
            }
            .onPreferenceChange(ChildMediaAspect.self) { aspect = $0 }
            .environment(\.workbenchContentClosesSheet, settings)
            if gate.asksToClose {
                measured(.ask, prompt: true) {
                    heading(t(gate.save == nil ? "unsubmitted" : "unsaved"), category: .ask, exit: false)
                    WorkbenchChildSections(size: .ask) {
                        if let failure = gate.failure {
                            WorkbenchIssueText(raw: failure, key: gate.failureKey, arguments: gate.failureArguments)
                                .foregroundStyle(.red).textSelection(.enabled)
                        }
                        if gate.saving { ProgressView() }
                    } actions: {
                        if gate.save != nil { Button(t("save")) { gate.saveAndClose() } }
                        if gate.allowsDiscard {
                            Button(t(gate.save == nil ? "discard" : "withoutSaving"), role: .destructive) { gate.discard() }
                        }
                        Button(t("keep"), role: .cancel) { gate.keepEditing() }
                    }
                    .disabled(gate.saving)
                }
                .accessibilityIdentifier("child-panel-unsaved")
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.body)
        .environment(\.workbenchChildClose, gate)
        .groupBoxStyle(WorkbenchSheetGroupStyle())
        .disclosureGroupStyle(WorkbenchDisclosureStyle())
        .toggleStyle(.switch)
        .workbenchTheme(paintsCanvas: false)
        .workbenchPanel(in: shape)
        .onExitCommand { gate.requestClose() }
    }
}

/// Existing imperative commands keep their NSAlert response contract. In an
/// owned D window, only presentation is adapted to the shared child surface.
/// Startup/termination without a canvas retains native presentation and gates.
@MainActor public enum WorkbenchConfirmation {
    public static func present(_ alert: NSAlert, owner: NSWindow?,
                               cancelResponse: NSApplication.ModalResponse = .alertSecondButtonReturn,
                               destructiveIndices: Set<Int> = []) async -> NSApplication.ModalResponse {
        let cancelIndex = cancelResponse.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let buttons = alert.buttons.enumerated().map { index, button in
            Choice(id: index, title: button.title, isDefault: button.keyEquivalent == "\r",
                   destructive: destructiveIndices.contains(index) || button.hasDestructiveAction,
                   cancel: alert.buttons.count > 1 && index == cancelIndex, enabled: button.isEnabled)
        }
        guard !buttons.isEmpty, let owner, let canvas = WorkbenchBackgroundOwner.attachedCanvas(in: owner),
              let state = canvas.presentationState else {
            for choice in buttons where choice.destructive {
                let button = alert.buttons[choice.id]
                button.hasDestructiveAction = true
                if button.keyEquivalent == "\r" { button.keyEquivalent = "" }
            }
            if let owner { return await alert.beginSheetModal(for: owner) }
            return alert.runModal()
        }
        let request = Pending()
        return await withCheckedContinuation { continuation in
            request.continuation = continuation
            let candidate = buttons.first { $0.isDefault && !$0.cancel } ?? buttons.first { !$0.cancel }
            let body = WorkbenchChildSections(size: .ask) {
                if !alert.informativeText.isEmpty {
                    Text(verbatim: alert.informativeText).textSelection(.enabled)
                }
            } actions: {
                ForEach(buttons) { choice in
                    let primary = choice.id == candidate?.id && !choice.destructive
                    Button(choice.title, role: choice.role) {
                        request.finish(.init(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + choice.id))
                    }
                    .disabled(!choice.enabled)
                    .environment(\.workbenchChoicePrimary, primary)
                    .layoutValue(key: ChildActionRank.self, value: choice.cancel ? 2 : primary ? 0 : 1)
                }
            }
            request.panel = WorkbenchChildPanelHandle(owner: owner, title: alert.messageText, content: AnyView(body),
                preferences: state, language: canvas.presentationLanguage, size: .ask)
            request.panel?.didClose = { request.finish(cancelResponse) }
            if request.panel == nil { request.finish(cancelResponse) }
        }
    }
    private struct Choice: Identifiable {
        let id: Int
        let title: String
        let isDefault: Bool
        let destructive: Bool
        let cancel: Bool
        let enabled: Bool
        var role: ButtonRole? { destructive ? .destructive : (cancel ? .cancel : nil) }
    }
    @MainActor private final class Pending {
        var continuation: CheckedContinuation<NSApplication.ModalResponse, Never>?
        var panel: WorkbenchChildPanelHandle?
        func finish(_ response: NSApplication.ModalResponse) {
            guard let continuation else { return }
            self.continuation = nil
            let closing = panel; panel = nil; closing?.didClose = nil; closing?.close()
            continuation.resume(returning: response)
        }
    }
}

private struct ChildProtection: NSViewRepresentable {
    let dirty: Bool
    let busy: Bool
    let allowsDiscard: Bool
    let save: (() async throws -> Void)?
    @Environment(\.workbenchChildClose) private var gate
    @MainActor final class Registration {
        let id = UUID()
        weak var gate: WorkbenchChildCloseGate?
        func detach() { gate?.unregister(id); gate = nil }
    }
    func makeCoordinator() -> Registration { Registration() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        if context.coordinator.gate !== gate { context.coordinator.detach(); context.coordinator.gate = gate }
        gate?.register(context.coordinator.id, dirty: dirty, busy: busy, allowsDiscard: allowsDiscard, save: save)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Registration) { coordinator.detach() }
}

private struct ChildPresentation: NSViewRepresentable {
    let positionID: String
    let identity: AnyHashable?
    let content: AnyView?
    let title: String
    let size: WorkbenchChildPanelSize
    let close: () -> Void
    let onDismiss: (() -> Void)?
    func makeNSView(context: Context) -> Marker { Marker() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Marker, context: Context) -> CGSize? {
        size == .popover ? proposal.replacingUnspecifiedDimensions() : .zero
    }
    func updateNSView(_ marker: Marker, context: Context) {
        marker.positionID = positionID
        marker.configure(identity: identity, content: content, title: title, size: size,
                         environment: context.environment, close: close, onDismiss: onDismiss)
    }
    static func dismantleNSView(_ marker: Marker, coordinator: ()) { DispatchQueue.main.async { marker.invalidate() } }
    @MainActor final class Marker: NSView {
        private var overlay: WorkbenchChildOverlay?
        var positionID = ""
        private var currentID: AnyHashable?
        private var nextID: AnyHashable?
        private var nextContent: AnyView?
        private var nextTitle = ""
        private var nextSize = WorkbenchChildPanelSize()
        private var environment = EnvironmentValues()
        private weak var presentedBackground: WorkbenchBackgroundOwner?
        private var close: () -> Void = {}
        private var onDismiss: (() -> Void)?
        private var queued = false
        private var invalid = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedule() }
        func configure(identity: AnyHashable?, content: AnyView?, title: String, size: WorkbenchChildPanelSize,
                       environment: EnvironmentValues, close: @escaping () -> Void, onDismiss: (() -> Void)?) {
            nextID = identity; nextContent = content; nextTitle = title; nextSize = size
            self.environment = environment; self.close = close; self.onDismiss = onDismiss; schedule()
        }
        private func schedule() {
            guard !queued, !invalid else { return }; queued = true
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.invalid else { return }; self.queued = false; self.apply()
            }
        }
        private func apply() {
            guard let window, let root = WorkbenchChildPanels.panelContainer(on: window) else { return }
            if currentID != nextID { remove(); currentID = nextID }
            guard nextID != nil, let nextContent else { return }
            let gate = overlay?.gate ?? WorkbenchChildCloseGate()
            gate.commit = close
            let visual = WorkbenchVisualContext.child(in: window, cached: presentedBackground, environment: environment)
            presentedBackground = visual.background
            let surface = AnyView(WorkbenchChildSurface(content: nextContent, gate: gate, title: nextTitle, size: nextSize,
                onSettingsLayout: { [weak self, weak gate] value in
                    guard let current = self?.overlay, current.gate === gate else { return }
                    current.contentIsSettings = value
                })
                .modifier(WorkbenchVisualBridge(context: visual)))
            if let overlay { overlay.positionID = positionID; overlay.host.rootView = surface; overlay.size = nextSize; overlay.needsLayout = true }
            else {
                let panel = WorkbenchChildOverlay(content: surface, gate: gate, size: nextSize)
                WorkbenchPopupOverlay.dismissForNewPanel(on: window)
                panel.positionID = positionID
                panel.anchor = self
                panel.captureFocus(window); panel.frame = root.bounds
                overlay = panel; root.addSubview(panel, positioned: .above, relativeTo: nil)
                WorkbenchChildPanels.add(panel); panel.needsLayout = true
                // Defer responder traversal, as with RetainedContentHost visibility.
                DispatchQueue.main.async { [weak panel] in
                    guard let panel, WorkbenchChildPanels.top(on: window) === panel, window.isKeyWindow else { return }
                    window.makeFirstResponder(panel.host)
                }
            }
        }
        private func remove() {
            presentedBackground = nil
            guard let overlay else { return }
            let owner = overlay.window, responder = overlay.previousResponder, delegate = overlay.previousEditorDelegate
            overlay.gate.detach()
            WorkbenchChildPanels.remove(overlay); overlay.removeFromSuperview(); self.overlay = nil
            let callback = onDismiss, gate = overlay.gate
            DispatchQueue.main.async {
                callback?()
                let navigation = gate.finishClose()
                if let navigation { DispatchQueue.main.async { navigation() }; return }
                WorkbenchChildPanels.restoreFocus(responder, editorDelegate: delegate, on: owner)
            }
        }
        func invalidate() { invalid = true; remove() }
    }
}

extension View {
    /// D-owned confirmations use the same owner/environment/close barrier as
    /// other child surfaces. Actions retain their captured object and explicitly
    /// clear the presenting binding; no command reflection or redispatch.
    package func workbenchConfirmation<Actions: View, Message: View>(_ title: String,
        isPresented: Binding<Bool>, @ViewBuilder actions: () -> Actions,
        @ViewBuilder message: () -> Message) -> some View {
        workbenchSheet(isPresented: isPresented, title: title, size: .ask) {
            WorkbenchChildSections(size: .ask) {
                message().textSelection(.enabled)
            } actions: { actions() }
        }
    }
    package func workbenchConfirmation<Value, Actions: View, Message: View>(_ title: String,
        isPresented: Binding<Bool>, presenting value: Value?, @ViewBuilder actions: (Value) -> Actions,
        @ViewBuilder message: (Value) -> Message) -> some View {
        workbenchConfirmation(title, isPresented: isPresented) {
            if let value { actions(value) }
        } message: { if let value { message(value) } }
    }
    package func workbenchConfirmation<Actions: View>(_ title: String, isPresented: Binding<Bool>,
        @ViewBuilder actions: () -> Actions) -> some View {
        workbenchConfirmation(title, isPresented: isPresented, actions: actions, message: { EmptyView() })
    }
    package func workbenchPanelProtection(isDirty: Bool, isSaving: Bool = false, allowsDiscard: Bool = true, save: (() async throws -> Void)? = nil) -> some View {
        background(ChildProtection(dirty: isDirty, busy: isSaving, allowsDiscard: allowsDiscard, save: save).frame(width: 0, height: 0))
    }
    public func workbenchSheet<Content: View>(isPresented: Binding<Bool>, title: String = "", size: WorkbenchChildPanelSize = .read, positionID: String? = nil,
                                      onDismiss: (() -> Void)? = nil, @ViewBuilder content: () -> Content) -> some View {
        background(ChildPresentation(positionID: positionID ?? String(reflecting: Content.self), identity: isPresented.wrappedValue ? AnyHashable(true) : nil,
            content: isPresented.wrappedValue ? AnyView(content()) : nil, title: title, size: size,
            close: { isPresented.wrappedValue = false }, onDismiss: onDismiss))
    }
    public func workbenchSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, title: String = "", size: WorkbenchChildPanelSize = .read, positionID: String? = nil,
                                                         onDismiss: (() -> Void)? = nil, @ViewBuilder content: (Item) -> Content) -> some View {
        let capturedID = item.wrappedValue?.id
        return background(ChildPresentation(positionID: positionID ?? String(reflecting: Content.self), identity: item.wrappedValue.map { AnyHashable($0.id) },
            content: item.wrappedValue.map { AnyView(content($0)) }, title: title, size: size,
            close: { if item.wrappedValue?.id == capturedID { item.wrappedValue = nil } }, onDismiss: onDismiss))
    }
    package func workbenchPopover<Content: View>(isPresented: Binding<Bool>, title: String = "", arrowEdge: Edge = .top, @ViewBuilder content: () -> Content) -> some View {
        workbenchSheet(isPresented: isPresented, title: title, size: .popover, content: content)
    }
    package func workbenchPopover<Item: Identifiable, Content: View>(item: Binding<Item?>, title: String = "", @ViewBuilder content: (Item) -> Content) -> some View {
        workbenchSheet(item: item, title: title, size: .popover, content: content)
    }
}

/// Reads the child's environment at the button, including computed subviews whose
/// presenter itself belongs to a different (parent) panel.
package struct WorkbenchRequestCloseButton: View {
    package let title: String
    package var fallback: () -> Void
    @Environment(\.workbenchChildClose) private var gate
    package var body: some View {
        Button(title) { if let gate { gate.requestClose() } else { fallback() } }
    }
}

package struct WorkbenchPanelSaveFailure: LocalizedError, DIssuePresenting {
    package let presentation: DIssue
    package let errorDescription: String?
    package init(issue: DIssue, diagnostic: String) {
        presentation = issue
        errorDescription = diagnostic
    }
}
