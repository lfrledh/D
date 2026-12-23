import AppKit
import DWorkbench
import SwiftUI

/// AppKit hiding retains the pane's editor identity while removing hidden views
/// from input and key-view navigation. Resizing an open pane never hides it.
struct RetainedContentHost<Content: View>: NSViewRepresentable {
    let content: Content
    let visible: Bool
    let identifier: String
    var acceptsInput = true
    var fallbackSize = CGSize(width: 240, height: 640)
    // Full-window pages share the parent's measured safe navigation inset.
    // Native child hosts otherwise apply the title area's inset a second time.
    var inheritsWindowSafeArea = true
    // Opt in only for full-window pages retained behind another workspace.
    var preservesHiddenSize = false

    func makeNSView(context: Context) -> NSView {
        let host = RetainedNativeHostingView(rootView: RetainedContentRoot(content: content, lifecycle: context.environment.metadataEditorLifecycle, background: context.environment.workbenchBackground, appearance: context.environment.workbenchAppearanceState, language: context.environment.dLanguageStore, widths: context.environment.workbenchPanelWidths, surfaceGroup: context.environment.workbenchSurfaceGroup, menuContext: context.environment.workbenchMenuContext, modelReadiness: context.environment.workbenchModelReadiness, preparation: context.environment.workflowModelPreparation, installations: context.environment.workflowModelInstallations, featureHelp: context.environment.workbenchHelpStore, contentVisible: visible && acceptsInput && context.environment.workbenchContentVisible, childClose: context.environment.workbenchChildClose, tips: context.environment.workbenchTips, sidebars: context.environment.workbenchSidebars, navigationTop: context.environment.workbenchNavigationTop, navigationModeWidth: context.environment.workbenchNavigationModeWidth, windowControlSize: context.environment.workbenchWindowControlSize, visualContext: WorkbenchVisualContext(context.environment)))
        host.sizingOptions = []
        if !inheritsWindowSafeArea { host.safeAreaRegions = [] }
        host.setAccessibilityIdentifier(identifier)
        host.setInitialVisibility(visible)
        host.setInputEnabled(acceptsInput)
        if preservesHiddenSize { return RetainedGeometryView(host: host, visible: visible) }
        return host
    }
    func updateNSView(_ view: NSView, context: Context) {
        let wrapper = view as? RetainedGeometryView<RetainedContentRoot<Content>>
        let host = wrapper?.host ?? (view as! RetainedNativeHostingView<RetainedContentRoot<Content>>)
        #if DEBUG
        WorkbenchCategoryUpdateProbe.retainedUpdate?()
        #endif
        host.rootView = RetainedContentRoot(content: content, lifecycle: context.environment.metadataEditorLifecycle, background: context.environment.workbenchBackground, appearance: context.environment.workbenchAppearanceState, language: context.environment.dLanguageStore, widths: context.environment.workbenchPanelWidths, surfaceGroup: context.environment.workbenchSurfaceGroup, menuContext: context.environment.workbenchMenuContext, modelReadiness: context.environment.workbenchModelReadiness, preparation: context.environment.workflowModelPreparation, installations: context.environment.workflowModelInstallations, featureHelp: context.environment.workbenchHelpStore, contentVisible: visible && acceptsInput && context.environment.workbenchContentVisible, childClose: context.environment.workbenchChildClose, tips: context.environment.workbenchTips, sidebars: context.environment.workbenchSidebars, navigationTop: context.environment.workbenchNavigationTop, navigationModeWidth: context.environment.workbenchNavigationModeWidth, windowControlSize: context.environment.workbenchWindowControlSize, visualContext: WorkbenchVisualContext(context.environment))
        host.setInputEnabled(acceptsInput)
        if let wrapper { wrapper.updateVisibility(visible) }
        else { host.requestVisibility(visible) }
    }
    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        let wrapper = view as? RetainedGeometryView<RetainedContentRoot<Content>>
        let host = wrapper?.host ?? (view as! RetainedNativeHostingView<RetainedContentRoot<Content>>)
        host.prepareToShow = nil
        host.invalidateVisibility()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        .init(width: proposal.width ?? fallbackSize.width, height: proposal.height ?? fallbackSize.height)
    }
}

/// The visible layout container follows its parent while an inactive page keeps
/// its last useful content size. The same native editor stays mounted and still
/// receives content/environment changes; no snapshot or content cache is used.
@MainActor final class RetainedGeometryView<Content: View>: NSView {
    let host: RetainedNativeHostingView<Content>
    private var visible: Bool

    init(host: RetainedNativeHostingView<Content>, visible: Bool) {
        self.host = host; self.visible = visible
        super.init(frame: .zero)
        setAccessibilityElement(false)
        addSubview(host)
        host.prepareToShow = { [weak self] in self?.syncGeometry() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func updateVisibility(_ value: Bool) {
        visible = value
        if value { syncGeometry() }
        host.requestVisibility(value)
    }
    private func syncGeometry() {
        guard visible || host.bounds.isEmpty else { return }
        let target = NSRect(origin: .zero, size: bounds.size)
        if host.frame != target { host.frame = target }
    }
    override func layout() {
        super.layout()
        syncGeometry()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard visible else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// AppKit hiding may synchronously traverse sibling hosting views to find the
/// next key view. Doing that inside updateNSView re-enters AttributeGraph while
/// it is updating preferences. Keep one latest visibility request per host and
/// apply native hiding after that update stack has unwound.
@MainActor final class RetainedNativeHostingView<Content: View>: NSHostingView<Content> {
    private var acceptsInput = true

    func setInputEnabled(_ enabled: Bool) {
        guard acceptsInput != enabled else { return }
        acceptsInput = enabled
        guard !enabled, let window, let responder = window.firstResponder as? NSView,
              responder.isDescendant(of: self) else { return }
        DispatchQueue.main.async { [weak self, weak responder, weak window] in
            guard let self, !self.acceptsInput, let responder, let window,
                  window.firstResponder === responder, responder.isDescendant(of: self) else { return }
            _ = window.makeFirstResponder(nil)
        }
    }

    private var desiredVisible = true
    private var visibilityQueued = false
    private var visibilityInvalidated = false
    var prepareToShow: (() -> Void)?

    func setInitialVisibility(_ visible: Bool) {
        desiredVisible = visible
        isHidden = !visible // Initial host is not attached to a window/key loop.
    }

    func requestVisibility(_ visible: Bool) {
        guard !visibilityInvalidated else { return }
        desiredVisible = visible
        guard !visibilityQueued, isHidden != !visible else { return }
        visibilityQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.visibilityInvalidated else { return }
            self.visibilityQueued = false
            if self.isHidden != !self.desiredVisible {
                if self.desiredVisible { self.prepareToShow?() }
                self.isHidden = !self.desiredVisible
            }
        }
    }

    func invalidateVisibility() {
        visibilityInvalidated = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard desiredVisible, acceptsInput, !visibilityInvalidated else { return nil }
        return super.hitTest(point)
    }

    private var orderCheckQueued = false
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        checkOrderSoon()
    }
    override func layout() {
        super.layout()
        checkOrderSoon()
    }
    /// SwiftUI is still placing its views on this stack; look once it has finished.
    private func checkOrderSoon() {
        guard !orderCheckQueued else { return }
        orderCheckQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.orderCheckQueued = false
            self?.matchSubviewsToDrawingOrder()
        }
    }

    /// AppKit looks for a drop target in `subviews` order, front to back. SwiftUI draws in layer
    /// order and in some launches leaves `subviews` exactly reversed, so a file released over a
    /// sidebar went to the canvas behind it. Only the views move; the drawn order is kept.
    func matchSubviewsToDrawingOrder() {
        guard let layers = layer?.sublayers else { return }
        let drawn = Dictionary(layers.enumerated().map { (ObjectIdentifier($1), $0) }, uniquingKeysWith: { first, _ in first })
        let order = subviews.map { view in view.layer.flatMap { drawn[ObjectIdentifier($0)] } }
        guard !order.contains(nil), zip(order, order.dropFirst()).contains(where: { $0! > $1! }) else { return }
        let wanted = NSMapTable<NSView, NSNumber>.strongToStrongObjects()
        for (view, index) in zip(subviews, order) { wanted.setObject(NSNumber(value: index!), forKey: view) }
        withExtendedLifetime(wanted) {
            sortSubviews({ a, b, context in
                let wanted = Unmanaged<NSMapTable<NSView, NSNumber>>.fromOpaque(context!).takeUnretainedValue()
                return wanted.object(forKey: a)!.compare(wanted.object(forKey: b)!)
            }, context: Unmanaged.passUnretained(wanted).toOpaque())
        }
        if let current = layer?.sublayers, !current.elementsEqual(layers, by: ===) { layer?.sublayers = layers }
    }
}


/// A fixed root type forwards the close gate through each native host boundary.
/// Updating the gate does not replace the editor's structural identity.
struct RetainedContentRoot<Content: View>: View {
    let content: Content
    let lifecycle: MetadataEditorLifecycle
    var background: WorkbenchBackgroundOwner? = nil
    var appearance: ChatDisplayPreferencesState? = nil
    var language: UILanguageStore? = nil
    var widths = WorkbenchPanelWidths()
    var surfaceGroup: String? = nil
    var menuContext = "window"
    var modelReadiness: [String: SharedLibraryReadiness] = [:]
    var preparation: WorkflowModelPreparationState? = nil
    var installations: [String: ModelID] = [:]
    var featureHelp: WorkbenchHelpStore? = nil
    var contentVisible = true
    var childClose: WorkbenchChildCloseGate? = nil
    var tips: TipStore? = nil
    var sidebars: WorkbenchSidebarState? = nil
    var navigationTop: CGFloat = 48
    var navigationModeWidth: CGFloat = 232
    var windowControlSize = CGSize(width: 80, height: 32)
    var visualContext: WorkbenchVisualContext? = nil
    private var visual: WorkbenchVisualContext {
        var value = visualContext ?? .init()
        value.state = appearance; value.background = background; value.language = language
        return value
    }
    var body: some View {
        content.disclosureGroupStyle(WorkbenchDisclosureStyle())
            .environment(\.workbenchChildClose, childClose).environment(\.metadataEditorLifecycle, lifecycle)
            .environment(\.workbenchSidebars, sidebars)
            .environment(\.workbenchTips, tips)
            .environment(\.workbenchNavigationTop, navigationTop)
            .environment(\.workbenchNavigationModeWidth, navigationModeWidth)
            .environment(\.workbenchWindowControlSize, windowControlSize)
            .focusEffectDisabled()
            .environment(\.workbenchContentVisible, contentVisible)
            .environment(\.workbenchBackground, background)
            .environment(\.workbenchAppearanceState, appearance)
            .environment(\.dLanguageStore, language)
            .environment(\.locale, Locale(identifier: language?.effectiveLanguageIdentifier ?? Locale.current.identifier))
            .environment(\.workbenchPanelWidths, widths)
            .environment(\.workbenchSurfaceGroup, surfaceGroup)
            .environment(\.workbenchMenuContext, menuContext)
            .environment(\.workbenchModelReadiness, modelReadiness)
            .environment(\.workflowModelPreparation, preparation)
            .environment(\.workflowModelInstallations, installations)
            .environment(\.workbenchHelpStore, featureHelp)
            .modifier(WorkbenchVisualBridge(context: visual))
    }
}

private struct WorkbenchContentVisibleKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var workbenchContentVisible: Bool {
        get { self[WorkbenchContentVisibleKey.self] }
        set { self[WorkbenchContentVisibleKey.self] = newValue }
    }
}
