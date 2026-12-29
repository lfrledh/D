import AppKit
import Foundation
@testable import SwiftStreamingMarkdown
import SwiftUI
import Testing
@testable import UI

@Suite("Workbench appearance preferences")
@MainActor struct WorkbenchAppearanceTests {
    @Test func onlyStandaloneRowsPaintAnIdlePlate() throws {
        for scheme: ColorScheme in [.light, .dark] {
            let palette = WorkbenchAppearance().palette(for: scheme)
            let row = Button {} label: {
                Color.clear.frame(width: 120, height: 32)
            }.buttonStyle(WorkbenchRowButtonStyle())
            func snapshot(_ content: some View) throws -> NSBitmapImageRep {
                let renderer = ImageRenderer(content: content.frame(width: 180)
                    .background(palette.panelColor).environment(\.colorScheme, scheme))
                renderer.scale = 2
                return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            }
            let card = try snapshot(WorkbenchSheetRows { row })
            let single = try snapshot(row)
            func sharesBackground(_ image: NSBitmapImageRep) throws -> Bool {
                let y = image.pixelsHigh / 2
                let inside = try #require(image.colorAt(x: image.pixelsWide / 2, y: y))
                let outside = try #require(image.colorAt(x: 12, y: y))
                return inside == outside
            }
            #expect(try sharesBackground(card))
            #expect(try !sharesBackground(single))
        }
    }

    /// Sample the rendered label against its own plate. The inset excludes
    /// the rounded ends and the strongest ink samples exclude antialiasing.
    private func buttonContrast(_ image: NSBitmapImageRep) throws -> Double {
        let width = image.pixelsWide, height = image.pixelsHigh
        try #require(width > 20 && height > 12)
        func luminance(_ x: Int, _ y: Int) -> Double? {
            guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                  color.alphaComponent >= 0.99 else { return nil }
            func linear(_ channel: CGFloat) -> Double {
                let value = Double(channel)
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        let plate = try #require(luminance(4, height / 2))
        var ratios: [Double] = []
        for y in (height / 4)..<(height * 3 / 4) {
            for x in (width / 4)..<(width * 3 / 4) {
                guard let ink = luminance(x, y) else { continue }
                ratios.append((max(ink, plate) + 0.05) / (min(ink, plate) + 0.05))
            }
        }
        // A single bright pixel (edge, focus ring or noise) cannot pass.
        try #require(ratios.count >= 5)
        return ratios.sorted(by: >)[4]
    }

    @Test func inactiveWindowButtonTextContrastInBothSchemes() throws {
        HostingControlClick.attachAccessibilityClient()
        for scheme: ColorScheme in [.light, .dark] {
            let palette = WorkbenchAppearance().palette(for: scheme)
            let row = Button {} label: {
                Text("Details").frame(width: 120, height: 32)
            }.buttonStyle(WorkbenchRowButtonStyle())
            let controls = VStack(spacing: 8) {
                ChatEmptyConversationView(onNew: {})
                HStack {
                    Button("Continue") {}.buttonStyle(WorkbenchPrimaryButtonStyle())
                        .accessibilityIdentifier("fixture-primary")
                    Button("Cancel") {}.buttonStyle(WorkbenchGlassButtonStyle())
                        .accessibilityIdentifier("fixture-secondary")
                }
                row.accessibilityIdentifier("fixture-single")
                WorkbenchSheetRows {
                    row.accessibilityIdentifier("fixture-grouped")
                }
                WorkbenchChildSections(size: .ask) {
                    Text("Question")
                } actions: {
                    Button("Cancel", role: .cancel) {}.accessibilityIdentifier("fixture-cancel")
                    Button("Continue") {}.accessibilityIdentifier("fixture-accept")
                }
                .background(palette.panelColor)
            }
            .frame(width: 480, height: 560)
            .workbenchTheme()
            .environment(\.colorScheme, scheme)
            .environment(\.appearsActive, false)
            let host = NSHostingView(rootView: controls)
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 560),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            window.orderBack(nil)
            HostingControlClick.pumpRunLoop(for: 0.1)
            host.layoutSubtreeIfNeeded()
            try #require(!window.isKeyWindow && host.window === window)
            for id in ["chat-empty-choose", "fixture-primary", "fixture-secondary", "fixture-single",
                       "fixture-grouped", "fixture-cancel", "fixture-accept"] {
                let element = try #require(HostingControlClick.control(id, in: host), "\(scheme) \(id)")
                let frame = host.convert(window.convertFromScreen(element.frame), from: nil)
                try #require(!frame.isEmpty && host.bounds.contains(frame))
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: frame))
                host.cacheDisplay(in: frame, to: bitmap)
                let ratio = try buttonContrast(bitmap)
                #expect(ratio >= 4.5, "\(scheme) \(id) contrast \(ratio)")
            }
        }
    }

    @Test func singleSelectedListRowSurvivesNativeStyleReload() async throws {
        let host = NSHostingView(rootView: List(selection: .constant(Int?.some(1))) {
            Text("One").tag(1).workbenchListRow(selected: true)
        }.workbenchListStyle().frame(width: 300, height: 200))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        func findTable(_ parent: NSView) -> NSTableView? {
            if let table = parent as? NSTableView { return table }
            for child in parent.subviews {
                if let table = findTable(child) { return table }
            }
            return nil
        }
        for _ in 0..<2 {
            host.layoutSubtreeIfNeeded()
            try await host.waitForTestLayout { findTable(host)?.selectedRow == 0 }
            let table = try #require(findTable(host))
            #expect(table.selectionHighlightStyle == .none)
            #expect(table.selectedRow == 0)
            let row = try #require(table.rowView(atRow: 0, makeIfNecessary: false))
            #expect(row.window === window)
            #expect(!row.visibleRect.isEmpty)
            table.reloadData()
        }
    }

    @Test func legacyClarityDoesNotSelectAnotherTint() {
        for strength in [0.0, 0.275, 0.55, 0.775, 1.0] {
            var preferences = ChatDisplayPreferences()
            preferences.appearance?.local?.strength = strength
            let surface = WorkbenchResolvedAppearance(preferences: preferences, scheme: .dark,
                reduceMotion: false, reduceTransparency: false, increasedContrast: false)
            #expect(surface.nativeTintOpacity == WorkbenchDesign.Glass.tint)
        }
        #expect(WorkbenchChildPanelSize.alert.isAlert)
        #expect(!WorkbenchChildPanelSize.settings.isAlert)
    }

    @Test func childTintRequiresGlassInItsPresentingWindow() {
        func selection(_ material: WorkbenchLocalAppearance.Material, reduced: Bool = false,
                       contrast: Bool = false) -> WorkbenchResolvedAppearance {
            var appearance = WorkbenchAppearance()
            appearance.local = .init(material: material, strength: 0.275)
            var preferences = ChatDisplayPreferences()
            preferences.appearance = appearance
            return .init(preferences: preferences, scheme: .light, reduceMotion: false,
                         reduceTransparency: reduced, increasedContrast: contrast)
        }
        for resolved in [selection(.solid), selection(.glass, reduced: true), selection(.glass, contrast: true)] {
            #expect(!resolved.nativeGlass)
        }
        let glass = selection(.glass)
        #expect(glass.nativeGlass)
        #expect(glass.nativeTintOpacity == WorkbenchDesign.Glass.tint)
    }

    @Test func storedClarityAndEnhancementStayDecodedButInert() throws {
        let id = "D.Glass.Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        var old = ChatDisplayPreferences()
        old.appearance?.local?.strength = 0.19
        old.appearance?.readability = .init(enabled: true, amount: 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(old)
        defaults.set(bytes, forKey: ChatDisplayPreferences.storageKey)
        let state = ChatDisplayPreferencesState(settings: defaults)
        #expect(state.preferences == old)
        let glass = WorkbenchResolvedAppearance(preferences: state.preferences, scheme: .light,
            reduceMotion: false, reduceTransparency: false, increasedContrast: false)
        #expect(!glass.readability.enabled)
        #expect(glass.nativeTintOpacity == WorkbenchDesign.Glass.tint)
        #expect(glass.backingOpacity == 1 - WorkbenchDesign.Glass.transparency)
        let draft = WorkbenchGlassPreview.forOwner(state)
        draft.tint = 0.02
        draft.transparency = 0.44
        let owner = WorkbenchBackgroundOwner()
        owner.presentationState = state
        let popup = WorkbenchPopupStyle.resolved(owner: owner, preferences: old, scheme: .dark,
            reduceMotion: false, reduceTransparency: false, increasedContrast: false)
        #expect(abs(popup.nativeTint.alphaComponent - 0.02) < 0.00001)
        #expect(abs(popup.backingOpacity - 0.56) < 0.00001)
        let preview = ChatDisplayPreferencesPanel(state: state).previewPreferences(for: .dark)
        #expect(preview.appearance?.local?.tint == 0.02)
        #expect(preview.appearance?.local?.transparency == 0.44)
        #expect(WorkbenchGlassPreview.forOwner(ChatDisplayPreferencesState()).tint == nil)
        draft.tint = nil
        draft.transparency = nil
        #expect(draft.applying(to: old) == old)
        #expect(ChatDisplayPreferencesState(settings: defaults).preferences == old)
        #expect(defaults.data(forKey: ChatDisplayPreferences.storageKey) == bytes)
        try #require(state.update(preview))
        var reopened = ChatDisplayPreferencesState(settings: defaults).preferences
        #expect(reopened == preview)
        reopened.appearance?.local?.tint = nil
        reopened.appearance?.local?.transparency = nil
        #expect(reopened.appearance == old.appearance)
    }

    @Test func glassSettingsAreIndependentAndRejectOutOfRangeValues() {
        for value in [-0.01, 0, 0.43, 1, 1.01, .infinity, .nan] {
            let expected = value.isFinite && value >= 0 && value <= 1
            #expect(WorkbenchLocalAppearance(tint: value).isValid == expected)
            #expect(WorkbenchLocalAppearance(transparency: value).isValid == expected)
        }
        var preferences = ChatDisplayPreferences()
        preferences.appearance?.lightweight = true
        #expect(!WorkbenchResolvedAppearance(preferences: preferences, scheme: .light, reduceMotion: false,
                                             reduceTransparency: false, increasedContrast: false).nativeGlass)
    }

    @Test func finiteKeyboardBindingsRejectConflictsReservedKeysAndRoundTrip() throws {
        var keys = WorkflowKeyboardPreferences()
        #expect(keys.isValid)
        let original = keys.binding(.hand)
        #expect(keys.conflict(original, for: .pointer) == .hand)
        keys.overrides[.pointer] = original
        #expect(!keys.isValid)
        keys.overrides[.pointer] = .init(key: "b", command: true, option: true)
        #expect(keys.isValid)
        #expect(WorkflowKeyBinding(key: "z", option: false).reserved)
        #expect(!WorkflowKeyBinding(key: "z", command: false, option: false).valid)
        var prefs = ChatDisplayPreferences(); prefs.workflowKeyboard = keys
        let decoded = try JSONDecoder().decode(ChatDisplayPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(decoded == prefs && decoded.isValid)
        keys.overrides = [:]
        #expect(keys.binding(.pointer).key == WorkflowKeyboardCommand.pointer.defaultKey)
    }

    @Test func morphHasFiniteShortDurationAndNonlinearVelocity() throws {
        for strength in [0.01, 0.5, 1.0] {
            var appearance = WorkbenchAppearance(); appearance.motion = strength
            let policy = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: false,
                reduceTransparency: false, increasedContrast: false)
            let duration = try #require(policy.morphDuration)
            #expect(duration >= 0.18 && duration <= 0.22)
            if strength == 0.5 { #expect(abs(duration - 0.2) < 0.00001) }
            let curve = policy.morphCurve
            #expect(curve.value(at: 0) == 0 && curve.value(at: 1) == 1)
            #expect(curve.velocity(at: 0.05) < curve.velocity(at: 0.35))
            #expect(abs(curve.velocity(at: 0.95)) < curve.velocity(at: 0.35))
            #expect(abs(curve.value(at: 0.5) - 0.5) > 0.1)
        }
    }

    @Test func reboundPreservesTravelAndRecoversPreviousSpringPeak() {
        for strength in [0.01, 0.5, 1.0] {
            let motion = WorkbenchRebound(duration: 0.18 + 0.04 * strength, strength: strength)
            var peak = 0.0
            for tick in 0...1000 {
                let t = Double(tick) / 1000
                let original = WorkbenchRebound.curve.value(at: t)
                let revised = motion.progress(at: t)
                if original <= 1 { #expect(original == revised) }
                peak = max(peak, revised)
            }
            #expect(abs(peak - 1 - motion.peakOvershoot) < 0.0001)
            #expect(peak > 1.01 && peak < 1.05)
            #expect(motion.progress(at: 1) == 1)
        }
    }

    @Test func sidebarReboundKeepsTallPlateFiniteAndDropletCentered() {
        let motion = WorkbenchRebound(duration: 0.22, strength: 1)
        for width: CGFloat in [256, 288, 460] {
            let travel = width - 36
            #expect(abs(WorkbenchSidebarPlate.extent(1.095, end: width, horizontal: true) - width - travel * 0.095) < 0.001)
            #expect(abs(WorkbenchSidebarPlate.extent(1.5, end: width, horizontal: true) - width - travel * 0.12) < 0.001)
            #expect(WorkbenchSidebarPlate.extent(1.5, end: width, horizontal: false) == width)
        }
        for height: CGFloat in [500, 1000, 1600] {
            for tick in 0...1000 {
                let phase = motion.progress(at: Double(tick) / 1000)
                for progress in [phase, 1 - phase] {
                    let size = CGSize(width: WorkbenchSidebarPlate.extent(progress, end: 288, horizontal: true), height: WorkbenchSidebarPlate.extent(progress, end: height, horizontal: false))
                    #expect(size.height.isFinite && size.height >= 36 && size.height <= height)
                    #expect(size.width >= 36 && size.width <= 318.24)
                }
            }
        }
    }

    @Test func tabFromSwiftUIHostKeepsKeyboardRouting() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: HStack {
            Button("A") {}.focusable()
            Button("B") {}.focusable()
        }.frame(width: 360, height: 140).workbenchTheme().workbenchPanelLayer())
        window.contentView = host
        WorkbenchChildPanels.registerOwner(window)
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        try await host.waitForTestLayout { window.isKeyWindow }
        let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        let anchor = try #require(WorkbenchChildPanels.panelContainer(on: window))
        for _ in 0..<2 {
            NSApp.sendEvent(tab)
            try await host.waitForTestLayout { window.firstResponder is NSView }
            #expect(window.firstResponder is NSView)
            #expect(anchor !== host)
        }
    }

    @Test func tabFocusCueFollowsTheFieldEditorAndClearsOnClick() async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let first = NSTextField(frame: .init(x: 20, y: 80, width: 170, height: 24))
        let second = NSTextField(frame: .init(x: 20, y: 30, width: 170, height: 24))
        let root = try #require(window.contentView)
        root.addSubview(first); root.addSubview(second)
        first.nextKeyView = second
        let owner = WorkbenchKeyboardFocus.attach(to: window)
        defer { owner.detach(); window.close() }
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(first))
        try await root.waitForTestLayout { window.isKeyWindow && first.currentEditor() === window.firstResponder }
        let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        NSApp.sendEvent(tab)
        try await root.waitForTestLayout { second.currentEditor() === window.firstResponder && owner.indicatorFrame == second.frame }
        #expect(second.currentEditor() === window.firstResponder)
        #expect(owner.indicatorFrame == second.frame)
        #expect(second.focusRingType == .none)
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: CGPoint(x: 240, y: 30),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(click)
        #expect(owner.indicatorFrame == nil)
    }

    @Test func categoryActionUsesLatestTargetAfterRapidChanges() throws {
        let fixture = NativeTabFixture(width: WorkbenchDesign.Shell.navContextWidth,
            content: .init(compact: true, thickness: WorkbenchDesign.Height.control))
        defer { fixture.close() }
        let tabs = try fixture.tabs()
        #expect(tabs.focusRingType == .none)
        let selection = fixture.content.selection
        for index in [1, 3, 2, 0] {
            try tabs.sendTabAction(index)
            let current = try fixture.update()
            #expect(current === tabs && current.selectedSegment == index)
            #expect(selection.value == index)
        }
        try tabs.dragSample(at: 2)
        fixture.content.unavailable = [2]
        let updated = try fixture.update()
        #expect(updated.selectedSegment == 0 && !updated.isEnabled(forSegment: 2))
        try updated.sendTabAction(2)
        #expect(selection.value == 0 && selection.requests == [1, 3, 2, 0])
    }

    @Test func categoryDragAndCancellationPreserveEditorFocusAndMarkedText() throws {
        let fixture = NativeTabFixture()
        defer { fixture.close() }
        let window = fixture.window
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        let editor = NSTextView(frame: CGRect(x: 280, y: 0, width: 140, height: 90))
        window.setContentSize(root.bounds.size)
        window.contentView = root
        fixture.host.frame = CGRect(x: 10, y: 18, width: 264, height: 64)
        root.addSubview(fixture.host)
        root.addSubview(editor)
        let tabs = try fixture.tabs()
        editor.string = "保留草稿"
        editor.allowsUndo = true
        try #require(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        let draft = editor.string, marked = editor.markedRange()
        let selection = fixture.content.selection
        for position: CGFloat in [0, 1.5, 3, 5, -2] {
            try tabs.dragSample(at: position)
            #expect(selection.requests.isEmpty)
            #expect(window.firstResponder === editor && editor.hasMarkedText())
        }
        fixture.content.enabled = false
        let disabled = try fixture.update()
        try disabled.sendTabAction(3)
        #expect(selection.requests.isEmpty && selection.value == 0)
        #expect(window.firstResponder === editor && editor.markedRange() == marked)
        fixture.content.enabled = true
        let active = try fixture.update()
        #expect(active.selectedSegment == 0)
        try active.dragSample(at: 3)
        #expect(window.firstResponder === editor && editor.markedRange() == marked)
        try active.sendCurrentTabAction()
        #expect(selection.requests == [3] && selection.value == 3)
        #expect(window.firstResponder === editor && editor.hasMarkedText())
        #expect(editor.string == draft && editor.markedRange() == marked)
    }

    @Test func sidebarPlateHasOneMaterialWithConcentricButtonAtBothEndpoints() {
        for side in [true, false] {
            let layout = WorkbenchShellLayout(viewport: .init(width: 1280, height: 800), navigationTop: 8,
                requested: .init(), leading: true, trailing: true)
            let panel = layout.panel(leading: side)
            for progress: CGFloat in [0, 1] {
                let width = WorkbenchSidebarPlate.extent(progress, end: panel.width, horizontal: true)
                let height = WorkbenchSidebarPlate.extent(progress, end: panel.height, horizontal: false)
                #expect(width == (progress == 0 ? 36 : 288) && height == (progress == 0 ? 36 : 740))
                let diameter: CGFloat = progress == 0 ? 36 : 28
                let inset: CGFloat = progress == 0 ? 0 : 4
                let x = side ? panel.minX + inset + diameter / 2 : panel.maxX - inset - diameter / 2
                #expect(x == (side ? 26 : 1254))
                #expect(panel.minY + inset + diameter / 2 == 70)
            }
        }
    }

    @Test func nativeCategoryControlKeepsSystemBezelAndSegmentIdentity() throws {
        let fixture = NativeTabFixture(width: 288, content: .init(panel: WorkbenchChildCloseGate()))
        defer { fixture.close() }
        let tabs = try fixture.tabs()
        let frame = tabs.convert(tabs.bounds, to: fixture.host)
        #expect(!frame.isEmpty && fixture.host.bounds.contains(frame))
        #expect(tabs.borderShape == .capsule && tabs.trackingMode == .selectOne)
        if #available(macOS 27.0, *) { #expect(tabs.role == .tabs) }
        #expect(tabs.selectedSegmentBezelColor == nil)
        let original = fixture.content.selection
        for choices in [fixture.content.choices, [(2, "Video"), (1, "Image"), (0, "Text")]] {
            fixture.content.choices = choices
            let updated = try fixture.update()
            try #require(updated.segmentCount == choices.count)
            #expect(fixture.host.bounds.contains(updated.convert(updated.bounds, to: fixture.host)))
            for (index, choice) in choices.enumerated() {
                #expect(updated.label(forSegment: index) == choice.1)
                #expect(updated.isSelected(forSegment: index) == (choice.0 == original.value))
                // AppKit vends NSAccessibilitySegment through the cell, not an NSView.
                let children = try #require(updated.cell?.accessibilityChildren())
                try #require(children.count == choices.count)
                let child = try #require(children[index] as? NSAccessibilityProtocol)
                #expect(child.accessibilityIdentifier() == "item-\(choice.0)")
                #expect(child.accessibilityLabel() == choice.1)
            }
        }
        #expect(original.requests.isEmpty)
        try fixture.tabs().sendTabAction(0)
        #expect(original.requests == [2])
    }

    @Test func categoryFeedbackStaysInOneControlAcrossThemes() throws {
        for compact in [false, true] {
            let width: CGFloat = compact ? WorkbenchDesign.Shell.navContextWidth : 264
            let fixture = NativeTabFixture(width: width, content: .init(compact: compact,
                thickness: compact ? WorkbenchDesign.Height.control : 32))
            defer { fixture.close() }
            let initial = try fixture.tabs()
            let frame = initial.convert(initial.bounds, to: fixture.host)
            try #require(fixture.window.makeFirstResponder(initial))
            for material: WorkbenchLocalAppearance.Material in [.solid, .glass] {
                for scheme: ColorScheme in [.light, .dark] {
                    var appearance = WorkbenchAppearance()
                    appearance.local = WorkbenchLocalAppearance(material: material)
                    fixture.content.preferences.appearance = appearance
                    fixture.content.scheme = scheme
                    for selection in [0, 1] {
                        fixture.content.selection.value = selection
                        let tabs = try fixture.update()
                        #expect(tabs === initial && fixture.window.firstResponder === tabs)
                        #expect(tabs.selectedSegment == selection)
                        #expect(tabs.selectedSegmentBezelColor == nil)
                        for highlighted in [true, false] {
                            tabs.isHighlighted = highlighted
                            fixture.host.layoutSubtreeIfNeeded()
                            #expect(tabs.convert(tabs.bounds, to: fixture.host) == frame)
                            #expect(tabs.selectedSegment == selection)
                            #expect(fixture.content.selection.requests.isEmpty)
                        }
                    }
                }
            }
        }
    }

    @Test func modelBlockPressAndFocusStayInsideTheVisiblePlate() throws {
        let shape = WorkbenchControlShape.block
        let rect = CGRect(x: 0, y: 0, width: 216, height: WorkbenchDesign.Height.modelBlock)
        let roundedPlate = RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous)
        #expect(shape.path(in: rect) == roundedPlate.path(in: rect))
        let nearUpperCorner = CGPoint(x: 9, y: 2)
        #expect(shape.path(in: rect).contains(nearUpperCorner))
        #expect(!WorkbenchControlShape.capsule.path(in: rect).contains(nearUpperCorner))
        #expect(!shape.path(in: rect).contains(CGPoint(x: 0.5, y: 0.5)))

        func snapshot(pressed: Bool, focused: Bool) throws -> NSBitmapImageRep {
            let label = WorkbenchModelBlockLabel(symbol: "cube", title: "Model") { Text("Choose") }
                .frame(width: rect.width)
                .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: pressed, focusOverride: focused))
            let renderer = ImageRenderer(content: label)
            renderer.scale = 2
            return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        }
        let rest = try snapshot(pressed: false, focused: false)
        let pressed = try snapshot(pressed: true, focused: false)
        let focused = try snapshot(pressed: false, focused: true)
        #expect(rest.pixelsHigh == Int(rect.height * 2))
        #expect(pressed.pixelsWide == rest.pixelsWide && pressed.pixelsHigh == rest.pixelsHigh)
        #expect(pressed.colorAt(x: 18, y: 4) != rest.colorAt(x: 18, y: 4))
        #expect(pressed.colorAt(x: 1, y: 1) == rest.colorAt(x: 1, y: 1))
        let middle = rest.pixelsWide / 2
        #expect(focused.colorAt(x: middle, y: 1) != rest.colorAt(x: middle, y: 1))
        #expect(focused.colorAt(x: middle, y: 8) == rest.colorAt(x: middle, y: 8))
    }

    @Test func workbenchControlContoursPreserveTypeRadiusAndInset() {
        let rect = CGRect(x: 11, y: 7, width: 160, height: 40)
        for inset: CGFloat in [0, 0.5, 2] {
            #expect(WorkbenchControlShape.circle.inset(by: inset).path(in: rect) ==
                Circle().inset(by: inset).path(in: rect))
            #expect(WorkbenchControlShape.capsule.inset(by: inset).path(in: rect) ==
                Capsule().inset(by: inset).path(in: rect))
            let rounded: [(WorkbenchControlShape, CGFloat)] = [
                (.rectangle, 0), (.block, WorkbenchDesign.Radius.block),
                (.rounded(WorkbenchSurfaceMetrics.actionRadius), WorkbenchSurfaceMetrics.actionRadius),
                (.rounded(WorkbenchDesign.Radius.sheetBlock), WorkbenchDesign.Radius.sheetBlock),
                (.rounded(WorkbenchDesign.Radius.sheetRow), WorkbenchDesign.Radius.sheetRow)
            ]
            for (shape, radius) in rounded {
                #expect(shape.inset(by: inset).path(in: rect) ==
                    RoundedRectangle(cornerRadius: radius, style: .continuous).inset(by: inset).path(in: rect))
            }
        }
        #expect(WorkbenchControlShape.circle != .capsule)
        #expect(WorkbenchControlShape.block != .rounded(WorkbenchDesign.Radius.block + 1))
    }

    @Test func scaledNodeReceiverUsesThePaintedNodeContour() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        let receiver = WorkflowNodePlateView(frame: .zero)
        host.addSubview(receiver)
        for scale: CGFloat in [0.5, 1, 1.75] {
            receiver.scale = scale
            receiver.frame = CGRect(x: 23, y: 17, width: 240 * scale, height: 128 * scale)
            let rect = receiver.bounds
            let path = WorkflowConnectionGeometry.plateShape(scale: scale).path(in: rect)
            let radius = WorkbenchDesign.Radius.panel * scale
            #expect(path == RoundedRectangle(cornerRadius: radius, style: .continuous).inset(by: 0).path(in: rect))
            // Stay away from the outline so antialiasing cannot decide these hit results.
            for xSign: CGFloat in [-1, 1] {
                for ySign: CGFloat in [-1, 1] {
                    for (inset, expected) in [(0.5 * scale, false), (radius, true)] {
                        let point = CGPoint(x: xSign < 0 ? rect.minX + inset : rect.maxX - inset,
                                            y: ySign < 0 ? rect.minY + inset : rect.maxY - inset)
                        #expect(path.contains(point) == expected)
                        let onHost = receiver.convert(point, to: host)
                        #expect((receiver.hitTest(onHost) === receiver) == expected)
                    }
                }
            }
        }
    }

    /// Explicit solid panels have measurable native paint. Screen-composited system glass
    /// is checked in the normal app; ImageRenderer cannot sample its compositor.
    private func solidPlateSnapshot<Content: View>(_ content: Content, size: CGSize,
        appearance: WorkbenchAppearance = .init(), scheme: ColorScheme) async throws -> CGImage {
        var appearance = appearance
        appearance.local = WorkbenchLocalAppearance(material: .solid)
        var preferences = ChatDisplayPreferences()
        preferences.appearance = appearance
        let host = NSHostingView(rootView: content.frame(width: size.width, height: size.height)
            .environment(\.chatDisplayPreferences, preferences).environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        var plate: WorkbenchBackgroundNSView?
        func findPlate(_ view: NSView) -> WorkbenchBackgroundNSView? {
            if let layer = view as? WorkbenchBackgroundNSView, !layer.isCanvas { return layer }
            for child in view.subviews { if let found = findPlate(child) { return found } }
            return nil
        }
        for _ in 0..<24 {
            host.layoutSubtreeIfNeeded()
            plate = findPlate(host)
            if let plate, !plate.bounds.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let actual = try #require(plate)
        try #require(!actual.drawsGlass && !actual.bounds.isEmpty)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let source = try #require(bitmap.cgImage)
        // Pixel positions in these fixtures are specified at one pixel per point.
        let context = try #require(WorkbenchLocalRenderer.bitmap(width: Int(size.width), height: Int(size.height)))
        context.draw(source, in: CGRect(origin: .zero, size: size))
        return try #require(context.makeImage())
    }

    @Test func solidPanelInteriorHasNoPaintedLightGradient() async throws {
        for scheme: ColorScheme in [.light, .dark] {
            let image = try await solidPlateSnapshot(Color.clear.frame(width: 180, height: 300)
                .workbenchGlassPlate(in: RoundedRectangle(cornerRadius: 22, style: .continuous)),
                size: .init(width: 180, height: 300), scheme: scheme)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let pixels = try [30, 150, 270].map { try #require(bitmap.colorAt(x: 90, y: $0)) }
            #expect(pixels.allSatisfy { $0 == pixels[0] && $0.alphaComponent == 1 })
        }
    }

    /// Capture the hosted AppKit control. ImageRenderer omits native views.
    @Test func nativeCategorySamplesKeepLabelsAcrossReducedEffects() throws {
        let titles = ["文本", "图像", "视频", "音频"]
        let fixture = NativeTabFixture(content: .init(choices: titles.enumerated().map { ($0.offset, $0.element) }))
        defer { fixture.close() }
        let initial = try fixture.tabs().bounds.size
        for scheme: ColorScheme in [.light, .dark] {
            fixture.content.scheme = scheme
            fixture.window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            for lightweight in [false, true] {
                fixture.content.preferences.appearance = WorkbenchAppearance(lightweight: lightweight)
                for index in titles.indices {
                    fixture.content.selection.value = index
                    let tabs = try fixture.update()
                    try #require(tabs.segmentCount == titles.count)
                    #expect(tabs.selectedSegment == index && tabs.bounds.size == initial)
                    #expect(titles.indices.allSatisfy { tabs.label(forSegment: $0) == titles[$0] })
                    if index == 2, let directory = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] {
                        let bitmap = try #require(tabs.bitmapImageRepForCachingDisplay(in: tabs.bounds))
                        tabs.cacheDisplay(in: tabs.bounds, to: bitmap)
                        #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
                        let name = "native-tabs-\(scheme)-\(lightweight ? "reduced" : "standard").png"
                        try #require(bitmap.representation(using: .png, properties: [:]))
                            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                    }
                }
            }
        }
        #expect(fixture.content.selection.requests.isEmpty)
    }

    /// A rectangular content probe must not change the plate's outer shadow.
    /// This isolates painting only; native host clipping still needs window review.
    @Test func solidCapsuleBoundaryAndShadowExcludeContentLayers() async throws {
        try #require(!NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        try #require(!NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        for size in [CGSize(width: 312, height: 80), CGSize(width: 400, height: 208)] {
            func render(rectangularContent: Bool) async throws -> NSBitmapImageRep {
                let content = Rectangle().fill(rectangularContent ? Color.black : .clear)
                    .frame(width: size.width, height: size.height)
                    .workbenchPanel(in: Capsule())
                    .padding(24)
                return NSBitmapImageRep(cgImage: try await solidPlateSnapshot(content,
                    size: CGSize(width: size.width + 48, height: size.height + 48), scheme: .light))
            }
            let plate = try await render(rectangularContent: false)
            let withContent = try await render(rectangularContent: true)
            let width = Int(size.width), height = Int(size.height)
            func alpha(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> CGFloat {
                try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
            }
            #expect(try alpha(plate, 24, 24) < 0.02, "No filled rectangle outside the capsule")
            #expect(try alpha(plate, 24 + width / 2, 24 + height / 2) == 1)
            #expect(try alpha(plate, 22, 24 + height / 2) > 0, "Outer shadow remains visible")
            for (x, y) in [(22, 28), (22, 24 + height / 2),
                           (26 + width, 28), (24 + width / 2, 26 + height)] {
                #expect(try alpha(plate, x, y) == alpha(withContent, x, y),
                        "Content must not cast an independent rectangular shadow")
            }
        }
    }

    /// Render the production paint without a window or desktop capture. This
    /// proves pixel alpha/backdrop independence, not native window acceptance.
    @Test func explicitSolidPanelPixelsAreOpaqueAndIndependentOfExternalBackground() async throws {
        // These accessibility values are read-only environment inputs. Do not
        // change system preferences to obtain a desired rendering result.
        try #require(!NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        try #require(!NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        func pixels(appearance: WorkbenchAppearance, scheme: ColorScheme,
                    behind: Color = .clear) async throws -> [UInt8] {
            let content = Color.clear.frame(width: 80, height: 80)
                .workbenchPanel(cornerRadius: 12).background(behind)
            let image = try await solidPlateSnapshot(content, size: .init(width: 80, height: 80),
                appearance: appearance, scheme: scheme)
            try #require(image.width == 80 && image.height == 80)
            // Normalize by drawing into explicit sRGB bytes, not NSColor's
            // calibrated conversion of NSBitmapImageRep.colorAt values.
            var rgba = [UInt8](repeating: 0, count: 80 * 80 * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(data: bytes.baseAddress, width: 80, height: 80,
                    bitsPerComponent: 8, bytesPerRow: 80 * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: 80, height: 80))
            }
            return rgba
        }
        func check(_ rgba: [UInt8], expected: [Double]) {
            // Center and the inner left/top padding, not only a single center pixel.
            for (x, y) in [(40, 40), (3, 40), (40, 3)] {
                let offset = (y * 80 + x) * 4
                #expect(rgba[offset + 3] == 255)
                for channel in 0..<3 {
                    #expect(abs(Double(rgba[offset + channel]) - expected[channel]) <= 1)
                }
            }
        }
        for scheme: ColorScheme in [.light, .dark] {
            // Independent default palette fixtures, without calling panelFill.
            let panel: [Double] = scheme == .light ? [250, 252, 249] : [29, 43, 37]
            for blend in [0.0, 0.5, 1.0] {
                var appearance = WorkbenchAppearance()
                appearance.backgroundTransparency = blend
                // The legacy blend is retained in the record; explicit solid always paints the panel role.
                for background in [Color.clear, .red, .blue] {
                    check(try await pixels(appearance: appearance, scheme: scheme, behind: background), expected: panel)
                }
            }
        }
        // Explicit solid remains panel color at full legacy blend under both policy variants.
        // Accessibility flag combinations are covered by the pure policy test;
        // motion alone must not alter the rendered color.
        var appearance = WorkbenchAppearance()
        appearance.backgroundTransparency = 1
        appearance.lightweight = true
        check(try await pixels(appearance: appearance, scheme: .light), expected: [250, 252, 249])
        appearance.lightweight = false
        appearance.motion = 0
        check(try await pixels(appearance: appearance, scheme: .light), expected: [250, 252, 249])
    }

    /// Host-process mouse events exercise styles; this is not foreground/native acceptance.
    @Test func buttonBodiesReceivePaddingEdgesAndCancelOutsideRelease() async throws {
        var calls = [String: Int]()
        func root(disabled: Bool = false) -> some View {
            VStack(spacing: 20) {
                HStack(spacing: 30) {
                    Button { calls["circle", default: 0] += 1 } label: { Image(systemName: "gearshape") }
                        .buttonStyle(WorkbenchIconButtonStyle(diameter: 40, panel: true))
                        .accessibilityIdentifier("circle")
                    Button { calls["icon", default: 0] += 1 } label: { Image(systemName: "mic") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .accessibilityIdentifier("icon")
                }
                Button("Send") { calls["primary", default: 0] += 1 }
                    .buttonStyle(WorkbenchPrimaryButtonStyle()).accessibilityIdentifier("primary")
                Button { calls["row", default: 0] += 1 } label: {
                    HStack { Text("Conversation"); Spacer() }.frame(width: 180).padding(9)
                }.buttonStyle(WorkbenchRowButtonStyle()).accessibilityIdentifier("row")
            }.disabled(disabled).frame(width: 360, height: 280)
        }
        let host = NSHostingView(rootView: root())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 360, height: 280),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let app = NSApplication.shared, previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { window.orderOut(nil); window.close(); app.setActivationPolicy(previousPolicy) }
        HostingControlClick.presentKeyWindow(window)
        try await host.waitForTestLayout()
        // Never interpret an invalid fixture as a successful hit test.
        try #require(window.isVisible && window.isKeyWindow && host.window === window)
        func element(_ id: String) throws -> HostingControlClick.Element {
            try #require(HostingControlClick.control(id, in: host))
        }
        for id in ["circle", "icon", "primary", "row"] {
            let button = try element(id)
            let frame = button.frame
            try #require(frame.width > 20 && frame.height > 20)
            if let width: CGFloat = ["circle": 40, "icon": 28, "row": 198][id] {
                try #require(abs(frame.width - width) < 1)
            }
            // Centers plus four points 1 pt inside the visible body's cardinal edges.
            var points = [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1 / frame.width, y: 0.5),
                CGPoint(x: 1 - 1 / frame.width, y: 0.5), CGPoint(x: 0.5, y: 1 / frame.height),
                CGPoint(x: 0.5, y: 1 - 1 / frame.height)]
            if id == "circle" { points += [CGPoint(x: 0.18, y: 0.18), CGPoint(x: 0.82, y: 0.82)] }
            for point in points {
                var expected = calls
                expected[id, default: 0] += 1
                try #require(HostingControlClick.send(to: button, in: host, unitPoint: point))
                try await host.waitForTestLayout()
                #expect(calls == expected)
            }
            let before = calls
            try #require(HostingControlClick.send(to: button, in: host, unitPoint: CGPoint(x: 1 + 3 / frame.width, y: 0.5)))
            try await host.waitForTestLayout()
            #expect(calls == before)
            try #require(HostingControlClick.send(to: button, in: host, releaseAt: CGPoint(x: 1.8, y: 0.5)))
            try await host.waitForTestLayout()
            #expect(calls == before)
        }
        let enabledCalls = calls
        host.rootView = root(disabled: true)
        try await host.waitForTestLayout()
        for id in ["circle", "icon", "primary", "row"] {
            try #require(HostingControlClick.send(to: element(id), in: host))
            try await host.waitForTestLayout()
        }
        #expect(calls == enabledCalls)
    }

    @Test func oldRecordDecodesWithoutAppearance() throws {
        let old = Data(#"{"theme":"dark","textPointSize":18,"transcriptWidth":760,"wrapsCode":true,"sendShortcut":"return"}"#.utf8)
        let preferences = try JSONDecoder().decode(ChatDisplayPreferences.self, from: old)
        #expect(preferences.appearance == nil)
        #expect(preferences.resolvedAppearance.local == WorkbenchLocalAppearance())
        #expect(preferences.theme == .dark && preferences.wrapsCode)
        #expect(preferences.isValid)
    }

    /// The real settings form must preview one palette across every sample card.
    /// This checks environment propagation, not native glass pixels.
    @Test(arguments: [CGFloat(458), CGFloat(760)], [ChatDisplayPreferences.Theme.system, .light, .dark])
    func appearancePreviewKeepsCardPaletteTogetherInOppositeHostScheme(width: CGFloat, theme: ChatDisplayPreferences.Theme) async throws {
        let suite = "appearance-preview-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let state = ChatDisplayPreferencesState(settings: settings)
        var preferences = state.preferences
        var appearance = preferences.resolvedAppearance
        var local = appearance.local ?? WorkbenchLocalAppearance()
        local.material = .solid; appearance.local = local
        preferences.appearance = appearance; preferences.theme = theme
        try #require(state.update(preferences))
        let before = settings.data(forKey: ChatDisplayPreferences.storageKey)
        let host = NSHostingView(rootView: AnyView(ChatDisplayPreferencesPanel(state: state)
            .environment(\.chatDisplayPreferences, preferences)
            .environment(\.dLanguageStore, UILanguageStore(preferredLanguages: ["en"]))
            .environment(\.colorScheme, .dark).frame(width: width, height: 1800)))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 1800),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.orderFront(nil)
        defer {
            host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded()
            window.orderOut(nil); window.contentView = nil; window.close()
        }
        host.layoutSubtreeIfNeeded()
        try await host.waitForTestLayout()
        host.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        // Form's accessibility children can be absent in a component host. The
        // preview heading is the only full-width, tall custom plate in this form.
        let plates = descendants(host).compactMap { $0 as? WorkbenchBackgroundNSView }
            // Scroll geometry markers share the native class but never paint a plate.
            .filter { !$0.isCanvas && !$0.isGeometryOnly }
        let headingCards = plates.filter { $0.bounds.width > width * 0.75 && $0.bounds.height > 60 }
        try #require(!headingCards.isEmpty,
            "Missing heading plate; hosted plate sizes: \(plates.map { $0.bounds.size })")
        #expect(headingCards.allSatisfy { $0.palette == preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? .dark) },
            "Main preview must follow the resolved workbench theme")
        let nodeCards = plates.filter { $0.bounds.width >= 140 && $0.bounds.width <= 170 && $0.bounds.height >= 76 }
        try #require(nodeCards.count >= 2)
        #expect(nodeCards.allSatisfy { $0.palette == preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? .dark) })
        let preview = ChatDisplayPreferencesPanel(state: state)
        #expect(preview.previewPreferences(for: .light).preferredColorScheme == .light)
        #expect(preview.previewPreferences(for: .dark).preferredColorScheme == .dark)
        for plate in plates {
            let frame = host.convert(plate.bounds, from: plate)
            #expect(frame.minX >= -1 && frame.maxX <= width + 1,
                "Visible control/sample plate must stay in the settings column: \(frame)")
        }
        #expect(state.preferences == preferences)
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == before)
    }

    @Test func damagedAppearanceRecordIsProtectedFromOverwrite() throws {
        let suiteName = "appearance-damaged-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        var preference = ChatDisplayPreferences()
        var appearance = WorkbenchAppearance()
        appearance.light.foreground = "#broken"
        preference.appearance = appearance
        let original = try JSONEncoder().encode(preference)
        settings.set(original, forKey: ChatDisplayPreferences.storageKey)

        let state = ChatDisplayPreferencesState(settings: settings)
        #expect(state.hasInvalidStoredRecord)
        #expect(!state.update(ChatDisplayPreferences()))
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == original)
    }

    @Test func externalDamageIsNotOverwrittenByPaletteEdit() throws {
        let suiteName = "appearance-race-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let state = ChatDisplayPreferencesState(settings: settings)
        let original = Data("invalid saved bytes".utf8)
        settings.set(original, forKey: ChatDisplayPreferences.storageKey)
        var candidate = state.preferences
        candidate.appearance = WorkbenchAppearance()
        #expect(!state.update(candidate))
        #expect(state.hasInvalidStoredRecord)
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == original)
    }

    @Test func palettesPersistSeparatelyAndSelectedResetKeepsOtherChoices() throws {
        let suiteName = "appearance-palettes-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let state = ChatDisplayPreferencesState(settings: settings)
        var candidate = state.preferences
        candidate.textPointSize = 22
        candidate.theme = .system
        var appearance = candidate.resolvedAppearance
        appearance.light.accent = "#154A3B"
        appearance.dark.accent = "#B6E0CB"
        appearance.lightweight = true
        appearance.backgroundTransparency = 0.4
        candidate.appearance = appearance
        #expect(state.update(candidate))
        let loaded = ChatDisplayPreferencesState(settings: settings).preferences
        #expect(loaded.resolvedAppearance.palette(for: .light).accent == "#154A3B")
        #expect(loaded.resolvedAppearance.palette(for: .dark).accent == "#B6E0CB")

        var reset = loaded
        var resetAppearance = reset.resolvedAppearance
        resetAppearance.resetPalette(for: .light)
        reset.appearance = resetAppearance
        #expect(state.update(reset))
        #expect(state.preferences.resolvedAppearance.light == .defaultLight)
        #expect(state.preferences.resolvedAppearance.dark == appearance.dark)
        #expect(state.preferences.resolvedAppearance.lightweight)
        #expect(state.preferences.resolvedAppearance.backgroundTransparency == 0.4)
        #expect(state.preferences.textPointSize == 22 && state.preferences.theme == .system)
    }

    @Test(arguments: [false, true], ["zh-Hans", "en"])
    func inactiveButtonTextContrast(dark: Bool, locale: String) throws {
        let language = UILanguageStore(preferredLanguages: [locale])
        let scheme: ColorScheme = dark ? .dark : .light
        let palette = ChatDisplayPreferences().resolvedAppearance.palette(for: scheme)
        let title = workflowText(language, "workbench.startup.retry")
        let inset = WorkbenchDesign.Space.contentInset

        func check(_ name: String, _ button: some View) throws {
            let renderer = ImageRenderer(content: button
                .foregroundStyle(palette.foregroundColor)
                .background(palette.canvasColor)
                .environment(\.colorScheme, scheme)
                .environment(\.dLanguageStore, language)
                .environment(\.appearsActive, false))
            renderer.scale = 3
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            func luminance(_ x: Int, _ y: Int) throws -> Double {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                    throw CocoaError(.coderReadCorrupt)
                }
                func linear(_ value: CGFloat) -> Double {
                    let v = Double(value)
                    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                    + 0.0722 * linear(color.blueComponent)
            }
            // Sample the plate within the label padding. Exclude corners and
            // require a core of contrasting glyph pixels, ignoring antialiased edges.
            let margin = Int(inset * renderer.scale)
            let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
            try #require(width > 2 * margin && height > 0)
            let plate = try luminance(margin / 2, height / 2)
            var corePixels = 0
            scan: for y in (height / 4)..<(height * 3 / 4) {
                for x in margin..<(width - margin) {
                    let ink = try luminance(x, y)
                    if (max(ink, plate) + 0.05) / (min(ink, plate) + 0.05) >= 4.5 {
                        corePixels += 1
                        if corePixels == 12 { break scan }
                    }
                }
            }
            #expect(corePixels >= 12, "\(name) needs 4.5:1 in the inactive window")
        }
        try check("chat", ChatChooseModelButton(onNew: {}))
        try check("startup", Button(title) {}.workbenchStartupPrimaryButton())
        try check("ordinary", Button(title) {}.buttonStyle(WorkbenchGlassButtonStyle()))
        try check("row", Button {} label: { Text(title).padding(.horizontal, inset) }
            .buttonStyle(WorkbenchRowButtonStyle()))
        try check("chrome", Button {} label: { Text(title).padding(.horizontal, inset) }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .block)))
    }

    @Test func hexValidationAndCompositeContrast() {
        #expect(WorkbenchPalette.isValidHex("#a0B1c2"))
        #expect(!WorkbenchPalette.isValidHex("#FFF"))
        #expect(!WorkbenchPalette.isValidHex("#12GG34"))
        #expect(WorkbenchPalette.defaultLight.hasSufficientContrast(backgroundTransparency: 0.12))
        #expect(WorkbenchPalette.defaultDark.hasSufficientContrast(backgroundTransparency: 0.12))

        let highAgainstOpaquePanel = WorkbenchPalette(
            foreground: "#FFFFFF", secondary: "#FFFFFF", canvas: "#FFFFFF",
            panel: "#000000", accent: "#FFFFFF")
        #expect(!highAgainstOpaquePanel.contrastIssues(backgroundTransparency: 0).contains("foreground on panel"))
        #expect(highAgainstOpaquePanel.contrastIssues(backgroundTransparency: 0.5).contains("foreground on panel"))
    }

    @Test func opaquePanelFallbackContrastIsReportedAtFullTransparency() {
        let palette = WorkbenchPalette(
            foreground: "#000000", secondary: "#000000", canvas: "#FFFFFF",
            panel: "#000000", accent: "#000000")
        let issues = palette.contrastIssues(backgroundTransparency: 1)
        #expect(issues.contains("foreground on opaque panel"))
        #expect(issues.contains("secondary on opaque panel"))
        #expect(issues.contains("accent on opaque panel"))
        #expect(!palette.hasSufficientContrast(backgroundTransparency: 1))
    }

    @Test func outOfRangeEffectsCannotBeStored() {
        var preferences = ChatDisplayPreferences()
        var appearance = WorkbenchAppearance()
        appearance.motion = .infinity
        preferences.appearance = appearance
        #expect(!preferences.isValid)
        appearance.motion = 0.5
        appearance.backgroundTransparency = -0.01
        preferences.appearance = appearance
        #expect(!preferences.isValid)
    }

    @Test func canvasBlendPolicyUsesOpaqueFallbackForAccessibilityAndLightweight() {
        let appearance = WorkbenchAppearance()
        let normal = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: false,
                                            reduceTransparency: false, increasedContrast: false)
        #expect(normal.usesCanvasBlend)
        #expect(normal.duration == 0.225)

        let transparent = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: false,
                                                 reduceTransparency: true, increasedContrast: false)
        #expect(!transparent.usesCanvasBlend)
        #expect(transparent.duration == normal.duration)

        let contrast = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: false,
                                              reduceTransparency: false, increasedContrast: true)
        #expect(!contrast.usesCanvasBlend)

        var lightweight = appearance
        lightweight.lightweight = true
        let light = WorkbenchEffectsPolicy(appearance: lightweight, reduceMotion: false,
                                           reduceTransparency: false, increasedContrast: false)
        #expect(!light.usesCanvasBlend)
        #expect(light.duration == nil)
        #expect(light.morphAnimation == nil)
        #expect(light.morphDuration == nil)
    }

    @Test func motionPolicyDisablesDecorationWithoutChangingSavedPreferences() {
        var appearance = WorkbenchAppearance()
        appearance.motion = 1
        let reduced = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: true,
                                             reduceTransparency: false, increasedContrast: false)
        #expect(reduced.usesCanvasBlend)
        #expect(reduced.duration == nil)
        #expect(reduced.morphAnimation == nil)
        #expect(reduced.morphDuration == nil)
        #expect(appearance.motion == 1)

        appearance.motion = 0
        let disabled = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: false,
                                              reduceTransparency: false, increasedContrast: false)
        #expect(disabled.duration == nil)
        #expect(disabled.morphAnimation == nil)
        #expect(disabled.morphDuration == nil)
        #expect(disabled.usesCanvasBlend)
    }

    @Test func parsedMarkdownUsesActiveForegroundAndLinkPalette() async throws {
        let text = "Palette sample [link](https://example.com)"
        for palette in [WorkbenchPalette.defaultLight, WorkbenchPalette.defaultDark] {
            let doc = await ChatMarkdownPresentation.parse(text, palette: palette)
            let content = try #require(doc.attributedStrings.first { $0.string.contains("Palette sample") })
            let ink = try #require(content.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            let expected = try #require(NSColor(palette.foregroundColor).usingColorSpace(.sRGB))
            let actual = try #require(ink.usingColorSpace(.sRGB))
            #expect(abs(actual.redComponent - expected.redComponent) < 0.001)
            #expect(abs(actual.greenComponent - expected.greenComponent) < 0.001)
            #expect(abs(actual.blueComponent - expected.blueComponent) < 0.001)
            let range = (content.string as NSString).range(of: "link")
            let link = try #require(content.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor)
            let accent = try #require(NSColor(palette.accentColor).usingColorSpace(.sRGB))
            #expect(abs((link.usingColorSpace(.sRGB)?.greenComponent ?? -1) - accent.greenComponent) < 0.001)
        }
    }

}
