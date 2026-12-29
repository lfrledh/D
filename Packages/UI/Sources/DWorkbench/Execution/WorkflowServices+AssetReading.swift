import DInference
import Darwin
import Foundation

extension WorkflowServices {
    func preparedLanguageImage(_ reference: WorkflowAssetReference) async throws -> PreparedVisualInput {
        try checkCancellation()
        let asset = try await store.assetMetadataSnapshot(id: reference.assetID, reference: reference).asset
        let bytes = try await store.workflowData(reference)
        // HEIC needs only the pinned bytes, never a second store snapshot.
        let url = asset.mediaType == "image/heic" ? nil : try await store.assetURL(for: asset)
        try checkCancellation()
        return try await PreparedVisualInput.make(bytes, mediaType: asset.mediaType,
            metadata: asset.metadata, url: url, sourceSHA256: reference.sha256)
    }

    func videoFrame(_ value: WorkflowValue, port: String, node: WorkflowNode,
                    width: Int, height: Int) async throws -> PreparedVideoFrame {
        try checkCancellation()
        let ref = try WorkflowExecution.asset(value, kind: .image, port: port, node: node)
        let asset = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).asset
        let bytes = try await store.workflowData(ref)
        return try await PreparedVideoFrame.make(bytes, asset: asset, original: ref, port: port, width: width, height: height)
    }

    func pitchInput(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> PitchAnalysisRequest {
        try checkCancellation()
        if let graphID = context.graphID {
            return try await store.prepareWorkflowPitchInput(reference, graphID: graphID, runID: context.stepID)
        }
        return try await store.prepareQuickPitchInput(reference, runID: context.stepID,
            expectedNode: context.node, expectedInputs: context.inputs)
    }

    public func readData(_ reference: WorkflowAssetReference) async throws -> Data { try await store.workflowData(reference) }

    public func readLanguageEnd(_ reference: WorkflowAssetReference) async throws -> WorkflowLanguageEnd? {
        try await store.workflowLanguageContent(reference).end
    }
    public func readLanguageResponse(_ reference: WorkflowAssetReference) async throws -> TextResponse? {
        if let response = try await store.workflowTextResponse(reference) { return response }
        _ = try await store.workflowData(reference)
        guard let record = try await store.workflowState().archive?.assets.first(where: { $0.reference == reference }),
              let encoded = record.metadata["textResponse.v1"] else { return nil }
        guard encoded.utf8.count <= 4 * 1_048_576 else { throw DIssue(code: "workflow.issue.responseParsingBudget") }
        return try JSONDecoder().decode(TextResponse.self, from: Data(encoded.utf8))
    }

    public func readInputText(_ reference: WorkflowAssetReference) async throws -> String {
        let content = try await store.readOnlyAsset(id: reference.assetID, reference: reference)
        guard reference.kind == .text,
              let body = String(data: try content.ordinaryData(requireComplete: true), encoding: .utf8) else {
            throw DIssue("Expected UTF-8 text.", code: "project.failure.textUTF8Incomplete")
        }
        return body
    }
    public func readText(_ reference: WorkflowAssetReference) async throws -> String {
        let content = try await store.workflowLanguageContent(reference)
        guard content.end?.inspectionOnly != true else { throw DIssue(code: "partial.inspectionOnly") }
        return content.rawText
    }
    public func verifyAsset(_ reference: WorkflowAssetReference) async throws {
        _ = try await store.workflowData(reference)
        if reference.kind == .text, try await store.workflowLanguageContent(reference).end?.inspectionOnly == true {
            throw DIssue(code: "partial.inspectionOnly")
        }
    }
}
