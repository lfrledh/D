import DFileTensorPackInspection
import DMLXBackend
import Darwin
import DCore
import DInference
import DRuntime
import Foundation

/// Thin local-process adapter. The runtime owns admission; this actor owns the
/// shared heavy-compute lease until the child, readers and media writer drain.
public actor WanEngine: ModelEngine {
    static let descriptor = BackendDescriptor(
        id: "mlx.video.wan21", version: "2", capabilities: [.videoGeneration])
    public nonisolated let executionCapability = VideoExecutionCapability.wan21
    let converter: WanConversion
    let configuration: VideoBackendConfiguration
    private var lease: UUID?
    private var quarantined = false
    private var executing = false
    private var releasing = false

    public init(configuration: VideoBackendConfiguration) throws {
        try self.init(configuration: configuration, preparation: .init(
            pythonExecutable: configuration.pythonExecutable,
            providerScript: configuration.providerScript.deletingLastPathComponent().appendingPathComponent("d_video_prepare.py"),
            accessBootstrapRoot: configuration.accessBootstrapRoot))
    }

    init(configuration: VideoBackendConfiguration, preparation: WanModelPreparationConfiguration) throws {
        converter = try WanConversion(configuration: preparation)
        guard configuration.timeoutSeconds.isFinite, configuration.timeoutSeconds > 0,
              configuration.cancellationGraceSeconds.isFinite, configuration.cancellationGraceSeconds > 0,
              configuration.memoryLimitBytes > 0, configuration.memoryLimitBytes <= Int64.max else {
            throw InferenceFailure.invalidRequest("Video resource limits must be finite, positive and representable.")
        }
        self.configuration = configuration
    }

    /// Exact stored shared/block bytes plus bounded activation workspaces. VAE
    /// uses native FP32 convolution and materialized temporal caches; complete
    /// frame count still contributes to DiT, with no workload reduction.
    static func streamingPeak(_ video: VideoRequest, manifest: Data) throws -> UInt64 {
        guard let object = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              let rows = object["tensors"] as? [[String: Any]], rows.count == 1261 else {
            throw InferenceFailure.invalidResourceEstimate
        }
        var groups: [String: [String: UInt64]] = [:]
        for row in rows {
            guard let role = row["role"] as? String, ["text", "diffusion", "vae"].contains(role),
                  let name = row["name"] as? String, let shape = row["shape"] as? [UInt64], !shape.isEmpty,
                  let dtype = row["dtype"] as? String, ["BF16", "F32"].contains(dtype) else {
                throw InferenceFailure.invalidResourceEstimate
            }
            var bytes: UInt64 = dtype == "F32" ? 4 : 2
            for dimension in shape {
                let next = bytes.multipliedReportingOverflow(by: dimension)
                guard dimension > 0, !next.overflow else { throw InferenceFailure.invalidResourceEstimate }
                bytes = next.partialValue
            }
            let group = name.hasPrefix("blocks.") ? name.split(separator: ".").prefix(2).joined(separator: ".") : "shared"
            let next = (groups[role]?[group] ?? 0).addingReportingOverflow(bytes)
            guard !next.overflow else { throw InferenceFailure.invalidResourceEstimate }
            groups[role, default: [:]][group] = next.partialValue
        }
        func sum(_ values: UInt64...) throws -> UInt64 {
            try values.reduce(0) { value, next in
                let result = value.addingReportingOverflow(next)
                guard !result.overflow else { throw InferenceFailure.invalidResourceEstimate }
                return result.partialValue
            }
        }
        func peak(_ role: String) throws -> UInt64 {
            let entries = groups[role] ?? [:]
            return try sum(entries["shared"] ?? 0, entries.filter { $0.key != "shared" }.values.max() ?? 0)
        }
        let gib: UInt64 = 1_073_741_824
        // Original T5 attention materializes 64 full 512x512 score matrices;
        // allow its FP32 softmax, residual/FFN intermediates and allocator margin.
        let text = try sum(peak("text"), gib)
        let tokens = UInt64((video.frameCount - 1) / 4 + 1) * UInt64(video.width / 16) * UInt64(video.height / 16)
        let work = tokens.multipliedReportingOverflow(by: 1536 * 4 * 32)
        guard !work.overflow else { throw InferenceFailure.invalidResourceEstimate }
        let diffusion = try sum(peak("diffusion"), work.partialValue, gib)
        return max(text, diffusion, try VideoExecutionCapability.wan21.estimatedDecoderPeakBytes(for: video))
    }

    func validateDeployment(_ request: InferenceRequest) throws -> (VideoRequest, Data) {
        try configuration.confirmDeployment?()
        try request.validate()
        guard case .video(let video) = request.input,
              request.model.revision == VideoBackendConfiguration.revision else {
            throw InferenceFailure.invalidRequest("Video V0 requires an explicit supported video request and pinned model revision.")
        }
        try VideoBackendConfiguration.validate(video)
        for (url, label) in [(request.model.directory, "prepared video model"),
                             (request.model.directory.appendingPathComponent("tokenizer", isDirectory: true), "video tokenizer"),
                             (configuration.artifactDirectory, "video artifacts")] {
            try AudioFileSystem.validateDirectory(url, label: label)
        }
        for protected in [request.model.directory, request.model.directory.appendingPathComponent("tokenizer", isDirectory: true),
                          configuration.providerScript.deletingLastPathComponent(),
                          configuration.pythonExecutable.deletingLastPathComponent()] {
            guard !AudioFileSystem.overlaps(configuration.artifactDirectory, protected) else {
                throw InferenceFailure.invalidRequest("Video task outputs must be separate from models and runtime files.")
            }
        }
        guard FileManager.default.isExecutableFile(atPath: configuration.pythonExecutable.path) else {
            throw InferenceFailure.invalidRequest("Video Python executable is unavailable.")
        }
        _ = try AudioFileSystem.readRegularFile(configuration.providerScript, label: "video provider", maximumBytes: 1_048_576)
        let (data, _) = try AudioFileSystem.readRegularFile(
            request.model.directory.appendingPathComponent("D-VIDEO-PREPARED.json"),
            label: "prepared video manifest", maximumBytes: 4 * 1024 * 1024)
        var parser = AudioJSONParser(data: data, maximumDepth: 24)
        let object = try parser.parse().objectAny(context: "prepared video manifest")
        guard object["complete"] == .bool(true),
              object["revision"] == .string(VideoBackendConfiguration.revision) else {
            throw InferenceFailure.invalidRequest("Video model preparation is incomplete or belongs to another revision.")
        }
        for resource in WanTokenizerResource.files {
            let (bytes, _) = try AudioFileSystem.readRegularFile(request.model.directory.appendingPathComponent(resource.preparedPath),
                label: "Wan tokenizer", maximumBytes: resource.size)
            guard bytes.count == resource.size, DChecksum.sha256(bytes) == resource.sha256 else {
                throw InferenceFailure.invalidRequest("Wan tokenizer is missing or differs from the selected prepared model. Prepare this installation again.")
            }
        }
        return (video, data)
    }

    public func run(_ job: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let request = try Self.bound(job)
        guard !executing, !releasing, lease == nil else {
            throw InferenceFailure.backendFailed("Video run requires release of the previous execution.")
        }
        executing = true
        defer { executing = false }
        try Task.checkCancellation()
        let (video, manifestData) = try validateDeployment(request)
        let choices = try estimate(job, declaration: declaration)
        guard let selected = choices.first(where: { $0.method == job.invocation.method }),
              selected.resources.peakBytes <= job.memoryBudgetBytes else { throw InferenceFailure.invalidResourceEstimate }
        if try Self.prepared(job.model).seal != job.seal {
            throw InferenceFailure.inputIntegrityChanged("Approved Wan files changed before execution.")
        }
        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token)
        lease = token
        if try Self.prepared(job.model).seal != job.seal {
            throw InferenceFailure.inputIntegrityChanged("Approved Wan files changed while queued.")
        }
        let run = try Self.makeRunDirectory(root: configuration.artifactDirectory, id: request.id,
            reserved: job.invocation.reservedTaskName(under: configuration.artifactDirectory, owner: request.id))
        let output = run.appendingPathComponent("frames", isDirectory: true)
        let requestURL = run.appendingPathComponent("request.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(VideoWireRequest(id: request.id, video: video,
                                                      memoryLimitBytes: request.memoryBudgetBytes ?? configuration.memoryLimitBytes))
        guard data.count <= 1_048_576 else { throw InferenceFailure.invalidRequest("Video request exceeds 1 MiB.") }
        let cache = run.appendingPathComponent("cache"), tmp = run.appendingPathComponent("tmp")
        var payload = ["request": requestURL.path, "requestJSON": String(decoding: data, as: UTF8.self),
                       "model": request.model.directory.path, "tokenizer": request.model.directory.appendingPathComponent("tokenizer").path,
                       "output": output.path]
        let access: AudioProviderAccess?
        if let root = configuration.accessBootstrapRoot {
            access = try AudioProviderAccess.prepare(root: root, runID: request.id,
                directories: [request.model.directory, run])
            payload["access_manifest"] = access!.manifest.path
            payload["access_run_id"] = request.id.uuidString.lowercased()
        } else { access = nil }
        let snapshot: AudioJSONValue
        do {
            try configuration.confirmDeployment?()
            let process = try SubprocessModelEngine(interpreter: configuration.pythonExecutable,
                host: SubprocessModelEngine.signedHost(), implementation: configuration.providerScript,
                workspace: access?.directory ?? run,
                environment: ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
                              "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1",
                              "PYTHONPYCACHEPREFIX": cache.path, "TMPDIR": tmp.path, "XDG_CACHE_HOME": cache.path,
                              "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"],
                timeout: configuration.timeoutSeconds, grace: configuration.cancellationGraceSeconds)
            let terminal: String = try await process.call("run", declaration, payload, record: requestURL,
                                                         maximumStreamBytes: 16 * 1024 * 1024) { output in
                guard case .progress(let done, let total) = output, total == video.steps, (0...total).contains(done) else {
                    throw InferenceFailure.backendFailed("Invalid video progress")
                }
                try await emit(output)
            }
            snapshot = try VideoProviderProtocol.terminal(terminal, runID: request.id)
        } catch InferenceFailure.resourceCleanupUnconfirmed(let reason) {
            quarantined = true
            throw InferenceFailure.resourceCleanupUnconfirmed(reason)
        } catch {
            // Child and readers have drained before access is revoked; release still
            // owns the heavy-compute lease even when private cleanup itself fails.
            do { try access?.finish() }
            catch { throw InferenceFailure.backendFailed("Video stopped but private access cleanup failed: \(error.localizedDescription)") }
            throw error
        }
        try access?.finish()
        try configuration.confirmDeployment?()
        try Task.checkCancellation()
        let (record, _) = try AudioFileSystem.readRegularFile(output.appendingPathComponent("result.json"),
            label: "video result", maximumBytes: 2 * 1024 * 1024)
        var parser = AudioJSONParser(data: record, maximumDepth: 24)
        guard try parser.parse() == snapshot else { throw InferenceFailure.backendFailed("Video terminal and saved record differ.") }
        let (_, currentManifest) = try validateDeployment(request)
        guard currentManifest == manifestData else {
            throw InferenceFailure.backendFailed("Video request or model manifest changed during execution.")
        }
        if try Self.prepared(job.model).seal != job.seal {
            throw InferenceFailure.inputIntegrityChanged("Approved Wan files changed during execution.")
        }
        let sequence = try VideoProviderProtocol.validate(snapshot, requestData: data, manifestData: manifestData,
            video: video, rawURL: output.appendingPathComponent("frames.rgb"))
        let (frameBytes, totalBytes) = try sequence.validatedByteCounts()
        let destination = run.appendingPathComponent("output.mp4")
        let inspected = try await VideoArtifactWriter.encode(sequence, to: destination,
            limits: .init(maximumFrameBytes: UInt64(frameBytes), maximumOutputBytes: UInt64(totalBytes) + 1_048_576,
                          timeoutSeconds: configuration.timeoutSeconds))
        do {
            let inspection = try encoder.encode(inspected)
            try AudioFileSystem.writeExclusive(inspection, to: run.appendingPathComponent("media.json"))
        } catch {
            throw InferenceFailure.backendFailed("Video was preserved at \(destination.path), but its media report could not be saved: \(error.localizedDescription)")
        }
        try Task.checkCancellation()
        let artifact = ArtifactReference(url: destination, mediaType: "video/mp4")
        try await emit(.artifact(artifact))
        return InferenceResult(artifacts: [artifact], metadata: [
            "profile": VideoBackendConfiguration.profile.identifier, "modelRevision": VideoBackendConfiguration.revision,
            "recordPath": output.appendingPathComponent("result.json").path,
            "mediaRecordPath": run.appendingPathComponent("media.json").path, "sha256": inspected.sha256,
            "precision": "T5/DiT BF16 with original FP32 tensors; VAE FP32", "audio": "none",
            "memoryGuidelineBytes": String(request.memoryBudgetBytes ?? configuration.memoryLimitBytes)])
    }

    public func release() async {
        guard !quarantined, !executing, !releasing, let token = lease else { return }
        releasing = true
        defer { releasing = false }
        // Per-run child termination releases all model memory. Published files and
        // failed diagnostics are host-owned and never deleted by release.
        lease = nil
        await MLXExecutionLease.shared.relinquish(token)
    }

    private static func makeRunDirectory(root: URL, id: UUID, reserved: String?) throws -> URL {
        let fd = try AudioFileSystem.openDirectory(root, label: "video task directory")
        defer { Darwin.close(fd) }
        let name = reserved ?? (id.uuidString.lowercased() + "-" + UUID().uuidString.lowercased())
        guard mkdirat(fd, name, 0o700) == 0 else { throw InferenceFailure.backendFailed("Cannot create private video run directory.") }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw InferenceFailure.backendFailed("Cannot open private video run directory.") }
        defer { Darwin.close(child) }
        for item in ["tmp", "cache"] {
            guard mkdirat(child, item, 0o700) == 0 else { throw InferenceFailure.backendFailed("Cannot create video cache/temporary directory.") }
        }
        return root.appendingPathComponent(name, isDirectory: true)
    }
}
