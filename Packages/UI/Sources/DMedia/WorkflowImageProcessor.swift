import DCore
import DDocuments
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct WorkflowImageProduct: Sendable, Equatable {
    public let data: Data
    public let mediaType: String
    public let metadata: MediaMetadata
    public let details: [String: String]

    public init(data: Data, mediaType: String, metadata: MediaMetadata,
                details: [String: String]) {
        self.data = data
        self.mediaType = mediaType
        self.metadata = metadata
        self.details = details
    }
}

public enum WorkflowImageProcessorError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedOperation(String)
    case invalidParameters(String, code: String? = nil, arguments: [String: String] = [:])
    case inputTooLarge
    case unsupportedFormat
    case ambiguousFormat
    case corruptImage
    case multipleImages
    case invalidDimensions
    case decodeFailed
    case encodeFailed
    case outputVerificationFailed

    public var presentation: DIssue {
        let suffix: String
        switch self {
        case .unsupportedOperation(let id): return .init(localizedDescription, code: "image.processing.unsupportedOperation", arguments: ["operation": id])
        case .invalidParameters(_, let code, let values): return .init(localizedDescription, code: code ?? "image.processing.invalidParameters", arguments: values)
        case .inputTooLarge: suffix = "inputTooLarge"
        case .unsupportedFormat: suffix = "unsupportedFormat"
        case .ambiguousFormat: suffix = "ambiguousFormat"
        case .corruptImage: suffix = "corruptImage"
        case .multipleImages: suffix = "multipleImages"
        case .invalidDimensions: suffix = "invalidDimensions"
        case .decodeFailed: suffix = "decodeFailed"
        case .encodeFailed: suffix = "encodeFailed"
        case .outputVerificationFailed: suffix = "outputVerificationFailed"
        }
        return .init(localizedDescription, code: "image.processing." + suffix)
    }

    public var errorDescription: String? {
        switch self {
        case .unsupportedOperation(let id): "不支持的图片操作：\(id)"
        case .invalidParameters(let reason, _, _): "图片操作参数无效：\(reason)"
        case .inputTooLarge: "图片数据超过 64 MiB 限制。"
        case .unsupportedFormat: "图片格式未登记或不受支持。"
        case .ambiguousFormat: "图片签名同时匹配多个已登记格式。"
        case .corruptImage: "图片已损坏或数据不完整。"
        case .multipleImages: "不支持多页或多帧图片。"
        case .invalidDimensions: "图片尺寸须为正数，单边不超过 8192，且总像素不超过 32 Mi。"
        case .decodeFailed: "图片像素无法完整解码。"
        case .encodeFailed: "图片无法编码。"
        case .outputVerificationFailed: "编码后的图片格式或尺寸校验失败。"
        }
    }
}

public enum WorkflowImageProcessor {
    // The standard UTIs are fixed even when Launch Services is unavailable.
    package static func mediaType(for identifier: String) -> String? {
        switch identifier {
        case UTType.png.identifier: "image/png"
        case UTType.jpeg.identifier: "image/jpeg"
        case UTType.heic.identifier: "image/heic"
        default: UTType(identifier)?.preferredMIMEType
        }
    }


    private static let maximumInputBytes = ImageReferencePixels.maximumInputBytes
    private static let maximumSide = 8_192
    private static let maximumPixels = 32 * 1_024 * 1_024

    // Preserve the oriented aspect ratio. The adapter owns stretch/cover and
    // validates the requested video dimensions separately from this raster.
    package static func videoFrame(_ data: Data, mediaType: String, metadata: MediaMetadata,
                           targetWidth: Int, targetHeight: Int) throws -> WorkflowImageProduct {
        guard let width = metadata.width, let height = metadata.height,
              width > 0, height > 0, targetWidth > 0, targetHeight > 0 else { throw ImageReferencePixelsError.invalid }
        let (image, orientation) = try ImageReferencePixels.videoThumbnail(data, mediaType: mediaType,
            width: width, height: height, maxPixelSize: thumbnailLimit(width: width, height: height,
                target: max(targetWidth, targetHeight)))
        try Task.checkCancellation()
        let swapped = orientation >= 5
        let w = swapped ? image.height : image.width
        let h = swapped ? image.width : image.height
        let normalized = try render(width: w, height: h, opaque: true) { context in
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.concatenate(ImageReferencePixels.orientationTransform(orientation, image: image))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let png = PNGImageCodec()
        let bytes = try png.encode(normalized, options: png.encodingOptions(quality: nil, background: nil))
        let inspection = try verify(bytes, expectedCodec: png, expectedWidth: w, expectedHeight: h)
        return product(bytes, inspection: inspection, details: [
            "originalFormat": mediaType, "originalOrientation": String(orientation),
            "originalColorSpace": metadata.colorSpace ?? "unknown",
            "sourceWidth": String(width), "sourceHeight": String(height),
            "normalizedOrientation": "1", "normalizedColorSpace": "sRGB-8-bit",
            "width": String(w), "height": String(h), "outputEncoding": "png",
            "backgroundPolicy": "white", "alpha": hasAlpha(image) ? "removed" : "opaque",
            "converted": "true",
        ])
    }

    // Import retains the full raster and alpha. Use the embedded RGB space
    // for rotation, and color-manage non-RGB models that PNG cannot store.
    package static func importPNG(_ source: CGImageSource, width: Int, height: Int, orientation: Int) throws -> Data {
        try Task.checkCancellation()
        guard let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else {
            throw WorkflowImageProcessorError.decodeFailed
        }
        try Task.checkCancellation()
        let raster: CGImage
        let model = image.colorSpace?.model
        if orientation == 1, model == .rgb || model == .monochrome {
            raster = image
        } else {
            let swapped = orientation >= 5
            raster = try render(width: swapped ? height : width, height: swapped ? width : height,
                                workingSpace: model == .rgb ? image.colorSpace : nil,
                                depth: image.bitsPerComponent > 8 ? 16 : 8) { context in
                context.interpolationQuality = .none
                context.setBlendMode(.copy)
                context.concatenate(ImageReferencePixels.orientationTransform(orientation, image: image))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        try Task.checkCancellation()
        let png = PNGImageCodec()
        return try png.encode(raster, options: png.encodingOptions(quality: nil, background: nil))
    }

    public static func process(
        _ data: Data,
        operationID: String,
        parameters: [String: WorkflowScalar],
        codecs: ImageCodecRegistry = .standard
    ) throws -> WorkflowImageProduct {
        switch operationID {
        #if DEBUG
        case CreativeImage.caption, CreativeImage.cutout:
            return try CreativeImage.process(data, operationID, parameters, codecs)
        #endif
        case "d.image.resize":
            return try resize(data, parameters: parameters, codecs: codecs)
        case "d.image.convert":
            return try convert(
                decode(data, codecs: codecs),
                parameters: parameters,
                codecs: codecs)
        default:
            throw WorkflowImageProcessorError.unsupportedOperation(operationID)
        }
    }
}

private extension WorkflowImageProcessor {
    enum ResizeMode: String {
        case fit
        case fill
        case stretch
    }

    package struct DecodedImage {
        package let image: CGImage
        package let sourceWidth: Int
        package let sourceHeight: Int
        package let formatID: String
        package let originalOrientation: String
        package let originalColorSpace: String
        package let hadAlpha: Bool
    }

    package struct EncodedInspection {
        package let mediaType: String
        package let width: Int
        package let height: Int
        package let bitDepth: Int
    }

    // A very long video edge must not force a square photo into a huge bitmap.
    package static func thumbnailLimit(width: Int, height: Int, target: Int, pixelBudget: Int = 16 * 1_048_576) -> Int {
        let longer = max(width, height), shorter = min(width, height)
        let budget = Double(pixelBudget) * Double(longer) / Double(shorter)
        return min(target, longer, 16_384, Int(budget.squareRoot()))
    }

    package static func decode(_ data: Data, codecs: ImageCodecRegistry, target: Int? = nil) throws -> DecodedImage {
        guard data.count <= maximumInputBytes else {
            throw WorkflowImageProcessorError.inputTooLarge
        }
        let detectedCodec: (formatID: String, typeIdentifier: String)
        do {
            detectedCodec = try codecs.inputFormat(for: data)
        } catch let error as ImageCodecRegistryError {
            switch error {
            case .unsupportedFormat:
                throw WorkflowImageProcessorError.unsupportedFormat
            case .ambiguousSignature:
                throw WorkflowImageProcessorError.ambiguousFormat
            default:
                throw error
            }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw WorkflowImageProcessorError.corruptImage
        }
        let count = CGImageSourceGetCount(source)
        guard count == 1 else {
            if count > 1 { throw WorkflowImageProcessorError.multipleImages }
            throw WorkflowImageProcessorError.corruptImage
        }
        guard CGImageSourceGetStatus(source) == .statusComplete else {
            throw WorkflowImageProcessorError.corruptImage
        }
        guard let actualType = CGImageSourceGetType(source),
              actualType as String == detectedCodec.typeIdentifier else {
            throw WorkflowImageProcessorError.unsupportedFormat
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = integerProperty(properties[kCGImagePropertyPixelWidth as String]),
              let height = integerProperty(properties[kCGImagePropertyPixelHeight as String]) else {
            throw WorkflowImageProcessorError.corruptImage
        }
        if target != nil {
            try ImageReferencePixels.checkPixelCount(width: width, height: height)
        } else {
            try validateDimensions(width: width, height: height)
        }
        let limit = target.map {
            thumbnailLimit(width: width, height: height, target: $0, pixelBudget: maximumPixels)
        } ?? max(width, height)

        let rawOrientation = integerProperty(properties[kCGImagePropertyOrientation as String])
        if let rawOrientation, !(1...8).contains(rawOrientation) {
            throw WorkflowImageProcessorError.corruptImage
        }
        let expectedWidth = (rawOrientation ?? 1) >= 5 ? height : width
        let expectedHeight = (rawOrientation ?? 1) >= 5 ? width : height
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(oriented.width, oriented.height) == limit,
              limit < max(width, height) || (oriented.width == expectedWidth && oriented.height == expectedHeight) else {
            throw WorkflowImageProcessorError.decodeFailed
        }
        let originalColorSpace = colorSpaceName(properties: properties, image: oriented)
        let originalAlpha = hasAlpha(oriented)
        let normalized = try render(width: oriented.width, height: oriented.height) { context in
            context.interpolationQuality = .high
            context.setBlendMode(.copy)
            context.draw(oriented, in: CGRect(x: 0, y: 0,
                                              width: oriented.width, height: oriented.height))
        }
        return DecodedImage(image: normalized, sourceWidth: expectedWidth, sourceHeight: expectedHeight,
                            formatID: detectedCodec.formatID,
                            originalOrientation: rawOrientation.map { String($0) } ?? "unknown",
                            originalColorSpace: originalColorSpace, hadAlpha: originalAlpha)
    }

    package static func resize(_ data: Data,
                       parameters: [String: WorkflowScalar],
                       codecs: ImageCodecRegistry) throws -> WorkflowImageProduct {
        try rejectUnknownParameters(parameters, allowed: ["width", "height", "mode"])
        guard let width = parameters["width"]?.integer,
              let height = parameters["height"]?.integer,
              let modeValue = parameters["mode"]?.string,
              let mode = ResizeMode(rawValue: modeValue) else {
            throw WorkflowImageProcessorError.invalidParameters("resize 需要整数 width/height 和 fit、fill 或 stretch 模式。", code: "image.processing.parameters.resizeShape")
        }
        do {
            try validateDimensions(width: width, height: height)
        } catch {
            throw WorkflowImageProcessorError.invalidParameters("width/height 超出允许范围。", code: "image.processing.parameters.dimensionRange")
        }

        let input = try decode(data, codecs: codecs, target: max(width, height))
        let sourceWidth = CGFloat(input.sourceWidth)
        let sourceHeight = CGFloat(input.sourceHeight)
        let targetWidth = CGFloat(width)
        let targetHeight = CGFloat(height)
        let drawRect: CGRect
        let scaleDescription: String
        switch mode {
        case .stretch:
            drawRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            scaleDescription = "stretch"
        case .fit, .fill:
            let widthScale = targetWidth / sourceWidth
            let heightScale = targetHeight / sourceHeight
            let scale = mode == .fit ? min(widthScale, heightScale) : max(widthScale, heightScale)
            let scaledWidth = sourceWidth * scale
            let scaledHeight = sourceHeight * scale
            drawRect = CGRect(x: (targetWidth - scaledWidth) / 2,
                              y: (targetHeight - scaledHeight) / 2,
                              width: scaledWidth, height: scaledHeight)
            scaleDescription = String(Double(scale))
        }
        let resized = try render(width: width, height: height) { context in
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.setBlendMode(.normal)
            context.draw(input.image, in: drawRect)
        }
        guard let outputCodec = codecs.codec(formatID: "png") else {
            throw WorkflowImageProcessorError.unsupportedFormat
        }
        let options = try outputCodec.encodingOptions(quality: nil, background: nil)
        let encoded = try outputCodec.encode(resized, options: options)
        let inspection = try verify(encoded, expectedCodec: outputCodec,
                                    expectedWidth: width, expectedHeight: height)
        var details = commonDetails(input: input, output: outputCodec)
        details["alpha"] = outputCodec.alphaPolicy == .preserve
            ? (input.hadAlpha ? "preserved" : (mode == .fit ? "transparent-canvas" : "opaque"))
            : "removed"
        details["scalePolicy"] = mode.rawValue
        details["scale"] = scaleDescription
        details["backgroundPolicy"] = outputCodec.alphaPolicy == .preserve && mode == .fit
            ? "transparent-canvas"
            : "none"
        return product(encoded, inspection: inspection, details: details)
    }

    package static func convert(_ input: DecodedImage,
                        parameters: [String: WorkflowScalar],
                        codecs: ImageCodecRegistry) throws -> WorkflowImageProduct {
        try rejectUnknownParameters(parameters, allowed: ["format", "quality", "background"])
        guard let formatValue = parameters["format"]?.string,
              !formatValue.isEmpty else {
            throw WorkflowImageProcessorError.invalidParameters("format 必须为已登记格式 ID。", code: "image.processing.parameters.formatID")
        }
        guard let outputCodec = codecs.codec(formatID: formatValue) else {
            throw WorkflowImageProcessorError.unsupportedFormat
        }
        let options = try outputCodec.encodingOptions(
            quality: parameters["quality"],
            background: parameters["background"])
        let encoded = try outputCodec.encode(input.image, options: options)
        let inspection = try verify(encoded, expectedCodec: outputCodec,
                                    expectedWidth: input.image.width,
                                    expectedHeight: input.image.height)
        var details = commonDetails(input: input, output: outputCodec)
        details["alpha"] = outputCodec.alphaPolicy == .preserve
            ? (input.hadAlpha ? "preserved" : "opaque")
            : "removed"
        details["scalePolicy"] = "unchanged"
        details["backgroundPolicy"] = options.background?.rawValue
            ?? (outputCodec.alphaPolicy == .preserve ? "preserve-alpha" : "unknown")
        details["quality"] = options.quality.map { String($0) } ?? "not-applicable"
        return product(encoded, inspection: inspection, details: details)
    }

    package static func validateDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= maximumSide, height <= maximumSide else {
            throw WorkflowImageProcessorError.invalidDimensions
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= maximumPixels else {
            throw WorkflowImageProcessorError.invalidDimensions
        }
    }

    package static func rejectUnknownParameters(_ parameters: [String: WorkflowScalar],
                                        allowed: Set<String>) throws {
        let unknown = Set(parameters.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw WorkflowImageProcessorError.invalidParameters(
                "包含未知字段：\(unknown.sorted().joined(separator: ", "))", code: "image.processing.parameters.unknownFields", arguments: ["fields": unknown.sorted().joined(separator: ", ")])
        }
    }

    package static func integerProperty(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    package static func colorSpaceName(properties: [String: Any], image: CGImage) -> String {
        if let profile = properties[kCGImagePropertyProfileName as String] as? String,
           !profile.isEmpty {
            return profile
        }
        if let name = image.colorSpace?.name { return name as String }
        return "unknown"
    }

    package static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: true
        case .none, .noneSkipFirst, .noneSkipLast: false
        @unknown default: false
        }
    }

    package static func render(width: Int, height: Int, opaque: Bool = false,
                       workingSpace: CGColorSpace? = nil, depth: Int = 8,
                       drawing: (CGContext) -> Void) throws -> CGImage {
        guard let colorSpace = workingSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else {
            throw WorkflowImageProcessorError.decodeFailed
        }
        let bitmapInfo = (depth == 16 ? CGBitmapInfo.byteOrder16Little : .byteOrder32Big).rawValue
            | (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: depth, bytesPerRow: width * 4 * (depth / 8),
                                      space: colorSpace, bitmapInfo: bitmapInfo) else {
            throw WorkflowImageProcessorError.decodeFailed
        }
        drawing(context)
        guard let image = context.makeImage() else {
            throw WorkflowImageProcessorError.decodeFailed
        }
        return image
    }

    package static func verify(_ data: Data, expectedCodec: any ImageCodec,
                       expectedWidth: Int, expectedHeight: Int) throws -> EncodedInspection {
        guard expectedCodec.matchesSignature(data),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let actualType = CGImageSourceGetType(source),
              let actualMediaType = mediaType(for: actualType as String),
              actualType as String == expectedCodec.typeIdentifier,
              actualMediaType.caseInsensitiveCompare(expectedCodec.mediaType) == .orderedSame,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = integerProperty(properties[kCGImagePropertyPixelWidth as String]),
              let height = integerProperty(properties[kCGImagePropertyPixelHeight as String]),
              width == expectedWidth, height == expectedHeight,
              (integerProperty(properties[kCGImagePropertyOrientation as String]) ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == expectedWidth, image.height == expectedHeight,
              image.bitsPerComponent == 8,
              isSRGB(properties: properties, image: image) else {
            throw WorkflowImageProcessorError.outputVerificationFailed
        }
        return EncodedInspection(
            mediaType: actualMediaType,
            width: width,
            height: height,
            bitDepth: image.bitsPerComponent)
    }

    package static func isSRGB(properties: [String: Any], image: CGImage) -> Bool {
        if let actual = image.colorSpace,
           let standard = CGColorSpace(name: CGColorSpace.sRGB),
           CFEqual(actual, standard) {
            return true
        }
        var identifiers: [String] = []
        if let name = image.colorSpace?.name {
            identifiers.append(name as String)
        }
        if let profile = properties[kCGImagePropertyProfileName as String] as? String {
            identifiers.append(profile)
        }
        identifiers = identifiers.map {
            $0.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let standardNames: Set<String> = [
            "srgb",
            "srgbiec6196621",
            "kcgcolorspacesrgb",
        ]
        return identifiers.contains { standardNames.contains($0) }
    }

    package static func commonDetails(input: DecodedImage,
                              output: any ImageCodec) -> [String: String] {
        [
            "originalFormat": input.formatID,
            "originalOrientation": input.originalOrientation,
            "originalColorSpace": input.originalColorSpace,
            "colorConversion": "\(input.originalColorSpace)-to-sRGB-8-bit",
            "normalizedOrientation": "1",
            "normalizedColorSpace": "sRGB-8-bit",
            "outputEncoding": output.formatID,
            "processor": "CPU-CoreGraphics",
        ]
    }

    package static func product(_ data: Data, inspection: EncodedInspection,
                        details: [String: String]) -> WorkflowImageProduct {
        WorkflowImageProduct(
            data: data,
            mediaType: inspection.mediaType,
            metadata: MediaMetadata(width: inspection.width, height: inspection.height,
                                    bitDepth: inspection.bitDepth, colorSpace: "sRGB"),
            details: details)
    }
}
