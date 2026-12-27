import AppKit
import DInference
import Foundation
import SwiftUI
import Testing
@testable import DWorkbench
@testable import UI

private actor RecoveryNoEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) throws -> InferenceRun {
        throw DIssue("Recovery must not use a model")
    }
}

@MainActor private final class RecoveryNoDevice: AudioTransportDeviceFactory {
    func requestRecordPermission() async -> Bool { true }
    func makePlayback(url: URL, expected: DDocuments.AudioFormatInfo) throws -> any AudioPlaybackDevice {
        throw AudioMediaError.unavailable("No playback in recovery test")
    }
    func makeRecording(capture: AudioCaptureFile) throws -> any AudioRecordingDevice {
        throw AudioMediaError.unavailable("Controlled missing input device")
    }
}

@Suite(.serialized) @MainActor
struct WorkflowCaptureRecoveryTests {
    @Test func retainedWorkflowHostLoadsOnlyWhenVisibleAndFollowsProjectOpening() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("workflow-presentation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func savedProject(_ name: String) async throws -> (url: URL, graph: WorkflowGraph) {
            let url = root.appendingPathComponent(name + ".dproject")
            let store = try await ProjectStore.create(at: url, name: name)
            var node = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
            node.dataConfiguration = .init(value: .text(name))
            let graph = WorkflowGraph(name: name, nodes: [node])
            let revision = try #require(try await store.workflowState().archive?.revision)
            _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: revision)
            try await store.close()
            return (url, graph)
        }
        let first = try await savedProject("First")
        let second = try await savedProject("Second")
        let manifestURL = first.url.appendingPathComponent("project.json")
        let before = try Data(contentsOf: manifestURL)
        let suite = "D.WorkflowPresentation." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let session = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: RecoveryNoEngine(), backendID: "fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        let model = WorkbenchModel(projectSession: session)
        let tags = ModelNodeTagStore()
        func pane(visible: Bool) -> some View {
            RetainedContentHost(content: WorkflowHostView(model: model, nodeTags: tags),
                visible: visible, identifier: "workflow-retained-surface")
        }
        await session.openProject(at: first.url)
        let host = NSHostingView(rootView: pane(visible: true))
        let frame = CGRect(x: 0, y: 0, width: 1100, height: 850)
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        #expect(session.workflow == nil && !session.isOpeningWorkflow)
        host.rootView = pane(visible: false)
        host.layoutSubtreeIfNeeded()
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.workflow == nil && !session.isOpeningWorkflow)
        #expect(try Data(contentsOf: manifestURL) == before)

        func waitForGraph(_ graph: WorkflowGraph) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while session.workflow?.rootGraph != graph && ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(session.workflow?.rootGraph == graph)
        }
        host.rootView = pane(visible: true)
        try await waitForGraph(first.graph)
        let firstController = try #require(session.workflow)
        let firstOpeningID = session.workflowOpeningID
        await session.openProject(at: second.url)
        try await waitForGraph(second.graph)
        #expect(session.workflowOpeningID != firstOpeningID)
        #expect(session.workflow !== firstController && session.workflow?.services.store === session.currentStore)
        #expect(await session.requestClose())
    }

    @Test func recoveryActionFromImageProjectPreservesCaptureAndRejectsStaleContext() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("workflow-recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = root.appendingPathComponent("Recovery.dproject")
        let suite = "D.WorkflowRecovery." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = RecoveryNoEngine()
        let session = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings, audioEnabled: true, audioRecordingEnabled: true,
            audioTransport: AudioTransport(recordingEnabled: true, deviceFactory: RecoveryNoDevice()))
        await session.createProject(at: project); await session.openWorkflow()
        let model = WorkbenchModel(projectSession: session, audioRecordingEnabled: true)
        let controller = try #require(session.workflow)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        await session.startWorkflowRecording(nodeID: node.id, controller: controller)
        let pending = try #require(session.audio?.pendingCaptures.first)
        let before = try Data(contentsOf: project.appendingPathComponent(pending.relativePath))
        #expect(session.creatorMode == .image)
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let host = NSHostingView(rootView: WorkflowHostView(model: model, nodeTags: ModelNodeTagStore()).environment(\.dLanguageStore, language))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 850)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<40 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(host.fittingSize.width <= 1100)
        let contextID = try #require(session.audio?.contextID)
        let documentID = model.activeDocumentID
        // Public in-process AX does not expose SwiftUI-drawn button identities
        // here (see WorkflowLocalizationTests). Native H27 verifies the visible
        // button separately; this exercises its real context-checked action.
        model.keepPendingAudioCaptureForRecovery(id: pending.id, contextID: UUID(), renderDocumentID: documentID)
        #expect(session.audio?.navigationBlockMessage != nil)
        #expect(session.audio?.navigationBlockIssue?.code == "audio.navigation.recovery")
        #expect(session.availableCreatorModes.contains(.audio))
        #expect(!(await session.selectCreatorMode(.audio)))
        #expect(session.errorCode == "audio.navigation.recovery")
        let english = UILanguageStore(preferredLanguages: ["en"])
        #expect(workflowText(english, try #require(session.errorCode)).hasPrefix("The recording still needs recovery."))
        model.clearError()
        model.keepPendingAudioCaptureForRecovery(id: pending.id, contextID: contextID, renderDocumentID: documentID)
        #expect(session.audio?.navigationBlockMessage == nil)
        #expect(session.creatorMode == .image)
        #expect(session.audio?.pendingCaptures == [pending])
        #expect(try Data(contentsOf: project.appendingPathComponent(pending.relativePath)) == before)
        #expect(await session.requestClose())
    }
}
