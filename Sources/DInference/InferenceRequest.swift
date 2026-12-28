import Foundation

public enum InferenceCapability: String, Sendable, Codable, Hashable {
    case textGeneration
    case imageGeneration
    case audioGeneration
    case videoGeneration
    case audioPitchAnalysis
    case audioSingingGeneration
}

/// A resolved local model. Downloading and obtaining sandbox access belong to the host.
/// A revision/digest is useful provenance, but does not itself validate file contents.
public struct ModelReference: Sendable, Codable, Equatable {
    public let directory: URL
    public let revision: String?

    /// Optional for old projects and unregistered resources. Never grants access.
    public let installationID: UUID?

    public init(directory: URL, revision: String? = nil, installationID: UUID? = nil) {
        self.installationID = installationID
        self.directory = directory
        self.revision = revision
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // Codable writes absolute URLs. Bundle URLs may retain a base before saving;
        // compare their locations while preserving the original URL for host access.
        lhs.directory.absoluteURL == rhs.directory.absoluteURL && lhs.revision == rhs.revision
            && lhs.installationID == rhs.installationID
    }
}

/// This deliberately describes implemented contract shapes, not every future modality.
/// Tokenization, latents, tensor layouts, and model-specific conditioning stay in backends.
public enum InferenceInput: Sendable, Codable, Equatable {
    case text(TextRequest)
    case image(ImageRequest)
    case audio(AudioRequest)
    case video(VideoRequest)
    case pitch(PitchAnalysisRequest)
    case singing(SingingRequest)
    case declared(EngineInvocation)

    public var capability: InferenceCapability {
        switch self {
        case .text: .textGeneration
        case .image: .imageGeneration
        case .audio: .audioGeneration
        case .video: .videoGeneration
        case .pitch: .audioPitchAnalysis
        case .singing: .audioSingingGeneration
        case .declared(let invocation): invocation.task.capability
        }
    }
}

/// Admission order only; an active job is never preempted.
public enum InferenceAdmissionPriority: String, Sendable, Codable { case interactive, background }

/// Permission to evaluate another execution organization, never permission to run it.
/// Missing in old records means the recorded loading strategy remains fixed.
public enum InferenceLoadingSelection: String, Sendable, Codable { case automatic }

public struct InferenceRequest: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public private(set) var model: ModelReference
    public private(set) var input: InferenceInput
    public func replacingInput(_ value: InferenceInput) -> Self {
        var copy = self
        copy.input = value
        return copy
    }
    /// Explicit caller selection, frozen with the job. Nil uses the host's default.
    /// This is a runtime admission budget, never a measured physical-memory cap.
    /// Backends may explicitly map it to a soft guidance value; video currently does.
    public let memoryBudgetBytes: UInt64?
    /// Nil preserves old records and schedules as interactive.
    public let priority: InferenceAdmissionPriority?
    public let loadingSelection: InferenceLoadingSelection?

    public init(id: UUID = UUID(), model: ModelReference, input: InferenceInput,
                memoryBudgetBytes: UInt64? = nil, priority: InferenceAdmissionPriority? = nil,
                loadingSelection: InferenceLoadingSelection? = nil) {
        self.id = id
        self.model = model
        self.input = input
        self.memoryBudgetBytes = memoryBudgetBytes
        self.priority = priority
        self.loadingSelection = loadingSelection
    }

    /// The application freezes each new run once, before it can acquire input
    /// leases or emit partial results. Decoding an existing record never calls this.
    public static func freeze(id: UUID = UUID(), model: ModelReference, input: InferenceInput,
                              memoryBudgetBytes: UInt64? = nil, priority: InferenceAdmissionPriority? = nil,
                              loadingSelection: InferenceLoadingSelection? = nil) throws -> Self {
        let request = InferenceRequest(id: id, model: model, input: input,
                                       memoryBudgetBytes: memoryBudgetBytes, priority: priority,
                                       loadingSelection: loadingSelection)
        try request.validate()
        return request
    }

    /// A host can supply a default to the execution copy only. A frozen explicit
    /// budget is never replaced, including on a retry or a different installation.
    public func resolvingDefaultBudget(_ bytes: UInt64) throws -> Self {
        guard memoryBudgetBytes == nil else { return self }
        return try Self.freeze(id: id, model: model, input: input, memoryBudgetBytes: bytes,
                               priority: priority, loadingSelection: loadingSelection)
    }

    /// Only a lease holder can admit the resulting value. A verified copy may have
    /// a different location and installation ID, never a different revision or input.
    public func bindingExecutionFiles(_ verified: ModelReference) throws -> Self {
        guard verified.revision == model.revision else {
            throw InferenceFailure.inputIntegrityChanged("The execution revision changed")
        }
        var bound = self
        bound.model = verified
        try bound.validate()
        return bound
    }

    /// Common validation only. Backends must also validate architecture and capabilities.
    public func validate() throws {
        guard loadingSelection != .automatic || explicitLowMemoryMethod == nil else {
            throw InferenceFailure.invalidRequest("Automatic evaluation cannot also specify a fixed low-memory strategy.")
        }
        if let memoryBudgetBytes {
            guard memoryBudgetBytes > 0, memoryBudgetBytes <= Int64.max else {
                throw InferenceFailure.invalidRequest("The explicit memory budget must be positive and representable.")
            }
        }
        guard model.directory.isFileURL, model.directory.path.hasPrefix("/") else {
            throw InferenceFailure.invalidRequest("Model directory must be a local absolute file URL.")
        }
        switch input {
        case .declared(let invocation):
            try invocation.validate()
        case .singing(let singing):
            try singing.validate()
        case .pitch(let pitch):
            try pitch.validate()
        case .video(let video):
            try video.validate()
        case .text(let text):
            try text.validateSampling()
            guard text.maxTokens > 0, text.temperature.isFinite,
                  text.temperature >= 0, text.topP.isFinite, text.topP > 0, text.topP <= 1 else {
                throw InferenceFailure.invalidRequest("Invalid text generation parameters.")
            }
        case .audio(let audio):
            try audio.validate()
        case .image(let image):
            try image.referenceImage?.validate()
            guard image.width > 0, image.height > 0, image.steps > 0,
                  image.guidanceScale.isFinite, image.guidanceScale >= 0 else {
                throw InferenceFailure.invalidRequest("Invalid image generation parameters.")
            }
        }
    }
}
