import Foundation
import Observation

/// One binding owns one editor. Its callbacks can neither publish to a new
/// store nor present a late manifest after a document or project switch.
@MainActor @Observable
final class ProjectTextBinding {
    private(set) var controller: ProjectTextController?
    @ObservationIgnored private var generation = UUID()

    func detach() {
        generation = UUID()
        controller = nil
    }

    // A verified relocation replaces the store, without replacing the editor.
    // A different project detaches the binding even if document IDs match.
    func bind(_ draft: TextDraftDocument?, currentStore: @escaping @MainActor () -> ProjectStore?,
              session: WorkbenchSession?,
              name: @escaping @MainActor () -> String,
              apply: @escaping @MainActor (ProjectManifest, Bool) async -> Void) {
        guard let draft, currentStore() != nil, let session, let backendID = session.textBackendID else {
            if controller != nil { detach() }
            return
        }
        guard controller?.editor.document.id != draft.id else { return }
        detach()
        let identity = generation
        controller = ProjectTextController(document: draft, engine: session.engine, backendID: backendID,
            recordRewrite: { [weak self] candidate in
                guard let self, self.generation == identity, let store = currentStore() else {
                    throw ProjectStoreError.invalidProject("改写所属项目已关闭；不能写入另一项目。", presentationCode: "project.failure.rewriteProjectClosed")
                }
                _ = try await store.publishWorkflowAsset(data: Data(candidate.replacement.utf8),
                    mediaType: "text/plain", name: name(), operationID: "d.text.rewrite",
                    request: candidate.request, details: try candidate.executionDetails(),
                    assetID: candidate.runID)
                let manifest = await store.snapshot()
                guard self.generation == identity, currentStore() === store else { return }
                await apply(manifest, true)
            }) { [weak self] value, revision in
                guard let self, self.generation == identity, let store = currentStore() else {
                    throw ProjectStoreError.invalidProject("文字文档所属项目已关闭。", presentationCode: "project.failure.textDocumentProjectClosed")
                }
                let manifest = try await store.saveTextDraft(value, documentID: value.id, expectedRevision: revision)
                guard self.generation == identity, currentStore() === store else { return }
                await apply(manifest, false)
            }
    }
}
