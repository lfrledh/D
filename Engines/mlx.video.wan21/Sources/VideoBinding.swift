import DFileTensorPackInspection
import DMLXBackend
import DCore
import DInference
import Foundation

public typealias MLXVideoBackend = NativeEngineHost<WanEngine>

public extension NativeEngineHost where Implementation == WanEngine {
    var executionCapability: VideoExecutionCapability { implementation.executionCapability }

    init(configuration: VideoBackendConfiguration) throws {
        let engine = try WanEngine(configuration: configuration)
        try self.init(implementation: engine, id: WanEngine.descriptor.id, directory: configuration.artifactDirectory,
                      mode: .subprocess, defaultBudget: configuration.memoryLimitBytes) { request, models in
            guard case .video(let video) = request.input else {
                throw InferenceFailure.invalidRequest("Missing video request")
            }
            let matches = models.filter {
                $0.revision == request.model.revision && $0.engine.config["profile"] == .string(video.executionProfile.identifier)
            }
            guard matches.count == 1, let spec = matches.first, spec.offered else {
                throw InferenceFailure.invalidRequest("Missing video configuration")
            }
            try VideoBackendConfiguration.validate(video)
            func number(_ value: Float) throws -> EngineScalar {
                guard let value = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) else {
                    throw InferenceFailure.invalidRequest("Invalid numeric field")
                }
                return .number(value)
            }
            return try spec.invocation(for: .video, inputs: ["prompt": [.text(video.prompt)]], parameters: [
                "negativePrompt": .text(video.negativePrompt),
                "width": .number(Decimal(video.width)), "height": .number(Decimal(video.height)),
                "frameCount": .number(Decimal(video.frameCount)),
                "frameRate": .number(Decimal(video.frameRate.numerator)),
                "frameRateDenominator": .number(Decimal(video.frameRate.denominator)),
                "steps": .number(Decimal(video.steps)), "guidance": try number(video.guidanceScale),
                "scheduleShift": try number(video.scheduleShift), "seed": .number(Decimal(video.seed))
            ], method: request.explicitLowMemoryMethod, outputDirectory: configuration.artifactDirectory)
        }
    }
}

extension WanEngine {
    static func video(_ call: EngineInvocation) throws -> VideoRequest {
        func number<T: LosslessStringConvertible>(_ key: String) throws -> T {
            guard case .number(let value) = call.parameters[key], let result = T(value.description) else {
                throw InferenceFailure.invalidRequest("Invalid video field: " + key)
            }
            return result
        }
        guard call.task == .video, call.method == nil || call.method == .streaming,
              case .text(let prompt) = call.inputs["prompt"]?.first,
              case .text(let negative) = call.parameters["negativePrompt"], let seed = call.seed else {
            throw InferenceFailure.invalidRequest("Incomplete video request")
        }
        let video = try VideoRequest(prompt: prompt, negativePrompt: negative,
            width: number("width"), height: number("height"), frameCount: number("frameCount"),
            frameRate: .init(numerator: number("frameRate"), denominator: number("frameRateDenominator")),
            steps: number("steps"), guidanceScale: number("guidance"), scheduleShift: number("scheduleShift"),
            seed: seed, executionProfile: VideoBackendConfiguration.profile,
            adapterOptions: .wan(streamWeights: call.method == .streaming))
        try VideoBackendConfiguration.validate(video)
        return video
    }

    static func bound(_ job: EngineJob) throws -> InferenceRequest {
        try .init(id: job.id, model: job.model, input: .video(video(job.invocation)), memoryBudgetBytes: job.memoryBudgetBytes)
    }

    static func check(_ declaration: EngineDeclaration, _ model: ModelReference) throws {
        let required = WanConversion.expectedOriginals
        guard declaration.offered, declaration.engine.id == descriptor.id, declaration.revision == VideoBackendConfiguration.revision,
              model.revision == declaration.revision, declaration.files.count == required.count,
              required.allSatisfy({ row in declaration.files.contains { $0.path == row.name
                && $0.sha256 == row.digest && $0.size == row.size && $0.digestAlgorithm != .gitBlobSHA1 } }),
              declaration.engine.config == ["tensors": .int(1261), "profile": .string(VideoBackendConfiguration.profile.identifier),
                  "blocks": .string("BF16"), "vae": .string("F32"), "strategyVersion": .int(3)],
              declaration.memory == ["residentFloor": 13958643712, "stageMargin": 1073741824,
                                     "bytesPerLatentToken": 196608] else {
            throw InferenceFailure.inputIntegrityChanged("Changed video model declaration")
        }
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try Self.check(declaration, model)
        try configuration.confirmDeployment?()
        return try Self.prepared(model)
    }

    static func prepared(_ model: ModelReference) throws -> EngineInspection {
        let (data, _) = try AudioFileSystem.readRegularFile(model.directory.appendingPathComponent("D-VIDEO-PREPARED.json"),
            label: "video manifest", maximumBytes: 4 * 1024 * 1024)
        guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["revision"] as? String == model.revision, manifest["complete"] as? Bool == true,
              let rows = manifest["tensors"] as? [[String: Any]], rows.count == 1261 else {
            throw InferenceFailure.invalidRequest("Wan preparation must contain the exact tensor inventory.")
        }
        var bytes = UInt64(data.count) + WanTokenizerResource.files.reduce(UInt64(0)) { $0 + UInt64($1.size) }
        let names = try rows.map { row -> String in
            guard let path = row["path"] as? String, let size = row["size"] as? UInt64, size > 0,
                  let role = row["role"] as? String, ["text", "diffusion", "vae"].contains(role),
                  path.hasPrefix(role + "/"), path.hasSuffix(".safetensors"), path.split(separator: "/").count == 2,
                  bytes <= UInt64.max - size else { throw InferenceFailure.invalidResourceEstimate }
            bytes += size
            return path
        }
        let seal = try ModelExecutionSeal.capture(model, backend: descriptor,
            names: names + ["D-VIDEO-PREPARED.json"] + WanTokenizerResource.files.map(\.preparedPath))
        return .init(seal: seal.token, retainedBytes: bytes, requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        try Self.check(declaration, job.model)
        let (video, data) = try validateDeployment(Self.bound(job))
        return [
            .init(method: nil, version: 1, resources: .init(peakBytes: try VideoBackendConfiguration.estimate(video))),
            .init(method: .streaming, version: 3, resources: .init(peakBytes: try Self.streamingPeak(video, manifest: data)))
        ]
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) async throws -> EngineInspection {
        try Self.check(declaration, request.source)
        guard request.resume == nil, declaration.preparation.contains(request.step),
              request.step.engine == Self.descriptor.id, request.step.converter == "original-names-tensor-shards",
              request.step.version == 1, request.seal == (try Self.originalSeal(request.source, declaration)) else {
            throw InferenceFailure.inputIntegrityChanged("Changed video conversion request")
        }
        try configuration.confirmDeployment?()
        try await converter.convert(request, declaration: declaration, emit: emit)
        try Task.checkCancellation()
        guard request.seal == (try Self.originalSeal(request.source, declaration)) else {
            throw InferenceFailure.inputIntegrityChanged("Changed video conversion inputs")
        }
        return try Self.prepared(.init(directory: request.staging, revision: request.source.revision))
    }

    static func originalSeal(_ source: ModelReference, _ spec: EngineDeclaration) throws -> String {
        try ModelExecutionSeal.capture(source, backend: descriptor, names: spec.files.map(\.path)).token
    }
}
