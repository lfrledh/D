import Foundation
import DInference

extension CompiledTextRegistration {
    /// Also catch partial or conflicting identities before another adapter sees them.
    static func claims(_ entry: ModelCatalogEntry) -> Bool {
        all.contains {
            $0.id == entry.id || $0.revision == entry.revision ||
            $0.operation == entry.workflowProfileID || "text:" + $0.revision == entry.workflowIdentity
        }
    }

    static func matchingEntry(_ entry: ModelCatalogEntry) -> Self? {
        guard let id = entry.workflowIdentity, let module = identity(id), module.matches(entry) else { return nil }
        return module
    }

    func supportsOperation(_ id: String) -> Bool {
        id == operation || (rewrite && id == "d.text.rewrite")
    }

    func permitsOperation(_ id: String) -> Bool {
        offered && supportsOperation(id)
    }

    func rejectsLoading(_ strategy: String) -> Bool {
        switch strategy {
        case "automatic", "resident": false
        case "ssdLayered": !layered
        default: true
        }
    }
}

/// Explicit operation identity. Titles and description strings never choose a backend.
public enum WorkflowModelRoutes {
    public static let qwen35 = "d.model.qwen35-9b"
    public static let qwen38 = "d.model.qwen38-27b"
    public static let ace = "d.music.ace-step-1.5-xl-sft"
    public static func acceptsOrderedMessages(_ id: String) -> Bool {
        DeclaredModel.route(id)?.ordered ?? CompiledTextRegistration.operation(id)?.orderedMessages ?? TextModelProfiles.messageOperations.contains(id)
    }
    public static func allowsThinkingField(for node: WorkflowNode, selection: String?) -> Bool {
        node.operationID != "d.model.language" || exposesThinking(selection ?? node.parameters["modelID"]?.string)
    }

    public static func needsThinkingReset(_ node: WorkflowNode, selection: String?) -> Bool {
        node.parameters["thinking"] == .text("on") && !allowsThinkingField(for: node, selection: selection)
    }

    public static func exposesThinking(_ identity: String?) -> Bool {
        guard let identity else { return false }
        let matching = DeclaredModel.supplied.filter {
            $0.offered && identity == WorkflowModelKind.text.rawValue + ":" + $0.executionRevision
        }
        guard matching.count == 1, let task = matching[0].tasks.first(where: { $0.task == .text }) else { return false }
        return task.parameters.contains { $0.id == "thinking" && $0.type == .boolean }
    }

    public static func isLanguage(_ id: String) -> Bool {
        DeclaredModel.route(id)?.task == .text || id == "d.model.language" || TextModelProfiles.messageOperations.contains(id) ||
            CompiledTextRegistration.operation(id) != nil
    }
    private static let imageIDs = Set(((try? FrozenModelCatalog.entries()) ?? []).compactMap { entry in
        entry.workflowIdentity == "image:" + entry.revision ? entry.workflowProfileID : nil
    })
    public static func isImage(_ id: String) -> Bool {
        !id.isEmpty && (DeclaredModel.route(id)?.task == .image || id == "d.image.generate" || imageIDs.contains(id))
    }
    public static func operation(for choice: WorkflowModelChoice) -> String? {
        guard choice.id.hasPrefix(choice.kind.rawValue + ":") else { return nil }
        if choice.kind == .text, let module = CompiledTextRegistration.identity(choice.id) {
            return module.operation
        }
        // Prepared video identities include the exact execution profile, not just
        // the raw download revision. Use the catalog's canonical identity when set.
        if let entry = try? ModelCatalog.entries().first(where: {
            $0.workflowIdentity == choice.id
        }), let operation = entry.workflowProfileID {
            guard choice.kind != .pitch || ModelCatalog.isPitch(entry) else { return nil }
            return operation
        }
        if choice.kind == .text, let profile = textProfiles.first(where: { "text:" + $0.revision == choice.id }) {
            return profile.operationID
        }
        return nil
    }

    /// Restrict new selections without changing deserialization or historical routes.
    /// Unregistered local configurations still go through the existing adapter checks.
    public static func permitsSelection(operationID: String, modelID: String) -> Bool {
        guard offersOperation(operationID), WorkbenchModelAvailability.offers(configurationIdentity: modelID) else { return false }
        if let route = DeclaredModel.route(operationID) {
            return route.model.offered && (modelID.isEmpty || modelID == route.identity)
        }
        if DeclaredModel.routes.contains(where: { $0.identity == modelID }) { return false }
        if let module = CompiledTextRegistration.identity(modelID) {
            return module.permitsOperation(operationID) && catalogEntries.contains { module.matches($0) }
        }
        // Empty is an automatic selection. A concrete ID on a module operation
        // must belong to that operation, even for an unknown local bookmark.
        if CompiledTextRegistration.operation(operationID) != nil { return modelID.isEmpty }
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
    /// The existing Qwen2.5 backend implements exactly these two prompt operations.
    /// No type/title similarity grants compatibility to other models or operations.
    public static func legacyTextOperations(identity: String) -> Set<String> {
        legacyTextIdentities.contains(identity) ? ["d.model.language", "d.text.rewrite"] : []
    }
    /// Historical capabilities survive withdrawal. New selections also need offersOperation.
    public static func additionalOperations(identity: String) -> Set<String> {
        if let module = CompiledTextRegistration.identity(identity) {
            return module.rewrite ? ["d.text.rewrite"] : []
        }
        guard identity.hasPrefix("text:"),
              let spec = TextModelProfiles.byRevision[String(identity.dropFirst(5))] else { return [] }
        // This text-only consumer uses the already registered prompt capability.
        // The installation, provider operation and published recipe stay unchanged.
        if supportsGenericPrompt(spec) {
            return spec.additionalOperations.union(["d.model.language"])
        }
        return spec.factory == .qwen2 ? legacyTextOperations(identity: identity) : spec.additionalOperations
    }
    private static func supportsGenericPrompt(_ spec: TextModelProfiles.ExpectedSpecification) -> Bool {
        spec.factory == .qwenVLM && spec.profile.operationID == qwen35
    }
    private static let legacyTextIdentities = Set(((try? TextModelProfiles.registered()) ?? []).map { "text:" + $0.revision })
    public static func supports(_ entry: ModelCatalogEntry, operationID: String, identity: String) -> Bool {
        guard entry.workflowIdentity == identity else { return false }
        if CompiledTextRegistration.claims(entry) {
            return CompiledTextRegistration.matchingEntry(entry)?.supportsOperation(operationID) == true
        }
        if entry.workflowProfileID == operationID { return true }
        return TextModelProfiles.matches(entry) && additionalOperations(identity: identity).contains(operationID)
    }
    /// A restriction from the fixed adapter catalog, not a claim of runtime readiness.
    /// Unknown/local identities still require the backend's full inventory validation.
    public static func rejectsTextLoading(modelIdentity: String?, strategy: String) -> Bool {
        guard let modelIdentity, let module = CompiledTextRegistration.identity(modelIdentity) else { return false }
        return module.rejectsLoading(strategy)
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
        if let route = DeclaredModel.route(id) { return route.model.offered }
        if isImage(id) {
            return catalogEntries.contains { $0.workflowProfileID == id && WorkbenchModelAvailability.offers(catalogID: $0.id) }
        }
        if id == "d.text.rewrite" || CompiledTextRegistration.operation(id) != nil {
            if id == "d.text.rewrite", TextModelProfiles.definitions.contains(where: {
                $0.offered && ($0.factory == .qwen2 || $0.additionalOperations.contains(id))
            }) { return true }
            // The representative contract can belong to a withdrawn sibling.
            return CompiledTextRegistration.all.contains { module in
                module.permitsOperation(id) && catalogEntries.contains { module.matches($0) }
            }
        }
        let operation = id
        guard isLanguage(operation) else { return true }
        return TextModelProfiles.definitions.contains {
            $0.offered && ($0.profile.operationID == operation ||
                (operation == "d.model.language" && supportsGenericPrompt($0)))
        }
    }

    private static let textProfiles = ((try? TextModelProfiles.registered()) ?? [])
        + ((try? TextModelProfiles.registeredVLM()) ?? [])
    private static let catalogEntries = (try? ModelCatalog.entries()) ?? []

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
        if identity.hasPrefix("music:"), [ace, "d.music.generate"].contains(operation) { return .music }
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

public extension WorkflowModelRoutes {
    static let fluxDev = LibraryWireTokens.fluxDev
}
