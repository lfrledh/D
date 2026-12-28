import DWorkbench
import Foundation

/// Display copies only. Canonical matching prevents translating a user's renamed
/// descriptor merely because it happens to reuse a built-in identity.
@MainActor enum ModelNodeUILocalization {
    static func choiceName(_ choice: WorkflowModelChoice, language: UILanguageStore?) -> String {
        guard let key = choice.displayNameKey else { return choice.displayName }
        return workflowText(language, key, fallback: choice.displayName)
    }

    static let registryBackedIDs = TextModelProfiles.registryDescriptorIDs.union(ModelNodeCatalog.supplementalIDs).union(CompiledImageRegistration.all.map { $0.id }).union(KleinRegistration.all.filter { $0.id != ModelCatalog.flux2ID }.map { $0.id }).union([
        "flux2-dev-bf16", "ace-step-1.5-xl-sft-f32-no-lm",
        "video.model.minimax-h3-fl2va-bf16-full-v1", "video.model.ltx-2.3-dev-bf16-full-v1",
        "video.model.ltx-2.3-dev-q8-gemma3-q4-test-v1", "video.model.ltx-2.5-dev-bf16-full-v1"
    ])
    static func isCanonical(_ node: ModelNodeDescriptor) -> Bool { ModelNodeCatalog.entries.first { $0.id == node.id } == node }
    static func usesRegistry(_ node: ModelNodeDescriptor) -> Bool { isCanonical(node) && registryBackedIDs.contains(node.id) }
    static func owned(_ keyOrTechnicalValue: String, language: UILanguageStore?, arguments: [String: String] = [:]) -> String {
        guard keyOrTechnicalValue.hasPrefix("modelManagement.catalog.") || keyOrTechnicalValue.hasPrefix("modelNode.") || keyOrTechnicalValue.hasPrefix("consistency.model.precision.") else { return keyOrTechnicalValue }
        return workflowText(language, keyOrTechnicalValue, arguments: arguments)
    }
    /// Cards need one summary, not a reconstruction of every port and parameter.
    /// Keep the same canonical/registry rules as the full detail projection.
    static func summary(_ source: ModelNodeDescriptor, language: UILanguageStore?) -> String {
        guard isCanonical(source) else { return source.summary }
        if CompiledImageRegistration.all.contains(where: { $0.id == source.id }) {
            return owned(source.deploymentNote, language: language)
        }
        let definitions = registryBackedIDs.contains(source.id) ? source.operations.compactMap {
            WorkflowRegistry.standard.operation($0.id)?.definition
        } : []
        return definitions.count == 1
            ? WorkflowCanvasPresentation.operationDetail(definitions[0], language: language)
            : owned(source.summary, language: language, arguments: source.localizationArguments)
    }
    static func title(_ source: ModelNodeDescriptor, language: UILanguageStore?) -> String {
        guard isCanonical(source) else { return source.title }
        if source.id.hasPrefix("video.model."), usesRegistry(source), source.operations.count == 1,
           let operation = source.operations.first, let definition = WorkflowRegistry.standard.operation(operation.id)?.definition {
            return WorkflowCanvasPresentation.operationTitle(definition, language: language)
        }
        return owned(source.title, language: language, arguments: source.localizationArguments)
    }

    static func display(_ source: ModelNodeDescriptor, language: UILanguageStore?) -> ModelNodeDescriptor {
        guard isCanonical(source) else { return source }
        func t(_ value: String) -> String { owned(value, language: language, arguments: source.localizationArguments) }
        let useRegistry = registryBackedIDs.contains(source.id), isExternalVideo = source.id.hasPrefix("video.model.")
        let moduleSpec = CompiledImageRegistration.all.contains(where: { $0.id == source.id })
            ? t(source.deploymentNote) : nil
        var definitions: [WorkflowOperationDefinition] = []
        let operations = source.operations.map { operation -> ModelNodeOperation in
            if useRegistry, let definition = WorkflowRegistry.standard.operation(operation.id)?.definition {
                definitions.append(definition)
                @MainActor func port(_ value: WorkflowPortDefinition, input: Bool) -> ModelNodePort {
                    let original = (input ? operation.inputs : operation.outputs).first { $0.id == value.id }
                    let kinds = value.kinds.map { $0.rawValue }.joined(separator: " / ")
                    let dataType: String
                    if let element = value.assetListKind { dataType = kinds + " · " + t("modelNode.owned.extra4") + " " + element.rawValue }
                    else { dataType = original?.dataType ?? kinds }
                    // Obsolete external-video copy incorrectly claimed no first/last
                    // frame ports. Display the actual registered contract instead.
                    return .init(id: value.id, title: WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: value, input: input, language: language),
                        dataType: t(dataType), requirement: value.required ? .required : .optional,
                        detail: isExternalVideo && input ? "" : t(original?.detail ?? ""))
                }
                let parameters = definition.fields.map { field -> ModelNodeParameter in
                    let original = operation.parameters.first { $0.id == field.id }
                    return .init(id: field.id, title: WorkflowCanvasPresentation.fieldTitle(operationID: definition.id, field: field, language: language),
                        defaultValue: original.map { t($0.defaultValue) } ?? String(describing: field.defaultValue),
                        acceptedValues: original.map { t($0.acceptedValues) } ?? String(describing: field.kind),
                        detail: original.map { t($0.detail) } ?? t("modelNode.owned.c236"), isAdjustable: original?.isAdjustable ?? true)
                }
                return .init(id: operation.id, title: WorkflowCanvasPresentation.operationTitle(definition, language: language),
                    summary: moduleSpec ?? WorkflowCanvasPresentation.operationDetail(definition, language: language), inputs: definition.inputs.map { port($0, input: true) },
                    outputs: definition.outputs.map { port($0, input: false) }, parameters: parameters)
            }
            @MainActor func port(_ value: ModelNodePort) -> ModelNodePort {
                let requirement: ModelNodePortRequirement
                if case .conditional(let condition) = value.requirement { requirement = .conditional(t(condition)) } else { requirement = value.requirement }
                return .init(id: value.id, title: t(value.title), dataType: t(value.dataType), requirement: requirement, detail: t(value.detail))
            }
            return .init(id: operation.id, title: t(operation.title), summary: t(operation.summary), inputs: operation.inputs.map(port), outputs: operation.outputs.map(port),
                parameters: operation.parameters.map { .init(id: $0.id, title: t($0.title), defaultValue: t($0.defaultValue), acceptedValues: owned($0.acceptedValues, language: language, arguments: $0.localizationArguments), detail: t($0.detail), isAdjustable: $0.isAdjustable) })
        }
        return .init(id: source.id, modality: source.modality,
            title: title(source, language: language),
            summary: moduleSpec ?? (definitions.count == 1 ? WorkflowCanvasPresentation.operationDetail(definitions[0], language: language) : t(source.summary)),
            modelIdentity: source.modelIdentity, revision: source.revision, engine: t(source.engine), device: t(source.device), precision: t(source.precision),
            availability: source.availability, deploymentNote: t(source.deploymentNote), operations: operations, notes: source.notes.map(t), evidencePaths: source.evidencePaths)
    }
    static func availability(_ value: ModelNodeAvailability, language: UILanguageStore?) -> String { owned(value.title, language: language) }
    static func requirement(_ value: ModelNodePortRequirement, language: UILanguageStore?) -> String {
        switch value {
        case .required: workflowText(language, "workflow.port.required")
        case .optional: workflowText(language, "workflow.port.optional")
        case .conditional: owned("modelNode.owned.extra3", language: language)
        }
    }
}
