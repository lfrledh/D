import CoreGraphics
import CoreImage
import CoreText
import DCore
import DDocuments
import Foundation
import Vision

package enum CreativeImage {
    package static let caption = "d.image.addText"
    package static let layer = "d.image.layer"
    package static let cutout = "d.image.foreground"
    typealias Processor = WorkflowImageProcessor
    typealias Failure = WorkflowImageProcessorError

    package static func validate(_ id: String, _ values: [String: WorkflowScalar]) throws {
        switch id {
        case layer: _ = try Placement(values)
        case caption: _ = try Caption(values)
        case cutout: try Processor.rejectUnknownParameters(values, allowed: [])
        default: throw Failure.unsupportedOperation(id)
        }
    }

    package static func process(_ data: Data, _ id: String, _ values: [String: WorkflowScalar],
                        _ codecs: ImageCodecRegistry, foregroundData: Data? = nil) throws -> WorkflowImageProduct {
        try Task.checkCancellation()
        try validate(id, values)
        let input = try Processor.decode(data, codecs: codecs)
        try Task.checkCancellation()
        let png = PNGImageCodec()
        var details = Processor.commonDetails(input: input, output: png)
        let output: CGImage
        switch id {
        case layer:
            guard let foregroundData else { throw Failure.decodeFailed }
            let placement = try Placement(values)
            let overlay = try Processor.decode(foregroundData, codecs: codecs).image
            try Task.checkCancellation()
            output = try placement.composite(overlay, onto: input.image)
            details["processor"] = "CoreImage"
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

    /// Coordinates locate the overlay center in the upright background,
    /// measured from the top left. Scale 1 fits inside it without cropping.
    private struct Placement {
        let x, y, size, opacity: CGFloat

        init(_ fields: [String: WorkflowScalar]) throws {
            guard fields.count == 4, let x = fields["x"]?.decimal, let y = fields["y"]?.decimal,
                  let size = fields["size"]?.decimal, let opacity = fields["opacity"]?.decimal,
                  (0...1).contains(x), (0...1).contains(y), (0...1).contains(opacity),
                  size > 0, size <= 4 else {
                throw Failure.invalidParameters("Invalid image placement.", code: "creative.image.layer")
            }
            self.x = x; self.y = y; self.size = size; self.opacity = opacity
        }

        func composite(_ image: CGImage, onto base: CGImage) throws -> CGImage {
            let background = CIImage(cgImage: base)
            let overlay = CIImage(cgImage: image)
            let canvas = background.extent
            let rect = overlay.extent
            let scale = size * min(canvas.width / rect.width, canvas.height / rect.height)
            guard scale.isFinite, scale > 0 else { throw Failure.invalidDimensions }
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                tx: canvas.width * x - rect.midX * scale, ty: canvas.height * (1 - y) - rect.midY * scale)
            // Scale source alpha, including a cutout mask. Never paint over
            // transparent pixels or materialize a raster outside the canvas.
            let placed = overlay.transformed(by: transform).cropped(to: canvas)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)
                ])
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let result = CIContext().createCGImage(placed.composited(over: background),
                                                         from: canvas, format: .RGBA8, colorSpace: space)
            else { throw Failure.encodeFailed }
            return result
        }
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

    /// Normalized anchors. Legacy captions place the first line's top at y.
    /// Core Text supplies exact advances, including fallback glyphs.
    private struct Caption {
        let text: String
        let fontName: String
        let size, x, y, anchor, vertical: CGFloat
        let rgb: UInt32

        init(_ p: [String: WorkflowScalar]) throws {
            try Processor.rejectUnknownParameters(p, allowed: ["text", "font", "size", "x", "y", "color", "alignment", "verticalAnchor"])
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
            if let value = p["verticalAnchor"] {
                guard let fraction = value.decimal, [0.0, 0.5, 1.0].contains(fraction) else {
                    throw Failure.invalidParameters("Invalid caption anchor.", code: "creative.image.caption")
                }
                vertical = fraction
            } else { vertical = 0 }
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
                var total: CGFloat = 0
                if vertical != 0 {
                    for string in lines {
                        if Task.isCancelled { return }
                        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
                        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                        total += max(size, ascent + descent + leading)
                    }
                }
                var top = rect.height * (1 - y) + total * vertical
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
