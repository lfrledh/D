import DInference
import Foundation

/// Facts from the complete AAC-to-PCM pass. Time values are exact rational seconds.
public struct VideoAudioTrackMetadata: Codable, Sendable, Equatable {
    // Imported AAC can also be mono or 44.1 kHz. Generated tracks have an
    // additional per-recipe stereo + sample-rate contract below.
    package static func supportsAAC(rate: Int, channels: Int) -> Bool {
        [32_000, 44_100, 48_000].contains(rate) && (1...2).contains(channels)
    }

    public let codec: String
    public let sampleRate: Int
    public let channels: Int
    public let decodedSampleCount: Int64
    public let startNumerator: Int64
    public let startDenominator: Int32
    public let durationNumerator: Int64
    public let durationDenominator: Int32

    public init(codec: String, sampleRate: Int, channels: Int, decodedSampleCount: Int64,
                startNumerator: Int64, startDenominator: Int32,
                durationNumerator: Int64, durationDenominator: Int32) {
        self.codec = codec; self.sampleRate = sampleRate; self.channels = channels
        self.decodedSampleCount = decodedSampleCount
        self.startNumerator = startNumerator; self.startDenominator = startDenominator
        self.durationNumerator = durationNumerator; self.durationDenominator = durationDenominator
    }
}

/// A verified media file description, independent of players, models and project location.
public struct VideoAssetMetadata: Codable, Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let frameCount: Int
    public let frameRate: VideoFrameRate
    public let durationNumerator: Int64
    public let durationDenominator: Int32
    public let codec: String
    public let hasAudio: Bool
    public let audioTrack: VideoAudioTrackMetadata?
    public let byteCount: UInt64
    public let contentSHA256: String

    public init(width: Int, height: Int, frameCount: Int, frameRate: VideoFrameRate,
                durationNumerator: Int64, durationDenominator: Int32, codec: String,
                hasAudio: Bool, byteCount: UInt64, contentSHA256: String,
                audioTrack: VideoAudioTrackMetadata? = nil) {
        self.width = width; self.height = height; self.frameCount = frameCount
        self.frameRate = frameRate; self.durationNumerator = durationNumerator
        self.durationDenominator = durationDenominator; self.codec = codec; self.hasAudio = hasAudio
        self.audioTrack = audioTrack
        self.byteCount = byteCount; self.contentSHA256 = contentSHA256
    }
}
