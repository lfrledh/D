import DInference
import Foundation

/// UI-only projection of typed operation definitions and pinned model registrations.
/// Execution always validates the original operation contract; these strings are never parsed.
enum ReleaseModelDescriptors {
    static var entries: [ModelNodeDescriptor] {
        var values = ((try? TextModelProfiles.registeredVLM()) ?? []).compactMap { profile -> ModelNodeDescriptor? in
            guard let spec = DeclaredModel.supplied.first(where: {
                $0.repository == profile.repository && $0.revision == profile.revision
            }) else { return nil }
            return descriptor(id: profile.id, mode: .text, title: spec.display.name,
                model: profile.repository, revision: profile.revision,
                precision: profile.quantizationBits == 0 ? "consistency.model.precision.originalBF16" : "modelNode.precision.affineBits",
                arguments: ["bits": String(profile.quantizationBits)], engine: spec.display.engineLabel ?? spec.engine.id, operation: profile.operationID)
        }
        for module in CompiledTextRegistration.all {
            // Keep withdrawn definitions visible for old drafts. A missing
            // operation cannot supply ports and must not borrow another recipe.
            guard WorkflowRegistry.standard.operation(module.operation)?.definition.modelKind == .text else { continue }
            values.append(descriptor(id: module.id, mode: .text, title: module.title,
                model: module.repository, revision: module.revision, precision: module.precision,
                engine: module.backendID, operation: module.operation, device: module.device,
                specification: "modelManagement.catalog." + module.id + ".spec"))
        }
        for module in CompiledImageRegistration.all {
            values.append(descriptor(id: module.id, mode: .image, title: module.title,
                model: module.repository, revision: module.revision, precision: module.precision,
                engine: module.backendID, operation: module.operation, device: module.device,
                specification: "modelManagement.catalog." + module.id + ".spec"))
        }
        for spec in DeclaredModel.supplied where spec.id != ModelCatalog.flux2ID && spec.tasks.contains(where: { $0.task == .image }) {
            guard let row = try? FrozenModelCatalog.entries().first(where: { $0.id == spec.id }),
                  let operation = row.workflowProfileID else { continue }
            values.append(descriptor(id: spec.id, mode: .image, title: spec.display.name,
                model: spec.repository, revision: spec.revision,
                precision: spec.display.precisionKey ?? spec.display.precision,
                engine: spec.display.engineLabel ?? spec.engine.id, operation: operation))
        }
        values.append(descriptor(id: FluxDevRegistration.id, mode: .image, title: "FLUX.2-dev · BF16",
            model: "black-forest-labs/FLUX.2-dev", revision: FluxDevRegistration.revision,
            precision: "consistency.model.precision.originalBF16", engine: "mlx.image.flux2-dev · Flux2", operation: WorkflowModelRoutes.fluxDev))
        values.append(descriptor(id: "ace-step-1.5-xl-sft-f32-no-lm", mode: .audio,
            title: "ACE-Step 1.5 XL SFT · F32 / no-LM", model: "ACE-Step/acestep-v15-xl-sft",
            revision: "d06de46b4622f781cf07f4a013a67d591ca52819", precision: "consistency.model.precision.f32NoLM",
            engine: "mlx.audio.ace-step-1.5-xl-sft", operation: WorkflowModelRoutes.ace))
        return values
    }
    static func descriptor(id: String, mode: CreatorMode, title: String, model: String,
                           revision: String, precision: String, arguments: [String: String] = [:], engine: String, operation: String, device: String = "MLX GPU", specification: String? = nil) -> ModelNodeDescriptor {
        let definition = WorkflowRegistry.standard.operation(operation)!.definition
        func port(_ value: WorkflowPortDefinition) -> ModelNodePort {
            .init(id: value.id, title: value.title,
                dataType: value.kinds.map(\.rawValue).joined(separator: " / ") + (value.assetListKind.map { " · ordered " + $0.rawValue } ?? ""),
                requirement: value.required ? .required : .optional, detail: "")
        }
        return .init(id: id, modality: mode, title: title, summary: definition.detail,
            modelIdentity: model, revision: revision, engine: engine, device: device,
            precision: precision, availability: .evaluation,
            deploymentNote: specification ?? "modelNode.owned.c235",
            operations: [.init(id: definition.id, title: definition.title, summary: definition.detail,
                inputs: definition.inputs.map(port), outputs: definition.outputs.map(port),
                parameters: definition.fields.map { field in
                    .init(id: field.id, title: field.title, defaultValue: field.id == "task" ? "modelNode.default.creativeProposal" : String(describing: field.defaultValue),
                        acceptedValues: String(describing: field.kind), detail: "modelNode.owned.c236", isAdjustable: true)
                })],
            notes: specification != nil ? ["modelManagement.catalog." + id + ".memory"] : ["modelNode.owned.c237"],
            evidencePaths: ["docs/tasks/D-RELEASE-FREEZE-01.md"], localizationArguments: arguments)
    }
}
