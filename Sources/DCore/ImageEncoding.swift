import Foundation
import ImageIO

/// Single-frame encoding only. Callers own the raster, orientation, color
/// transform, alpha policy and post-encode checks.
public enum DImageEncoding {
    public enum Failure: Error { case destination, finalize }
    public static func encode(_ image: CGImage, type: String, quality: Double? = nil) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw Failure.destination
        }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(writer, image, options)
        guard CGImageDestinationFinalize(writer) else { throw Failure.finalize }
        return data as Data
    }
}
