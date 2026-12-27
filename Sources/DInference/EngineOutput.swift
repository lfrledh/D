import Foundation

public extension EngineTask {
    var resultMediaType: String? {
        switch self {
        case .image: "image/png"
        case .video: "video/mp4"
        case .music, .speech: "audio/wav"
        case .pitch: PitchAnalysisResult.mediaType
        case .text: nil
        }
    }
}

public extension EngineJob {
    /// Both transports use this boundary. A URL is still only a claim. The project
    /// must open it using its own directory descriptor and check the media bytes.
    private func validate(_ file: ArtifactReference, preview: Bool) throws {
        let url = file.url
        let root = invocation.outputDirectory.standardizedFileURL
        let media = preview ? "image/png" : invocation.task.resultMediaType
        guard media == file.mediaType, url.isFileURL, url.host == root.host, url.query == nil,
              url.fragment == nil, !url.hasDirectoryPath, url.standardizedFileURL.path == url.path,
              url.path.hasPrefix(root.path + "/"), !url.path.contains("\0") else {
            throw InferenceFailure.backendFailed("Unexpected engine artifact")
        }
    }

    func validate(_ result: InferenceResult) throws {
        guard invocation.task == .text
            ? result.textResponse != nil && result.artifacts.isEmpty
            : result.textResponse == nil && result.artifacts.count == 1 else {
            throw InferenceFailure.backendFailed("Missing or ambiguous engine output")
        }
        for artifact in result.artifacts { try validate(artifact, preview: false) }
    }

    static func validate(_ event: InferenceOutput, running job: Self?) throws {
        switch event {
        case let .progress(completed, total) where total > 0 && completed >= 0 && completed <= total: return
        case let .stage(stage) where !stage.isEmpty: return
        case let .measurement(name, value) where !name.isEmpty && value.isFinite: return
        case .textPartial, .textDelta:
            if job?.invocation.task == .text { return }
        case .videoPhase where job?.invocation.task == .video: return
        case .preview(let file):
            if let job, [.image, .video].contains(job.invocation.task) {
                return try job.validate(file, preview: true)
            }
        case .artifact(let file):
            if let job { return try job.validate(file, preview: false) }
        default: break
        }
        throw InferenceFailure.backendFailed("Invalid engine event for this operation")
    }
}
