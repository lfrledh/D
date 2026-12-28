#if DEBUG
import AVFoundation
import CoreImage
import DInference
import Foundation
import VideoToolbox

extension CreativeUpscaler {
    static func video(_ bytes: Data, factor: Int) async throws -> TransformedMedia {
        try Task.checkCancellation()
        let job = try MediaScratch()
        defer { job.remove() }
        let url = try job.stage(bytes, name: "input.mp4")
        let meta = try await VideoMediaInspector.inspectImported(at: url)
        try job.validate()
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw invalid }
        let transform = try await track.load(.preferredTransform)
        guard transform == .identity else { throw invalid }
        let scaler = try CreativeUpscaler(configuration(width: meta.width, height: meta.height, factor: factor, video: true))
        let file = job.url.appendingPathComponent("video.mp4")
        let period = CMTime(value: Int64(meta.frameRate.denominator), timescale: meta.frameRate.numerator)
        let duration = CMTimeMultiply(period, multiplier: Int32(meta.frameCount))
        try await scaler.encode(asset, track, frames: meta.frameCount, period: period, into: file)
        let finished = try AssetLocationFiles.fingerprint(file)
        try job.track(file, finished)
        guard finished.byteCount <= 512 * 1024 * 1024 else { throw Self.invalid }
        try job.validate()
        try Task.checkCancellation()
        let product: URL
        if meta.hasAudio {
            product = job.url.appendingPathComponent("mix.mp4")
            try await restoreSound(from: asset, over: file, into: product, duration: duration)
            try job.track(product, AssetLocationFiles.fingerprint(product))
        } else { product = file }
        try job.validate()
        let output = try await VideoMediaInspector.inspectImported(at: product)
        guard output.width == scaler.width, output.height == scaler.height,
              output.frameCount == meta.frameCount, output.frameRate == meta.frameRate,
              output.hasAudio == meta.hasAudio else { throw invalid }
        let read = try AssetLocationFiles.read(product, maximum: 512 * 1024 * 1024)
        guard output.contentSHA256 == DChecksum.sha256(read.data) else { throw ProjectStoreError.externalModification }
        try job.validate()
        try Task.checkCancellation()
        return .init(data: read.data, mediaType: "video/mp4",
                     metadata: .init(width: scaler.width, height: scaler.height, video: output), details: scaler.details)
    }

    private static func restoreSound(from original: AVAsset, over video: URL, into out: URL,
                                     duration: CMTime) async throws {
        let source = AVURLAsset(url: video)
        let composition = AVMutableComposition()
        guard let image = try await source.loadTracks(withMediaType: .video).first,
              let sound = try await original.loadTracks(withMediaType: .audio).first,
              let v = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let a = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw invalid }
        let range = CMTimeRange(start: .zero, duration: duration)
        try v.insertTimeRange(range, of: image, at: .zero)
        let clip = CMTimeRangeGetIntersection(try await sound.load(.timeRange), otherRange: range)
        try a.insertTimeRange(clip, of: sound, at: clip.start)
        guard let copy = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw invalid
        }
        try Task.checkCancellation()
        copy.fileLengthLimit = 512 * 1024 * 1024
        try await copy.export(to: out, as: .mp4)
    }

    private func encode(_ source: AVAsset, _ track: AVAssetTrack, frames: Int, period: CMTime, into url: URL) async throws {
        let reader = try AVAssetReader(asset: source)
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        guard reader.canAdd(stream) else { throw Self.invalid }
        reader.add(stream)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let lane = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey:false]])
        lane.mediaTimeScale = period.timescale
        writer.movieTimeScale = period.timescale
        guard writer.canAdd(lane) else { throw Self.invalid }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: lane, sourcePixelBufferAttributes: nil)
        writer.add(lane)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? Self.invalid }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            try Task.checkCancellation()
            let pts = CMTimeMultiply(period, multiplier: Int32(index))
            guard let sample = stream.copyNextSampleBuffer(), let raw = CMSampleBufferGetImageBuffer(sample),
                  CMSampleBufferGetPresentationTimeStamp(sample) == pts else { throw reader.error ?? Self.invalid }
            let result = try await apply(CIImage(cvPixelBuffer: raw), time: pts)
            let encoded = try Self.buffer(width, height, kCVPixelFormatType_32BGRA)
            context.render(CIImage(cvPixelBuffer: result), to: encoded,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: color)
            let limit = ContinuousClock.now.advanced(by: .seconds(30))
            while !lane.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < limit else { throw writer.error ?? Self.invalid }
                try await Task.sleep(for: .milliseconds(4))
            }
            if index % 8 == 0 {
                let written = try AssetLocationFiles.fingerprint(url)
                guard written.byteCount <= 512 * 1024 * 1024 else { throw Self.invalid }
            }
            guard adaptor.append(encoded, withPresentationTime: pts) else { throw writer.error ?? Self.invalid }
        }
        guard stream.copyNextSampleBuffer() == nil && reader.status == .completed else { throw reader.error ?? Self.invalid }
        writer.endSession(atSourceTime: CMTimeMultiply(period, multiplier: Int32(frames)))
        lane.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Self.invalid }
    }
}
#endif
