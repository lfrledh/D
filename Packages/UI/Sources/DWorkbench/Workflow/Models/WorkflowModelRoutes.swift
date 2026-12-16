import Foundation
import DInference

/// Explicit operation identity. Titles and description strings never choose a backend.
public enum WorkflowModelRoutes {
    public static let qwen35 = "d.model.qwen35-9b"
    public static let qwen38 = "d.model.qwen38-27b"
    public static let fluxDev = "d.image.flux2-dev"
    public static let ace = "d.music.ace-step-1.5-xl-sft"
    public static func acceptsOrderedMessages(_ id: String) -> Bool { TextModelProfiles.messageOperations.contains(id) }
    public static func isLanguage(_ id: String) -> Bool { id == "d.model.language" || acceptsOrderedMessages(id) }
    public static func isImage(_ id: String) -> Bool { ["d.image.generate", fluxDev].contains(id) }
    public static func operation(for choice: WorkflowModelChoice) -> String? {
        guard choice.id.hasPrefix(choice.kind.rawValue + ":") else { return nil }
        // Prepared video identities include the exact execution profile, not just
        // the raw download revision. Use the catalog's canonical identity when set.
        if let entry = try? ModelCatalog.entries().first(where: {
            $0.workflowIdentity == choice.id
        }), let operation = entry.workflowProfileID {
            guard choice.kind != .pitch || ModelCatalog.isPitch(entry) else { return nil }
            return operation
        }
        if choice.kind == .text, let profile = try? TextModelProfiles.registeredVLM().first(where: { "text:" + $0.revision == choice.id }) {
            return profile.operationID
        }
        if choice.id == "music:d06de46b4622f781cf07f4a013a67d591ca52819" { return ace }
        return nil
    }

    /// Restrict new selections without changing deserialization or historical routes.
    /// Unregistered local configurations still go through the existing adapter checks.
    public static func permitsSelection(operationID: String, modelID: String) -> Bool {
        guard WorkbenchModelAvailability.offers(configurationIdentity: modelID) else { return false }
        if modelID.hasPrefix("image:"), let entry = try? ModelCatalog.entries().first(where: {
            $0.workflowIdentity == modelID
        }) {
            return isImage(operationID) && supports(entry, operationID: operationID, identity: modelID)
        }
        guard modelID.hasPrefix("text:"),
              let spec = TextModelProfiles.byRevision[String(modelID.dropFirst(5))] else { return true }
        return spec.profile.operationID == operationID ||
            (spec.factory == .qwen2 && operationID == "d.text.rewrite")
    }

    /// Fixed descriptive routes may be placed as drafts before installation.
    /// This lookup is not registration, readiness, or runtime admission.
    public static func draftChoice(operationID: String, modelID: String) -> WorkflowModelChoice? {
        draftRoutes.first { $0.choice.id == modelID && ($0.operation == operationID || legacyTextOperations(identity: modelID).contains(operationID)) }?.choice
    }
    /// The existing Qwen2.5 backend implements exactly these two prompt operations.
    /// No type/title similarity grants compatibility to other models or operations.
    public static func legacyTextOperations(identity: String) -> Set<String> {
        legacyTextIdentities.contains(identity) ? ["d.model.language", "d.text.rewrite"] : []
    }
    private static let legacyTextIdentities = Set(((try? TextModelProfiles.registered()) ?? []).map { "text:" + $0.revision })
    public static func supports(_ entry: ModelCatalogEntry, operationID: String, identity: String) -> Bool {
        guard entry.workflowIdentity == identity else { return false }
        if entry.workflowProfileID == operationID { return true }
        return entry.workflowProfileID == "d.model.language" && identity == "text:" + entry.revision && legacyTextOperations(identity: identity).contains(operationID)
    }
    /// A restriction from the fixed adapter catalog, not a claim of runtime readiness.
    /// Unknown/local identities still require the backend's full inventory validation.
    public static func rejectsTextLoading(modelIdentity: String?, strategy: String) -> Bool {
        // Dense Qwen3.5 Q4/Q8 now load their original packed modules per layer.
        // Other text families expose no layered choice in their operation definition.
        false
    }

    private static let draftRoutes: [(operation: String, choice: WorkflowModelChoice)] = {
        let textIDs = Set((((try? TextModelProfiles.registered()) ?? [])
            + ((try? TextModelProfiles.registeredVLM()) ?? [])).map(\.id))
        let images = ((try? ModelCatalog.entries()) ?? []).filter {
            $0.workflowIdentity == "image:" + $0.revision && $0.workflowProfileID.map(isImage) == true
        }
        return ModelNodeCatalog.entries.compactMap { descriptor in
            let video = ExternalVideoExecutionProfile.allCases.first { descriptor.id == "video.model." + $0.rawValue }
            let kind: WorkflowModelKind
            if video != nil { kind = .video }
            else if textIDs.contains(descriptor.modelIdentity) { kind = .text }
            else if descriptor.modality == .image {
                guard images.contains(where: { $0.id == descriptor.id && $0.repository == descriptor.modelIdentity
                    && $0.revision == descriptor.revision }) else { return nil }
                kind = .image
            } else {
                switch descriptor.id {
                case "mrt2-small-export-v1", "ace-step-1.5-xl-sft-f32-no-lm": kind = .music
                case "wan21-t2v-1.3b-bf16-v1": kind = .video
                case "swift-f0-0.1.2-cpu-v1": kind = .pitch
                default: return nil
                }
            }
            let choice = WorkflowModelChoice(id: kind.rawValue + ":" + (video?.modelIdentity ?? descriptor.revision),
                kind: kind, displayName: descriptor.title)
            let fallback: String
            switch kind {
            case .text: fallback = "d.model.language"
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
