import AppKit
import DWorkbench
import SwiftUI
import Testing
@testable import UI

@Suite @MainActor
struct WorkbenchNavigationViewsTests {
    @Test
    func chooserRendersSuppliedUnicodeSummariesAndEmptyStateWithoutOpeningAnything() async throws {
        let recent = RecentProjectSummary(
            id: "saved-project",
            name: "很长的中文项目 👩‍💻 e\u{301}",
            detail: "外置磁盘 · 昨天"
        )
        var rectangles: [String: CGRect] = [:]
        let populated = ProjectChooserView(
            recentProjects: [recent], isBusy: false,
            onNew: {}, onOpen: {}, onRecent: { _ in }, onModels: {}
        ).observingLayout { rectangles[$0] = $1 }
        let populatedHost = NSHostingView(rootView: populated)
        try await settle(populatedHost, width: 860, height: 580)

        for identifier in ["new-project", "open-project", "open-model-library", "recent-project-saved-project"] {
            let rectangle = rectangles[identifier]
            #expect(rectangle?.width ?? 0 > 0)
            #expect(rectangle?.height ?? 0 > 0)
            #expect(isInsideViewport(rectangle, of: populatedHost))
        }

        rectangles.removeAll()
        let empty = ProjectChooserView(
            recentProjects: [], isBusy: true,
            onNew: {}, onOpen: {}, onRecent: { _ in }, onModels: {}
        ).observingLayout { rectangles[$0] = $1 }
        let emptyHost = NSHostingView(rootView: empty)
        try await settle(emptyHost, width: 860, height: 580)
        #expect(rectangles["recent-projects-empty"] != nil)
        #expect(rectangles["recent-project-saved-project"] == nil)
    }

    private func settle<Content: View>(_ host: NSHostingView<Content>, width: CGFloat, height: CGFloat) async throws {
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        try await host.waitForTestLayout { abs(host.frame.width - width) < 1 }
    }

    private func isInsideViewport<Content: View>(_ rectangle: CGRect?, of host: NSHostingView<Content>) -> Bool {
        guard let rectangle else { return false }
        let viewport = host.bounds.insetBy(dx: -1, dy: -1)
        return rectangle.minX >= viewport.minX && rectangle.maxX <= viewport.maxX
            && rectangle.minY >= viewport.minY && rectangle.maxY <= viewport.maxY
    }
}
