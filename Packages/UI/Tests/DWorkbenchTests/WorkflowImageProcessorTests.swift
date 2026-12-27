import CoreGraphics
import CryptoKit
@testable import DWorkbench
@testable import DMedia
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("Workflow image processor")
struct WorkflowImageProcessorTests {
    @Test(arguments: VideoPhotoFixture.allCases)
    func videoPhotoNormalization(_ photo: VideoPhotoFixture) throws {
        let original = try photo.data()
        let metadata = try ImageReferencePixels.originalImageMetadata(original, mediaType: photo.mediaType)
        let product = try WorkflowImageProcessor.videoFrame(original, mediaType: photo.mediaType,
            metadata: metadata, targetWidth: 64, targetHeight: 64)
        try photo.check(product.data)
        #expect(product.details["converted"] == "true")
        #expect(product.details["originalFormat"] == photo.mediaType)
        #expect(product.details["normalizedOrientation"] == "1")
        #expect(product.details["normalizedColorSpace"] == "sRGB-8-bit")
        #expect(product.details["backgroundPolicy"] == "white")
    }

    @Test func largePhotoResizesButCannotMasqueradeAsAnotherFrame() throws {
        let bytes = try VideoPhotoFixture.largeJPEG.data()
        let product = try WorkflowImageProcessor.process(bytes, operationID: "d.image.resize",
            parameters: ["width": .integer(64), "height": .integer(64), "mode": .text("fit")])
        #expect(try ImageFixture.dimensions(product.data) == .init(width: 64, height: 64))
        #expect(try ImageFixture.pixel(product.data, x: 32, y: 1).alpha == 0)
        #expect(try ImageFixture.pixel(product.data, x: 32, y: 32).alpha == 255)
        for type in ["image/jpeg", "image/heic", "image/png"] {
            #expect(throws: ImageReferencePixelsError.formatMismatch) {
                try WorkflowImageProcessor.videoFrame(bytes, mediaType: type,
                    metadata: .init(width: 6048, height: 8064), targetWidth: 64, targetHeight: 64)
            }
        }
    }

    @Test func transparentPNGConvertsToExplicitWhiteAndBlackJPEGBackgrounds() throws {
        let source = try ImageFixture.png(width: 64, height: 32) { x, _ in
            x < 32 ? (0, 0, 0, 0) : (220, 40, 20, 255)
        }

        let white = try WorkflowImageProcessor.process(
            source, operationID: "d.image.convert",
            parameters: ["format": .text("jpeg"), "quality": .decimal(1),
                         "background": .text("white")])
        let black = try WorkflowImageProcessor.process(
            source, operationID: "d.image.convert",
            parameters: ["format": .text("jpeg"), "quality": .decimal(1),
                         "background": .text("black")])

        #expect(white.mediaType == "image/jpeg")
        #expect(white.metadata.width == 64)
        #expect(white.metadata.height == 32)
        #expect(white.details["backgroundPolicy"] == "white")
        #expect(white.details["alpha"] == "removed")
        let whitePixel = try ImageFixture.pixel(white.data, x: 8, y: 16)
        #expect(whitePixel.red >= 240 && whitePixel.green >= 240 && whitePixel.blue >= 240)

        #expect(black.details["backgroundPolicy"] == "black")
        let blackPixel = try ImageFixture.pixel(black.data, x: 8, y: 16)
        #expect(blackPixel.red <= 15 && blackPixel.green <= 15 && blackPixel.blue <= 15)
    }

    @Test func PNGConversionPreservesAlphaAndNormalizedMetadata() throws {
        let source = try ImageFixture.png(width: 8, height: 8) { x, _ in
            x < 4 ? (0, 0, 0, 0) : (20, 100, 180, 255)
        }
        let result = try WorkflowImageProcessor.process(
            source, operationID: "d.image.convert", parameters: ["format": .text("png")])

        #expect(result.mediaType == "image/png")
        #expect(result.metadata == MediaMetadata(width: 8, height: 8, bitDepth: 8,
                                                 colorSpace: "sRGB"))
        #expect(result.details["originalFormat"] == "png")
        #expect(result.details["outputEncoding"] == "png")
        #expect(result.details["alpha"] == "preserved")
        #expect(try ImageFixture.pixel(result.data, x: 1, y: 4).alpha == 0)
        #expect(try ImageFixture.pixel(result.data, x: 6, y: 4).alpha == 255)
    }

    @Test func resizeFitCentersOnTransparentCanvas() throws {
        let source = try ImageFixture.png(width: 4, height: 2) { _, _ in (30, 200, 60, 255) }
        let result = try WorkflowImageProcessor.process(
            source, operationID: "d.image.resize",
            parameters: ["width": .integer(8), "height": .integer(8), "mode": .text("fit")])

        #expect(result.metadata.width == 8)
        #expect(result.metadata.height == 8)
        #expect(result.mediaType == "image/png")
        #expect(result.details["scalePolicy"] == "fit")
        #expect(result.details["backgroundPolicy"] == "transparent-canvas")
        #expect(try ImageFixture.pixel(result.data, x: 4, y: 0).alpha == 0)
        #expect(try ImageFixture.pixel(result.data, x: 4, y: 4).alpha >= 250)
    }

    @Test func resizeFillCropsAndCoversTheTarget() throws {
        let source = try ImageFixture.png(width: 8, height: 4) { x, _ in
            x < 4 ? (230, 20, 20, 255) : (20, 40, 230, 255)
        }
        let result = try WorkflowImageProcessor.process(
            source, operationID: "d.image.resize",
            parameters: ["width": .integer(4), "height": .integer(4), "mode": .text("fill")])

        #expect(result.metadata.width == 4)
        #expect(result.metadata.height == 4)
        #expect(result.details["scalePolicy"] == "fill")
        #expect(try ImageFixture.pixel(result.data, x: 0, y: 2).red > 150)
        #expect(try ImageFixture.pixel(result.data, x: 3, y: 2).blue > 150)
        #expect(try ImageFixture.pixel(result.data, x: 0, y: 0).alpha == 255)
    }

    @Test func resizeStretchUsesTheExactRequestedGeometry() throws {
        let source = try ImageFixture.png(width: 3, height: 2) { _, _ in (80, 120, 160, 255) }
        let result = try WorkflowImageProcessor.process(
            source, operationID: "d.image.resize",
            parameters: ["width": .integer(7), "height": .integer(5), "mode": .text("stretch")])

        #expect(result.metadata.width == 7)
        #expect(result.metadata.height == 5)
        #expect(result.details["scalePolicy"] == "stretch")
        #expect(try ImageFixture.dimensions(result.data) == ImageFixture.Size(width: 7, height: 5))
    }

    @Test func EXIFOrientationIsAppliedAndRemovedFromTheOutputGeometry() throws {
        let source = try ImageFixture.jpeg(width: 20, height: 30, orientation: 6) { x, _ in
            x < 10 ? (200, 30, 20, 255) : (20, 40, 200, 255)
        }
        let result = try WorkflowImageProcessor.process(
            source, operationID: "d.image.convert", parameters: ["format": .text("png")])

        #expect(result.metadata.width == 30)
        #expect(result.metadata.height == 20)
        #expect(result.details["originalOrientation"] == "6")
        #expect(try ImageFixture.dimensions(result.data) == ImageFixture.Size(width: 30, height: 20))
    }

    @Test func processingNeverMutatesTheSourceData() throws {
        let source = try ImageFixture.png(width: 9, height: 7) { x, y in
            (UInt8(x * 11), UInt8(y * 17), 90, 255)
        }
        let snapshot = source
        let digest = SHA256.hash(data: source)

        _ = try WorkflowImageProcessor.process(
            source, operationID: "d.image.resize",
            parameters: ["width": .integer(13), "height": .integer(11), "mode": .text("stretch")])

        #expect(source == snapshot)
        #expect(SHA256.hash(data: source) == digest)
    }

    @Test func damagedUnsupportedAndOversizedInputsAreRejectedBeforePublication() throws {
        let damaged = Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
        #expect(throws: WorkflowImageProcessorError.corruptImage) {
            try WorkflowImageProcessor.process(
                damaged, operationID: "d.image.convert", parameters: ["format": .text("png")])
        }

        let unsupported = Data("not an image — 路径无关".utf8)
        #expect(throws: WorkflowImageProcessorError.unsupportedFormat) {
            try WorkflowImageProcessor.process(
                unsupported, operationID: "d.image.convert", parameters: ["format": .text("png")])
        }

        let oversizedBytes = Data(count: 64 * 1_024 * 1_024 + 1)
        #expect(throws: WorkflowImageProcessorError.inputTooLarge) {
            try WorkflowImageProcessor.process(
                oversizedBytes, operationID: "d.image.convert", parameters: ["format": .text("png")])
        }
    }

    @Test func disablingJPEGRejectsJPEGWithoutChangingPNGProcessing() throws {
        let pngCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let pngOnly = try ImageCodecRegistry(codecs: [pngCodec])
        let png = try ImageFixture.png(width: 5, height: 3) { _, _ in (20, 40, 60, 255) }
        let pngResult = try WorkflowImageProcessor.process(
            png,
            operationID: "d.image.convert",
            parameters: ["format": .text("png")],
            codecs: pngOnly)

        #expect(pngResult.mediaType == "image/png")
        #expect(pngResult.metadata.width == 5)
        #expect(pngResult.metadata.height == 3)

        let jpeg = try ImageFixture.jpeg(width: 5, height: 3, orientation: 1) {
            _, _ in (20, 40, 60, 255)
        }
        #expect(throws: WorkflowImageProcessorError.unsupportedFormat) {
            try WorkflowImageProcessor.process(
                jpeg,
                operationID: "d.image.convert",
                parameters: ["format": .text("png")],
                codecs: pngOnly)
        }
        #expect(throws: WorkflowImageProcessorError.unsupportedFormat) {
            try WorkflowImageProcessor.process(
                png,
                operationID: "d.image.convert",
                parameters: ["format": .text("jpeg"), "quality": .decimal(0.8),
                             "background": .text("white")],
                codecs: pngOnly)
        }
    }

    @Test func directJPEGCodecRejectsInvalidOptionsAndAcceptsValidatedOptions() throws {
        let jpegCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "jpeg"))
        let image = try ImageFixture.image(width: 4, height: 3) { _, _ in (30, 60, 90, 255) }
        let invalidQualityOptions = [
            ImageCodecEncodingOptions(quality: nil, background: .white),
            ImageCodecEncodingOptions(quality: .nan, background: .white),
            ImageCodecEncodingOptions(quality: -0.01, background: .white),
            ImageCodecEncodingOptions(quality: 1.01, background: .white),
        ]
        for options in invalidQualityOptions {
            #expect(throws: WorkflowImageProcessorError.invalidParameters(
                "JPEG quality 必须为 0...1 的有限小数。", code: "image.processing.parameters.jpegQuality")) {
                try jpegCodec.encode(image, options: options)
            }
        }
        #expect(throws: WorkflowImageProcessorError.invalidParameters("JPEG 必须指定背景。", code: "image.processing.parameters.jpegBackgroundMissing")) {
            try jpegCodec.encode(
                image,
                options: ImageCodecEncodingOptions(quality: 0.8, background: nil))
        }

        let encoded = try jpegCodec.encode(
            image,
            options: ImageCodecEncodingOptions(quality: 0.8, background: .black))
        #expect(jpegCodec.matchesSignature(encoded))
        #expect(try ImageFixture.dimensions(encoded) == ImageFixture.Size(width: 4, height: 3))
    }

    @Test func injectedFixtureCodecRunsThroughTheProcessorWithoutAddingAProductionFormat() throws {
        let pngCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let fixtureCodec = PNGFixtureCodec(base: pngCodec)
        let registry = try ImageCodecRegistry(codecs: [fixtureCodec])
        let source = try ImageFixture.png(width: 6, height: 4) { _, _ in (70, 80, 90, 255) }

        let result = try WorkflowImageProcessor.process(
            source,
            operationID: "d.image.convert",
            parameters: ["format": .text("fixture-png")],
            codecs: registry)

        #expect(result.mediaType == "image/png")
        #expect(result.details["originalFormat"] == "fixture-png")
        #expect(result.details["outputEncoding"] == "fixture-png")
        #expect(result.metadata.width == 6)
        #expect(result.metadata.height == 4)
    }

    @Test func forgedCodecMIMEIsRejectedBeforePublication() throws {
        let pngCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let forged = ForgedMIMEPNGFixtureCodec(base: pngCodec)
        let registry = try ImageCodecRegistry(codecs: [forged])
        let source = try ImageFixture.png(width: 5, height: 3) { _, _ in (10, 30, 50, 255) }

        #expect(throws: WorkflowImageProcessorError.outputVerificationFailed) {
            try WorkflowImageProcessor.process(
                source,
                operationID: "d.image.convert",
                parameters: ["format": .text("fixture-forged-mime")],
                codecs: registry)
        }
    }

    @Test func sameSizeOutputWithAlteredOrientationMetadataIsRejectedBeforePublication() throws {
        let pngCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let jpegCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "jpeg"))
        let alteredCodec = AlteredMetadataJPEGFixtureCodec(base: jpegCodec)
        let codecs: [any ImageCodec] = [
            pngCodec,
            alteredCodec,
        ]
        let registry = try ImageCodecRegistry(codecs: codecs)
        let source = try ImageFixture.png(width: 7, height: 5) { _, _ in (80, 100, 120, 255) }
        let altered = try alteredCodec.encode(
            try ImageFixture.image(width: 7, height: 5) { _, _ in (80, 100, 120, 255) },
            options: ImageCodecEncodingOptions(quality: 0.8, background: .white))

        #expect(try ImageFixture.dimensions(altered) == ImageFixture.Size(width: 7, height: 5))
        #expect(try ImageFixture.orientation(altered) == 6)

        #expect(throws: WorkflowImageProcessorError.outputVerificationFailed) {
            try WorkflowImageProcessor.process(
                source,
                operationID: "d.image.convert",
                parameters: ["format": .text("fixture-jpeg-metadata"),
                             "quality": .decimal(0.8), "background": .text("white")],
                codecs: registry)
        }
    }

    @Test func ambiguousInjectedSignaturesAreRejectedBeforeDecode() throws {
        let pngCodec = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let codecs: [any ImageCodec] = [
            PNGFixtureCodec(base: pngCodec),
            AmbiguousPNGFixtureCodec(),
        ]
        let registry = try ImageCodecRegistry(codecs: codecs)
        let source = try ImageFixture.png(width: 2, height: 2) { _, _ in (1, 2, 3, 255) }

        #expect(throws: WorkflowImageProcessorError.ambiguousFormat) {
            try WorkflowImageProcessor.process(
                source,
                operationID: "d.image.convert",
                parameters: ["format": .text("fixture-png")],
                codecs: registry)
        }
    }

    @Test func registeredFixtureCodecStillRejectsMultipleFrames() throws {
        let tiff = try ImageFixture.multiFrameTIFF()
        var codecs: [any ImageCodec] = ImageCodecRegistry.standard.formatIDs.compactMap {
            ImageCodecRegistry.standard.codec(formatID: $0)
        }
        codecs.append(TIFFFixtureCodec())
        let registry = try ImageCodecRegistry(codecs: codecs)

        #expect(throws: WorkflowImageProcessorError.multipleImages) {
            try WorkflowImageProcessor.process(
                tiff,
                operationID: "d.image.convert",
                parameters: ["format": .text("png")],
                codecs: registry)
        }
    }

    @Test func dimensionsAreRejectedFromPropertiesBeforePixelDecode() throws {
        let source = try ImageFixture.png(width: 8_193, height: 1) { _, _ in (1, 2, 3, 255) }
        #expect(throws: WorkflowImageProcessorError.invalidDimensions) {
            try WorkflowImageProcessor.process(
                source, operationID: "d.image.convert", parameters: ["format": .text("png")])
        }
    }

    @Test func invalidOrImplicitParametersAreRejected() throws {
        let source = try ImageFixture.png(width: 4, height: 4) { _, _ in (1, 2, 3, 255) }
        let invalidResizeParameters: [[String: WorkflowScalar]] = [
            ["width": .integer(0), "height": .integer(4), "mode": .text("fit")],
            ["width": .integer(8_192), "height": .integer(4_097), "mode": .text("fit")],
            ["width": .integer(4), "height": .integer(4), "mode": .text("nearest")],
            ["width": .integer(4), "height": .integer(4), "mode": .text("fit"),
             "surprise": .flag(true)],
        ]
        for parameters in invalidResizeParameters {
            #expect(throws: WorkflowImageProcessorError.self) {
                try WorkflowImageProcessor.process(
                    source, operationID: "d.image.resize", parameters: parameters)
            }
        }

        let invalidJPEGParameters: [[String: WorkflowScalar]] = [
            ["format": .text("jpeg"), "background": .text("white")],
            ["format": .text("jpeg"), "quality": .decimal(1.1), "background": .text("white")],
            ["format": .text("jpeg"), "quality": .decimal(0.8), "background": .text("transparent")],
        ]
        for parameters in invalidJPEGParameters {
            #expect(throws: WorkflowImageProcessorError.self) {
                try WorkflowImageProcessor.process(
                    source, operationID: "d.image.convert", parameters: parameters)
            }
        }

        #expect(throws: WorkflowImageProcessorError.unsupportedOperation("d.image.upscale")) {
            try WorkflowImageProcessor.process(
                source, operationID: "d.image.upscale", parameters: [:])
        }
    }
}

@Suite("Imported still images")
struct ImportedStillImageTests {
    @Test func probeDoesNotPromiseDecodabilityOrAcceptDocuments() {
        #expect(ImportedStillImage.isImage(PNGFixture.signature))
        #expect(ImportedStillImage.isImage(Data("RIFF....WEBP".utf8)))
        #expect(ImportedStillImage.isImage(Data([0, 0, 0, 24]) + Data("ftypavif".utf8)))
        #expect(!ImportedStillImage.isImage(Data("https://example.invalid/photo.jpg".utf8)))
        #expect(!ImportedStillImage.isImage(Data("%PDF-1.4\n".utf8)))
        #expect(!ImportedStillImage.isImage(Data("RIFF....WAVEfmt ".utf8)))
    }

    @Test func clipboardPreservesAllOriginalEncodings() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Originals")
            for photo in [VideoPhotoFixture.transparent, .jpeg, .heic] {
                let data = try photo.data()
                #expect(ImportedStillImage.isImage(data))
                let result = try await store.importWorkflowPNG(data, name: "Clipboard.png")
                #expect(result.asset.mediaType == photo.mediaType)
                #expect(result.record.metadata["convertedFromImageFormat"] == nil)
                #expect(try await store.workflowData(result.record.reference) == data)
            }
            try await store.close()
        }
    }

    @Test func HEICIsAnInputOnlyForTheStandardProcessor() throws {
        let data = try VideoPhotoFixture.heic.data()
        let result = try WorkflowImageProcessor.process(data, operationID: "d.image.convert",
            parameters: ["format": .text("png")])
        #expect(result.details["originalFormat"] == "heic")
        #expect(result.metadata.width == 64 && result.metadata.height == 128)
        #expect(try ImageFixture.pixel(result.data, x: 8, y: 8).red > 200)
        #expect(ImageCodecRegistry.standard.codec(formatID: "heic") == nil)
        let custom = try ImageCodecRegistry(codecs: [PNGImageCodec()])
        #expect(throws: WorkflowImageProcessorError.unsupportedFormat) {
            try WorkflowImageProcessor.process(data, operationID: "d.image.convert",
                parameters: ["format": .text("png")], codecs: custom)
        }
    }

    @Test func referenceModeOnlyLinksByteIdenticalPhotos() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Placement")
            let jpeg = try VideoPhotoFixture.jpeg.data()
            let wrongAudio = fixture.directory.appendingPathComponent("image.wav")
            try jpeg.write(to: wrongAudio, options: .withoutOverwriting)
            let linked = try await store.importWorkflowFile(at: wrongAudio, mode: .reference)
            #expect(linked.asset.mediaType == "image/jpeg")
            #expect(linked.asset.fileLocations?.locations.first?.role == .externalOriginal)
            #expect(try await store.workflowData(linked.record.reference) == jpeg)

            let rgb = try ImageFixture.image(width: 8, height: 4) { x, _ in
                x < 4 ? (180, 80, 120, 255) : (0, 0, 0, 0)
            }
            let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
            let tagged = try #require(rgb.copy(colorSpace: p3))
            let tiff = try ImageFixture.encode(tagged, type: .tiff, orientation: 6)
            let wrongVideo = fixture.directory.appendingPathComponent("image.mp4")
            try tiff.write(to: wrongVideo, options: .withoutOverwriting)
            let result = try await store.importWorkflowMediaFile(at: wrongVideo, mode: .reference)
            #expect(result.asset.fileLocations == nil)
            #expect(result.record.metadata["origin"] == "explicit-file-snapshot")
            #expect(result.record.metadata["convertedFromImageFormat"] == "TIFF")
            #expect(result.asset.mediaType == "image/png")
            #expect(result.asset.metadata.width == 4 && result.asset.metadata.height == 8)
            let ref = result.record.reference
            let png = try await store.workflowData(ref)
            #expect(png.starts(with: PNGFixture.signature))
            let color = try ImageFixture.pixel(png, x: 1, y: 1)
            #expect(abs(Int(color.red) - 194) <= 2 && abs(Int(color.green) - 72) <= 2)
            #expect(try ImageFixture.pixel(png, x: 1, y: 6).alpha == 0)
            #expect(try Data(contentsOf: wrongVideo) == tiff)
            try await store.close()
            try FileManager.default.moveItem(at: wrongVideo, to: fixture.directory.appendingPathComponent("moved.tiff"))
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(try await reopened.workflowData(ref) == png)
            let saved = try await reopened.assetMetadataSnapshot(id: ref.assetID, reference: ref)
            #expect(saved.record?.metadata["convertedFromImageFormat"] == "TIFF")
            try await reopened.close()
        }
    }

    private static func gif(animated: Bool) -> Data {
        let header = Data("GIF89a".utf8) + Data([1, 0, 1, 0, 0x80, 0, 0, 0, 0, 0, 255, 255, 255])
        let frame = Data([0x21, 0xf9, 4, 0, 10, 0, 0, 0, 0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2])
        var bytes = header + frame + Data([0x44, 1, 0])
        if animated { bytes += frame + Data([0x4c, 1, 0]) }
        bytes.append(0x3b)
        return bytes
    }

    @Test func singleFrameGIFAndBitmapBecomePNG() throws {
        // 1 × 1, 24-bit Windows BMP with a padded row. No encoder dependency.
        let bmp = Data([
            0x42, 0x4d, 58, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0,
            40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 24, 0,
            0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 60, 40, 20, 0
        ])
        for (input, name) in [(Self.gif(animated: false), "GIF"), (bmp, "BMP")] {
            #expect(ImportedStillImage.isImage(input))
            let product = try ImportedStillImage.prepare(input)
            #expect(product.details["convertedFromImageFormat"] == name)
            #expect(product.data.starts(with: PNGFixture.signature))
            #expect(try ImageFixture.dimensions(product.data) == .init(width: 1, height: 1))
        }
    }

    @Test func originalDimensionsAreIndependentOfResizeOutputLimits() throws {
        let source = try ImageFixture.image(width: 8_193, height: 2) { _, _ in (60, 0, 0, 128) }
        let tiff = try ImageFixture.encode(source, type: .tiff, orientation: nil)
        let product = try ImportedStillImage.prepare(tiff)
        #expect(try ImageFixture.dimensions(product.data) == .init(width: 8_193, height: 2))
        #expect(try ImageFixture.pixel(product.data, x: 8_192, y: 1).alpha == 128)
    }

    @Test func failuresLeaveProjectAndSourceUnchanged() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Rejection")
            let before = await store.snapshot()
            let apng = try PNGFixture.png(metadata: [PNGFixture.chunk("acTL", Data([0, 0, 0, 2, 0, 0, 0, 0]))])
            let huge = try PNGFixture.png(width: 10_001, height: 10_000, idat: Data([1]))
            let broken = try PNGFixture.png(idat: Data([1, 2, 3]))
            let cases = [(try ImageFixture.multiFrameTIFF(), "rc.image.animated"),
                         (Self.gif(animated: true), "rc.image.animated"),
                         (apng, "rc.image.animated"), (broken, "rc.image.unreadable"),
                         (huge, "rc.image.dimensions"), (PNGFixture.signature, "rc.image.unreadable")]
            for (bytes, code) in cases {
                do {
                    _ = try await store.importWorkflowPNG(bytes, name: "Bad")
                    Issue.record("Unexpected image admission")
                } catch let issue as DIssue {
                    #expect(issue.code == code)
                }
            }
            let file = fixture.directory.appendingPathComponent("oversized.caf")
            try PNGFixture.signature.write(to: file, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(ImageReferencePixels.maximumInputBytes + 1))
            try handle.close()
            do {
                _ = try await store.importWorkflowMediaFile(at: file, mode: .reference)
                Issue.record("Unexpected oversized image admission")
            } catch let issue as DIssue {
                #expect(issue.code == "rc.image.bytes")
                #expect(issue.arguments?["limit"] == "64 MiB")
            }
            #expect(try AssetLocationFiles.fingerprint(file).byteCount == Int64(ImageReferencePixels.maximumInputBytes + 1))
            #expect(await store.snapshot() == before)
            try await store.close()
        }
    }
}

enum VideoPhotoFixture: String, CaseIterable, Sendable {
    case jpeg, heic, displayP3, transparent, largeJPEG

    var mediaType: String {
        switch self {
        case .jpeg, .largeJPEG: "image/jpeg"
        case .heic: "image/heic"
        case .displayP3, .transparent: "image/png"
        }
    }

    func data() throws -> Data {
        switch self {
        case .largeJPEG:
            return JPEGReferenceFixture.neutral(width: 8064, height: 6048)
        case .jpeg:
            return try ImageFixture.jpeg(width: 128, height: 64, orientation: 6) { x, _ in
                x < 64 ? (230, 20, 0, 255) : (0, 5, 230, 255)
            }
        case .heic:
            // Local x265 red/blue split, one HEVC item, irot=3. No encoder required at test time.
            return try #require(Data(base64Encoded:
                "AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAABRm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAA" +
                "DnBpdG0AAAAAAAEAAAAeaWxvYwAAAABEAAABAAEAAAABAAABZgAAACMAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABo" +
                "dmMxAAAAAMppcHJwAAAAq2lwY28AAAB2aHZjQwEBYAAAAJAAAAAAAB7wAPz9+PgAAA8DoAABABhAAQwB//8BYAAAAwCQAAAD" +
                "AAADAB6VmAmhAAEAKUIBAQFgAAADAJAAAAMAAAMAHqAQIEFllZpJMrwFoCAAAAMAIAAAAwMhogABAAdEAcFytCJAAAAAFGlz" +
                "cGUAAAAAAAAAgAAAAEAAAAAQcGl4aQAAAAADCAgIAAAACWlyb3QDAAAAF2lwbWEAAAAAAAAAAQABBIECA4QAAAArbWRhdAAA" +
                "AB8oAa8dgPfPgP/xzB/KXhczla7HU//Uz8eZlH9SZGq+"))
        case .displayP3:
            let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
            let profile = Data("fixture-p3\0\0".utf8) + (try PNGFixture.compress(p3))
            return try PNGFixture.png(colorChunks: [PNGFixture.chunk("iCCP", profile)],
                scanlines: PNGFixture.solidScanlines([180, 80, 120]))
        case .transparent:
            return try ImageFixture.png(width: 64, height: 64) { x, _ in
                x < 32 ? (0, 0, 0, 0) : (128, 0, 0, 128)
            }
        }
    }

    func check(_ bytes: Data) throws {
        #expect(bytes.starts(with: PNGFixture.signature))
        let size = try ImageFixture.dimensions(bytes)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try #require(image.colorSpace)
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        #expect(CFEqual(space, srgb))
        #expect(image.bitsPerComponent == 8)
        #expect([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo))
        let pixel = try ImageFixture.pixel(bytes, x: 8, y: 8)
        switch self {
        case .jpeg, .heic:
            #expect(size == .init(width: 32, height: 64))
            #expect(pixel.red > 200 && pixel.blue < 40)
            let bottom = try ImageFixture.pixel(bytes, x: 8, y: 52)
            #expect(bottom.blue > 200 && bottom.red < 40)
        case .largeJPEG:
            #expect(size == .init(width: 64, height: 48))
            #expect(abs(Int(pixel.red) - 128) <= 2)
        case .displayP3:
            #expect(size == .init(width: 64, height: 64))
            #expect(abs(Int(pixel.red) - 194) <= 2 && abs(Int(pixel.green) - 72) <= 2)
            #expect(abs(Int(pixel.blue) - 121) <= 2)
        case .transparent:
            #expect(pixel.red == 255 && pixel.green == 255 && pixel.blue == 255 && pixel.alpha == 255)
            let half = try ImageFixture.pixel(bytes, x: 50, y: 8)
            #expect(half.red == 255 && half.alpha == 255)
            #expect(abs(Int(half.green) - 127) <= 1 && abs(Int(half.blue) - 127) <= 1)
        }
    }
}

private enum ImageFixture {
    struct Size: Equatable {
        let width: Int
        let height: Int
    }

    struct Pixel {
        let red: UInt8
        let green: UInt8
        let blue: UInt8
        let alpha: UInt8
    }

    enum FixtureError: Error {
        case imageCreation
        case encoding
        case decoding
    }

    static func png(width: Int, height: Int,
                    pixels: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) throws -> Data {
        try encode(image(width: width, height: height, pixels: pixels), type: .png,
                   orientation: nil)
    }

    static func jpeg(width: Int, height: Int, orientation: Int,
                     pixels: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) throws -> Data {
        try encode(image(width: width, height: height, pixels: pixels), type: .jpeg,
                   orientation: orientation)
    }

    static func multiFrameTIFF() throws -> Data {
        let first = try image(width: 3, height: 2) { _, _ in (10, 20, 30, 255) }
        let second = try image(width: 3, height: 2) { _, _ in (40, 50, 60, 255) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.tiff.identifier as CFString, 2, nil) else {
            throw FixtureError.encoding
        }
        CGImageDestinationAddImage(destination, first, nil)
        CGImageDestinationAddImage(destination, second, nil)
        guard CGImageDestinationFinalize(destination) else { throw FixtureError.encoding }
        return output as Data
    }

    static func image(width: Int, height: Int,
                      pixels: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) throws -> CGImage {
        var bytes = [UInt8]()
        bytes.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = pixels(x, y)
                bytes.append(pixel.0)
                bytes.append(pixel.1)
                bytes.append(pixel.2)
                bytes.append(pixel.3)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue
                    | CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent) else {
            throw FixtureError.imageCreation
        }
        return image
    }

    static func encode(_ image: CGImage, type: UTType, orientation: Int?) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, type.identifier as CFString, 1, nil) else {
            throw FixtureError.encoding
        }
        var properties: [CFString: Any] = [:]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        if type == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = 1.0 }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw FixtureError.encoding }
        return output as Data
    }

    static func dimensions(_ data: Data) throws -> Size {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue else {
            throw FixtureError.decoding
        }
        return Size(width: width, height: height)
    }

    static func orientation(_ data: Data) throws -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [String: Any],
              let orientation = (properties[kCGImagePropertyOrientation as String]
                as? NSNumber)?.intValue else {
            throw FixtureError.decoding
        }
        return orientation
    }

    static func pixel(_ data: Data, x: Int, y: Int) throws -> Pixel {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              x >= 0, y >= 0, x < image.width, y < image.height,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw FixtureError.decoding
        }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        let rendered = bytes.withUnsafeMutableBytes { storage -> Bool in
            guard let baseAddress = storage.baseAddress,
                  let context = CGContext(data: baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: colorSpace, bitmapInfo: bitmapInfo) else {
                return false
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0,
                                          width: image.width, height: image.height))
            return true
        }
        guard rendered else { throw FixtureError.decoding }
        let offset = (y * image.width + x) * 4
        return Pixel(red: bytes[offset], green: bytes[offset + 1],
                     blue: bytes[offset + 2], alpha: bytes[offset + 3])
    }
}

private struct TIFFFixtureCodec: ImageCodec {
    let formatID = "fixture-tiff"
    let mediaType = "image/tiff"
    let typeIdentifier = UTType.tiff.identifier
    let alphaPolicy = ImageCodecAlphaPolicy.preserve

    func matchesSignature(_ data: Data) -> Bool {
        data.starts(with: [0x49, 0x49, 0x2a, 0x00])
            || data.starts(with: [0x4d, 0x4d, 0x00, 0x2a])
    }

    func encodingOptions(
        quality: WorkflowScalar?,
        background: WorkflowScalar?
    ) throws -> ImageCodecEncodingOptions {
        ImageCodecEncodingOptions(quality: nil, background: nil)
    }

    func encode(_ image: CGImage, options: ImageCodecEncodingOptions) throws -> Data {
        throw TIFFFixtureError.encodingIsNotPartOfThisFixture
    }

    private enum TIFFFixtureError: Error {
        case encodingIsNotPartOfThisFixture
    }
}

private struct PNGFixtureCodec: ImageCodec {
    let formatID = "fixture-png"
    let base: any ImageCodec

    var mediaType: String { base.mediaType }
    var typeIdentifier: String { base.typeIdentifier }
    var alphaPolicy: ImageCodecAlphaPolicy { base.alphaPolicy }

    func matchesSignature(_ data: Data) -> Bool {
        base.matchesSignature(data)
    }

    func encodingOptions(
        quality: WorkflowScalar?,
        background: WorkflowScalar?
    ) throws -> ImageCodecEncodingOptions {
        try base.encodingOptions(quality: quality, background: background)
    }

    func encode(_ image: CGImage, options: ImageCodecEncodingOptions) throws -> Data {
        try base.encode(image, options: options)
    }
}

private struct ForgedMIMEPNGFixtureCodec: ImageCodec {
    let formatID = "fixture-forged-mime"
    let mediaType = "image/jpeg"
    let base: any ImageCodec

    var typeIdentifier: String { base.typeIdentifier }
    var alphaPolicy: ImageCodecAlphaPolicy { base.alphaPolicy }

    func matchesSignature(_ data: Data) -> Bool {
        base.matchesSignature(data)
    }

    func encodingOptions(
        quality: WorkflowScalar?,
        background: WorkflowScalar?
    ) throws -> ImageCodecEncodingOptions {
        try base.encodingOptions(quality: quality, background: background)
    }

    func encode(_ image: CGImage, options: ImageCodecEncodingOptions) throws -> Data {
        try base.encode(image, options: options)
    }
}

private struct AlteredMetadataJPEGFixtureCodec: ImageCodec {
    let formatID = "fixture-jpeg-metadata"
    let base: any ImageCodec

    var mediaType: String { base.mediaType }
    var typeIdentifier: String { base.typeIdentifier }
    var alphaPolicy: ImageCodecAlphaPolicy { base.alphaPolicy }

    func matchesSignature(_ data: Data) -> Bool {
        base.matchesSignature(data)
    }

    func encodingOptions(
        quality: WorkflowScalar?,
        background: WorkflowScalar?
    ) throws -> ImageCodecEncodingOptions {
        try base.encodingOptions(quality: quality, background: background)
    }

    func encode(_ image: CGImage, options: ImageCodecEncodingOptions) throws -> Data {
        try ImageFixture.encode(image, type: .jpeg, orientation: 6)
    }
}

private struct AmbiguousPNGFixtureCodec: ImageCodec {
    let formatID = "fixture-png-conflict"
    let mediaType = "application/x-fixture-png-conflict"
    let typeIdentifier = "org.example.fixture-png-conflict"
    let alphaPolicy = ImageCodecAlphaPolicy.preserve

    func matchesSignature(_ data: Data) -> Bool {
        data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
    }

    func encodingOptions(
        quality: WorkflowScalar?,
        background: WorkflowScalar?
    ) throws -> ImageCodecEncodingOptions {
        ImageCodecEncodingOptions(quality: nil, background: nil)
    }

    func encode(_ image: CGImage, options: ImageCodecEncodingOptions) throws -> Data {
        throw AmbiguousFixtureError.encodingIsNotPartOfThisFixture
    }

    private enum AmbiguousFixtureError: Error {
        case encodingIsNotPartOfThisFixture
    }
}
