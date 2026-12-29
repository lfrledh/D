import DMLXBackend
import Darwin
import DInference
import DRuntime
import Foundation

/// AUDIO1 host bridge for the separately pinned local Python SA3 provider. The child process,
/// not this Swift adapter, imports MLX. One instance belongs to one InferenceRuntime.
public actor DiffusionAudioEngine: ModelEngine {
    static let descriptor = BackendDescriptor(
        id: "mlx.audio.sa3", version: "1", capabilities: [.audioGeneration])
    public nonisolated let executionCapability: AudioExecutionCapability

    private let configurations: [AudioBackendProfile: AudioBackendConfiguration]
    private var lease: UUID?
    private var executing = false
    private var releasing = false
    private var cleanupUnconfirmed = false

    public init(configuration: AudioBackendConfiguration) throws {
        try self.init(configurations: [configuration])
    }

    init(configurations values: [AudioBackendConfiguration]) throws {
        guard let first = values.first else { throw InferenceFailure.invalidRequest("No audio profiles") }
        var table = [AudioBackendProfile: AudioBackendConfiguration]()
        for value in values {
            guard value.timeoutSeconds.isFinite, value.timeoutSeconds > 0,
                  value.cancellationGraceSeconds.isFinite, value.cancellationGraceSeconds > 0,
                  value.artifactDirectory == first.artifactDirectory,
                  table.updateValue(value, forKey: value.profile) == nil else {
                throw InferenceFailure.invalidRequest("Invalid audio deployment")
            }
        }
        configurations = table
        // Only the single-profile host uses this property. The app publishes .task.
        executionCapability = AudioExecutionCapabilities.sa3(profile: first.profile)
    }

    func configuration(for declaration: EngineDeclaration) throws -> AudioBackendConfiguration {
        guard declaration.engine.id == Self.descriptor.id,
              case .string(let raw)? = declaration.engine.config["profile"],
              let profile = AudioBackendProfile(rawValue: raw), let value = configurations[profile] else {
            throw InferenceFailure.inputIntegrityChanged("Missing audio profile")
        }
        return value
    }

    public func run(_ task: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let configuration = try configuration(for: declaration)
        guard task.invocation.modelID == declaration.id else {
            throw InferenceFailure.inputIntegrityChanged("Audio model changed")
        }
        let request = InferenceRequest(id: task.id, model: task.model,
            input: .audio(try Self.audio(task.invocation)), memoryBudgetBytes: task.memoryBudgetBytes)
        guard !executing, !releasing, lease == nil else {
            throw InferenceFailure.backendFailed("Audio execution requires release of the preceding run.")
        }
        executing = true
        defer { executing = false }
        try Task.checkCancellation()

        try configuration.confirmDeployment?()
        let inventory = try AudioModelInventory.inspect(request, configuration: configuration)
        try Self.checkFiles(inventory, declaration)
        if try Self.seal(task.model, inventory) != task.seal {
            throw InferenceFailure.inputIntegrityChanged("Approved SA3 files changed before execution.")
        }
        try Task.checkCancellation()
        guard case .audio(let audio) = request.input else {
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        guard inventory.estimatedPeakBytes <= task.memoryBudgetBytes else {
            throw InferenceFailure.invalidResourceEstimate
        }
        let sourceInfo: AudioWAV.SourceInfo?
        if let source = audio.source {
            sourceInfo = try AudioWAV.validateSource(source.url, reference: source)
        } else {
            sourceInfo = nil
        }
        try inventory.confirmUnchanged()
        try Task.checkCancellation()

        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token)
        lease = token
        try inventory.confirmUnchanged()
        if try Self.seal(task.model, inventory) != task.seal {
            throw InferenceFailure.inputIntegrityChanged("Approved SA3 files changed while queued.")
        }
        let runDirectory: URL
        do {
            runDirectory = try Self.makeRunDirectory(root: inventory.configuration.artifactDirectory,
                                                     requestID: request.id,
                reserved: task.invocation.reservedTaskName(under: configuration.artifactDirectory, owner: task.id))
        } catch {
            // The lease remains owned until runtime calls release, matching every other MLX backend.
            throw error
        }

        do {
            let job = runDirectory.appendingPathComponent("job", isDirectory: true)
            let temporary = runDirectory.appendingPathComponent("tmp", isDirectory: true)
            let cache = runDirectory.appendingPathComponent("cache", isDirectory: true)
            let requestURL = runDirectory.appendingPathComponent("request.json")
            let requestData = try Self.encodeRequest(request, audio: audio)
            let metadataExpectation = try AudioMetadataExpectation(
                requestData: requestData, inventory: inventory, audio: audio, sourceInfo: sourceInfo)
            try AudioFileSystem.writeExclusive(requestData, to: requestURL)

            let environment = [
                "PATH": "/usr/bin:/bin",
                "LANG": "en_US.UTF-8",
                "LC_ALL": "en_US.UTF-8",
                "PYTHONDONTWRITEBYTECODE": "1",
                "PYTHONNOUSERSITE": "1",
                "PYTHONPYCACHEPREFIX": cache.appendingPathComponent("pycache").path,
                "TMPDIR": temporary.path,
                "XDG_CACHE_HOME": cache.path,
            ]
            var paths = [
                "request": requestURL.path, "job_directory": job.path, "model_directory": inventory.directory.path,
                "profile": inventory.profile.rawValue, "manifest": inventory.configuration.modelManifest.path,
                "vendor_directory": inventory.configuration.vendorDirectory.path,
                "revision": AudioModelInventory.revision, "runID": request.id.uuidString.lowercased()
            ]
            let access: AudioProviderAccess?
            if let root = configuration.accessBootstrapRoot {
                var directories = [inventory.directory, runDirectory]
                if let source = audio.source {
                    let directory = source.url.deletingLastPathComponent().standardizedFileURL
                    directories.append(directory)
                    paths["access_source_directory"] = directory.path
                }
                access = try AudioProviderAccess.prepare(root: root, runID: request.id,
                                                         directories: directories)
                paths["access_manifest"] = access!.manifest.path
                paths["access_run_id"] = request.id.uuidString.lowercased()
            } else { access = nil }
            let response: Result<AudioProviderResult, Error>
            do {
                try configuration.confirmDeployment?()
                let process = try SubprocessModelEngine(interpreter: inventory.configuration.pythonExecutable,
                    host: SubprocessModelEngine.signedHost(), implementation: inventory.configuration.providerScript,
                    workspace: access?.directory ?? runDirectory, environment: environment,
                    timeout: inventory.configuration.timeoutSeconds, grace: inventory.configuration.cancellationGraceSeconds)
                let data: String = try await process.call("run", declaration, paths,
                                                          maximumStreamBytes: 16 * 1024 * 1024,
                                                          maximumMessageBytes: 2 * 1024 * 1024, emit)
                guard data.utf8.count <= 2 * 1024 * 1024 else {
                    throw InferenceFailure.backendFailed("Audio terminal exceeds limit")
                }
                response = .success(try AudioProviderProtocol.parseResultSnapshot(Data(data.utf8), runID: request.id))
            } catch {
                if case InferenceFailure.resourceCleanupUnconfirmed = error {
                    cleanupUnconfirmed = true
                    throw error
                }
                response = .failure(error)
            }
            // Even after cancellation, verify the frozen inputs after both pipes and
            // the process have drained. Hold the lease until this check completes.
            try await Task.detached(priority: .utility) { [configuration] in
                try access?.finish()
                try configuration.confirmDeployment?()
                try inventory.confirmUnchanged()
                let sent = try AudioFileSystem.readRegularFile(
                    requestURL, label: "Audio request", maximumBytes: UInt64(requestData.count))
                guard sent.0 == requestData, try Self.seal(task.model, inventory) == task.seal else {
                    throw InferenceFailure.inputIntegrityChanged("Audio request or weights changed during execution.")
                }
                if let source = audio.source {
                    let after = try AudioWAV.validateSource(source.url, reference: source)
                    guard after.sha256 == sourceInfo?.sha256,
                          after.sampleEncoding == sourceInfo?.sampleEncoding else {
                        throw InferenceFailure.inputIntegrityChanged("Audio source changed during execution.")
                    }
                }
            }.value
            let terminal = try response.get()
            try Task.checkCancellation()
            let output = job.appendingPathComponent("output.wav")
            let recordURL = job.appendingPathComponent("result.json")
            let expectedFrames = audio.source?.frameCount
                ?? Int64((audio.durationSeconds * 44_100).rounded(.toNearestOrEven))
            let recordData = try AudioFileSystem.readRegularFile(
                recordURL, label: "Audio result record", maximumBytes: 2 * 1024 * 1024).0
            let record = try AudioProviderProtocol.parseResultSnapshot(recordData, runID: request.id)
            guard record == terminal else {
                throw InferenceFailure.backendFailed("result.json differs from the provider terminal result.")
            }
            try AudioProviderProtocol.validateMetadata(terminal, expected: metadataExpectation)
            let artifact = try AudioWAV.validateOutput(output, claim: terminal.artifact,
                                                       expectedFrames: expectedFrames)
            try Task.checkCancellation()
            try await emit(.artifact(artifact))
            return InferenceResult(
                artifacts: [artifact],
                metadata: [
                    "profile": inventory.profile.rawValue,
                    "modelRevision": AudioModelInventory.revision,
                    "precision": "dit=float16,text=float16,encoder=float32,decoder=float32,master=float32",
                    "recordPath": recordURL.path,
                ])
        } catch is CancellationError {
            // Published provider files, if any, remain under this exact owned run directory.
            throw CancellationError()
        } catch let failure as InferenceFailure {
            let detail = "\(failure.localizedDescription) Audio diagnostics were retained at \(runDirectory.path)."
            switch failure {
            case .inputIntegrityChanged: throw InferenceFailure.inputIntegrityChanged(detail)
            case .resourceCleanupUnconfirmed: throw InferenceFailure.resourceCleanupUnconfirmed(detail)
            default: throw InferenceFailure.backendFailed(detail)
            }
        } catch {
            throw InferenceFailure.backendFailed(
                "Audio execution failed; diagnostics were retained at \(runDirectory.path): \(error.localizedDescription)")
        }
    }

    public func release() async {
        guard !executing, !releasing, !cleanupUnconfirmed, let token = lease else { return }
        releasing = true
        defer { releasing = false }
        // No scanning or deletion: valid publications and failed diagnostic directories survive.
        lease = nil
        await MLXExecutionLease.shared.relinquish(token)
    }

    private static func makeRunDirectory(root: URL, requestID: UUID, reserved: String?) throws -> URL {
        let rootDescriptor = try AudioFileSystem.openDirectory(root, label: "Audio artifact directory")
        defer { Darwin.close(rootDescriptor) }
        let name = reserved ?? (requestID.uuidString.lowercased() + "-" + UUID().uuidString.lowercased())
        guard Darwin.mkdirat(rootDescriptor, name, 0o700) == 0 else {
            throw InferenceFailure.backendFailed(
                "Cannot create unique audio run directory: \(String(cString: strerror(errno)))")
        }
        let run = root.appendingPathComponent(name, isDirectory: true)
        let runDescriptor = Darwin.openat(rootDescriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runDescriptor >= 0 else {
            throw InferenceFailure.backendFailed("Cannot open the newly created audio run directory.")
        }
        defer { Darwin.close(runDescriptor) }
        for child in ["job", "tmp", "cache"] {
            guard Darwin.mkdirat(runDescriptor, child, 0o700) == 0 else {
                throw InferenceFailure.backendFailed(
                    "Cannot create owned audio \(child) directory: \(String(cString: strerror(errno)))")
            }
        }
        return run
    }

    private struct FrozenRequest: Encodable {
        struct Source: Encodable {
            let path: String
            let sha256: String
            let frameCount: Int64
            let sampleRate: Int
            let channels: Int
        }
        struct Region: Encodable { let startFrame: Int64; let endFrame: Int64 }

        let schemaVersion = 1
        let runID: String
        let operation: String
        let prompt: String
        let durationSeconds: Double
        let seed: UInt64
        let steps: Int
        let guidanceScale: Float
        let strength: Float
        let source: Source?
        let editRegion: Region?
        let loadingStrategy: AudioDiffusionLoadingStrategy?
    }

    static func encodeRequest(_ request: InferenceRequest, audio: AudioRequest) throws -> Data {
        guard let diffusion = audio.diffusion else {
            throw InferenceFailure.invalidRequest("SA3 requires diffusion parameters; note conditioning is not supported by this provider.")
        }
        let frozenSource = audio.source.map {
            FrozenRequest.Source(path: $0.url.standardizedFileURL.path, sha256: $0.sha256,
                                 frameCount: $0.frameCount, sampleRate: $0.sampleRate, channels: $0.channels)
        }
        let frozenRegion = audio.editRegion.map {
            FrozenRequest.Region(startFrame: $0.startFrame, endFrame: $0.endFrame)
        }
        let frozen = FrozenRequest(
            runID: request.id.uuidString.lowercased(), operation: audio.operation.rawValue,
            prompt: audio.prompt, durationSeconds: audio.durationSeconds, seed: audio.seed,
            steps: diffusion.steps, guidanceScale: diffusion.guidanceScale, strength: diffusion.strength,
            source: frozenSource, editRegion: frozenRegion, loadingStrategy: diffusion.loadingStrategy)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(frozen)
        guard data.count <= 1_048_576 else {
            throw InferenceFailure.invalidRequest("Frozen AUDIO1 request exceeds 1 MiB.")
        }
        return data
    }
}
