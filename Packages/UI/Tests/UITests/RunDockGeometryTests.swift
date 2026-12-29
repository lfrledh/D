import AppKit
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

/// WP7 M62: the run bar's accessibility frame must follow the bar when its text grows.
@MainActor @Suite(.serialized) struct RunDockGeometryTests {
    @Test func runDockAccessibilityFrameFollowsItsContent() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("run-dock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Dock.dproject"), name: "Dock")
        let runtime = WorkbenchSession(engine: Baseline02NoInferenceEngine(), backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: WorkflowServices(store: store, session: runtime,
            resolveText: { throw DIssue("No inference") }, resolveImage: { throw DIssue("No inference") }))
        await controller.load()
        // The dock now reports run status, independent of the node count.
        // Run a real input-only step, then switch to an unrun graph.
        controller.addExample("textToImage")
        let input = try #require(controller.graph?.nodes.first { $0.operationID == "d.text.input" })
        await controller.run(target: input.id, only: true)
        let run = try #require(controller.runs.last)
        try #require(run.status == .completed)
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let host = NSHostingView(rootView: WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {},
            onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in })
            .testingOverlayState(WorkbenchSidebarState(leading: true, trailing: true))
            .environment(\.dLanguageStore, language))
        host.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        func settledFrames() async throws -> (dock: CGRect, records: CGRect) {
            try await host.waitForTestLayout()
            return (try #require(HostingControlClick.control("workflow-run-dock", in: host)).frame,
                    try #require(HostingControlClick.control("workflow-records", in: host)).frame)
        }
        let center = window.convertToScreen(host.convert(host.bounds, to: nil)).midX
        let completed = try await settledFrames()
        controller.addExample("textToImage")
        try #require(controller.rootGraph?.id != run.graph.id)
        let unrun = try await settledFrames()
        #expect(unrun.records.maxX > completed.records.maxX + 1, "The bar must grow for this check to mean anything")
        for frames in [completed, unrun] {
            #expect(abs(frames.dock.midX - center) <= 0.5)
            #expect(abs(frames.dock.maxX - frames.records.maxX - 6) <= 1)
        }
    }
}
