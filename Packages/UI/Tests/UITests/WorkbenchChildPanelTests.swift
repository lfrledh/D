import AppKit
import SwiftUI
import Testing
import DWorkbench
@testable import UI

@Suite(.serialized) @MainActor struct WorkbenchChildPanelTests {
    /// Measure native layout rectangles, not the glyph bounds reported by VoiceOver.
    private struct Ruler: NSViewRepresentable {
        let name: String
        init(_ name: String) { self.name = name }
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.identifier = NSUserInterfaceItemIdentifier(name)
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    /// Exercise the mounted title and the first actual child, including the
    /// extra hosting boundary used when returning to a parent panel.
    @Test func childTitleAndFirstLineShareTheirLeadingEdge() async throws {
        typealias Size = WorkbenchChildPanelSize
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        HostingControlClick.attachAccessibilityClient()
        window.center()
        HostingControlClick.presentKeyWindow(window)
        let preferences = ChatDisplayPreferencesState()
        let first = Text(verbatim: "First").accessibilityIdentifier("fixture-first").background(Ruler("fixture-first"))
        let form = WorkbenchSheetForm {
            Section {
                first
            } header: {
                Text(verbatim: "Section").accessibilityIdentifier("fixture-heading").background(Ruler("fixture-heading"))
            } footer: {
                Text(verbatim: "Note").accessibilityIdentifier("fixture-note").background(Ruler("fixture-note"))
            }
        }
        let question = WorkbenchChildSections(size: .ask) {
            first
        } actions: {
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("fixture-cancel").background(Ruler("fixture-cancel"))
            Button("OK") {}.accessibilityIdentifier("fixture-accept").background(Ruler("fixture-accept"))
        }
        let cases: [(Size, AnyView)] = [
            (.ask, AnyView(question)), (.form, AnyView(first)), (.read, AnyView(first)),
            (.browse, AnyView(form)), (.settings, AnyView(form))
        ]
        for (points, title) in [(12, "Title"), (28, "标题")] {
            var value = preferences.preferences
            value.textPointSize = points
            value.appearance?.motion = 0
            try #require(preferences.update(value))
            let parent = try #require(WorkbenchChildPanelHandle(owner: window, title: "Parent",
                content: AnyView(Text("Parent")), preferences: preferences, language: nil, size: .browse))
            defer { parent.close() }
            for (size, content) in cases {
                let child = try #require(WorkbenchChildPanelHandle(owner: window, title: title, content: content,
                    preferences: preferences, language: nil, size: size))
                defer { child.close() }
                let overlay = try #require(WorkbenchChildPanels.frontmostSurface(on: window))
                let host = try #require(overlay.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
                let titleID = size == .settings ? "fixture-heading" : "child-panel-title"
                func locate(_ id: String, in view: NSView) -> NSView? {
                    if id == "child-panel-title",
                       let anchor = view as? WorkbenchPanelTitleControl.Anchor, anchor.titleRegion { return anchor }
                    if view.identifier?.rawValue == id { return view }
                    for subview in view.subviews {
                        if let match = locate(id, in: subview) { return match }
                    }
                    return nil
                }
                var lastFrame: CGRect?
                for _ in 0..<50 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    overlay.layoutSubtreeIfNeeded()
                    host.layoutSubtreeIfNeeded()
                    HostingControlClick.pumpRunLoop(for: 0.01)
                    if lastFrame == host.frame, locate(titleID, in: host) != nil,
                       let row = locate("fixture-first", in: host), !row.bounds.isEmpty { break }
                    lastFrame = host.frame
                    await Task.yield()
                }
                func frame(_ id: String) throws -> CGRect {
                    let element = try #require(locate(id, in: host), "\(size) \(id)")
                    let rect = host.convert(element.bounds, from: element)
                    try #require(!rect.isEmpty && host.bounds.intersects(rect))
                    return rect
                }
                // Settings supplies its own title. Check the shared form's
                // section heading instead of expecting a second host title.
                let heading = try frame(titleID)
                let row = try frame("fixture-first")
                let grouped = size == .settings || size == .browse
                let expected: CGFloat = grouped ? 26 : 20
                print("sheet-alignment", size, points, "title", heading.minX, "first", row.minX, "target", expected)
                #expect(abs(heading.minX - expected) <= 0.5, "\(size) at \(points) pt")
                #expect(abs(heading.minX - row.minX) <= 0.5, "\(size) at \(points) pt")
                if grouped {
                    let section = try frame("fixture-heading"), note = try frame("fixture-note")
                    #expect(abs(section.minX - row.minX) <= 0.5 && abs(note.minX - row.minX) <= 0.5)
                }
                if size == .ask {
                    let cancel = try frame("fixture-cancel"), accept = try frame("fixture-accept")
                    #expect(abs(cancel.minX - expected) <= 0.5)
                    #expect(abs(host.bounds.maxX - accept.maxX - expected) <= 0.5)
                }
            }
        }
    }

    @Test func dirtyCloseNeverDiscardsAndFailureKeepsDraft() async {
        let gate = WorkbenchChildCloseGate()
        var closes = 0, saves = 0
        gate.commit = { closes += 1 }
        gate.update(dirty: true, busy: false, save: { saves += 1; throw NSError(domain: "controlled-save", code: 1) })
        gate.requestClose(); #expect(gate.asksToClose); #expect(closes == 0)
        gate.saveAndClose()
        for _ in 0..<10 { await Task.yield() }
        #expect(saves == 1); #expect(closes == 0); #expect(gate.asksToClose); #expect(gate.failure != nil)
        gate.requestClose() // outside/Escape on confirmation only cancels that intent
        #expect(!gate.asksToClose); #expect(closes == 0)
        gate.requestClose(); gate.discard(); #expect(closes == 1)
    }
    @Test func closeSavePreservesTypedCauseAndArgumentsUntilRetrySucceeds() async throws {
        let errors: [any Error] = [ProjectStoreError.io("controlled ENOSPC", presentationCode: "project.failure.systemError", arguments: ["systemCode": "28"]),
                      WorkflowIssue("controlled named failure", code: "project.failure.unsafePath", arguments: ["path": "sample.png"])]
        for error in errors {
            let issue = try #require(WorkflowIssue.presentation(for: error))
            let gate = WorkbenchChildCloseGate(); var closes = 0
            gate.commit = { closes += 1 }
            gate.update(dirty: true, busy: false, save: { throw error })
            gate.requestClose(); gate.saveAndClose()
            for _ in 0..<10 { await Task.yield() }
            #expect(gate.failureKey == issue.code && gate.failureArguments == issue.arguments)
            #expect(gate.asksToClose && closes == 0)
            gate.update(dirty: true, busy: false, save: {})
            gate.saveAndClose()
            for _ in 0..<10 { await Task.yield() }
            #expect(closes == 1 && gate.failure == nil && gate.failureKey == nil && gate.failureArguments.isEmpty)
        }
    }
    @Test func pendingCloseWaitsForSaveAndDoesNotSubmitTwice() async {
        let gate = WorkbenchChildCloseGate(); var closes = 0
        gate.commit = { closes += 1 }
        gate.update(dirty: true, busy: true, save: nil)
        gate.requestClose(); gate.requestClose(); #expect(closes == 0)
        gate.update(dirty: false, busy: false, save: nil)
        for _ in 0..<10 { await Task.yield() }
        #expect(closes == 1)
    }
    @Test func downloadAndGeneralPanelsFitParentWithoutChangingIt() {
        for size in [CGSize(width: 1080, height: 680), CGSize(width: 1920, height: 1080)] {
            let result = WorkbenchChildPanelSize(download: true).resolve(in: size)
            #expect(result.width <= 840 && result.height <= 560)
            #expect(result.width <= size.width - 64 && result.height <= size.height - 64)
            let general = WorkbenchChildPanelSize(width: 1200, height: 900).resolve(in: size)
            #expect(general.width <= size.width - 48 && general.height <= size.height - 48)
        }
    }
    @Test func toolsStayInSharedCenterAndAvoidRunDock() {
        for width: CGFloat in [1080, 1280, 1920] {
            for right in [false, true] {
                for expanded in [false, true] {
                    let shell = WorkbenchShellLayout(viewport: .init(width: width, height: 800), navigationTop: 48,
                        requested: .init(leading: 320, trailing: 360), leading: true, trailing: right)
                    let panel = expanded ? WorkbenchFloatingLayout.runPanelHeight(available: shell.center.height) : 0
                    let tools = WorkbenchFloatingLayout.canvasTools(center: shell.center, dockWidth: 288, toolsWidth: 104, runPanelHeight: panel)
                    #expect(tools.width == 104 && tools.height == 36 && shell.center.contains(tools))
                    #expect(tools.maxX == shell.center.maxX - 8)
                    let dock = CGRect(x: shell.center.midX - 144, y: shell.center.maxY - 52, width: 288, height: 44)
                    #expect(!tools.intersects(dock))
                    #expect(shell.panel(leading: true).minY == 52 && shell.panel(leading: false).maxY == 792)
                }
            }
        }
    }
    @Test func toolsKeepTheirSpecifiedInsetOrClearTheActualDock() {
        let cases: [(CGFloat, CGFloat)] = [(672, 12), (360, 60)]
        for (width, bottomOffset) in cases {
            let center = CGRect(x: 304, y: 52, width: width, height: 740)
            let tools = WorkbenchFloatingLayout.canvasTools(center: center, dockWidth: 284, toolsWidth: 108)
            #expect(tools.maxX == center.maxX - 8)
            #expect(tools.maxY == center.maxY - bottomOffset)
        }
    }
    @Test func responsiveDefaultsAndDragLimitPreserveTheCenter() {
        let state = WorkbenchSidebarState()
        for (width, side, center): (CGFloat, CGFloat, CGFloat) in [(1080, 256, 536), (1100, 256, 556), (1280, 288, 672)] {
            let viewport = CGSize(width: width, height: 800)
            let layout = WorkbenchShellLayout(viewport: viewport, navigationTop: 8,
                requested: state.requestedWidths(at: width), leading: true, trailing: true)
            #expect(layout.widths.leading == side && layout.widths.trailing == side)
            #expect(layout.center.width == center)
            let dragged = WorkbenchShellLayout(viewport: viewport, navigationTop: 8,
                requested: .init(leading: width, trailing: width), leading: true, trailing: true)
            #expect(dragged.widths.leading == (width - 392) / 2 && dragged.widths.trailing == (width - 392) / 2)
            #expect(dragged.center.width == 360)
        }
    }
    @Test func requestedWidthsSurviveNarrowWindowAndShellHasOneGeometry() {
        let state = WorkbenchSidebarState(); state.leadingOverride = 370; state.trailingOverride = 350
        for width: CGFloat in [1440, 1080, 1440] {
            let shell = WorkbenchShellLayout(viewport: .init(width:width,height:740),navigationTop:48,
                requested:state.requestedWidths(at: width),leading:true,trailing:true)
            #expect(shell.panel(leading:true).minY == shell.panel(leading:false).minY)
            #expect(shell.panel(leading:true).maxY == shell.panel(leading:false).maxY)
            #expect(shell.center.width >= 360)
        }
        #expect(state.leadingOverride == 370 && state.trailingOverride == 350)
    }

}

extension WorkbenchChildPanelTests {
    @Test func repeatedEmptyComposerCallbacksKeepTheFirstRealOwner() {
        let empty = UUID(), created = UUID(), other = UUID()
        #expect(ChatComposerIdentity.resolve(captured: empty, empty: empty, created: nil, selected: nil) == .empty)
        #expect(ChatComposerIdentity.resolve(captured: empty, empty: empty, created: created, selected: created) == .current(created))
        #expect(ChatComposerIdentity.resolve(captured: empty, empty: empty, created: created, selected: other) == .stale)
        #expect(ChatComposerIdentity.resolve(captured: created, empty: empty, created: created, selected: other) == .stale)
    }
    @Test func acceptanceDoesNotAnimateHistoryOrRestoration() {
        let owner = NSObject(), session = UUID()
        let old = ChatMessageAcceptance(owner: ObjectIdentifier(owner), session: session, loaded: true, visible: true, count: 1)
        let next = ChatMessageAcceptance(owner: ObjectIdentifier(owner), session: session, loaded: true, visible: true, count: 2)
        #expect(next.acceptsArrival(after: old))
        #expect(!next.acceptsArrival(after: next))
        #expect(!next.acceptsArrival(after: .init(owner: ObjectIdentifier(owner), session: UUID(), loaded: true, visible: true, count: 0)))
        #expect(!next.acceptsArrival(after: .init(owner: ObjectIdentifier(owner), session: session, loaded: false, visible: true, count: 0)))
        #expect(!next.acceptsArrival(after: .init(owner: ObjectIdentifier(owner), session: session, loaded: true, visible: false, count: 0)))
    }
    @Test func terminationWaitersAreResolvedOnceAndCannotDiscardAppliedSave() async {
        let gate = WorkbenchChildCloseGate()
        gate.update(dirty: true, busy: true, allowsDiscard: false, save: {})
        let first = Task { await gate.waitForClose() }
        let second = Task { await gate.waitForClose() }
        for _ in 0..<10 { await Task.yield() }
        #expect(gate.hasCloseWaiter)
        gate.keepEditing(); #expect(gate.hasCloseWaiter)
        gate.update(dirty: true, busy: false, allowsDiscard: false, save: {})
        for _ in 0..<10 { await Task.yield() }
        gate.discard(); #expect(gate.hasCloseWaiter)
        gate.keepEditing()
        let firstResult = await first.value, secondResult = await second.value
        #expect(!firstResult && !secondResult)
        let final = Task { await gate.waitForClose() }
        for _ in 0..<10 { await Task.yield() }
        _ = gate.finishClose()
        #expect(await final.value)
        gate.invalidate(); #expect(!gate.hasCloseWaiter)
    }
    @Test func smallWindowRunPanelLeavesToolClearance() {
        let shell = WorkbenchShellLayout(viewport:.init(width:1080,height:500),navigationTop:48,
            requested:.init(leading:320,trailing:320),leading:true,trailing:true)
        let h = WorkbenchFloatingLayout.runPanelHeight(available:shell.center.height)
        let tools = WorkbenchFloatingLayout.canvasTools(center: shell.center, dockWidth: 346, toolsWidth: 109, runPanelHeight: h)
        let dock = CGRect(x: shell.center.minX, y: shell.center.maxY - 8 - 44 - 8 - h, width: shell.center.width, height: 44 + 8 + h)
        #expect(!tools.intersects(dock))
    }
    @Test func rateHasOneIdentityAndDoesNotInventProgress() {
        var rate = ModelDownloadRate(); let now = ContinuousClock.now
        let id = ModelDownloadRate.Identity(task:UUID(),attempt:UUID(),generation:UUID())
        rate.sample(identity:id,bytes:100,now:now)
        #expect(rate.bytesPerSecond == nil)
        rate.sample(identity:id,bytes:200,now:now.advanced(by:.seconds(1)))
        #expect(rate.bytesPerSecond == 100)
        rate.sample(identity:id,bytes:50,now:now.advanced(by:.seconds(2)))
        #expect(rate.bytesPerSecond == nil)
        rate.sample(identity:nil,bytes:50,now:now.advanced(by:.seconds(3)))
        #expect(rate.identity == nil)
    }
}


extension WorkbenchChildPanelTests {
    @Test func initialPanelHostAcceptsEscapeWithoutClickingAnEditor() throws {
        let window = NSWindow(contentRect: .init(x:0,y:0,width:1080,height:740), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSView()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-child-escape-" + UUID().uuidString)
        defer { window.close(); try? FileManager.default.removeItem(at: root) }
        let preferences = ChatDisplayPreferencesState(appearanceDirectory: root)
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Parent", content: AnyView(Text("Controlled panel")), preferences: preferences, language: nil))
        let host = try #require(WorkbenchChildPanels.frontmostSurface(on: window)?.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        let gate = host.closeGate; var closes = 0
        let cards = WorkbenchCommandScope()
        let marker = WorkbenchCommandWindow.View(scope: cards)
        host.addSubview(marker)
        #expect(cards.permitsModelCardHover)
        gate.commit = { closes += 1 }
        #expect(host.acceptsFirstResponder)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        gate.update(dirty: true, busy: false, save: nil)
        host.keyDown(with: event)
        #expect(gate.asksToClose && closes == 0)
        #expect(!cards.permitsModelCardHover)
        host.keyDown(with: event)
        #expect(!gate.asksToClose && closes == 0)
        #expect(cards.permitsModelCardHover)
        let child = try #require(WorkbenchChildPanelHandle(owner: window, title: "Child", content: AnyView(Text("Nested panel")), preferences: preferences, language: nil))
        #expect(!cards.permitsModelCardHover)
        host.keyDown(with: event) // A stale parent responder must not close either surface.
        #expect(!gate.asksToClose && closes == 0 && child.isVisible && panel.isVisible)
        child.close()
        #expect(cards.permitsModelCardHover)
        gate.update(dirty: false, busy: false, save: nil)
        host.keyDown(with: event)
        #expect(closes == 1)
        panel.close()
        #expect(!cards.permitsModelCardHover)
        host.keyDown(with: event) // Detached host is inert.
        #expect(closes == 1)
    }
}


extension WorkbenchChildPanelTests {
    @Test func retainedDraftContributionsCannotOverwriteEachOther() async {
        let gate = WorkbenchChildCloseGate(), first = UUID(), second = UUID()
        var writes: [Int] = [], closes = 0
        gate.commit = { closes += 1 }
        gate.register(first, dirty: true, busy: false, allowsDiscard: true, save: { writes.append(1) })
        gate.register(second, dirty: false, busy: false, allowsDiscard: true, save: nil)
        gate.requestClose(); #expect(gate.asksToClose && gate.save != nil)
        gate.keepEditing()
        gate.register(second, dirty: true, busy: false, allowsDiscard: false, save: { writes.append(2); throw NSError(domain:"second-draft",code:1) })
        gate.requestClose(); gate.discard(); #expect(closes == 0)
        gate.saveAndClose()
        for _ in 0..<10 { await Task.yield() }
        #expect(writes == [1,2] && gate.failure != nil && gate.asksToClose && closes == 0)
        gate.unregister(first); #expect(gate.dirty)
        gate.keepEditing(); gate.unregister(second); #expect(!gate.dirty)
        gate.requestClose(); #expect(closes == 1)
    }
}


extension WorkbenchChildPanelTests {
    @Test func orphanedEscapeIsBoundToOwnerAndNeverStealsChildInput() throws {
        let window = NSWindow(contentRect: .init(x:0,y:0,width:1080,height:740), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSView()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-orphan-escape-" + UUID().uuidString)
        defer { window.close(); try? FileManager.default.removeItem(at: root) }
        let preferences = ChatDisplayPreferencesState(appearanceDirectory: root)
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Controlled", content: AnyView(Text("Panel")), preferences: preferences, language: nil))
        let host = try #require(WorkbenchChildPanels.frontmostSurface(on: window)?.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        func key(_ code: UInt16 = 53, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location:.zero, modifierFlags:modifiers, timestamp:0, windowNumber:window.windowNumber,
                context:nil, characters:"\u{1b}", charactersIgnoringModifiers:"\u{1b}", isARepeat:false, keyCode:code))
        }
        window.makeFirstResponder(window)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) === host.closeGate)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(53,.command), on:window) == nil)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(36), on:window) == nil)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:nil) == nil)
        window.makeFirstResponder(host)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) == nil)
        let editor = NSTextView(); window.contentView?.addSubview(editor); window.makeFirstResponder(editor)
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) == nil)
        let popup = try #require(WorkbenchPopupOverlay.present(from:host,contextID:"child-menu",title:"Menu",items:[.init(id:"one",title:"One",action:{})],
            style:.init(owner:nil,palette:.defaultLight,strength:0.55,drawsGlass:true,legacyFill:nil,readability:.init()),validContext:{true}))
        window.makeFirstResponder(window) // A menu remains the Escape owner even if its focus is displaced.
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) == nil)
        popup.keyDown(with:try key())
        #expect(!WorkbenchPopupOverlay.isPresented(on:window))
        window.makeFirstResponder(window)
        let nested = try #require(WorkbenchChildPanelHandle(owner:window,title:"Nested",content:AnyView(Text("Child")),preferences:preferences,language:nil))
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) !== host.closeGate)
        nested.close(); panel.close()
        #expect(WorkbenchChildPanels.orphanedEscapeTarget(try key(), on:window) == nil)
    }
}


extension WorkbenchChildPanelTests {
    @Test func fileDropUsesLiveTopPanelRegionAndDoesNotInterceptClicks() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 740), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSView()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D-child-file-drop-" + UUID().uuidString)
        defer { window.close(); try? FileManager.default.removeItem(at: root) }
        let preferences = ChatDisplayPreferencesState(appearanceDirectory: root)
        let panel = try #require(WorkbenchChildPanelHandle(owner: window, title: "Model form", content: AnyView(Text("Controlled form")), preferences: preferences, language: nil))
        let surface = try #require(WorkbenchChildPanels.frontmostSurface(on: window)); surface.layoutSubtreeIfNeeded()
        let host = try #require(surface.subviews.compactMap { $0 as? WorkbenchChildHostingView }.first)
        let target = WorkbenchChildFileDrop.Anchor(frame: .init(x: 20, y: 80, width: 300, height: 150))
        var received: [URL] = []; target.enabled = true; target.receive = { received += $0; return true }
        host.addSubview(target); target.attach()
        #expect(target.hitTest(.init(x: 30, y: 90)) == nil)
        #expect(host.registeredDraggedTypes.contains(.fileURL))
        let info = ChildFileDropInfo(urls: [URL(fileURLWithPath: "/tmp/controlled-model")])
        info.draggingDestinationWindow = window
        info.draggingLocation = target.convert(.init(x: 30, y: 30), to: nil)
        #expect(host.draggingEntered(info) == .copy)
        #expect(host.prepareForDragOperation(info) && host.performDragOperation(info))
        #expect(received.count == 1 && received[0].path == "/tmp/controlled-model")
        info.draggingLocation = target.convert(.init(x: 301, y: 30), to: nil)
        #expect(host.draggingUpdated(info).isEmpty && !host.performDragOperation(info))
        target.frame.size = .init(width: 400, height: 200)
        #expect(host.draggingUpdated(info) == .copy, "Resize uses the current anchor bounds")
        host.closeGate.asksToClose = true
        #expect(!host.performDragOperation(info)); host.closeGate.asksToClose = false
        target.enabled = false; #expect(!host.prepareForDragOperation(info)); target.enabled = true
        let child = try #require(WorkbenchChildPanelHandle(owner: window, title: "Nested", content: AnyView(Text("Child")), preferences: preferences, language: nil))
        #expect(host.draggingEntered(info).isEmpty && !host.performDragOperation(info)); child.close()
        let many = ChildFileDropInfo(urls: [URL(fileURLWithPath: "/tmp/a"), URL(fileURLWithPath: "/tmp/b")])
        many.draggingDestinationWindow = window; many.draggingLocation = info.draggingLocation
        #expect(host.draggingEntered(many).isEmpty)
        // Even a mixed legacy item must not reach NSURL / NSFilePromiseReceiver.
        info.draggingPasteboard.clearContents()
        let mixed = NSPasteboardItem()
        mixed.setString("file:///tmp/controlled-model", forType: .fileURL)
        mixed.setData(Data("invalid internal payload".utf8), forType: .init("org.d-workbench.canvas-item"))
        info.draggingPasteboard.writeObjects([mixed])
        #expect(host.draggingEntered(info).isEmpty && !host.prepareForDragOperation(info))
        #expect(!host.performDragOperation(info) && received.count == 1)
        target.detach(); target.removeFromSuperview(); panel.close()
        #expect(host.fileDropTarget == nil && received.count == 1)
    }
}

@MainActor private final class ChildFileDropInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingDestinationWindow: NSWindow?
    var draggingLocation = NSPoint(x: 100, y: 80)
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    init(urls: [URL]) {
        super.init()
        draggingPasteboard.writeObjects(urls as [NSURL])
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
        classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
