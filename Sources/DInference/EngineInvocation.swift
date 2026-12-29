import Foundation

/// Media access is always scoped by the caller. A stored URL or digest is not a grant.
public enum EngineInputValue: Codable, Sendable, Equatable {
    case text(String)
    case message(TextMessage)
    case image(TextImageReference)
    case video(TextVideoReference)
    case tool(TextToolDefinition)
    case analysis(PitchAnalysisRequest)
    case rgb(ImageReference)
    case frame(VideoFrameReference)
    case audioSource(AudioSourceReference)
    case file(url: URL, sha256: String)

    fileprivate func check(port: String) throws {
        switch (port, self) {
        case (let key, .text) where ["prompt", "lyrics", "text", "notes", "chords"].contains(key): break
        case ("audio", .analysis(let source)): try source.validate()
        case ("references", .rgb(let source)): try source.validate()
        case ("firstFrame", .frame(let frame)), ("lastFrame", .frame(let frame)): try frame.validate()
        case ("sourceAudio", .audioSource(let source)), ("referenceAudio", .audioSource(let source)): try source.validate()
        case ("images", .image(let source)): try source.validate()
        case ("videos", .video(let source)): try source.validate()
        case ("messages", .message), ("tools", .tool): break
        case (let key, .file(let url, let digest)) where ["references", "images", "videos", "files", "audio"].contains(key):
            try requireModel(url.isFileURL && url.path.hasPrefix("/") && digest.utf8.count == 64
                && EngineDeclaration.pin(digest), port)
        default: throw InferenceFailure.invalidRequest("Invalid input: \(port)")
        }
    }
}

/// Persisted user intent. The signed binding is always resolved again before admission.
public struct EngineInvocation: Codable, Sendable, Equatable {
    public let modelID: String
    public let task: EngineTask
    public private(set) var inputs: [String: [EngineInputValue]]
    public let parameters: [String: EngineScalar]
    public let seed: UInt64?
    public private(set) var method: LowMemoryMethod?
    public let outputDirectory: URL
    public var residency: EngineResidency { method == nil ? .full : .low }

    fileprivate init(modelID: String, task: EngineTask, inputs: [String: [EngineInputValue]],
                     parameters: [String: EngineScalar], method: LowMemoryMethod?, outputDirectory: URL) {
        self.modelID = modelID
        self.task = task
        self.inputs = inputs
        var fields = parameters
        if case let .number(n) = fields.removeValue(forKey: "seed") {
            seed = UInt64(n.description)
        } else { seed = nil }
        self.parameters = fields
        self.method = method
        self.outputDirectory = outputDirectory
    }

    /// Rebuild a storage header or its exact message stream. Admission still
    /// validates the complete invocation against the selected declaration.
    public func replacingMessages(_ messages: [TextMessage]?) -> Self {
        guard task == .text else { return self }
        var copy = self
        copy.inputs["messages"] = messages?.map(EngineInputValue.message)
        return copy
    }

    fileprivate var invocationFields: [String: EngineScalar] {
        var fields = parameters
        if let seed { fields["seed"] = .number(Decimal(seed)) }
        return fields
    }

    public func withTextWorkspace(_ url: URL) throws -> Self {
        guard task == .text else { throw InferenceFailure.invalidRequest("Not a text job") }
        return .init(modelID: modelID, task: task, inputs: inputs, parameters: invocationFields,
                     method: method, outputDirectory: url)
    }

    func selecting(_ method: LowMemoryMethod) -> Self {
        var updated = self
        updated.method = method
        return updated
    }

    func validate() throws {
        try requireModel(EngineDeclaration.identifier(modelID) && outputDirectory.isFileURL
            && outputDirectory.path.hasPrefix("/") && parameters["seed"] == nil, "invocation")
        if task == .text {
            let messages = try inputs["messages"]?.map { item -> TextMessage in
                guard case .message(let value) = item else { throw InferenceFailure.invalidRequest("message") }
                return value
            }
            let tools = try inputs["tools"]?.map { item -> TextToolDefinition in
                guard case .tool(let value) = item else { throw InferenceFailure.invalidRequest("tool") }
                return value
            }
            if messages != nil {
                try requireModel(inputs["prompt"] == nil && inputs["images"] == nil && inputs["videos"] == nil,
                                 "mixed conversation and prompt")
            }
            try TextRequest.checkProtocol(prompt: "", messages: messages, tools: tools, resolvedMessages: messages ?? [])
        } else if inputs["messages"] != nil || inputs["tools"] != nil {
            throw InferenceFailure.invalidRequest("Non-text conversation")
        }
        for (name, items) in inputs {
            for item in items { try item.check(port: name) }
        }
    }
}

public extension EngineDeclaration {
    /// Validate the exact saved call before handing any output location to a backend.
    /// No missing value can silently pick up a new default, even if it was zero.
    func checkedInvocation(_ frozen: EngineInvocation, reserving child: URL? = nil,
                           mismatch: any Error = InferenceFailure.invalidRequest("Invalid model contract: frozen fields")) throws -> EngineInvocation {
        let checked = try invocation(for: frozen.task, inputs: frozen.inputs, parameters: frozen.invocationFields,
                                     method: frozen.method, outputDirectory: frozen.outputDirectory)
        guard checked == frozen else { throw mismatch }
        guard let child else { return checked }
        let root = checked.outputDirectory.standardizedFileURL
        guard [.video, .music, .speech].contains(checked.task), child.isFileURL, child.hasDirectoryPath,
              child.host == root.host, child.query == nil, child.fragment == nil,
              !child.lastPathComponent.contains("/"),
              child.absoluteURL == root.appendingPathComponent(child.lastPathComponent, isDirectory: true).absoluteURL,
              child.path == child.standardizedFileURL.path, child.path != root.path,
              child.deletingLastPathComponent().standardizedFileURL.path == root.path else { throw mismatch }
        return EngineInvocation(modelID: checked.modelID, task: checked.task, inputs: checked.inputs,
                                parameters: checked.invocationFields, method: checked.method, outputDirectory: child)
    }

    func invocation(for task: EngineTask, inputs: [String: [EngineInputValue]],
                    parameters: [String: EngineScalar], method: LowMemoryMethod? = nil,
                    outputDirectory: URL) throws -> EngineInvocation {
        guard let schema = tasks.first(where: { $0.task == task }) else {
            throw InferenceFailure.unsupportedCapability(task.capability)
        }
        var counts = inputs.mapValues(\.count)
        // Ordered chat parts cannot smuggle undeclared attachments into a text-only model.
        for item in inputs["messages"] ?? [] {
            guard case .message(let message) = item else { throw InferenceFailure.invalidRequest("message") }
            for part in message.parts {
                switch part {
                case .image(let image):
                    try image.validate()
                    counts["images", default: 0] += 1
                case .video(let video):
                    try video.validate()
                    counts["videos", default: 0] += 1
                case .text: break
                }
            }
        }
        let fields = try schema.resolve(parameters, counts: counts)
        let request = EngineInvocation(modelID: id, task: task, inputs: inputs, parameters: fields,
                                       method: method, outputDirectory: outputDirectory)
        try request.validate()
        try requireModel(residency.contains(request.residency), "loading strategy")
        return request
    }
}

/// Inspection is weight-free. The engine must check the same identity when it opens
/// the files for calculation, even after a user confirmation or a delayed callback.
public struct EngineInspection: Codable, Sendable, Equatable {
    public let seal: String
    public let retainedBytes, requiredFreeBytes: UInt64
    public let needsCopy: Bool
    /// Identity of a replaceable component, separate from the immutable source seal.
    /// An absent component may be prepared on the same leased installation.
    public let componentSeal: String?
    public init(seal: String, retainedBytes: UInt64, requiredFreeBytes: UInt64, needsCopy: Bool,
                componentSeal: String? = nil) {
        self.seal = seal
        self.componentSeal = componentSeal
        self.retainedBytes = retainedBytes
        self.requiredFreeBytes = requiredFreeBytes
        self.needsCopy = needsCopy
    }
}

public struct EngineEstimate: Codable, Sendable, Equatable {
    public let method: LowMemoryMethod?
    public let version: Int
    public let resources: ResourceEstimate
    public init(method: LowMemoryMethod?, version: Int, resources: ResourceEstimate) {
        self.method = method
        self.version = version
        self.resources = resources
    }
}

/// The host owns the staging area and determines whether the work can resume.
/// No grant, script or install policy is deserialized from user content here.
public struct EnginePreparation: Codable, Sendable {
    public let source: ModelReference
    public let seal: String
    public let step: EngineDeclaration.Preparation
    public let staging: URL
    public let resume: String?
    public init(source: ModelReference, seal: String, step: EngineDeclaration.Preparation, staging: URL, resume: String?) {
        self.source = source
        self.seal = seal
        self.step = step
        self.staging = staging
        self.resume = resume
    }
}

/// A standalone validation or CLI call has a scoped folder, never a fabricated installation.
/// This capability comes from the host, not the serialized request.
public enum EngineAccess: Sendable {
    case installation
    case folder(URL)

    public func permits(_ model: ModelReference) -> Bool {
        switch self {
        case .installation: model.installationID != nil
        case .folder(let url):
            model.installationID == nil && url.isFileURL && url.path.hasPrefix("/") &&
                url.absoluteURL == model.directory.absoluteURL
        }
    }
}

public struct EngineJob: Codable, Sendable, Equatable {
    public let id: UUID
    public let model: ModelReference
    public let invocation: EngineInvocation
    public let memoryBudgetBytes: UInt64
    public let seal: String

    public let componentSeal: String?

    public init(request: InferenceRequest, declaration: EngineDeclaration, seal: String,
                access: EngineAccess = .installation, componentSeal: String? = nil) throws {
        try requireModel(componentSeal?.isEmpty != true, "component identity")
        self.componentSeal = componentSeal
        guard case .declared(let frozen) = request.input,
              let budget = request.memoryBudgetBytes, budget > 0, !seal.isEmpty,
              request.model.revision == declaration.executionRevision, access.permits(request.model) else {
            throw InferenceFailure.invalidRequest("Missing engine binding")
        }
        try request.validate()
        var fields = frozen.parameters
        if let seed = frozen.seed { fields["seed"] = .number(Decimal(seed)) }
        let checked = try declaration.invocation(for: frozen.task, inputs: frozen.inputs, parameters: fields,
                                                method: frozen.method, outputDirectory: frozen.outputDirectory)
        try requireModel(checked == frozen, "frozen fields")
        self.id = request.id
        self.model = request.model
        self.invocation = frozen
        self.memoryBudgetBytes = budget
        self.seal = seal
    }
}

public typealias EngineEmitter = @Sendable (InferenceOutput) async throws -> Void

public protocol ModelEngine: Sendable {
    func inspect(_ model: ModelReference, residency: EngineResidency, declaration: EngineDeclaration) async throws -> EngineInspection
    func estimate(_ job: EngineJob, declaration: EngineDeclaration) async throws -> [EngineEstimate]
    func prepare(_ request: EnginePreparation, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> EngineInspection
    func run(_ job: EngineJob, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> InferenceResult
    func release() async
}
