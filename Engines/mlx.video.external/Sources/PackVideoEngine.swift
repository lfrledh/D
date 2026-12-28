import DMLXBackend
import DCore
import Darwin
import DInference
import DRuntime
import Foundation

/// Fixed local implementations share DRuntime and the process-wide compute lease.
/// Only this owner spawns/terminates the process group; the Python driver cannot
/// create another session. Released compute never deletes an emitted artifact.
public actor PackVideoEngine: ModelEngine {
    public nonisolated let descriptor: BackendDescriptor
    private let configuration: ExternalVideoBackendConfiguration
    private var lease: UUID?
    private var executing = false
    private var drained = true
    private var retainedModelScope: URL?
    private var retainedAccess: AudioProviderAccess?

    public init(configuration: ExternalVideoBackendConfiguration) throws {
        guard configuration.timeoutSeconds.isFinite, configuration.timeoutSeconds > 0,
              configuration.cancellationGraceSeconds.isFinite, configuration.cancellationGraceSeconds > 0 else {
            throw InferenceFailure.invalidRequest("External video deadlines must be positive and finite.")
        }
        self.configuration = configuration
        descriptor = .init(id: configuration.profile.backendID, version: Self.registeredEngine.version,
                           capabilities: Self.registeredEngine.capabilities)
    }

    func validateModel(at directory: URL, spec: EngineDeclaration) throws -> ModelReference {
        _ = try configuration.inspectPack(at: directory, declaration: spec)
        return ModelReference(directory: directory, revision: configuration.profile.modelIdentity)
    }

    private func check(_ model: ModelReference, _ spec: EngineDeclaration) throws {
        let profile = configuration.profile
        var expected: [String: TextJSONValue] = ["profile": .string(profile.rawValue), "strategyVersion": .int(Int64(streamingStrategyVersion))]
        if let revision = profile.textEncoderRevision {
            expected["textEncoderRevision"] = .string(revision)
            expected["textEncoderRepository"] = .string(profile == .ltx23Q8GemmaQ4
                ? "mlx-community/gemma-3-12b-it-4bit" : "mlx-community/gemma-3-12b-it-bf16")
        }
        guard spec.offered, spec.engine.id == Self.id, spec.executionNamespace == profile.rawValue,
              spec.revision == profile.modelRevision, spec.executionRevision == model.revision,
              spec.engine.config == expected else {
            throw InferenceFailure.inputIntegrityChanged("Changed video installation binding")
        }
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try check(model, declaration)
        return try snapshot(model, declaration)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("This engine reads completed video packages in place")
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        try check(job.model, declaration)
        let video = try Self.video(job.invocation, profile: configuration.profile, stream: job.invocation.method == .streaming)
        return [
            .init(method: nil, version: 1, resources: try estimate(video, stream: false, declaration: declaration)),
            .init(method: .streaming, version: streamingStrategyVersion,
                  resources: try estimate(video, stream: true, declaration: declaration))
        ]
    }

    private func estimate(_ video: VideoRequest, stream: Bool, declaration: EngineDeclaration) throws -> ResourceEstimate {
        // Stage-based planning estimates, not a physical-RAM prohibition. Users
        // can explicitly raise the runtime budget; actual peaks are run evidence.
        let floor: UInt64 = stream ? (configuration.profile == .h3BF16Full ? 10 : 8) << 30
            : (configuration.profile == .h3BF16Full ? 72 : (configuration.profile == .ltx23Q8GemmaQ4 ? 28 : 52)) << 30
        guard declaration.memory[stream ? "streamingFloor" : "residentFloor"] == floor,
              declaration.memory["bytesPerPixel"] == 96 else { throw InferenceFailure.invalidResourceEstimate }
        let units = UInt64(video.width) * UInt64(video.height) * UInt64(video.frameCount)
        let (workspace, overflow) = units.multipliedReportingOverflow(by: 96)
        let (total, overflow2) = floor.addingReportingOverflow(workspace)
        guard !overflow, !overflow2 else { throw InferenceFailure.invalidRequest("Video estimate overflows.") }
        // Resident requests retain the original whole-tower bound. Streaming
        // now evaluates all 49 Gemma3 states before releasing its weights, then
        // loads the connector. These stages do not overlap. The largest BF16
        // embedding is 2,013,757,440 bytes; the connector tensors total
        // 6,344,455,168 bytes. Keep all 49 * 1024 * 3840 BF16 states and a
        // conservative 2 GiB connector activation/read allowance. Nov25 real
        // 1024-token BF16 stage: MLX peak 8,075,320,348 bytes (not App/RSS).
        let textStage: UInt64
        switch configuration.profile {
        case .ltx23BF16Full, .ltx23Q8GemmaQ4:
            if stream {
                let states: UInt64 = 49 * 1024 * 3840 * 2
                let encoder: UInt64 = 2_013_757_440 + states + 1_073_741_824
                let connector: UInt64 = 6_344_455_168 + states + 2 * 1_073_741_824
                textStage = max(encoder, connector)
            } else {
                textStage = (configuration.profile == .ltx23BF16Full ? 26_388_550_536 : 8_028_675_248)
                    + 2 * 1_073_741_824
            }
        default: textStage = 0
        }
        return ResourceEstimate(peakBytes: max(total, textStage), confidence: .estimated)
    }

    private func validatePack(_ model: ModelReference, _ spec: EngineDeclaration) throws -> Data {
        let manifest = try configuration.inspectPack(at: model.directory, declaration: spec)
        try AudioFileSystem.validateDirectory(configuration.artifactDirectory, label: "external video outputs")
        for file in [configuration.pythonExecutable] + [configuration.h3Executable].compactMap({ $0 }) {
            guard FileManager.default.isExecutableFile(atPath: file.path) else {
                throw InferenceFailure.invalidRequest("Prepared video executable is unavailable: \(file.lastPathComponent)")
            }
        }
        _ = try AudioFileSystem.readRegularFile(configuration.providerScript, label: "external video provider", maximumBytes: 1_048_576)
        if configuration.profile == .h3BF16Full, configuration.h3Executable == nil || configuration.h3Shader == nil {
            throw InferenceFailure.invalidRequest("H3 engine deployment is incomplete.")
        }
        return manifest
    }

    /// Only called during request admission, never from a view or per-node refresh.
    /// The existing fixed provider still hashes its exact code-owned inventory before loading.
    private func snapshot(_ model: ModelReference, _ spec: EngineDeclaration) throws -> EngineInspection {
        let manifest = try validatePack(model, spec)
        var retained = UInt64(manifest.count)
        var names = [ExternalVideoModelManifest.filename]
        for component in ["model"] + (configuration.profile.textEncoderRevision == nil ? [] : ["text_encoder"]) {
            let root = model.directory.appendingPathComponent(component)
            let rootIdentity = try AudioFileSystem.directoryIdentity(root, label: "Video model component")
            let startCount = names.count
            var enumerationFailure: Error?
            guard let enumerator = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                options: [], errorHandler: { _, error in enumerationFailure = error; return false }) else {
                throw InferenceFailure.invalidRequest("Cannot enumerate the selected video model pack.")
            }
            for case let file as URL in enumerator {
                try Task.checkCancellation()
                let relative = String(file.path.dropFirst(model.directory.path.count + 1))
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, relative.split(separator: "/").count <= 12,
                      names.count < 4096 else { throw InferenceFailure.invalidRequest("Video model inventory exceeds the bounded file policy.") }
                if values.isRegularFile == true {
                    let info = try AudioFileSystem.regularFile(model.directory.appendingPathComponent(relative),
                                                              label: "Video component", maximumBytes: nil)
                    let (next, overflow) = retained.addingReportingOverflow(UInt64(info.size))
                    guard !overflow, names.count < 4096 else { throw InferenceFailure.invalidResourceEstimate }
                    retained = next
                    names.append(relative)
                }
                else if values.isDirectory != true { throw InferenceFailure.invalidRequest("Unsupported file in video model pack.") }
            }
            if let enumerationFailure { throw enumerationFailure }
            guard names.count > startCount,
                  try AudioFileSystem.directoryIdentity(root, label: "Video model component recheck") == rootIdentity else {
                throw InferenceFailure.inputIntegrityChanged("Video model component is empty or changed while planning.")
            }
        }
        let seal = try ModelExecutionSeal.capture(model, backend: descriptor, names: names)
        return .init(seal: seal.token, retainedBytes: retained, requiredFreeBytes: 0, needsCopy: false)
    }

    private var streamingStrategyVersion: Int {
        switch configuration.profile {
        case .ltx23BF16Full, .ltx23Q8GemmaQ4: 2
        default: 1
        }
    }
    public func run(_ job: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard let chosen = try estimate(job, declaration: declaration).first(where: { $0.method == job.invocation.method }),
              chosen.resources.peakBytes <= job.memoryBudgetBytes else { throw InferenceFailure.invalidResourceEstimate }
        guard !executing, lease == nil, drained else { throw InferenceFailure.backendFailed("Previous video execution has not been released.") }
        executing = true
        defer { executing = false }
        do {
            let result = try await executeOwned(job, spec: declaration, emit: emit)
            try finishAccessAfterDrain()
            return result
        } catch {
            let primary = error
            do { try finishAccessAfterDrain() }
            catch {
                let context = "\(primary.localizedDescription); access cleanup: \(error.localizedDescription)"
                if case InferenceFailure.inputIntegrityChanged = primary {
                    throw InferenceFailure.inputIntegrityChanged(context)
                }
                throw InferenceFailure.backendFailed(context)
            }
            throw primary
        }
    }

    private func finishAccessAfterDrain() throws {
        guard drained, let access = retainedAccess else { return }
        // Clear the handle before the one-shot cleanup. A partially removed
        // bootstrap is retained as evidence; it is not a running GPU process.
        retainedAccess = nil
        try access.finish()
    }

    private func confirm(_ job: EngineJob, _ spec: EngineDeclaration) throws {
        do {
            guard try snapshot(job.model, spec).seal == job.seal else {
                throw InferenceFailure.inputIntegrityChanged("Approved video weights changed")
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw InferenceFailure.inputIntegrityChanged(error.localizedDescription) }
    }

    private struct RunParameters: Encodable {
        let request, pack: String
        let engineTimeout: Double
        let h3Engine, h3Shader, accessManifest, accessRunID: String?
        let requestDigest: String
    }

    private func executeOwned(_ request: EngineJob, spec: EngineDeclaration,
                              emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try Task.checkCancellation()
        let video = try Self.video(request.invocation, profile: configuration.profile, stream: request.invocation.method == .streaming)
        let manifest = try validatePack(request.model, spec)
        let manifestURL = request.model.directory.appendingPathComponent(ExternalVideoModelManifest.filename)
        let (frozenManifest, manifestIdentity) = try AudioFileSystem.readRegularFile(manifestURL, label: "video manifest snapshot", maximumBytes: 16_384)
        guard frozenManifest == manifest else { throw InferenceFailure.inputIntegrityChanged("Video pack changed during admission.") }
        try confirm(request, spec)
        let token = UUID(); try await MLXExecutionLease.shared.acquire(token); lease = token
        try await emit(.videoPhase(.loading))
        try Task.checkCancellation()
        try confirm(request, spec)
        if request.model.directory.startAccessingSecurityScopedResource() { retainedModelScope = request.model.directory }
        let scopedFrames = [video.firstFrame, video.lastFrame].compactMap { $0?.url }
            .filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in scopedFrames { url.stopAccessingSecurityScopedResource() } }
        let run = try makeRunDirectory(request.id, reserved: request.invocation.reservedTaskName(under: configuration.artifactDirectory, owner: request.id))
        // Keep the directory itself pinned. Only these two transient files belong
        // to the provider. Never reap them before the whole process group drains.
        let directory = try AudioFileSystem.openDirectory(run, label: "video run")
        defer {
            if drained {
                for name in ["frames.rgb", "audio.pcm"] {
                    var info = stat()
                    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                       info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
                        unlinkat(directory, name, 0)
                    }
                }
            }
            Darwin.close(directory)
        }
        let h3 = configuration.profile == .h3BF16Full
        let firstFrame = try video.firstFrame.map { try Self.freezeFrame($0, role: "first", in: run, video: video, h3: h3) }
        let lastFrame = try video.lastFrame.map { try Self.freezeFrame($0, role: "last", in: run, video: video, h3: h3) }
        let input = run.appendingPathComponent("request.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let wire = try ExternalVideoWireRequest(id: request.id, profile: configuration.profile, video: video,
                                              manifestSHA256: DChecksum.sha256(manifest),
                                              firstFrame: firstFrame?.wire, lastFrame: lastFrame?.wire)
        let bytes = try encoder.encode(wire)
        guard bytes.count <= 1_048_576 else { throw InferenceFailure.invalidRequest("Video request exceeds 1 MiB.") }
        try AudioFileSystem.writeExclusive(bytes, to: input)
        let (_, inputIdentity) = try AudioFileSystem.readRegularFile(input, label: "frozen video input", maximumBytes: 1_048_576)
        if let root = configuration.accessBootstrapRoot {
            retainedAccess = try AudioProviderAccess.prepare(root: root, runID: request.id, directories: [request.model.directory, run])
        }
        let command = RunParameters(request: input.path, pack: request.model.directory.path,
            engineTimeout: configuration.timeoutSeconds, h3Engine: configuration.h3Executable?.path,
            h3Shader: configuration.h3Shader?.path, accessManifest: retainedAccess?.manifest.path,
            accessRunID: retainedAccess == nil ? nil : request.id.uuidString.lowercased(),
            requestDigest: DChecksum.sha256(bytes))
        let environment = ["PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1",
            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HOME": run.appendingPathComponent("cache/hf").path,
            "XDG_CACHE_HOME": run.appendingPathComponent("cache").path, "TMPDIR": run.appendingPathComponent("tmp").path,
            "LTX2_GEMMA_MAX_LENGTH": "1024"]
        let transport = try SubprocessModelEngine(interpreter: configuration.pythonExecutable,
            host: SubprocessModelEngine.signedHost(), implementation: configuration.providerScript,
            workspace: retainedAccess?.directory ?? run, environment: environment, timeout: configuration.timeoutSeconds,
            grace: configuration.cancellationGraceSeconds)
        var failure: (any Error)?
        do {
            let receipt: String = try await transport.call("run", spec, command) { event in
                switch event {
                case let .progress(_, total) where total == video.steps:
                    try await emit(event)
                case .videoPhase(.decoding):
                    try await emit(event)
                default:
                    throw InferenceFailure.backendFailed("Invalid video progress event")
                }
            }
            guard receipt == command.requestDigest else {
                throw InferenceFailure.inputIntegrityChanged("Unexpected video request digest")
            }
        } catch {
            if case InferenceFailure.resourceCleanupUnconfirmed = error { drained = false; throw error }
            failure = error
        }
        // A bounded detached read deliberately does not inherit user cancellation:
        // protection failures must remain observable on every drained terminal path.
        try await Task.detached {
            do {
                let (nowManifest, nowManifestIdentity) = try AudioFileSystem.readRegularFile(manifestURL, label: "video manifest recheck", maximumBytes: 16_384)
                let (nowInput, nowInputIdentity) = try AudioFileSystem.readRegularFile(input, label: "video input recheck", maximumBytes: 1_048_576)
                guard nowManifest == manifest, nowManifestIdentity == manifestIdentity,
                      nowInput == bytes, nowInputIdentity == inputIdentity else {
                    throw InferenceFailure.inputIntegrityChanged("Video request or model manifest changed during execution.")
                }
                try firstFrame?.recheck()
                try lastFrame?.recheck()
            } catch {
                throw InferenceFailure.inputIntegrityChanged("Video frozen input verification failed: \(error.localizedDescription)")
            }
        }.value
        try await Task.detached { try await self.confirm(request, spec) }.value
        if let failure { throw failure }
        try finishAccessAfterDrain()
        try Task.checkCancellation()
        let (resultData, _) = try AudioFileSystem.readRegularFile(run.appendingPathComponent("result.json"), label: "video terminal result", maximumBytes: 2_097_152)
        var parser = AudioJSONParser(data: resultData, maximumDepth: 24)
        let result = try parser.parse().objectAny(context: "video result")
        guard result["schema"] == .string("d.external-video.app-result.v2"),
              result["run_id"] == .string(request.id.uuidString.lowercased()),
              result["request_sha256"] == .string(DChecksum.sha256(bytes)),
              result["manifest_sha256"] == .string(DChecksum.sha256(manifest)),
              result["profile"] == .string(configuration.profile.rawValue),
              result["published"] == .bool(false), result["error"] == nil,
              result["video_file"] == .string("frames.rgb"),
              result["audio_file"] == .string("audio.pcm") else {
            throw InferenceFailure.backendFailed("Video terminal result does not match the frozen request.")
        }
        if firstFrame != nil || lastFrame != nil {
            let expectedFirst: AudioJSONValue? = firstFrame.map { .string($0.reference.contentSHA256) }
            let expectedLast: AudioJSONValue? = lastFrame.map { .string($0.reference.contentSHA256) }
            guard case .object(let conditions)? = result["frame_conditions"],
                  conditions["first_frame_sha256"] == expectedFirst,
                  conditions["last_frame_sha256"] == expectedLast,
                  conditions["first_prepared_frame_sha256"] == firstFrame.map({ .string($0.preparedDigest) }),
                  conditions["last_prepared_frame_sha256"] == lastFrame.map({ .string($0.preparedDigest) }) else {
                throw InferenceFailure.backendFailed("Video result omitted frozen frame provenance.")
            }
        }
        let sampleRate = h3 ? 32_000 : 48_000
        guard case .string(let videoDigest)? = result["video_sha256"],
              case .string(let audioDigest)? = result["audio_sha256"],
              try result["audio_sample_rate"]?.requiredInteger(context: "PCM rate") == Int64(sampleRate),
              let samples = try result["audio_samples"]?.requiredInteger(context: "PCM length"),
              samples > 0, let count = Int(exactly: samples) else {
            throw InferenceFailure.backendFailed("Video engine omitted the required RGB or PCM metadata.")
        }
        let rgb = VideoFrameSequence(rawURL: run.appendingPathComponent("frames.rgb"),
            width: video.width, height: video.height, frameCount: video.frameCount,
            fpsNumerator: video.frameRate.numerator, fpsDenominator: video.frameRate.denominator, sha256: videoDigest)
        let audio = VideoAudioSequence(rawURL: run.appendingPathComponent("audio.pcm"),
            sampleRate: sampleRate, sampleCount: count, sha256: audioDigest)
        let counts = try rgb.validatedByteCounts()
        let output = run.appendingPathComponent("output.mp4")
        let limits = VideoMediaLimits(maximumFrameBytes: UInt64(counts.frame),
            maximumOutputBytes: min(512 * 1_048_576, UInt64(counts.total) + 16 * 1_048_576),
            timeoutSeconds: min(configuration.timeoutSeconds, 180))
        try await emit(.videoPhase(.writing))
        try Task.checkCancellation()
        let inspection = try await VideoArtifactWriter.encode(rgb, to: output, limits: limits, audio: audio)
        try Task.checkCancellation()
        try firstFrame?.recheck()
        try lastFrame?.recheck()
        try confirm(request, spec)
        try AudioFileSystem.writeExclusive(try encoder.encode(inspection), to: run.appendingPathComponent("inspection.json"))
        let artifact = ArtifactReference(url: output, mediaType: "video/mp4")
        try await emit(.artifact(artifact))
        var metadata = ["profile": configuration.profile.rawValue,
            "modelRevision": configuration.profile.modelRevision, "modelIdentity": configuration.profile.modelIdentity,
            "mediaVerified": "true", "sha256": inspection.sha256,
            "mediaRecordPath": run.appendingPathComponent("inspection.json").path,
            "streamWeights": String(wire.request.stream_weights), "recordPath": run.appendingPathComponent("result.json").path,
            "audio": configuration.profile == .h3BF16Full ? "AAC 32000 stereo" : "AAC 48000 stereo"]
        if let firstFrame {
            metadata["firstFrameSHA256"] = firstFrame.reference.contentSHA256
            metadata["firstFrameSourceURL"] = firstFrame.reference.url.absoluteString
        }
        if let lastFrame {
            metadata["lastFrameSHA256"] = lastFrame.reference.contentSHA256
            metadata["lastFrameSourceURL"] = lastFrame.reference.url.absoluteString
        }
        return .init(artifacts: [artifact], metadata: metadata)
    }

    public func release() async {
        guard !executing, drained, let token = lease else { return }
        retainedModelScope?.stopAccessingSecurityScopedResource(); retainedModelScope = nil
        lease = nil; await MLXExecutionLease.shared.relinquish(token)
    }

    private struct FrozenFrame: Sendable {
        let reference: VideoFrameReference
        let sourceIdentity: AudioFileSystem.Identity
        let frozenURL: URL
        let frozenIdentity: AudioFileSystem.Identity
        let preparedURL: URL
        let preparedIdentity: AudioFileSystem.Identity
        let preparedDigest: String
        var wire: ExternalVideoWireRequest.FrameCondition {
            .init(file: frozenURL.lastPathComponent, width: reference.width, height: reference.height,
                  byte_count: reference.byteCount, content_sha256: reference.contentSHA256,
                  prepared_sha256: preparedDigest)
        }
        func recheck() throws {
            do {
                let (source, sourceNow) = try AudioFileSystem.readRegularFile(reference.url,
                    label: "video source frame", maximumBytes: 64 * 1_048_576)
                let (frozen, frozenNow) = try AudioFileSystem.readRegularFile(frozenURL,
                    label: "video frozen frame", maximumBytes: 64 * 1_048_576)
                let namedSource = try AudioFileSystem.regularFile(reference.url,
                    label: "video source frame", maximumBytes: nil)
                let namedFrozen = try AudioFileSystem.regularFile(frozenURL,
                    label: "video frozen frame", maximumBytes: nil)
                let (prepared, preparedNow) = try AudioFileSystem.readRegularFile(preparedURL,
                    label: "prepared video frame", maximumBytes: 64 * 1_048_576)
                guard preparedNow == preparedIdentity, DChecksum.sha256(prepared) == preparedDigest,
                      sourceNow == sourceIdentity, frozenNow == frozenIdentity,
                      namedSource == sourceIdentity, namedFrozen == frozenIdentity,
                      source == frozen, UInt64(source.count) == reference.byteCount,
                      DChecksum.sha256(source) == reference.contentSHA256 else {
                    throw InferenceFailure.inputIntegrityChanged("Video frame condition changed during execution.")
                }
            } catch {
                throw InferenceFailure.inputIntegrityChanged("Video frame condition verification failed: \(error.localizedDescription)")
            }
        }
    }
    private static func freezeFrame(_ reference: VideoFrameReference, role: String, in run: URL,
                                    video: VideoRequest, h3: Bool) throws -> FrozenFrame {
        try reference.validate()
        guard !AudioFileSystem.overlaps(run, reference.url) else {
            throw InferenceFailure.invalidRequest("Video frame source overlaps its private output.")
        }
        let (data, identity) = try AudioFileSystem.readRegularFile(reference.url,
            label: "video \(role) frame", maximumBytes: 64 * 1_048_576)
        let namedSource = try AudioFileSystem.regularFile(reference.url,
            label: "video \(role) frame", maximumBytes: nil)
        guard namedSource == identity,
              UInt64(data.count) == reference.byteCount, DChecksum.sha256(data) == reference.contentSHA256 else {
            throw InferenceFailure.inputIntegrityChanged("Video \(role) frame differs from its frozen reference.")
        }
        try ImagePNG.validate(data, width: reference.width, height: reference.height)
        let frozenURL = run.appendingPathComponent("\(role)-frame.png")
        try AudioFileSystem.writeExclusive(data, to: frozenURL)
        let (saved, savedIdentity) = try AudioFileSystem.readRegularFile(frozenURL,
            label: "frozen video \(role) frame", maximumBytes: 64 * 1_048_576)
        guard saved == data, savedIdentity != identity else {
            throw InferenceFailure.inputIntegrityChanged("Frozen video frame copy is not independent.")
        }
        try Task.checkCancellation()
        let prepared = try VideoConditioning.prepare(data, h3: h3, cover: role == "last",
            width: video.width, height: video.height)
        let target = run.appendingPathComponent(role + (h3 ? "-prepared.rgb" : "-prepared.png"))
        try AudioFileSystem.writeExclusive(prepared, to: target)
        let (readback, preparedIdentity) = try AudioFileSystem.readRegularFile(target,
            label: "prepared video frame", maximumBytes: 64 * 1_048_576)
        guard prepared == readback else {
            throw InferenceFailure.inputIntegrityChanged("Prepared video frame changed before launch.")
        }
        return .init(reference: reference, sourceIdentity: identity, frozenURL: frozenURL, frozenIdentity: savedIdentity,
                     preparedURL: target, preparedIdentity: preparedIdentity, preparedDigest: DChecksum.sha256(prepared))
    }
    private func makeRunDirectory(_ id: UUID, reserved: String?) throws -> URL {
        let root = try AudioFileSystem.openDirectory(configuration.artifactDirectory, label: "video artifact root")
        defer { Darwin.close(root) }
        let name = reserved ?? (id.uuidString.lowercased() + "-" + UUID().uuidString.lowercased())
        guard mkdirat(root, name, 0o700) == 0 else { throw InferenceFailure.backendFailed("Cannot create private video output directory.") }
        let child = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw InferenceFailure.backendFailed("Cannot open private video output directory.") }
        defer { Darwin.close(child) }
        for item in ["cache", "tmp"] { guard mkdirat(child, item, 0o700) == 0 else { throw InferenceFailure.backendFailed("Cannot create video scratch directory.") } }
        return configuration.artifactDirectory.appendingPathComponent(name, isDirectory: true)
    }
}

struct ExternalVideoWireRequest: Encodable {
    let schema_version = 1
    let run_id: String
    let manifest_sha256: String
    let request: Parameters
    struct FrameCondition: Encodable {
        let file: String
        let width: Int
        let height: Int
        let byte_count: UInt64
        let content_sha256: String
        let prepared_sha256: String
    }
    struct Parameters: Encodable {
        let schema_version = 1
        let profile: String, prompt: String, negative_prompt: String
        let width: Int, height: Int, frames: Int, steps: Int
        let fps: Double
        let seed: UInt64
        let stream_weights: Bool
        let cfg_scale: Float, stg_scale: Float
        let first_frame: FrameCondition?
        let last_frame: FrameCondition?
    }
    init(id: UUID, profile: ExternalVideoExecutionProfile, video: VideoRequest, manifestSHA256: String,
         firstFrame: FrameCondition? = nil, lastFrame: FrameCondition? = nil) throws {
        try profile.validate(video)
        run_id = id.uuidString.lowercased(); manifest_sha256 = manifestSHA256
        let stream: Bool, stg: Float
        switch video.adapterOptions {
        case .h3(let value)?: stream = value; stg = 0
        case .ltx(let value, let guidance)?: stream = value; stg = guidance
        case nil, .wan: throw InferenceFailure.invalidRequest("Missing video adapter options.")
        }
        request = .init(profile: profile.rawValue, prompt: video.prompt, negative_prompt: video.negativePrompt,
            width: video.width, height: video.height, frames: video.frameCount, steps: video.steps,
            fps: Double(video.frameRate.numerator) / Double(video.frameRate.denominator), seed: video.seed,
            stream_weights: stream, cfg_scale: video.guidanceScale, stg_scale: stg,
            first_frame: firstFrame, last_frame: lastFrame)
    }
}
