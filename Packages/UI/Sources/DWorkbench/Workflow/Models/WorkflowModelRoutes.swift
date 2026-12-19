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
        return nil
    }

    /// Restrict new selections without changing deserialization or historical routes.
    /// Unregistered local configurations still go through the existing adapter checks.
    public static func permitsSelection(operationID: String, modelID: String) -> Bool {
        guard offersOperation(operationID), WorkbenchModelAvailability.offers(configurationIdentity: modelID) else { return false }
        if modelID.hasPrefix("image:"), let entry = try? ModelCatalog.entries().first(where: {
            $0.workflowIdentity == modelID
        }) {
            return isImage(operationID) && supports(entry, operationID: operationID, identity: modelID)
        }
        guard modelID.hasPrefix("text:"),
              let spec = TextModelProfiles.byRevision[String(modelID.dropFirst(5))] else { return true }
        return spec.profile.operationID == operationID ||
            additionalOperations(identity: modelID).contains(operationID)
    }

    /// Fixed descriptive routes may be placed as drafts before installation.
    /// This lookup is not registration, readiness, or runtime admission.
    public static func draftChoice(operationID: String, modelID: String) -> WorkflowModelChoice? {
        draftRoutes.first { $0.choice.id == modelID && ($0.operation == operationID || additionalOperations(identity: modelID).contains(operationID)) }?.choice
    }
    /// The existing Qwen2.5 backend implements exactly these two prompt operations.
    /// No type/title similarity grants compatibility to other models or operations.
    public static func legacyTextOperations(identity: String) -> Set<String> {
        legacyTextIdentities.contains(identity) ? ["d.model.language", "d.text.rewrite"] : []
    }
    /// Historical capabilities survive withdrawal. New selections also need offersOperation.
    public static func additionalOperations(identity: String) -> Set<String> {
        guard identity.hasPrefix("text:"),
              let spec = TextModelProfiles.byRevision[String(identity.dropFirst(5))] else { return [] }
        return spec.factory == .qwen2 ? legacyTextOperations(identity: identity) : spec.additionalOperations
    }
    private static let legacyTextIdentities = Set(((try? TextModelProfiles.registered()) ?? []).map { "text:" + $0.revision })
    public static func supports(_ entry: ModelCatalogEntry, operationID: String, identity: String) -> Bool {
        guard entry.workflowIdentity == identity else { return false }
        if entry.workflowProfileID == operationID { return true }
        return TextModelProfiles.matches(entry) && additionalOperations(identity: identity).contains(operationID)
    }
    /// A restriction from the fixed adapter catalog, not a claim of runtime readiness.
    /// Unknown/local identities still require the backend's full inventory validation.
    public static func rejectsTextLoading(modelIdentity: String?, strategy: String) -> Bool {
        // Dense Qwen3.5 Q4/Q8 now load their original packed modules per layer.
        // Other text families expose no layered choice in their operation definition.
        false
    }

    // Immutable bundle contracts. A descriptor alone never authorizes a new job.
    /// The original image inventory predates workflowIdentity. Require the
    /// exact legacy installation and revision; never infer an adapter for an unknown model.
    static func usesPrimaryImageBackend(_ entry: ModelCatalogEntry, identity: String) -> Bool {
        guard entry.id == ModelCatalog.flux2ID, WorkbenchModelAvailability.offers(catalogID: entry.id),
              entry.workflowProfileID == "d.image.generate", identity == "image:" + entry.revision,
              entry.workflowIdentity == nil || entry.workflowIdentity == identity else { return false }
        return catalogEntries.contains { $0.id == entry.id && $0.revision == entry.revision &&
            $0.workflowIdentity == identity && $0.workflowProfileID == entry.workflowProfileID &&
            $0.imageProfile == entry.imageProfile && $0.imageProfile != nil }
    }

    public static func offersOperation(_ id: String) -> Bool {
        if isImage(id) {
            return catalogEntries.contains { $0.workflowProfileID == id && WorkbenchModelAvailability.offers(catalogID: $0.id) }
        }
        if id == "d.text.rewrite" {
            return TextModelProfiles.definitions.contains { $0.offered && ($0.factory == .qwen2 || $0.additionalOperations.contains(id)) }
        }
        let operation = id
        guard isLanguage(operation) else { return true }
        return TextModelProfiles.definitions.contains { $0.profile.operationID == operation && $0.offered }
    }

    private static let textProfiles = ((try? TextModelProfiles.registered()) ?? [])
        + ((try? TextModelProfiles.registeredVLM()) ?? [])
    private static let catalogEntries = (try? ModelCatalog.entries()) ?? []

    public static func kind(for descriptor: ModelNodeDescriptor) -> WorkflowModelKind? {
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
        if identity.hasPrefix("music:"), [ace, "d.music.generate"].contains(operation) { return .music }
        return nil
    }

    private static let draftRoutes: [(operation: String, choice: WorkflowModelChoice)] = {
        ModelNodeCatalog.entries.compactMap { descriptor in
            let video = ExternalVideoExecutionProfile.allCases.first { descriptor.id == "video.model." + $0.rawValue }
            guard let kind = kind(for: descriptor) else { return nil }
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
