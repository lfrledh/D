import DMLXBackend
import DCore
import DInference
import Foundation

enum ACEInputValidation {
    static func check(_ reference: AudioSourceReference) throws -> Data {
        try ACERequest.validateReference(reference)
        let data = try AudioFileSystem.readRegularFile(
            reference.url, label: "ACE input WAV", maximumBytes: 512 * 1024 * 1024).0
        guard data.count >= 44 else {
            throw InferenceFailure.invalidRequest("ACE input is not a complete RIFF/WAV file.")
        }
        let layout: DWaveLayout
        do {
            layout = try DWaveLayout.inspect(data)
        } catch let issue as DWaveLayout.Invalid {
            switch issue {
            case .container: throw InferenceFailure.invalidRequest("ACE input is not a complete RIFF/WAV file.")
            case .chunkHeader: throw InferenceFailure.invalidRequest("Truncated ACE WAV chunk.")
            case .body: throw InferenceFailure.invalidRequest("Invalid ACE WAV chunk length.")
            case .format: throw InferenceFailure.invalidRequest("Duplicate ACE WAV format.")
            case .duplicateData: throw InferenceFailure.invalidRequest("Duplicate ACE WAV audio data.")
            case .padding: throw InferenceFailure.invalidRequest("Truncated ACE WAV padding.")
            case .missing: throw InferenceFailure.invalidRequest("ACE WAV format or frame count disagrees with the frozen reference.")
            }
        }
        let pcm = layout.pcm, format = layout.format
        guard Int(format.channels) == 2, Int(format.rate) == 48_000,
              ((Int(format.code) == 3 && Int(format.bits) == 32)
               || (Int(format.code) == 1 && [16, 24, 32].contains(Int(format.bits)))),
              Int(format.align) == 2 * Int(format.bits) / 8,
              Int(format.byteRate) == 48_000 * Int(format.align),
              pcm.count.isMultiple(of: Int(format.align)),
              Int64(pcm.count / Int(format.align)) == reference.frameCount else {
            throw InferenceFailure.invalidRequest("ACE WAV format or frame count disagrees with the frozen reference.")
        }
        if format.code == 3 {
            guard let peak = layout.finitePeak(in: data), peak <= 1 else {
                throw InferenceFailure.invalidRequest("ACE WAV contains a nonfinite or out-of-range sample.")
            }
        }
        let digest = DChecksum.sha256(data)
        guard digest == reference.sha256 else {
            throw InferenceFailure.invalidRequest("ACE input SHA-256 changed.")
        }
        return data
    }

}

struct ACEMetadataExpectation: Sendable {
    let frozen: AudioJSONValue
    let requestedFrames: Int64
    let source: AudioSourceReference?
    let reference: AudioSourceReference?
    let loadingStrategy: ACELoadingStrategy

    init(requestData: Data, audio: AudioRequest) throws {
        var parser = AudioJSONParser(data: requestData, maximumDepth: 32)
        frozen = try parser.parse()
        requestedFrames = Int64((audio.durationSeconds * 48_000).rounded())
        source = audio.source
        reference = audio.ace?.referenceAudio
        loadingStrategy = audio.ace?.loadingStrategy ?? .resident
    }
}

enum ACEProviderValidation {
    static func validate(_ result: AudioProviderResult,
                         expected: ACEMetadataExpectation,
                         inventory: ACEModelInventory) throws {
        let terminal = try result.snapshot.objectAny(context: "ACE terminal")
        let metadata = try terminal["metadata"]!.objectAny(context: "ACE metadata")
        let observedStrategy = try metadata["loadingStrategy"]?.requiredString(context: "ACE loading strategy") ?? "resident"
        guard observedStrategy == expected.loadingStrategy.rawValue,
              metadata["request"] == expected.frozen,
              try metadata["profile"]?.requiredString(context: "ACE profile") == ACEModelInventory.profile,
              try metadata["modelRevision"]?.requiredString(context: "ACE model revision") == ACEModelInventory.modelRevision,
              try metadata["sharedRevision"]?.requiredString(context: "ACE shared revision") == ACEModelInventory.sharedRevision,
              try metadata["sourceRevision"]?.requiredString(context: "ACE source revision") == ACEModelInventory.sourceRevision,
              try metadata["precision"]?.requiredString(context: "ACE precision") == "XL=float32,MLX=float32,output=float32",
              try metadata["device"]?.requiredString(context: "ACE device") == "mps+mlx",
              try metadata["requestedFrames"]?.requiredInteger(context: "ACE requested frames") == expected.requestedFrames,
              try metadata["deliveredFrames"]?.requiredInteger(context: "ACE delivered frames") == result.artifact.frameCount,
              let effective = try metadata["effectiveFrames"]?.requiredInteger(context: "ACE effective frames"),
              effective == expected.requestedFrames, result.artifact.frameCount > 0,
              try metadata["tailPaddingFrames"]?.requiredInteger(context: "ACE tail padding")
                == max(0, result.artifact.frameCount - expected.requestedFrames),
              try metadata["shortfallFrames"]?.requiredInteger(context: "ACE shortfall")
                == max(0, expected.requestedFrames - result.artifact.frameCount),
              metadata["sourceSHA256"] == expected.source.map({ .string($0.sha256) }) ?? .null,
              metadata["referenceSHA256"] == expected.reference.map({ .string($0.sha256) }) ?? .null else {
            throw InferenceFailure.backendFailed("ACE result does not match frozen request, sources, precision or length facts.")
        }
        guard case .array(let entries)? = metadata["weightManifest"],
              entries.count == inventory.files.count else {
            throw InferenceFailure.backendFailed("ACE result weight inventory is incomplete.")
        }
        var observed = Set<String>()
        for entry in entries {
            let item = try entry.object(exactKeys: ["path", "size", "sha256", "role"], context: "ACE weight")
            let path = try item["path"]!.requiredString(context: "ACE path")
            let size = try item["size"]!.requiredUInt64(context: "ACE size")
            let digest = try item["sha256"]!.requiredString(context: "ACE digest")
            let role = try item["role"]!.requiredString(context: "ACE role")
            guard observed.insert(path).inserted,
                  inventory.files.contains(where: { $0.file.path == path && $0.file.size == size
                    && $0.file.sha256 == digest && $0.file.role == role }) else {
                throw InferenceFailure.backendFailed("ACE result weight provenance changed.")
            }
        }
        guard case .array(let sources)? = metadata["sourceManifest"],
              sources.count == inventory.sourceFiles.count else {
            throw InferenceFailure.backendFailed("ACE result source inventory is incomplete.")
        }
        var seenSources = Set<String>()
        for entry in sources {
            let item = try entry.object(exactKeys: ["path", "size", "sha256"], context: "ACE source")
            let path = try item["path"]!.requiredString(context: "ACE source path")
            let size = try item["size"]!.requiredUInt64(context: "ACE source size")
            let digest = try item["sha256"]!.requiredString(context: "ACE source digest")
            guard seenSources.insert(path).inserted,
                  inventory.sourceFiles.contains(where: { $0.file.path == path && $0.file.size == size
                    && $0.file.sha256 == digest }) else {
                throw InferenceFailure.backendFailed("ACE result source provenance changed.")
            }
        }
    }
}
