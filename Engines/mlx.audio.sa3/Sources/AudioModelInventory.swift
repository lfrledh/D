import DMLXBackend
import DInference
import Foundation

struct AudioModelInventory: Sendable {
    static let repository = "stabilityai/stable-audio-3-optimized"
    static let revision = AudioBackendConfiguration.registeredModelRevision

    struct Weight: Sendable, Equatable {
        let path: String
        let size: UInt64
        let sha256: String
        let identity: AudioFileSystem.Identity
    }

    let directory: URL
    let profile: AudioBackendProfile
    let weights: [Weight]
    let estimatedPeakBytes: UInt64
    let configuration: ValidatedAudioConfiguration

    static func inspect(_ request: InferenceRequest,
                        configuration supplied: AudioBackendConfiguration) throws -> Self {
        try Task.checkCancellation()
        try request.validate()
        guard case .audio(let audio) = request.input else {
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        guard request.model.revision == revision else {
            throw InferenceFailure.invalidRequest(
                "Audio execution requires the registered SA3 revision \(revision).")
        }
        guard let diffusion = audio.diffusion, audio.seed <= UInt64(UInt32.max) - 1,
              (1...100).contains(diffusion.steps),
              diffusion.guidanceScale.isFinite, (1...15).contains(diffusion.guidanceScale) else {
            throw InferenceFailure.invalidRequest("Audio seed, steps, or guidance is outside the AUDIO1 profile limits.")
        }
        let maximumDuration: Double = supplied.profile == .medium ? 380 : 120
        guard audio.durationSeconds <= maximumDuration else {
            throw InferenceFailure.invalidRequest(
                "Audio duration exceeds the \(supplied.profile.rawValue) profile limit.")
        }
        let durationFrames = audio.durationSeconds * 44_100
        guard durationFrames.isFinite, durationFrames > 0,
              durationFrames <= Double(Int64.max),
              durationFrames.rounded(.toNearestOrEven) > 0 else {
            throw InferenceFailure.invalidRequest("Audio duration cannot be represented in the 44100 Hz frame clock.")
        }
        if let source = audio.source {
            guard source.sampleRate == 44_100, source.channels == 2,
                  abs(durationFrames - Double(source.frameCount)) <= 0.5 else {
                throw InferenceFailure.invalidRequest(
                    "Audio edit sources must be stereo 44100 Hz and match duration within half a frame.")
            }
        }

        let config = try AudioFileSystem.validate(supplied, modelDirectory: request.model.directory,
                                                  source: audio.source?.url)
        let manifestData = try AudioFileSystem.readRegularFile(
            config.modelManifest, label: "Audio model manifest", maximumBytes: 1_048_576).0
        let manifest = try AudioManifest.parse(manifestData, profile: supplied.profile)
        var weights: [Weight] = []
        for file in manifest.files {
            try Task.checkCancellation()
            let url = request.model.directory.appendingPathComponent(file.path)
            let identity = try AudioFileSystem.regularFile(url, label: "Audio model weight \(file.path)",
                                                           maximumBytes: nil)
            guard identity.size >= 0, UInt64(identity.size) == file.size else {
                throw InferenceFailure.invalidRequest("Audio model weight size mismatch: \(file.path)")
            }
            weights.append(Weight(path: file.path, size: file.size,
                                  sha256: file.sha256, identity: identity))
        }
        let largest: UInt64
        if diffusion.loadingStrategy == .ssdLayered {
            guard supplied.profile == .smMusic else {
                throw InferenceFailure.invalidRequest("Only the fixed SA3 small music profile has a layered route.")
            }
            // Exact original f16 NPZ shapes: 256000x768 embedding + norms/RoPE,
            // one of 12 T5 blocks, or DiT shared + one of 20 blocks. Codec stays F32.
            let text = UInt64(393_217_664 + 14_161_920)
            let dit = UInt64(26_894_368 + 44_608_000)
            let codec = weights.filter { $0.path.contains("same_s_") }.map(\.size).max() ?? 0
            largest = max(text, dit, codec)
        } else { largest = weights.map(\.size).max() ?? 0 }
        let peak = try estimate(largestWeight: largest,
                                durationSeconds: audio.durationSeconds)
        return Self(directory: request.model.directory.standardizedFileURL, profile: supplied.profile,
                    weights: weights, estimatedPeakBytes: peak, configuration: config)
    }

    func confirmUnchanged() throws {
        for weight in weights {
            try Task.checkCancellation()
            let current = try AudioFileSystem.regularFile(
                directory.appendingPathComponent(weight.path), label: "Audio model weight \(weight.path)",
                maximumBytes: nil)
            guard current == weight.identity else {
                throw InferenceFailure.invalidRequest("Audio model weight changed after admission: \(weight.path)")
            }
        }
    }

    static func estimate(largestWeight: UInt64, durationSeconds: Double) throws -> UInt64 {
        guard largestWeight > 0, durationSeconds.isFinite, durationSeconds > 0,
              durationSeconds.rounded(.up) <= Double(UInt64.max) else {
            throw InferenceFailure.invalidRequest("Audio resource estimate inputs are invalid.")
        }
        let seconds = UInt64(durationSeconds.rounded(.up))
        let (weights, weightOverflow) = largestWeight.multipliedReportingOverflow(by: 2)
        let (workspace, workspaceOverflow) = seconds.multipliedReportingOverflow(by: 64 * 1024 * 1024)
        let (base, baseOverflow) = weights.addingReportingOverflow(1024 * 1024 * 1024)
        let (total, totalOverflow) = base.addingReportingOverflow(workspace)
        guard !weightOverflow, !workspaceOverflow, !baseOverflow, !totalOverflow else {
            throw InferenceFailure.invalidRequest("Audio resource estimate exceeds UInt64 capacity.")
        }
        return total
    }
}

private struct AudioManifest {
    struct File {
        let path: String
        let size: UInt64
        let sha256: String
    }
    let files: [File]

    static func parse(_ data: Data, profile: AudioBackendProfile) throws -> Self {
        let root: AudioJSONValue
        do {
            var parser = AudioJSONParser(data: data, maximumDepth: 32)
            root = try parser.parse()
        } catch {
            throw InferenceFailure.invalidRequest("Invalid audio model manifest JSON: \(error.localizedDescription)")
        }
        let object = try root.object(exactKeys: ["schemaVersion", "repository", "revision", "files"],
                                     context: "audio manifest")
        guard try object["schemaVersion"]?.requiredInteger(context: "manifest schemaVersion") == 1,
              try object["repository"]?.requiredString(context: "manifest repository")
                == AudioModelInventory.repository,
              try object["revision"]?.requiredString(context: "manifest revision")
                == AudioModelInventory.revision,
              case .array(let entries)? = object["files"], entries.count == 4 else {
            throw InferenceFailure.invalidRequest(
                "Audio manifest must identify the pinned repository/revision and exactly four weights.")
        }

        var files: [File] = []
        for entry in entries {
            let item = try entry.object(exactKeys: ["path", "size", "sha256"], context: "manifest file")
            let path = try item["path"]!.requiredString(context: "manifest file path")
            let signedSize = try item["size"]!.requiredInteger(context: "manifest file size")
            let digest = try item["sha256"]!.requiredString(context: "manifest file SHA-256")
            guard signedSize > 0,
                  digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw InferenceFailure.invalidRequest("Invalid audio manifest size or SHA-256 for \(path).")
            }
            files.append(File(path: path, size: UInt64(signedSize), sha256: digest))
        }
        let codec = profile == .medium ? "same_l" : "same_s"
        let dit: String
        switch profile {
        case .smMusic: dit = "dit_sm-music_f16.npz"
        case .smSFX: dit = "dit_sm-sfx_f16.npz"
        case .medium: dit = "dit_medium_f16.npz"
        }
        let required = Set([
            "MLX/\(dit)", "MLX/t5gemma_f16.npz",
            "MLX/\(codec)_encoder_f32.npz", "MLX/\(codec)_decoder_f32.npz",
        ])
        guard Set(files.map(\.path)) == required, Set(files.map(\.path)).count == files.count else {
            throw InferenceFailure.invalidRequest(
                "Audio manifest does not contain exactly the four required \(profile.rawValue) weight paths.")
        }
        return Self(files: files)
    }
}
