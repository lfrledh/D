import DInference
import Foundation

extension WorkflowServices {
    struct Publication {
        let id: UUID; var data: Data; let mediaType: String; let metadata: MediaMetadata
        let parents: [WorkflowAssetReference]; let request: InferenceRequest?; let details: [String: String]
        var languageContent: WorkflowLanguageContent? = nil
        var taskName: String? = nil
        var generatedPrompt: String? {
            switch request?.input {
            case .image(let input): input.prompt
            case .audio(let input): input.prompt
            case .video(let input): input.prompt
            case .declared(let call): taskName ?? call.prompt
            case .text: taskName
            default: nil
            }
        }
    }
}
