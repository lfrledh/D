import Foundation

/// HUM1: original media and frame-based editing data, independent of inference and views.
public enum AudioContainer: String, Codable, Sendable { case wav, caf }
public enum AudioOrigin: String, Codable, Sendable { case importedFile, microphone, modelGenerated, programGenerated }
public struct AudioFormatInfo: Codable, Sendable, Equatable {
    public let container: AudioContainer
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    public let bitDepth: Int
    public let floatingPoint: Bool
    public init(container: AudioContainer, sampleRate: Double, channelCount: Int,
                frameCount: Int64, bitDepth: Int, floatingPoint: Bool) {
        self.container = container; self.sampleRate = sampleRate; self.channelCount = channelCount
        self.frameCount = frameCount; self.bitDepth = bitDepth; self.floatingPoint = floatingPoint
    }
}
public struct AudioAssetMetadata: Codable, Sendable, Equatable {
    public let format: AudioFormatInfo
    public let contentSHA256: String
    public let origin: AudioOrigin
    public init(format: AudioFormatInfo, contentSHA256: String, origin: AudioOrigin) {
        self.format = format; self.contentSHA256 = contentSHA256; self.origin = origin
    }
}
/// Half-open original-frame coordinates. Validation belongs to media/store admission.
public struct AudioFrameRange: Codable, Sendable, Equatable {
    public var startFrame: Int64
    public var endFrame: Int64
    public init(startFrame: Int64, endFrame: Int64) {
        self.startFrame = startFrame; self.endFrame = endFrame
    }
}
