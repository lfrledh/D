import AppKit
import DInference
import DTestSupport
import DWorkbench
import SwiftUI
import Testing
@testable import UI

extension ChatPresentationTests {
    @Test func streamedMarkdownKeepsTailAfterParsingAndResize() async throws {
        var session = ChatSession(title: "Bottom follow fixture")
        session.configuration = try node(); session.draft = "Render the table"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        try await withHostedStream(state) { engine, chat, model in
            var rectangles: [String: CGRect] = [:]
            let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
                onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {})
                .observingLayout { rectangles[$0] = $1 })
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            try await host.waitForTestLayout {
                (rectangles["transcript"]?.height ?? 0) > 0 && rectangles["composer-send"] != nil
            }
            try await chat.send(sessionID: session.id)
            try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions != 0 }
            let source = "# Rendered table\n\n| Left | Right |\n|---|---|\n" +
                String(repeating: "| A fairly long cell with Unicode 中文 | Another fairly long cell value |\n", count: 60) + "\nEnd of the answer."
            let leaf = try #require(chat.selectedSession?.selectedLeafID)
            let key = "message-\(leaf.uuidString)"
            await engine.emit(source)
            // Require the complete literal, then actual layout changes in both
            // rectangles. Never use the desired bottom gap to decide readiness.
            @MainActor func awaitLayout(changed: () -> Bool) async throws {
                var previous: [CGRect] = []
                var stable = 0
                try await waitForTestState(.milliseconds(500), poll: .milliseconds(20)) {
                    host.layoutSubtreeIfNeeded()
                    guard let row = rectangles[key], let viewport = rectangles["transcript"],
                          row.height > viewport.height, viewport.height > 0, changed() else {
                        previous = []
                        stable = 0
                        return false
                    }
                    stable = previous == [row, viewport] ? stable + 1 : 0
                    previous = [row, viewport]
                    return stable >= 2
                }
            }
            try await awaitLayout { chat.selectedSession?.attempts.first?.rawText == source }
            let literal = try #require(rectangles[key])
            @MainActor func expectTail(_ phase: String) throws {
                let row = try #require(rectangles["message-\(leaf.uuidString)"])
                let viewport = try #require(rectangles["transcript"])
                print("TAIL table", phase, "gap", viewport.maxY - row.maxY, "row", row, "viewport", viewport)
                #expect(row.maxY <= viewport.maxY + 1 && row.maxY >= viewport.maxY - 24, "\(phase) must keep the last row at the bottom")
            }
            try expectTail("stream")
            await engine.drain(response: .init(rawText: source, finalText: source, finishReason: .stop))
            await chat.waitForCompletion()
            try await awaitLayout { rectangles[key]?.height != literal.height }
            try expectTail("rendered")
            let originalViewport = try #require(rectangles["transcript"])
            window.setContentSize(.init(width: 900, height: 612))
            try await awaitLayout {
                guard let row = rectangles[key], let viewport = rectangles["transcript"] else { return false }
                return row.width < literal.width && viewport.width < originalViewport.width
            }
            try expectTail("resized")
            #expect(await engine.submissions == 1)
            #expect(chat.selectedSession?.attempts.first?.response?.finalText == source)
        }
    }
}
