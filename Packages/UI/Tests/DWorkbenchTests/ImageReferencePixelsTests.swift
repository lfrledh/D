import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import zlib
@testable import DWorkbench

@Suite("Bounded in-memory reference image preparation")
struct ImageReferencePixelsTests {
    @Test("RGB rows remain top-to-bottom and the source digest covers original bytes")
    func rgbPixelsAndRowOrientation() throws {
        var scanlines = Data()
        for row in 0..<256 {
            scanlines.append(0)
            let color: [UInt8] = row < 80 ? [255, 0, 0] : (row < 176 ? [0, 255, 0] : [0, 0, 255])
            for _ in 0..<256 { scanlines.append(contentsOf: color) }
        }
        let png = try PNGFixture.png(scanlines: scanlines)
        let decoded = try ImageReferencePixels.decodePNG(png)

        #expect(decoded.width == 256)
        #expect(decoded.height == 256)
        #expect(decoded.rgb.count == 256 * 256 * 3)
        #expect(Array(decoded.rgb[0..<3]) == [255, 0, 0])
        #expect(Array(decoded.rgb[(100 * 256 * 3)..<(100 * 256 * 3 + 3)]) == [0, 255, 0])
        #expect(Array(decoded.rgb[(255 * 256 * 3)..<(255 * 256 * 3 + 3)]) == [0, 0, 255])
        let expectedHash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        #expect(decoded.sourceSHA256 == expectedHash)
    }

    @Test("RGBA is composited onto white, including partial alpha")
    func transparencyUsesWhiteBackground() throws {
        var scanlines = Data()
        for row in 0..<256 {
            scanlines.append(0)
            for column in 0..<256 {
                switch (row, column) {
                case (0, 0): scanlines.append(contentsOf: [255, 0, 0, 128])
                case (0, 1): scanlines.append(contentsOf: [0, 0, 255, 0])
                case (255, 0): scanlines.append(contentsOf: [0, 0, 255, 255])
                default: scanlines.append(contentsOf: [0, 255, 0, 255])
                }
            }
        }
        let decoded = try ImageReferencePixels.decodePNG(
            try PNGFixture.png(colorType: 6, scanlines: scanlines))

        let partial = Array(decoded.rgb[0..<3])
        #expect(partial[0] == 255)
        #expect((126...128).contains(partial[1]))
        #expect((126...128).contains(partial[2]))
        #expect(Array(decoded.rgb[3..<6]) == [255, 255, 255])
        #expect(Array(decoded.rgb[(255 * 256 * 3)..<(255 * 256 * 3 + 3)]) == [0, 0, 255])
    }

    @Test("Explicit sRGB variants, a bounded RGB ICC profile, and the existing encoder are accepted")
    func recognizedColorSourcesAndExistingEncoder() throws {
        _ = try ImageReferencePixels.decodePNG(try PNGFixture.png())

        let canonical = try PNGFixture.png(
            colorChunks: [PNGFixture.gamma(), PNGFixture.chromaticities()])
        _ = try ImageReferencePixels.decodePNG(canonical)

        let icc = try #require(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let profile = Data("fixture-srgb".utf8) + Data([0, 0]) + (try PNGFixture.compress(icc))
        _ = try ImageReferencePixels.decodePNG(
            try PNGFixture.png(colorChunks: [PNGFixture.chunk("iCCP", profile)]))

        // 128/255 in linear light encodes to about 188/255 in IEC sRGB. This fixed
        // transfer-function oracle proves the decoder converts rather than relabels ICC data.
        let linearICC = try #require(CGColorSpace(name: CGColorSpace.linearSRGB)?.copyICCData()) as Data
        let linearProfile = Data("fixture-linear-srgb".utf8) + Data([0, 0])
            + (try PNGFixture.compress(linearICC))
        let linearPixels = PNGFixture.solidScanlines([128, 128, 128])
        let converted = try ImageReferencePixels.decodePNG(try PNGFixture.png(
            colorChunks: [PNGFixture.chunk("iCCP", linearProfile)], scanlines: linearPixels))
        #expect((186...190).contains(converted.rgb[0]))
        #expect((186...190).contains(converted.rgb[1]))
        #expect((186...190).contains(converted.rgb[2]))

        let encoded = try PNGFixture.imageIOEncodedPNG()
        let decoded = try ImageReferencePixels.decodePNG(encoded)
        #expect(decoded.width == 256 && decoded.height == 256)
        #expect(Array(decoded.rgb.prefix(3)) == [12, 34, 56])
    }

    @Test("Unrelated text and recipe metadata are inert")
    func metadataIsNotAnInstruction() throws {
        let recipeLike = Data("org.d.generation-recipe\0\0\0\0\0{not-required-json}".utf8)
        let uri = Data("source\0https://example.invalid/fetch-me".utf8)
        let png = try PNGFixture.png(metadata: [
            PNGFixture.chunk("iTXt", recipeLike), PNGFixture.chunk("tEXt", uri)
        ])
        _ = try ImageReferencePixels.decodePNG(png)
    }

    @Test("Malformed containers, CRCs, streams, scanlines, and truncation are rejected")
    func damagedInputsAreRejected() throws {
        let valid = try PNGFixture.png()
        var badCRC = valid
        badCRC[badCRC.count - 1] ^= 1
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(badCRC)
        }
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(Data(valid.dropLast()))
        }

        let damagedStream = try PNGFixture.png(idat: Data([0x78, 0x9c, 0, 1, 2, 3]))
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(damagedStream)
        }

        var invalidFilters = PNGFixture.blankScanlines(channels: 3)
        invalidFilters[0] = 5
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(try PNGFixture.png(scanlines: invalidFilters))
        }

        let shortPixels = Data(PNGFixture.blankScanlines(channels: 3).dropLast())
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(try PNGFixture.png(scanlines: shortPixels))
        }
    }

    @Test("Geometry is rejected rather than clamped or rescaled")
    func invalidGeometryIsRejected() throws {
        for (width, height) in [(255, 256), (256, 255), (2_080, 256), (256, 2_080)] {
            #expect(throws: ImageReferencePixelsError.self) {
                try ImageReferencePixels.decodePNG(
                    try PNGFixture.png(width: width, height: height,
                                       scanlines: PNGFixture.blankScanlines(
                                        width: max(1, width), height: max(1, height), channels: 3)))
            }
        }
    }

    @Test("Animation and malformed EXIF are rejected while 16-bit and rotated PNG can be prepared")
    func unsupportedVariantsAreRejected() throws {
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(
                try PNGFixture.png(metadata: [PNGFixture.chunk("acTL", Data([0, 0, 0, 1, 0, 0, 0, 0]))]))
        }
        let sixteen = try ImageReferencePixels.decodePNG(try PNGFixture.png(bitDepth: 16))
        #expect(Array(sixteen.rgb.prefix(3)) == [0, 0, 0])
        let rotated = try ImageReferencePixels.decodePNG(try PNGFixture.png(width: 256, height: 320,
            metadata: [PNGFixture.chunk("eXIf", PNGFixture.orientation(6))]))
        #expect(rotated.width == 320 && rotated.height == 256)
        _ = try ImageReferencePixels.decodePNG(
            try PNGFixture.png(metadata: [PNGFixture.chunk("eXIf", PNGFixture.orientation(1))]))

        let nonzeroNextIFD = Data([
            0x4d, 0x4d, 0x00, 0x2a, 0, 0, 0, 8, 0, 0, 0xff, 0xff, 0xff, 0xff
        ])
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(
                try PNGFixture.png(metadata: [PNGFixture.chunk("eXIf", nonzeroNextIFD)]))
        }
    }

    @Test("Input, metadata, and decompression budgets are enforced")
    func resourceBudgetsAreEnforced() throws {
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(Data(repeating: 0, count: 64 * 1_024 * 1_024 + 1))
        }

        let inflated = Data(repeating: 65, count: 1 * 1_024 * 1_024 + 1)
        let compressedText = Data("note".utf8) + Data([0, 0]) + (try PNGFixture.compress(inflated))
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(
                try PNGFixture.png(metadata: [PNGFixture.chunk("zTXt", compressedText)]))
        }

        var cumulativeCompressedText: [Data] = []
        for index in 0..<5 {
            let expanded = Data(repeating: UInt8(65 + index), count: 256 * 1_024)
            let payload = Data("note-\(index)".utf8) + Data([0, 0])
                + (try PNGFixture.compress(expanded))
            cumulativeCompressedText.append(PNGFixture.chunk("zTXt", payload))
        }
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(
                try PNGFixture.png(metadata: cumulativeCompressedText))
        }

        let directMetadata = Data("note\0".utf8) + Data(repeating: 0, count: 2 * 1_024 * 1_024)
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(
                try PNGFixture.png(metadata: [PNGFixture.chunk("tEXt", directMetadata)]))
        }
    }

    @Test("Missing color declarations use sRGB and conflicting ones are rejected")
    func ambiguousColorIsRejected() throws {
        let untagged = try ImageReferencePixels.decodePNG(try PNGFixture.png(colorChunks: [],
            scanlines: PNGFixture.solidScanlines([23, 94, 172])))
        #expect(Array(untagged.rgb.prefix(3)) == [23, 94, 172])
        _ = try ImageReferencePixels.decodePNG(
            try PNGFixture.png(colorChunks: [PNGFixture.chunk("gAMA", PNGFixture.word(100_000))]))

        let icc = try #require(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let profile = Data("fixture-srgb".utf8) + Data([0, 0]) + (try PNGFixture.compress(icc))
        #expect(throws: ImageReferencePixelsError.self) {
            try ImageReferencePixels.decodePNG(try PNGFixture.png(colorChunks: [
                PNGFixture.chunk("sRGB", Data([0])), PNGFixture.chunk("iCCP", profile)
            ]))
        }
    }
    @Test func pngMatrixIncludesGrayAlphaPaletteAndAdam7() throws {
        let palette = PNGFixture.chunk("PLTE", Data([0, 0, 0, 31, 95, 157]))
        let cases: [(type: UInt8, depth: UInt8, pixel: [UInt8], chunks: [Data], expected: [Int])] = [
            (0, 8, [64], [], [64, 64, 64]),
            (0, 16, [64, 64], [], [64, 64, 64]),
            (2, 16, [22, 22, 66, 66, 171, 171], [], [22, 66, 171]),
            (3, 1, [255], [palette], [31, 95, 157]),
            (4, 8, [0, 128], [], [127, 127, 127]),
            (4, 16, [0, 0, 128, 128], [], [127, 127, 127]),
            (6, 16, [255, 255, 0, 0, 0, 0, 128, 128], [], [255, 127, 127]),
        ]
        for fixture in cases {
            let count = fixture.depth == 1 ? 32 : 256
            let row = Data([0]) + Data(Array(repeating: fixture.pixel, count: count).joined())
            let png = try PNGFixture.png(bitDepth: fixture.depth, colorType: fixture.type, colorChunks: [],
                metadata: fixture.chunks, scanlines: Data(Array(repeating: row, count: 256).joined()))
            let output = try ImageReferencePixels.decodePNG(png)
            #expect(output.width == 256 && output.height == 256)
            expectPixel(output, x: 29, y: 201, near: fixture.expected)
        }

        let passes = [(32, 32), (32, 32), (64, 32), (64, 64), (128, 64), (128, 128), (256, 128)]
        let rows = Data(passes.flatMap { Array(PNGFixture.solidScanlines([12, 128, 240], width: $0.0, height: $0.1)) })
        let interlaced = try ImageReferencePixels.decodePNG(try PNGFixture.png(interlace: 1, scanlines: rows))
        #expect(interlaced.width == 256 && interlaced.height == 256)
        expectPixel(interlaced, x: 255, y: 255, near: [12, 128, 240])
    }

    enum JPEGCase: String, CaseIterable, Sendable {
        case baselineGray, progressiveGray, yCbCr, orientation6, orientation8, cmyk
    }

    @Test(arguments: JPEGCase.allCases)
    func jpegMatrixAndDisplayedOrientation(_ fixture: JPEGCase) throws {
        let bytes: Data
        let size: (width: Int, height: Int)
        let samples: [(x: Int, y: Int, rgb: [Int])]
        let top: [UInt8] = [224, 32, 32], bottom: [UInt8] = [32, 32, 224]
        switch fixture {
        case .baselineGray, .progressiveGray:
            bytes = JPEGReferenceFixture.neutral(width: 256, height: 320, progressive: fixture == .progressiveGray)
            size = (256, 320)
            samples = [(80, 240, [128, 128, 128])]
        case .yCbCr:
            bytes = try JPEGReferenceFixture.encoded(width: 256, height: 320, top: top, bottom: bottom)
            size = (256, 320)
            samples = [(64, 64, top.map(Int.init)), (64, 256, bottom.map(Int.init))]
        case .orientation6, .orientation8:
            let orientation = fixture == .orientation6 ? 6 : 8
            // ImageIO already emits an EXIF segment. Set the tag at encoding
            // instead of inserting a second EXIF segment after the fact.
            bytes = try JPEGReferenceFixture.encoded(width: 256, height: 320, top: top, bottom: bottom,
                                                     orientation: orientation)
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
            #expect(properties[kCGImagePropertyOrientation as String] as? Int == orientation)
            size = (320, 256)
            let left = orientation == 6 ? bottom : top
            let right = orientation == 6 ? top : bottom
            samples = [(32, 128, left.map(Int.init)), (288, 128, right.map(Int.init))]
        case .cmyk:
            bytes = try JPEGReferenceFixture.encoded(width: 256, height: 256,
                top: [0, 0, 0, 0], bottom: [0, 0, 0, 0], cmyk: true)
            size = (256, 256)
            samples = [(40, 80, [255, 255, 255])]
        }
        let fit = try ImageReferencePixels.inspect(bytes, mediaType: "image/jpeg", autoFit: false, quick: false)
        #expect(fit.width == size.width && fit.height == size.height && !fit.wasAdjusted)
        let output = try ImageReferencePixels.decode(bytes, mediaType: "image/jpeg")
        try #require(output.width == size.width && output.height == size.height)
        for sample in samples {
            expectPixel(output, x: sample.x, y: sample.y, near: sample.rgb)
        }
    }

    @Test func duplicateJPEGExifIsRejectedBeforePixelDecode() throws {
        let single = try JPEGReferenceFixture.encoded(width: 256, height: 320,
            top: [224, 32, 32], bottom: [32, 32, 224], orientation: 6)
        let duplicated = JPEGReferenceFixture.addSegment(0xe1,
            Data("Exif\0\0".utf8) + PNGFixture.orientation(8), to: single)
        #expect(throws: ImageReferencePixelsError.invalid) {
            try ImageReferencePixels.inspect(duplicated, mediaType: "image/jpeg", autoFit: false, quick: false)
        }
    }

    @Test func displayP3PNGAndJPEGConvertToSRGB() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
        let pixel: [UInt8] = [180, 80, 120]
        let profile = Data("fixture-p3\0\0".utf8) + (try PNGFixture.compress(p3))
        let png = try PNGFixture.png(colorChunks: [PNGFixture.chunk("iCCP", profile)],
            scanlines: PNGFixture.solidScanlines(pixel))
        let converted = try ImageReferencePixels.decodePNG(png)
        #expect(converted.width == 256 && converted.height == 256)
        expectPixel(converted, x: 90, y: 90, near: [194, 72, 121])

        let jpeg = try JPEGReferenceFixture.encoded(width: 256, height: 256, top: pixel, bottom: pixel,
                                                    colorSpace: CGColorSpace.displayP3)
        #expect(jpeg.range(of: Data("ICC_PROFILE\0".utf8)) != nil)
        let convertedJPEG = try ImageReferencePixels.decode(jpeg, mediaType: "image/jpeg")
        #expect(convertedJPEG.width == 256 && convertedJPEG.height == 256)
        expectPixel(convertedJPEG, x: 90, y: 90, near: [194, 72, 121])
    }

    @Test func fullRangeCICPSDRConvertsLikeTheCorrespondingProfiles() throws {
        let sample: [UInt8] = [180, 80, 120]
        let rows = PNGFixture.solidScanlines(sample)
        let srgb = PNGFixture.chunk("sRGB", Data([0]))
        let codedSRGB = PNGFixture.chunk("cICP", Data([0x01, 0x0d, 0x00, 0x01]))
        let codedP3 = PNGFixture.chunk("cICP", Data([0x0c, 0x0d, 0x00, 0x01]))
        let srgbImage = try ImageReferencePixels.decodePNG(
            PNGFixture.png(colorChunks: [srgb], scanlines: rows))
        let srgbCICP = try ImageReferencePixels.decodePNG(
            PNGFixture.png(colorChunks: [codedSRGB], scanlines: rows))
        #expect(srgbCICP.rgb == srgbImage.rgb)
        expectPixel(srgbCICP, x: 0, y: 0, near: sample.map(Int.init))

        let icc = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
        let embeddedICC = PNGFixture.chunk("iCCP", Data("Display P3\0\0".utf8) + (try PNGFixture.compress(icc)))
        let p3ICC = try ImageReferencePixels.decodePNG(
            PNGFixture.png(colorChunks: [embeddedICC], scanlines: rows))
        for chunks in [[codedP3], [srgb, PNGFixture.gamma(), PNGFixture.chromaticities(), codedP3]] {
            let p3CICP = try ImageReferencePixels.decodePNG(PNGFixture.png(colorChunks: chunks, scanlines: rows))
            #expect(p3CICP.rgb == p3ICC.rgb)
            expectPixel(p3CICP, x: 0, y: 0, near: [194, 72, 121])
        }
    }

    @Test func fullRangeCICPRendersIndexedColorAndNeutralGray() throws {
        let codedP3 = PNGFixture.chunk("cICP", Data([0x0c, 0x0d, 0x00, 0x01]))
        let palette = PNGFixture.chunk("PLTE", Data([180, 80, 120]))
        let indexed = try PNGFixture.png(bitDepth: 1, colorType: 3, colorChunks: [codedP3],
            metadata: [palette], scanlines: PNGFixture.blankScanlines(width: 32, channels: 1))
        let indexedOutput = try ImageReferencePixels.decodePNG(indexed)
        expectPixel(indexedOutput, x: 0, y: 0, near: [194, 72, 121])

        let row = Data([0]) + Data(repeating: 64, count: 256)
        let rows = Data(Array(repeating: row, count: 256).joined())
        let gray = try PNGFixture.png(colorType: 0, colorChunks: [codedP3], scanlines: rows)
        let grayOutput = try ImageReferencePixels.decodePNG(gray)
        expectPixel(grayOutput, x: 0, y: 0, near: [64, 64, 64])
    }

    @Test func unsupportedCICPAndHDRDeclarationsFailBeforePixelDecode() throws {
        let srgb = PNGFixture.chunk("sRGB", Data([0]))
        let p3 = PNGFixture.chunk("cICP", Data([12, 13, 0, 1]))
        let declarations: [[UInt8]] = [
            [255, 13, 0, 1], [1, 255, 0, 1], [1, 13, 1, 1],
            [1, 13, 0, 0], [1, 13, 0, 2], [1, 13, 0],
            [9, 16, 0, 1], [9, 18, 0, 1],
        ]
        for declaration in declarations {
            let png = try PNGFixture.png(colorChunks: [srgb, PNGFixture.chunk("cICP", Data(declaration))])
            #expect(throws: ImageReferencePixelsError.unsupportedColor, "cICP \(declaration)") {
                try ImageReferencePixels.inspect(png, mediaType: "image/png", autoFit: false, quick: false)
            }
        }

        let mastering = PNGFixture.chunk("mDCV", Data([
            0x8a, 0x48, 0x39, 0x08, 0x21, 0x34, 0x9b, 0xaa, 0x19, 0x96, 0x08, 0xfc,
            0x3d, 0x13, 0x40, 0x42, 0x02, 0x62, 0x5a, 0x00, 0x00, 0x00, 0x00, 0x05,
        ]))
        let light = PNGFixture.chunk("cLLI", PNGFixture.word(10_000_000) + PNGFixture.word(4_000_000))
        for chunks in [[mastering], [light], [p3, mastering], [p3, light], [p3, p3]] {
            let png = try PNGFixture.png(colorChunks: chunks)
            #expect(throws: ImageReferencePixelsError.unsupportedColor) {
                try ImageReferencePixels.inspect(png, mediaType: "image/png", autoFit: false, quick: false)
            }
            if chunks == [p3, p3] {
                #expect(throws: ImageReferencePixelsError.unsupportedColor) {
                    try ImageReferencePixels.originalImageMetadata(png, mediaType: "image/png")
                }
            } else {
                let metadata = try ImageReferencePixels.originalImageMetadata(png, mediaType: "image/png")
                #expect(metadata.width == 256 && metadata.colorSpace == nil)
            }
        }

        let palette = PNGFixture.chunk("PLTE", Data([180, 80, 120]))
        let lateCICP = try PNGFixture.png(bitDepth: 1, colorType: 3, colorChunks: [],
            metadata: [palette, p3], scanlines: PNGFixture.blankScanlines(width: 32, channels: 1))
        #expect(throws: ImageReferencePixelsError.unsupportedColor) {
            try ImageReferencePixels.decodePNG(lateCICP)
        }
    }

    @Test func originalAcceptsLargeIDATWithoutChangingReferenceDecodeBudget() async throws {
        let rows = PNGFixture.blankScanlines(width: 4096, height: 3072, channels: 3)
        let idat = try PNGFixture.compress(rows, level: Z_NO_COMPRESSION)
        #expect(idat.count > 32 * 1024 * 1024)
        let input = try PNGFixture.png(width: 4096, height: 3072, idat: idat)
        let metadata = try ImageReferencePixels.originalImageMetadata(input, mediaType: "image/png")
        #expect(metadata.width == 4096 && metadata.height == 3072)
        #expect(throws: ImageReferencePixelsError.resourceLimitExceeded) {
            try ImageReferencePixels.inspect(input, mediaType: "image/png", autoFit: true, quick: false)
        }
        try await withFixture { fixture in
            let source = try await ProjectStore.create(at: fixture.project, name: "Original")
            let target = try await ProjectStore.create(at: fixture.directory.appendingPathComponent("Copy.dproject"), name: "Copy")
            let original = try await source.importWorkflowPNG(input, name: "Large original")
            let copied = try await target.copyWorkflowAsset(original.record.reference, from: source)
            #expect(copied.sha256 == original.record.reference.sha256)
            #expect(try await target.workflowData(copied) == input)
            try await target.close()
            try await source.close()
        }
    }

    @Test func strictAndAutoFitPlanInDisplayedCoordinates() throws {
        for (w, h) in [(2048, 1536), (512, 512), (256, 2048)] {
            let fit = try ImageReferenceFit.plan(width: w, height: h, autoFit: false, quick: false)
            #expect(fit.width == w && fit.height == h && !fit.wasAdjusted)
        }
        for (w, h) in [(4032, 3024), (300, 300)] {
            #expect(throws: ImageReferencePixelsError.unsupportedDimensions(w, h, quick: false)) {
                try ImageReferenceFit.plan(width: w, height: h, autoFit: false, quick: false)
            }
            let error = ImageReferencePixelsError.unsupportedDimensions(w, h, quick: true).presentation
            #expect(error.code == "image.reference.unsupportedDimensionsQuick")
            #expect(error.arguments == ["width": String(w), "height": String(h)])
        }
        for autoFit in [false, true] {
            #expect(throws: ImageReferencePixelsError.tooSmall(255, 1000)) {
                try ImageReferenceFit.plan(width: 255, height: 1000, autoFit: autoFit, quick: false)
            }
            #expect(throws: ImageReferencePixelsError.tooNarrow(4000, 300)) {
                try ImageReferenceFit.plan(width: 4000, height: 300, autoFit: autoFit, quick: false)
            }
        }
        for (w, h, outW, outH) in [(4032, 3024, 2048, 1536), (3000, 2000, 2048, 1344),
                                   (300, 300, 288, 288), (2048, 2048, 2048, 2048)] {
            let fit = try ImageReferenceFit.plan(width: w, height: h, autoFit: true, quick: false)
            #expect(fit.width == outW && fit.height == outH)
            if w == 3000 { #expect(fit.scaledHeight == 1365 && fit.wasScaled && fit.wasCropped) }
        }
        for (rawWidth, rawHeight) in [(4032, 3024), (3024, 4032)] {
            let photo = JPEGReferenceFixture.neutral(width: rawWidth, height: rawHeight)
            let rotated = JPEGReferenceFixture.addSegment(0xe1,
                Data("Exif\0\0".utf8) + PNGFixture.orientation(6), to: photo)
            let fit = try ImageReferencePixels.inspect(rotated, mediaType: "image/jpeg", autoFit: true, quick: true)
            #expect(fit.sourceWidth == rawHeight && fit.sourceHeight == rawWidth)
            #expect(fit.width == (rawWidth > rawHeight ? 1536 : 2048))
            #expect(fit.height == (rawWidth > rawHeight ? 2048 : 1536))
        }
    }

    @Test func centerCropAndHighQualityFitAreDeterministic() throws {
        var rows = Data()
        for y in 0..<301 {
            rows.append(0)
            for x in 0..<300 { rows.append(contentsOf: [UInt8(x % 251), UInt8(y % 251), 63]) }
        }
        let png = try PNGFixture.png(width: 300, height: 301, colorChunks: [], scanlines: rows)
        let first = try ImageReferencePixels.decode(png, mediaType: "image/png", autoFit: true)
        let second = try ImageReferencePixels.decode(png, mediaType: "image/png", autoFit: true)
        #expect(first.width == 288 && first.height == 288)
        expectPixel(first, x: 0, y: 0, near: [6, 6, 63])
        expectPixel(first, x: 287, y: 287, near: [42, 42, 63])
        #expect(first.rgb == second.rgb && first.sourceSHA256 == second.sourceSHA256)

        let jpeg = JPEGReferenceFixture.neutral(width: 3000, height: 2000, progressive: true)
        let scaled = try ImageReferencePixels.decode(jpeg, mediaType: "image/jpeg", autoFit: true)
        #expect(scaled.width == 2048 && scaled.height == 1344)
        expectPixel(scaled, x: 1024, y: 672, near: [128, 128, 128])
        #expect(try ImageReferencePixels.decode(jpeg, mediaType: "image/jpeg", autoFit: true).rgb == scaled.rgb)
    }

    @Test func heicReferenceUsesDisplayedPixelsAndTheOriginalDigest() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 384, height: 256, bitsPerComponent: 8,
            bytesPerRow: 384 * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 192, height: 256))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 192, y: 0, width: 192, height: 256))
        let encoded = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(encoded, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()),
            [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        let bytes = encoded as Data
        let prepared = try ImageReferencePixels.prepare(bytes, mediaType: "image/heic", autoFit: false, quick: false)
        #expect(prepared.fit.sourceWidth == 256 && prepared.fit.sourceHeight == 384)
        #expect(prepared.pixels.width == 256 && prepared.pixels.height == 384)
        let rgb = prepared.pixels.rgb
        #expect(rgb[0] > 200 && rgb[2] < 40)
        #expect(rgb[rgb.count - 1] > 200 && rgb[rgb.count - 3] < 40)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(prepared.pixels.sourceSHA256 == digest)
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "HEIC")
            let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: "image/heic",
                name: "portrait.jpg", operationID: "d.asset.import").record.reference
            #expect(try await store.inspectWorkflowImageReference(ref, autoFit: true, quick: true) == prepared.fit)
            let inputs = try await store.prepareWorkflowImageReferences([ref], runID: UUID())
            let input = try #require(inputs.first)
            #expect(try Data(contentsOf: input.url) == rgb)
            #expect(try await store.workflowData(ref) == bytes)
            try await store.close()
        }
    }

    @Test func corruptContainersUseTypedFailuresDuringInspection() throws {
        let png = try PNGFixture.png()
        let jpeg = JPEGReferenceFixture.neutral()
        var badCRC = png
        badCRC[badCRC.count - 1] ^= 1
        let animated = try PNGFixture.png(metadata: [PNGFixture.chunk("acTL", Data([0, 0, 0, 2, 0, 0, 0, 0]))])
        let huge = try PNGFixture.png(width: 10_001, height: 10_000, idat: Data([1]))
        let cases: [(Data, String, ImageReferencePixelsError)] = [
            (Data(png.dropLast()), "image/png", .invalid),
            (Data(jpeg.dropLast()), "image/jpeg", .invalid),
            (badCRC, "image/png", .invalid),
            (jpeg, "image/png", .formatMismatch),
            (animated, "image/png", .animated),
            (Data(repeating: 0, count: 64 * 1024 * 1024 + 1), "image/png", .inputTooLarge),
            (huge, "image/png", .dimensionsTooLarge),
        ]
        for (bytes, mediaType, error) in cases {
            #expect(throws: error) { try ImageReferencePixels.inspect(bytes, mediaType: mediaType, autoFit: true, quick: true) }
        }
        #expect(ImageReferencePixelsError.animated.presentation.code == "rc.image.animated")
        #expect(ImageReferencePixelsError.invalid.presentation.code == "rc.image.unreadable")
        #expect(ImageReferencePixelsError.dimensionsTooLarge.presentation.code == "rc.image.dimensions")
        let limit = ImageReferencePixelsError.inputTooLarge.presentation
        #expect(limit.code == "rc.image.bytes" && limit.arguments?["limit"] == "64 MiB")
    }

    private func expectPixel(_ output: ImageReferencePixels, x: Int, y: Int, near expected: [Int]) {
        let offset = (y * output.width + x) * 3
        let actual = output.rgb[offset..<(offset + 3)].map(Int.init)
        #expect(zip(actual, expected).allSatisfy { abs($0.0 - $0.1) <= 1 }, "actual \(actual), expected \(expected)")
    }

}

enum PNGFixture {
    static let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])

    static func png(width: Int = 256, height: Int = 256, bitDepth: UInt8 = 8,
                    colorType: UInt8 = 2, interlace: UInt8 = 0, colorChunks: [Data]? = nil,
                    metadata: [Data] = [], scanlines: Data? = nil, idat: Data? = nil) throws -> Data {
        var header = Data()
        header.append(word(UInt32(width)))
        header.append(word(UInt32(height)))
        header.append(contentsOf: [bitDepth, colorType, 0, 0, interlace])
        let channels = (colorType == 6 ? 4 : 3) * Int(bitDepth) / 8
        let stream = try idat ?? compress(scanlines ?? blankScanlines(
            width: width, height: height, channels: channels))
        var result = signature
        result.append(chunk("IHDR", header))
        for item in colorChunks ?? [chunk("sRGB", Data([0]))] { result.append(item) }
        for item in metadata { result.append(item) }
        result.append(chunk("IDAT", stream))
        result.append(chunk("IEND", Data()))
        return result
    }

    static func blankScanlines(width: Int = 256, height: Int = 256, channels: Int) -> Data {
        var result = Data(capacity: height * (width * channels + 1))
        for _ in 0..<height {
            result.append(0)
            result.append(Data(repeating: 0, count: width * channels))
        }
        return result
    }

    static func solidScanlines(_ rgb: [UInt8], width: Int = 256, height: Int = 256) -> Data {
        precondition(rgb.count == 3)
        var result = Data(capacity: height * (width * 3 + 1))
        for _ in 0..<height {
            result.append(0)
            for _ in 0..<width { result.append(contentsOf: rgb) }
        }
        return result
    }

    static func gamma() -> Data { chunk("gAMA", word(45_455)) }

    static func chromaticities() -> Data {
        var values = Data()
        for value: UInt32 in [31_270, 32_900, 64_000, 33_000, 30_000, 60_000, 15_000, 6_000] {
            values.append(word(value))
        }
        return chunk("cHRM", values)
    }

    static func orientation(_ value: UInt16) -> Data {
        var data = Data([0x4d, 0x4d, 0x00, 0x2a, 0, 0, 0, 8, 0, 1])
        data.append(contentsOf: [0x01, 0x12, 0, 3, 0, 0, 0, 1,
                                 UInt8(value >> 8), UInt8(value & 255), 0, 0,
                                 0, 0, 0, 0])
        return data
    }

    static func imageIOEncodedPNG() throws -> Data {
        var rgba = [UInt8](repeating: 255, count: 256 * 256 * 4)
        for pixel in 0..<(256 * 256) {
            rgba[pixel * 4] = 12
            rgba[pixel * 4 + 1] = 34
            rgba[pixel * 4 + 2] = 56
        }
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let image = try #require(CGImage(
            width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 256 * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    static func compress(_ input: Data, level: Int32 = Z_BEST_SPEED) throws -> Data {
        var capacity = compressBound(uLong(input.count))
        var output = Data(count: Int(capacity))
        let status: Int32 = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { target in
                compress2(target.bindMemory(to: UInt8.self).baseAddress, &capacity,
                          source.bindMemory(to: UInt8.self).baseAddress,
                          uLong(input.count), level)
            }
        }
        guard status == Z_OK else { throw FixtureError.compression }
        output.count = Int(capacity)
        return output
    }

    static func chunk(_ type: String, _ payload: Data) -> Data {
        let name = Data(type.utf8)
        var crc: uLong = zlib.crc32(0, nil, 0)
        name.withUnsafeBytes { crc = zlib.crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        payload.withUnsafeBytes { crc = zlib.crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        var result = word(UInt32(payload.count))
        result.append(name)
        result.append(payload)
        result.append(word(UInt32(crc)))
        return result
    }

    static func word(_ value: UInt32) -> Data {
        Data([UInt8((value >> 24) & 255), UInt8((value >> 16) & 255),
              UInt8((value >> 8) & 255), UInt8(value & 255)])
    }

    enum FixtureError: Error { case compression }
}

enum JPEGReferenceFixture {
    static func addSegment(_ marker: UInt8, _ payload: Data, to jpeg: Data) -> Data {
        Data(jpeg.prefix(2)) + segment(marker, payload) + Data(jpeg.dropFirst(2))
    }

    private static func segment(_ marker: UInt8, _ payload: Data) -> Data {
        let size = payload.count + 2
        return Data([0xff, marker, UInt8(size >> 8), UInt8(size & 0xff)]) + payload
    }

    /// One grayscale component, with one-symbol Huffman tables for DC=0 and EOB.
    /// This makes exact neutral gray, including a real two-scan progressive JPEG.
    static func neutral(width: Int = 256, height: Int = 256, progressive: Bool = false) -> Data {
        let blocks = ((width + 7) / 8) * ((height + 7) / 8)
        func entropy(bits: Int) -> Data {
            var bytes = Data(repeating: 0, count: bits / 8)
            if bits % 8 != 0 { bytes.append(UInt8((1 << (8 - bits % 8)) - 1)) }
            return bytes
        }
        let table = Data([1] + Array(repeating: UInt8(0), count: 16))
        let huffman = Data([0]) + table + Data([16]) + table
        let frame = Data([8, UInt8(height >> 8), UInt8(height & 255),
            UInt8(width >> 8), UInt8(width & 255), 1, 1, 0x11, 0])
        var data = Data([0xff, 0xd8])
        data += segment(0xdb, Data([0] + Array(repeating: UInt8(1), count: 64)))
        data += segment(progressive ? 0xc2 : 0xc0, frame)
        data += segment(0xc4, huffman)
        data += segment(0xda, Data([1, 1, 0, 0, progressive ? 0 : 63, 0]))
        data += entropy(bits: progressive ? blocks : blocks * 2)
        if progressive {
            data += segment(0xda, Data([1, 1, 0, 1, 63, 0]))
            data += entropy(bits: blocks)
        }
        return data + Data([0xff, 0xd9])
    }

    static func encoded(width: Int, height: Int, top: [UInt8], bottom: [UInt8], cmyk: Bool = false,
                        colorSpace: CFString? = nil, orientation: Int? = nil) throws -> Data {
        let space: CGColorSpace
        if let colorSpace { space = try #require(CGColorSpace(name: colorSpace)) }
        else { space = cmyk ? CGColorSpaceCreateDeviceCMYK() : CGColorSpaceCreateDeviceRGB() }
        let components = cmyk ? 4 : 3
        let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        let topRow = Data(Array(repeating: top, count: width).joined())
        let bottomRow = Data(Array(repeating: bottom, count: width).joined())
        var pixels = Data()
        for y in 0..<height { pixels += y < height / 2 ? topRow : bottomRow }
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: components * 8, bytesPerRow: width * components, space: space, bitmapInfo: flags,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: 1.0]
        if let orientation { properties[kCGImagePropertyOrientation as String] = orientation }
        CGImageDestinationAddImage(writer, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        return output as Data
    }
}
