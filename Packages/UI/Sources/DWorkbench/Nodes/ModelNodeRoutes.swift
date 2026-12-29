import DInference
import Foundation

extension WorkflowModelRoutes {
    /// Fixed descriptive routes may be placed as drafts before installation.
    /// This lookup is not registration, readiness, or runtime admission.
    public static func draftChoice(operationID: String, modelID: String) -> WorkflowModelChoice? {
        if let declaration = DeclaredModel.route(operationID) {
            guard declaration.identity == modelID else { return nil }
            return .init(id: modelID, kind: declaration.kind, displayName: declaration.model.display.name)
        }
        if let module = CompiledTextRegistration.identity(modelID) {
            guard module.supportsOperation(operationID) else { return nil }
            return .init(id: modelID, kind: .text, displayName: module.title)
        }
        return draftRoutes.first { $0.choice.id == modelID && ($0.operation == operationID || additionalOperations(identity: modelID).contains(operationID)) }?.choice
    }

    public static func declaredIdentity(for descriptor: ModelNodeDescriptor, kind: WorkflowModelKind) -> String? {
        DeclaredModel.routes.first { route in
            route.kind == kind && route.model.id == descriptor.id && route.model.repository == descriptor.modelIdentity
                && route.model.revision == descriptor.revision && descriptor.operations.contains { $0.id == route.id }
        }?.identity
    }

    public static func kind(for descriptor: ModelNodeDescriptor) -> WorkflowModelKind? {
        if let route = DeclaredModel.routes.first(where: { $0.model.id == descriptor.id }) {
            guard route.model.repository == descriptor.modelIdentity, route.model.revision == descriptor.revision,
                  descriptor.operations.contains(where: { $0.id == route.id }) else { return nil }
            return route.kind
        }
        if descriptor.modality == .text, let module = CompiledTextRegistration.identity("text:" + descriptor.revision) {
            guard module.id == descriptor.id, module.repository == descriptor.modelIdentity,
                  descriptor.operations.contains(where: { $0.id == module.operation }) else { return nil }
            return .text
        }
        if ExternalVideoExecutionProfile.allCases.contains(where: { descriptor.id == "video.model." + $0.rawValue }) {
            return .video
        }
        if textProfiles.contains(where: { $0.id == descriptor.id && $0.repository == descriptor.modelIdentity
            && $0.revision == descriptor.revision }) { return .text }
        // Pitch identifies the runtime bytes by digest, while downloads pin a source revision.
        // A legacy prepared video descriptor also has its own ID distinct from the catalog ID.
        if catalogEntries.contains(where: { $0.id == descriptor.id && ModelCatalog.isPitch($0)
            && $0.workflowIdentity == "pitch:" + descriptor.revision }) { return .pitch }
        if descriptor.modality == .video, catalogEntries.contains(where: {
            $0.workflowIdentity == "video:" + descriptor.revision && $0.repository == descriptor.modelIdentity
                && $0.workflowProfileID == "d.video.generate"
        }) { return .video }
        guard let entry = catalogEntries.first(where: { $0.id == descriptor.id && $0.revision == descriptor.revision }),
              let identity = entry.workflowIdentity, let operation = entry.workflowProfileID else { return nil }
        if isImage(operation), descriptor.modality == .image, entry.repository == descriptor.modelIdentity,
           identity == "image:" + entry.revision { return .image }
        if identity.hasPrefix("music:"), isArchivedMusicOperation(operation) { return .music }
        return nil
    }

    private static let draftRoutes: [(operation: String, choice: WorkflowModelChoice)] = {
        ModelNodeCatalog.entries.compactMap { descriptor in
            let video = ExternalVideoExecutionProfile.allCases.first { descriptor.id == "video.model." + $0.rawValue }
            guard let kind = kind(for: descriptor) else { return nil }
            let choice = WorkflowModelChoice(id: declaredIdentity(for: descriptor, kind: kind)
                ?? kind.rawValue + ":" + (video?.modelIdentity ?? descriptor.revision),
                kind: kind, displayName: descriptor.title)
            let fallback: String
            switch kind {
            case .text:
                guard let exact = operation(for: choice) else { return nil }
                return (exact, choice)
            case .image: fallback = "d.image.generate"
            case .music: fallback = "d.music.generate"
            case .video: fallback = "d.video.generate"
            case .pitch: fallback = "d.music.pitch"
            }
            let route = video.map { WorkflowVideoRecipe(profile: $0).operationID }
                ?? operation(for: choice) ?? fallback
            return (route, choice)
        }
    }()
}
