import Foundation

/// Unknown properties stay nil. A decoded preview must never redefine the original's metadata.
public struct MediaMetadata: Codable, Sendable, Equatable {
    public var width: Int?
    public var height: Int?
    public var bitDepth: Int?
    public var colorSpace: String?
    public var audio: AudioAssetMetadata?
    public var video: VideoAssetMetadata?
    public var imageContentSHA256: String?
    public var pitch: PitchAssetMetadata?

    public init(width: Int? = nil, height: Int? = nil, bitDepth: Int? = nil,
                colorSpace: String? = nil, audio: AudioAssetMetadata? = nil, video: VideoAssetMetadata? = nil,
                imageContentSHA256: String? = nil, pitch: PitchAssetMetadata? = nil) {
        self.width = width
        self.height = height
        self.bitDepth = bitDepth
        self.colorSpace = colorSpace
        self.audio = audio
        self.video = video
        self.imageContentSHA256 = imageContentSHA256
        self.pitch = pitch
    }

    private enum CodingKeys: String, CodingKey { case width, height, bitDepth, colorSpace, audio, video, imageContentSHA256, pitch }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        width = try values.decodeIfPresent(Int.self, forKey: .width)
        height = try values.decodeIfPresent(Int.self, forKey: .height)
        bitDepth = try values.decodeIfPresent(Int.self, forKey: .bitDepth)
        colorSpace = try values.decodeIfPresent(String.self, forKey: .colorSpace)
        audio = try values.decodeIfPresent(AudioAssetMetadata.self, forKey: .audio)
        video = try values.decodeIfPresent(VideoAssetMetadata.self, forKey: .video)
        imageContentSHA256 = try values.decodeIfPresent(String.self, forKey: .imageContentSHA256)
        pitch = try values.decodeIfPresent(PitchAssetMetadata.self, forKey: .pitch)
    }
}
