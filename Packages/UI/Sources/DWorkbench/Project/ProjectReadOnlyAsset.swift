import DInference
import Foundation

/// A verified read token, not a registration or permission to bind a workflow input.
public struct ProjectReadOnlyAsset: Codable, Sendable, Equatable {
    public let projectID: UUID
    public let instanceID: UUID
    public let assetID: UUID
    public let sha256: String
    public let kind: WorkflowDataKind
    public let mediaType: String
    public let relativePath: String
    public let registeredReference: WorkflowAssetReference?
    init(snapshot: ProjectAssetMetadataSnapshot, sha256: String, kind: WorkflowDataKind) {
        projectID = snapshot.projectID; instanceID = snapshot.instanceID; assetID = snapshot.asset.id
        self.sha256 = sha256; self.kind = kind; mediaType = snapshot.asset.mediaType
        relativePath = snapshot.asset.relativePath; registeredReference = snapshot.record?.reference
    }
}

public struct ProjectReadOnlyContent: Sendable {
    public let token: ProjectReadOnlyAsset
    public let metadata: ProjectAssetMetadataSnapshot
    public let data: Data
    // Private archival bytes stay available to explicit inspectors. Never hand
    // their JSON envelope or the hidden channels to another content consumer.
    package func rewriteBody() throws -> String {
        guard token.kind == .text, let text = String(data: try ordinaryData(requireComplete: true), encoding: .utf8) else {
            throw DIssue(code: "workflow.preview.invalidText")
        }
        return text
    }

    func ordinaryData(requireComplete: Bool) throws -> Data {
        guard token.kind == .text, metadata.isLanguageOutput else { return data }
        let content: WorkflowLanguageContent
        if token.mediaType == WorkflowTextResponseFile.mediaType {
            content = try WorkflowTextResponseFile.decodeContent(data)
        } else if let encoded = metadata.record?.metadata["textResponse.v1"],
                  encoded.utf8.count <= 4 * 1_048_576 {
            let response = try JSONDecoder().decode(TextResponse.self, from: Data(encoded.utf8))
            content = .init(rawText: response.rawText, response: response)
        } else {
            throw DIssue("Invalid legacy response.", code: "workflow.issue.responseFileInvalid")
        }
        guard content.end?.inspectionOnly != true, !(requireComplete && content.end?.interrupted == true) else {
            throw DIssue("Response available for inspection only.", code: "partial.inspectionOnly")
        }
        if let response = content.response, response.toolCalls.isEmpty,
           response.finishReason == .stop || (!requireComplete && response.finishReason == .length),
           let body = response.finalText, !body.isEmpty {
            return Data(body.utf8)
        }
        // Legacy plain-text engines have no channels and record a verified end.
        if content.response == nil, content.end?.cause == .completed, !content.rawText.isEmpty {
            return Data(content.rawText.utf8)
        }
        throw DIssue("No verified answer.", code: "workflow.issue.responseNeedsInspection")
    }

    public var text: String? {
        guard token.kind == .text else { return nil }
        if token.mediaType == WorkflowTextResponseFile.mediaType {
            return (try? WorkflowTextResponseFile.decodeContent(data))?.rawText
        }
        return String(data: data, encoding: .utf8)
    }
}
