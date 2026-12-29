import DInference
import Foundation

extension URL {
    func reservingOutput(for owner: UUID) -> URL {
        appendingPathComponent((owner.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
    }
}

extension EngineInvocation {
    var prompt: String? {
        if case let .text(value)? = (inputs["prompt"] ?? inputs["text"])?.first { return value }
        return nil
    }

    func positive(_ name: String) throws -> Int {
        guard case .number(let value)? = parameters[name], let int = Int(value.description), int > 0 else {
            throw InferenceFailure.invalidRequest(name)
        }
        return int
    }

    /// Both preserved operation IDs and new generated operations pin one signed row.
    func matchesMediaOperation(_ operation: String, revision: String?) -> Bool {
        if let route = DeclaredModel.route(operation) {
            return route.model.id == modelID && route.task == task && route.model.executionRevision == revision
        }
        guard let row = ModelCatalog.publicInventory.first(where: { $0.id == modelID }),
              row.workflowProfileID == operation, let spec = row.availableDeclaration,
              spec.executionRevision == revision, spec.tasks.contains(where: { $0.task == task }) else { return false }
        return true
    }

    func schema() throws -> EngineTaskSchema { try outputRoute().schema }

    func outputRoute() throws -> DeclaredModel {
        // A frozen output remains inspectable even after withdrawal. This
        // lookup grants neither an installation lease nor permission to run.
        guard let model = try DeclaredModel.catalog.get().models.first(where: { $0.id == modelID }),
              let schema = model.tasks.first(where: { $0.task == task }) else {
            throw InferenceFailure.invalidRequest("Unregistered output")
        }
        return DeclaredModel(model: model, schema: schema)
    }

    func mediaOutput(archived: WorkflowMediaOutput? = nil) throws -> WorkflowMediaOutput {
        if let archived {
            guard archived.modelID == modelID, archived.task == task else {
                throw InferenceFailure.inputIntegrityChanged("Changed media source")
            }
            if !DeclaredModel.supplied.contains(where: { $0.id == modelID }) { return archived }
        }
        let route = try outputRoute()
        let rate: Int64?
        if case .int(let value)? = route.model.engine.config["frameRate"] { rate = value }
        else { rate = nil }
        let current = WorkflowMediaOutput(modelID: modelID, task: task, output: route.schema.output,
            frameRate: rate, requiresFrames: route.schema.parameters.contains { $0.id == "durationFrames" })
        guard archived == nil || archived == current else {
            throw InferenceFailure.inputIntegrityChanged("Changed media specification")
        }
        return current
    }

    func checkAudio(_ format: AudioFormatInfo, delivered: Int64? = nil, archived: WorkflowMediaOutput? = nil) throws {
        let contract = try mediaOutput(archived: archived)
        let output = contract.output
        guard case .int(let rate)? = output["sampleRate"], rate > 0,
              case .int(let channels)? = output["channels"], channels > 0,
              format.container == .wav, format.sampleRate == Double(rate),
              format.channelCount == channels, format.floatingPoint, format.bitDepth == 32 else {
            throw InferenceFailure.backendFailed("Audio output format mismatch")
        }
        if output["deliveredFrameProfile"] != nil {
            guard let delivered, format.frameCount == delivered else {
                throw InferenceFailure.backendFailed("Delivered audio frame count mismatch")
            }
        }
        if contract.requiresFrames {
            let frames = try positive("durationFrames")
            guard let clock = contract.frameRate, clock > 0,
                  Decimal(format.frameCount) * Decimal(clock) == Decimal(frames) * Decimal(rate) else {
                throw InferenceFailure.backendFailed("Audio frame count mismatch")
            }
        }
        if case .number(let seconds)? = parameters["durationSeconds"] {
            guard Decimal(format.frameCount) == seconds * Decimal(rate) else {
                throw InferenceFailure.backendFailed("Audio duration mismatch")
            }
        }
    }
}

extension ModelUsageLease {
    func installedImage(_ image: ImageRequest, capability: ImageExecutionCapability,
                        spec: EngineDeclaration?, directory: URL) throws -> InferenceInput {
        guard let spec, spec.offered, spec.executionRevision == reference.revision,
              modelID.rawValue == reference.installationID else {
            throw InferenceFailure.inputIntegrityChanged("Image installation changed")
        }
        let resolved = try capability.resolvedCapability(for: image)
        return try .declared(spec.imageInvocation(image, resolved: resolved.profile, directory: directory))
    }
}

extension InferenceRequest {
    /// Reading a frozen document must not reopen the old installation.
    /// Enqueue additionally pins the supplied engine, recipe and artifact owner.
    func documentInput(directory: URL? = nil) throws -> InferenceInput {
        guard case .declared(let call) = input, call.task == .image else { return input }
        guard model.installationID != nil, model.revision?.isEmpty == false else {
            throw ProjectStoreError.invalidTransition
        }
        let projection = try call.imageArguments(residency: call.residency, document: true)
        if let directory {
            guard directory.absoluteURL == call.outputDirectory.absoluteURL,
                  let spec = DeclaredModel.supplied.first(where: { $0.id == call.modelID && $0.offered }),
                  spec.executionRevision == model.revision,
                  let profile = projection.executionProfile,
                  try spec.imageInvocation(projection, resolved: profile, directory: directory) == call else {
                throw ProjectStoreError.invalidTransition
            }
        }
        return .image(projection)
    }

    /// A document may only own its frozen analysis input. Reading an archived
    /// job never opens the captured directory or grants a new execution lease.
    func documentAnalysis(directory: URL? = nil) throws -> PitchAnalysisRequest {
        guard let source = input.pitchSource else { throw ProjectStoreError.invalidTransition }
        if case .declared(let call) = input {
            guard model.installationID != nil, model.revision?.isEmpty == false,
                  call.inputs == ["audio": [.analysis(source)]], call.parameters.isEmpty,
                  call.seed == nil, call.method == nil else { throw ProjectStoreError.invalidTransition }
            if let directory {
                guard directory.absoluteURL == call.outputDirectory.absoluteURL,
                      let candidate = DeclaredModel.supplied.first(where: { $0.id == call.modelID }),
                      candidate.executionRevision == model.revision,
                      try candidate.invocation(for: .pitch, inputs: call.inputs, parameters: [:],
                                               outputDirectory: directory) == call else {
                    throw ProjectStoreError.invalidTransition
                }
            }
        } else if model.revision != PitchAnalysisRequest.modelSHA256 {
            throw ProjectStoreError.invalidTransition
        }
        return source
    }
}

extension InferenceInput {
    var pitchSource: PitchAnalysisRequest? {
        switch self {
        case .pitch(let value): return value
        case .declared(let call) where call.task == .pitch:
            if case .analysis(let source)? = call.inputs["audio"]?.first { return source }
            return nil
        default: return nil
        }
    }
}

extension ProjectFiles {
    static func declaredArtifact(_ file: ArtifactReference, request: InferenceRequest,
                                 call: EngineInvocation, root: URL) throws -> String {
        let name = call.outputDirectory.lastPathComponent
        let target = root.appendingPathComponent("Tasks").appendingPathComponent(name)
        guard call.outputDirectory.standardizedFileURL.path == target.path, taskOwner(name) == request.id,
              file.url.path.hasPrefix(target.path + "/"), file.url.path == file.url.standardizedFileURL.path,
              file.url.isFileURL, file.mediaType == call.task.resultMediaType else {
            throw ProjectStoreError.unsafePath(file.url.path)
        }
        switch call.task {
        case .image: return try relativeArtifact(file.url, root: root, jobID: request.id)
        case .video: return try relativeVideoArtifact(file.url, root: root, jobID: request.id)
        case .music, .speech: return try relativeAudioArtifact(file.url, root: root, jobID: request.id)
        case .pitch where file.url.lastPathComponent == "pitch.json" && file.url.deletingLastPathComponent().path == target.path:
            return "Tasks/" + name + "/pitch.json"
        default: throw ProjectStoreError.unsafePath(file.url.path)
        }
    }
    static func taskOwner(_ name: String) -> UUID? {
        guard name.count == 73 else { return nil }
        let separator = name.index(name.startIndex, offsetBy: 36)
        guard name[separator] == "-", UUID(uuidString: String(name[name.index(after: separator)...])) != nil else { return nil }
        return UUID(uuidString: String(name[..<separator]))
    }

    static func relativeArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix), url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count))
        let parts = try components(relative)
        guard parts.count == 3, parts[0] == "Tasks", taskOwner(parts[1]) == jobID, parts[2] == "image.png" else {
            throw ProjectStoreError.unsafePath(relative)
        }
        return relative
    }

    static func relativeVideoArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix), url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count)), parts = try components(relative)
        guard parts.count == 3, parts[0] == "Tasks", parts[1] == parts[1].lowercased(),
              taskOwner(parts[1]) == jobID, parts[2] == "output.mp4" else { throw ProjectStoreError.unsafePath(relative) }
        return relative
    }

    static func relativeAudioArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix),
              url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count))
        let parts = try components(relative)
        guard parts.count == 4, parts[0] == "Tasks",
              parts[1] == parts[1].lowercased(), taskOwner(parts[1]) == jobID,
              parts[2] == "job", parts[3] == "output.wav" else {
            throw ProjectStoreError.unsafePath(relative)
        }
        return relative
    }
}
