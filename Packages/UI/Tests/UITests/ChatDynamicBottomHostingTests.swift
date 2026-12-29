import DTestSupport
import AppKit
import DInference
import Foundation
import DWorkbench
import SwiftUI
import Testing
import XCTest
@testable import UI

// XCTest owns the AppKit event loop; Swift Testing may exit during native tracking.
@MainActor final class ChatDynamicBottomHostingTests: XCTestCase {
    func testReadingMarkerPreservesTwoInternalPositions() throws {
        // Component geometry only. Real session navigation is an ordinary-App gate.
        final class FlippedDocument: NSView { override var isFlipped: Bool { true } }
        let document = FlippedDocument(frame: .init(x: 0, y: 0, width: 600, height: 4000))
        let marker = NSView(frame: .init(x: 0, y: 80, width: 600, height: 3600))
        document.addSubview(marker)
        let scroll = NSScrollView(frame: .init(x: 0, y: 0, width: 600, height: 500))
        scroll.documentView = document
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        let owner = ChatReadingMarkers(), sessionID = UUID(), messageID = UUID()
        owner.register(marker, messageID: messageID, sessionID: sessionID)
        marker.isHidden = true
        XCTAssertNil(owner.capture(sessionID: sessionID, path: [messageID]))
        marker.isHidden = false
        for target in [CGFloat(500), 1200] {
            scroll.contentView.scroll(to: .init(x: 0, y: target))
            scroll.reflectScrolledClipView(scroll.contentView)
            let point = try XCTUnwrap(owner.capture(sessionID: sessionID, path: [messageID]))
            XCTAssertGreaterThan(point.offset, 100)
            scroll.contentView.scroll(to: .init(x: 0, y: 80))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertTrue(owner.restore(point, sessionID: sessionID))
            let restored = try XCTUnwrap(owner.capture(sessionID: sessionID, path: [messageID]))
            XCTAssertEqual(restored.offset, point.offset, accuracy: 0.5)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, target, accuracy: 0.5)
            XCTAssertFalse(owner.restore(point, sessionID: UUID()), "Never restore another session's marker")
            marker.frame.size.width = 500
            scroll.contentView.scroll(to: .init(x: 0, y: 80))
            XCTAssertFalse(owner.restore(point, sessionID: sessionID), "A temporary layout mismatch must not consume restoration")
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
            marker.frame.size.width = 600
            marker.frame.size.height = 3000
            XCTAssertFalse(owner.restore(point, sessionID: sessionID))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
            marker.frame.size.height = 3600
            XCTAssertTrue(owner.restore(point, sessionID: sessionID))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, target, accuracy: 0.5)
            marker.frame.size.height = 600
            marker.isHidden = true
            XCTAssertFalse(owner.restore(point, sessionID: sessionID, reflow: true))
            marker.isHidden = false
            XCTAssertTrue(owner.restore(point, sessionID: sessionID, reflow: true))
            XCTAssertNotNil(owner.capture(sessionID: sessionID, path: [messageID]))
            marker.frame.size.height = 3600
            let unreachable = ChatReadingPoint(messageID: messageID, offset: 9000, width: point.width, height: point.height)
            XCTAssertFalse(owner.restore(unreachable, sessionID: sessionID), "A clamped scroll is not restoration")
        }
        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
        let aligned = try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertTrue(aligned.isAligned)
        XCTAssertEqual(aligned.messageSize, marker.frame.size)
        XCTAssertEqual(aligned.viewportSize, scroll.contentView.bounds.size)
        // A selected version can reveal its existing row before the shorter
        // SwiftUI layout virtualizes it; the later pass still confirms geometry.
        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID,
                                                   layoutIfNeeded: false)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: UUID(), layoutIfNeeded: false))
        // A subsequent layout shift must be observed, not assumed already aligned.
        marker.frame.origin.y += 100
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 180, accuracy: 0.5)
        XCTAssertTrue(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertNil(owner.alignTop(messageID: UUID(), sessionID: sessionID))
        // A retained, hidden short-version marker is not an actual scroll target.
        // Do not move the clip or declare success using its stale coordinates.
        scroll.contentView.scroll(to: .init(x: 0, y: 500))
        marker.isHidden = true
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID, layoutIfNeeded: false))
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 500, accuracy: 0.5)
        marker.isHidden = false
        document.isHidden = true
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 500, accuracy: 0.5)
        document.isHidden = false
        XCTAssertNotNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        marker.frame.size.height = 0
        let unavailable = ChatReadingPoint(messageID: messageID, offset: 500, width: 600, height: 3600)
        XCTAssertFalse(owner.restore(unavailable, sessionID: sessionID), "Unlaid-out markers must not consume restoration")
    }

    func testCompletedShortStreamCanJumpPastAdoptedListAndEmptyCancellation() async throws {
        try await exerciseCompletedStream(replay: false)
    }

    func testReplayedSiblingFollowsCompletedStreamWithoutChangingHistory() async throws {
        try await exerciseCompletedStream(replay: true)
    }

    func testReplayedSiblingFollowsNativeListAtCompactHeight() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true)
    }

    func testNativeListAtCompactHeightWithHiddenWorkflowAndParentDependency() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true, hiddenWorkflow: true)
    }

    func testNativeListWithHiddenSharedLibraryProjection() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true,
            hiddenWorkflow: true, sharedLibrary: true)
    }

    func testFirstResponseWithoutInspector() async throws {
        try await exerciseCompletedStream(replay: false, firstTurn: true)
    }

    private func exerciseCompletedStream(replay: Bool, firstTurn: Bool = false, nativeHistory: Bool = false,
                                         hiddenWorkflow: Bool = false, sharedLibrary: Bool = false) async throws {
        let app = NSApplication.shared, previousPolicy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(previousPolicy) }
        let fixture = ChatPresentationTests()
        var modelNode = try fixture.node()
        modelNode.parameters["seed"] = .text("4202")
        var session = ChatSession(title: "Dynamic bottom regression")
        session.configuration = modelNode
        let first = ChatMessage(parentID: nil, role: .user, text: "List reading corner tips")
        let partial = ChatMessage(parentID: first.id, role: .assistant, text: "", attemptID: UUID())
        let second = ChatMessage(parentID: partial.id, role: .user, text: "Give five tips")
        let cancelled = ChatMessage(parentID: second.id, role: .assistant, text: "", attemptID: UUID())
        // Fixed generated list from bottom-reproduced.json (2026-10-05): the
        // final item is short, unlike the earlier equal-length synthetic fixture.
        let nativeList = "1. Maximize vertical space by installing adjustable wall shelves to store books without consuming valuable floor area.\n2. Utilize an ottoman or storage stool to hide spare reading materials while providing a comfortable, plush seat.\n3. Hang a small book ladder on the wall or near a window to display favorite titles at eye level.\n4. Use a floor-to-ceiling bookcase with sliding doors to keep the collection organized and out of sight when not in use.\n5. Repurpose a sturdy box or crate as a movable side table for holding a current read or a cup of tea.\n6. Choose a multi-functional piece of furniture, such as a daybed, that can serve as both a reading chair and guest seating.\n7. Install a pocket organizer system on the inside of a closet door to hold lighter novels or magazines.\n8. Create a designated \"reading nook\" in an alcove or under a staircase using a bench and a single overhead shelf.\n9. Hang a fabric hanging organizer from a rod or hook to display paperbacks and readers in a tiered fashion.\n10. Use under-bed storage bins to stash books you plan to read later, keeping the immediate area clutter-free.\n11. Add a"
        let list = nativeHistory ? nativeList : (1...11).map { "\($0). Use adjustable shelves and comfortable lighting for a small reading corner with books and seating." }.joined(separator: "\n")
        var earlier = fixture.attempt(sessionID: session.id, user: first, assistant: partial,
            status: .partial, raw: list, node: modelNode)
        earlier.response = .init(rawText: list, finalText: list, finishReason: .length)
        var stopped = fixture.attempt(sessionID: session.id, user: second, assistant: cancelled,
            status: .cancelled, raw: "", node: modelNode)
        stopped.issue = "已停止；已接收的文字已保留。"
        session.messages = [first, partial, second, cancelled]; session.attempts = [earlier, stopped]
        let adopted = ChatTextRevision(messageID: partial.id, text: list)
        session.contextChoices = .init()
        session.contextChoices?.revisions = [adopted]; session.contextChoices?.adoptedRevisionIDs = [adopted.id]
        session.selectedLeafID = cancelled.id; session.draft = "Reply only OK."
        if firstTurn {
            session.messages = []; session.attempts = []
            session.selectedLeafID = nil; session.contextChoices = nil
            session.configuration?.parameters["thinking"] = .text("off")
            session.draft = "Suggest three different openings for a film about a lighthouse after the rain."
        }
        var replaySource: ChatAttempt?
        if replay {
            let prompt = ChatMessage(parentID: cancelled.id, role: .user, text: "Reply only OK.")
            let oldAnswer = ChatMessage(parentID: prompt.id, role: .assistant, text: "", attemptID: UUID())
            let messages = #"[{"role":"user","parts":[{"type":"text","text":"Reply only OK."}]}]"#
            var replayNode = modelNode
            replayNode.parameters["messagesJSON"] = .text(messages)
            var old = ChatAttempt(id: oldAnswer.attemptID!, sessionID: session.id,
                userMessageID: prompt.id, assistantMessageID: oldAnswer.id, node: replayNode,
                messagesJSON: messages,
                inputs: [:], systemPrompt: "", status: .completed)
            old.rawText = "OK"
            old.response = .init(rawText: "OK", finalText: "OK", finishReason: .stop)
            session.messages += [prompt, oldAnswer]; session.attempts.append(old)
            session.selectedLeafID = oldAnswer.id
            session.draft = "保留会话草稿 👩🏽‍🎨"
            replaySource = old
        }
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        if nativeHistory {
            state.sessions += [ChatSession(title: "Reading corner lighting"),
                               ChatSession(title: "集中验收"), ChatSession(title: "新对话")]
        }
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture.fixture(state, engine: engine,
            withWorkflowOwner: nativeHistory)
        func closeFixture() async throws {
            if nativeHistory {
                let closed = await model.projectSession.requestClose()
                XCTAssertTrue(closed)
                if closed { try FileManager.default.removeItem(at: root) }
            } else { try await fixture.close(store, root: root) }
        }
        var frames: [String: CGRect] = [:]
        let content = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialInspectorVisible: !firstTurn,
            initialSettingsVisible: true, initiallyFollowsBottom: firstTurn || replay, initiallyHasNewContent: !firstTurn && !replay)
            .observingLayout { frames[$0] = $1 }
        // This test supplies a fixed viewport, as in the stream/resize tests.
        // Negotiating a second ideal height for the lazy document can leave
        // the clip at its estimated bottom without laying out the last row.
        func fixedViewport<Content: View>(_ content: Content) -> NSView {
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            return host
        }
        let host: NSView
        if nativeHistory {
            host = fixedViewport(ChatBottomCompositionFixture(chat: chat, model: model,
                content: AnyView(content), includesHiddenWorkflow: hiddenWorkflow,
                libraryStore: sharedLibrary ? try SharedLibraryStore() : nil))
        } else { host = fixedViewport(content) }
        host.frame = .init(x: 0, y: 0, width: 1057, height: nativeHistory ? 520 : 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        defer { window.close() }
        do {
        try await host.waitForTestLayout { frames["transcript"] != nil }
        if let replaySource {
            try await chat.reproduce(replaySource.id, sessionID: session.id)
        } else {
            try await chat.send(sessionID: session.id)
        }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions == 1 }
        let startedCount = await engine.submissions
        XCTAssertEqual(startedCount, 1)
        if firstTurn { await engine.body("O") } else { await engine.emit("O") }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { chat.selectedSession?.attempts.last?.rawText == "O" }
        _ = try XCTUnwrap(chat.selectedSession?.attempts.last?.rawText == "O" && chat.isRunning ? true : nil,
            "Controlled stream did not expose its in-flight state")
        host.layoutSubtreeIfNeeded()
        print("D_DYNAMIC_BOTTOM", "in-flight O observed, host layout updated")
        let final = firstTurn ? """
        Opening options for the film:

        **Option one** — A lighthouse emerges from a bank of fog. The camera follows the last drops of rain down the glass.

        **Option two** — A gull glides between the light and a small boat. The sea is almost still.

        **Option three** — The beam of light sweeps across a face. A hand opens the window to the harbor.
        """ : "OK"
        if firstTurn {
            // textPartial is append-only for both raw and display channels.
            // The first O has already reached the mounted view.
            XCTAssertTrue(final.hasPrefix("O"))
            await engine.body(String(final.dropFirst()))
            try await waitForTestState(.seconds(2), onTimeout: { XCTFail($0.description) }) {
                chat.selectedSession?.attempts.last?.rawText == final
            }
        } else { await engine.emit("K") }
        await engine.drain(response: .init(rawText: final, finalText: final, finishReason: .stop))
        await chat.waitForCompletion()
        XCTAssertTrue(chat.selectedSession?.attempts.last?.status == .completed)
        XCTAssertTrue(chat.selectedSession?.attempts.last?.rawText == final)
        let clock = ContinuousClock()
        let completedAt = clock.now
        host.layoutSubtreeIfNeeded()
        let leaf = try XCTUnwrap(chat.selectedSession?.selectedLeafID)
        if firstTurn {
            // These fixed observation times test a transient blank. Never
            // postpone a sample until the body is visible.
            for ms in [150, 550] {
                try await clock.sleep(until: completedAt + .milliseconds(ms))
                let viewport = try XCTUnwrap(frames["transcript"])
                let row = try XCTUnwrap(frames["glass-chat-message-\(leaf.uuidString)"])
                let body = try XCTUnwrap(frames["original-version-\(leaf.uuidString)"])
                XCTAssertGreaterThan(row.intersection(viewport).height, 12)
                XCTAssertGreaterThan(body.intersection(viewport).height, 50)
            }
            try await closeFixture()
            return
        }
        // Away from the bottom a lazy list need not have mounted the last
        // answer yet. Wait for the control that can actually reveal it.
        try await host.waitForTestLayout {
            frames["transcript"] != nil &&
                (replay ? frames["message-\(leaf.uuidString)"] != nil : frames["bottom-button"] != nil)
        }
        print("D_DYNAMIC_BOTTOM before action, leaf mounted", frames["message-\(leaf.uuidString)"] != nil)
        let viewportBefore = try XCTUnwrap(frames["transcript"])
        let scrollCandidates = Self.descendants(host).compactMap { $0 as? NSScrollView }.filter {
            let frame = host.convert($0.bounds, from: $0)
            return abs(frame.minX - viewportBefore.minX) < 4 && abs(frame.minY - viewportBefore.minY) < 4
                && abs(frame.width - viewportBefore.width) < 4 && abs(frame.height - viewportBefore.height) < 4
                && !$0.isHiddenOrHasHiddenAncestor
        }
        if scrollCandidates.count != 1 {
            print("D_SCROLL_MATCH viewport", viewportBefore, "host", host.bounds)
            for candidate in Self.descendants(host).compactMap({ $0 as? NSScrollView }) {
                print("D_SCROLL_MATCH candidate", host.convert(candidate.bounds, from: candidate), "hidden", candidate.isHiddenOrHasHiddenAncestor)
            }
        }
        let scroll = try XCTUnwrap(scrollCandidates.count == 1 ? scrollCandidates.first : nil,
            "Transcript scroll view must be unique, found \(scrollCandidates.count)")
        if replay {
            func distanceToBottom() -> CGFloat {
                (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.minY
                    - scroll.contentView.bounds.height
            }
            try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { distanceToBottom() <= 28 }
            guard distanceToBottom() <= 28 else {
                throw DIssue("Replay fixture did not follow its completed sibling to the bottom: \(distanceToBottom())")
            }
            print("D_DYNAMIC_BOTTOM", "replay followed completed sibling", distanceToBottom())
            XCTAssertEqual(chat.selectedSession?.messages.count, 7)
            XCTAssertEqual(chat.selectedSession?.attempts.last?.replayedAttemptID, replaySource?.id)
            XCTAssertEqual(chat.selectedSession?.draft, session.draft)
            XCTAssertEqual(chat.selectedSession?.attempts.dropLast(), session.attempts[...])
            // The former direct scrollWheel helper did not move this host.
            // Real wheel/leave-bottom/session/search behavior is covered by the
            // ordinary-App procedure referenced in CHAT_FEATURE_LEDGER. Here
            // verify automatic following of a real controller replay; the
            // non-following case below independently exercises explicit Bottom.
        }
        let beforeOffset = scroll.contentView.bounds.minY
        let beforeDistance = try XCTUnwrap(scroll.documentView).frame.height
            - beforeOffset - scroll.contentView.bounds.height
        if !replay {
            guard app.isActive && window.isKeyWindow else {
                throw XCTSkip("The test process could not become the active key-window owner; no pointer result is claimed")
            }
            XCTAssertGreaterThan(beforeDistance, 28, "Fixture must actually start away from Bottom")
            let rect = try XCTUnwrap(frames["bottom-button"])
            let target = NSAccessibilityElement()
            target.setAccessibilityIdentifier("chat-bottom-button")
            target.setAccessibilityFrame(window.convertToScreen(host.convert(rect, to: nil)))
            print("D_DYNAMIC_BOTTOM", "before click", rect, "offset", beforeOffset, "distance", beforeDistance)
            _ = try XCTUnwrap(HostingControlClick.send(to: target, in: host) ? true : nil,
                "Bottom event not delivered")
            print("D_DYNAMIC_BOTTOM", "click returned")
        }
        // Sample immediately and throughout the original settling interval.
        // Keep the late observation window, so a short-lived match cannot pass.
        let settleAt = clock.now + .milliseconds(600)
        var mounted = false
        repeat {
            host.layoutSubtreeIfNeeded()
            mounted = mounted || frames["message-\(leaf.uuidString)"] != nil
            try await clock.sleep(until: min(settleAt, clock.now + .milliseconds(50)))
        } while clock.now < settleAt
        print("D_DYNAMIC_BOTTOM leaf during settling interval", mounted)
        var previousSample: [CGRect] = []
        var stableSamples = 0
        for _ in 0..<12 {
            try await clock.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            let id = try XCTUnwrap(chat.selectedSession?.messages.last?.id)
            let sample = [try XCTUnwrap(frames["message-" + id.uuidString]),
                          try XCTUnwrap(frames["transcript"]), scroll.contentView.bounds]
            stableSamples = sample == previousSample ? stableSamples + 1 : 0
            previousSample = sample
            if stableSamples >= 2 { break }
        }
        XCTAssertGreaterThanOrEqual(stableSamples, 2, "Final geometry must settle before checking the unchanged bottom requirement")
        let finalCount = await engine.submissions
        XCTAssertEqual(finalCount, 1)
        XCTAssertTrue(chat.selectedSession?.attempts.prefix(2) == [earlier, stopped][...])
        XCTAssertTrue(chat.selectedSession?.contextChoices?.adopted[partial.id] == list)
        let finalID = try XCTUnwrap(chat.selectedSession?.messages.last?.id)
        let finalRect = try XCTUnwrap(frames["message-" + finalID.uuidString])
        let viewport = try XCTUnwrap(frames["transcript"])
        XCTAssertTrue(finalRect.intersects(viewport), "Completed answer must be visible after following or Bottom")
        let afterOffset = scroll.contentView.bounds.minY
        let afterDistance = try XCTUnwrap(scroll.documentView).frame.height
            - afterOffset - scroll.contentView.bounds.height
        print("D_DYNAMIC_BOTTOM", "final offset", afterOffset, "distance", afterDistance,
              "last", finalRect, "viewport", viewport, "document", scroll.documentView!.frame,
              "clip", scroll.contentView.bounds, "documentRect", scroll.contentView.documentRect)
        if !replay { XCTAssertGreaterThan(afterOffset, beforeOffset) }
        // LazyVStack's native document height remains an estimate (the fixed
        // fixture reports 287.5 spare points while the actual last row is exactly
        // bottom-aligned). Assert the visible last row in the same coordinate
        // space instead of treating that estimate as laid-out content.
        XCTAssertLessThanOrEqual(abs(viewport.maxY - finalRect.maxY), 28,
            "The last answer's bottom must reach the transcript viewport")
        } catch {
            await engine.drain()
            await chat.waitForCompletion()
            try? await chat.flush()
            try? await closeFixture()
            throw error
        }
        try await chat.flush(); try await closeFixture()
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
