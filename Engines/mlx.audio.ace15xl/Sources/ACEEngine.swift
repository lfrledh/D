import DMLXBackend
import Darwin
import DInference
import DRuntime
import Foundation

/// One ACE request per process. The existing process bridge drains stdout, stderr and
/// the child process before control returns; the MLX process lease remains held to release().
public actor ACEEngine: ModelEngine {
    static let descriptor = BackendDescriptor(
        id: "mlx.audio.ace15xl", version: "1", capabilities: [.audioGeneration])
    public nonisolated let executionCapability = AudioExecutionCapability(
        profile: .init(identifier: ACERequest.fixedProfile),
        contract: .init(operationID: "audio.ace15.xl-sft",
                        inputRoles: [.prompt, .referenceAudio, .audio], outputRole: .audio,
                        controlFidelity: .approximate),
        maximumDurationSeconds: 600, sampleRate: 48_000, channelCount: 2,
        operations: [.generate, .variation, .inpaint], noteControlFidelity: .unsupported,
        maximumSeed: UInt64(UInt32.max))

    let configuration: ACEBackendConfiguration
    private var lease: UUID?
    private var executing = false
    private var releasing = false
    private var cleanupUnconfirmed = false

    let converter: ACEConversion

    public init(configuration: ACEBackendConfiguration) throws {
        try self.init(configuration: configuration, converter: ACEConversion(configuration: .init(
            pythonExecutable: configuration.pythonExecutable,
            providerScript: configuration.providerScript.deletingLastPathComponent().appendingPathComponent("d_ace_prepare.py"),
            modelManifest: configuration.modelManifest, vendorDirectory: configuration.vendorDirectory,
            accessBootstrapRoot: configuration.accessBootstrapRoot)))
    }

    init(configuration: ACEBackendConfiguration, converter: ACEConversion) throws {
        self.converter = converter
        guard configuration.timeoutSeconds.isFinite, configuration.timeoutSeconds > 0,
              configuration.ssdTimeoutSeconds.isFinite, configuration.ssdTimeoutSeconds > 0,
              configuration.cancellationGraceSeconds.isFinite,
              configuration.cancellationGraceSeconds > 0 else {
            throw InferenceFailure.invalidRequest("ACE timeout and cancellation grace must be positive.")
        }
        self.configuration = configuration
    }

    public func validateModel(at model: URL) async throws -> ModelReference {
        let reference = ModelReference(directory: model, revision: ACEModelInventory.modelRevision)
        let sample = AudioRequest(operation: .generate, prompt: "inventory check",
                                  durationSeconds: 5.2, seed: 0, ace: ACERequest())
        _ = try ACEModelInventory.inspect(InferenceRequest(model: reference, input: .audio(sample)),
                                          configuration: configuration)
        return reference
    }

    public func run(_ task: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let request = InferenceRequest(id: task.id, model: task.model,
                                       input: .audio(try Self.audio(task.invocation)),
                                       memoryBudgetBytes: task.memoryBudgetBytes)
        guard !executing, !releasing, lease == nil else {
            throw InferenceFailure.backendFailed("ACE requires release of the preceding run.")
        }
        executing = true
        defer { executing = false }
        try Task.checkCancellation()
        try configuration.confirmDeployment?()
        let inventory = try ACEModelInventory.inspect(request, configuration: configuration)
        guard inventory.estimatedPeakBytes <= task.memoryBudgetBytes else {
            throw InferenceFailure.invalidResourceEstimate
        }
        try Self.verifyBinding(task, inventory: inventory)
        guard case .audio(let audio) = request.input, let ace = audio.ace else {
            throw InferenceFailure.invalidRequest("ACE typed request is absent.")
        }
        try executionCapability.validateDuration(audio.durationSeconds)
        try inventory.confirmUnchanged()
        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token)
        lease = token
        try Self.verifyBinding(task, inventory: inventory)
        let run = try Self.makeRunDirectory(root: configuration.artifactDirectory, requestID: request.id,
            reserved: task.invocation.reservedTaskName(under: configuration.artifactDirectory, owner: task.id))
        let job = run.appendingPathComponent("job", isDirectory: true)
        let jobIdentity = try EngineReportCommit.captureJobIdentity(job)
        let source = audio.source
        let reference = ace.referenceAudio
        let originals = [source, reference].compactMap { $0 }
        // Admission failures retain invalidRequest; a later changed original is audited
        // after the owned provider stops, even when the caller has cancelled.
        try Self.verify(originals)
        var providerStarted = false
        do {
            let frozenSource = try Self.freeze(source, role: "source", into: run)
            let frozenReference = try Self.freeze(reference, role: "reference", into: run)
            let frozenACE = ACERequest(executionProfile: ace.executionProfile, vocal: ace.vocal,
                bpm: ace.bpm, keyScale: ace.keyScale, timeSignature: ace.timeSignature,
                steps: ace.steps, guidanceScale: ace.guidanceScale,
                referenceAudio: frozenReference, editOptions: ace.editOptions, loadingStrategy: ace.loadingStrategy)
            let frozen = FrozenRequest(runID: request.id.uuidString.lowercased(),
                operation: audio.operation, prompt: audio.prompt,
                durationSeconds: audio.durationSeconds, seed: audio.seed,
                parameters: .aceStep15(frozenACE), source: frozenSource,
                editRegion: audio.editRegion,
                requestedSource: source?.url.absoluteString,
                requestedReference: reference?.url.absoluteString)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let requestData = try encoder.encode(frozen)
            guard requestData.count <= 3 * 1024 * 1024 else {
                throw InferenceFailure.invalidRequest("ACE frozen request exceeds 3 MiB.")
            }
            let expectation = try ACEMetadataExpectation(requestData: requestData, audio: audio)
            let requestURL = run.appendingPathComponent("request.json")
            let cache = run.appendingPathComponent("cache", isDirectory: true)
            let temporary = run.appendingPathComponent("tmp", isDirectory: true)
            let environment = [
                "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
                "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1",
                "PYTHONPYCACHEPREFIX": cache.appendingPathComponent("pycache").path,
                "TMPDIR": temporary.path, "XDG_CACHE_HOME": cache.path,
                "HF_HOME": cache.appendingPathComponent("hf").path,
                "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1",
                "HF_DATASETS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false",
            ]
            var paths = ["runID": request.id.uuidString.lowercased(),
                         "requestJSON": String(decoding: requestData, as: UTF8.self),
                         "request": requestURL.path, "job_directory": job.path,
                         "model_directory": inventory.root.path,
                         "manifest": configuration.modelManifest.path,
                         "vendor_directory": configuration.vendorDirectory.path]
            var accessDirectories = [inventory.root, configuration.vendorDirectory, run]
            if ace.loadingStrategy == .ssdLayered {
                let prepared = inventory.root.appendingPathComponent("D-ACE-F32-v1", isDirectory: true)
                try AudioFileSystem.validateDirectory(prepared, label: "Prepared ACE model files")
                paths["prepared_directory"] = prepared.path
                accessDirectories.append(prepared)
            }
            let access: AudioProviderAccess?
            if let bootstrap = configuration.accessBootstrapRoot {
                access = try AudioProviderAccess.prepare(root: bootstrap, runID: request.id,
                    directories: accessDirectories)
                paths["access_manifest"] = access!.manifest.path
                paths["access_run_id"] = request.id.uuidString.lowercased()
            } else { access = nil }
            let terminal: AudioProviderResult
            do {
                try configuration.confirmDeployment?()
                let process = try SubprocessModelEngine(interpreter: configuration.pythonExecutable,
                    host: SubprocessModelEngine.signedHost(), implementation: configuration.providerScript,
                    workspace: access?.directory ?? run, environment: environment,
                    timeout: ace.loadingStrategy == .ssdLayered ? configuration.ssdTimeoutSeconds : configuration.timeoutSeconds,
                    grace: configuration.cancellationGraceSeconds)
                providerStarted = true
                let data: String = try await process.call("run", declaration, paths, record: requestURL, emit)
                terminal = try AudioProviderProtocol.parseResultSnapshot(Data(data.utf8), runID: request.id)
            } catch {
                let stoppedError = error
                if case InferenceFailure.resourceCleanupUnconfirmed = stoppedError {
                    throw stoppedError
                }
                do { try Self.finishStopped(access: access, confirmation: configuration.confirmDeployment) }
                catch {
                    if case InferenceFailure.inputIntegrityChanged(let reason) = stoppedError {
                        throw InferenceFailure.inputIntegrityChanged(
                            reason + "; stopped provider check also failed: " + error.localizedDescription)
                    }
                    throw error
                }
                throw stoppedError
            }
            try Self.finishStopped(access: access, confirmation: configuration.confirmDeployment)
            try await Self.verifyStopped(originals, task: task, inventory: inventory)
            let recordURL = EngineReportCommit.observedURL(job: job, accessConfigured: access != nil)
            let (recordData, recordIdentity) = try AudioFileSystem.readRegularFile(
                recordURL, label: "ACE pending result", maximumBytes: 2 * 1024 * 1024)
            let record = try AudioProviderProtocol.parseResultSnapshot(recordData, runID: request.id)
            guard record == terminal else {
                throw InferenceFailure.backendFailed("ACE terminal differs from pending result record.")
            }
            try ACEProviderValidation.validate(terminal, expected: expectation, inventory: inventory)
            let requestedFrames = expectation.requestedFrames
            let maximum = max(requestedFrames, 245_760) + 96_000
            guard terminal.artifact.frameCount > 0, terminal.artifact.frameCount <= maximum else {
                throw InferenceFailure.backendFailed("ACE output length exceeds the bounded official decode envelope.")
            }
            let output = job.appendingPathComponent("output.wav")
            let artifact = try AudioWAV.validateOutput(output, claim: terminal.artifact,
                expectedFrames: terminal.artifact.frameCount, expectedSampleRate: 48_000)
            try Task.checkCancellation()
            let publishedRecord: URL
            if access != nil {
                publishedRecord = try EngineReportCommit.promotePending(in: job,
                    expectedJobIdentity: jobIdentity, expectedData: recordData,
                    expectedIdentity: recordIdentity)
            } else { publishedRecord = recordURL }
            try await emit(.artifact(artifact))
            return InferenceResult(artifacts: [artifact], metadata: [
                "profile": ACEModelInventory.profile,
                "modelRevision": ACEModelInventory.modelRevision,
                "precision": "XL=float32,MLX=float32,output=float32",
                "loadingStrategy": ace.loadingStrategy.rawValue,
                "requestedFrames": String(requestedFrames),
                "effectiveFrames": String(try Self.effectiveFrames(terminal)),
                "deliveredFrames": String(terminal.artifact.frameCount),
                "tailPaddingFrames": String(max(0, terminal.artifact.frameCount - requestedFrames)),
                "shortfallFrames": String(max(0, requestedFrames - terminal.artifact.frameCount)),
                "requestedSource": source?.url.path ?? "",
                "sourceSHA256": source?.sha256 ?? "",
                "referenceSHA256": reference?.sha256 ?? "",
                "recordPath": publishedRecord.path,
            ])
        } catch {
            let stoppedError = error
            if case InferenceFailure.resourceCleanupUnconfirmed = stoppedError {
                cleanupUnconfirmed = true
                throw stoppedError
            }
            do { try await Self.verifyStopped(originals, task: task, inventory: inventory) }
            catch let verification as InferenceFailure {
                if case .invalidRequest = verification {
                    throw InferenceFailure.inputIntegrityChanged(
                        "ACE input or deployment mutation detected after provider stop: \(verification.localizedDescription)")
                }
                throw verification
            } catch {
                throw InferenceFailure.backendFailed(
                    "ACE stopped input audit failed: \(error.localizedDescription)")
            }
            if case InferenceFailure.inputIntegrityChanged = stoppedError { throw stoppedError }
            if !providerStarted, case InferenceFailure.invalidRequest = stoppedError {
                throw stoppedError
            }
            if stoppedError is CancellationError { throw CancellationError() }
            throw InferenceFailure.backendFailed("ACE execution failed; diagnostics retained at \(run.path): \(stoppedError.localizedDescription)")
        }
    }

    public func release() async {
        guard !executing, !releasing, !cleanupUnconfirmed, let token = lease else { return }
        releasing = true
        defer { releasing = false }
        lease = nil
        await MLXExecutionLease.shared.relinquish(token)
    }

    private static func verify(_ references: [AudioSourceReference]) throws {
        for reference in references { _ = try ACEInputValidation.check(reference) }
    }

    /// A detached read-only audit has its own cancellation state. It must complete after
    /// the process bridge drains, including when the caller task was cancelled.
    private static func verifyStopped(_ references: [AudioSourceReference], task: EngineJob,
                                      inventory: ACEModelInventory) async throws {
        try await Task.detached(priority: .utility) {
            try Self.verify(references)
            try Self.verifyBinding(task, inventory: inventory)
            try inventory.confirmUnchanged()
        }.value
    }

    private static func freeze(_ reference: AudioSourceReference?, role: String,
                               into run: URL) throws -> AudioSourceReference? {
        guard let reference else { return nil }
        let bytes = try ACEInputValidation.check(reference)
        let copy = run.appendingPathComponent("\(role).wav")
        try AudioFileSystem.writeExclusive(bytes, to: copy)
        let frozen = AudioSourceReference(url: copy, sha256: reference.sha256,
            frameCount: reference.frameCount, sampleRate: reference.sampleRate,
            channels: reference.channels)
        _ = try ACEInputValidation.check(frozen)
        return frozen
    }


    private static func makeRunDirectory(root: URL, requestID: UUID, reserved: String?) throws -> URL {
        let rootFD = try AudioFileSystem.openDirectory(root, label: "ACE artifact directory")
        defer { Darwin.close(rootFD) }
        let name = reserved ?? (requestID.uuidString.lowercased() + "-" + UUID().uuidString.lowercased())
        guard Darwin.mkdirat(rootFD, name, 0o700) == 0 else {
            throw InferenceFailure.backendFailed("Cannot create private ACE run directory.")
        }
        let run = root.appendingPathComponent(name, isDirectory: true)
        let fd = try AudioFileSystem.openDirectory(run, label: "ACE run directory")
        defer { Darwin.close(fd) }
        for child in ["job", "tmp", "cache"] {
            guard Darwin.mkdirat(fd, child, 0o700) == 0 else {
                throw InferenceFailure.backendFailed("Cannot create ACE \(child) directory.")
            }
        }
        return run
    }

    private static func finishStopped(access: AudioProviderAccess?,
                                      confirmation: (@Sendable () throws -> Void)?) throws {
        var failures: [String] = []
        do { try access?.finish() } catch { failures.append(error.localizedDescription) }
        do { try confirmation?() } catch { failures.append(error.localizedDescription) }
        guard failures.isEmpty else {
            throw InferenceFailure.backendFailed("ACE stopped provider check failed: " + failures.joined(separator: "; "))
        }
    }

    private static func effectiveFrames(_ result: AudioProviderResult) throws -> Int64 {
        let terminal = try result.snapshot.objectAny(context: "ACE terminal")
        let metadata = try terminal["metadata"]!.objectAny(context: "ACE metadata")
        return try metadata["effectiveFrames"]!.requiredInteger(context: "ACE effective frames")
    }

    struct FrozenRequest: Encodable {
        let schemaVersion = 1
        let runID: String
        let operation: AudioOperation
        let prompt: String
        let durationSeconds: Double
        let seed: UInt64
        let parameters: AudioSynthesisParameters
        let source: AudioSourceReference?
        let editRegion: AudioEditRegion?
        let requestedSource: String?
        let requestedReference: String?
    }
}
