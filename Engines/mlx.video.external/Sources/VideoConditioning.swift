import Accelerate
import CoreGraphics
import DMLXBackend
import Foundation
import ImageIO

/// H3 consumes scaled RGB. LTX reads the original frozen PNG without a lossy color conversion.
package enum VideoConditioning {
    package static func prepare(_ data: Data, h3: Bool, cover: Bool, width: Int, height: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw VideoMediaError.invalidInput("Cannot decode the frozen video condition.")
        }
        let w = image.width, h = image.height
        guard (1...16384).contains(w), (1...16384).contains(h),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw VideoMediaError.invalidInput("Invalid conditioning geometry or incomplete image.")
        }
        try Task.checkCancellation()
        guard h3 else { return data }
        return try resample(pixels(image, space: space), w: w, h: h, width: width, height: height, cover: cover)
    }

    private static func pixels(_ image: CGImage, space: CGColorSpace) throws -> [UInt8] {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        try data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
                throw VideoMediaError.io("Cannot allocate conditioning raster.")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return data
    }

    private static func rgb(_ pixels: [UInt8], stride: Int, x: Int, y: Int, width: Int, height: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            var src = ((y + row) * stride + x) * 4
            var dst = row * width * 3
            for _ in 0..<width {
                result[dst] = pixels[src + 2]
                result[dst + 1] = pixels[src + 1]
                result[dst + 2] = pixels[src]
                src += 4
                dst += 3
            }
        }
        return result
    }

    private static func resample(_ pixels: [UInt8], w: Int, h: Int, width: Int, height: Int, cover: Bool) throws -> Data {
        // STRETCH uses the requested dimensions. COVER rounds each scaled dimension
        // to nearest and crops from the integer centre, without shifting a pixel.
        let sw = cover ? max(width, (height * w + h / 2) / h) : width
        let sh = cover ? max(height, (width * h + w / 2) / w) : height
        let x = (sw - width) / 2, y = (sh - height) / 2
        // A panoramic source must not allocate the offscreen portion of a cover crop.
        let directCrop = sw * sh > 16 * 1_048_576
        let rw = directCrop ? width : sw, rh = directCrop ? height : sh
        var scaled = [UInt8](repeating: 0, count: rw * rh * 4)
        let error = pixels.withUnsafeBytes { src in
            scaled.withUnsafeMutableBytes { dst in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                    height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var output = vImage_Buffer(data: dst.baseAddress,
                    height: vImagePixelCount(rh), width: vImagePixelCount(rw), rowBytes: rw * 4)
                if directCrop {
                    var transform = vImage_CGAffineTransform(a: Double(sw) / Double(w), b: 0, c: 0,
                        d: Double(sh) / Double(h), tx: -Double(x), ty: -Double(y))
                    return vImageAffineWarpCG_ARGB8888(&input, &output, nil, &transform, nil,
                        vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend))
                }
                return vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard error == kvImageNoError else { throw VideoMediaError.encoding("Frame scaling failed: \(error).") }
        return Data(rgb(scaled, stride: rw, x: directCrop ? 0 : x, y: directCrop ? 0 : y, width: width, height: height))
    }
}
