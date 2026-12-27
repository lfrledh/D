import DCore
import DDocuments
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImportedStillImage {
    /// Bounded routing hint for mixed destination ports, never used for admission.
    public static func hasImageHeader(at source: URL) -> Bool {
        guard source.isFileURL, !source.path.utf8.contains(0) else { return false }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        var header = [UInt8](repeating: 0, count: 16_384)
        let count = header.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        return count > 0 && isImage(Data(header.prefix(count)))
    }

    /// Content routing only. A positive probe does not validate the image.
    /// Publication requires admission of the complete frozen snapshot.
    public static func isImage(_ data: Data) -> Bool {
        if PNGImageCodec().matchesSignature(data) || JPEGImageCodec().matchesSignature(data)
            || data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8)
            || data.starts(with: [0x49, 0x49, 42, 0]) || data.starts(with: [0x4d, 0x4d, 0, 42])
            || (data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8)) {
            return true
        }
        if let brand = majorBrand(data),
           ["heic", "heix", "mif1", "avif"].contains(brand) || sequenceBrands.contains(brand) {
            return true
        }
        return sourceAndType(data.prefix(probeBytes)) != nil
    }

    package static let probeBytes = 64 * 1_024
    package static let unreadable = DIssue("rc.image.unreadable", code: "rc.image.unreadable")
    public static let maximumBytes = ImageReferencePixels.maximumInputBytes
    public static let byteLimit = DIssue("rc.image.bytes", code: "rc.image.bytes",
        arguments: ["limit": "\(ImageReferencePixels.maximumInputBytes / 1_048_576) MiB"])
    private static let animated = DIssue("rc.image.animated", code: "rc.image.animated")
    private static let dimensions = DIssue("rc.image.dimensions", code: "rc.image.dimensions")
    private static let sequenceBrands = ["avis", "hevc", "hevx", "msf1"]

    // Only for diagnosing a file whose content could not be identified.
    package static func hasImageExtension(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    private static func majorBrand(_ data: Data) -> String? {
        guard data.count >= 12, data.dropFirst(4).starts(with: "ftyp".utf8) else { return nil }
        return String(bytes: data.dropFirst(8).prefix(4), encoding: .ascii)
    }

    private static func sourceAndType(_ data: Data) -> (CGImageSource, String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              type != UTType.pdf.identifier,
              UTType(type)?.conforms(to: .image) == true || ["org.webmproject.webp", "public.avif"].contains(type)
        else { return nil }
        return (source, type)
    }

    private static func formatName(_ identifier: String) -> String {
        switch identifier {
        case UTType.tiff.identifier: "TIFF"
        case UTType.bmp.identifier: "BMP"
        case UTType.gif.identifier: "GIF"
        case "org.webmproject.webp": "WebP"
        case "public.avif": "AVIF"
        default: UTType(identifier)?.preferredFilenameExtension?.uppercased() ?? identifier
        }
    }

    private static func original(_ data: Data, type: String) throws -> WorkflowImageProduct {
        let metadata = try ImageReferencePixels.originalImageMetadata(data, mediaType: type)
        guard let width = metadata.width, let height = metadata.height else { throw unreadable }
        // Includes strict PNG scanline validation without a full-size
        // second raster for large camera originals.
        do {
            _ = try ImageReferencePixels.videoThumbnail(data, mediaType: type, width: width,
                                                       height: height, maxPixelSize: 256)
        } catch ImageReferencePixelsError.unsupportedColor {
            // A valid HDR declaration can prevent video normalization. Check
            // decodability without assigning a color profile to the original.
            guard type == "image/png", metadata.colorSpace == nil,
                  let (source, _) = sourceAndType(data),
                  CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 256,
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) != nil,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw unreadable }
        }
        return .init(data: data, mediaType: type, metadata: metadata, details: [:])
    }

    package static func prepare(_ data: Data) throws -> WorkflowImageProduct {
        try Task.checkCancellation()
        guard data.count <= ImageReferencePixels.maximumInputBytes else { throw byteLimit }
        // Some ImageIO readers expose only a still preview of a sequence.
        let brand = majorBrand(data)
        if let brand, sequenceBrands.contains(brand) {
            throw animated
        }
        if data.count >= 21, data.starts(with: "RIFF".utf8),
           data.dropFirst(8).starts(with: "WEBPVP8X".utf8), data[data.startIndex + 20] & 2 != 0 {
            throw animated
        }
        do {
            if brand != "avif", let type = ImageReferencePixels.mediaType(of: data) {
                return try original(data, type: type)
            }
            guard let (source, identifier) = sourceAndType(data) else { throw unreadable }
            let count = CGImageSourceGetCount(source)
            guard count <= 1 else { throw animated }
            guard count == 1, CGImageSourceGetStatus(source) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int else { throw unreadable }
            try ImageReferencePixels.checkPixelCount(width: width, height: height)
            let orientation = properties[kCGImagePropertyOrientation as String] as? Int ?? 1
            guard (1...8).contains(orientation) else { throw unreadable }

            let png = try WorkflowImageProcessor.importPNG(source, width: width, height: height, orientation: orientation)
            try Task.checkCancellation()
            guard png.count <= ImageReferencePixels.maximumInputBytes else { throw byteLimit }
            // Publication checks the encoded PNG against these displayed dimensions.
            let metadata = MediaMetadata(width: orientation >= 5 ? height : width,
                                         height: orientation >= 5 ? width : height)
            let format = brand == "avif" ? "AVIF" : formatName(identifier)
            return .init(data: png, mediaType: "image/png", metadata: metadata,
                         details: ["convertedFromImageFormat": format])
        } catch ImageReferencePixelsError.animated {
            throw animated
        } catch ImageReferencePixelsError.dimensionsTooLarge {
            throw dimensions
        } catch ImageReferencePixelsError.resourceLimitExceeded {
            // The PNG reader also limits ancillary chunks. Do not tell users
            // to shrink an otherwise small raster with excessive metadata.
            if PNGImageCodec().matchesSignature(data), data.count >= 24 {
                let width = data.dropFirst(16).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                let height = data.dropFirst(20).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                if (try? ImageReferencePixels.checkPixelCount(width: width, height: height)) != nil {
                    throw unreadable
                }
            }
            throw dimensions
        } catch ImageReferencePixelsError.unsupportedFormat {
            if hasAnimationControl(data) { throw animated }
            throw unreadable
        } catch ImageReferencePixelsError.invalid {
            if brand != nil, let (source, _) = sourceAndType(data), CGImageSourceGetCount(source) > 1 { throw animated }
            throw unreadable
        } catch is ImageReferencePixelsError {
            throw unreadable
        } catch is WorkflowImageProcessorError {
            throw unreadable
        }
    }

    // APNG control can be present even when ImageIO reports just one frame.
    // Read chunk boundaries, never search compressed bytes for text.
    private static func hasAnimationControl(_ data: Data) -> Bool {
        guard PNGImageCodec().matchesSignature(data) else { return false }
        var chunks = data.dropFirst(8)
        while chunks.count >= 12 {
            let length = chunks.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard length <= chunks.count - 12 else { return false }
            if chunks.dropFirst(4).starts(with: "acTL".utf8) { return true }
            if chunks.dropFirst(4).starts(with: "IDAT".utf8) { return false }
            chunks = chunks.dropFirst(length + 12)
        }
        return false
    }
}
