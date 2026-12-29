import DInference
import DMLXBackend
import Foundation

extension CLIOptions {
    func signedModel() throws -> EngineDeclaration {
        let models = try SignedEngineIndex.catalog.get().models.filter { $0.id == declaration }
        guard models.count == 1, let spec = models.first, spec.allowsCommand,
              spec.executionRevision == revision else {
            throw CLIArgumentError("Unknown, withdrawn, or changed declaration.")
        }
        return spec
    }

    func invocation() throws -> EngineInvocation {
        func scalar<T: BinaryFloatingPoint & LosslessStringConvertible>(_ value: T) throws -> EngineScalar {
            guard value.isFinite, let decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")),
                  T(decimal.description) == value else { throw CLIArgumentError("Unrepresentable number.") }
            return .number(decimal)
        }
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(prompt)]]
        var fields: [String: EngineScalar] = [:]
        if capability != .text {
            fields = ["steps": .number(Decimal(steps)), "guidance": try scalar(guidance), "seed": .number(Decimal(seed))]
        }
        if capability == .image || capability == .video {
            fields["width"] = .number(Decimal(width))
            fields["height"] = .number(Decimal(height))
        }
        switch capability {
        case .text:
            fields = ["maximumPromptTokens": .number(Decimal(maxPromptTokens)),
                      "maximumOutput": .number(Decimal(maxTokens)),
                      "temperature": try scalar(temperature), "topP": try scalar(topP)]
        case .image:
            guard let imageProfile else { throw CLIArgumentError("Missing execution profile.") }
            fields["executionProfile"] = .text(imageProfile)
        case .video:
            fields["negativePrompt"] = .text(negativePrompt)
            fields["frameCount"] = .number(Decimal(frames))
            fields["frameRate"] = .number(Decimal(fpsNumerator))
            fields["frameRateDenominator"] = .number(Decimal(fpsDenominator))
            fields["scheduleShift"] = try scalar(shift)
        case .audio:
            fields["mode"] = .text(audioOperation.rawValue)
            fields["duration"] = try scalar(durationSeconds)
            fields["strength"] = try scalar(audioStrength)
            if let source = audioSource {
                guard let digest = audioSourceSHA256, let count = audioSourceFrames else {
                    throw CLIArgumentError("Incomplete source.")
                }
                ports["sourceAudio"] = [.audioSource(.init(url: URL(fileURLWithPath: source),
                    sha256: digest, frameCount: count, sampleRate: 44_100, channels: 2))]
            }
            if let start = audioEditStartFrame, let end = audioEditEndFrame {
                fields["startFrame"] = .number(Decimal(start))
                fields["endFrame"] = .number(Decimal(end))
            }
        }
        let directory = artifacts.map { URL(fileURLWithPath: $0, isDirectory: true) }
        return try signedModel().invocation(for: capability.task, inputs: ports, parameters: fields,
            outputDirectory: directory ?? FileManager.default.temporaryDirectory)
    }
}
