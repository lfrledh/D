import AppKit
import Foundation
import SwiftUI
import Testing
import XCTest
import DInference
import DWorkbench
@testable import UI

final class ChatPresentationMemorySettings: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func removeObject(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}

let chatFixturePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==")!

@MainActor final class HeightReadProbe: NSTextView {
    private(set) var stringReads = 0
    override var string: String {
        get { stringReads += 1; return super.string }
        set { super.string = newValue }
    }
}

// This comparison changes one hosting boundary only. It is not a replacement
// App or a native acceptance gate: both sides use the same controlled stream.
@MainActor struct ChatBottomCompositionFixture: View {
    let chat: ChatController
    let model: WorkbenchModel
    let content: AnyView
    let includesHiddenWorkflow: Bool
    let libraryStore: SharedLibraryStore?
    private let libraryState = SharedLibraryBrowserState()
    private var libraryEntries: [SharedLibraryBrowserEntry] {
        SharedLibraryProjection.entries(models: model.projectSession.explicitModelChoices,
            readiness: model.projectSession.explicitModelReadiness,
            tools: model.projectSession.workflow?.tools ?? [],
            projects: model.manifest.map { [$0] } ?? [], language: nil)
    }
    private let tags = ModelNodeTagStore()
    var body: some View {
        if includesHiddenWorkflow {
            ZStack {
                content
                RetainedContentHost(content: WorkflowHostView(model: model, nodeTags: tags, libraryContent: libraryStore.map { store in
                    { _, _, close in AnyView(SharedLibraryBrowser(entries: libraryEntries, store: store,
                        compact: true, state: libraryState,
                        onUse: { _ in XCTFail("Hidden library must not execute") },
                        onAdd: { _ in XCTFail("Hidden library must not add") },
                        onPreview: { _ in XCTFail("Hidden library must not preview") },
                        onPrepare: { _ in XCTFail("Hidden library must not prepare") },
                        onImport: { XCTFail("Hidden library must not import") }, onClose: close)) }
                }), visible: false, identifier: "workflow-retained-surface",
                    fallbackSize: CGSize(width: 760, height: 500))
                    .accessibilityHidden(true)
            }
            .onChange(of: chat.selectedSession?.configuration?.parameters["modelID"]?.string) { _, _ in }
        } else { content }
    }
}

extension ChatPresentationTests {
    /// Even a failed visibility or layout precondition must unblock the owned
    /// producer, release the project lock and leave no in-flight submission.
    func withHostedStream(_ state: ChatState, exercise: @MainActor (ChatPresentationGatedStreamEngine, ChatController, WorkbenchModel) async throws -> Void) async throws {
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        do {
            try await exercise(engine, chat, model)
            try await chat.flush()
        } catch {
            await engine.drain()
            await chat.cancel()
            await chat.waitForCompletion()
            do {
                try await chat.flush()
                try await close(store, root: root)
            } catch {
                try? await store.close()
                Issue.record("Unable to close failed fixture: \(error)")
            }
            throw error
        }
        try await close(store, root: root)
    }
}
