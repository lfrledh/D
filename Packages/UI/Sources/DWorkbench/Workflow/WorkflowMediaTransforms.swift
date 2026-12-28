import Foundation

struct TransformedMedia {
    let data: Data
    let mediaType: String
    let metadata: MediaMetadata
    let details: [String: String]
}

extension WorkflowServices {
    public func transformAudio(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        try await publishTransform(context, parents: [reference]) {
            let (url, asset) = try await store.workflowMedia(reference)
            guard let audio = asset.metadata.audio else { throw DIssue("缺少原声音频规格。", code: "workflow.issue.missingSourceAudioFormat") }
            let p = context.node.parameters
            let range = p["whole"]?.flag == false ? AudioFrameRange(startFrame: Int64(p["startFrame"]?.integer ?? -1), endFrame: Int64(p["endFrame"]?.integer ?? -1)) : nil
            let rate = p["sampleRate"]?.integer ?? 0, channels = p["channels"]?.integer ?? 0
            let data = try await WorkflowCPU.run {
                try WorkflowAudioPrograms.transform(at: url, registered: audio, range: range,
                    sampleRate: rate == 0 ? nil : rate, channels: channels == 0 ? nil : channels)
            }
            return TransformedMedia(data: data, mediaType: "audio/wav", metadata: .init(), details: [:])
        }
    }

    public func transformImage(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        try await publishTransform(context, parents: [reference]) {
            let data = try await store.workflowData(reference)
            let operation = context.node.operationID, parameters = context.node.parameters
            let product = try await WorkflowCPU.run {
                try WorkflowImageProcessor.process(data, operationID: operation, parameters: parameters)
            }
            return TransformedMedia(data: product.data, mediaType: product.mediaType,
                                    metadata: product.metadata, details: product.details)
        }
    }
}
