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

private enum SidebarTabForm {
    case titles, compact, compactNarrow, icons
}

private struct CompactTabBounds<Tab: Hashable>: PreferenceKey {
    static var defaultValue: [Tab: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Tab: Anchor<CGRect>], nextValue: () -> [Tab: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

/// ViewThatFits must compare six equal slots, not the sum of six differently sized titles.
private struct EqualWidthSidebarTabs: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let slot = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let ideal = slot * CGFloat(subviews.count) + spacing * CGFloat(max(0, subviews.count - 1))
        return CGSize(width: max(ideal, proposal.width ?? ideal), height: WorkbenchDesign.Height.tab)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let totalSpacing = spacing * CGFloat(subviews.count - 1)
        let slot = (bounds.width - totalSpacing) / CGFloat(subviews.count)
        for (index, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(index) * (slot + spacing), y: bounds.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: slot, height: WorkbenchDesign.Height.tab))
        }
    }
}

private struct CompactTabMotion<Artwork: View>: View, Animatable {
    nonisolated var fraction: CGFloat
    @ViewBuilder var artwork: (CGFloat) -> Artwork

    nonisolated var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View { artwork(min(1, max(0, fraction))) }
}

/// A fixed tool strip, not a second row of glass plates. Selection never owns
/// drafts, results, controller commands or the canvas run target.
struct WorkbenchSidebarTabs<Tab: Hashable>: View {
    let title: String
    @Binding var selection: Tab
    let choices: [(Tab, String)]
    var helpPrefix: String? = nil
    var paintsPlate = true
    var fillsResourceRow = false
    var symbolProvider: ((Tab) -> String)? = nil
    @FocusState private var focused: Tab?
    var measurementScope: String?
    @Namespace private var highlight
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workbenchTabCounterweight) private var counterweight
    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }

    var body: some View {
        if fillsResourceRow {
            ViewThatFits(in: .horizontal) {
                track(inset: TabMetrics.minimumInset, balanced: false, equalWidth: true)
                track(inset: TabMetrics.minimumInset, balanced: false, form: .compact)
                track(inset: TabMetrics.minimumInset, balanced: false, form: .compactNarrow)
            }
            .frame(maxWidth: .infinity)
            .background(Capsule().fill(palette.ink(WorkbenchDesign.Ink.track)))
            .accessibilityElement(children: .contain)
            .modifier(WorkbenchMeasuredID(id: measurementScope.map { $0 + "-tab-track" }))
        } else if counterweight == nil {
            inlineTrack
        } else {
            headerTrack
        }
    }
    private var inlineTrack: some View {
        HStack(spacing: 0) {
            ForEach(choices, id: \.0) { item in
                Button { selection = item.0 } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(item.1, systemImage: symbol(item.0)).fixedSize()
                        Image(systemName: symbol(item.0))
                    }.font(.system(size: 12, weight: selection == item.0 ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .overlay(alignment: .bottom) {
                            if selection == item.0 { Rectangle().fill(Color.accentColor).frame(height: 2) }
                        }
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover)).focused($focused, equals: item.0)
                    .workbenchHelp(featureID(item.0)).accessibilityLabel(item.1)
                    .accessibilityAddTraits(selection == item.0 ? .isSelected : [])
                    .onKeyPress(.leftArrow) { move(-1); return .handled }
                    .onKeyPress(.rightArrow) { move(1); return .handled }
            }
        }.frame(height: 36).modifier(WorkbenchSidebarTabPlate(enabled: paintsPlate)).workbenchSurface(.scrollEdge).accessibilityElement(children: .contain).accessibilityLabel(title).workbenchHelp(helpPrefix?.contains("RESOURCE") == true ? "WORKSPACE-RESOURCES" : helpPrefix?.contains("RIGHT") == true ? "WORKSPACE-ACTIVITY" : "BAR-LEFT")
    }
    private var headerTrack: some View {
        ViewThatFits(in: .horizontal) {
            track(inset: TabMetrics.regularInset, balanced: true)
            track(inset: TabMetrics.reducedInset, balanced: true)
            track(inset: TabMetrics.tightInset, balanced: true)
            track(inset: TabMetrics.minimumInset, balanced: true)
            track(inset: TabMetrics.minimumInset, balanced: false)
            if helpPrefix == "TAB-CHAT-LEFT-" {
                track(inset: TabMetrics.minimumInset, balanced: false, form: .icons)
            } else {
                track(inset: TabMetrics.minimumInset, balanced: false, form: .compact)
                track(inset: TabMetrics.minimumInset, balanced: false, form: .compactNarrow)
            }
        }.frame(maxWidth: .infinity)
    }
    private func track(inset: CGFloat, balanced: Bool, form: SidebarTabForm = .titles, equalWidth: Bool = false) -> some View {
        let compact = form == .compact || form == .compactNarrow
        let variant = "\(inset)-\(balanced)-\(form)"
        let layout = equalWidth ? AnyLayout(EqualWidthSidebarTabs(spacing: TabMetrics.itemGap)) : AnyLayout(HStackLayout(spacing: TabMetrics.itemGap))
        return layout {
            ForEach(choices, id: \.0) { item in
                let selected = selection == item.0
                let squareIcon = form == .compactNarrow && !selected
                Button { selection = item.0 } label: {
                    HStack(spacing: TabMetrics.labelGap) {
                        if compact || form == .icons { compactIcon(item.0) }
                        if form != .icons && (!compact || selected) {
                            Text(item.1).font(.system(size: WorkbenchDesign.Font.body, weight: selected ? .semibold : .regular))
                                .fixedSize()
                        }
                    }
                    .opacity(compact ? 0 : 1)
                    .padding(.horizontal, squareIcon ? 0 : inset)
                    .frame(width: squareIcon ? WorkbenchDesign.Height.tab : nil)
                    .frame(maxWidth: equalWidth ? .infinity : nil)
                    .frame(height: WorkbenchDesign.Height.tab)
                    .anchorPreference(key: CompactTabBounds<Tab>.self, value: .bounds) { compact ? [item.0: $0] : [:] }
                    .background {
                        if selected && !compact {
                            WorkbenchControlShape.capsule.fill(palette.ink(WorkbenchDesign.Ink.selected))
                                .matchedGeometryEffect(id: variant, in: highlight)
                        }
                    }
                }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: squareIcon ? .circle : .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .focused($focused, equals: item.0)
                .workbenchHelp(featureID(item.0)).help(item.1).accessibilityLabel(item.1)
                .modifier(WorkbenchMeasuredID(id: measurementScope.map { $0 + "-tab-" + String(describing: item.0) }))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onKeyPress(.leftArrow) { move(-1); return .handled }
                .onKeyPress(.rightArrow) { move(1); return .handled }
            }
        }
        .padding(TabMetrics.trackInset).frame(height: WorkbenchDesign.Height.control)
        .backgroundPreferenceValue(CompactTabBounds<Tab>.self) { anchors in
            if compact {
                GeometryReader { proxy in
                    compactArtwork(rects: anchors.mapValues { proxy[$0] }, narrow: form == .compactNarrow)
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            } else if !fillsResourceRow {
                Capsule().fill(palette.ink(WorkbenchDesign.Ink.track))
            }
        }
        .fixedSize(horizontal: !equalWidth, vertical: true)
        .animation(reduceMotion || preferences.resolvedAppearance.motion == 0 ? nil : WorkbenchDesign.Motion.select, value: selection)
        .accessibilityElement(children: .contain).accessibilityLabel(title)
        .modifier(WorkbenchMeasuredID(id: fillsResourceRow ? nil : measurementScope.map { $0 + "-tab-track" }))
        .workbenchHelp(helpPrefix?.contains("RESOURCE") == true ? "WORKSPACE-RESOURCES" : helpPrefix?.contains("RIGHT") == true ? "WORKSPACE-ACTIVITY" : "BAR-LEFT")
        .padding(counterweight == .leading ? .leading : .trailing, balanced && counterweight != nil ? WorkbenchDesign.Shell.toggleSize + WorkbenchDesign.Space.gap : 0)
    }
    private func compactIcon(_ tab: Tab) -> some View {
        Image(systemName: symbol(tab)).resizable().scaledToFit().frame(width: TabMetrics.iconSide, height: TabMetrics.iconSide)
    }

    // The native buttons own layout, input and accessibility. Draw the decoration in
    // one coordinate space so a newly longer label and its capsule always travel together.
    private func compactArtwork(rects: [Tab: CGRect], narrow: Bool) -> some View {
        let index = choices.firstIndex(where: { $0.0 == selection }) ?? 0
        return CompactTabMotion(fraction: CGFloat(index) / CGFloat(max(1, choices.count - 1))) { fraction in
            Canvas { context, size in
                let track = CGRect(origin: .zero, size: size)
                if !fillsResourceRow {
                    context.fill(Capsule().path(in: track), with: .color(palette.ink(WorkbenchDesign.Ink.track)))
                }
                guard let bounds = rects[selection], let selected = choices.first(where: { $0.0 == selection }) else { return }
                let title = context.resolve(Text(selected.1).font(.system(size: WorkbenchDesign.Font.body, weight: .semibold)))
                let scale = bounds.height / WorkbenchDesign.Height.tab
                let travel = max(0, size.width - 2 * TabMetrics.trackInset - bounds.width)
                let settled = CGFloat(index) / CGFloat(max(1, choices.count - 1))
                let origin = min(max(bounds.minX + travel * (fraction - settled), TabMetrics.trackInset),
                    max(TabMetrics.trackInset, size.width - TabMetrics.trackInset - bounds.width))
                let badge = CGRect(x: origin, y: bounds.minY, width: bounds.width, height: bounds.height)
                let capsule = WorkbenchControlShape.capsule.path(in: badge)
                var icons = context
                var outside = Path(track)
                outside.addPath(capsule)
                icons.clip(to: outside, style: FillStyle(eoFill: true))
                for (tab, _) in choices where tab != selection {
                    if let rect = rects[tab] {
                        // A resizing track can briefly receive a button anchor from its previous width.
                        // Clamp against a button of the current form while an old anchor is visible.
                        let slotWidth = narrow ? WorkbenchDesign.Height.tab : 2 * TabMetrics.minimumInset + TabMetrics.iconSide
                        let edge = TabMetrics.trackInset + slotWidth / 2
                        let x = min(max(rect.midX, edge), size.width - edge)
                        drawCompactIcon(tab, center: CGPoint(x: x, y: size.height / 2),
                                        side: TabMetrics.iconSide * rect.height / WorkbenchDesign.Height.tab, in: icons)
                    }
                }
                context.fill(capsule, with: .color(palette.ink(WorkbenchDesign.Ink.selected)))
                var contents = context
                contents.translateBy(x: badge.minX, y: badge.minY)
                contents.scaleBy(x: scale, y: scale)
                let centerY = WorkbenchDesign.Height.tab / 2
                drawCompactIcon(selection, center: CGPoint(x: TabMetrics.minimumInset + TabMetrics.iconSide / 2, y: centerY),
                                side: TabMetrics.iconSide, in: contents)
                contents.draw(title, at: CGPoint(x: TabMetrics.minimumInset + TabMetrics.iconSide + TabMetrics.labelGap, y: centerY), anchor: .leading)
            }
        }
    }

    private func drawCompactIcon(_ tab: Tab, center: CGPoint, side: CGFloat, in context: GraphicsContext) {
        let image = context.resolve(Image(systemName: symbol(tab)))
        let extent = max(image.size.width, image.size.height)
        guard extent > 0 else { return }
        let width = side * image.size.width / extent
        let height = side * image.size.height / extent
        context.draw(image, in: CGRect(x: center.x - width / 2, y: center.y - height / 2,
                                       width: width, height: height))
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
    private func move(_ delta: Int) {
        guard let index = choices.firstIndex(where: { $0.0 == (focused ?? selection) }), !choices.isEmpty else { return }
        let next = choices[(index + delta + choices.count) % choices.count].0
        selection = next; focused = next
    }
}

/// Mount only visited pages; retain their native editor and reading identity.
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
                                Text(title).font(.body.weight(.semibold)).lineLimit(1)
                                    .padding(.leading, leading ? 0 : WorkbenchDesign.Space.inset - WorkbenchDesign.Space.cornerInset)
                                Spacer(minLength: 0)
                                actions().buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Shell.toggleSize))
                            }
                        }
                    }
                    .padding(.leading, leading ? occupiedToggleSpace : WorkbenchDesign.Space.cornerInset)
                    .padding(.trailing, leading ? WorkbenchDesign.Space.cornerInset : occupiedToggleSpace)
                    .frame(height: WorkbenchDesign.Height.control)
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
                .animation(revealDuration == nil ? nil : expanded ? WorkbenchDesign.Motion.fade : .easeInOut(duration: WorkbenchDesign.Motion.contentFadeOut), value: visible)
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
                    do { try await Task.sleep(for: .seconds(WorkbenchDesign.Motion.contentFadeOut)) } catch { return }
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
                do { try await Task.sleep(for: .seconds(WorkbenchDesign.Motion.dropletDuration + WorkbenchDesign.Motion.dropletWidthDelayOnOpen)) }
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
        let widthDelay = expanded ? WorkbenchDesign.Motion.dropletWidthDelayOnOpen : 0
        let heightDelay = expanded ? 0 : WorkbenchDesign.Motion.dropletHeightDelayOnClose
        Color.clear
            .workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
            .modifier(WorkbenchPlateDimension(progress: expanded ? 1 : 0, end: expandedWidth, horizontal: true)
                .animation(motion ? WorkbenchDesign.Motion.droplet.delay(widthDelay) : nil))
            .modifier(WorkbenchPlateDimension(progress: expanded ? 1 : 0, end: expandedHeight, horizontal: false)
                .animation(motion ? WorkbenchDesign.Motion.droplet.delay(heightDelay) : nil))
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
        let extent = WorkbenchSidebarPlate.extent(progress, end: end)
        content.frame(width: horizontal ? extent : nil, height: horizontal ? nil : extent)
    }
}

enum WorkbenchSidebarPlate {
    static func extent(_ progress: CGFloat, end: CGFloat) -> CGFloat {
        let start = WorkbenchDesign.Shell.dropletSize
        return min(max(start, end + WorkbenchDesign.Shell.maximumDropletOvershoot), max(start, start + (end - start) * progress))
    }
}

/// The shader receives only this app-owned label layer. It cannot sample the
/// window server, another view or the desktop. Real buttons remain above it.
struct WorkbenchCategoryLensTrack: View, Animatable {
    nonisolated var selection: CGFloat
    let titles: [String]
    nonisolated var engagement: CGFloat = 0
    var hovered: Int? = nil
    var pressed: Int? = nil
    var focused: Int? = nil
    var dragReceiver: WorkbenchCategoryDragReceiver? = nil
    var geometry = WorkbenchSegmentGeometry()
    var available: Set<Int> = [0, 1, 2, 3]
    var showsSelection = true
    var selectionOpacity = WorkbenchDesign.Ink.selected
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(selection, engagement) }
        set { selection = newValue.first; engagement = newValue.second }
    }
    private var labels: some View {
        ZStack(alignment: .topLeading) {
            ForEach(titles.indices, id: \.self) { index in
                let rect = geometry.lens(CGFloat(index), engagement: 0)
                WorkbenchCategoryInk(title: titles[index], hovered: hovered == index, pressed: pressed == index)
                    .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                    .opacity(available.contains(index) ? 1 : WorkbenchDesign.Ink.disabled)
            }
        }.frame(width: geometry.slotSize.width, height: geometry.slotSize.height, alignment: .topLeading)
    }
    var body: some View {
        let decorated = !preferences.resolvedAppearance.lightweight && !reduceTransparency && contrast != .increased
        let native = decorated && preferences.resolvedAppearance.local?.material == .glass
        let rect = geometry.lens(selection, engagement: engagement)
        let ink = preferences.resolvedAppearance.palette(for: scheme).foregroundColor
        let shape = WorkbenchSegmentGeometry.shape
        ZStack(alignment: .topLeading) {
            if geometry.compactNavigation {
                if showsSelection {
                    shape.fill(ink.opacity(selectionOpacity)).frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
                ForEach(titles.indices, id: \.self) { index in
                    let item = geometry.lens(CGFloat(index), engagement: 0)
                    Text(titles[index]).font(.system(size: CGFloat(preferences.textPointSize),
                        weight: index == Int(selection.rounded()) ? .semibold : .regular))
                        .foregroundStyle(ink.opacity(index == Int(selection.rounded()) ? 1 : WorkbenchDesign.Ink.inactiveNavigation))
                        .lineLimit(1).minimumScaleFactor(WorkbenchDesign.Font.caption / WorkbenchDesign.Font.body).frame(width: item.width, height: item.height)
                        .offset(x: item.minX, y: item.minY)
                }
            } else { labels
            .mask {
                if native && showsSelection {
                    Rectangle().overlay(alignment: .topLeading) {
                        shape.frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY).blendMode(.destinationOut)
                    }.compositingGroup()
                } else { Rectangle() }
            }
            .modifier(WorkbenchCategoryRefraction(origin: rect.minX, enabled: decorated && !native && showsSelection,
                verticalOrigin: rect.minY, size: rect.size))
            .overlay(alignment: .topLeading) {
                if showsSelection {
                if native {
                    labels.offset(x: -rect.minX, y: -rect.minY)
                        .frame(width: rect.width, height: rect.height, alignment: .topLeading).clipShape(shape)
                        .glassEffect(.regular, in: shape).offset(x: rect.minX, y: rect.minY)
                } else {
                    shape.strokeBorder(ink.opacity(decorated ? 0.22 : 1), lineWidth: decorated ? 0.6 : 1.5)
                        .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
            }
            }
            }
            ForEach(titles.indices, id: \.self) { index in
                if available.contains(index), index == pressed || index == hovered || index == focused {
                    let item = geometry.lens(CGFloat(index), engagement: 0)
                    shape.fill(ink.opacity(index == pressed ? WorkbenchDesign.Ink.buttonPressed : index == hovered ? WorkbenchDesign.Ink.hover : 0))
                        .overlay {
                            if index == focused { shape.strokeBorder(ink.opacity(WorkbenchDesign.Ink.buttonPressed), lineWidth: WorkbenchDesign.Stroke.hairline) }
                        }
                        .frame(width: item.width, height: item.height).offset(x: item.minX, y: item.minY)
                }
            }
        }.frame(width: geometry.slotSize.width, height: geometry.slotSize.height, alignment: .topLeading)
            .allowsHitTesting(false).accessibilityHidden(true)
            .overlay {
                if var receiver = dragReceiver {
                    // Use the actual interpolated presentation when re-grabbed.
                    let _ = receiver.presentation = rect
                    let _ = receiver.presentationSelection = selection
                    receiver.frame(width: geometry.slotSize.width, height: geometry.slotSize.height)
                }
            }
    }
}

/// Optical sampling is limited to the 256x36 category artwork, never a whole
/// page snapshot. Alpha stays transparent between glyphs; the real bar below
/// supplies its own color. Accessibility uses the same labels and a solid rim.
struct WorkbenchCategoryRefraction: ViewModifier {
    let origin: CGFloat
    let enabled: Bool
    var verticalOrigin: CGFloat = 0
    var size = CGSize(width: 62.5, height: 36)
    func body(content: Content) -> some View {
        content.layerEffect(ShaderLibrary.bundle(.module).workbenchCategoryRefraction(
            .float2(origin, verticalOrigin), .float2(size.width, size.height)),
            maxSampleOffset: CGSize(width: 8, height: 5), isEnabled: enabled)
    }
}

private struct WorkbenchCategoryInk: View {
    let title: String
    let hovered: Bool
    let pressed: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        Text(title).font(.body)
            .foregroundStyle(isEnabled && (hovered || pressed) ? palette.accentColor : palette.foregroundColor)
            .opacity(isEnabled && pressed ? 0.65 : 1)
            .workbenchMotion(value: hovered).workbenchMotion(value: pressed)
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

private struct WorkbenchSidebarTabPlate: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.workbenchPanel(cornerRadius: 0) } else { content }
    }
}
