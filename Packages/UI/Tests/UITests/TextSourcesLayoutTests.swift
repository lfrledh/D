import AppKit
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

@Suite @MainActor
struct TextSourcesLayoutTests {
    @Test func resizeKeepsQuestionEditorIdentityAndReachableScrollViewport() async throws {
        let note = TextSourcesNotebook(question: "中文 e\u{301}👩‍💻")
        let view = NativeTextEditor(value: note.question, editEpoch: 0, isEditable: true, onEdit: { _ in })
        let host = NSHostingView(rootView: view)
        func descendants(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + descendants($0) } }
        func settle(_ width: CGFloat) async throws {
            host.frame = NSRect(x: 0, y: 0, width: width, height: 480)
            host.layoutSubtreeIfNeeded()
            // Yield the main actor so other hosted views can finish their scheduled layout tasks.
            try await Task.sleep(for: .milliseconds(60)); host.layoutSubtreeIfNeeded()
        }
        try await settle(900)
        let first = try #require(descendants(host).compactMap { $0 as? NSTextView }.filter { $0.isEditable }.first)
        for width: CGFloat in [600, 1000, 500, 800] {
            try await settle(width)
            let current = try #require(descendants(host).compactMap { $0 as? NSTextView }.filter { $0.isEditable }.first)
            #expect(current === first, "Width changes must not replace a question editor that may have an IME composition.")
            #expect(current.string.utf8.elementsEqual(note.question.utf8))
            #expect(host.fittingSize.width <= width + 1)
            let scrolls = descendants(host).compactMap { $0 as? NSScrollView }
            let visibleScroll = scrolls.contains { scroll in
                let rect = scroll.convert(scroll.bounds, to: host)
                return rect.width > 100 && rect.height > 50 && rect.minX >= -1 && rect.maxX <= width + 1 &&
                    rect.minY >= -1 && rect.maxY <= 481
            }
            #expect(visibleScroll, "Content must have a scroll viewport within the actual available bounds.")
        }
    }
}
