import DInference
import Foundation

public enum WorkflowDataKind: String, Codable, Sendable, CaseIterable { case text, image, images, receipt, number, boolean, enumeration, record, list, optional, result, audio, video, notes, chords, tempo, pitch, document }
public enum WorkflowScalar: Codable, Sendable, Equatable {
    case text(String), integer(Int), decimal(Double), flag(Bool)
    public var string: String? { if case .text(let v) = self { v } else { nil } }
    public var integer: Int? { if case .integer(let v) = self { v } else { nil } }
    public var decimal: Double? { if case .decimal(let v) = self { v } else { nil } }
    public var flag: Bool? { if case .flag(let v) = self { v } else { nil } }
}

/// Immutable published content; locations remain owned and resolved by ProjectStore.
public struct WorkflowAssetReference: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID { assetID }
    public let projectID: UUID
    public let assetID: UUID
    public let version: UUID
    public let kind: WorkflowDataKind
    public let sha256: String
    public init(projectID: UUID, assetID: UUID, version: UUID = UUID(), kind: WorkflowDataKind, sha256: String) {
        self.projectID = projectID; self.assetID = assetID; self.version = version; self.kind = kind; self.sha256 = sha256
    }
}

public struct WorkflowCandidate: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let attemptID: UUID
    public var asset: WorkflowAssetReference?
    public var error: String? { didSet { errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public let seed: String
    public init(id: UUID = UUID(), attemptID: UUID = UUID(), asset: WorkflowAssetReference? = nil,
                error: String? = nil, seed: String, errorCode: String? = nil, errorArguments: [String: String]? = nil) {
        self.id = id; self.attemptID = attemptID; self.asset = asset; self.error = error; self.seed = seed; self.errorCode = errorCode; self.errorArguments = errorArguments
    }
}
public struct WorkflowExportReceipt: Codable, Sendable, Equatable {
    public let id: UUID
    public let names: [String]
    public let hashes: [String]
    public let completedAt: Date
    public init(id: UUID, names: [String], hashes: [String], completedAt: Date = Date()) {
        self.id = id; self.names = names; self.hashes = hashes; self.completedAt = completedAt
    }
}
public enum WorkflowValue: Codable, Sendable, Equatable {
    case asset(WorkflowAssetReference), collection([WorkflowCandidate]), receipt(WorkflowExportReceipt), data(WorkflowDatum)
    public var kind: WorkflowDataKind {
        switch self { case .asset(let a): a.kind; case .collection: .images; case .receipt: .receipt; case .data(let value): value.kind }
    }
    public var datum: WorkflowDatum? { if case .data(let value) = self { value } else if case .asset(let ref) = self { .asset(ref) } else { nil } }
    public var asset: WorkflowAssetReference? { switch self { case .asset(let a), .data(.asset(let a)): a; default: nil } }
    public var candidates: [WorkflowCandidate] { if case .collection(let a) = self { a } else { [] } }
}

/// Values are restricted by the operation's versioned field schema; unknown operations stay read-only.
public struct WorkflowNode: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var operationID: String
    public var definitionVersion: Int
    public var title: String
    public var parameters: [String: WorkflowScalar]
    public var control: WorkflowControlBlock?
    public var dataConfiguration: WorkflowDataConfiguration?
    public var assetReference: WorkflowAssetReference?
    // Absent on ordinary and legacy nodes. Checked again at execution.
    var recipeInstallation: QuickRecipeInstallation?
    // Only a user selection on an originally unbound node can be undone.
    // Absent on legacy fixed nodes and on automatic previews.
    public var selectedFromDefault: Bool?
    public var collectionRule: WorkflowAssetCollectionRule?
    public var librarySources: [WorkflowLibrarySource]?
    public init(id: UUID = UUID(), operationID: String, definitionVersion: Int = 1, title: String,
                parameters: [String: WorkflowScalar] = [:], assetReference: WorkflowAssetReference? = nil) {
        self.id = id; self.operationID = operationID; self.definitionVersion = definitionVersion
        self.title = title; self.parameters = parameters; self.assetReference = assetReference
    }
}
public struct WorkflowConnection: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceNode: UUID
    public var sourcePort: String
    public var targetNode: UUID
    public var targetPort: String
    public init(id: UUID = UUID(), sourceNode: UUID, sourcePort: String = "output", targetNode: UUID, targetPort: String = "input") {
        self.id = id; self.sourceNode = sourceNode; self.sourcePort = sourcePort; self.targetNode = targetNode; self.targetPort = targetPort
    }
}
public struct WorkflowLayout: Codable, Sendable, Equatable {
    public var nodeID: UUID
    public var x: Double
    public var y: Double
    public var collapsed: Bool
    public var width: Double?
    public var height: Double?
    public init(nodeID: UUID, x: Double, y: Double, collapsed: Bool = false, width: Double? = nil, height: Double? = nil) {
        self.width = width; self.height = height
        self.nodeID = nodeID; self.x = x; self.y = y; self.collapsed = collapsed
    }

    /// Conservative presentation budget for the current expanded card (bounded
    /// title/detail rows). Not an execution constraint or a saved-layout migration.
    public static func cardHeightBudget(inputs: Int, outputs: Int) -> Double {
        180 + 48 * Double(max(1, inputs) + max(1, outputs))
    }
}
public struct WorkflowGraph: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var revision: UUID
    public var name: String
    public var interface: WorkflowGraphInterface?
    public var toolSource: WorkflowToolReference? = nil
    public var nodes: [WorkflowNode]
    public var connections: [WorkflowConnection]
    public var layout: [WorkflowLayout]
    public init(id: UUID = UUID(), revision: UUID = UUID(), name: String = "新流程", nodes: [WorkflowNode] = [],
                connections: [WorkflowConnection] = [], layout: [WorkflowLayout] = []) {
        self.id = id; self.revision = revision; self.name = name; self.nodes = nodes; self.connections = connections; self.layout = layout
    }
}
public enum WorkflowStepStatus: String, Codable, Sendable {
    case queued, running, waiting, completed, partial, failed, cancelling, cancelled, interrupted, rejected, saving
    public var title: String {
        switch self {
        case .queued: "等待输入"; case .running: "运行中"; case .waiting: "等待确认"; case .completed: "已完成"
        case .partial: "部分完成"; case .failed: "失败"; case .cancelling: "正在取消"; case .cancelled: "已取消"
        case .interrupted: "已中断"; case .rejected: "已拒绝"; case .saving: "等待保存恢复"
        }
    }
}
public struct WorkflowDecision: Codable, Sendable, Equatable {
    public let id: UUID
    public let waitingStepID: UUID
    public let accepted: Bool
    public let selectedCandidateID: UUID?
    public let output: WorkflowAssetReference?
    public let selectedItemIDs: [String]?
    public let typedOutput: WorkflowValue?
    public init(id: UUID = UUID(), waitingStepID: UUID, accepted: Bool, selectedCandidateID: UUID? = nil, output: WorkflowAssetReference? = nil,
                selectedItemIDs: [String]? = nil, typedOutput: WorkflowValue? = nil) {
        self.id = id; self.waitingStepID = waitingStepID; self.accepted = accepted
        self.selectedCandidateID = selectedCandidateID; self.output = output
        self.selectedItemIDs = selectedItemIDs; self.typedOutput = typedOutput
    }
}
public struct WorkflowStepRun: Codable, Sendable, Equatable, Identifiable {
    public var languageEnd: WorkflowLanguageEnd? = nil
    public var executionRecords: [InferenceExecutionRecord]?
    /// Human edits at a waiting gate are durable drafts, never an implicit decision.
    public var humanTask: WorkflowHumanTask?
    public var reviewTextDraft: String?
    public var containerSelectionDraft: [String]?
    public var repeatRequested: Bool?
    public var inputsBound: Bool?
    public var id: UUID
    public var node: WorkflowNode
    public var signature: String
    public var inputs: [String: WorkflowValue]
    public var outputs: [String: WorkflowValue]
    public var status: WorkflowStepStatus
    public var error: String? { didSet { errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public var decision: WorkflowDecision?
    public init(id: UUID = UUID(), node: WorkflowNode, signature: String, inputs: [String: WorkflowValue] = [:],
                outputs: [String: WorkflowValue] = [:], status: WorkflowStepStatus = .queued) {
        self.id = id; self.node = node; self.signature = signature; self.inputs = inputs; self.outputs = outputs; self.status = status
    }
}
public struct WorkflowRun: Codable, Sendable, Equatable, Identifiable {
    public var batchParent: WorkflowBatchParent?
    public var id: UUID
    public var graph: WorkflowGraph
    public var planCheckpoint: WorkflowPlanCheckpoint?
    /// Explicit execution boundary and provenance. Nil preserves historical M0 scope inference.
    public var scope: WorkflowRunScope?
    public var targetNodeID: UUID
    public var steps: [WorkflowStepRun]
    public var status: WorkflowStepStatus
    public var createdAt: Date
    public init(id: UUID = UUID(), graph: WorkflowGraph, targetNodeID: UUID, steps: [WorkflowStepRun] = [], status: WorkflowStepStatus = .queued) {
        self.id = id; self.graph = graph; self.targetNodeID = targetNodeID; self.steps = steps; self.status = status; self.createdAt = Date()
    }
}
public struct WorkflowAssetRecord: Codable, Sendable, Equatable {
    public var reference: WorkflowAssetReference
    public var parents: [WorkflowAssetReference]
    public var operationID: String
    public var stepID: UUID?
    enum CodingKeys: String, CodingKey {
        case reference, parents, operationID, stepID, storedRequest = "request", metadata, messageEnd
    }
    var messageEnd: Int?
    var storedRequest: WorkflowRecordedRequest?
    public var request: InferenceRequest? {
        get { storedRequest?.value }
        set { storedRequest = newValue.map { WorkflowRecordedRequest($0) } }
    }
    public var metadata: [String: String]
    public init(reference: WorkflowAssetReference, parents: [WorkflowAssetReference] = [], operationID: String,
                stepID: UUID? = nil, request: InferenceRequest? = nil, metadata: [String: String] = [:]) {
        self.reference = reference; self.parents = parents; self.operationID = operationID
        self.stepID = stepID; self.metadata = metadata; self.request = request
    }
}
public struct WorkflowArchive: Codable, Sendable, Equatable {
    var messageTable: [WorkflowMessageCell]?
    static let supportedVersions = 1...4
    public var containerSubmissions: [WorkflowContainerSubmission]?
    public var assetCollection: WorkflowAssetCollection?
    var quickCollections: [QuickCollectionRecord]?
    public var collectionRequests: [WorkflowAssetCollectionRequest]?
    public var batchStages: [WorkflowBatchStage]?
    public var tools: [WorkflowToolDefinition]?
    public var version = 1
    public var revision: UUID
    public var graphs: [WorkflowGraph]
    public var runs: [WorkflowRun]
    public var assets: [WorkflowAssetRecord]
    public init(revision: UUID = UUID(), graphs: [WorkflowGraph] = [], runs: [WorkflowRun] = [], assets: [WorkflowAssetRecord] = []) {
        self.revision = revision; self.graphs = graphs; self.runs = runs; self.assets = assets
    }
}
public struct WorkflowSnapshotPointer: Codable, Sendable, Equatable {
    public let generation: UUID
    public let byteCount: Int
    public let sha256: String
    public var relativePath: String { "Workflows/\(generation.uuidString).json" }
    public init(generation: UUID, byteCount: Int, sha256: String) { self.generation = generation; self.byteCount = byteCount; self.sha256 = sha256 }
}
public struct WorkflowIssue: Error, LocalizedError, Codable, Sendable, Equatable {
    public var nodeID: UUID?
    public var port: String?
    public var reason: String
    /// Stable presentation identity; legacy diagnostics decode without it.
    public var code: String?
    /// Optional for legacy archives; arguments are presentation data, never identity.
    public var arguments: [String: String]?
    public init(_ reason: String, nodeID: UUID? = nil, port: String? = nil, code: String? = nil, arguments: [String: String] = [:]) {
        self.reason = reason; self.nodeID = nodeID; self.port = port; self.code = code
        var values = arguments
        if let port { values["port"] = port }
        self.arguments = values.isEmpty ? nil : values
    }
    /// Preserve a nested owned cause without storing translated text. The UI
    /// formats the cause through the same language pack; details keep its parameters.
    public static func causeArguments(for error: any Error, name: String = "cause") -> [String: String] {
        let issue = presentation(for: error)
        var values = [name + "Code": issue?.code ?? "workflow.stepStatus.failed"]
        let prefix = name + "."
        if let arguments = issue?.arguments {
            for (name, value) in arguments { values[prefix + name] = value }
        } else if issue == nil {
            values[prefix + "domain"] = (error as NSError).domain
            values[prefix + "systemCode"] = String((error as NSError).code)
        }
        return values
    }
    /// Presentation only: callers retain and catch the original error type.
    public static func presentation(for error: any Error) -> WorkflowIssue? {
        if let interchange = error as? ChatInterchangeError { return interchange.presentation }
        if let model = error as? ModelLibraryError { return model.presentation }
        if let project = error as? ProjectStoreError { return project.presentation }
        if let value = error as? SharedLibraryError { return value.presentation }
        if let value = error as? LibraryTagsError { return value.presentation }
        if let value = error as? ModelNodeTagStoreError { return value.presentation }
        if let extraction = error as? DocumentTextExtractionError { return extraction.presentation }
        if let value = error as? AudioMediaError { return value.presentation }
        if let value = error as? VideoInspectionError { return value.presentation }
        if let value = error as? TextSourcesError { return value.presentation }
        if let value = error as? TextDraftError { return value.presentation }

        if let credential = error as? ModelCredentialIssue {
            return .init(credential.localizedDescription, code: "modelManagement.accessError." + credential.localizationKey,
                arguments: credential.statusCode.map { ["code": String($0)] } ?? [:])
        }
        if let transport = error as? ModelTransientDownloadError {
            return .init(transport.localizedDescription,
                code: transport.status == nil ? "model.failure.temporaryConnection" : "model.failure.temporaryServer",
                arguments: transport.status.map { ["status": String($0)] } ?? [:])
        }
        if case ModelAtomicWriteError.publishedButUnsynced(let failure) = error {
            return .init(error.localizedDescription, code: "model.failure.publishedStateSyncIncomplete",
                arguments: causeArguments(for: failure))
        }
        if var issue = error as? WorkflowIssue {
            if let port = issue.port { var values = issue.arguments ?? [:]; values["port"] = port; issue.arguments = values }
            return issue
        }
        if let issue = error as? StructuredTextError {
            return .init(issue.localizedDescription, code: issue.code, arguments: issue.arguments)
        }
        if let issue = error as? ImageReferencePixelsError { return issue.presentation }
        if let issue = error as? WorkflowImageProcessorError { return issue.presentation }
        if error is LocationAccess.AccessError { return .init(error.localizedDescription, code: "location.access.unavailable") }
        if let value = error as? PNGRecipeError {
            let key: String
            switch value {
            case .privacyConflict: key = "consistency.legacy.RecipeHandoffView.207"
            case .sizeLimitExceeded: key = "consistency.legacy.RecipeHandoffView.208"
            case .unsupportedPNG, .unsupportedRecipe: key = "consistency.legacy.RecipeHandoffView.209"
            case .duplicateRecipe: key = "consistency.legacy.RecipeHandoffView.210"
            case .invalidPNG, .invalidRecipe: key = "consistency.legacy.RecipeHandoffView.211"
            }
            return .init(error.localizedDescription, code: key, arguments: ["reason": String(describing: value)])
        }
        if let value = error as? GenerationRecipeError {
            return .init(error.localizedDescription, code: "consistency.legacy.RecipeHandoffView.211", arguments: ["reason": String(describing: value)])
        }
        if let value = error as? WorkflowSaveFailure {
            return .init(error.localizedDescription, code: "workflow.failure.resultSaveIncomplete", arguments: value.presentationArguments)
        }
        if let value = error as? WorkflowImageHistoryFailure {
            var primary = presentation(for: value.failure) ?? .init(value.failure.localizedDescription, code: "workflow.stepStatus.failed")
            primary.arguments = (primary.arguments ?? [:]).merging(value.presentationArguments) { _, value in value }
            return primary
        }
        if let issue = error as? WorkflowOutputValidationFailure {
            return .init(error.localizedDescription, code: issue.end.noticeKey())
        }
        if error is CancellationError { return .init(error.localizedDescription, code: "workflow.stepStatus.cancelled") }
        guard let failure = error as? InferenceFailure else { return nil }
        let code: String
        var arguments: [String: String] = [:]
        switch failure {
        case .invalidRequest(_, let presentationCode, let values):
            if let presentationCode { return .init(failure.localizedDescription, code: presentationCode, arguments: values ?? [:]) }
            code = "invalidRequest"
        case .unknownBackend(let id): code = "unknownBackend"; arguments = ["id": id]
        case .unsupportedCapability(let value): code = "unsupportedCapability"; arguments = ["capability": value.rawValue]
        case .duplicateRun: code = "duplicateRun"
        case .queueFull: code = "queueFull"
        case .runtimeClosed: code = "runtimeClosed"
        case .invalidResourceEstimate: code = "invalidResourceEstimate"
        case .lowMemoryDecisionRequired: return .init(error.localizedDescription, code: "memory.waiting")
        case .memoryPressureStopped: return .init(error.localizedDescription, code: "memory.pressureStopped")
        case .memoryBudgetExceeded(let required, let limit):
            code = "memoryBudgetExceeded"; arguments = ["required": String(required), "limit": String(limit)]
        case .consumerTooSlow: code = "consumerTooSlow"
        case .executionBusy(let preparing):
            return .init(error.localizedDescription, code: preparing
                ? "workflow.failure.modelPreparationBusy" : "workflow.failure.executionBusy")
        case .backendFailed: code = "backendFailed"
        case .inputIntegrityChanged: code = "inputIntegrityChanged"
        case .resourceCleanupUnconfirmed: code = "resourceCleanupUnconfirmed"
        }
        return .init(error.localizedDescription, code: "workflow.failure." + code, arguments: arguments)
    }
    public var errorDescription: String? { [port.map { "端口 \($0)" }, reason].compactMap { $0 }.joined(separator: "：") }
}

public struct WorkflowPortDefinition: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let kinds: [WorkflowDataKind]
    public let required: Bool
    /// Ordered asset-list semantics shared by form rendering and runtime validation.
    /// nil leaves historical generic list ports unchanged.
    public let assetListKind: WorkflowDataKind?
    public init(_ id: String, _ title: String, kinds: [WorkflowDataKind], required: Bool = true,
                assetListKind: WorkflowDataKind? = nil) {
        self.id = id; self.title = title; self.kinds = kinds; self.required = required
        self.assetListKind = assetListKind
    }
    public func resolveAssets(_ value: WorkflowValue) throws -> [WorkflowAssetReference] {
        if let datum = value.datum { try datum.validate() }
        if let asset = value.asset, kinds.contains(asset.kind),
           assetListKind == nil || assetListKind == asset.kind { return [asset] }
        guard let kind = assetListKind, kinds.contains(.list),
              case .list(let element, let items)? = value.datum,
              element == .asset(kind), !items.isEmpty else {
            throw WorkflowIssue("此输入需要规定类型的资产或非空有序资产列表。", port: id, code: "workflow.validation.typedAssetInputRequired")
        }
        return try items.map { item in
            guard case .asset(let asset) = item.value, asset.kind == kind else {
                throw WorkflowIssue("资产列表含不兼容的项目。", port: id, code: "workflow.validation.incompatibleAssetListItem")
            }
            return asset
        }
    }
}
public enum WorkflowFieldKind: Sendable, Equatable { case text(multiline: Bool), integer, decimal, flag, choice([String]) }
public struct WorkflowFieldDefinition: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let kind: WorkflowFieldKind
    public let defaultValue: WorkflowScalar
    public let localizesDefaultText: Bool
    public init(_ id: String, _ title: String, _ kind: WorkflowFieldKind, _ defaultValue: WorkflowScalar,
                localizesDefaultText: Bool = false) {
        self.localizesDefaultText = localizesDefaultText
        self.id = id; self.title = title; self.kind = kind; self.defaultValue = defaultValue
    }
}
public enum WorkflowInteraction: Sendable, Equatable { case none, assetInput, textReview, candidateReview, containerReview }
public struct WorkflowOperationDefinition: Sendable, Equatable, Identifiable {
    public var id: String
    public var version: Int
    public var title: String
    public var detail: String
    public var inputs: [WorkflowPortDefinition]
    public var outputs: [WorkflowPortDefinition]
    public var fields: [WorkflowFieldDefinition]
    public var modelKind: WorkflowModelKind?
    public var interaction: WorkflowInteraction
    /// Only a declared operation may skip work across distinct runs. This
    /// policy never governs browsing or explicitly pinning a historical input.
    public let executionEffect: WorkflowEffect?
    public func permitsResultReuse(for node: WorkflowNode) -> Bool {
        guard node.operationID == id, node.definitionVersion == version else { return false }
        switch executionEffect {
        case .pure, .assetPublication: return true
        case .inference:
            guard node.parameters["randomSeed"] != .flag(true),
                  let seed = node.parameters["seed"]?.string, let value = UInt64(seed) else { return false }
            return seed == String(value)
        case .human, .externalExport, nil: return false
        }
    }
    /// Existing operation declares its Quick task; no separate model whitelist.
    public var quickCategory: QuickCategory?
    /// Current audio form capability; historical quickCategory remains decodable.
    public var quickAudio: QuickAudioPresentation?
    /// Only declared for a pinned default template that skips past reasoning
    /// when a new user query starts. Never affects the stored messages.
    public let skipsPriorReasoningForNewQuery: Bool
    public init(id: String, version: Int = 1, effect: WorkflowEffect? = nil, title: String, detail: String, inputs: [WorkflowPortDefinition],
                outputs: [WorkflowPortDefinition], fields: [WorkflowFieldDefinition] = [], modelKind: WorkflowModelKind? = nil, interaction: WorkflowInteraction = .none, quickCategory: QuickCategory? = nil, quickAudio: QuickAudioPresentation? = nil,
                skipsPriorReasoningForNewQuery: Bool = false) {
        self.skipsPriorReasoningForNewQuery = skipsPriorReasoningForNewQuery
        self.id = id; self.version = version; self.title = title; self.detail = detail
        if interaction != .none && interaction != .assetInput { executionEffect = .human }
        else if modelKind != nil { executionEffect = .inference }
        else { executionEffect = effect }
        self.inputs = inputs; self.outputs = outputs; self.fields = fields; self.modelKind = modelKind; self.interaction = interaction; self.quickCategory = quickCategory; self.quickAudio = quickAudio
    }
    public func makeNode(creationText: (String, String) -> String = { _, fallback in fallback }) -> WorkflowNode {
        let parameters = fields.map { field -> (String, WorkflowScalar) in
            if field.localizesDefaultText, case .text(let fallback) = field.defaultValue {
                let key = "workflow.operation." + id + ".default." + field.id
                return (field.id, .text(creationText(key, fallback)))
            }
            return (field.id, field.defaultValue)
        }
        return WorkflowNode(operationID: id, definitionVersion: version, title: title,
                            parameters: Dictionary(uniqueKeysWithValues: parameters))
    }
}
