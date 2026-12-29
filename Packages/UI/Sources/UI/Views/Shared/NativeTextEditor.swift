import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Keeps unfinished input-method text out of SwiftUI's authoritative-value
/// writeback. The caller owns the authoritative value.
struct NativeTextEditor: NSViewRepresentable {
    let value: String
    let editEpoch: UInt64
    let isEditable: Bool
    var accessibilityIdentifier: String = "text-sources-question"
    var accessibilityLabel: String? = nil
    let onEdit: (String) -> Void
    var pointSize: CGFloat? = nil
    var sendsOnReturn = false
    var alwaysSubmitCommandReturn = false
    var onSubmit: (() -> Void)? = nil
    var onFileDrop: (([URL]) -> Void)? = nil
    var onImagePromise: ((Result<[QuickDropFileRead], Error>) -> Bool)? = nil
    var onFileHover: ((Bool) -> Void)? = nil
    var onWebLinkHover: ((Bool) -> Void)? = nil
    var onCanvasDrop: (([WorkflowCanvasTransfer]) -> Void)? = nil
    // Opt-in for the chat composer. Other native editors keep their existing sizing.
    var contentHeight: ClosedRange<CGFloat>? = nil
    var transparentBackground = true
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var foregroundColor: NSColor? = nil
    var placeholder: String? = nil
    // An explicit click in the composer's surrounding whitespace, never a redraw.
    var focusRequest: UUID? = nil
    // A retained host can deliver an earlier value snapshot during a synchronous
    // controller update. This opt-in reads the same live SwiftUI draft at the
    // native update boundary; it introduces no second input or persistence owner.
    var liveValue: Binding<String>? = nil
    var monospaced: Bool = false

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.alwaysSubmitCommandReturn = alwaysSubmitCommandReturn
        return coordinator
    }

    func makeNSView(context: Context) -> NSScrollView {
        // Only submit/attachment composers opt in. Other question/system editors
        // keep NSTextView's normal text/paste/drag behavior.
        let editor: NSTextView = onFileDrop == nil && onCanvasDrop == nil && onSubmit == nil ? WorkbenchPlaceholderTextView() : FileDropTextView()
        editor.focusRingType = .none
        (editor as? FileDropTextView)?.onFileDrop = onFileDrop
        (editor as? FileDropTextView)?.onImagePromise = onImagePromise
        (editor as? FileDropTextView)?.onFileHover = onFileHover
        (editor as? FileDropTextView)?.onWebLinkHover = onWebLinkHover
        (editor as? FileDropTextView)?.onCanvasDrop = onCanvasDrop
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isSelectable = true
        let font = NSFont.preferredFont(forTextStyle: .body)
        editor.font = monospaced ? .monospacedSystemFont(ofSize: font.pointSize, weight: .regular) : font
        editor.textColor = .labelColor
        editor.backgroundColor = .textBackgroundColor
        editor.textContainerInset = NSSize(width: 6, height: 6)
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                    height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityIdentifier(accessibilityIdentifier)
        editor.setAccessibilityLabel(accessibilityLabel)
        editor.delegate = context.coordinator
        let scroll = contentHeight == nil ? NSScrollView() : ComposerTextScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        if contentHeight != nil {
            // AppKit owns overlay fade-out and follows changes to the user's
            // scrollbar preference. Never force overlay over “Always”.
            scroll.scrollerStyle = NSScroller.preferredScrollerStyle
            scroll.verticalScroller?.controlSize = .small
        }
        scroll.documentView = editor
        (scroll as? ComposerTextScrollView)?.acceptsWhitespaceInput = context.environment.isEnabled && isEditable
        context.coordinator.update(editor, value: liveValue?.wrappedValue ?? value, isEditable: isEditable, onEdit: onEdit,
            pointSize: pointSize, sendsOnReturn: sendsOnReturn, onSubmit: onSubmit)
        applyAppearance(scroll, editor: editor)
        return scroll
    }

    private func applyAppearance(_ scroll: NSScrollView, editor: NSTextView) {
        let color = foregroundColor ?? NSColor(preferences.resolvedAppearance.palette(for: scheme).foregroundColor)
        WorkbenchNativeTextAppearance.apply(scroll, editor: editor, color: color)
        scroll.drawsBackground = !transparentBackground
        editor.drawsBackground = !transparentBackground
        if let drop = editor as? WorkbenchPlaceholderTextView {
            drop.placeholder = placeholder
            drop.placeholderInk = placeholder != nil && (preferences.preferredColorScheme ?? scheme) == .light
                ? NSColor(preferences.resolvedAppearance.light.secondaryColor) : nil
        }
    }

    static func fittedHeight(text: String, font: NSFont, width: CGFloat,
                             range: ClosedRange<CGFloat>) -> CGFloat {
        // Match the native 6-point insets and default 5-point line-fragment padding.
        // This is a measurement only: no authoritative text, selection or Undo mutation.
        let measured = text.isEmpty || text.hasSuffix("\n") ? text + " " : text
        return fittedHeight(measured: measured as NSString, font: font, width: width, range: range)
    }

    private static func fittedHeight(measured: NSString, font: NSFont, width: CGFloat,
                                     range: ClosedRange<CGFloat>) -> CGFloat {
        let availableWidth = max(1, width - 22)
        // A finite layout gives a positive witness only. If it does not
        // actually cross the cap, use the original complete measurement.
        // Never reuse a prefix after an edit in the same paragraph.
        if measured.length > 2048 && range.upperBound.isFinite {
            // Even with a finite height, AppKit shapes the entire first
            // paragraph. For simple LTR/Han runs only, prove overflow using
            // complete internal lines, with a second viewport as a guard.
            // Re-read on every text change; do not cache a partial paragraph.
            // Never pass this measurement string back to the native editor.
            let span = 2048
            var units = [UInt16](repeating: 0, count: span)
            measured.getCharacters(&units, range: NSRange(location: 0, length: span))
            if units.allSatisfy({ unit in
                switch unit {
                case 0x20...0x7E, 0x4E00...0x9FFF, 0xFF01...0xFF5E,
                     0x2014, 0x2018...0x2019, 0x201C...0x201D, 0x2026,
                     0x3001...0x3002, 0x3008...0x3011:
                    return true
                default: return false
                }
            }) {
                let sample = NSString(characters: units, length: span)
                let extent = sample.boundingRect(
                    with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
                if extent.height > range.upperBound * 2 + 2 * font.pointSize { return range.upperBound }
            }
            let probe = measured.boundingRect(
                with: NSSize(width: availableWidth, height: range.upperBound + 2 * font.pointSize),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            if ceil(probe.height) + 12 >= range.upperBound { return range.upperBound }
        }
        let bounds = measured.boundingRect(
            with: NSSize(width: max(1, width - 22), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return min(range.upperBound, max(range.lowerBound, ceil(bounds.height) + 12))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 320
        if let contentHeight, let editor = nsView.documentView as? NSTextView {
            return CGSize(width: width, height: context.coordinator.fittedHeight(editor, width: width, range: contentHeight))
        }
        return CGSize(width: width,
               height: proposal.height.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 90)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        applyAppearance(scroll, editor: editor)
        (scroll as? ComposerTextScrollView)?.acceptsWhitespaceInput = context.environment.isEnabled && isEditable
        (editor as? FileDropTextView)?.onFileDrop = onFileDrop
        (editor as? FileDropTextView)?.onImagePromise = onImagePromise
        (editor as? FileDropTextView)?.onFileHover = onFileHover
        (editor as? FileDropTextView)?.onWebLinkHover = onWebLinkHover
        (editor as? FileDropTextView)?.onCanvasDrop = onCanvasDrop
        if editor.accessibilityLabel() != accessibilityLabel { editor.setAccessibilityLabel(accessibilityLabel) }
        context.coordinator.update(editor, value: liveValue?.wrappedValue ?? value, isEditable: isEditable, onEdit: onEdit,
            pointSize: pointSize, sendsOnReturn: sendsOnReturn, onSubmit: onSubmit)
        context.coordinator.focus(editor, request: focusRequest, enabled: context.environment.isEnabled && isEditable)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        // A removed document must not receive a late input-method callback.
        (scroll.documentView as? NSTextView)?.delegate = nil
        (scroll.documentView as? FileDropTextView)?.onFileDrop = nil
        (scroll.documentView as? FileDropTextView)?.onImagePromise = nil
        (scroll.documentView as? FileDropTextView)?.onFileHover = nil
        (scroll.documentView as? FileDropTextView)?.onWebLinkHover = nil
        (scroll.documentView as? FileDropTextView)?.onCanvasDrop = nil
        coordinator.typingUndo.removeAllActions()
        coordinator.onSubmit = nil
        coordinator.onEdit = nil
        coordinator.editor = nil
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var onEdit: ((String) -> Void)?
        fileprivate let typingUndo = UndoManager()
        fileprivate weak var editor: NSTextView?
        private var replacing = false
        private var sendsOnReturn = false
        fileprivate var alwaysSubmitCommandReturn = false
        private var pendingPreferences: (pointSize: CGFloat?, sendsOnReturn: Bool)?
        private var lastFocusRequest: UUID?
        private var mayFocus = false

        private weak var observedStorage: NSTextStorage?
        private var storageRevision: UInt64 = 0
        private struct HeightKey: Equatable {
            let revision: UInt64; let width: CGFloat; let font: NSFont; let range: ClosedRange<CGFloat>
        }
        private var heightKey: HeightKey?
        private var height: CGFloat = 0
        // A complete paragraph prefix already taller than the cap is a stable witness.
        // Edits strictly after it cannot change earlier paragraph layout. Never make
        // this assumption for a single paragraph, width/font changes or prefix edits.
        private var cappedPrefix: (end: Int, width: CGFloat, font: NSFont, range: ClosedRange<CGFloat>)?
        private(set) var heightMeasurements = 0

        private func observeStorage(_ editor: NSTextView) {
            guard observedStorage !== editor.textStorage else { return }
            if let observedStorage {
                NotificationCenter.default.removeObserver(self, name: NSTextStorage.didProcessEditingNotification, object: observedStorage)
            }
            observedStorage = editor.textStorage; heightKey = nil; cappedPrefix = nil
            if let observedStorage {
                NotificationCenter.default.addObserver(self, selector: #selector(storageDidEdit(_:)),
                    name: NSTextStorage.didProcessEditingNotification, object: observedStorage)
            }
        }
        @objc private func storageDidEdit(_ notification: Notification) {
            // The height probe uses plain text and one explicit font. A pure
            // attribute pass leaves every UTF-16 unit unchanged. Keep a proven
            // cap only for the same layout key (including font) checked below.
            // Mixed edits, even equal-length replacements, still invalidate.
            if let storage = notification.object as? NSTextStorage, storage === observedStorage,
               storage.editedMask == .editedAttributes, storage.length > 2048,
               let key = heightKey, height == key.range.upperBound, cappedPrefix == nil,
               editor?.hasMarkedText() == false { return }
            // Includes marked text, native undo, same-length replacements, and external updates.
            if let storage = notification.object as? NSTextStorage, let prefix = cappedPrefix,
               storage.editedRange.location < prefix.end || storage.length < prefix.end { cappedPrefix = nil }
            storageRevision &+= 1; heightKey = nil
        }
        func fittedHeight(_ editor: NSTextView, width: CGFloat, range: ClosedRange<CGFloat>) -> CGFloat {
            observeStorage(editor)
            let key = HeightKey(revision: storageRevision, width: width,
                font: editor.font ?? .preferredFont(forTextStyle: .body), range: range)
            if heightKey != key {
                if let prefix = cappedPrefix, prefix.width == width, prefix.font == key.font, prefix.range == range {
                    height = range.upperBound
                } else {
                    cappedPrefix = nil
                    let text: NSString = editor.textStorage?.mutableString ?? (editor.string as NSString)
                    // Check a bounded prefix at a paragraph boundary before measuring the whole draft.
                    let search = NSRange(location: 0, length: min(text.length, 2048))
                    let newline = text.range(of: "\n", options: .backwards, range: search)
                    var measuredWholePrefix: CGFloat?
                    if newline.location != NSNotFound {
                        let end = NSMaxRange(newline)
                        heightMeasurements += 1
                        let prefixHeight = NativeTextEditor.fittedHeight(text: text.substring(to: end),
                            font: key.font, width: width, range: 0...(range.upperBound + key.font.pointSize * 2))
                        if end == text.length { measuredWholePrefix = prefixHeight }
                        if prefixHeight > range.upperBound + key.font.pointSize {
                            cappedPrefix = (end, width, key.font, range)
                        }
                    }
                    if cappedPrefix != nil { height = range.upperBound }
                    else if let measuredWholePrefix { height = min(range.upperBound, max(range.lowerBound, measuredWholePrefix)) }
                    else {
                        // Read the full native string synchronously without a Swift round trip.
                        // Keep marked text and trailing-line padding on the original path.
                        if newline.location == NSNotFound, text.length > search.length,
                           text.character(at: text.length - 1) != 0x0A, !editor.hasMarkedText() {
                            height = NativeTextEditor.fittedHeight(measured: text, font: key.font, width: width, range: range)
                        } else {
                            height = NativeTextEditor.fittedHeight(text: editor.string, font: key.font, width: width, range: range)
                        }
                        heightMeasurements += 1
                    }
                }
                heightKey = key
            }
            return height
        }

        func focus(_ editor: NSTextView, request: UUID?, enabled: Bool) {
            mayFocus = enabled
            guard let request else { lastFocusRequest = nil; return }
            guard request != lastFocusRequest else { return }
            lastFocusRequest = request
            DispatchQueue.main.async { [weak self, weak editor] in
                guard let self, let editor, self.editor === editor,
                      self.lastFocusRequest == request, self.mayFocus, editor.isEditable,
                      !editor.isHiddenOrHasHiddenAncestor else { return }
                editor.window?.makeFirstResponder(editor)
            }
        }

        private func applyPendingPreferences(_ editor: NSTextView) {
            guard self.editor === editor, !editor.hasMarkedText(), let value = pendingPreferences else { return }
            pendingPreferences = nil
            sendsOnReturn = value.sendsOnReturn
            if let size = value.pointSize, editor.font?.pointSize != size { editor.font = .systemFont(ofSize: size) }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { applyPendingPreferences(editor) }
        }
        func submitIfAllowed(_ editor: NSTextView, modifiers: NSEvent.ModifierFlags) -> Bool {
            applyPendingPreferences(editor)
            guard self.editor === editor, editor.isEditable, let onSubmit,
                  Self.shouldSubmit(markedText: editor.hasMarkedText(), sendsOnReturn: sendsOnReturn, alwaysSubmitCommandReturn: alwaysSubmitCommandReturn,
                                    modifiers: modifiers) else { return false }
            onSubmit(); return true
        }
        fileprivate var onSubmit: (() -> Void)?

        static func shouldSubmit(markedText: Bool, sendsOnReturn: Bool, alwaysSubmitCommandReturn: Bool = false, modifiers: NSEvent.ModifierFlags) -> Bool {
            guard !markedText else { return false }
            let keys = modifiers.intersection([.shift, .control, .option, .command])
            return (sendsOnReturn && keys.isEmpty) || ((!sendsOnReturn || alwaysSubmitCommandReturn) && keys == .command)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)),
                  let event = NSApp.currentEvent, event.type == .keyDown else { return false }
            return submitIfAllowed(textView, modifiers: event.modifierFlags)
        }

        override init() {
            super.init()
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(typingUndoDidFinish(_:)),
                                                       name: name, object: typingUndo)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func typingUndoDidFinish(_ notification: Notification) {
            // A manager undo can change NSTextStorage without textDidChange.
            // Publish the completed native value through the same validation path.
            guard let editor else { return }
            textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        }

        func undoManager(for view: NSTextView) -> UndoManager? { typingUndo }

        func update(_ editor: NSTextView, value: String, isEditable: Bool,
                    onEdit: @escaping (String) -> Void, pointSize: CGFloat? = nil,
                    sendsOnReturn: Bool = false, onSubmit: (() -> Void)? = nil) {
            observeStorage(editor)
            // Do not replace marked text, selection, or its callback owner during
            // composition, including layout-only redraws and rejected edits.
            guard !editor.hasMarkedText() else {
                if self.editor === editor { pendingPreferences = (pointSize, sendsOnReturn) }
                return
            }
            pendingPreferences = nil
            self.editor = editor
            self.onEdit = onEdit
            self.onSubmit = onSubmit
            self.sendsOnReturn = sendsOnReturn
            if let pointSize, editor.font?.pointSize != pointSize {
                editor.font = .systemFont(ofSize: pointSize)
            }
            editor.isEditable = isEditable
            // Compare the native UTF-16 contents literally. Swift == treats canonically
            // equivalent replacements as equal, and bridging a long NSTextStorage on
            // every view update can require a per-scalar walk of NSBigMutableString.
            if let storage = editor.textStorage {
                guard !storage.mutableString.isEqual(to: value) else { return }
            } else if editor.string.utf8.elementsEqual(value.utf8) { return }
            let requested = min(editor.selectedRange().location, value.utf16.count)
            let bridged = value as NSString
            let cursor = requested == bridged.length ? requested :
                bridged.rangeOfComposedCharacterSequence(at: requested).location
            replacing = true
            editor.string = value
            editor.setSelectedRange(NSRange(location: cursor, length: 0))
            // AppKit typing undo ranges refer to the superseded native string.
            // A rejected edit / authoritative replacement invalidates them. Only
            // this editor's manager is cleared; never the window's undo history.
            typingUndo.removeAllActions()
            replacing = false
        }

        func textDidChange(_ notification: Notification) {
            guard !replacing, let editor = notification.object as? NSTextView,
                  !editor.hasMarkedText() else { return }
            applyPendingPreferences(editor)
            guard let onEdit else { return }
            guard let storage = editor.textStorage, storage.length >= 4096 else {
                onEdit(editor.string)
                return
            }
            // A single contiguous value is shared by edit validation, autosave and
            // SwiftUI comparisons. Read after composition, never edit native storage.
            let count = storage.length
            var units = [UInt16](repeating: 0, count: count)
            storage.mutableString.getCharacters(&units, range: NSRange(location: 0, length: count))
            onEdit(String(decoding: units, as: UTF16.self))
        }
    }

}

/// Empty and short drafts still own the entire native viewport. Otherwise the
/// clip view can receive clicks/drops below the text document instead of its editor.
@MainActor private final class ComposerTextScrollView: NSScrollView {
    var acceptsWhitespaceInput = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        // AppKit can leave a bare clip-view strip at the document's right edge.
        // In a non-scrolling draft that visible whitespace belongs to the editor.
        // For longer documents leave even bare clip hits to AppKit: its overlay
        // scroller can activate from that gutter before becoming a direct hit.
        guard hit === contentView, acceptsWhitespaceInput, let editor = documentView as? NSTextView,
              editor.isEditable, !editor.isHiddenOrHasHiddenAncestor,
              editor.frame.height <= contentView.bounds.height + 1,
              contentView.bounds.contains(contentView.convert(point, from: superview)),
              editor.visibleRect.contains(editor.convert(point, from: superview)) else { return hit }
        return editor
    }

    override func tile() {
        super.tile()
        guard let editor = documentView as? NSTextView else { return }
        let viewport = contentSize
        editor.minSize = NSSize(width: 0, height: viewport.height)
        if editor.frame.width != viewport.width || editor.frame.height < viewport.height {
            editor.setFrameSize(NSSize(width: viewport.width, height: max(editor.frame.height, viewport.height)))
        }
    }
}

@MainActor class WorkbenchPlaceholderTextView: NSTextView {
    // Drawing only: no overlay receiver, text storage, selection or Undo entry.
    var placeholderInk: NSColor? {
        didSet { if oldValue != placeholderInk { needsDisplay = true } }
    }
    var placeholder: String? {
        didSet { if oldValue != placeholder { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), let placeholder, !placeholder.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 5
        (placeholder as NSString).draw(in: NSRect(
            x: origin.x + padding, y: origin.y,
            width: max(0, bounds.width - 2 * (origin.x + padding)), height: bounds.height - origin.y),
            withAttributes: [.font: font ?? .preferredFont(forTextStyle: .body),
                             .foregroundColor: placeholderInk ?? (textColor ?? .labelColor).withAlphaComponent(0.65)])
    }
}

/// NSTextView consumes Finder drops before a surrounding SwiftUI dropDestination
/// can see them. Intercept file URLs and explicit D references at the native
/// destination; do not turn ordinary pasted path strings into file access.
@MainActor final class FileDropTextView: WorkbenchPlaceholderTextView {
    // Command-Return has no default AppKit insertNewline binding. The visible
    // composer owns it; do not install a global menu shortcut on retained pages.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection([.shift, .control, .option, .command]) == .command,
              let window, window.isKeyWindow, window.firstResponder === self,
              !isHiddenOrHasHiddenAncestor, isEditable, !hasMarkedText(),
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              WorkbenchChildPanels.permitsCommands(from: self, on: window),
              !WorkbenchPopupOverlay.isPresented(on: window),
              let coordinator = delegate as? NativeTextEditor.Coordinator else {
            return super.performKeyEquivalent(with: event)
        }
        // Holding the shortcut must not dispatch repeated requests.
        if event.isARepeat { return true }
        if coordinator.submitIfAllowed(self, modifiers: event.modifierFlags) { return true }
        return super.performKeyEquivalent(with: event)
    }

    var onFileHover: ((Bool) -> Void)?
    var onWebLinkHover: ((Bool) -> Void)?
    var onImagePromise: ((Result<[QuickDropFileRead], Error>) -> Bool)? {
        didSet { updateDragTypeRegistration() }
    }
    private var promisedTypes: [NSPasteboard.PasteboardType] {
        onImagePromise == nil ? [] : NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }
    private func isImagePromise(_ sender: NSDraggingInfo) -> Bool {
        onImagePromise != nil && QuickFilePromiseAdmission.accepts(sender.draggingPasteboard, external: sender.draggingSource == nil)
    }
    var onFileDrop: (([URL]) -> Void)? {
        didSet { updateDragTypeRegistration() }
    }

    var onCanvasDrop: (([WorkflowCanvasTransfer]) -> Void)? {
        didSet { updateDragTypeRegistration() }
    }
    private static let canvasType = NSPasteboard.PasteboardType(UTType.workflowCanvasItem.identifier)

    override func updateDragTypeRegistration() {
        super.updateDragTypeRegistration()
        // NSTextView unregisters drag types for plain-text editors. Our file
        // attachment callback is independent of rich-text insertion. Restore
        // only file URLs after AppKit refreshes registration (e.g. editability).
        // The native refresh can leave this subclass's extra registration in
        // place; explicitly clear it before recomputing plain-text acceptance.
        if !isRichText { unregisterDraggedTypes() }
        if isEditable {
            var attachments = promisedTypes
            if onFileDrop != nil { attachments.append(.fileURL) }
            if onImagePromise != nil { attachments.append(contentsOf: Self.imageTypes + [.URL]) }
            if onCanvasDrop != nil { attachments.append(Self.canvasType) }
            if !attachments.isEmpty { registerForDraggedTypes(attachments) }
        }
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes + promisedTypes
        if !types.contains(.fileURL) { types.append(.fileURL) }
        if onImagePromise != nil {
            for type in Self.imageTypes + [.URL] where !types.contains(type) { types.append(type) }
        }
        if onCanvasDrop != nil, !types.contains(Self.canvasType) { types.append(Self.canvasType) }
        return types
    }

    private func files(_ pasteboard: NSPasteboard) -> [URL] {
        guard !WorkflowCanvasTransfer.isInternal(pasteboard) else { return [] }
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private func canReceive(_ sender: NSDraggingInfo) -> Bool {
        !isHiddenOrHasHiddenAncestor && isEditable && !hasMarkedText() && onFileDrop != nil && delegate != nil &&
            sender.draggingSourceOperationMask.contains(.copy)
    }

    private func canReceiveCanvas(_ sender: NSDraggingInfo) -> Bool {
        !isHiddenOrHasHiddenAncestor && isEditable && !hasMarkedText() && onCanvasDrop != nil && delegate != nil &&
            sender.draggingSourceOperationMask.contains(.copy)
    }

    // Attachments belong to the composer, not to a text insertion position.
    // Decide file-only acceptance directly at the destination entry points,
    // independently of caret/selection. Preserve native text drag handling.
    private static var imageTypes: [NSPasteboard.PasteboardType] {
        StillImageDrop.types.map { .init($0.identifier) }
    }

    private func hasEncodedImage(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        guard onImagePromise != nil, !WorkflowCanvasTransfer.isInternal(board) else { return false }
        return board.pasteboardItems?.contains {
            !$0.types.contains(.fileURL) && $0.types.contains { StillImageDrop.isImage($0.rawValue) }
        } == true
    }

    private func refusesLink(_ sender: NSDraggingInfo) -> Bool {
        onImagePromise != nil && StillImageDrop.webOnly(sender.draggingPasteboard)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let refused = refusesLink(sender)
        onWebLinkHover?(refused)
        if refused { onFileHover?(false); return [] }
        if WorkflowCanvasTransfer.isInternal(sender.draggingPasteboard) {
            let accepts = canReceiveCanvas(sender)
            onFileHover?(accepts)
            return accepts ? .copy : []
        }
        guard isImagePromise(sender) || hasEncodedImage(sender) || !files(sender.draggingPasteboard).isEmpty else { return super.draggingEntered(sender) }
        let accepts = canReceive(sender)
        onFileHover?(accepts)
        return accepts ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onWebLinkHover?(false)
        onFileHover?(false)
        super.draggingExited(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if refusesLink(sender) { return [] }
        if WorkflowCanvasTransfer.isInternal(sender.draggingPasteboard) { return canReceiveCanvas(sender) ? .copy : [] }
        guard isImagePromise(sender) || hasEncodedImage(sender) || !files(sender.draggingPasteboard).isEmpty else { return super.draggingUpdated(sender) }
        return canReceive(sender) ? .copy : []
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if refusesLink(sender) { return false }
        if WorkflowCanvasTransfer.isInternal(sender.draggingPasteboard) { return canReceiveCanvas(sender) }
        guard isImagePromise(sender) || hasEncodedImage(sender) || !files(sender.draggingPasteboard).isEmpty else { return super.prepareForDragOperation(sender) }
        return canReceive(sender)
    }

    override func dragOperation(for draggingInfo: NSDraggingInfo,
                                type: NSPasteboard.PasteboardType) -> NSDragOperation {
        if refusesLink(draggingInfo) { return [] }
        if WorkflowCanvasTransfer.isInternal(draggingInfo.draggingPasteboard) { return canReceiveCanvas(draggingInfo) ? .copy : [] }
        guard isImagePromise(draggingInfo) || hasEncodedImage(draggingInfo) || !files(draggingInfo.draggingPasteboard).isEmpty else {
            return super.dragOperation(for: draggingInfo, type: type)
        }
        return canReceive(draggingInfo) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onFileHover?(false)
        onWebLinkHover?(false)
        if refusesLink(sender) { return false }
        if WorkflowCanvasTransfer.isInternal(sender.draggingPasteboard) {
            guard canReceiveCanvas(sender),
                  let items = sender.draggingPasteboard.pasteboardItems, !items.isEmpty else { return false }
            let bytes = items.compactMap { $0.data(forType: Self.canvasType) }
            guard bytes.count == items.count, let transfers = try? bytes.map(WorkflowCanvasTransfer.decode) else { return false }
            onCanvasDrop?(transfers)
            return true
        }
        if isImagePromise(sender) {
            guard canReceive(sender), let onImagePromise else { return false }
            do {
                return onImagePromise(.success(try QuickFilePromiseAdmission.begin(sender.draggingPasteboard, external: sender.draggingSource == nil)))
            } catch { return onImagePromise(.failure(error)) }
        }
        if hasEncodedImage(sender), let onImagePromise {
            guard canReceive(sender) else { return false }
            do {
                let items = sender.draggingPasteboard.pasteboardItems ?? []
                let providers = try items.compactMap { item -> NSItemProvider? in
                    if StillImageDrop.isWebOnly(item.types.map(\.rawValue)) { return nil }
                    guard !item.types.contains(.fileURL),
                          let type = item.types.first(where: { StillImageDrop.isImage($0.rawValue) }),
                          let bytes = item.data(forType: type) else { throw CocoaError(.fileReadCorruptFile) }
                    let provider = NSItemProvider()
                    provider.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .all) { finish in
                        finish(bytes, nil)
                        return nil
                    }
                    return provider
                }
                guard let reads = try QuickDropFileRead.beginImages(providers) else { return false }
                return onImagePromise(.success(reads))
            } catch { return onImagePromise(.failure(error)) }
        }
        let urls = files(sender.draggingPasteboard)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        // Bypass native insertion only for file drops, before it can replace
        // the selection or confirm marked text. Import errors remain visible
        // through the composer's existing import path.
        guard canReceive(sender), let onFileDrop else { return false }
        onFileDrop(urls)
        return true
    }
}
