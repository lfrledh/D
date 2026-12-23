import AppKit
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

/// D-CLOSE-01 1.2: when the note after "continue on the canvas" leaves by itself.
@MainActor @Suite(.serialized) struct CloseoutInterfaceTests {
    private final class Clicks { var closed = 0 }
    private func note(_ controller: WorkflowController, graph: UUID, result: QuickCanvasResult, node: UUID? = nil,
                      failure: WorkflowIssue? = nil, clicks: Clicks = Clicks()) -> QuickCanvasNotice {
        .init(owner: ObjectIdentifier(controller), graph: graph, result: result, node: node, failure: failure,
              action: {}, close: { clicks.closed += 1 })
    }

    private func canvas(_ root: URL) async throws -> WorkflowController {
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Note.dproject"), name: "Note")
        let runtime = WorkbenchSession(engine: Baseline02NoInferenceEngine(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No inference") }, resolveImage: { throw WorkflowIssue("No inference") }))
        await controller.load()
        controller.addExample("template")
        await controller.save()
        return controller
    }

    @Test func onlyThePlainCreatedNoteLeavesByItself() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let controller = try await canvas(root)
        let graph = try #require(controller.graph).id, other = UUID(), node = controller.graph?.nodes.first?.id
        let created = note(controller, graph: graph, result: .recipe(graph))
        #expect(!created.retires(planOpen: false, running: false))
        #expect(created.retires(planOpen: true, running: false) && created.retires(planOpen: false, running: true))
        #expect(QuickCanvasNotice.remains(created, graph: graph, onCanvas: true))
        #expect(!QuickCanvasNotice.remains(created, graph: other, onCanvas: true))
        #expect(!QuickCanvasNotice.remains(created, graph: graph, onCanvas: false))
        for kept in [note(controller, graph: graph, result: .asset, node: node), note(controller, graph: graph, result: .modelChanged, node: node),
                     note(controller, graph: graph, result: .recipe(graph), failure: WorkflowIssue("Disk is full"))] {
            #expect(!kept.retires(planOpen: true, running: true), "A note with an action waits for the person")
            #expect(QuickCanvasNotice.remains(kept, graph: other, onCanvas: true) && QuickCanvasNotice.remains(kept, graph: graph, onCanvas: false))
        }
        #expect(!QuickCanvasNotice.remains(nil, graph: graph, onCanvas: true))
    }

    @Test(arguments: [CGSize(width: 1280, height: 820), CGSize(width: 1080, height: 580)])
    func openingThePlanClosesTheCreatedNoteAndNeverCoversThePlan(size: CGSize) async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let controller = try await canvas(root)
        let graph = try #require(controller.graph), clicks = Clicks()
        var measured: [String: CGSize] = [:]
        func view(_ note: QuickCanvasNotice?) -> some View {
            WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {}, onImport: { _ in },
                onDestination: {}, onPublishText: {}, onReturnText: { _ in })
                .testingOverlayState(WorkbenchSidebarState(leading: false, trailing: false))
                .environment(\.quickCanvasNotice, note)
                .environment(\.workbenchLayoutObservation, { measured[$0] = $1 })
        }
        let host = NSHostingView(rootView: view(note(controller, graph: graph.id, result: .recipe(graph.id), clicks: clicks)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        func settle() async throws { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) } }
        try await settle()
        #expect(HostingControlClick.contains("quick-continue-status", in: host) && clicks.closed == 0)
        try #require(HostingControlClick.press("workflow-run", in: host))
        try await settle()
        try #require(HostingControlClick.contains("workflow-run-preview-submit", in: host), "The run button opens the plan")
        let panel = try #require(measured["workflow-workspace-plan"])
        let dock = try #require(HostingControlClick.control("workflow-run-dock", in: host)).frame
        // Screen coordinates grow upward: the plan stands one gap above the dock.
        let plan = CGRect(x: dock.midX - panel.width / 2, y: dock.maxY + 8, width: panel.width, height: panel.height)
        let submit = try #require(HostingControlClick.control("workflow-run-preview-submit", in: host)).frame
        #expect(plan.contains(submit))
        #expect(clicks.closed == 1, "Opening the plan closes the plain note once")

        // A note that offers the next step stays, above the plan.
        host.rootView = view(note(controller, graph: graph.id, result: .asset, node: graph.nodes.first?.id, clicks: clicks))
        try await settle()
        #expect(clicks.closed == 1)
        let strip = try #require(HostingControlClick.control("quick-continue-status", in: host)).frame
        let next = try #require(HostingControlClick.control("quick-continue-next", in: host)).frame
        let content = window.convertToScreen(host.convert(host.bounds, to: nil))
        print("D_NOTE", size, "strip", strip, "next", next, "plan", plan, "content", content)
        #expect(!strip.isEmpty && !strip.intersects(plan) && !next.intersects(plan))
        #expect(content.contains(strip) && content.contains(plan))
    }

    private func temporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("closeout-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
