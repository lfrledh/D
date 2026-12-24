import AppKit
import Foundation
@testable import SwiftStreamingMarkdown
import SwiftUI
import Testing
@testable import UI

@Suite("Workbench appearance preferences")
@MainActor struct WorkbenchAppearanceTests {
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
            try await Task.sleep(for: .milliseconds(150))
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
        for height: CGFloat in [500, 1000, 1600] {
            for tick in 0...1000 {
                let phase = motion.progress(at: Double(tick) / 1000)
                for progress in [phase, 1 - phase] {
                    let size = CGSize(width: WorkbenchSidebarPlate.extent(progress, end: 288), height: WorkbenchSidebarPlate.extent(progress, end: height))
                    #expect(size.height.isFinite && size.height >= 36 && size.height <= height + 6)
                    #expect(size.width >= 36 && size.width <= 294)
                }
            }
        }
    }

    /// Split native host events prove there is no category commit before release.
    /// This remains a component test, not desktop-pointer acceptance.
    @Test func movingCategoryLensLeavesClicksWithTheButtonUnderThePointer() {
        let geometry = WorkbenchSegmentGeometry(length: 230, thickness: 28, compactNavigation: true)
        let available: Set<Int> = [0, 1, 2, 3]
        let movingPosition: CGFloat = 1.35
        let video = geometry.lens(2, engagement: 0)
        let edge = CGPoint(x: video.minX + 1, y: video.midY)
        #expect(WorkbenchSegmentGeometry.shape.path(in: geometry.lens(movingPosition, engagement: 0)).contains(edge))
        #expect(geometry.releaseTarget(at: edge, from: edge, didDrag: false,
                                       previewPosition: movingPosition, available: available, original: 1) == 2)
        #expect(geometry.releaseTarget(at: edge, from: edge, didDrag: true,
                                       previewPosition: movingPosition, available: available, original: 1) == 1)
        #expect(geometry.releaseTarget(at: edge, from: edge, didDrag: false,
                                       previewPosition: movingPosition, available: [0, 1, 3], original: 3) == nil)
        let gap = CGPoint(x: video.minX - geometry.gap / 2, y: video.midY)
        #expect(geometry.releaseTarget(at: gap, from: gap, didDrag: false,
                                       previewPosition: movingPosition, available: available, original: 3) == nil)
        #expect(geometry.releaseTarget(at: gap, from: edge, didDrag: false,
                                       previewPosition: movingPosition, available: available, original: 3) == nil)
    }

    @Test func categoryLensDragDefersCommitAndCancelsWithoutTakingFocus() throws {
        let application = NSApplication.shared
        let oldPolicy = application.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        defer { NSApp.setActivationPolicy(oldPolicy) }
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        let receiver = WorkbenchCategoryDragView(frame: CGRect(x: 10, y: 40, width: 264, height: 52))
        let editor = NSTextView(frame: CGRect(x: 280, y: 0, width: 140, height: 90))
        root.addSubview(receiver); root.addSubview(editor)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        HostingControlClick.presentKeyWindow(window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        defer { receiver.cancel(); window.close() }
        try #require(window.isKeyWindow)
        editor.string = "保留草稿"; editor.allowsUndo = true
        try #require(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        let owner = NSObject(); receiver.owner = ObjectIdentifier(owner)
        var previews: [CGFloat?] = [], commits: [Int] = []
        receiver.onPreview = { previews.append($0) }; receiver.onCommit = { commits.append($0) }
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: receiver.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 120, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        // Start 1pt inside the visible lens edge, not its center.
        let plate = receiver.geometry.lens(0, engagement: 0)
        let start = CGPoint(x: plate.minX + 1, y: plate.midY), target = CGPoint(x: plate.minX + 1 + 3 * receiver.geometry.itemLength, y: plate.midY)
        try #require(root.hitTest(receiver.convert(start, to: root)) === receiver)
        try send(.leftMouseDown, start)
        #expect(commits.isEmpty && previews.last! == 0)
        try send(.leftMouseDragged, target)
        #expect(commits.isEmpty && previews.last! == 3)
        #expect(window.firstResponder === editor && editor.hasMarkedText())
        try send(.leftMouseUp, target)
        #expect(commits == [3] && previews.last! == nil)
        try send(.leftMouseUp, target)
        #expect(commits == [3], "Only one commit per gesture")
        try send(.leftMouseDown, start); try send(.leftMouseDragged, target)
        try send(.leftMouseUp, CGPoint(x: target.x, y: 90))
        #expect(commits == [3] && previews.last! == nil)
        try send(.leftMouseDown, start); try send(.leftMouseDragged, target)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try send(.leftMouseUp, target)
        #expect(commits == [3] && previews.last! == nil)
        try send(.leftMouseDown, start)
        receiver.enabled = false
        try send(.leftMouseDragged, target); try send(.leftMouseUp, target)
        #expect(commits == [3] && previews.last! == nil)
        receiver.enabled = true
        try send(.leftMouseDown, start)
        let replacement = NSObject(); receiver.owner = ObjectIdentifier(replacement)
        try send(.leftMouseUp, target)
        #expect(commits == [3] && previews.last! == nil)
        #expect(window.firstResponder === editor && editor.hasMarkedText())
        #expect(root.hitTest(receiver.convert(CGPoint(x: 150, y: 18), to: root)) !== receiver,
            "Other category buttons must remain reachable")
        // A new press during settling grabs the actual visible lens, not the
        // integer target or its old location, and continues without a position jump.
        receiver.selection = 3; receiver.presentationSelection = 1.5
        receiver.presentation = receiver.geometry.lens(1.5, engagement: 0)
        let middle = CGPoint(x: receiver.presentation.midX, y: receiver.presentation.midY)
        try #require(root.hitTest(receiver.convert(middle, to: root)) === receiver)
        try send(.leftMouseDown, middle)
        #expect(previews.last! == 1.5)
        try send(.leftMouseDragged, CGPoint(x: middle.x + receiver.geometry.itemLength / 2, y: middle.y))
        #expect(previews.last! == 2 && commits == [3])
        try send(.leftMouseUp, CGPoint(x: middle.x + receiver.geometry.itemLength / 2, y: middle.y))
        #expect(commits == [3, 2])
    }

    @Test func sidebarPlateHasOneMaterialWithConcentricButtonAtBothEndpoints() {
        for side in [true, false] {
            let layout = WorkbenchShellLayout(viewport: .init(width: 1280, height: 800), navigationTop: 8,
                requested: .init(), leading: true, trailing: true)
            let panel = layout.panel(leading: side)
            for progress: CGFloat in [0, 1] {
                let width = WorkbenchSidebarPlate.extent(progress, end: panel.width)
                let height = WorkbenchSidebarPlate.extent(progress, end: panel.height)
                #expect(width == (progress == 0 ? 36 : 288) && height == (progress == 0 ? 36 : 740))
                let diameter: CGFloat = progress == 0 ? 36 : 28
                let inset: CGFloat = progress == 0 ? 0 : 4
                let x = side ? panel.minX + inset + diameter / 2 : panel.maxX - inset - diameter / 2
                #expect(x == (side ? 26 : 1254))
                #expect(panel.minY + inset + diameter / 2 == 70)
            }
        }
    }

    @Test func categoryRefractionSamplesRealContentAndPreservesTransparency() throws {
        func pixels(enabled: Bool, offset: CGFloat) throws -> [NSColor] {
            let probe = Canvas { context, _ in
                for x in stride(from: CGFloat(0), to: 256, by: 8) {
                    context.fill(Path(CGRect(x: x + offset, y: 0, width: 2, height: 36)), with: .color(.black))
                }
            }.frame(width: 256, height: 36)
                .modifier(WorkbenchCategoryRefraction(origin: 64.5, enabled: enabled))
            let renderer = ImageRenderer(content: probe); renderer.scale = 2
            let image = try #require(renderer.cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            return try (0..<72).flatMap { y in try (0..<512).map { x in try #require(bitmap.colorAt(x: x, y: y)) } }
        }
        let plain = try pixels(enabled: false, offset: 0)
        let bent = try pixels(enabled: true, offset: 0)
        let moved = try pixels(enabled: true, offset: 2)
        let changed = plain.indices.filter { plain[$0] != bent[$0] }
        #expect(changed.count > 60, "The actual shader must bend source pixels, not just add a rim")
        #expect(changed.allSatisfy { (129...254).contains($0 % 512) }, "No effect outside the selected lens")
        let interior = (20..<52).flatMap { y in (150..<232).map { y * 512 + $0 } }
        #expect(interior.filter { bent[$0].alphaComponent < 0.05 }.count > 500,
                "Clear source must remain transmissive, not become an opaque replacement plate")
        #expect(interior.contains { bent[$0] != moved[$0] }, "Refraction must follow changed source content")
    }

    @Test func categoryFeedbackUsesTheUnengagedSlotInBothRenderingBranches() throws {
        let sizeScale = 2
        // The delivery measurements use 8-bit sRGB channels from a composited window.
        typealias Pixel = SIMD3<UInt8>
        func byte(_ component: CGFloat) -> UInt8 {
            UInt8(clamping: Int((component * 255).rounded()))
        }
        func channelDistance(_ a: Pixel, _ b: Pixel) -> Int {
            max(abs(Int(a.x) - Int(b.x)), abs(Int(a.y) - Int(b.y)), abs(Int(a.z) - Int(b.z)))
        }
        func pixels(geometry: WorkbenchSegmentGeometry, selection: CGFloat, feedback: String?,
                    material: WorkbenchLocalAppearance.Material, scheme: ColorScheme) throws -> [Pixel] {
            var appearance = WorkbenchAppearance()
            appearance.local = WorkbenchLocalAppearance(material: material)
            var preferences = ChatDisplayPreferences()
            preferences.appearance = appearance
            let renderer = ImageRenderer(content: WorkbenchCategoryLensTrack(selection: selection,
                titles: ["文本", "图像", "视频", "音频"], hovered: feedback == "hover" ? 1 : nil,
                pressed: feedback == "press" ? 1 : nil, focused: feedback == "focus" ? 1 : nil,
                geometry: geometry)
                .environment(\.chatDisplayPreferences, preferences)
                .environment(\.colorScheme, scheme)
                .background(appearance.palette(for: scheme).canvasColor))
            // Compare the composited surface visible to the user, including its text and antialiasing.
            renderer.isOpaque = true
            renderer.scale = CGFloat(sizeScale)
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            try #require(bitmap.pixelsWide == Int(geometry.slotSize.width * CGFloat(sizeScale)))
            try #require(bitmap.pixelsHigh == Int(geometry.slotSize.height * CGFloat(sizeScale)))
            return try (0..<bitmap.pixelsHigh).flatMap { y in
                try (0..<bitmap.pixelsWide).map { x in
                    let color = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    return Pixel(byte(color.redComponent), byte(color.greenComponent), byte(color.blueComponent))
                }
            }
        }
        for geometry in [WorkbenchSegmentGeometry(), .init(length: 232, thickness: 28, compactNavigation: true)] {
            let width = Int(geometry.slotSize.width) * sizeScale
            let slot = geometry.lens(1, engagement: 0)
            let tolerance = WorkbenchSegmentGeometry.shape.inset(by: -1).path(in: slot)
            for material: WorkbenchLocalAppearance.Material in [.solid, .glass] {
                for scheme: ColorScheme in [.light, .dark] {
                    for selection: CGFloat in [0, 1] {
                        func frame(_ state: String?) throws -> [Pixel] {
                            try pixels(geometry: geometry, selection: selection, feedback: state,
                                       material: material, scheme: scheme)
                        }
                        let cold = try frame(nil)
                        let firstNeutral = try frame(nil)
                        let rest = try frame(nil)
                        let outside = rest.indices.filter { i in
                            let center = CGPoint(x: (CGFloat(i % width) + 0.5) / CGFloat(sizeScale),
                                                 y: (CGFloat(i / width) + 0.5) / CGFloat(sizeScale))
                            return !tolerance.contains(center)
                        }
                        func outsideDistance(_ first: [Pixel], _ second: [Pixel]) -> Int {
                            outside.map { channelDistance(first[$0], second[$0]) }.max() ?? 0
                        }
                        let identity = "\(material)/\(scheme) selection=\(selection) width=\(width)"
                        // Unchanged 8-bit glyphs and lens compositing vary by one channel level on this renderer.
                        // Bound the neutral noise independently of each feedback frame and keep the 1 pt spatial limit.
                        let neutralPeak = max(outsideDistance(cold, firstNeutral), outsideDistance(firstNeutral, rest))
                        try #require(neutralPeak <= 1, "Neutral sRGB variation for \(identity): \(neutralPeak)")
                        for feedback in ["hover", "press", "focus"] {
                            let active = try frame(feedback)
                            let restored = try frame(nil)
                            try #require(active.count == rest.count && restored.count == rest.count)
                            let restoredPeak = outsideDistance(rest, restored)
                            try #require(restoredPeak <= 1, "Neutral sRGB variation following \(identity) \(feedback): \(restoredPeak)")
                            let changed = rest.indices.filter { channelDistance(rest[$0], active[$0]) > 1 }
                            #expect(changed.count > 20)
                            let leaked = outside.filter { channelDistance(rest[$0], active[$0]) > 1 }
                            #expect(leaked.isEmpty,
                                    "Feedback outside slot for \(identity) \(feedback): \(leaked.prefix(32))")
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
            #expect(WorkbenchSegmentGeometry.shape.inset(by: inset).path(in: rect) ==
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

    /// Production lens paint samples for inspecting glyph alignment and the
    /// reduced-effects selection marker. This is not a native-window screenshot.
    @Test func categoryLensPaintSamples() throws {
        let titles = ["文本", "图像", "视频", "音频"]
        var lightweight = ChatDisplayPreferences()
        lightweight.appearance = WorkbenchAppearance(lightweight: true)
        let samples = HStack(spacing: 20) {
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                VStack(spacing: 16) {
                    ForEach([CGFloat(0), 1, 1.5, 2, 3], id: \.self) { position in
                        WorkbenchCategoryLensTrack(selection: position, titles: titles)
                            .padding(4).workbenchPanel(in: Capsule())
                    }
                    WorkbenchCategoryLensTrack(selection: 2, titles: titles)
                        .padding(4).workbenchPanel(in: Capsule())
                        .environment(\.chatDisplayPreferences, lightweight)
                    WorkbenchCategoryLensTrack(selection: 0, titles: titles, hovered: 1)
                        .padding(4).workbenchPanel(in: Capsule())
                    WorkbenchCategoryLensTrack(selection: 1, titles: titles, hovered: 1)
                        .padding(4).workbenchPanel(in: Capsule())
                }.padding(20).workbenchTheme().environment(\.colorScheme, scheme)
            }
        }
        let renderer = ImageRenderer(content: samples)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        #expect(image.width > 1000 && image.height > 500)
        if let directory = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] {
            let bitmap = NSBitmapImageRep(cgImage: image)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("lens-paint-samples.png"))
        }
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
    @Test func buttonBodiesReceivePaddingEdgesAndCancelOutsideRelease() throws {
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
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        settle()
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
                settle()
                #expect(calls == expected)
            }
            let before = calls
            try #require(HostingControlClick.send(to: button, in: host, unitPoint: CGPoint(x: 1 + 3 / frame.width, y: 0.5)))
            settle()
            #expect(calls == before)
            try #require(HostingControlClick.send(to: button, in: host, releaseAt: CGPoint(x: 1.8, y: 0.5)))
            settle()
            #expect(calls == before)
        }
        let enabledCalls = calls
        host.rootView = root(disabled: true)
        settle()
        for id in ["circle", "icon", "primary", "row"] {
            try #require(HostingControlClick.send(to: element(id), in: host))
            settle()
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
    func appearancePreviewKeepsCardPaletteTogetherInOppositeHostScheme(width: CGFloat, theme: ChatDisplayPreferences.Theme) throws {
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
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            window.contentView = nil; window.close()
        }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        host.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        // Form's accessibility children can be absent in a component host. The
        // preview heading is the only full-width, tall custom plate in this form.
        let plates = descendants(host).compactMap { $0 as? WorkbenchBackgroundNSView }
            .filter { !$0.isCanvas }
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
