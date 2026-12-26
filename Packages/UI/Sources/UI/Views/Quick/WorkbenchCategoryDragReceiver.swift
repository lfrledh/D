import AppKit
import SwiftUI

/// AppKit recreates the accessibility segments on each query. Decorate the native
/// children at that boundary, leaving their actions, hit testing and roles intact.
private final class WorkbenchTabCell: NSSegmentedCell {
    var labels: [String] = []
    var identifiers: [String] = []
    var details: [(String, NSAccessibilityCustomAction)] = []
    private var decorating = false

    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren()
        // Setting AX properties may ask the cell for the element's index.
        guard !decorating else { return children }
        decorating = true
        defer { decorating = false }
        for (i, child) in (children ?? []).enumerated() where labels.indices.contains(i) {
            guard let tab = child as? NSAccessibilityProtocol else { continue }
            tab.setAccessibilityLabel(labels[i])
            if identifiers.indices.contains(i) { tab.setAccessibilityIdentifier(identifiers[i]) }
            if details.indices.contains(i) {
                tab.setAccessibilityHelp(details[i].0)
                tab.setAccessibilityCustomActions([details[i].1])
            }
        }
        return children
    }
}

/// AppKit owns the lens, hit testing and accessible tab children. D draws the Tab cue.
/// Tracking runs a nested event loop. A binding update during tracking invalidates
/// the press if the owner, choices, availability or authoritative value changed.
@MainActor final class WorkbenchNativeTabs: NSSegmentedControl {
    struct Context: Equatable {
        let owner: AnyHashable?
        let values: [AnyHashable]
        let enabled: Set<Int>
        let selected: Int
        let interactive: Bool
    }
    var snapshot: Context? {
        didSet { if oldValue != snapshot { generation &+= 1 } }
    }
    var submit: ((Int) -> Void)?
    private var generation: UInt = 0
    private var tracking = false
    private var signature: [String] = []
    var wraps = false
    private weak var helpStore: WorkbenchHelpStore?
    private var helpToken: UUID?
    func clearHelp() {
        if let helpToken { helpStore?.remove(helpToken) }
        helpToken = nil
    }
    func installHelp(_ help: [(id: String, purpose: String)], labels: [String], action: String,
                     owner: String, store: WorkbenchHelpStore?) {
        if helpStore !== store { clearHelp(); helpStore = store }
        guard let cell = cell as? WorkbenchTabCell else { return }
        cell.details = zip(labels.indices, help).map { i, item in
            setToolTip(labels[i] + "\n" + item.purpose, forSegment: i)
            return (item.purpose, NSAccessibilityCustomAction(name: action) { [weak self, weak store] in
                guard let self, let store, self.window != nil, self.isEnabled else { return false }
                self.clearHelp()
                let token = UUID()
                self.helpToken = token
                store.update(token, context: .init(featureID: item.id, owner: owner, unavailableReason: nil))
                store.pin(token)
                return true
            })
        }
    }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { generation &+= 1 }
        super.viewWillMove(toWindow: newWindow)
    }
    func update(_ labels: [String], icons: [String], identifiers: [String], pointSize: CGFloat) {
        let key = labels + ["|"] + icons + ["|"] + identifiers + [String(describing: pointSize)]
        guard signature != key else { return }
        signature = key
        generation &+= 1
        if segmentCount != labels.count { segmentCount = labels.count }
        font = .systemFont(ofSize: pointSize)
        controlSize = pointSize > 16 ? .large : .regular
        for i in labels.indices {
            let symbol = icons.indices.contains(i) ? NSImage(systemSymbolName: icons[i], accessibilityDescription: labels[i]) : nil
            setLabel(symbol == nil ? labels[i] : "", forSegment: i)
            setImage(symbol?.withSymbolConfiguration(.init(pointSize: max(13, pointSize), weight: .regular)), forSegment: i)
            setToolTip(labels[i], forSegment: i)
        }
        if let cell = cell as? WorkbenchTabCell {
            cell.labels = labels
            cell.identifiers = identifiers
            cell.details = []
        }
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !tracking, let source = window, source === event.window else { return }
        let version = generation
        let initialBounds = bounds
        NotificationCenter.default.addObserver(self, selector: #selector(abandonTracking),
                                               name: NSWindow.didResignKeyNotification, object: source)
        defer { NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: source) }
        tracking = true
        super.mouseDown(with: event)
        tracking = false
        guard version == generation, source === window, source.isKeyWindow, initialBounds == bounds, !isHiddenOrHasHiddenAncestor else { synchronize(); return }
        if isEnabled, snapshot?.enabled.contains(selectedSegment) == true, selectedSegment != snapshot?.selected {
            source.makeFirstResponder(self)
        }
        commit(selectedSegment)
    }
    @objc private func abandonTracking() { generation &+= 1 }
    override func cancelOperation(_ sender: Any?) {
        if tracking { abandonTracking() } else { super.cancelOperation(sender) }
    }
    func synchronize() {
        guard !tracking, let snapshot, selectedSegment != snapshot.selected else { return }
        // Deselecting an item alone leaves selectedSegment pointing at its old index.
        selectedSegment = snapshot.selected
    }
    @objc func activated(_ sender: NSSegmentedControl) {
        if !tracking { commit(selectedSegment) }
    }
    private func commit(_ index: Int) {
        guard let snapshot, isEnabled, snapshot.interactive, snapshot.enabled.contains(index),
              index != snapshot.selected else { synchronize(); return }
        #if DEBUG
        WorkbenchCategoryUpdateProbe.beginCommit()
        #endif
        submit?(index)
        #if DEBUG
        WorkbenchCategoryUpdateProbe.phase("owner-returned")
        #endif
        // A guard at the owner may reject an otherwise valid selection.
        DispatchQueue.main.async { [weak self] in self?.synchronize() }
    }
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.option,.command,.control,.shift]).isEmpty,
              event.keyCode == 123 || event.keyCode == 124, isEnabled,
              let snapshot, snapshot.interactive, segmentCount > 0 else { super.keyDown(with: event); return }
        let delta = event.keyCode == 124 ? 1 : -1
        var i = selectedSegment
        for _ in 0..<segmentCount {
            i += delta
            if wraps { i = (i + segmentCount) % segmentCount }
            guard (0..<segmentCount).contains(i) else { break }
            if snapshot.enabled.contains(i) { selectedSegment = i; commit(i); break }
        }
    }
}

private struct NativeTabHost: NSViewRepresentable {
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchMenuContext) private var menuOwner
    @Environment(\.workbenchHelpStore) private var helpStore
    let featureIDs: [String]?
    let title: String
    let labels: [String]
    let icons: [String]
    let identifiers: [String]
    let contextValue: WorkbenchNativeTabs.Context
    let wraps: Bool
    let pointSize: CGFloat
    let height: CGFloat
    let submit: (Int) -> Void

    func makeNSView(context: Context) -> WorkbenchNativeTabs {
        let ns = WorkbenchNativeTabs(frame: .zero)
        ns.cell = WorkbenchTabCell()
        ns.focusRingType = .none
        if #available(macOS 27.0, *) { ns.role = .tabs }
        ns.borderShape = .capsule
        ns.trackingMode = .selectOne
        ns.segmentDistribution = .fillEqually
        ns.target = ns
        ns.action = #selector(WorkbenchNativeTabs.activated(_:))
        ns.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return ns
    }
    func updateNSView(_ ns: WorkbenchNativeTabs, context: Context) {
        ns.submit = submit
        ns.snapshot = contextValue
        ns.wraps = wraps
        ns.setAccessibilityLabel(title)
        ns.update(labels, icons: icons, identifiers: identifiers, pointSize: pointSize)
        if ns.isEnabled != contextValue.interactive { ns.isEnabled = contextValue.interactive }
        for i in labels.indices where ns.isEnabled(forSegment: i) != contextValue.enabled.contains(i) {
            ns.setEnabled(contextValue.enabled.contains(i), forSegment: i)
        }
        if let featureIDs {
            ns.installHelp(featureIDs.map { ($0, WorkbenchFeatures.purpose($0, language: language)) },
                           labels: labels, action: consistencyText(language, "help.open"), owner: menuOwner, store: helpStore)
        }
        ns.synchronize()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WorkbenchNativeTabs, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: height)
    }
    static func dismantleNSView(_ view: WorkbenchNativeTabs, coordinator: ()) {
        view.clearHelp(); view.snapshot = nil; view.submit = nil
    }
}
struct WorkbenchGlassSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [(Value, String)]
    var featureIDs: [String]? = nil
    var identifiers: [String]? = nil
    var owner: AnyHashable? = nil
    var standard = false
    var trackThickness: CGFloat? = nil
    var compactNavigation = false
    var unavailable: Set<Value> = []
    var minimumItemLength: CGFloat = 0
    var symbols = [String]()
    var alwaysIcons = false
    var wraps = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.workbenchContentVisible) private var visible
    @Environment(\.chatDisplayPreferences) private var preferences

    private var pointSize: CGFloat { CGFloat(preferences.textPointSize) }
    private var height: CGFloat { max(trackThickness ?? (standard ? 44 : 32), ceil(pointSize * 2)) }
    private var compactSymbols: [String] {
        if !symbols.isEmpty { return symbols }
        if compactNavigation { return ["text.alignleft", "photo", "film", "waveform"] }
        return []
    }
    var body: some View {
        let selected = choices.firstIndex { $0.0 == selection } ?? -1
        let eligible = Set(choices.indices.filter { !unavailable.contains(choices[$0].0) })
        let values = choices.map { AnyHashable($0.0) }
        let font = NSFont.systemFont(ofSize: pointSize, weight: .medium)
        let maxText = choices.map { ($0.1 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let wanted = max(minimumItemLength, ceil(maxText) + 17) * CGFloat(choices.count)
        GeometryReader { proxy in
            let icons = alwaysIcons || proxy.size.width < wanted ? compactSymbols : []
            NativeTabHost(featureIDs: featureIDs, title: title, labels: choices.map(\.1), icons: icons, identifiers: identifiers ?? [],
                          contextValue: .init(owner: owner, values: values, enabled: eligible, selected: selected,
                                              interactive: enabled && visible), wraps: wraps,
                          pointSize: pointSize, height: height) { i in
                guard enabled && visible, eligible.contains(i), choices.indices.contains(i),
                      (!choices.indices.contains(selected) || selection == choices[selected].0), selection != choices[i].0 else { return }
                selection = choices[i].0
            }
            .frame(width: proxy.size.width, height: height)
        }
        .frame(minWidth: minimumItemLength * CGFloat(choices.count), maxWidth: .infinity)
        .frame(height: height)
    }
}
