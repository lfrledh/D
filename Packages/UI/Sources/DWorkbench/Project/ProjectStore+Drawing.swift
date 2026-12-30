import Foundation

extension ProjectStore {
    static func publicationBytes(_ data: Data, mediaType: String, metadata: MediaMetadata, operationID: String,
                                 external: Bool, hasMediaReceipt: Bool) throws -> Data {
        guard mediaType == VectorDrawing.mediaType else { return data }
        guard !external, !hasMediaReceipt, operationID != "d.asset.import", metadata == .init() else {
            throw DIssue(code: "project.failure.mediaTypeMismatch")
        }
        let normalized: Data
        do { normalized = try VectorDrawing(sanitizing: data).data }
        catch { throw DIssue(code: "project.failure.publishedContentInvalid") }
        if operationID == "d.asset.explicit-copy", normalized != data {
            throw DIssue(code: "project.failure.originalAssetChanged")
        }
        return normalized
    }

    /// An indirect workflow input must not silently become a chat attachment.
    /// Check provenance before copying the first sibling into the destination.
    func verifyChatCopySources(_ original: WorkflowAssetReference) throws {
        let archive = try editableWorkflow()
        var seen = Set<WorkflowAssetReference>()
        var remaining = [original]
        while let ref = remaining.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ref).inserted else { continue }
            guard seen.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }) else {
                throw DIssue(code: "project.failure.assetSourceCopyScopeExceeded")
            }
            guard ref.kind != .vector, record.metadata["textResponse.v1"] == nil,
                  manifest.assets.first(where: { $0.id == ref.assetID })?.mediaType != WorkflowTextResponseFile.mediaType else {
                throw DIssue(code: "chat.error.attachmentNeedsConversion")
            }
            remaining.append(contentsOf: record.parents)
        }
    }

    static func checkCanonicalDrawing(_ data: Data) throws {
        guard let drawing = try? VectorDrawing(sanitizing: data), drawing.data == data else {
            throw DIssue(code: "project.failure.originalAssetChanged")
        }
    }
}
