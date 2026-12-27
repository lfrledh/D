import DCore
import DDocuments
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

public struct ImageReferenceFit: Sendable, Equatable {
    public let sourceWidth: Int
    public let sourceHeight: Int
    package let scaledWidth: Int
    package let scaledHeight: Int
    public let width: Int
    public let height: Int

    public var wasScaled: Bool { sourceWidth != scaledWidth || sourceHeight != scaledHeight }
    public var wasCropped: Bool { scaledWidth != width || scaledHeight != height }
    public var wasAdjusted: Bool { wasScaled || wasCropped }

    package static func plan(width: Int, height: Int, autoFit: Bool, quick: Bool) throws -> Self {
        let shorter = min(width, height), longer = max(width, height)
        guard shorter >= 256 else { throw ImageReferencePixelsError.tooSmall(width, height) }
        let scaledShorter = longer > 2_048 ? (shorter * 2_048 + longer / 2) / longer : shorter
        guard scaledShorter >= 256 else { throw ImageReferencePixelsError.tooNarrow(width, height) }
        if !autoFit, longer > 2_048 || !width.isMultiple(of: 32) || !height.isMultiple(of: 32) {
            throw ImageReferencePixelsError.unsupportedDimensions(width, height, quick: quick)
        }
        let scaledWidth = width == longer ? min(2_048, longer) : scaledShorter
        let scaledHeight = height == longer ? min(2_048, longer) : scaledShorter
        return .init(sourceWidth: width, sourceHeight: height, scaledWidth: scaledWidth, scaledHeight: scaledHeight,
                     width: scaledWidth / 32 * 32, height: scaledHeight / 32 * 32)
    }

    private static func prefix(_ index: Int) -> String { "image.reference.\(index)." }

    package static func record(_ fits: [Self]) -> [String: String] {
        guard !fits.isEmpty else { return [:] }
        var result = ["image.reference.count": String(fits.count)]
        for (offset, fit) in fits.enumerated() {
            let prefix = prefix(offset + 1)
            for (key, value) in fit.dimensionArguments {
                result[prefix + key] = value
            }
            result[prefix + "scaled"] = String(fit.wasScaled)
            result[prefix + "cropped"] = String(fit.wasCropped)
        }
        return result
    }

    public static func adjustments(in record: [String: String]) -> [[String: String]] {
        guard let count = record["image.reference.count"].flatMap(Int.init), count > 0, count <= record.count / 6 else { return [] }
        return (1...count).compactMap { index in
            let prefix = prefix(index)
            guard record[prefix + "scaled"] == "true" || record[prefix + "cropped"] == "true" else { return nil }
            var arguments = ["index": String(index)]
            for key in ["sourceWidth", "sourceHeight", "width", "height"] {
                guard let value = record[prefix + key].flatMap(Int.init), value > 0 else { return nil }
                arguments[key] = String(value)
            }
            return arguments
        }
    }

    private var dimensionArguments: [String: String] {
        ["sourceWidth": String(sourceWidth), "sourceHeight": String(sourceHeight),
         "width": String(width), "height": String(height)]
    }
}

public struct ImageReferencePixels: Sendable {
    package static let maximumInputBytes = 64 * 1_024 * 1_024
    private static let maximumPixelCount = 100_000_000

    public let width: Int
    public let height: Int
    public let rgb: Data
    public let sourceSHA256: String

    public static func decodePNG(_ data: Data) throws -> Self {
        try decode(data, mediaType: "image/png")
    }

    public static func decode(_ data: Data, mediaType: String, autoFit: Bool = false, quick: Bool = false) throws -> Self {
        try prepare(data, mediaType: mediaType, autoFit: autoFit, quick: quick).pixels
    }

    package static func inspect(_ data: Data, mediaType: String, autoFit: Bool, quick: Bool) throws -> ImageReferenceFit {
        try admitted(data, mediaType: mediaType, autoFit: autoFit, quick: quick).fit
    }

    package static func prepare(_ data: Data, mediaType: String, autoFit: Bool, quick: Bool)
        throws -> (pixels: Self, fit: ImageReferenceFit) {
        let (original, originalSource, fit) = try admitted(data, mediaType: mediaType, autoFit: autoFit,
                                                           quick: quick, collectPNGScanlines: true)
        let container: ReferenceImageContainer, source: CGImageSource
        if mediaType == "image/heic" {
            // Plan in displayed source coordinates first. Decode only up to the planned
            // long edge, then center-crop the upright sRGB raster using the same fit.
            let product = try WorkflowImageProcessor.videoFrame(data, mediaType: mediaType,
                metadata: .init(width: original.width, height: original.height),
                targetWidth: fit.scaledWidth, targetHeight: fit.scaledHeight)
            (container, source, _) = try imageSource(product.data, mediaType: "image/png", collectPNGScanlines: true)
        } else {
            (container, source) = (original, originalSource)
        }
        try container.pngScanlines?.validate()
        try Task.checkCancellation()
        guard var image = CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            image.width == container.width, image.height == container.height else {
            throw ImageReferencePixelsError.decodeFailed
        }
        let srgb = try colorSpace(CGColorSpace(name: CGColorSpace.sRGB))
        try tagUnprofiled(&image, hasColorDescription: container.hasColorDescription, srgb: srgb)
        let rgb = try render(image, orientation: container.orientation, fit: fit, srgb: srgb)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (.init(width: fit.width, height: fit.height, rgb: rgb, sourceSHA256: digest), fit)
    }

    private static func tagUnprofiled(_ image: inout CGImage, hasColorDescription: Bool, srgb: CGColorSpace) throws {
        if !hasColorDescription {
            // Indexed and CMYK images retain their channel interpretation. ImageIO's
            // CMYK conversion supplies RGB values for an unprofiled four-channel JPEG.
            switch image.colorSpace?.model {
            case .rgb:
                guard let tagged = image.copy(colorSpace: srgb) else { throw ImageReferencePixelsError.unsupportedColor }
                image = tagged
            case .monochrome:
                let gray = try colorSpace(CGColorSpace(iccData: sRGBGrayProfile as CFData))
                guard let tagged = image.copy(colorSpace: gray) else { throw ImageReferencePixelsError.unsupportedColor }
                image = tagged
            default: break
            }
        }
    }

    package static func checkPixelCount(width: Int, height: Int) throws {
        guard width > 0, height > 0 else { throw ImageReferencePixelsError.invalid }
        guard width <= maximumPixelCount / height else { throw ImageReferencePixelsError.dimensionsTooLarge }
    }

    package static func mediaType(of data: Data) -> String? {
        if data.starts(with: ReferencePNG.signature) { return "image/png" }
        if data.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if data.count >= 12, data.count <= maximumInputBytes,
           data.dropFirst(4).starts(with: "ftyp".utf8),
           let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           CGImageSourceGetType(source) as String? == UTType.heic.identifier { return "image/heic" }
        return nil
    }

    /// Original assets retain their stored dimensions and are admitted without decoding pixels.
    package static func originalImageMetadata(_ data: Data, mediaType: String) throws -> MediaMetadata {
        let (container, _, properties) = try imageSource(data, mediaType: mediaType, originalAttributes: true)
        return .init(width: container.width, height: container.height,
                     bitDepth: properties[kCGImagePropertyDepth as String] as? Int,
                     colorSpace: container.preservesColorDescription ? properties[kCGImagePropertyProfileName as String] as? String : nil)
    }

    private static func imageSource(_ data: Data, mediaType: String, collectPNGScanlines: Bool = false,
                                    originalAttributes: Bool = false)
        throws -> (ReferenceImageContainer, CGImageSource, [String: Any]) {
        guard data.count <= maximumInputBytes else { throw ImageReferencePixelsError.inputTooLarge }
        let bytes = Data(data)
        guard let actualType = Self.mediaType(of: bytes) else { throw ImageReferencePixelsError.unsupportedFormat }
        guard actualType == mediaType else { throw ImageReferencePixelsError.formatMismatch }
        if actualType == "image/heic" {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(bytes as CFData, options) else {
                throw ImageReferencePixelsError.invalid
            }
            let count = CGImageSourceGetCount(source)
            guard count <= 1 else { throw ImageReferencePixelsError.animated }
            guard count == 1, CGImageSourceGetStatus(source) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int else {
                throw ImageReferencePixelsError.invalid
            }
            try checkPixelCount(width: width, height: height)
            let orientation = properties[kCGImagePropertyOrientation as String] as? Int ?? 1
            guard (1...8).contains(orientation) else { throw ImageReferencePixelsError.invalid }
            return (.init(width: width, height: height, orientation: orientation,
                          hasColorDescription: true, sanitized: bytes), source, properties)
        }
        let png = actualType == "image/png"
        let type = png ? "public.png" : "public.jpeg"
        let container = try png
            ? ReferencePNG.validate(bytes, collectScanlines: collectPNGScanlines, originalAttributes: originalAttributes)
            : ReferenceJPEG.validate(bytes)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(container.sanitized as CFData, options),
              (CGImageSourceGetType(source) as String?) == type else { throw ImageReferencePixelsError.invalid }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw ImageReferencePixelsError.invalid }
        guard count == 1 else { throw ImageReferencePixelsError.animated }
        guard CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
              properties[kCGImagePropertyPixelWidth as String] as? Int == container.width,
              properties[kCGImagePropertyPixelHeight as String] as? Int == container.height else {
            throw ImageReferencePixelsError.invalid
        }
        return (container, source, properties)
    }

    /// PNG/JPEG validation strips EXIF before ImageIO. Apply the saved orientation
    /// once, after scaling, including for PNG eXIf that ImageIO may not expose.
    package static func videoThumbnail(_ data: Data, mediaType: String, width: Int, height: Int,
                               maxPixelSize: Int) throws -> (image: CGImage, orientation: Int) {
        let (container, source, _) = try imageSource(data, mediaType: mediaType,
            collectPNGScanlines: true, originalAttributes: true)
        guard container.width == width, container.height == height else { throw ImageReferencePixelsError.formatMismatch }
        guard container.preservesColorDescription else { throw ImageReferencePixelsError.unsupportedColor }
        try container.pngScanlines?.validate()
        try Task.checkCancellation()
        let limit = min(maxPixelSize, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(image.width, image.height) == limit,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) > 0 else {
            throw ImageReferencePixelsError.decodeFailed
        }
        try tagUnprofiled(&image, hasColorDescription: container.hasColorDescription,
                          srgb: colorSpace(CGColorSpace(name: CGColorSpace.sRGB)))
        return (image, container.orientation)
    }

    private static func admitted(_ data: Data, mediaType: String, autoFit: Bool, quick: Bool,
                                 collectPNGScanlines: Bool = false)
        throws -> (ReferenceImageContainer, CGImageSource, fit: ImageReferenceFit) {
        let (container, source, _) = try imageSource(data, mediaType: mediaType, collectPNGScanlines: collectPNGScanlines)
        let swapped = (5...8).contains(container.orientation)
        let fit = try ImageReferenceFit.plan(width: swapped ? container.height : container.width,
            height: swapped ? container.width : container.height, autoFit: autoFit, quick: quick)
        return (container, source, fit)
    }

    private static func colorSpace(_ value: CGColorSpace?) throws -> CGColorSpace {
        guard let value else { throw ImageReferencePixelsError.unsupportedColor }
        return value
    }

    package static func orientationTransform(_ orientation: Int, image: CGImage) -> CGAffineTransform {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        // EXIF describes a top-left raster. CGContext's image coordinates start at the bottom left.
        return switch orientation {
        case 2: .init(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: .init(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: .init(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: .init(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: .init(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: .identity
        }
    }

    private static func render(_ image: CGImage, orientation: Int, fit: ImageReferenceFit, srgb: CGColorSpace) throws -> Data {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let transform = orientationTransform(orientation, image: image)
        let pixelCount = fit.width * fit.height
        var rgba = [UInt8](repeating: 255, count: pixelCount * 4)
        let bitmap = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = rgba.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress, width: fit.width, height: fit.height,
                bitsPerComponent: 8, bytesPerRow: fit.width * 4, space: srgb, bitmapInfo: bitmap) else { return false }
            context.setBlendMode(.normal)
            context.interpolationQuality = fit.wasScaled ? .high : .none
            let excessHeight = fit.scaledHeight - fit.height
            context.translateBy(x: -CGFloat((fit.scaledWidth - fit.width) / 2),
                                y: -CGFloat(excessHeight - excessHeight / 2))
            // A normalized thumbnail may already include scaling and rotation.
            let swapped = (5...8).contains(orientation)
            context.scaleBy(x: CGFloat(fit.scaledWidth) / (swapped ? h : w),
                            y: CGFloat(fit.scaledHeight) / (swapped ? w : h))
            context.concatenate(transform)
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw ImageReferencePixelsError.decodeFailed }
        var rgb = Data(count: pixelCount * 3)
        rgb.withUnsafeMutableBytes { storage in
            let bytes = storage.bindMemory(to: UInt8.self)
            for pixel in 0..<pixelCount {
                bytes[pixel * 3] = rgba[pixel * 4]
                bytes[pixel * 3 + 1] = rgba[pixel * 4 + 1]
                bytes[pixel * 3 + 2] = rgba[pixel * 4 + 2]
            }
        }
        return rgb
    }

    // ICC v4 monochrome input profile with a D50 white point and the sRGB
    // piecewise transfer curve. Untagged gray samples use sRGB's tone response.
    fileprivate static let sRGBGrayProfile: Data = {
        func word(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        func fixed(_ value: Double) -> Data {
            word(UInt32(bitPattern: Int32((value * 65_536).rounded())))
        }
        let white = fixed(0.9642) + fixed(1) + fixed(0.8249)
        let xyz = Data("XYZ ".utf8) + word(0) + white
        var curve = Data("para".utf8) + word(0) + word(3 << 16)
        for value in [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045] { curve += fixed(value) }
        func description(_ text: String) -> Data {
            let bytes = Data(text.utf8.flatMap { [0, $0] })
            return Data("mluc".utf8) + word(0) + word(1) + word(12) + Data("enUS".utf8)
                + word(UInt32(bytes.count)) + word(28) + bytes
        }
        let tags = [("wtpt", xyz), ("kTRC", curve), ("desc", description("sRGB Gray")),
                    ("cprt", description("D"))]
        var offset = 132 + tags.count * 12
        var table = word(UInt32(tags.count)), payload = Data()
        for (name, tag) in tags {
            table += Data(name.utf8) + word(UInt32(offset)) + word(UInt32(tag.count))
            let padding = (4 - tag.count % 4) % 4
            payload += tag + Data(repeating: 0, count: padding)
            offset += tag.count + padding
        }
        var header = word(UInt32(offset)) + word(0) + word(0x0430_0000) + Data("scnrGRAYXYZ ".utf8)
        header += Data([0x07, 0xe8, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0]) + Data("acspAPPL".utf8)
        header += Data(repeating: 0, count: 24) + white + Data(repeating: 0, count: 48)
        return header + table + payload
    }()
}

public enum ImageReferencePixelsError: Error, Equatable, LocalizedError, Sendable {
    case inputTooLarge
    case dimensionsTooLarge
    case animated
    case resourceLimitExceeded
    case invalid
    case unsupportedFormat
    case unsupportedDimensions(Int, Int, quick: Bool)
    case tooSmall(Int, Int)
    case tooNarrow(Int, Int)
    case unsupportedColor
    case decodeFailed
    case formatMismatch

    public var presentation: DIssue {
        let code: String
        var arguments: [String: String] = [:]
        switch self {
        case .inputTooLarge:
            code = "rc.image.bytes"
            arguments["limit"] = "\(ImageReferencePixels.maximumInputBytes / 1_048_576) MiB"
        case .dimensionsTooLarge: code = "rc.image.dimensions"
        case .animated: code = "rc.image.animated"
        case .resourceLimitExceeded: code = "image.reference.resourceLimitExceeded"
        case .invalid, .unsupportedFormat, .decodeFailed: code = "rc.image.unreadable"
        case .unsupportedDimensions(let width, let height, let quick):
            code = quick ? "image.reference.unsupportedDimensionsQuick" : "image.reference.unsupportedDimensions"
            arguments = ["width": String(width), "height": String(height)]
        case .tooSmall(let width, let height):
            code = "image.reference.tooSmall"
            arguments = ["width": String(width), "height": String(height)]
        case .tooNarrow(let width, let height):
            code = "image.reference.tooNarrow"
            arguments = ["width": String(width), "height": String(height)]
        case .unsupportedColor: code = "image.reference.unsupportedColor"
        case .formatMismatch: code = "image.reference.formatMismatch"
        }
        return .init(localizedDescription, code: code, arguments: arguments)
    }

    public var errorDescription: String? {
        switch self {
        case .inputTooLarge: "这张图片太大，最大 64 MiB。"
        case .dimensionsTooLarge: "这张图片的尺寸太大。先缩小，再拖进来。"
        case .animated: "动图不能直接用。先存成一张静态图，再拖进来。"
        case .resourceLimitExceeded: "参考图的数据量超出安全处理范围。请换一张图片，或先在其他应用中另存一份。"
        case .invalid, .unsupportedFormat, .decodeFailed: "这张图片读不出来。"
        case .unsupportedDimensions(let width, let height, let quick):
            "参考图尺寸不符合要求（\(width)×\(height)）：宽、高都需在 256–2048 像素之间，且为 32 的倍数。可以先裁剪或缩放这张图；也可以打开"
            + (quick ? "图像参数里的" : "此节点的")
            + "“自动调整参考图尺寸”，由 D 等比缩小并居中裁切，原图不变。"
            + (quick ? "" : "\n也可以在前面接一个“调整图像尺寸”节点。")
        case .tooSmall(let width, let height): "参考图太小（\(width)×\(height)）。短边至少需要 256 像素。"
        case .tooNarrow(let width, let height): "参考图的长宽比太悬殊（\(width)×\(height)），缩小后短边不足 256 像素。请先裁剪。"
        case .unsupportedColor: "无法把参考图的颜色转换为 sRGB。请在其他应用中另存为 sRGB 的 PNG 或 JPEG。"
        case .formatMismatch: "参考图的文件内容与项目记录的格式不一致。未做任何更改。"
        }
    }
}

private struct ReferenceImageContainer {
    let width: Int
    let height: Int
    let orientation: Int
    let hasColorDescription: Bool
    let sanitized: Data
    var preservesColorDescription = true
    var pngScanlines: ReferencePNG.Scanlines? = nil
}

private enum ReferencePNG {
    static let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
    static let maximumInputBytes = 64 * 1_024 * 1_024
    static let maximumIDATBytes = 32 * 1_024 * 1_024
    static let maximumMetadataBytes = 2 * 1_024 * 1_024
    static let maximumInflatedMetadataBytes = 1 * 1_024 * 1_024
    static let maximumICCBytes = 4 * 1_024 * 1_024
    static let maximumChunks = 4_096
    private static let defaultSRGBChunk = Data([0, 0, 0, 1, 115, 82, 71, 66, 0, 174, 206, 28, 233])

    private enum CodingColor {
        case sRGB
        case displayP3
    }

    static func validate(_ input: Data, collectScanlines: Bool, originalAttributes: Bool) throws -> ReferenceImageContainer {
        let idatLimit = originalAttributes ? maximumInputBytes : maximumIDATBytes
        var offset = signature.count
        var chunkCount = 0
        var width = 0, height = 0, channels = 0
        var bitDepth: UInt8 = 0, colorType: UInt8 = 0, interlace: UInt8 = 0
        var orientation: Int?
        var sawEnd = false
        var finishedIDAT = false
        var idat = Data()
        var idatBytes = 0, metadataBytes = 0, inflatedMetadataBytes = 0
        var header: Data?, endChunk: Data?, palette: Data?, transparency: Data?
        var srgb: Data?, gamma: Data?, chromaticities: Data?, icc: Data?
        var codingColor: CodingColor?
        var sawCICP = false
        var unrepresentedColor = false
        var imageChunks: [Range<Int>] = []

        while offset < input.count {
            if chunkCount % 64 == 0 { try Task.checkCancellation() }
            guard chunkCount < maximumChunks else { throw ImageReferencePixelsError.resourceLimitExceeded }
            chunkCount += 1
            guard offset <= input.count - 12 else { throw ImageReferencePixelsError.invalid }
            let length = Int(try readUInt32(input, at: offset))
            guard length <= maximumInputBytes, offset <= input.count - 12 - length else {
                throw ImageReferencePixelsError.invalid
            }
            let typeBytes = input[(offset + 4)..<(offset + 8)]
            guard typeBytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
                  (input[offset + 6] & 0x20) == 0,
                  let type = String(data: typeBytes, encoding: .ascii) else {
                throw ImageReferencePixelsError.invalid
            }
            let payloadStart = offset + 8, payloadEnd = payloadStart + length
            let raw = offset..<(payloadEnd + 4)
            offset = raw.upperBound
            switch type {
            case "IDAT":
                guard idatBytes <= idatLimit - length else { throw ImageReferencePixelsError.resourceLimitExceeded }
                idatBytes += length
            case "IHDR":
                guard length == 13 else { throw ImageReferencePixelsError.invalid }
            case "IEND":
                guard length == 0 else { throw ImageReferencePixelsError.invalid }
            case "iCCP":
                guard length <= maximumMetadataBytes else { throw ImageReferencePixelsError.resourceLimitExceeded }
            case "cICP":
                guard length == 4 else { throw ImageReferencePixelsError.unsupportedColor }
            case "mDCV", "cLLI":
                guard originalAttributes, length == (type == "mDCV" ? 24 : 8) else {
                    throw ImageReferencePixelsError.unsupportedColor
                }
                try addMetadata(length, total: &metadataBytes)
                unrepresentedColor = true
            case "sRGB", "gAMA", "cHRM", "tRNS":
                guard length <= 256 else { throw ImageReferencePixelsError.invalid }
            default:
                try addMetadata(length, total: &metadataBytes)
            }
            let expectedCRC = try readUInt32(input, at: payloadEnd)
            guard crc32Value(input[(payloadStart - 4)..<payloadEnd]) == expectedCRC else {
                throw ImageReferencePixelsError.invalid
            }
            if type == "IDAT" {
                guard header != nil, !finishedIDAT, colorType != 3 || palette != nil else {
                    throw ImageReferencePixelsError.invalid
                }
                if collectScanlines { idat.append(input[payloadStart..<payloadEnd]) }
                imageChunks.append(raw)
                continue
            }

            let payload = Data(input[payloadStart..<payloadEnd])
            if type == "IHDR" {
                guard chunkCount == 1, payload.count == 13 else { throw ImageReferencePixelsError.invalid }
                width = Int(try readUInt32(payload, at: 0))
                height = Int(try readUInt32(payload, at: 4))
                try ImageReferencePixels.checkPixelCount(width: width, height: height)
                bitDepth = payload[8]
                colorType = payload[9]
                interlace = payload[12]
                let depths: [UInt8]
                switch colorType {
                case 0: channels = 1; depths = [1, 2, 4, 8, 16]
                case 2: channels = 3; depths = [8, 16]
                case 3: channels = 1; depths = [1, 2, 4, 8]
                case 4: channels = 2; depths = [8, 16]
                case 6: channels = 4; depths = [8, 16]
                default: throw ImageReferencePixelsError.unsupportedFormat
                }
                guard depths.contains(bitDepth), payload[10] == 0, payload[11] == 0, interlace <= 1 else {
                    throw ImageReferencePixelsError.unsupportedFormat
                }
                header = Data(input[raw])
                continue
            }
            guard header != nil else { throw ImageReferencePixelsError.invalid }
            if !imageChunks.isEmpty { finishedIDAT = true }
            switch type {
            case "IEND":
                guard idatBytes > 0, offset == input.count else { throw ImageReferencePixelsError.invalid }
                sawEnd = true
                endChunk = Data(input[raw])
            case "PLTE":
                guard !finishedIDAT, palette == nil, [2, 3, 6].contains(colorType),
                      (3...768).contains(length), length.isMultiple(of: 3),
                      colorType != 3 || length / 3 <= 1 << Int(bitDepth) else {
                    throw ImageReferencePixelsError.invalid
                }
                palette = Data(input[raw])
            case "tRNS":
                guard !finishedIDAT, transparency == nil else { throw ImageReferencePixelsError.invalid }
                let valid: Bool = switch colorType {
                case 0: length == 2
                case 2: length == 6
                case 3: palette.map { (1...(($0.count - 12) / 3)).contains(length) } ?? false
                default: false
                }
                guard valid else { throw ImageReferencePixelsError.invalid }
                transparency = Data(input[raw])
            case "sRGB":
                guard !finishedIDAT, srgb == nil,
                      length == 1, payload[0] <= 3 else { throw ImageReferencePixelsError.unsupportedColor }
                srgb = Data(input[raw])
            case "gAMA":
                guard !finishedIDAT, gamma == nil, length == 4,
                      try readUInt32(payload, at: 0) > 0 else { throw ImageReferencePixelsError.unsupportedColor }
                gamma = Data(input[raw])
            case "cHRM":
                guard !finishedIDAT, chromaticities == nil, length == 32 else {
                    throw ImageReferencePixelsError.unsupportedColor
                }
                chromaticities = Data(input[raw])
            case "iCCP":
                guard !finishedIDAT, icc == nil else {
                    throw ImageReferencePixelsError.unsupportedColor
                }
                try validateICC(payload, monochrome: colorType == 0 || colorType == 4)
                icc = Data(input[raw])
            case "cICP":
                guard !finishedIDAT, palette == nil, !sawCICP else {
                    throw ImageReferencePixelsError.unsupportedColor
                }
                sawCICP = true
                // PNG 3 §11.3.2.6 and H.273: primaries, transfer, RGB matrix, full range.
                switch Array(payload) {
                case [1, 13, 0, 1]: codingColor = .sRGB
                case [12, 13, 0, 1]: codingColor = .displayP3
                case _ where originalAttributes && payload[2] == 0 && payload[3] <= 1:
                    unrepresentedColor = true
                default: throw ImageReferencePixelsError.unsupportedColor
                }
            case "acTL", "fcTL", "fdAT":
                throw ImageReferencePixelsError.animated
            case "eXIf":
                guard orientation == nil else { throw ImageReferencePixelsError.invalid }
                orientation = try readOrientation(payload)
            case "zTXt":
                try addInflatedMetadata(try validateCompressedText(payload), total: &inflatedMetadataBytes)
            case "iTXt":
                try addInflatedMetadata(try validateInternationalText(payload), total: &inflatedMetadataBytes)
            case "tEXt":
                try validateKeyword(payload)
            default:
                if input[payloadStart - 4] & 0x20 == 0 { throw ImageReferencePixelsError.unsupportedFormat }
            }
        }

        guard sawEnd, let header, let endChunk else { throw ImageReferencePixelsError.invalid }
        if !sawCICP, srgb != nil {
            guard icc == nil else { throw ImageReferencePixelsError.unsupportedColor }
            if let gamma, try readUInt32(gamma, at: 8) != 45_455 { throw ImageReferencePixelsError.unsupportedColor }
            if let chromaticities, !isCanonicalSRGB(Data(chromaticities[8..<40])) {
                throw ImageReferencePixelsError.unsupportedColor
            }
        }

        let colorChunks: [Data]
        if let codingColor {
            // cICP takes precedence over fallback profiles. Give ImageIO only
            // the equivalent color space, including for indexed samples.
            colorChunks = [try codingColorChunk(codingColor, monochrome: colorType == 0 || colorType == 4)]
        } else {
            let declared = [srgb, icc, gamma, chromaticities].compactMap { $0 }
            // Label an unprofiled palette before ImageIO expands its samples.
            colorChunks = declared.isEmpty && colorType == 3 ? [defaultSRGBChunk] : declared
        }
        var sanitized = signature + header
        for chunk in colorChunks { sanitized.append(chunk) }
        for chunk in [colorType == 3 ? palette : nil, transparency] {
            if let chunk { sanitized.append(chunk) }
        }
        for chunk in imageChunks { sanitized.append(input[chunk]) }
        sanitized.append(endChunk)
        return .init(width: width, height: height, orientation: orientation ?? 1,
            hasColorDescription: !colorChunks.isEmpty, sanitized: sanitized,
            preservesColorDescription: !unrepresentedColor,
            pngScanlines: collectScanlines
                ? .init(compressed: idat, width: width, height: height,
                        bitsPerPixel: channels * Int(bitDepth), interlace: interlace)
                : nil)
    }

    private static func codingColorChunk(_ color: CodingColor, monochrome: Bool) throws -> Data {
        if color == .sRGB, !monochrome { return defaultSRGBChunk }

        let profile: Data
        let name: String
        if monochrome {
            // Both supported spaces use the same transfer curve and white point.
            profile = ImageReferencePixels.sRGBGrayProfile
            name = "sRGB Gray"
        } else {
            guard let icc = CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() else {
                throw ImageReferencePixelsError.unsupportedColor
            }
            profile = icc as Data
            name = "Display P3"
        }
        var capacity = compressBound(uLong(profile.count))
        var compressed = Data(count: Int(capacity))
        let status = profile.withUnsafeBytes { input in
            compressed.withUnsafeMutableBytes { output in
                compress2(output.bindMemory(to: Bytef.self).baseAddress, &capacity,
                          input.bindMemory(to: Bytef.self).baseAddress, uLong(input.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { throw ImageReferencePixelsError.unsupportedColor }
        compressed.count = Int(capacity)
        let payload = Data(name.utf8) + Data([0, 0]) + compressed
        let body = Data("iCCP".utf8) + payload
        let length = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) }
        let crc = withUnsafeBytes(of: crc32Value(body).bigEndian) { Data($0) }
        return length + body + crc
    }

    static func isCanonicalSRGB(_ data: Data) -> Bool {
        let expected: [UInt32] = [31_270, 32_900, 64_000, 33_000, 30_000, 60_000, 15_000, 6_000]
        return expected.enumerated().allSatisfy { index, value in
            (try? readUInt32(data, at: index * 4)) == value
        }
    }

    static func validateICC(_ payload: Data, monochrome: Bool) throws {
        guard payload.count <= maximumMetadataBytes,
              let separator = payload.firstIndex(of: 0), separator >= 1, separator <= 79,
              payload[..<separator].allSatisfy(validKeywordByte),
              separator + 2 <= payload.count, payload[separator + 1] == 0 else {
            throw ImageReferencePixelsError.unsupportedColor
        }
        let compressed = Data(payload[(separator + 2)...])
        guard !compressed.isEmpty else { throw ImageReferencePixelsError.invalid }
        let profile = try inflate(compressed, maximumOutput: maximumICCBytes, exactOutput: nil,
                                  limitError: .resourceLimitExceeded)
        guard profile.count >= 128,
              let space = CGColorSpace(iccData: profile as CFData),
              space.model == (monochrome ? .monochrome : .rgb) else {
            throw ImageReferencePixelsError.unsupportedColor
        }
    }

    struct Scanlines {
        let compressed: Data
        let width: Int
        let height: Int
        let bitsPerPixel: Int
        let interlace: UInt8

        func validate() throws {
            let passes = interlace == 0
                ? [(0, 0, 1, 1)]
                : [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
                   (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            var rows: [(bytes: Int, end: Int)] = []
            var expected = 0
            for (x, y, dx, dy) in passes where width > x && height > y {
                let columns = (width - x + dx - 1) / dx
                let count = (height - y + dy - 1) / dy
                let bytes = (columns * bitsPerPixel + 7) / 8 + 1
                expected += count * bytes
                rows.append((bytes, expected))
            }
            var pass = 0, nextFilter = 0
            try ReferencePNG.expand(compressed, maximumOutput: expected, exactOutput: expected, limitError: .invalid) { buffer, start in
                while nextFilter < start + buffer.count {
                    guard buffer[nextFilter - start] <= 4 else { throw ImageReferencePixelsError.invalid }
                    nextFilter += rows[pass].bytes
                    if nextFilter == rows[pass].end { pass += 1 }
                }
            }
        }
    }

    static func validateCompressedText(_ payload: Data) throws -> Int {
        guard let separator = payload.firstIndex(of: 0), separator >= 1, separator <= 79,
              payload[..<separator].allSatisfy(validKeywordByte),
              separator + 2 <= payload.count, payload[separator + 1] == 0 else {
            throw ImageReferencePixelsError.invalid
        }
        let compressed = Data(payload[(separator + 2)...])
        guard !compressed.isEmpty else { throw ImageReferencePixelsError.invalid }
        return try inflate(compressed, maximumOutput: maximumInflatedMetadataBytes,
                           exactOutput: nil, limitError: .resourceLimitExceeded).count
    }

    static func validateInternationalText(_ payload: Data) throws -> Int {
        guard let keywordEnd = payload.firstIndex(of: 0), keywordEnd >= 1, keywordEnd <= 79,
              payload[..<keywordEnd].allSatisfy(validKeywordByte),
              keywordEnd + 3 <= payload.count else { throw ImageReferencePixelsError.invalid }
        let flag = payload[keywordEnd + 1]
        guard flag <= 1, payload[keywordEnd + 2] == 0 else {
            throw ImageReferencePixelsError.invalid
        }
        let languageStart = keywordEnd + 3
        guard let languageEnd = payload[languageStart...].firstIndex(of: 0) else {
            throw ImageReferencePixelsError.invalid
        }
        let translatedStart = languageEnd + 1
        guard let translatedEnd = payload[translatedStart...].firstIndex(of: 0) else {
            throw ImageReferencePixelsError.invalid
        }
        if flag == 1 {
            let compressed = Data(payload[(translatedEnd + 1)...])
            guard !compressed.isEmpty else { throw ImageReferencePixelsError.invalid }
            return try inflate(compressed, maximumOutput: maximumInflatedMetadataBytes,
                               exactOutput: nil, limitError: .resourceLimitExceeded).count
        }
        return 0
    }

    static func validateKeyword(_ payload: Data) throws {
        guard let separator = payload.firstIndex(of: 0), separator >= 1, separator <= 79,
              payload[..<separator].allSatisfy(validKeywordByte) else {
            throw ImageReferencePixelsError.invalid
        }
    }

    static func readOrientation(_ payload: Data) throws -> Int {
        guard payload.count >= 8 else { throw ImageReferencePixelsError.invalid }
        let littleEndian: Bool
        if payload[0] == 0x49, payload[1] == 0x49 { littleEndian = true }
        else if payload[0] == 0x4d, payload[1] == 0x4d { littleEndian = false }
        else { throw ImageReferencePixelsError.invalid }
        guard try readTIFFUInt16(payload, at: 2, littleEndian: littleEndian) == 42 else {
            throw ImageReferencePixelsError.invalid
        }
        let ifdOffset = Int(try readTIFFUInt32(payload, at: 4, littleEndian: littleEndian))
        guard ifdOffset <= payload.count - 2 else { throw ImageReferencePixelsError.invalid }
        let count = Int(try readTIFFUInt16(payload, at: ifdOffset, littleEndian: littleEndian))
        guard count <= 4_096, ifdOffset + 2 <= payload.count - count * 12 - 4 else {
            throw ImageReferencePixelsError.invalid
        }
        var orientation: UInt16?
        for index in 0..<count {
            let entry = ifdOffset + 2 + index * 12
            guard try readTIFFUInt16(payload, at: entry, littleEndian: littleEndian) == 0x0112 else {
                continue
            }
            guard orientation == nil,
                  try readTIFFUInt16(payload, at: entry + 2, littleEndian: littleEndian) == 3,
                  try readTIFFUInt32(payload, at: entry + 4, littleEndian: littleEndian) == 1 else {
                throw ImageReferencePixelsError.invalid
            }
            let value = try readTIFFUInt16(payload, at: entry + 8, littleEndian: littleEndian)
            guard (1...8).contains(value) else { throw ImageReferencePixelsError.invalid }
            orientation = value
        }
        let nextIFDOffset = ifdOffset + 2 + count * 12
        let nextIFD = Int(try readTIFFUInt32(payload, at: nextIFDOffset, littleEndian: littleEndian))
        guard nextIFD == 0 || (8...(payload.count - 2)).contains(nextIFD) else {
            throw ImageReferencePixelsError.invalid
        }
        return Int(orientation ?? 1)
    }

    static func addMetadata(_ count: Int, total: inout Int) throws {
        guard count <= maximumMetadataBytes, total <= maximumMetadataBytes - count else {
            throw ImageReferencePixelsError.resourceLimitExceeded
        }
        total += count
    }

    static func addInflatedMetadata(_ count: Int, total: inout Int) throws {
        guard count <= maximumInflatedMetadataBytes,
              total <= maximumInflatedMetadataBytes - count else {
            throw ImageReferencePixelsError.resourceLimitExceeded
        }
        total += count
    }

    static func inflate(_ compressed: Data, maximumOutput: Int, exactOutput: Int?,
                        limitError: ImageReferencePixelsError) throws -> Data {
        var result = Data()
        try expand(compressed, maximumOutput: maximumOutput, exactOutput: exactOutput, limitError: limitError) {
            buffer, _ in result.append(contentsOf: buffer)
        }
        return result
    }

    private static func expand(_ compressed: Data, maximumOutput: Int, exactOutput: Int?,
                               limitError: ImageReferencePixelsError,
                               consume: (ArraySlice<UInt8>, Int) throws -> Void) throws {
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ImageReferencePixelsError.decodeFailed
        }
        defer { inflateEnd(&stream) }
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        try compressed.withUnsafeBytes { input in
            guard let base = input.bindMemory(to: UInt8.self).baseAddress else {
                throw ImageReferencePixelsError.invalid
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            while true {
                try Task.checkCancellation()
                let previousInput = stream.avail_in
                let status: Int32 = buffer.withUnsafeMutableBytes { output in
                    stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(output.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = buffer.count - Int(stream.avail_out)
                guard total <= maximumOutput - produced else { throw limitError }
                try consume(buffer.prefix(produced), total)
                total += produced
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0,
                          exactOutput == nil || total == exactOutput else {
                        throw ImageReferencePixelsError.invalid
                    }
                    return
                }
                guard status == Z_OK, produced > 0 || stream.avail_in < previousInput else {
                    throw ImageReferencePixelsError.invalid
                }
            }
        }
    }

    static func readUInt32(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= data.count - 4 else { throw ImageReferencePixelsError.invalid }
        return data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static func readTIFFUInt16(_ data: Data, at offset: Int, littleEndian: Bool) throws -> UInt16 {
        guard offset >= 0, offset <= data.count - 2 else { throw ImageReferencePixelsError.invalid }
        return littleEndian
            ? UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
            : UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    static func readTIFFUInt32(_ data: Data, at offset: Int, littleEndian: Bool) throws -> UInt32 {
        guard offset >= 0, offset <= data.count - 4 else { throw ImageReferencePixelsError.invalid }
        if littleEndian {
            return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
                | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
        }
        return UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }

    static func validKeywordByte(_ byte: UInt8) -> Bool {
        (32...126).contains(byte) || (161...255).contains(byte)
    }

    static func crc32Value(_ data: Data) -> UInt32 {
        data.withUnsafeBytes {
            UInt32(zlib.crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)))
        }
    }
}

private enum ReferenceJPEG {
    static func validate(_ input: Data) throws -> ReferenceImageContainer {
        var sanitized = Data([0xff, 0xd8])
        var cursor = 2, markers = 0, metadataBytes = 0
        var width = 0, height = 0, components = 0
        var orientation: Int?
        var sawScan = false
        var profileParts: [Int: Data] = [:]
        var profilePartCount: Int?

        while cursor < input.count {
            try Task.checkCancellation()
            guard markers < ReferencePNG.maximumChunks else { throw ImageReferencePixelsError.resourceLimitExceeded }
            markers += 1
            let markerStart = cursor
            guard input[cursor] == 0xff else { throw ImageReferencePixelsError.invalid }
            while cursor < input.count, input[cursor] == 0xff { cursor += 1 }
            guard cursor < input.count else { throw ImageReferencePixelsError.invalid }
            let marker = input[cursor]
            cursor += 1
            if marker == 0xd9 {
                guard sawScan, cursor == input.count else { throw ImageReferencePixelsError.invalid }
                if let count = profilePartCount {
                    guard profileParts.count == count else { throw ImageReferencePixelsError.unsupportedColor }
                    var profile = Data()
                    for index in 1...count {
                        guard let part = profileParts[index] else { throw ImageReferencePixelsError.unsupportedColor }
                        profile.append(part)
                    }
                    guard let space = CGColorSpace(iccData: profile as CFData),
                          space.numberOfComponents == components else { throw ImageReferencePixelsError.unsupportedColor }
                }
                sanitized.append(contentsOf: [0xff, 0xd9])
                return .init(width: width, height: height, orientation: orientation ?? 1,
                             hasColorDescription: profilePartCount != nil, sanitized: sanitized)
            }

            guard cursor <= input.count - 2 else { throw ImageReferencePixelsError.invalid }
            let length = Int(input[cursor]) << 8 | Int(input[cursor + 1])
            let start = cursor + 2
            guard length >= 2, cursor <= input.count - length else { throw ImageReferencePixelsError.invalid }
            cursor += length
            let payload = input[start..<cursor]
            var keep = true
            switch marker {
            case 0xc0, 0xc2:
                guard width == 0, payload.count >= 6, input[start] == 8 else {
                    throw ImageReferencePixelsError.unsupportedFormat
                }
                height = Int(input[start + 1]) << 8 | Int(input[start + 2])
                width = Int(input[start + 3]) << 8 | Int(input[start + 4])
                components = Int(input[start + 5])
                guard [1, 3, 4].contains(components), payload.count == 6 + 3 * components else {
                    throw ImageReferencePixelsError.unsupportedFormat
                }
                try ImageReferencePixels.checkPixelCount(width: width, height: height)
            case 0xc4, 0xdb, 0xdd:
                break // Huffman tables, quantization tables, restart interval.
            case 0xda:
                guard width != 0 else { throw ImageReferencePixelsError.invalid }
                sawScan = true
                cursor = try endOfScan(input, from: cursor)
            case 0xe0...0xef, 0xfe:
                try ReferencePNG.addMetadata(payload.count, total: &metadataBytes)
                keep = false
                if marker == 0xe1, payload.starts(with: Data("Exif\0\0".utf8)) {
                    guard orientation == nil else { throw ImageReferencePixelsError.invalid }
                    orientation = try ReferencePNG.readOrientation(Data(payload.dropFirst(6)))
                }
                if marker == 0xe2, payload.starts(with: Data("MPF\0".utf8)) {
                    throw ImageReferencePixelsError.unsupportedFormat
                }
                if marker == 0xe2, payload.starts(with: Data("ICC_PROFILE\0".utf8)) {
                    guard payload.count >= 14 else { throw ImageReferencePixelsError.unsupportedColor }
                    let part = Int(input[start + 12]), count = Int(input[start + 13])
                    guard part > 0, part <= count, profilePartCount == nil || profilePartCount == count,
                          profileParts[part] == nil else { throw ImageReferencePixelsError.unsupportedColor }
                    profilePartCount = count
                    profileParts[part] = Data(payload.dropFirst(14))
                    keep = true
                }
                // These bounded headers carry JPEG channel interpretation. Drop
                // JFIF thumbnails and Adobe extension bytes before passing to ImageIO.
                if marker == 0xe0, payload.count >= 14, payload.starts(with: Data("JFIF\0".utf8)) {
                    sanitized.append(contentsOf: [0xff, 0xe0, 0, 16])
                    sanitized.append(contentsOf: payload.prefix(12))
                    sanitized.append(contentsOf: [0, 0])
                }
                if marker == 0xee, payload.count >= 12, payload.starts(with: Data("Adobe".utf8)) {
                    sanitized.append(contentsOf: [0xff, 0xee, 0, 14])
                    sanitized.append(contentsOf: payload.prefix(12))
                }
            default:
                throw ImageReferencePixelsError.unsupportedFormat
            }
            if keep { sanitized.append(input[markerStart..<cursor]) }
        }
        throw ImageReferencePixelsError.invalid
    }

    private static func endOfScan(_ input: Data, from start: Int) throws -> Int {
        var position = start
        var nextCancellationCheck = position + 64 * 1_024
        while let marker = input[position...].firstIndex(of: 0xff) {
            if marker >= nextCancellationCheck {
                try Task.checkCancellation()
                nextCancellationCheck = marker + 64 * 1_024
            }
            position = marker + 1
            while position < input.count, input[position] == 0xff { position += 1 }
            guard position < input.count else { break }
            if input[position] != 0, !(0xd0...0xd7).contains(input[position]) { return marker }
            position += 1
        }
        throw ImageReferencePixelsError.invalid
    }
}
