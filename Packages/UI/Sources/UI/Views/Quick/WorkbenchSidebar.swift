import SwiftUI

/// Visibility belongs to the workbench, not a particular modality or document.
@MainActor @Observable final class WorkbenchSidebarState {
    var leading = true
    var trailing = false
    var leadingOverride: CGFloat?
    var trailingOverride: CGFloat?
    func requestedWidths(at available: CGFloat) -> WorkbenchPanelWidths {
        let defaults = WorkbenchSidebarLayout.widths(available: available)
        return .init(leading: leadingOverride ?? defaults.leading, trailing: trailingOverride ?? defaults.trailing)
    }
    init(leading: Bool = true, trailing: Bool = false) { self.leading = leading; self.trailing = trailing }
}

private struct WorkbenchSidebarsKey: EnvironmentKey {
    static let defaultValue: WorkbenchSidebarState? = nil
}

extension EnvironmentValues {
    @Entry var workbenchTabCounterweight: HorizontalEdge? = nil
    var workbenchSidebars: WorkbenchSidebarState? {
        get { self[WorkbenchSidebarsKey.self] }
        set { self[WorkbenchSidebarsKey.self] = newValue }
    }
}

enum WorkbenchSidebarLayout {
    static let leadingWidth = WorkbenchDesign.Shell.panelWidth
    static let trailingWidth = WorkbenchDesign.Shell.panelWidth
    static let buttonDiameter = WorkbenchDesign.Shell.dropletSize
    static let buttonInset = WorkbenchDesign.Space.cornerInset
    static let gap = WorkbenchDesign.Space.gap
    // Keep both panels available at the minimum supported window size.
    static let minimumWindowWidth = WorkbenchDesign.Shell.minimumWindowWidth
    static func widths(available: CGFloat) -> WorkbenchPanelWidths {
        available < WorkbenchDesign.Shell.compactThreshold
            ? .init(leading: WorkbenchDesign.Shell.compactPanelWidth, trailing: WorkbenchDesign.Shell.compactPanelWidth)
            : .init(leading: leadingWidth, trailing: trailingWidth)
    }
    static func visible(available: CGFloat, leading: Bool, trailing: Bool, preferTrailing: Bool = false) -> (leading: Bool, trailing: Bool) {
        guard available < minimumWindowWidth else { return (leading, trailing) }
        let widths = widths(available: available)
        let budget = available - 32 - 2 * gap - WorkbenchDesign.Shell.minimumCenterWidth
        let first = preferTrailing ? widths.trailing : widths.leading
        let firstRequested = preferTrailing ? trailing : leading
        let firstShown = firstRequested && budget >= first + 48
        let second = preferTrailing ? widths.leading : widths.trailing
        let secondRequested = preferTrailing ? leading : trailing
        let secondShown = secondRequested && budget >= (firstShown ? first : 48) + second
        return preferTrailing ? (secondShown, firstShown) : (firstShown, secondShown)
    }
    static func occupiedWidth(_ expanded: Bool, leading: Bool, available: CGFloat = 1280) -> CGFloat {
        let widths = widths(available: available)
        return (expanded ? (leading ? widths.leading : widths.trailing) : buttonDiameter) + gap
    }
}

struct WorkbenchPanelWidths: Equatable {
    var leading = WorkbenchDesign.Shell.panelWidth
    var trailing = WorkbenchDesign.Shell.panelWidth
}
private struct WorkbenchPanelWidthsKey: EnvironmentKey { static let defaultValue = WorkbenchPanelWidths() }
extension EnvironmentValues {
    var workbenchPanelWidths: WorkbenchPanelWidths {
        get { self[WorkbenchPanelWidthsKey.self] }
        set { self[WorkbenchPanelWidthsKey.self] = newValue }
    }
}

private typealias TabMetrics = WorkbenchDesign.SidebarTab

struct WorkbenchSidebarTabs<Tab: Hashable>: View {
    let title: String
    @Binding var selection: Tab
    let choices: [(Tab, String)]
    var helpPrefix: String? = nil
    var paintsPlate = true
    var fillsResourceRow = false
    var symbolProvider: ((Tab) -> String)? = nil
    var measurementScope: String?
    var body: some View {
        WorkbenchGlassSegments(title: title, selection: $selection, choices: choices,
            featureIDs: choices.map { featureID($0.0) },
            identifiers: measurementScope.map { scope in choices.map { "\(scope)-tab-\($0.0)" } },
            trackThickness: WorkbenchDesign.Height.control,
            symbols: choices.map { symbol($0.0) }, wraps: true)
            .modifier(WorkbenchMeasuredID(id: measurementScope.map { $0 + "-tab-track" }))
    }
    private func featureID(_ value: Tab) -> String {
        let name = String(describing: value)
        if name == "conversations" && helpPrefix == "TAB-CHAT-RIGHT-" { return "TAB-CHAT-LEFT-CHATS" }
        let suffix = ["configuration": "PROPERTIES", "node": "NODE", "conversations": "CHATS", "artifacts": "RESULTS" ][name] ?? name.uppercased()
        return helpPrefix.map { $0 + suffix } ?? "BAR-LEFT"
    }
    private func symbol(_ value: Tab) -> String {
        if let symbolProvider { return symbolProvider(value) }
        return switch String(describing: value) {
        case "settings": "gearshape"
        case "configuration": "slider.horizontal.3"
        case "assets": "paperclip"
        case "results": "photo.on.rectangle"
        case "artifacts": "square.on.square"
        case "all": fillsResourceRow ? "square.grid.2x2" : "photo.on.rectangle"
        case "models": "cube"
        case "programs": "function"
        case "text": "text.alignleft"
        case "image": "photo"
        case "video": "film"
        case "audio": "waveform"
        case "data": fillsResourceRow ? "doc" : "tablecells"
        case "conversations": "bubble.left.and.bubble.right"
        case "tools": "wrench.and.screwdriver"
        case "nodes": "square.3.layers.3d"
        case "history": "clock"
        case "sources": "link"
        case "overview": "list.bullet.rectangle"
        default: "doc.richtext"
        }
    }
}

struct WorkbenchSidebarPages<Tab: Hashable, Content: View>: View {
    let selection: Tab
    let choices: [Tab]
    let identifier: String
    @ViewBuilder var content: (Tab) -> Content
    @State private var visited: Set<Tab> = []
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    var body: some View {
        ZStack {
            ForEach(choices.filter { visited.contains($0) || selection == $0 }, id: \.self) { tab in
                RetainedContentHost(content: content(tab)
                    .environment(\.dLanguageStore, language)
                    .environment(\.chatDisplayPreferences, preferences).disabled(selection != tab),
                    visible: selection == tab, identifier: identifier + "-" + String(describing: tab))
                    .allowsHitTesting(selection == tab).accessibilityHidden(selection != tab)
            }
        }.onAppear { visited.insert(selection) }.onChange(of: selection) { _, value in visited.insert(value) }
    }
}

/// One stable outer button. Only the plate changes geometry; native content is
/// retained at full size and stops receiving input immediately on collapse.
struct WorkbenchSidebar<Content: View>: View {
    let leading: Bool
    let expanded: Bool
    let title: String
    let identifier: String
    let hostIdentifier: String
    let toggle: () -> Void
    let actions: () -> AnyView
    let header: (() -> AnyView)?
    @ViewBuilder let content: () -> Content
    @State private var surfaceGroup = UUID().uuidString
    private enum RevealPhase { case hidden, layingOut, shown, fadingOut }
    @State private var revealPhase: RevealPhase
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.dLanguageStore) private var language
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.workbenchSidebars) private var sharedSidebars
    @Environment(\.workbenchMaximumSidebarWidth) private var maximumWidth
    @Environment(\.workbenchPanelWidths) private var widths
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var revealDuration: Double? {
        WorkbenchEffectsPolicy(appearance: preferences.resolvedAppearance, reduceMotion: reduceMotion,
            reduceTransparency: false, increasedContrast: false).morphDuration
    }

    init(leading: Bool, expanded: Bool, title: String, identifier: String, hostIdentifier: String,
         toggle: @escaping () -> Void, header: (() -> AnyView)? = nil, actions: @escaping () -> AnyView = { AnyView(EmptyView()) }, @ViewBuilder content: @escaping () -> Content) {
        self.leading = leading; self.expanded = expanded; self.title = title
        self.identifier = identifier; self.hostIdentifier = hostIdentifier
        self.toggle = toggle; self.actions = actions; self.header = header; self.content = content
        _revealPhase = State(initialValue: expanded ? .shown : .hidden)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = leading ? widths.leading : widths.trailing
            let alignment: Alignment = leading ? .topLeading : .topTrailing
            let visible = expanded && revealPhase == .shown
            let occupiedToggleSpace = WorkbenchDesign.Space.cornerInset + WorkbenchDesign.Shell.toggleSize + WorkbenchDesign.Space.gap
            let toggleSize = expanded ? WorkbenchDesign.Shell.toggleSize : WorkbenchDesign.Shell.dropletSize
            let palette = preferences.resolvedAppearance.palette(for: scheme)
            ZStack(alignment: alignment) {
                WorkbenchSidebarMaterial(expanded: expanded, expandedWidth: width,
                    expandedHeight: geometry.size.height, motion: revealDuration != nil)
                    // Replace only the native material when the user switches appearance.
                    // The sidebar's retained pages, selection and editor stay mounted.
                    .id(preferences.preferredColorScheme ?? scheme)
                    .accessibilityHidden(true)
                    .overlay { WorkbenchPlateAccessibility(identifier: identifier + "-plate") }
                    .allowsHitTesting(false)
                // Keep the retained editor outside the two independently animated dimensions.
                VStack(spacing: WorkbenchDesign.Space.block) {
                    Group {
                        if let header {
                            header().environment(\.workbenchTabCounterweight, leading ? .trailing : .leading)
                        }
                        else {
                            HStack(spacing: TabMetrics.itemGap) {
                                Text(title).font(.body.weight(.semibold)).lineLimit(1).help(title)
                                    .padding(.leading, leading ? 0 : WorkbenchDesign.Space.inset - WorkbenchDesign.Space.cornerInset)
                                Spacer(minLength: 0)
                                actions().buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Shell.toggleSize))
                            }
                        }
                    }
                    .padding(.leading, leading ? occupiedToggleSpace : WorkbenchDesign.Space.cornerInset)
                    .padding(.trailing, leading ? WorkbenchDesign.Space.cornerInset : occupiedToggleSpace)
                    .disabled(!visible || !isEnabled)
                    .frame(height: max(WorkbenchDesign.Height.control, ceil(CGFloat(preferences.textPointSize) * 2)))
                    .padding(.top, WorkbenchDesign.Space.cornerInset)
                    RetainedContentHost(content: content()
                        .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
                        .tint(palette.accentColor)
                        .environment(\.chatDisplayPreferences, preferences)
                        .preferredColorScheme(preferences.preferredColorScheme)
                        .environment(\.dLanguageStore, language)
                        .disabled(!visible || !isEnabled), visible: revealPhase != .hidden && isEnabled, identifier: hostIdentifier,
                        acceptsInput: visible && isEnabled)
                        .transaction { $0.animation = nil }
                        .padding(.horizontal, WorkbenchDesign.Space.inset).padding(.bottom, WorkbenchDesign.Space.inset)
                }
                .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
                .frame(width: width, height: geometry.size.height)
                .clipShape(RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
                .opacity(visible ? 1 : 0)
                .animation(revealDuration == nil ? nil : expanded ? WorkbenchDesign.Motion.sidebarFadeIn : .easeInOut(duration: WorkbenchDesign.Motion.sidebarFadeOut), value: visible)
                .allowsHitTesting(expanded && visible && isEnabled)
                .accessibilityHidden(!expanded || !visible || !isEnabled)
                let label = systemMenuText(language, leading ? (expanded ? "hideLeft" : "showLeft") : (expanded ? "hideRight" : "showRight"))
                Button(action: toggle) {
                    Image(systemName: leading ? "sidebar.left" : "sidebar.right")
                        .frame(width: toggleSize, height: toggleSize)
                        .background(palette.ink(expanded ? WorkbenchDesign.Ink.toggle : 0), in: WorkbenchControlShape.circle)
                }
                .buttonStyle(WorkbenchIconButtonStyle(diameter: toggleSize))
                .accessibilityLabel(label)
                .accessibilityValue(workspaceText(language, expanded ? "treeExpanded" : "treeCollapsed"))
                .accessibilityIdentifier(identifier).workbenchHelp(leading ? "LEFT-TOGGLE" : "RIGHT-TOGGLE").help(label)
                .frame(width: WorkbenchDesign.Shell.dropletSize, height: WorkbenchDesign.Shell.dropletSize)

            }
            .frame(width: width, height: geometry.size.height, alignment: alignment)
        }
        .frame(width: leading ? widths.leading : widths.trailing)
        .overlay(alignment: leading ? .trailing : .leading) {
            if expanded, let sharedSidebars {
                WorkflowPanelResizeHandle(width: Binding(
                    get: { leading ? widths.leading : widths.trailing },
                    set: { if leading { sharedSidebars.leadingOverride = $0 } else { sharedSidebars.trailingOverride = $0 } }), leading: leading, maximum: maximumWidth)
                    .accessibilityIdentifier(identifier + "-resize")
            }
        }
        .environment(\.workbenchSurfaceGroup, "sidebar:" + surfaceGroup)
        .task(id: "\(identifier):\(expanded):\(isEnabled):\(revealDuration ?? 0)") {
            guard expanded && isEnabled else {
                if revealPhase != .hidden && isEnabled && revealDuration != nil {
                    revealPhase = .fadingOut
                    do { try await Task.sleep(for: .seconds(WorkbenchDesign.Motion.sidebarFadeOut)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                revealPhase = .hidden
                return
            }
            guard revealPhase != .shown else { return }
            if revealDuration != nil {
                // Mount the retained foreground at its final size while the plate
                // expands. It stays hidden from hits and accessibility until shown.
                revealPhase = .layingOut
                // Same clock as the finite plate transition; no second fade or
                // settling delay. Task identity cancels stale reveal completions.
                do { try await Task.sleep(for: .seconds(WorkbenchDesign.Motion.sidebarRevealDelay)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            revealPhase = .shown
        }
    }
}

/// Keep the AX frame on the actual laid-out plate. A synthetic container
/// outside the two animatable dimensions could retain its first reported size.
private struct WorkbenchPlateAccessibility: NSViewRepresentable {
    let identifier: String
    final class Plate: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func accessibilityFrame() -> NSRect {
            guard let window else { return .zero }
            return window.convertToScreen(convert(bounds, to: nil))
        }
        override func setFrameSize(_ size: NSSize) {
            let previous = frame.size
            super.setFrameSize(size)
            if window != nil && size != previous { NSAccessibility.post(element: self, notification: .resized) }
        }
    }
    func makeNSView(context: Context) -> Plate {
        let plate = Plate()
        plate.setAccessibilityElement(true)
        plate.setAccessibilityRole(.group)
        return plate
    }
    func updateNSView(_ view: Plate, context: Context) {
        view.setAccessibilityIdentifier(identifier)
    }
}

/// Only the material interpolates. The retained foreground is a stable sibling.
private struct WorkbenchSidebarMaterial: View {
    let expanded: Bool
    let expandedWidth: CGFloat
    let expandedHeight: CGFloat
    let motion: Bool

    var body: some View {
        let width = expanded ? WorkbenchDesign.Motion.sidebarOpenWidth : WorkbenchDesign.Motion.sidebarClose
        let height = expanded ? WorkbenchDesign.Motion.sidebarOpenHeight : WorkbenchDesign.Motion.sidebarClose.delay(0.04)
        Color.clear
            .workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
            .modifier(WorkbenchPlateDimension(progress: expanded ? 1 : 0, end: expandedWidth, horizontal: true)
                .animation(motion ? width : nil))
            .modifier(WorkbenchPlateDimension(progress: expanded ? 1 : 0, end: expandedHeight, horizontal: false)
                .animation(motion ? height : nil))
    }
}

private struct WorkbenchPlateDimension: AnimatableModifier {
    nonisolated var progress: CGFloat
    let end: CGFloat
    let horizontal: Bool
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        let extent = WorkbenchSidebarPlate.extent(progress, end: end, horizontal: horizontal)
        content.frame(width: horizontal ? extent : nil, height: horizontal ? nil : extent)
    }
}

enum WorkbenchSidebarPlate {
    static func extent(_ progress: CGFloat, end: CGFloat, horizontal: Bool) -> CGFloat {
        let start = WorkbenchDesign.Shell.dropletSize
        let overshoot = horizontal ? WorkbenchDesign.Shell.maximumDropletOvershoot(width: end) : 0
        return min(max(start, end + overshoot), max(start, start + (end - start) * progress))
    }
}

// Optional geometry observation used by the real-host regression. No observer is
// installed in the application and no view/controller identity depends on it.
private struct WorkbenchLayoutObservationKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String, CGSize) -> Void)? = nil
}
extension EnvironmentValues {
    var workbenchLayoutObservation: (@MainActor @Sendable (String, CGSize) -> Void)? {
        get { self[WorkbenchLayoutObservationKey.self] }
        set { self[WorkbenchLayoutObservationKey.self] = newValue }
    }
}
private struct WorkbenchMeasureLayout: ViewModifier {
    let id: String
    @Environment(\.workbenchLayoutObservation) private var observe
    @ViewBuilder func body(content: Content) -> some View {
        if let observe { content.onGeometryChange(for: CGSize.self) { $0.size } action: { observe(id, $0) } }
        else { content }
    }
}
extension View {
    func workbenchMeasureLayout(_ id: String) -> some View { modifier(WorkbenchMeasureLayout(id: id)) }
}
