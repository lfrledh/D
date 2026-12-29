import DInference
import Foundation

extension WorkflowServices {
    struct PreparedVideoFrame: Sendable {
        let port: String
        let reference: VideoFrameReference
        let file: OwnedVisualPNG
        let details: [String: String]

        static func make(_ bytes: Data, asset: ProjectAsset, original: WorkflowAssetReference,
                         port: String, target: VideoRequest) async throws -> Self {
            try Task.checkCancellation()
            let product = try WorkflowImageProcessor.videoFrame(bytes, mediaType: asset.mediaType,
                metadata: asset.metadata, targetWidth: target.width, targetHeight: target.height)
            try Task.checkCancellation()
            let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("d-frame-\(UUID().uuidString).png")
            let digest = DChecksum.sha256(product.data)
            let reference = VideoFrameReference(url: url, width: product.metadata.width ?? 0,
                height: product.metadata.height ?? 0, byteCount: UInt64(product.data.count), contentSHA256: digest)
            try reference.validate()
            let file = try OwnedVisualPNG(product.data, at: url)
            var details = product.details
            details["originalSHA256"] = original.sha256
            details["originalAssetID"] = original.assetID.uuidString
            details["originalVersion"] = original.version.uuidString
            details["normalizedSHA256"] = digest
            return .init(port: port, reference: reference, file: file, details: details)
        }

        func removeIfOwned() { file.removeIfOwned() }
    }
}
