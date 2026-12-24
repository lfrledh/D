import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import os
import VideoToolbox

/// The model sees RGB, not a video file. Only LTX expects a lossy intra-frame round trip.
enum VideoConditioning {
    static func prepare(_ data: Data, h3: Bool, cover: Bool, width: Int, height: Int) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw VideoMediaError.invalidInput("Cannot decode the frozen video condition.")
        }
        let w = image.width, h = image.height
        let raster = try pixels(image, space: space)
        if h3 {
            return try resample(raster, w: w, h: h, width: width, height: height, cover: cover)
        }
        let packed = try roundTrip(raster, w: w, h: h)
        return try ImagePNG.encode(rgb: packed, width: w, height: h)
    }

    private static func pixels(_ image: CGImage, space: CGColorSpace) throws -> [UInt8] {
        let w = image.width, h = image.height
        guard (1...16384).contains(w), (1...16384).contains(h) else {
            throw VideoMediaError.invalidInput("Invalid conditioning geometry.")
        }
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

    private static func roundTrip(_ pixels: [UInt8], w: Int, h: Int) throws -> [UInt8] {
        // Pad on the right and bottom only. A tiny input still needs a full macroblock.
        let width = max(16, w + w % 2), height = max(16, h + h % 2)
        func check(_ status: OSStatus, _ stage: String) throws {
            guard status == noErr else { throw VideoMediaError.encoding("LTX condition \(stage) failed (\(status)).") }
        }
        var input: CVPixelBuffer?
        try check(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &input), "allocation")
        guard let input else { throw VideoMediaError.io("Missing conditioning buffer.") }
        try check(CVPixelBufferLockBaseAddress(input, []), "lock")
        do {
            defer { CVPixelBufferUnlockBaseAddress(input, []) }
            guard let base = CVPixelBufferGetBaseAddress(input) else { throw VideoMediaError.io("Missing pixels.") }
            let stride = CVPixelBufferGetBytesPerRow(input)
            memset(base, 0, stride * height)
            pixels.withUnsafeBytes { bytes in
                for y in 0..<h {
                    memcpy(base + y * stride, bytes.baseAddress! + y * w * 4, w * 4)
                }
            }
        }
        var compressor: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &compressor), "encoder")
        guard let compressor else { throw VideoMediaError.encoding("Missing conditioning encoder.") }
        defer { VTCompressionSessionInvalidate(compressor) }
        let quality = VTSessionSetProperty(compressor, key: kVTCompressionPropertyKey_Quality,
                                           value: NSNumber(value: 0.80))
        if quality == kVTPropertyNotSupportedErr {
            // The Apple software encoder has no constant-quality setting.
            try check(VTSessionSetProperty(compressor, key: kVTCompressionPropertyKey_AverageBitRate,
                                           value: NSNumber(value: min(Int(Int32.max), max(65536, width * height * 8)))), "rate")
        } else {
            try check(quality, "quality")
        }
        try check(VTSessionSetProperty(compressor, key: kVTCompressionPropertyKey_AllowFrameReordering,
                                       value: kCFBooleanFalse), "frame order")
        let encoded = OSAllocatedUnfairLock<CMSampleBuffer?>(uncheckedState: nil)
        try check(VTCompressionSessionEncodeFrame(compressor, imageBuffer: input, presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 24), frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
                if status == noErr { encoded.withLockUnchecked { $0 = sample } }
            }, "encoding")
        try check(VTCompressionSessionCompleteFrames(compressor, untilPresentationTimeStamp: .invalid), "flush")
        try Task.checkCancellation()
        guard let sample = encoded.withLockUnchecked({ $0 }), let format = CMSampleBufferGetFormatDescription(sample) else {
            throw VideoMediaError.encoding("Missing intra-frame data.")
        }
        var decoder: VTDecompressionSession?
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &decoder), "decoder")
        guard let decoder else { throw VideoMediaError.encoding("Missing conditioning decoder.") }
        defer { VTDecompressionSessionInvalidate(decoder) }
        let decoded = OSAllocatedUnfairLock<CVPixelBuffer?>(uncheckedState: nil)
        try check(VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, frame, _, _ in
            if status == noErr { decoded.withLockUnchecked { $0 = frame } }
        }, "decoding")
        try check(VTDecompressionSessionWaitForAsynchronousFrames(decoder), "drain")
        guard let frame = decoded.withLockUnchecked({ $0 }) else { throw VideoMediaError.encoding("No decoded condition.") }
        // Consume the requested BGRA bytes directly. A CGImage round trip would
        // apply a second transfer function to the model's already decoded input.
        try check(CVPixelBufferLockBaseAddress(frame, .readOnly), "readback")
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(frame)
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height,
              stride >= 4 * width, let base = CVPixelBufferGetBaseAddress(frame) else {
            throw VideoMediaError.encoding("Unexpected conditioning buffer.")
        }
        var result = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let dst = (y * w + x) * 3
                result[dst] = row[4 * x + 2]
                result[dst + 1] = row[4 * x + 1]
                result[dst + 2] = row[4 * x]
            }
        }
        return result
    }
}
