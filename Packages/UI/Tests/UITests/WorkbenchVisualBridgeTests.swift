import DTestSupport
import AppKit
import SwiftUI
import Testing
@testable import UI

@Suite(.serialized) @MainActor struct WorkbenchVisualBridgeTests {
    @Test func automaticThemeIgnoresRetainedLightSnapshotAndTracksLaterChanges() async throws {
        // The override belongs only to this test process, never to macOS preferences.
        let app = NSApplication.shared, saved = app.appearance
        let (window, owner) = window()
        defer { window.close(); app.appearance = saved }
        app.appearance = NSAppearance(named: .darkAqua)
        let state = ChatDisplayPreferencesState(), record = VisualRecord()
        var choice = state.preferences
        choice.theme = .light
        try #require(state.update(choice))
        let content = RetainedContentHost(content: VisualEditor(record: record), visible: true, identifier: "theme-live")
            .environment(\.workbenchAppearanceState, state).environment(\.workbenchBackground, owner)
            .environment(\.colorScheme, .light)
        let host = NSHostingView(rootView: content)
        window.contentView?.addSubview(host)
        host.frame = .init(x: 0, y: 0, width: 400, height: 400)
        try await host.waitForTestLayout { record.editor != nil && record.scheme == .light }
        let editor = try #require(record.editor)
        #expect(record.scheme == .light)
        choice.theme = .system
        try #require(state.update(choice))
        // A nested run loop does not drain the main queue this test runs on; suspend, as below.
        try await host.waitForTestLayout { record.scheme == .dark }
        #expect(record.scheme == .dark)
        for scheme in [ColorScheme.light, .dark] {
            app.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            try await host.waitForTestLayout { record.scheme == scheme }
            #expect(record.scheme == scheme)
            #expect(state.preferences.theme == .system)
            #expect(record.editor === editor)
        }
    }

    @Test func secondaryInkAndDefaultGlassValues() {
        let appearance = ChatDisplayPreferences().resolvedAppearance
        #expect(appearance.light.secondary == "#3D544B")
        #expect(appearance.dark.secondary == "#B8CCC0")
        #expect(WorkbenchDesign.Glass.tint == 0.70)
        #expect(WorkbenchDesign.Glass.transparency == 1)
    }

    @Test func glassSliderAvailabilityTracksMaterialAndAccessibility() {
        var prefs = ChatDisplayPreferences()
        for material in [WorkbenchLocalAppearance.Material.glass, .solid] {
            prefs.appearance?.local?.material = material
            for mode in ["normal", "reduceTransparency", "increasedContrast", "lightweight"] {
                prefs.appearance?.lightweight = mode == "lightweight"
                let resolved = WorkbenchResolvedAppearance(preferences: prefs, scheme: .light, reduceMotion: false,
                    reduceTransparency: mode == "reduceTransparency", increasedContrast: mode == "increasedContrast")
                #expect(resolved.nativeGlass == (material == .glass && mode == "normal"))
            }
        }
    }

    @Test func surfaceAndPopupResolveTheSamePreferencesAndFallback() {
        for dark in [false, true] {
            for strength in [0.0, 0.55, 1.0] {
                for restricted in [false, true] {
                    var preferences = ChatDisplayPreferences()
                    preferences.theme = dark ? .dark : .light
                    var appearance = WorkbenchAppearance()
                    appearance.local = .init(); appearance.local?.material = .glass; appearance.local?.strength = strength
                    appearance.local?.tint = 1 - strength
                    appearance.local?.transparency = strength
                    preferences.appearance = appearance
                    let resolved = WorkbenchResolvedAppearance(preferences: preferences, scheme: .light,
                        reduceMotion: restricted, reduceTransparency: restricted, increasedContrast: restricted)
                    let popup = WorkbenchPopupStyle.resolved(owner: nil, preferences: preferences, scheme: .light,
                        reduceMotion: restricted, reduceTransparency: restricted, increasedContrast: restricted)
                    #expect(popup.palette == resolved.palette && popup.nativeGlass == resolved.nativeGlass)
                    #expect(popup.colorScheme == resolved.scheme)
                    #expect(abs(popup.nativeTint.alphaComponent - resolved.nativeTintOpacity) < 0.00001)
                    #expect(resolved.nativeTintOpacity == 1 - strength)
                    #expect(popup.backingOpacity == 1 - strength)
                    #expect(resolved.backingOpacity == popup.backingOpacity)
                    #expect(popup.nativeGlass == !restricted)
                    #expect(!restricted || resolved.effects.morphAnimation == nil)
                }
            }
        }
    }

    private func window() -> (NSWindow, WorkbenchBackgroundOwner) {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 740),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let owner = WorkbenchBackgroundOwner(), root = NSView(frame: window.contentView!.bounds)
        let canvas = WorkbenchBackgroundNSView(frame: root.bounds)
        canvas.owner = owner; canvas.isCanvas = true; owner.root = canvas
        root.addSubview(canvas); window.contentView = root
        canvas.stylesWindowTitlebar = true
        window.orderFront(nil)
        return (window, owner)
    }


    @Test(arguments: [false, true]) func outerDeclarativeChildResolvesOnlyItsOwnWindowCanvasAndKeepsEditor(inheritForeignOwner: Bool) async throws {
        let (first, owner) = window(), (other, foreign) = window()
        let state = ChatDisplayPreferencesState(), record = VisualRecord()
        owner.presentationState = state
        // This is the actual outer-sheet arrangement: its marker is outside
        // the modifier that installs the canvas environment on workspace content.
        let content = Color.clear.workbenchSheet(isPresented: .constant(true), title: "Outer child") {
            VisualEditor(record: record)
        }.environment(\.workbenchAppearanceState, state)
            .environment(\.workbenchBackground, inheritForeignOwner ? foreign : nil)
        let host = NSHostingView(rootView: AnyView(content.environment(\.colorScheme, .light)))
        first.contentView?.addSubview(host); host.frame = .init(x: 0, y: 0, width: 400, height: 400)
        defer { first.close(); other.close() }
        other.makeKeyAndOrderFront(nil) // Never borrow the current key window's owner.
        host.layoutSubtreeIfNeeded()
        for _ in 0..<10 { await Task.yield() }
        let panel = try #require(WorkbenchChildPanels.frontmostSurface(on: first))
        panel.layoutSubtreeIfNeeded(); panel.subviews.forEach { $0.layoutSubtreeIfNeeded() }
        try await panel.waitForTestLayout { record.firstBackground != nil && record.editor != nil }
        #expect(record.firstBackground === owner && record.background === owner)
        #expect(record.background !== foreign)
        let editor = try #require(record.editor)
        editor.string = "Keep this draft"; editor.setSelectedRange(.init(location: 2, length: 3))
        host.frame.size.width = 480
        host.rootView = AnyView(content.environment(\.colorScheme, .dark))
        for _ in 0..<10 { await Task.yield() }
        panel.layoutSubtreeIfNeeded(); panel.subviews.forEach { $0.layoutSubtreeIfNeeded() }
        try await panel.waitForTestLayout { host.frame.width == 480 }
        #expect(WorkbenchChildPanels.frontmostSurface(on: first) === panel)
        #expect(record.background === owner && record.editor === editor)
        #expect(editor.string == "Keep this draft" && editor.selectedRange() == .init(location: 2, length: 3))
    }

    @Test func outerChildGetsLiveAppearanceFromItsOwningCanvas() async throws {
        let (first, canvas) = window(), (foreign, _) = window()
        let state = ChatDisplayPreferencesState(), record = VisualRecord()
        var solid = state.preferences, appearance = solid.resolvedAppearance
        solid.theme = .light
        appearance.local = .init()
        appearance.local?.material = .solid
        appearance.light.panel = "#FFF1DB"
        solid.appearance = appearance
        try #require(state.update(solid))
        canvas.presentationState = state

        // Matches the outer settings/library modifier: the window's canvas owns
        // the state. No preferences or appearance are injected into the marker.
        let view = Color.clear.workbenchSheet(isPresented: .constant(true), title: "Outer child") {
            VisualEditor(record: record)
        }
        let host = NSHostingView(rootView: view)
        host.frame = .init(x: 0, y: 0, width: 400, height: 400)
        first.contentView?.addSubview(host)
        defer { first.close(); foreign.close() }
        foreign.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        for _ in 0..<10 { await Task.yield() }
        let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on: first))
        overlay.layoutSubtreeIfNeeded()
        try await overlay.waitForTestLayout { record.firstPreferences != nil && record.editor != nil }
        #expect(record.firstBackground === canvas)
        #expect(record.firstPreferences == solid)
        let editor = try #require(record.editor)
        editor.string = "Keep my edits"
        editor.setSelectedRange(.init(location: 2, length: 3))
        let undo = editor.undoManager
        var glass = solid
        glass.appearance?.local?.material = .glass
        glass.appearance?.dark.panel = "#432543"
        glass.theme = .dark
        try #require(state.update(glass))
        try await overlay.waitForTestLayout { record.preferences == glass }
        #expect(record.preferences == glass)
        #expect(record.background === canvas && record.editor === editor)
        #expect(editor.string == "Keep my edits" && editor.selectedRange() == .init(location: 2, length: 3))
        #expect(editor.undoManager === undo)
    }

    @Test func persistedGlassReachesFirstChildAndRetainedRenderWithoutPreferenceWrite() async throws {
        let suite = "D.VisualBridge.Cold.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        var saved = ChatDisplayPreferences(); saved.theme = .dark
        var appearance = WorkbenchAppearance(); appearance.local = .init()
        appearance.local?.material = .glass; appearance.local?.strength = 0.55
        saved.appearance = appearance
        let bytes = try JSONEncoder().encode(saved)
        settings.set(bytes, forKey: ChatDisplayPreferences.storageKey)
        let state = ChatDisplayPreferencesState(settings: settings)
        let (window, owner) = window(), childRecord = VisualRecord(), retainedRecord = VisualRecord()
        let child = try #require(WorkbenchChildPanelHandle(owner: window, title: "Cold glass", content: AnyView(VisualEditor(record: childRecord)), preferences: state, language: nil))
        let content = RetainedContentHost(content: VisualEditor(record: retainedRecord), visible: true, identifier: "cold-retained")
            .environment(\.workbenchAppearanceState, state).environment(\.workbenchBackground, owner)
        let host = NSHostingView(rootView: content)
        window.contentView?.addSubview(host); host.frame = .init(x: 0, y: 0, width: 400, height: 400)
        defer { child.close(); window.close() }
        try await host.waitForTestLayout { childRecord.firstPreferences != nil && retainedRecord.firstPreferences != nil }
        for record in [childRecord, retainedRecord] {
            let preferences = try #require(record.preferences)
            #expect(preferences == saved && record.background === owner)
            #expect(record.firstPreferences == saved && record.firstBackground === owner)
            // Policy assertion only; native glass pixels/activation are checked
            // separately in the normal App, not inferred from this host test.
            #expect(WorkbenchResolvedAppearance(preferences: preferences, scheme: .light,
                reduceMotion: false, reduceTransparency: false, increasedContrast: false).nativeGlass)
        }
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == bytes)
    }

    @Test func commandChildUpdatesWithoutRetitlingAndKeepsExactOwnerAndEditor() async throws {
        let (first, firstOwner) = window(), (second, secondOwner) = window()
        let firstState = ChatDisplayPreferencesState(), secondState = ChatDisplayPreferencesState()
        var dark = secondState.preferences; dark.theme = .dark; #expect(secondState.update(dark))
        let firstRecord = VisualRecord(), secondRecord = VisualRecord()
        let one = try #require(WorkbenchChildPanelHandle(owner: first, title: "First", content: AnyView(VisualEditor(record: firstRecord)), preferences: firstState, language: nil))
        let two = try #require(WorkbenchChildPanelHandle(owner: second, title: "Second", content: AnyView(VisualEditor(record: secondRecord)), preferences: secondState, language: nil))
        defer { two.close(); one.close(); first.close(); second.close() }
        try await waitForTestState(.seconds(2)) { firstRecord.editor != nil && secondRecord.editor != nil }
        let editor = try #require(firstRecord.editor)
        editor.string = "Kept draft"; editor.setSelectedRange(.init(location: 2, length: 4))
        editor.setMarkedText("pin", selectedRange: .init(location: 3, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        let contents = editor.string, selected = editor.selectedRange(), undo = editor.undoManager
        var next = firstState.preferences; next.theme = .dark
        var appearance = next.resolvedAppearance; appearance.dark.accent = "#FAEBD7"; next.appearance = appearance
        #expect(firstState.update(next)); try await waitForTestState(.seconds(2)) { firstRecord.preferences == next }
        #expect(firstRecord.preferences == next)
        #expect(firstRecord.background === firstOwner && secondRecord.background === secondOwner)
        #expect(secondRecord.preferences == dark)
        #expect(firstRecord.editor === editor && editor.string == contents && editor.selectedRange() == selected)
        #expect(editor.hasMarkedText() && editor.undoManager === undo)
    }

    @Test func retainedHostCarriesLivePreferencesWithoutReplacingEditor() async throws {
        let (window, owner) = window(); let state = ChatDisplayPreferencesState(), record = VisualRecord()
        let content = RetainedContentHost(content: VisualEditor(record: record), visible: true, identifier: "visual-retained")
            .environment(\.workbenchAppearanceState, state).environment(\.workbenchBackground, owner)
        let host = NSHostingView(rootView: content); window.contentView?.addSubview(host); host.frame = .init(x: 0, y: 0, width: 400, height: 400)
        defer { window.close() }
        try await host.waitForTestLayout { record.editor != nil }
        let editor = try #require(record.editor); editor.string = "Retained"; editor.setSelectedRange(.init(location: 1, length: 3))
        var next = state.preferences; next.theme = .dark
        #expect(state.update(next)); try await host.waitForTestLayout { record.preferences == next }
        #expect(record.preferences == next && record.background === owner)
        #expect(record.editor === editor && editor.string == "Retained" && editor.selectedRange() == .init(location: 1, length: 3))
    }
    @Test func nestedConfirmationEscapeResolvesOnlyTopRequestOnce() async throws {
        let (window, owner) = self.window(), state = ChatDisplayPreferencesState()
        owner.presentationState = state
        let parent = try #require(WorkbenchChildPanelHandle(owner: window, title: "Parent", content: AnyView(Text("Retained parent")), preferences: state, language: nil))
        defer { parent.close(); window.close() }
        let alert = NSAlert(); alert.messageText = "Confirm"; alert.addButton(withTitle: "Keep"); alert.addButton(withTitle: "Remove")
        var response: NSApplication.ModalResponse?, finishes = 0
        let job = Task { response = await WorkbenchConfirmation.present(alert, owner: window, cancelResponse: .alertThirdButtonReturn, destructiveIndices: [1]); finishes += 1 }
        defer { job.cancel() }
        for _ in 0..<10 { await Task.yield() }
        let surface = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
        let host = try #require(surface.subviews.first as? WorkbenchChildHostingView)
        host.cancelOperation(nil); host.cancelOperation(nil)
        for _ in 0..<10 { await Task.yield() }
        #expect(response == .alertThirdButtonReturn && finishes == 1)
        #expect(parent.isVisible && WorkbenchChildPanels.isPresented(on: window))
    }

}

@MainActor private final class VisualRecord {
    var scheme: ColorScheme?
    weak var editor: NSTextView?
    var preferences: ChatDisplayPreferences?
    weak var background: WorkbenchBackgroundOwner?
    var firstPreferences: ChatDisplayPreferences?
    weak var firstBackground: WorkbenchBackgroundOwner?
}
private struct VisualEditor: NSViewRepresentable {
    let record: VisualRecord
    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.workbenchBackground) private var background
    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(); view.allowsUndo = true; record.editor = view; return view
    }
    func updateNSView(_ view: NSTextView, context: Context) {
        if record.firstPreferences == nil {
            record.firstPreferences = preferences; record.firstBackground = background
        }
        record.scheme = scheme
        record.preferences = preferences; record.background = background
    }
}

extension WorkbenchVisualBridgeTests {
    private struct DropMarker: NSViewRepresentable {
        let name: String
        func makeNSView(context: Context) -> NSTextField { let v = NSTextField(string: name); v.identifier = .init(name); return v }
        func updateNSView(_ view: NSTextField, context: Context) {}
    }

    /// In some launches SwiftUI leaves the native subviews of a page exactly reversed while the
    /// layers, and so the picture, stay right. AppKit picks drop targets in subview order.
    @Test func dropOrderFollowsTheDrawnOrderAfterSwiftUIReversesSubviews() async throws {
        let host = RetainedNativeHostingView(rootView: ZStack { ForEach(["canvas", "refusal", "sidebar"], id: \.self) { DropMarker(name: $0) } })
        host.frame = .init(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await host.waitForTestLayout()
        func name(_ v: NSView) -> String? { v.identifier.map(\.rawValue).flatMap { ["canvas", "refusal", "sidebar"].contains($0) ? $0 : nil } ?? v.subviews.lazy.compactMap(name).first }
        try #require(host.subviews.compactMap(name) == ["canvas", "refusal", "sidebar"])
        let layers = try #require(host.layer?.sublayers), views = host.subviews
        let field = try #require(host.subviews.last?.subviews.first ?? host.subviews.last)
        window.makeFirstResponder(field); let responder = window.firstResponder

        // The state read from a launch where files fell through the sidebar.
        host.subviews = views.reversed(); host.layer?.sublayers = layers
        try #require(host.subviews.compactMap(name) == ["sidebar", "refusal", "canvas"])
        host.matchSubviewsToDrawingOrder()
        #expect(host.subviews == views)
        #expect(host.layer?.sublayers?.elementsEqual(layers, by: ===) == true, "The picture must not change")
        #expect(window.firstResponder === responder)

        // The page repairs itself; nothing has to ask for it.
        host.subviews = views.reversed(); host.layer?.sublayers = layers; host.needsLayout = true
        try await host.waitForTestLayout()
        #expect(host.subviews == views)
        host.matchSubviewsToDrawingOrder(); #expect(host.subviews == views)
    }
}
