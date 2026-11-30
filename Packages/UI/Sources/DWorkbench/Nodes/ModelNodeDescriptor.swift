import Foundation

/// Descriptive UI projection of reviewed adapter contracts, not an executable registry.
/// These strings must never be parsed to validate or submit inference requests.
public struct ModelNodeDescriptor: Identifiable, Equatable, Sendable {
    public let id: String
    public let modality: CreatorMode
    public let title: String
    public let summary: String
    public let modelIdentity: String
    public let revision: String
    public let engine: String
    public let device: String
    public let precision: String
    public let availability: ModelNodeAvailability
    public let deploymentNote: String
    public let operations: [ModelNodeOperation]
    public let notes: [String]
    public let evidencePaths: [String]
    /// Parameters for explicit language keys in application-owned descriptions.
    public let localizationArguments: [String: String]
    public init(id: String, modality: CreatorMode, title: String, summary: String,
                modelIdentity: String, revision: String, engine: String, device: String,
                precision: String, availability: ModelNodeAvailability, deploymentNote: String,
                operations: [ModelNodeOperation], notes: [String], evidencePaths: [String], localizationArguments: [String: String] = [:]) {
        self.id = id; self.modality = modality; self.title = title; self.summary = summary
        self.modelIdentity = modelIdentity; self.revision = revision; self.engine = engine
        self.device = device; self.precision = precision; self.availability = availability
        self.deploymentNote = deploymentNote; self.operations = operations; self.notes = notes
        self.evidencePaths = evidencePaths; self.localizationArguments = localizationArguments
    }
}
public enum ModelNodeAvailability: String, Equatable, Sendable {
    case workbench, backend, evaluation
    public var title: String {
        switch self { case .workbench: "modelNode.owned.extra0"; case .backend: "modelNode.owned.extra1"; case .evaluation: "modelNode.owned.extra2" }
    }
}
public struct ModelNodeOperation: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let summary: String
    public let inputs: [ModelNodePort]
    public let outputs: [ModelNodePort]
    public let parameters: [ModelNodeParameter]
    public init(id: String, title: String, summary: String, inputs: [ModelNodePort],
                outputs: [ModelNodePort], parameters: [ModelNodeParameter]) {
        self.id = id; self.title = title; self.summary = summary
        self.inputs = inputs; self.outputs = outputs; self.parameters = parameters
    }
}
public enum ModelNodePortRequirement: Equatable, Sendable {
    case required, optional, conditional(String)
    public var title: String {
        switch self { case .required: "workflow.port.required"; case .optional: "workflow.port.optional"; case .conditional: "modelNode.owned.extra3" }
    }
    public var condition: String? {
        if case .conditional(let value) = self { return value }; return nil
    }
}
public struct ModelNodePort: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let dataType: String
    public let requirement: ModelNodePortRequirement
    public let detail: String
    public init(id: String, title: String, dataType: String, requirement: ModelNodePortRequirement, detail: String) {
        self.id = id; self.title = title; self.dataType = dataType; self.requirement = requirement; self.detail = detail
    }
}
public struct ModelNodeParameter: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let defaultValue: String
    public let acceptedValues: String
    public let detail: String
    public let isAdjustable: Bool
    public let localizationArguments: [String: String]
    public init(id: String, title: String, defaultValue: String, acceptedValues: String,
                detail: String, isAdjustable: Bool, localizationArguments: [String: String] = [:]) {
        self.id = id; self.title = title; self.defaultValue = defaultValue
        self.acceptedValues = acceptedValues; self.detail = detail; self.isAdjustable = isAdjustable; self.localizationArguments = localizationArguments
    }
}
