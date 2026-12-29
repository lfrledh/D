import DInference
import DWorkbench

@MainActor enum ModelDescriptors {
    static func modelKind(_ descriptor: ModelNodeDescriptor) -> WorkflowModelKind? {
        WorkflowModelRoutes.kind(for: descriptor)
    }
    static func externalProfile(_ descriptor: ModelNodeDescriptor) -> ExternalVideoExecutionProfile? {
        ExternalVideoExecutionProfile.allCases.first { descriptor.id == "video.model." + $0.rawValue }
    }
    static func identity(_ descriptor: ModelNodeDescriptor, kind: WorkflowModelKind) -> String {
        WorkflowModelRoutes.declaredIdentity(for: descriptor, kind: kind)
            ?? kind.rawValue + ":" + (externalProfile(descriptor)?.modelIdentity ?? descriptor.revision)
    }
    static func descriptor(for choice: WorkflowModelChoice) -> ModelNodeDescriptor? {
        ModelNodeCatalog.entries.first { modelKind($0) == choice.kind && choice.id == identity($0, kind: choice.kind) }
    }
}
