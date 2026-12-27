import AppKit
import SwiftUI

/// Explicit command values. Presentation refreshes never redirect a captured action.
@MainActor package struct WorkbenchPopupItem {
    package enum Role { case normal, destructive }
    package var id: String
    package var title: String
    package var symbol: String? = nil
    package var role = Role.normal
    package var shortcut: String? = nil
    package var help: String? = nil
    package var accessibilityID: String? = nil
    package var enabled = true
    package var checked = false
    package var separator = false
    package var keepsOpen = false
    package var children: [WorkbenchPopupItem] = []
    package var isCurrent: () -> Bool = { true }
    package var action: (() -> Void)? = nil
    package init(id: String, title: String, symbol: String? = nil, role: Role = Role.normal,
                 shortcut: String? = nil, help: String? = nil, accessibilityID: String? = nil,
                 enabled: Bool = true, checked: Bool = false, separator: Bool = false, keepsOpen: Bool = false,
                 children: [WorkbenchPopupItem] = [], isCurrent: @escaping () -> Bool = { true },
                 action: (() -> Void)? = nil) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.role = role
        self.shortcut = shortcut
        self.help = help
        self.accessibilityID = accessibilityID
        self.enabled = enabled
        self.checked = checked
        self.separator = separator
        self.keepsOpen = keepsOpen
        self.children = children
        self.isCurrent = isCurrent
        self.action = action
    }
}
@MainActor package struct WorkbenchPopupStyle {
    package let owner: WorkbenchBackgroundOwner?
    package let palette: WorkbenchPalette
    package let strength: Double
    package let drawsGlass: Bool
    package let legacyFill: NSColor?
    package let readability: WorkbenchReadabilitySettings
    package var nativeGlass = false
    package var tintOpacity = WorkbenchDesign.Glass.tint
    package var backingOpacity = 1 - WorkbenchDesign.Glass.transparency
    package var pointSize: CGFloat = WorkbenchDesign.Font.body
    package var colorScheme: ColorScheme = .light
    package var increasedContrast = false
    package var appearanceName: NSAppearance.Name {
        if increasedContrast {
            return colorScheme == .dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
        }
        return colorScheme == .dark ? .darkAqua : .aqua
    }
    package var foreground: NSColor { NSColor(palette.foregroundColor) }
    package var accent: NSColor { NSColor(palette.accentColor) }
    package var nativeTint: NSColor { NSColor(palette.canvasColor).withAlphaComponent(tintOpacity) }
    package static func resolved(owner: WorkbenchBackgroundOwner?, preferences: ChatDisplayPreferences,
                         scheme: ColorScheme, reduceMotion: Bool, reduceTransparency: Bool,
                         increasedContrast: Bool) -> Self {
        let active = owner?.presentationState.map {
            WorkbenchGlassPreview.forOwner($0).applying(to: preferences)
        } ?? preferences
        let value = WorkbenchResolvedAppearance(preferences: active, scheme: scheme,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, increasedContrast: increasedContrast)
        return .init(owner: owner, palette: value.palette, strength: 0,
            drawsGlass: value.nativeGlass, legacyFill: value.legacyBlend.map { NSColor(value.palette.panelFill(canvasBlend: $0)) },
            readability: value.readability, nativeGlass: value.nativeGlass, tintOpacity: value.nativeTintOpacity,
            backingOpacity: value.backingOpacity,
            pointSize: CGFloat(preferences.textPointSize), colorScheme: value.scheme, increasedContrast: value.increasedContrast)
    }
    package init(owner: WorkbenchBackgroundOwner? = nil, palette: WorkbenchPalette, strength: Double,
                 drawsGlass: Bool, legacyFill: NSColor? = nil, readability: WorkbenchReadabilitySettings,
                 nativeGlass: Bool = false, tintOpacity: Double = WorkbenchDesign.Glass.tint,
                 backingOpacity: Double = 1 - WorkbenchDesign.Glass.transparency,
                 pointSize: CGFloat = WorkbenchDesign.Font.body, colorScheme: ColorScheme = .light,
                 increasedContrast: Bool = false) {
        self.owner = owner
        self.palette = palette
        self.strength = strength
        self.drawsGlass = drawsGlass
        self.legacyFill = legacyFill
        self.readability = readability
        self.nativeGlass = nativeGlass
        self.tintOpacity = tintOpacity
        self.backingOpacity = backingOpacity
        self.pointSize = pointSize
        self.colorScheme = colorScheme
        self.increasedContrast = increasedContrast
    }
}
@MainActor private final class WorkbenchPopupEntry {
    let captured: WorkbenchPopupItem
    let children: [WorkbenchPopupEntry]
    var display: WorkbenchPopupItem
    init(_ item: WorkbenchPopupItem) { captured = item; display = item; children = item.children.map(Self.init) }
    var eligible: Bool { !captured.separator && display.enabled && (!children.isEmpty || captured.action != nil) }
    func refresh(_ fresh: WorkbenchPopupItem?) {
        guard let fresh else { display.enabled = false; children.forEach { $0.refresh(nil) }; return }
        display.title = fresh.title; display.symbol = fresh.symbol; display.shortcut = fresh.shortcut
        display.help = fresh.help; display.checked = fresh.checked; display.enabled = captured.enabled && fresh.enabled
        let values = Dictionary(uniqueKeysWithValues: fresh.children.map { ($0.id, $0) })
        for child in children { child.refresh(values[child.captured.id]) }
    }
}
@MainActor private final class WorkbenchPopupRow: NSButton {
    let entry: WorkbenchPopupEntry
    weak var popup: WorkbenchPopupOverlay?
    let depth: Int
    let index: Int
    var menuHighlighted = false { didSet { needsDisplay = true } }
    var foreground = NSColor.labelColor
    var secondary = NSColor.secondaryLabelColor
    var pointSize: CGFloat = WorkbenchDesign.Font.body
    private var tracking: NSTrackingArea?
    private var pointerInside = false
    private var trackingPointer = false
    private let shape = WorkbenchControlShape.block
    private var rowPath: Path { shape.path(in: bounds) }
    init(entry: WorkbenchPopupEntry, depth: Int, index: Int) {
        self.entry = entry; self.depth = depth; self.index = index
        super.init(frame: .zero)
        isBordered = false; focusRingType = .none; target = self; action = #selector(pressed)
        setAccessibilityRole(.menuItem); setAccessibilityIdentifier(entry.captured.accessibilityID ?? entry.captured.id); refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard rowPath.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }
    func refresh() {
        title = entry.display.title; isEnabled = entry.eligible
        toolTip = [entry.display.title, entry.display.help].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityLabel(title); setAccessibilityValue(entry.display.checked ? NSNumber(value: true) : nil)
        setAccessibilityHelp([entry.display.help, entry.display.shortcut].compactMap { $0 }.joined(separator: "; ")); needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let inside = rowPath.contains(convert(event.locationInWindow, from: nil))
        guard inside != pointerInside else { return }
        pointerInside = inside
        if inside { popup?.hover(depth: depth, index: index) }
    }
    override func mouseExited(with event: NSEvent) { pointerInside = false }
    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        trackingPointer = true
        defer { trackingPointer = false }
        super.mouseDown(with: event)
    }
    @objc private func pressed() {
        if trackingPointer, let event = NSApp.currentEvent, event.type == .leftMouseUp, event.window === window,
           !rowPath.contains(convert(event.locationInWindow, from: nil)) { return }
        popup?.activate(depth: depth, index: index)
    }
    var reservesIcon = false
    private var labelStart: CGFloat { reservesIcon ? WorkbenchDesign.Menu.leadingLabelWithIcon : WorkbenchDesign.Menu.rowInset }
    private var titleAttributes: [NSAttributedString.Key: Any] { [.font: NSFont.systemFont(ofSize: pointSize)] }
    private var titleDrawingOptions: NSString.DrawingOptions { [.usesLineFragmentOrigin, .usesFontLeading] }
    private func measureTitle(width: CGFloat) -> CGSize {
        let rect = (entry.display.title as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: titleDrawingOptions, attributes: titleAttributes)
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }
    private var trailingSymbol: String? {
        if !entry.children.isEmpty { return "chevron.right" }
        return entry.display.checked ? "checkmark" : nil
    }
    private var accessoryWidth: CGFloat {
        let shortcut = entry.display.shortcut ?? ""
        let width = (shortcut as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: pointSize * WorkbenchDesign.Font.caption / WorkbenchDesign.Font.body)]).width
        return (trailingSymbol == nil ? 0 : WorkbenchDesign.Menu.accessorySlot) + (shortcut.isEmpty ? 0 : ceil(width) + WorkbenchDesign.Menu.labelGap)
    }
    var preferredWidth: CGFloat {
        labelStart + measureTitle(width: .greatestFiniteMagnitude).width + accessoryWidth + WorkbenchDesign.Menu.rowInset
    }
    private func titleSize(width: CGFloat) -> CGSize {
        let available = max(1, width - labelStart - accessoryWidth - WorkbenchDesign.Menu.rowInset)
        return CGSize(width: available, height: measureTitle(width: available).height)
    }
    func height(for width: CGFloat) -> CGFloat { max(WorkbenchSurfaceMetrics.menuRowHeight, titleSize(width: width).height + WorkbenchDesign.Menu.rowVerticalPadding) }
    private func drawSymbol(_ name: String, size: CGFloat, x: CGFloat, color: NSColor) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(paletteColors: [color]))
        let icon = image.withSymbolConfiguration(configuration) ?? image
        guard icon.size.width > 0, icon.size.height > 0 else { return }
        let scale = size / max(icon.size.width, icon.size.height)
        let width = icon.size.width * scale, height = icon.size.height * scale
        icon.draw(in: NSRect(x: x + (size - width) / 2, y: bounds.midY - height / 2, width: width, height: height))
    }
    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = entry.eligible ? 1 : WorkbenchDesign.Ink.disabled
        if let context = NSGraphicsContext.current?.cgContext {
            let path = rowPath.cgPath
            if entry.display.checked {
                context.setFillColor(foreground.withAlphaComponent(WorkbenchDesign.Ink.listSelected * alpha).cgColor)
                context.addPath(path); context.fillPath()
            }
            if entry.eligible && (menuHighlighted || isHighlighted) {
                let fill = isHighlighted ? WorkbenchDesign.Ink.buttonPressed : WorkbenchDesign.Ink.menuHover
                context.setFillColor(foreground.withAlphaComponent(fill).cgColor)
                context.addPath(path); context.fillPath()
                if menuHighlighted {
                    let lineWidth = WorkbenchDesign.Stroke.hairline
                    context.setStrokeColor(foreground.withAlphaComponent(WorkbenchDesign.Ink.buttonPressed).cgColor)
                    context.setLineWidth(lineWidth)
                    context.addPath(shape.inset(by: lineWidth / 2).path(in: bounds).cgPath)
                    context.strokePath()
                }
            }
        }
        let ink = (entry.display.role == .destructive ? NSColor.systemRed : foreground).withAlphaComponent(alpha)
        let quiet = secondary.withAlphaComponent(alpha)
        if let symbol = entry.display.symbol { drawSymbol(symbol, size: WorkbenchDesign.Menu.rowIcon, x: WorkbenchDesign.Menu.rowInset, color: ink) }
        let size = titleSize(width: bounds.width)
        (entry.display.title as NSString).draw(with: NSRect(x: labelStart, y: (bounds.height - size.height)/2,
            width: size.width, height: size.height), options: titleDrawingOptions,
            attributes: titleAttributes.merging([.foregroundColor: ink]) { _, value in value })
        var end = bounds.maxX - WorkbenchDesign.Menu.rowInset
        if let symbol = trailingSymbol {
            let side: CGFloat = symbol == "checkmark" ? WorkbenchDesign.Menu.checkmark : WorkbenchDesign.Menu.disclosure
            drawSymbol(symbol, size: side, x: end - side, color: quiet); end -= WorkbenchDesign.Menu.accessorySlot
        }
        if let shortcut = entry.display.shortcut {
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: pointSize * WorkbenchDesign.Font.caption / WorkbenchDesign.Font.body), .foregroundColor: quiet]
            let extent = (shortcut as NSString).size(withAttributes: attributes)
            (shortcut as NSString).draw(at: NSPoint(x: end - extent.width, y: (bounds.height - extent.height)/2), withAttributes: attributes)
        }
    }
}
private final class WorkbenchPopupDocument: NSView { override var isFlipped: Bool { true } }
@MainActor private final class WorkbenchPopupPane: NSView {
    let entries: [WorkbenchPopupEntry]
    let glass = WorkbenchBackgroundNSView()
    let nativeGlass = NSGlassEffectView()
    let foreground = WorkbenchPopupDocument()
    private var usesNativeGlass = false
    let scroll = NSScrollView()
    let document = WorkbenchPopupDocument()
    var rows: [WorkbenchPopupRow?] = []
    var separators: [Int: NSBox] = [:]
    var focused: Int?
    weak var parentRow: WorkbenchPopupRow?
    init(entries: [WorkbenchPopupEntry], depth: Int, style: WorkbenchPopupStyle, popup: WorkbenchPopupOverlay) {
        self.entries = entries; super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = WorkbenchSurfaceMetrics.menuRadius; layer?.masksToBounds = false
        layer?.cornerCurve = .continuous
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(depth == 0 ? "workbench-menu-surface" : "workbench-menu-surface-\(depth)")
        glass.setAccessibilityElement(false)
        nativeGlass.cornerRadius = WorkbenchSurfaceMetrics.menuRadius; nativeGlass.style = .regular
        nativeGlass.setAccessibilityElement(false); foreground.setAccessibilityElement(false)
        addSubview(nativeGlass); nativeGlass.contentView = foreground
        scroll.drawsBackground = false; scroll.contentView.drawsBackground = false; scroll.borderType = .noBorder
        scroll.documentView = document
        document.setAccessibilityElement(false); foreground.addSubview(scroll)
        foreground.addSubview(glass, positioned: .below, relativeTo: scroll)
        for (i,entry) in entries.enumerated() {
            if entry.captured.separator { let line = NSBox(); line.boxType = .custom; line.borderType = .noBorder; document.addSubview(line); separators[i] = line; rows.append(nil) }
            else { let row = WorkbenchPopupRow(entry: entry, depth: depth, index: i); row.popup = popup; document.addSubview(row); rows.append(row) }
        }
        apply(style)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
    override var isFlipped: Bool { true }
    func documentHeight(width: CGFloat) -> CGFloat {
        rows.reduce(0) { $0 + ($1?.height(for: width) ?? WorkbenchDesign.Menu.separatorHeight) }
    }
    var proposedWidth: CGFloat {
        min(WorkbenchDesign.Menu.maxWidth, max(WorkbenchDesign.Menu.minWidth, (rows.compactMap { $0?.preferredWidth }.max() ?? 0) + 2 * WorkbenchSurfaceMetrics.menuPadding))
    }
    func apply(_ style: WorkbenchPopupStyle) {
        if glass.owner !== style.owner || usesNativeGlass != style.nativeGlass { detach() }
        usesNativeGlass = style.nativeGlass
        layer?.masksToBounds = !usesNativeGlass
        nativeGlass.isHidden = !usesNativeGlass
        nativeGlass.tintColor = style.nativeTint
        glass.owner = style.owner; glass.palette = style.palette; glass.strength = style.strength
        glass.readabilityOnly = usesNativeGlass; glass.drawsGlass = style.drawsGlass
        glass.isCanvas = false; glass.surfaceRole = .popup; glass.surfaceGroup = "popup-\(ObjectIdentifier(self))"; glass.readability = style.readability
        glass.contour = { rect, inset in
            RoundedRectangle(cornerRadius: WorkbenchSurfaceMetrics.menuRadius, style: .continuous)
                .inset(by: inset).path(in: rect).cgPath
        }
        if usesNativeGlass {
            if nativeGlass.contentView !== foreground { nativeGlass.contentView = foreground }
            glass.isHidden = !style.readability.enabled || style.readability.amount == 0
            // The pane owns the same continuous corner radius as its glass subview.
            layer?.backgroundColor = NSColor(style.palette.panelColor).withAlphaComponent(style.backingOpacity).cgColor
            layer?.borderWidth = 0
        } else {
            if foreground.superview !== self { nativeGlass.contentView = nil; addSubview(foreground) }
            glass.isHidden = style.legacyFill != nil; layer?.backgroundColor = style.legacyFill?.cgColor
            layer?.borderWidth = 0
        }
        style.owner?.surfaces.add(glass); glass.needsDisplay = true
        for line in separators.values { line.fillColor = style.foreground.withAlphaComponent(WorkbenchDesign.Ink.menuSeparator) }
        let reservesIcon = entries.contains { !$0.captured.separator && $0.display.symbol != nil }
        for row in rows.compactMap({ $0 }) {
            row.reservesIcon = reservesIcon
            row.foreground = style.foreground; row.secondary = NSColor(style.palette.secondaryColor)
            row.pointSize = style.pointSize; row.refresh()
        }
        needsLayout = true
    }
    func detach() { glass.owner?.readability.remove(glass); glass.owner?.surfaces.remove(glass); glass.owner = nil }
    override func layout() {
        super.layout()
        glass.frame = bounds; nativeGlass.frame = bounds; foreground.frame = bounds
        let viewport = bounds.insetBy(dx: WorkbenchSurfaceMetrics.menuPadding, dy: WorkbenchSurfaceMetrics.menuPadding)
        scroll.frame = viewport
        // Decide overflow at the full row width before a legacy scrollbar takes space.
        let needsScroller = documentHeight(width: max(1, viewport.width)) > viewport.height
        if scroll.hasVerticalScroller != needsScroller { scroll.hasVerticalScroller = needsScroller }
        scroll.tile()
        let width = scroll.contentSize.width
        document.frame = .init(x: 0, y: 0, width: width, height: documentHeight(width: width))
        var y: CGFloat = 0
        for i in entries.indices {
            if entries[i].captured.separator { separators[i]?.frame = .init(x: WorkbenchDesign.Menu.rowInset, y: y+WorkbenchDesign.Menu.separatorInset, width: max(0,width-WorkbenchDesign.Menu.separatorHorizontalPadding), height: WorkbenchDesign.Stroke.hairline); y += WorkbenchDesign.Menu.separatorHeight }
            else if let row = rows[i] { let height = row.height(for: width); row.frame = .init(x: 0, y: y, width: width, height: height); y += height }
        }
        glass.owner?.readability.update(glass)
    }
    func focus(_ index: Int?) {
        focused = index
        for i in rows.indices { rows[i]?.menuHighlighted = i == index }
        if let index, let row = rows[index] { document.scrollToVisible(row.frame); NSAccessibility.post(element: row, notification: .focusedUIElementChanged) }
    }
}
@MainActor package final class WorkbenchPopupFocus {
    fileprivate private(set) weak var window: NSWindow?
    private weak var view: NSView?
    private var fieldEditor = false
    private var selection: [NSValue] = []

    package init(in window: NSWindow, capture: Bool = true) {
        self.window = window
        guard capture, window.isKeyWindow, let responder = window.firstResponder as? NSView,
              responder.window === window else { return }
        if let editor = responder as? NSTextView {
            fieldEditor = editor.isFieldEditor
            selection = editor.selectedRanges
            // A window's field editor can be detached or lent to another control.
            view = fieldEditor ? Self.editorOwner(of: editor) : editor
        } else {
            view = responder
        }
    }

    fileprivate static func editorOwner(of editor: NSTextView) -> NSControl? {
        if let owner = editor.delegate as? NSControl, owner.currentEditor() === editor { return owner }
        var ancestor = editor.superview
        while let candidate = ancestor {
            if let control = candidate as? NSControl, control.currentEditor() === editor { return control }
            ancestor = candidate.superview
        }
        return nil
    }

    fileprivate func restore(in window: NSWindow) -> NSView? {
        guard self.window === window, window.isKeyWindow, let view, view.window === window,
              !view.isHiddenOrHasHiddenAncestor, view.acceptsFirstResponder,
              (view as? NSControl)?.isEnabled != false else { return nil }
        if let field = view as? NSTextField, !field.isEditable && !field.isSelectable { return nil }
        guard window.makeFirstResponder(view) else { return nil }

        if fieldEditor, window.firstResponder === view, (view as? NSControl)?.currentEditor() == nil {
            (view as? NSTextField)?.selectText(nil)
        }
        let editor = fieldEditor ? (view as? NSControl)?.currentEditor() as? NSTextView : view as? NSTextView
        if let editor, editor.window === window, window.firstResponder === editor {
            let length = (editor.string as NSString).length
            if !selection.isEmpty, selection.allSatisfy({ value in
                let range = value.rangeValue
                return range.location <= length && range.length <= length - range.location
            }) {
                editor.selectedRanges = selection
            }
            return editor
        }
        return window.firstResponder === view ? view : nil
    }
}

/// One application-local observer, enabled lazily and scoped to windows with menu anchors.
/// Each window's anchors share a registration, and the monitor leaves dispatch untouched.
@MainActor package final class WorkbenchMenuPointerFocus {
    private static let windows = NSMapTable<NSWindow, WorkbenchMenuPointerFocus>.weakToWeakObjects()
    private static weak var active: WorkbenchMenuPointerFocus?
    private static var monitor: Any?

    private struct Press {
        let down: NSEvent
        let focus: WorkbenchPopupFocus
        var up: NSEvent?
    }
    private var press: Press?

    package static func observe(_ window: NSWindow) -> WorkbenchMenuPointerFocus {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .keyDown
            ]) { event in
                observe(event)
                return event
            }
        }
        if let existing = windows.object(forKey: window) { return existing }
        let registration = WorkbenchMenuPointerFocus()
        windows.setObject(registration, forKey: window)
        return registration
    }

    private static func observe(_ event: NSEvent) {
        switch event.type {
        case .leftMouseUp, .rightMouseUp:
            guard let window = event.window, let active, let press = active.press,
                  press.up == nil, press.focus.window === window, press.down.buttonNumber == event.buttonNumber else {
                active?.press = nil
                return
            }
            active.press?.up = event
        default:
            active?.press = nil
            active = nil
            guard event.type == .leftMouseDown || event.type == .rightMouseDown,
                  let window = event.window, let registration = windows.object(forKey: window) else { return }
            registration.press = Press(down: event, focus: WorkbenchPopupOverlay.currentFocus(in: window))
            active = registration
        }
    }

    fileprivate static func consume(from trigger: NSView, in window: NSWindow, event: NSEvent) -> WorkbenchPopupFocus? {
        guard event.window === window, let active, let press = active.press, press.focus.window === window,
              trigger.visibleRect.contains(trigger.convert(press.down.locationInWindow, from: nil)) else { return nil }
        let phase = press.up ?? press.down
        let sameEvent = phase.type == event.type && phase.eventNumber == event.eventNumber && phase.timestamp == event.timestamp
        // A native tracking loop may take mouse-up without sending it to the local monitor.
        let downNumber = press.down.cgEvent?.getIntegerValueField(.mouseEventNumber)
        let trackingMouseUp = press.up == nil && event.type == .leftMouseUp && press.down.type == .leftMouseDown
            && event.timestamp >= press.down.timestamp && downNumber != nil && downNumber != 0
            && event.cgEvent?.getIntegerValueField(.mouseEventNumber) == downNumber
        guard sameEvent || trackingMouseUp else { return nil }
        active.press = nil
        return press.focus
    }
}

@MainActor package final class WorkbenchPopupOverlay: NSView {
    private static let opened = NSMapTable<NSWindow, WorkbenchPopupOverlay>.weakToWeakObjects()
    package static func dismissForNewPanel(on window: NSWindow) {
        // The panel captures focus next. Hand it the editor, not a detached menu.
        opened.object(forKey: window)?.cancel()
    }
    package static func isPresented(on window: NSWindow) -> Bool {
        guard let popup = opened.object(forKey: window) else { return false }
        return !popup.closed && popup.window === window && popup.superview != nil
    }
    package let contextID: AnyHashable
    private let entries: [WorkbenchPopupEntry]
    private let validContext: () -> Bool
    private let didClose: () -> Void
    private let previousFocus: WorkbenchPopupFocus
    private let restoreKeyboardTrigger: (() -> Void)?
    private weak var trigger: NSView?
    private weak var presentationWindow: NSWindow?
    private var style: WorkbenchPopupStyle
    private var panes: [WorkbenchPopupPane] = []
    private var activeDepth = 0
    private var closed = false
    private var activationPending = false
    private var dismissOnMouseUp = false
    private var typed = ""
    private var typedAt: TimeInterval = 0
    package override var isFlipped: Bool { true }
    package override var acceptsFirstResponder: Bool { true }
    package override var isOpaque: Bool { false }
    private init(trigger: NSView, contextID: AnyHashable, title: String, items: [WorkbenchPopupItem], style: WorkbenchPopupStyle, validContext: @escaping () -> Bool, previousFocus: WorkbenchPopupFocus, restoreKeyboardTrigger: (() -> Void)?, didClose: @escaping () -> Void) {
        self.trigger = trigger; self.contextID = contextID; entries = items.map(WorkbenchPopupEntry.init)
        self.style = style; self.validContext = validContext; self.didClose = didClose
        self.previousFocus = previousFocus; self.restoreKeyboardTrigger = restoreKeyboardTrigger
        super.init(frame: .zero)
        // This sibling leaves the SwiftUI environment; carry its source appearance
        // with the text palette, without changing the window or other content.
        appearance = NSAppearance(named: style.appearanceName)
        // The event receiver is transparent; only individual panes draw glass.
        wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        setAccessibilityRole(.menu); setAccessibilityLabel(title)
    }
    package required init?(coder: NSCoder) { fatalError("init(coder:)") }
    private static func unique(_ items: [WorkbenchPopupItem]) -> Bool { Set(items.map(\.id)).count == items.count && items.allSatisfy { unique($0.children) } }
    fileprivate static func currentFocus(in window: NSWindow) -> WorkbenchPopupFocus {
        if let popup = window.firstResponder as? WorkbenchPopupOverlay,
           popup.presentationWindow === window { return popup.previousFocus }
        return WorkbenchPopupFocus(in: window)
    }

    package static func focusBeforeOpening(from trigger: NSView, in window: NSWindow, event: NSEvent?) -> WorkbenchPopupFocus {
        guard let event, event.window === window else { return currentFocus(in: window) }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            // An unmatched pointer action cannot safely use focus read during mouse-up.
            return WorkbenchMenuPointerFocus.consume(from: trigger, in: window, event: event)
                ?? WorkbenchPopupFocus(in: window, capture: false)
        default:
            return currentFocus(in: window)
        }
    }

    package static func present(from trigger: NSView, contextID: AnyHashable, title: String, items: [WorkbenchPopupItem], style: WorkbenchPopupStyle, validContext: @escaping () -> Bool, previousFocus: WorkbenchPopupFocus? = nil, restoreKeyboardTrigger: (() -> Void)? = nil, didClose: @escaping () -> Void = {}) -> WorkbenchPopupOverlay? {
        guard validContext(), unique(items), !items.isEmpty, let window = trigger.window,
              let content = window.contentView, let container = content.superview,
              !trigger.isHiddenOrHasHiddenAncestor else { return nil }
        if let owner = style.owner { guard owner.root?.window === window else { return nil } }
        let panel = WorkbenchChildPanels.frontmostSurface(on: window)
        if let panel, !trigger.isDescendant(of: panel) { return nil }
        let focus = previousFocus ?? focusBeforeOpening(from: trigger, in: window, event: NSApp.currentEvent)
        guard focus.window === window else { return nil }
        opened.object(forKey: window)?.cancel(restoreFocus: false)
        let popup = WorkbenchPopupOverlay(trigger: trigger, contextID: contextID, title: title, items: items, style: style, validContext: validContext, previousFocus: focus, restoreKeyboardTrigger: restoreKeyboardTrigger, didClose: didClose)
        popup.presentationWindow = window
        popup.autoresizingMask = [.width, .height]
        if let panel {
            // The panel's full-window AppKit backdrop owns its SwiftUI host.
            // Mount the menu beside that host so a child content update preserves it.
            popup.frame = panel.bounds
            panel.addSubview(popup, positioned: .above, relativeTo: nil)
        } else if let layer = WorkbenchChildPanels.panelContainer(on: window), layer !== content {
            popup.frame = layer.bounds
            layer.addSubview(popup, positioned: .above, relativeTo: nil)
        } else {
            guard !WorkbenchChildPanels.isOwner(window) else { return nil }
            popup.frame = content.convert(content.bounds, to: container)
            container.addSubview(popup, positioned: .above, relativeTo: content)
        }
        opened.setObject(popup, forKey: window); popup.addPane(popup.entries, parent: nil)
        ScrollOverlayRegistration.presentationChanged(on: window)
        guard window.makeFirstResponder(popup) else { popup.cancel(restoreFocus: false); return nil }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] { NotificationCenter.default.addObserver(popup, selector: #selector(windowUnavailable), name: name, object: window) }
        NotificationCenter.default.addObserver(popup, selector: #selector(windowUnavailable), name: NSApplication.didResignActiveNotification, object: NSApp)
        popup.focusInitial(depth: 0); return popup
    }
    package func update(contextID: AnyHashable, title: String, items: [WorkbenchPopupItem], style next: WorkbenchPopupStyle) {
        guard !closed else { return }
        guard self.contextID == contextID, validContext(), style.owner === next.owner, Self.unique(items) else { cancel(restoreFocus: false); return }
        style = next; appearance = NSAppearance(named: next.appearanceName); setAccessibilityLabel(title)
        let fresh = Dictionary(uniqueKeysWithValues: items.map { ($0.id,$0) }); entries.forEach { $0.refresh(fresh[$0.captured.id]) }
        if let invalid = panes.indices.dropFirst().first(where: { panes[$0].parentRow?.entry.eligible != true }) { trim(to: invalid) }
        for pane in panes { pane.apply(next); if let i = pane.focused, !pane.entries[i].eligible { pane.focus(nil) } }
        needsLayout = true
    }
    package override func layout() {
        super.layout()
        guard let trigger, trigger.window === window else { cancel(restoreFocus: false); return }
        let area = presentationWindow.map { convert($0.contentLayoutRect, from: nil).intersection(bounds).insetBy(dx: 8,dy: 8) } ?? bounds
        guard area.width > 0, area.height > 0 else { return }
        for (depth,pane) in panes.enumerated() {
            let width = min(pane.proposedWidth, area.width)
            let padding = 2 * WorkbenchSurfaceMetrics.menuPadding
            let documentHeight = pane.documentHeight(width: max(1, width - padding)) + padding
            let height = min(documentHeight, area.height * WorkbenchDesign.Menu.maximumHeightFraction)
            let source = pane.parentRow ?? trigger
            let anchor = convert(source.bounds, from: source)
            let parent = depth > 0 ? panes[depth - 1].frame : nil
            pane.frame = Self.menuFrame(size: CGSize(width: width, height: height), anchor: anchor,
                                        parent: parent, area: area)
            pane.needsLayout = true; pane.layoutSubtreeIfNeeded()
        }
    }
    /// The overlay uses flipped window coordinates. A submenu aligns its surface to the parent row.
    package static func menuFrame(size: CGSize, anchor: CGRect, parent: CGRect?, area: CGRect) -> CGRect {
        let width = size.width
        var height = size.height
        var x: CGFloat, y: CGFloat
        if let parent {
            x = parent.maxX + WorkbenchDesign.Menu.submenuGap
            if x + width > area.maxX { x = parent.minX - width - WorkbenchDesign.Menu.submenuGap }
            y = anchor.minY
        } else {
            x = anchor.minX
            if x + width > area.maxX { x = anchor.maxX - width }
            let below = area.maxY - anchor.maxY - WorkbenchDesign.Menu.anchorGap
            let above = anchor.minY - area.minY - WorkbenchDesign.Menu.anchorGap
            let opensAbove = below < height && above > below
            let room = opensAbove ? above : below
            // A context target can span the window. Keep its menu usable even when neither
            // side has room for a complete row and its insets.
            if room >= WorkbenchSurfaceMetrics.menuRowHeight + 2 * WorkbenchSurfaceMetrics.menuPadding {
                height = min(height, room)
            }
            y = opensAbove ? anchor.minY - WorkbenchDesign.Menu.anchorGap - height : anchor.maxY + WorkbenchDesign.Menu.anchorGap
        }
        return CGRect(x: max(area.minX, min(x, area.maxX - width)),
                      y: max(area.minY, min(y, area.maxY - height)), width: width, height: height)
    }
    private func addPane(_ entries: [WorkbenchPopupEntry], parent: WorkbenchPopupRow?) {
        let pane = WorkbenchPopupPane(entries: entries, depth: panes.count, style: style, popup: self)
        pane.parentRow = parent; parent?.setAccessibilityExpanded(true); panes.append(pane); addSubview(pane); needsLayout = true; layoutSubtreeIfNeeded()
    }
    private func trim(to count: Int) {
        while panes.count > count { let pane = panes.removeLast(); pane.parentRow?.setAccessibilityExpanded(false); pane.detach(); pane.removeFromSuperview() }
        activeDepth = min(activeDepth,max(0,panes.count-1))
    }
    private func focusInitial(depth: Int) {
        guard panes.indices.contains(depth) else { return }
        activeDepth = depth; let pane = panes[depth]; pane.focus(pane.entries.firstIndex { $0.eligible && $0.display.checked } ?? pane.entries.firstIndex { $0.eligible })
    }
    fileprivate func hover(depth: Int, index: Int) {
        guard !closed, !activationPending, panes.indices.contains(depth), panes[depth].entries.indices.contains(index), panes[depth].entries[index].eligible else { return }
        activeDepth = depth; panes[depth].focus(index); showChildren(depth: depth,index:index,enter:false)
    }
    private func showChildren(depth: Int,index: Int,enter: Bool) {
        let pane = panes[depth], entry = panes[depth].entries[index]
        guard entry.eligible else { return }
        if panes.count > depth+1, panes[depth+1].parentRow === pane.rows[index] { if enter { focusInitial(depth:depth+1) }; return }
        trim(to:depth+1)
        guard !entry.children.isEmpty, let row = pane.rows[index] else { return }
        addPane(entry.children,parent:row); if enter { focusInitial(depth:depth+1) }
    }
    fileprivate func activate(depth: Int,index: Int) {
        guard !closed, !activationPending, validContext(), panes.indices.contains(depth), panes[depth].entries.indices.contains(index) else { return }
        let entry = panes[depth].entries[index]
        guard entry.eligible,entry.captured.isCurrent() else { return }
        for ancestor in panes.prefix(depth+1).dropFirst() { guard ancestor.parentRow?.entry.eligible == true, ancestor.parentRow?.entry.captured.isCurrent() == true else { cancel();return } }
        if !entry.children.isEmpty {
            panes[depth].focus(index)
            showChildren(depth:depth,index:index,enter:true)
            return
        }
        guard let action = entry.captured.action else { return }
        activationPending = true; let gate = validContext, current = entry.captured.isCurrent
        if entry.captured.keepsOpen {
            Task { @MainActor [weak self] in
                guard let self,!self.closed else { return }; self.activationPending = false
                guard gate(), current() else { self.cancel();return }; action()
            }
        } else {
            cancel()
            Task { @MainActor in guard gate(),current() else { return };action() }
        }
    }
    private func move(_ delta:Int) {
        guard panes.indices.contains(activeDepth) else { return };let pane = panes[activeDepth]
        let allowed = pane.entries.indices.filter { pane.entries[$0].eligible }; guard !allowed.isEmpty else { return }
        let old = pane.focused.flatMap { allowed.firstIndex(of:$0) }; let next = old.map { ($0+delta+allowed.count)%allowed.count } ?? (delta<0 ? allowed.count-1 : 0)
        trim(to:activeDepth+1);pane.focus(allowed[next])
    }
    package override func keyDown(with event:NSEvent) {
        guard !closed,validContext(),panes.indices.contains(activeDepth) else { cancel();return }
        if !event.modifierFlags.intersection([.command,.control]).isEmpty { super.keyDown(with:event);return }
        switch event.keyCode {
        case 53: if panes.count>1 { trim(to:panes.count-1);activeDepth=panes.count-1 } else { cancel() }
        case 48:
            let window = presentationWindow
            cancel()
            guard let window, window.isKeyWindow, !Self.isPresented(on: window) else { return }
            let backwards = event.modifierFlags.contains(.shift)
            if let view = window.firstResponder as? NSView, view.window === window {
                let editor = view as? NSTextView
                let field: NSView? = editor.flatMap { $0.isFieldEditor ? WorkbenchPopupFocus.editorOwner(of: $0) : nil }
                let origin = field ?? view
                if backwards { window.selectKeyView(preceding: origin) }
                else { window.selectKeyView(following: origin) }
            } else if window.firstResponder === window {
                if backwards { window.selectPreviousKeyView(nil) }
                else { window.selectNextKeyView(nil) }
            }
        case 125:move(1)
        case 126:move(-1)
        case 123:if activeDepth>0 { trim(to:activeDepth);activeDepth=panes.count-1 }
        case 124:if let index=panes[activeDepth].focused { showChildren(depth:activeDepth,index:index,enter:true) }
        case 36,76,49:
            // Opening a menu transfers first responder before a held activation
            // key stops repeating. Repeats must not execute its first command.
            guard !event.isARepeat else { return }
            if let index=panes[activeDepth].focused { activate(depth:activeDepth,index:index) }
        case 115:trim(to:activeDepth+1);panes[activeDepth].focus(panes[activeDepth].entries.firstIndex { $0.eligible })
        case 119:trim(to:activeDepth+1);panes[activeDepth].focus(panes[activeDepth].entries.lastIndex { $0.eligible })
        default:
            guard let text=event.charactersIgnoringModifiers,!text.isEmpty,text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { super.keyDown(with:event);return }
            let now=ProcessInfo.processInfo.systemUptime;if now-typedAt>0.8 { typed="" };typedAt=now
            typed += text.folding(options:[.caseInsensitive,.diacriticInsensitive],locale:.current)
            if let match=panes[activeDepth].entries.firstIndex(where:{ $0.eligible && $0.display.title.folding(options:[.caseInsensitive,.diacriticInsensitive],locale:.current).hasPrefix(typed) }) { trim(to:activeDepth+1); panes[activeDepth].focus(match) }
        }
    }
    package override func mouseDown(with event:NSEvent) { dismissOnMouseUp=true }
    package override func mouseUp(with event:NSEvent) { if dismissOnMouseUp { cancel() } }
    package override func rightMouseDown(with event:NSEvent) { dismissOnMouseUp=true }
    package override func rightMouseUp(with event:NSEvent) { if dismissOnMouseUp { cancel() } }
    package override func otherMouseDown(with event:NSEvent) { dismissOnMouseUp=true }
    package override func otherMouseUp(with event:NSEvent) { if dismissOnMouseUp { cancel() } }
    package override func scrollWheel(with event:NSEvent) {}
    @objc private func windowUnavailable(_ notification:Notification) { cancel(restoreFocus:false) }
    package func cancel(restoreFocus:Bool=true) {
        guard !closed else { return };closed=true;NotificationCenter.default.removeObserver(self)
        let window=presentationWindow
        if let window,Self.opened.object(forKey:window) === self { Self.opened.removeObject(forKey:window) }
        trim(to:0)
        var restored: NSView?
        if restoreFocus, validContext(), let window, self.window === window, window.isKeyWindow, window.firstResponder === self {
            restored = previousFocus.restore(in: window)
            if window.firstResponder === self { window.makeFirstResponder(nil) }
        }
        removeFromSuperview()
        if let window { ScrollOverlayRegistration.presentationChanged(on: window) }
        if let restoreKeyboardTrigger, let restored, let window, window.isKeyWindow,
           window.firstResponder === restored, let trigger, trigger.window === window, validContext() {
            restoreKeyboardTrigger()
        }
        didClose()
    }
    package override func viewDidMoveToWindow() { super.viewDidMoveToWindow();if window == nil && !closed { cancel(restoreFocus:false) } }
    isolated deinit { NotificationCenter.default.removeObserver(self) }
}
