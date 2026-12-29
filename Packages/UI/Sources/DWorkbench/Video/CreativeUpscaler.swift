import AVFoundation
import CoreImage
import DInference
import DMedia
import Foundation
import Metal
import VideoToolbox

/// One processor per job. The previous frame reference is advanced only after a
/// successful sequential output. No network action or fallback scaler here.
final class CreativeUpscaler {
    typealias Config = VTSuperResolutionScalerConfiguration
    static let picture = "d.image.superResolution"
    static let movie = "d.video.superResolution"
    static var invalid: DIssue {
        DIssue("Unsupported super-resolution input.", code: "creative.resolution.input")
    }
    static func requireReady(_ status: Config.ModelStatus) throws {
        switch status {
        case .ready: return
        case .downloadRequired:
            throw DIssue("A system super-resolution model must be downloaded first.", code: "creative.resolution.downloadRequired")
        case .downloading:
            throw DIssue("The system super-resolution model is downloading.", code: "creative.resolution.downloading")
        @unknown default: throw invalid
        }
    }
    static func model(width: Int, height: Int, factor: Int, video: Bool) throws -> Config {
        guard Config.isSupported, Config.supportedScaleFactors.contains(factor) else {
            throw DIssue("Super resolution is unavailable on this device at the requested scale.", code: "creative.resolution.unsupported")
        }
        guard (1...1920).contains(width), (1...(video ? 1080 : 1920)).contains(height), (2...8).contains(factor),
              let config = Config(frameWidth: width, frameHeight: height, scaleFactor: factor,
                       inputType: video ? .video : .image, usePrecomputedFlow: false,
                       qualityPrioritization: .normal, revision: Config.defaultRevision),
              config.supportedPixelFormats.contains(kCVPixelFormatType_64RGBAHalf) else { throw invalid }
        try WorkflowImageProcessor.validateDimensions(width: width * factor, height: height * factor)
        return config
    }

    static func configuration(width: Int, height: Int, factor: Int, video: Bool) throws -> Config {
        let config = try model(width: width, height: height, factor: factor, video: video)
        do { try requireReady(config.configurationModelStatus) }
        catch var issue as DIssue {
            // This is the actual processor input after image edge extension.
            issue.arguments = ["width": String(width), "height": String(height), "factor": String(factor)]
            throw issue
        }
        return config
    }
    let context = CIContext(options: [.cacheIntermediates: false])
    let color: CGColorSpace
    let config: Config
    let processor = VTFrameProcessor()
    private let queue: any MTLCommandQueue
    var width: Int { config.frameWidth * config.scaleFactor }
    var height: Int { config.frameHeight * config.scaleFactor }
    var details: [String: String] {
        ["processor":"VideoToolbox", "factor":String(config.scaleFactor), "revision":String(config.revision.rawValue)]
    }
    private var previous: (VTFrameProcessorFrame, VTFrameProcessorFrame)?
    init(_ config: Config) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else { throw Self.invalid }
        self.queue = queue
        self.color = space
        self.config = config
        try processor.startSession(configuration: config)
    }
    deinit { processor.endSession() }

    static func buffer(_ w: Int, _ h: Int, _ format: OSType = kCVPixelFormatType_64RGBAHalf) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let attributes: [CFString:Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                        kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, w, h, format, attributes as CFDictionary, &result) == kCVReturnSuccess,
              let result else { throw invalid }
        return result
    }

    private static func mark(_ buffer: CVPixelBuffer, verify: Bool) throws {
        let flags: CVPixelBufferLockFlags = verify ? .readOnly : []
        guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw invalid }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw invalid }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        for (x,y) in [(0,0), (w/2,h/2), (w-1,h-1)] {
            let red = base.advanced(by: stride * y + x * 8).assumingMemoryBound(to: Float16.self)
            if !verify { red.pointee = .nan }
            else if !red.pointee.isFinite {
                throw DIssue("The processor did not return a valid frame.", code: "creative.resolution.emptyFrame")
            }
        }
    }

    func apply(_ image: CIImage, time: CMTime) async throws -> CVPixelBuffer {
        try Task.checkCancellation()
        guard image.extent == CGRect(x: 0, y: 0, width: config.frameWidth, height: config.frameHeight) else {
            throw Self.invalid
        }
        let input = try Self.buffer(config.frameWidth, config.frameHeight)
        context.render(image, to: input, bounds: image.extent, colorSpace: color)
        let out = try Self.buffer(width, height)
        guard let source = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: time),
              let result = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time),
              let args = VTSuperResolutionScalerParameters(sourceFrame: source, previousFrame: previous?.0,
                previousOutputFrame: previous?.1, opticalFlow: nil,
                submissionMode: config.inputType == .video ? .sequential : .random, destinationFrame: result)
        else { throw Self.invalid }
        // This host can complete the callback API without writing the destination.
        // Feed exactly the same VT processor through a Metal command buffer, await
        // completion even on cancellation, and reject an untouched destination.
        try Self.mark(out, verify: false)
        guard let command = queue.makeCommandBuffer() else { throw Self.invalid }
        processor.process(with: command, parameters: args)
        let completed = await withCheckedContinuation { reply in
            command.addCompletedHandler { item in reply.resume(returning: item.status == .completed && item.error == nil) }
            command.commit()
        }
        try Task.checkCancellation()
        guard completed else { throw Self.invalid }
        try Self.mark(out, verify: true)
        if config.inputType == .video { previous = (source, result) }
        return out
    }

    static func imagePadding(width: Int, height: Int) -> Int {
        min(8, max(0, (1920 - max(width, height)) / 2))
    }

    static func image(_ data: Data, factor: Int) async throws -> TransformedMedia {
        try Task.checkCancellation()
        let image = try WorkflowImageProcessor.decode(data, codecs: .standard).image
        // A constant background acquired a coloured single-pixel edge in the unpadded
        // output. Extend the source at the boundaries within the same model limits.
        let pad = imagePadding(width: image.width, height: image.height)
        let scaler = try CreativeUpscaler(configuration(width: image.width + 2*pad, height: image.height + 2*pad,
                                                        factor: factor, video: false))
        let original = CIImage(cgImage: image)
        let extended = original.clampedToExtent().transformed(by: .init(translationX: CGFloat(pad), y: CGFloat(pad)))
            .cropped(to: CGRect(x: 0, y: 0, width: scaler.config.frameWidth, height: scaler.config.frameHeight))
        let pixels = try await scaler.apply(extended, time: .zero)
        let shift = -CGFloat(pad * factor)
        let rect = CGRect(x: 0, y: 0, width: image.width * factor, height: image.height * factor)
        let produced = CIImage(cvPixelBuffer: pixels).transformed(by: .init(translationX: shift, y: shift))
            .cropped(to: rect).settingAlphaOne(in: rect)
        let layer: CIImage
        if WorkflowImageProcessor.hasAlpha(image) {
            // The trained processor handles colour only. Carry source coverage as a separate matte.
            let mask = original.clampedToExtent().transformed(by: .init(scaleX: CGFloat(factor), y: CGFloat(factor)))
                .cropped(to: rect)
            layer = produced.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputMaskImageKey: mask, kCIInputBackgroundImageKey: CIImage.empty()
            ])
        } else { layer = produced }
        guard let cg = scaler.context.createCGImage(layer, from: produced.extent, format: .RGBA8, colorSpace: scaler.color),
              let codec = ImageCodecRegistry.standard.codec(formatID: "png") else { throw invalid }
        try Task.checkCancellation()
        let bytes = try codec.encode(cg, options: codec.encodingOptions(quality: nil, background: nil))
        let info = try WorkflowImageProcessor.verify(bytes, expectedCodec: codec, expectedWidth: image.width * factor,
                                                     expectedHeight: image.height * factor)
        let product = WorkflowImageProcessor.product(bytes, inspection: info, details: scaler.details)
        try Task.checkCancellation()
        return .init(data: product.data, mediaType: product.mediaType, metadata: product.metadata,
                     details: product.details)
    }
}
