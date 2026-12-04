import AppKit
import DInference
import DWorkbench
import Foundation
import SwiftUI
import Testing
@testable import UI

private actor MediaPresetNoInferenceEngine: InferenceEngine {
    private(set) var calls = 0

    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls += 1
        throw WorkflowIssue("Media preset hosting must not execute inference.")
    }
}

@Suite("Workflow media preset UI", .serialized) @MainActor
struct WorkflowMediaPresetTests {
    @Test func musicCapabilityCopyDistinguishesAbsentFromExplicitAllPitchesOff() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        try language.select("en")
        let english = language.text("workflow.musicCapabilities.optionalNotes", fallback: "missing")
        #expect(english.contains("both notes and harmony are absent"))
        #expect(english.contains("all-pitches-OFF conditioning rather than omitting conditioning"))
        #expect(english.contains("Connected harmony is still merged"))
        let englishBoundary = language.text("workflow.musicCapabilities.conditioning", fallback: "missing")
        #expect(englishBoundary.contains("approximate"))
        #expect(englishBoundary.contains("does not guarantee exact reproduction"))

        try language.select("zh-Hans")
        let chinese = language.text("workflow.musicCapabilities.optionalNotes", fallback: "missing")
        #expect(chinese.contains("音符和和声均未提供时不约束音符"))
        #expect(chinese.contains("所有音高 OFF 条件，而不是省略条件"))
        #expect(chinese.contains("连接和声时仍与音符条件合并"))
        let chineseBoundary = language.text("workflow.musicCapabilities.conditioning", fallback: "missing")
        #expect(chineseBoundary.contains("近似"))
        #expect(chineseBoundary.contains("不保证精确复现"))
    }

    @Test func actionSnapshotRejectsGraphSwitchRevisionAndNodeEdits() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.video.generate")?.definition)
        var node = definition.makeNode()
        node.parameters["promptText"] = .text("original")
        let graph = WorkflowGraph(nodes: [node])
        let action = try #require(WorkflowVideoPresetAction(node: node, graph: graph))

        let replacement = try #require(action.replacement(
            in: graph, preset: WorkflowVideoPresets.connectivity
        ))
        #expect(replacement.parameters["steps"] == .integer(4))
        #expect(replacement.parameters["promptText"] == .text("original"))

        var edited = graph
        edited.nodes[0].parameters["promptText"] = .text("newer edit")
        #expect(action.replacement(in: edited, preset: WorkflowVideoPresets.official480p) == nil)

        var revised = graph
        revised.revision = UUID()
        #expect(action.replacement(in: revised, preset: WorkflowVideoPresets.official480p) == nil)

        var switched = graph
        switched.id = UUID()
        #expect(action.replacement(in: switched, preset: WorkflowVideoPresets.official480p) == nil)
    }

    @Test func actualCanvasHostsMediaInspectorsWithoutRunning() async throws {
        let app = NSApplication.shared, activationPolicy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(activationPolicy) }
        let root = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory(),
            isDirectory: true
        ).appendingPathComponent("workflow-media-preset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try await ProjectStore.create(
            at: root.appendingPathComponent("Media.dproject"), name: "Media preset hosting"
        )
        let engine = MediaPresetNoInferenceEngine()
        let runtime = WorkbenchSession(
            engine: engine,
            backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {},
            cleanup: {},
            validateModel: { _ in }
        )
        let services = WorkflowServices(
            store: store,
            session: runtime,
            resolveText: { throw WorkflowIssue("Media preset hosting must not resolve text models.") },
            resolveImage: { throw WorkflowIssue("Media preset hosting must not resolve image models.") }
        )
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addLanguageExample(.multimodal)
        let video = try #require(controller.graph?.nodes.first { $0.operationID == "d.video.generate" })
        controller.selectedNodeID = video.id
        let originalGraphs = controller.graphs
        let graph = try #require(controller.graph)
        let action = try #require(WorkflowVideoPresetAction(
            node: video, graph: graph
        ))
        let connectivity = try #require(action.replacement(
            in: graph, preset: WorkflowVideoPresets.connectivity
        ))
        controller.updateNode(connectivity, in: action.graphID)
        #expect(controller.graph?.nodes.first { $0.id == video.id }?.parameters["steps"] == .integer(4))
        #expect(controller.runs.isEmpty)
        controller.undo()
        #expect(controller.graphs == originalGraphs)
        let before = controller.graphs

        let language = UILanguageStore(preferredLanguages: ["en"])
        try language.select("en")
        var callbacks = 0
        let view = WorkflowCanvasView(
            controller: controller,
            onTextModel: { callbacks += 1 },
            onImageModel: { callbacks += 1 },
            onImport: { _ in callbacks += 1 },
            onDestination: { callbacks += 1 },
            onPublishText: { callbacks += 1 },
            onReturnText: { _ in callbacks += 1 },
            onAdditionalModel: { _ in callbacks += 1 }
        ).startingPanels(WorkflowWorkspacePanels(preparation: .configuration)).environment(\.dLanguageStore, language)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 1_420, height: 1_000)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if window.isVisible && window.isKeyWindow && host.window === window { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(window.isVisible && window.isKeyWindow && host.window === window,
                     "Visible media inspector host must be ready before testing its actual controls")

        func showDetails(of node: WorkflowNode, field: String, value: Int) async throws {
            let disclosureLabel = metadataText(language, "technicalDetails")
            var openedSection = false
            var expandedDetails = false
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                let texts = HostingControlClick.displayedStrings(in: host)
                // The mounted details show the node UUID, operation, version and parameters in one Text.
                if texts.contains(where: { text in
                    let lines = text.components(separatedBy: .newlines)
                    return lines.contains(node.id.uuidString) && lines.contains(node.operationID)
                        && lines.contains(String(describing: node.parameters))
                }) {
                    try #require(node.parameters[field] == .integer(value))
                    return
                }
                if let details = HostingControlClick.disclosure(label: disclosureLabel, in: host) {
                    if !expandedDetails {
                        try #require(details.performPress())
                        expandedDetails = true
                    }
                } else if !openedSection, let toggle = HostingControlClick.control("canvas-technical-toggle", in: host) {
                    try #require(toggle.performPress())
                    openedSection = true
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("The inspector did not show the selected node's operation and parameters: \(node.operationID)")
        }
        try await showDetails(of: video, field: "steps", value: 50)
        #expect(controller.graphs == before)
        #expect(controller.runs.isEmpty && callbacks == 0)
        #expect(await engine.calls == 0)

        let music = try #require(controller.graph?.nodes.first { $0.operationID == "d.music.generate" })
        controller.selectedNodeID = music.id
        try await showDetails(of: music, field: "durationFrames", value: 100)
        #expect(controller.graphs == before)
        #expect(controller.runs.isEmpty && callbacks == 0)
        #expect(await engine.calls == 0)

        try await controller.close()
        try await store.close()
    }

    @Test func appliedPresetWholeNodeSurvivesRealStoreCloseAndReopen() async throws {
        let root = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory(),
            isDirectory: true
        ).appendingPathComponent("workflow-media-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Media-reopen.dproject")

        let store = try await ProjectStore.create(at: projectURL, name: "Media preset reopen")
        let engine = MediaPresetNoInferenceEngine()
        let runtime = WorkbenchSession(
            engine: engine,
            backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {},
            cleanup: {},
            validateModel: { _ in }
        )
        let services = WorkflowServices(
            store: store,
            session: runtime,
            resolveText: { throw WorkflowIssue("Preset reopen must not resolve text models.") },
            resolveImage: { throw WorkflowIssue("Preset reopen must not resolve image models.") }
        )
        let controller = WorkflowController(services: services)
        await controller.load()
        controller.addLanguageExample(.multimodal)

        var customized = try #require(controller.graph?.nodes.first {
            $0.operationID == "d.video.generate"
        })
        customized.title = "持久化视频节点 👩🏽‍🎨"
        customized.parameters["modelID"] = .text("video:model-content")
        customized.parameters["promptText"] = .text("persistent prompt e\u{301}")
        customized.parameters["negativePrompt"] = .text("persistent negative")
        customized.parameters["seed"] = .text("99")
        customized.parameters["memoryBudgetGiB"] = .integer(31)
        controller.updateNode(customized, in: try #require(controller.graph?.id))

        let current = try #require(controller.graph)
        let currentNode = try #require(current.nodes.first { $0.id == customized.id })
        let action = try #require(WorkflowVideoPresetAction(node: currentNode, graph: current))
        let expected = try #require(action.replacement(
            in: current, preset: WorkflowVideoPresets.official480p
        ))
        controller.updateNode(expected, in: action.graphID)
        #expect(controller.graph?.nodes.first { $0.id == expected.id } == expected)
        #expect(controller.runs.isEmpty)

        await controller.save()
        #expect(controller.errorMessage == nil)
        try await controller.close()
        try await store.close()

        let reopenedStore = try await ProjectStore.open(at: projectURL)
        let reopenedRuntime = WorkbenchSession(
            engine: engine,
            backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {},
            cleanup: {},
            validateModel: { _ in }
        )
        let reopenedServices = WorkflowServices(
            store: reopenedStore,
            session: reopenedRuntime,
            resolveText: { throw WorkflowIssue("Preset reopen must not resolve text models.") },
            resolveImage: { throw WorkflowIssue("Preset reopen must not resolve image models.") }
        )
        let reopened = WorkflowController(services: reopenedServices)
        await reopened.load()
        let restored = try #require(reopened.graph?.nodes.first { $0.id == expected.id })
        #expect(restored == expected)
        #expect(restored.parameters["modelID"] == .text("video:model-content"))
        #expect(restored.parameters["promptText"] == .text("persistent prompt e\u{301}"))
        #expect(restored.parameters["negativePrompt"] == .text("persistent negative"))
        #expect(restored.parameters["seed"] == .text("99"))
        #expect(restored.parameters["memoryBudgetGiB"] == .integer(31))
        #expect(reopened.runs.isEmpty)
        #expect(await engine.calls == 0)

        try await reopened.close()
        try await reopenedStore.close()
    }

}
