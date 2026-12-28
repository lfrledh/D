import DMLXBackend
import DCore
import DInference
import Foundation

enum VideoProviderProtocol {
    private static let stages: Set<String> = ["load-text", "encode-text", "release-text", "load-diffusion",
        "denoise", "release-diffusion", "load-vae", "decode", "released"]
    static func terminal(_ text: String, runID: UUID) throws -> AudioJSONValue {
        guard text.utf8.count <= 2 * 1024 * 1024 else {
            throw InferenceFailure.backendFailed("Video event exceeded 2 MiB.")
        }
        var parser = AudioJSONParser(data: Data(text.utf8), maximumDepth: 24)
        guard let value = try? parser.parse(),
              let object = try? value.objectAny(context: "Video result") else {
            throw InferenceFailure.backendFailed("Invalid video terminal event")
        }
        guard object["schema"] == .string("d.video.frames.v1"), object["type"] == .string("result"),
              object["runID"] == .string(runID.uuidString.lowercased()) else {
            throw InferenceFailure.backendFailed("Video event identity or terminal ordering differs.")
        }
        return value
    }

    static func validate(_ snapshot: AudioJSONValue, requestData: Data, manifestData: Data,
                         video: VideoRequest, rawURL: URL) throws -> VideoFrameSequence {
        let object = try snapshot.object(exactKeys: ["schema", "type", "runID", "request", "requestSHA256",
            "modelManifestSHA256", "precision", "conditions", "frames", "stages", "seconds"], context: "Video result")
        var requestParser = AudioJSONParser(data: requestData, maximumDepth: 24)
        let expected = try requestParser.parse()
        guard object["request"] == expected,
              try object["requestSHA256"]?.requiredString(context: "request digest") == sha256(requestData),
              try object["modelManifestSHA256"]?.requiredString(context: "manifest digest") == sha256(manifestData) else {
            throw InferenceFailure.backendFailed("Video result differs from the submitted immutable request/model snapshot.")
        }
        let requestObject = try expected.objectAny(context: "submitted video request")
        // Wan's layered route reloads 24 T5 blocks for both conditions and 30
        // DiT blocks for both CFG passes at every step. Each pass also reports
        // its first boundary. These are genuine loading records, not extra
        // denoising steps. Keep the original non-layered bound and wire budgets.
        let layeredLoadingRecords = requestObject["streamWeights"] == .bool(true)
            ? 2 * (24 + 1) + video.steps * 2 * (30 + 1) : 0
        guard object["schema"] == .string("d.video.frames.v1"), object["type"] == .string("result"),
              object["runID"] == requestObject["runID"], object["seconds"]?.nonnegativeNumber == true,
              case .array(let conditions)? = object["conditions"], conditions.count == 2,
              case .array(let history)? = object["stages"], !history.isEmpty,
              history.count <= video.steps + (video.frameCount - 1) / 4 + 1 + 64 + layeredLoadingRecords else {
            throw InferenceFailure.backendFailed("Invalid video execution evidence.")
        }
        for condition in conditions {
            let fields = try condition.object(exactKeys: ["tokenCount", "effectiveText"], context: "condition")
            guard let count = try fields["tokenCount"]?.requiredInteger(context: "tokenCount"),
                  (1...512).contains(count), (try fields["effectiveText"]?.requiredString(context: "effectiveText")) != nil else {
                throw InferenceFailure.backendFailed("Invalid video token conditioning record.")
            }
        }
        for event in history {
            let fields = try event.object(exactKeys: ["stage", "completed", "total", "seconds", "activeBytes",
                "cacheBytes", "peakBytes", "peakRSSBytes"], context: "stage record")
            guard let stage = try fields["stage"]?.requiredString(context: "stage"), stages.contains(stage),
                  let completed = try fields["completed"]?.requiredInteger(context: "completed"),
                  let total = try fields["total"]?.requiredInteger(context: "total"),
                  completed >= 0, total > 0, completed <= total, fields["seconds"]?.nonnegativeNumber == true else {
                throw InferenceFailure.backendFailed("Invalid video stage record.")
            }
            for field in ["activeBytes", "cacheBytes", "peakBytes", "peakRSSBytes"] {
                guard (try fields[field]?.requiredUInt64(context: field)) != nil else {
                    throw InferenceFailure.backendFailed("Missing video memory measurement.")
                }
            }
        }
        let last = try history[history.count - 1].objectAny(context: "last stage")
        guard last["stage"] == .string("released"),
              try last["completed"]?.requiredInteger(context: "released frames") == Int64(video.frameCount) else {
            throw InferenceFailure.backendFailed("Video result does not follow completed model release.")
        }
        let precision = try object["precision"]?.object(exactKeys: ["text", "diffusion", "vae"], context: "precision")
        guard precision?["text"] == .string("BF16"), precision?["vae"] == .string("F32"),
              precision?["diffusion"] == .string("BF16 with original FP32 time/head/modulation/norm tensors") else {
            throw InferenceFailure.backendFailed("Video precision report differs from the executed profile.")
        }
        guard let frame = try object["frames"]?.object(exactKeys: ["file", "width", "height", "frameCount",
            "fpsNumerator", "fpsDenominator", "layout", "colorInterpretation", "sha256", "byteCount"], context: "frames"),
              frame["file"] == .string("frames.rgb"), frame["layout"] == .string("RGB8-top-down"),
              frame["colorInterpretation"] == .string("full-range Rec.709 display RGB"),
              try frame["width"]?.requiredInteger(context: "width") == Int64(video.width),
              try frame["height"]?.requiredInteger(context: "height") == Int64(video.height),
              try frame["frameCount"]?.requiredInteger(context: "frameCount") == Int64(video.frameCount),
              try frame["fpsNumerator"]?.requiredInteger(context: "fpsNumerator") == Int64(video.frameRate.numerator),
              try frame["fpsDenominator"]?.requiredInteger(context: "fpsDenominator") == Int64(video.frameRate.denominator),
              let digest = try frame["sha256"]?.requiredString(context: "frame digest") else {
            throw InferenceFailure.backendFailed("Video frame metadata differs from the explicit request.")
        }
        let sequence = VideoFrameSequence(rawURL: rawURL, width: video.width, height: video.height,
            frameCount: video.frameCount, fpsNumerator: video.frameRate.numerator,
            fpsDenominator: video.frameRate.denominator, sha256: digest)
        let (_, total) = try sequence.validatedByteCounts()
        guard try frame["byteCount"]?.requiredUInt64(context: "frame bytes") == UInt64(total) else {
            throw InferenceFailure.backendFailed("Video frame byte count is inconsistent.")
        }
        return sequence
    }

    static func sha256(_ data: Data) -> String { DChecksum.sha256(data) }
}
