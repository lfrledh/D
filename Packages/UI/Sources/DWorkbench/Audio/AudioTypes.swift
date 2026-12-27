import Foundation

public enum AudioInspectionPolicy: Sendable { case original, generated, aceGenerated, workflowOriginal }
public enum AudioLimits {
    public static let maximumBytes = 64 * 1024 * 1024
    public static let maximumSeconds: Double = 120
    public static let maximumGeneratedBytes = 256 * 1024 * 1024
    public static let maximumGeneratedSeconds: Double = 380
    public static let maximumWaveformBuckets = 1024
    public static let maximumClips = 64
    public static let maximumNameBytes = 256
    public static let maximumNoteBytes = 16 * 1024
}

extension AudioInspectionPolicy {
    var maximumBytes: Int {
        switch self {
        case .original: AudioLimits.maximumBytes
        case .generated, .aceGenerated, .workflowOriginal: AudioLimits.maximumGeneratedBytes
        }
    }

    var maximumSeconds: Double {
        switch self {
        case .original: AudioLimits.maximumSeconds
        case .generated: AudioLimits.maximumGeneratedSeconds
        case .aceGenerated: 602
        case .workflowOriginal: 600
        }
    }
}
public struct AudioClip: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var range: AudioFrameRange
    public var note: String
    public init(id: UUID = UUID(), name: String, range: AudioFrameRange, note: String = "") {
        self.id = id; self.name = name; self.range = range; self.note = note
    }
}
public struct AudioDraftDocument: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var revision: UInt64
    public var assetID: UUID
    public var clips: [AudioClip]
    public var selectedClipID: UUID?
    public var note: String
    public init(id: UUID, revision: UInt64 = 0, assetID: UUID, clips: [AudioClip] = [],
                selectedClipID: UUID? = nil, note: String = "") {
        self.id = id; self.revision = revision; self.assetID = assetID; self.clips = clips
        self.selectedClipID = selectedClipID; self.note = note
    }
}
public struct AudioCaptureReservation: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let relativePath: String
    public let name: String
    public let createdAt: Date
    public init(id: UUID, relativePath: String, name: String, createdAt: Date = Date()) {
        self.id = id; self.relativePath = relativePath; self.name = name; self.createdAt = createdAt
    }
}
/// Display-only extrema; do not modify or normalize the underlying recording.
public struct AudioPeak: Sendable, Equatable {
    public let minimum: Float
    public let maximum: Float
    public init(minimum: Float, maximum: Float) { self.minimum = minimum; self.maximum = maximum }
}
public struct AudioInspection: Sendable {
    public let format: DDocuments.AudioFormatInfo
    public let contentSHA256: String
    public let waveform: [AudioPeak]
    public init(format: DDocuments.AudioFormatInfo, contentSHA256: String, waveform: [AudioPeak]) {
        self.format = format; self.contentSHA256 = contentSHA256; self.waveform = waveform
    }
}
public enum AudioMediaError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedFormat, limitExceeded, invalidMedia(String, presentationCode: String? = nil, arguments: [String: String] = [:]), invalidRange, unavailable(String, presentationCode: String? = nil, arguments: [String: String] = [:]), io(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "暂不支持此音频；请选择 WAV 或 CAF 的 PCM 音频。"
        case .limitExceeded: "音频超出当前片段的容量、时长或格式限制。"
        case .invalidMedia(let reason, _, _): "音频无法完整读取：\(reason)"
        case .invalidRange: "片段范围超出原音频，原件未改变。"
        case .unavailable(let reason, _, _): "音频设备或操作不可用：\(reason)"
        case .io(let reason, _, _): "音频文件操作失败：\(reason)"
        }
    }

    var presentation: DIssue {
        switch self {
        case .invalidMedia(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.audio.invalidMedia", arguments: arguments)
        case .unavailable(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.audio.unavailable", arguments: arguments)
        case .io(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.audio.io", arguments: arguments)
        case .unsupportedFormat: return .init(localizedDescription, code: "media.audio.unsupportedFormat")
        case .limitExceeded: return .init(localizedDescription, code: "media.audio.limitExceeded")
        case .invalidRange: return .init(localizedDescription, code: "media.audio.invalidRange")
        }
    }
}

// Recording can fail in more than one cleanup step. Preserve each cause and its order.
func audioIssues(_ failures: [DIssue]) -> DIssue? {
    failures.reduce(nil) { previous, next in
        guard let previous else { return next }
        return DIssue(previous.reason + "；" + next.reason, code: "media.audio.multipleCauses",
            arguments: DIssue.causeArguments(for: previous).merging(
                DIssue.causeArguments(for: next, name: "additionalCause")) { _, value in value })
    }
}
func audioIssue(_ error: any Error) -> DIssue {
    DIssue.presentation(for: error) ?? DIssue(error.localizedDescription,
        code: "workflow.stepStatus.failed", arguments: ["domain": (error as NSError).domain,
                                                        "systemCode": String((error as NSError).code)])
}
