import DCore
import DInference
import DRuntime
import Foundation
import Darwin
import CryptoKit

/// A resident audio process takes its code identity and limits from a compiled
/// factory. Neither an installed directory nor a saved graph can supply them.
public actor SignedAudioProcess: ModelEngine {
    public enum Input: Sendable {
        case text
        case conditioned(maximumBytes: Int, seconds: Int64, allowed: [String: [String]])
    }

    private static let changed = InferenceFailure.inputIntegrityChanged("Audio installation changed")
    private let context: EngineLaunch
    private let layout: EnginePackageLayout
    private let descriptor: BackendDescriptor
    private let input: Input
    private let configuration: [String: TextJSONValue]
    private let workspace: UInt64

    private init(_ context: EngineLaunch, descriptor: BackendDescriptor, layout: EnginePackageLayout,
                 input: Input, configuration: [String: TextJSONValue], workspace: UInt64) {
        self.context = context
        self.layout = layout
        self.descriptor = descriptor
        self.input = input
        self.configuration = configuration
        self.workspace = workspace
    }

    public static func install(_ context: EngineLaunch, descriptor: BackendDescriptor, layout: EnginePackageLayout,
                               input: Input, configuration: [String: TextJSONValue],
                               workspace: UInt64) throws -> [EngineInstallation] {
        guard let resources = context.resources, resources.package == layout, !context.models.isEmpty,
              context.models.allSatisfy({ $0.engine.id == descriptor.id && $0.engine.config == configuration })
        else { throw InferenceFailure.unknownBackend(descriptor.id) }
        try resources.confirmUnchanged()
        _ = try SubprocessModelEngine.signedHost()
        let engine = SignedAudioProcess(context, descriptor: descriptor, layout: layout, input: input,
                          configuration: configuration, workspace: workspace)
        let host = try context.declaredProcess(engine, id: descriptor.id)
        return [.init(host) { model, spec in
            _ = try await engine.inspect(model, residency: .full, declaration: spec)
            return model
        }]
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(context.artifacts, model: model.directory)
        guard context.models.contains(spec), residency == .full, spec.residency == [.full],
              spec.engine.id == descriptor.id, spec.executionRevision == model.revision,
              spec.preparation.isEmpty, spec.engine.config == configuration else { throw Self.changed }
        var bytes: UInt64 = 0
        for file in spec.files {
            let next = bytes.addingReportingOverflow(file.size)
            guard !next.overflow else { throw Self.changed }
            bytes = next.partialValue
        }
        guard bytes > 0, bytes <= UInt64.max - workspace,
              spec.memory == ["baseBytes": bytes, "workspaceBytes": workspace] else { throw Self.changed }
        let seal = try ModelExecutionSeal.capture(model, backend: descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: bytes, requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        let call = job.invocation
        guard call.modelID == spec.id, let seed = call.seed else { throw Self.changed }
        switch input {
        case .text:
            guard call.task == .speech, call.inputs.count == 1,
                  call.inputs["text"]?.count == 1, case .text(let text) = call.inputs["text"]?.first,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Self.changed }
        case .conditioned(let maximumBytes, let seconds, let allowed):
            guard call.task == .music, UInt32(exactly: seed) != nil, call.inputs.count == 2,
                  call.inputs["prompt"]?.count == 1, case .text(let text) = call.inputs["prompt"]?.first,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= maximumBytes,
                  call.inputs["sourceAudio"]?.count == 1, case .audioSource(let source)? = call.inputs["sourceAudio"]?.first,
                  (8000...192000).contains(source.sampleRate), (1...2).contains(source.channels),
                  seconds > 0, seconds <= Int64.max / 192000,
                  source.frameCount > 0, source.frameCount <= Int64(source.sampleRate) * seconds else { throw Self.changed }
            for (key, options) in allowed {
                guard case .text(let value)? = call.parameters[key], options.contains(value) else { throw Self.changed }
            }
        }
        let inspection = try inspect(job.model, residency: call.residency, declaration: spec)
        guard inspection.seal == job.seal else { throw Self.changed }
        return [.init(method: nil, version: 1, resources: .init(peakBytes: inspection.retainedBytes + workspace))]
    }

    public func run(_ job: EngineJob, declaration spec: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard spec.offered, let resources = context.resources, resources.package == layout,
              job.model.installationID != nil, let plan = try estimate(job, declaration: spec).first,
              plan.resources.peakBytes <= job.memoryBudgetBytes else { throw Self.changed }
        let root = context.artifacts
        let name = try job.invocation.reservedTaskName(under: root, owner: job.id)
            ?? (job.id.uuidString + "-" + UUID().uuidString).lowercased()
        try resources.confirmUnchanged()
        try Task.checkCancellation()
        let parent = try AudioFileSystem.openDirectory(root, label: "Audio tasks")
        defer { Darwin.close(parent) }
        guard Darwin.mkdirat(parent, name, 0o700) == 0 else { throw Self.changed }
        let task = root.appendingPathComponent(name, isDirectory: true)
        let original = try AudioFileSystem.directoryIdentity(task, label: "Audio task")
        let directory = try AudioFileSystem.openDirectory(task, label: "Audio task")
        defer { Darwin.close(directory) }
        var inputCreated = false
        var sample: AudioFileSystem.Identity?
        var access: AudioProviderAccess?
        var drained = true
        defer {
            var st = stat()
            if drained, Darwin.fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
               original.device == Int64(st.st_dev), original.inode == UInt64(st.st_ino) {
                // Only empty directories can be retired here. Never erase outputs.
                _ = Darwin.unlinkat(parent, name, AT_REMOVEDIR)
            }
        }
        func finish(_ cause: Error? = nil) throws {
            var failed = inputCreated && sample == nil
            do { try access?.finish() } catch { failed = true }
            if let sample, !Self.removeInput(sample, in: directory) { failed = true }
            if failed {
                throw InferenceFailure.resourceCleanupUnconfirmed(
                    "Audio task cleanup could not be verified. " + (cause?.localizedDescription ?? ""))
            }
        }
        let result: InferenceResult
        do {
            var info = stat()
            guard Darwin.fstat(directory, &info) == 0, AudioFileSystem.Identity(info) == original else { throw Self.changed }
            if case .audioSource(let source)? = job.invocation.inputs["sourceAudio"]?.first {
                let (bytes, _) = try AudioFileSystem.readRegularFile(source.url, label: "Audio source", maximumBytes: 128 << 20)
                guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == source.sha256 else {
                    throw Self.changed
                }
                let fd = Darwin.openat(directory, "input.wav", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Self.changed }
            inputCreated = true
                defer {
                    var st = stat()
                    if Darwin.fstat(fd, &st) == 0 { sample = AudioFileSystem.Identity(st) }
                    Darwin.close(fd)
                }
                try bytes.withUnsafeBytes { buffer in
                    try DFileIO.writeAll(buffer, to: fd) { _ in Self.changed }
                }
            }
            if inputCreated && sample == nil { throw Self.changed }
            try Task.checkCancellation()
            // The provider never receives the original audio's parent folder.
            let permission = try AudioProviderAccess.prepare(root: resources.accessRoot, runID: job.id,
                                                         directories: [job.model.directory, task])
            access = permission
            let process = try SubprocessModelEngine(interpreter: resources.pythonExecutable,
                    host: SubprocessModelEngine.signedHost(), implementation: resources.providerScript,
                    workspace: permission.directory, environment: ["D_AUDIO_TASK_URL": task.absoluteString,
                        "HF_HUB_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false",
                        "D_AUDIO_ACCESS_MANIFEST": permission.manifest.path], timeout: 3600)
            result = try await process.run(job, declaration: spec, emit: emit)
        } catch {
            if case InferenceFailure.resourceCleanupUnconfirmed = error {
                // The child may still own the manifest and input.
                drained = false
                throw error
            }
            try finish(error)
            throw error
        }
        try finish()
        try resources.confirmUnchanged()
        let final = try AudioFileSystem.directoryIdentity(task, label: "Audio task")
        guard original.device == final.device, original.inode == final.inode,
              try inspect(job.model, residency: .full, declaration: spec).seal == job.seal,
              result.artifacts.count == 1, let audio = result.artifacts.first,
              audio.url == task.appendingPathComponent("job/output.wav", isDirectory: false)
        else { throw Self.changed }
        _ = try AudioFileSystem.regularFile(audio.url, label: "Generated WAV", maximumBytes: 64 << 20)
        try Task.checkCancellation()
        try await emit(.artifact(audio))
        return result
    }

    static func removeInput(_ sample: AudioFileSystem.Identity, in directory: Int32) -> Bool {
        var st = stat()
        guard Darwin.fstatat(directory, "input.wav", &st, AT_SYMLINK_NOFOLLOW) == 0,
              st.st_nlink == 1, AudioFileSystem.Identity(st) == sample else { return false }
        return Darwin.unlinkat(directory, "input.wav", 0) == 0
    }

    public func release() async {}
}
