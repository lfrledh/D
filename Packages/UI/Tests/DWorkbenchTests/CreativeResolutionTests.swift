#if DEBUG
import AVFoundation
import CoreGraphics
import DInference
import DMedia
@testable import DWorkbench
import Foundation
import Testing
import VideoToolbox

@Suite(.serialized) @MainActor
struct CreativeResolutionTests {
    nonisolated private static func ready(_ video: Bool) -> Bool {
        let size = video ? 256 : 512
        typealias Config = VTSuperResolutionScalerConfiguration
        guard Config.isSupported, Config.supportedScaleFactors.contains(4) else { return false }
        return Config(frameWidth: size, frameHeight: size, scaleFactor: 4, inputType: video ? .video : .image,
            usePrecomputedFlow: false, qualityPrioritization: .normal, revision: Config.defaultRevision)?
            .configurationModelStatus == .ready
    }
    @Test(.enabled(if: ready(false)))
    func image() async throws {
        let store = try await CreativeWorkflowTests.makeStore()
        let source = try await store.publishWorkflowAsset(data: CreativeWorkflowTests.still(), mediaType: "image/png",
            metadata: .init(width: 512, height: 512), name: "Orange", operationID: "d.asset.reference").record.reference
        let node = try #require(WorkflowRegistry.standard.operation(CreativeUpscaler.picture)).definition.makeNode()
        let bytes = try await CreativeWorkflowTests.roundTrip(store: store, node: node, inputs: [("input",source)])
        let pixels = try WorkflowImageProcessor.decode(bytes, codecs: .standard).image
        try #require(pixels.width == 2048 && pixels.height == 2048)
        let data = try #require(pixels.dataProvider?.data)
        defer { withExtendedLifetime(data) {} }
        let raw = try #require(CFDataGetBytePtr(data))
        let center = 1040 * pixels.bytesPerRow + 1024 * 4
        #expect(raw[center] > 160 && raw[center+2] < 130 && raw[center+3] > 230)
        #expect(raw[0] > 200 && raw[1] > 200 && raw[2] > 200)
    }

    @Test(.enabled(if: ready(false)))
    func keepsCoverage() async throws {
        let source = try WorkflowImageProcessor.render(width: 512, height: 512) { ctx in
            ctx.setFillColor(gray: 1, alpha: 0.5)
            ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 512))
        }
        let png = try #require(ImageCodecRegistry.standard.codec(formatID: "png"))
        let data = try png.encode(source, options: png.encodingOptions(quality: nil, background: nil))
        let result = try await CreativeUpscaler.image(data, factor: 4)
        let image = try WorkflowImageProcessor.decode(result.data, codecs: .standard).image
        let bytes = try #require(image.dataProvider?.data)
        defer { withExtendedLifetime(bytes) {} }
        let raw = try #require(CFDataGetBytePtr(bytes))
        #expect((126...130).contains(Int(raw[3])))
        #expect(raw[2047 * 4 + 3] == 0)
    }

    @Test(.enabled(if: ready(true)))
    func video() async throws {
        let job = try MediaScratch()
        defer { try? FileManager.default.removeItem(at: job.url) }
        let url = job.url.appendingPathComponent("source.mp4")
        try await VideoTestMedia.writeMP4(to: url, width: 256, height: 256, frameCount: 6,
            frameRate: .init(numerator: 12), includeAudio: true, toneHz: 440)
        let store = try await CreativeWorkflowTests.makeStore()
        let source = try await store.importWorkflowMediaFile(at: url)
        let node = try #require(WorkflowRegistry.standard.operation(CreativeUpscaler.movie)).definition.makeNode()
        let bytes = try await CreativeWorkflowTests.roundTrip(store: store, node: node, inputs: [("input",source.record.reference)])
        let target = job.url.appendingPathComponent("out.mp4")
        try bytes.write(to: target)
        let meta = try await VideoMediaInspector.inspectImported(at: target)
        #expect(meta.width == 1024 && meta.height == 1024 && meta.frameCount == 6)
        #expect(meta.hasAudio && meta.frameRate == VideoFrameRate(numerator: 12))
        #expect(meta.codec == "h264")
        let asset = AVURLAsset(url: target)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        try #require(reader.startReading())
        var levels = [Int]()
        while let sample = output.copyNextSampleBuffer() {
            let pixel = try #require(CMSampleBufferGetImageBuffer(sample))
            try #require(CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(pixel))
            let offset = CVPixelBufferGetBytesPerRow(pixel) * 512 + 512 * 4
            levels.append(Int(base.load(fromByteOffset: offset, as: UInt8.self)))
        }
        try #require(levels.count == 6)
        for i in 1..<levels.count { #expect(levels[i] > levels[i-1]+10) }
        let samples = try await CreativeVideoTests.readSound(target)
        #expect(try CreativeVideoTests.level(samples, 0.2, 440) > 0.08)
    }

    @Test func unsupportedIsNotResized() async throws {
        for status in [CreativeUpscaler.Config.ModelStatus.downloadRequired, .downloading] {
            do { try CreativeUpscaler.requireReady(status); Issue.record("Missing component was accepted") }
            catch let issue as DIssue {
                #expect(issue.code == (status == .downloadRequired ?
                    "creative.resolution.downloadRequired" : "creative.resolution.downloading"))
            }
        }
        try CreativeUpscaler.requireReady(.ready)
        let bad = Data([0, 1])
        for video in [false, true] {
            #expect(throws: DIssue.self) {
                _ = try CreativeUpscaler.configuration(width: 512, height: 512, factor: 0, video: video)
            }
            let transform = video ? CreativeUpscaler.video : CreativeUpscaler.image
            await #expect(throws: (any Error).self) { _ = try await transform(bad, 4) }
            let task = Task { try await transform(bad, 4) }
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
    }
}
#endif
