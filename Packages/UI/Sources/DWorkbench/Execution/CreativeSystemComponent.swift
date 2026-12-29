import Foundation
import Speech
import VideoToolbox

/// A saved error supplies dimensions only. An untrusted graph cannot select
/// a URL, request a download on open, or bypass the framework's status check.
public enum CreativeSystemComponent: Hashable, Sendable {
    case recognition(String)
    case scaling(width: Int, height: Int, factor: Int, video: Bool)
    public enum Status: Sendable { case unavailable, required, busy, ready }

    @MainActor public static func request(for node: WorkflowNode, controller: WorkflowController) -> Self? {
        if node.operationID == CreativeSpeech.id, let code = try? CreativeSpeech.language(node) {
            return .recognition(code)
        }
        guard node.operationID == CreativeUpscaler.picture || node.operationID == CreativeUpscaler.movie,
              let scale = node.parameters["factor"]?.integer else { return nil }
        let video = node.operationID == CreativeUpscaler.movie
        if let graph = controller.graph,
           let link = graph.connections.first(where: { $0.targetNode == node.id && $0.targetPort == "input" }),
           let source = graph.nodes.first(where: { $0.id == link.sourceNode }),
           let ref = source.assetReference, ref.projectID == controller.projectID,
           controller.assetReferences[ref.assetID] == ref,
           let asset = controller.availableAssets.first(where: { $0.id == ref.assetID }),
           asset.workflowContentKind == (video ? .video : .image) {
            if video, let meta = asset.metadata.video {
                return .scaling(width: meta.width, height: meta.height, factor: scale, video: true)
            }
            if !video, let w = asset.metadata.width, let h = asset.metadata.height,
               (1...1920).contains(w), (1...1920).contains(h) {
                let pad = CreativeUpscaler.imagePadding(width: w, height: h)
                return .scaling(width: w + 2 * pad, height: h + 2 * pad, factor: scale, video: false)
            }
        }
        guard let last = controller.presentationStep(nodeID: node.id, runID: nil), last.node == node,
              !controller.isStale(last),
              last.errorCode == "creative.resolution.downloadRequired" || last.errorCode == "creative.resolution.downloading",
              let facts = last.errorArguments, let width = facts["width"].flatMap(Int.init),
              let height = facts["height"].flatMap(Int.init),
              String(scale) == facts["factor"] else { return nil }
        return .scaling(width: width, height: height, factor: scale, video: video)
    }

    public func status() async -> Status {
        switch self {
        case .recognition(let code):
            guard let speech = try? await CreativeSpeech.recognizer(code: code) else { return .unavailable }
            switch await AssetInventory.status(forModules: [speech]) {
            case .supported: return .required
            case .downloading: return .busy
            case .installed: return .ready
            default: return .unavailable
            }
        case let .scaling(w, h, factor, video):
            guard let config = try? CreativeUpscaler.model(width: w, height: h, factor: factor, video: video) else { return .unavailable }
            switch config.configurationModelStatus {
            case .downloadRequired: return .required
            case .downloading: return .busy
            case .ready: return .ready
            @unknown default: return .unavailable
            }
        }
    }

    /// Only an explicit user action may reserve a speech language or start a
    /// system download. Completion does not resume a workflow.
    public func install() async throws {
        switch self {
        case .recognition(let code):
            let speech = try await CreativeSpeech.recognizer(code: code)
            guard await AssetInventory.status(forModules: [speech]) == .supported else { return }
            try Task.checkCancellation()
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [speech]) {
                try Task.checkCancellation()
                try await request.downloadAndInstall()
            }
        case let .scaling(w, h, factor, video):
            let config = try CreativeUpscaler.model(width: w, height: h, factor: factor, video: video)
            try Task.checkCancellation()
            if config.configurationModelStatus == .downloadRequired {
                try await config.downloadConfigurationModel()
            }
        }
    }
}
