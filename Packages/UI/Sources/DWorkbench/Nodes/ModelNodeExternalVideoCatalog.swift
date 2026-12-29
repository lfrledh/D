import DInference
import Foundation

extension ModelNodeCatalog {
    static let externalVideoEntries: [ModelNodeDescriptor] = ExternalVideoExecutionProfile.allCases.compactMap { profile in
        guard let spec = DeclaredModel.supplied.first(where: { $0.executionRevision == profile.modelIdentity }),
              let schema = spec.tasks.first(where: { $0.task == .video }),
              let definition = WorkflowExternalVideoOperations.operations.first(where: {
                  $0.definition.id == WorkflowVideoRecipe(profile: profile).operationID
              })?.definition else { return nil }
        let acceptsLastFrame = schema.inputs["lastFrame"] != nil
        return ModelNodeDescriptor(id: "video.model." + profile.rawValue, modality: .video,
            title: spec.display.name, summary: definition.detail,
            modelIdentity: spec.display.identityLabel ?? definition.title,
            revision: profile.modelRevision,
            engine: spec.display.engineLabel ?? definition.title,
            device: "modelNode.owned.c219",
            precision: spec.display.precisionKey ?? spec.display.precision,
            availability: .evaluation,
            deploymentNote: "modelNode.owned.c223",
            operations: [.init(id: definition.id, title: definition.title, summary: definition.detail,
                inputs: [.init(id: "prompt", title: "modelNode.owned.c224", dataType: "UTF-8 String", requirement: .required,
                               detail: "可由输入框或文字端口提供；本节点没有参考图或首尾帧端口。")],
                outputs: [.init(id: "output", title: "modelNode.owned.c226", dataType: "H.264 + AAC MP4", requirement: .required,
                                detail: acceptsLastFrame ? "modelNode.owned.c227" : "modelNode.owned.c228")],
                parameters: definition.fields.filter { $0.id != "modelID" }.map { field in
                    .init(id: field.id, title: field.title, defaultValue: String(describing: field.defaultValue),
                          acceptedValues: "modelNode.owned.c229", detail: field.id == "streamWeights"
                            ? "modelNode.owned.c230" : "modelNode.owned.c231",
                          isAdjustable: true)
                })],
            notes: ["modelNode.owned.c232",
                    "modelNode.owned.c233",
                    "modelNode.owned.c234"],
            evidencePaths: ["Sources/DInference/ExternalVideoExecutionProfile.swift",
                            "Sources/DInference/ExternalVideoModelManifest.swift",
                            "docs/tasks/D-VIDEO-MODELS-01.md"])
    }
}
