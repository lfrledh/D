#if DEBUG
import CoreGraphics
import CoreImage
import CoreText
import DCore
import DDocuments
import Foundation
import Vision

package enum CreativeImage {
    package static let caption = "d.image.addText"
    package static let cutout = "d.image.foreground"
    typealias Processor = WorkflowImageProcessor
    typealias Failure = WorkflowImageProcessorError

    package static func validate(_ id: String, _ values: [String: WorkflowScalar]) throws {
        switch id {
        case caption: _ = try Caption(values)
        case cutout: try Processor.rejectUnknownParameters(values, allowed: [])
        default: throw Failure.unsupportedOperation(id)
        }
    }

    static func process(_ data: Data, _ id: String, _ values: [String: WorkflowScalar],
                        _ codecs: ImageCodecRegistry) throws -> WorkflowImageProduct {
        try Task.checkCancellation()
        try validate(id, values)
        let input = try Processor.decode(data, codecs: codecs)
        try Task.checkCancellation()
        let png = PNGImageCodec()
        var details = Processor.commonDetails(input: input, output: png)
        let output: CGImage
        switch id {
        case caption:
            let spec = try Caption(values)
            output = try spec.draw(over: input.image)
            details["processor"] = "CoreText"
            details["font"] = spec.fontName
        case cutout:
            output = try foreground(input.image)
            details["processor"] = "Vision"
        default: throw Failure.unsupportedOperation(id)
        }
        try Task.checkCancellation()
        let bytes = try png.encode(output, options: png.encodingOptions(quality: nil, background: nil))
        let result = try Processor.verify(bytes, expectedCodec: png, expectedWidth: input.image.width,
                                          expectedHeight: input.image.height)
        try Task.checkCancellation()
        return Processor.product(bytes, inspection: result, details: details)
    }

    private static func foreground(_ image: CGImage) throws -> CGImage {
        let handler = VNImageRequestHandler(cgImage: image)
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        try Task.checkCancellation()
        guard let mask = request.results?.first, !mask.allInstances.isEmpty else {
            throw DIssue("No foreground detected.", code: "creative.image.noForeground")
        }
        let pixels = try mask.generateScaledMaskForImage(forInstances: mask.allInstances, from: handler)
        try Task.checkCancellation()
        let source = CIImage(cgImage: image)
        let matte = CIImage(cvPixelBuffer: pixels)
        guard matte.extent == source.extent else { throw Failure.invalidDimensions }
        // Blend against transparent black, retaining any existing source alpha.
        let composed = source.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: matte, kCIInputBackgroundImageKey: CIImage.empty()
        ])
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let result = CIContext().createCGImage(composed, from: source.extent,
                                                      format: .RGBA8, colorSpace: space),
              Processor.hasAlpha(result) else { throw Failure.encodeFailed }
        return result
    }

    /// Normalized x is the selected horizontal anchor. y is the top of the
    /// first line in image coordinates. Core Text substitutes missing glyphs.
    private struct Caption {
        let text: String
        let fontName: String
        let size, x, y, anchor: CGFloat
        let rgb: UInt32

        init(_ p: [String: WorkflowScalar]) throws {
            try Processor.rejectUnknownParameters(p, allowed: ["text", "font", "size", "x", "y", "color", "alignment"])
            guard let text = p["text"]?.string, text.utf8.count <= 16_384,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let name = p["font"]?.string, !name.isEmpty, name.utf8.count <= 255,
                  let size = p["size"]?.integer, (1...2048).contains(size),
                  let x = p["x"]?.decimal, x.isFinite, (0...1).contains(x),
                  let y = p["y"]?.decimal, y.isFinite, (0..<1).contains(y),
                  let alignment = p["alignment"]?.string,
                  let anchor = ["left": 0.0, "center": 0.5, "right": 1.0][alignment],
                  let color = p["color"]?.string, color.utf8.count == 7, color.first == "#",
                  color.dropFirst().allSatisfy(\.isHexDigit),
                  let rgb = UInt32(color.dropFirst(), radix: 16) else {
                throw Failure.invalidParameters("Invalid caption.", code: "creative.image.caption")
            }
            self.text = text; self.fontName = name; self.size = CGFloat(size)
            self.x = x; self.y = y; self.anchor = anchor; self.rgb = rgb
        }

        func draw(over image: CGImage) throws -> CGImage {
            let font = CTFontCreateWithName(fontName as CFString, size, nil)
            guard CTFontCopyPostScriptName(font) as String == fontName else {
                throw Failure.invalidParameters("Font unavailable.", code: "creative.image.font")
            }
            let color = CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                                blue: CGFloat(rgb & 255) / 255, alpha: 1)
            let attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color
            ]
            let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
            var visible = false
            let result = try Processor.render(width: image.width, height: image.height) { ctx in
                ctx.draw(image, in: rect)
                ctx.textMatrix = .identity
                var top = rect.height * (1 - y)
                for string in lines {
                    if Task.isCancelled || top <= 0 { break }
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
                    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                    let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                    let origin = CGPoint(x: rect.width * x - anchor * width, y: top - ascent)
                    ctx.textPosition = origin
                    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                    if rect.intersects(bounds.offsetBy(dx: origin.x, dy: origin.y)) && !bounds.isEmpty {
                        CTLineDraw(line, ctx)
                        visible = true
                    }
                    top -= max(size, ascent + descent + leading)
                }
            }
            try Task.checkCancellation()
            guard visible else { throw Failure.invalidParameters("Caption outside image.", code: "creative.image.offCanvas") }
            return result
        }
    }
}
#endif
