@preconcurrency import AVFoundation
import AudioToolbox
import CryptoKit
import DInference
import Darwin
import Foundation
import VideoToolbox

public enum VideoMediaInspector {
    public static func inspect(at url: URL, expected: VideoRequest,
                               timeoutSeconds: Double = 60) async throws -> VideoAssetMetadata {
        let policy = try VideoOutputInspectionPolicy.resolve(for: expected)
        let result = try await inspectShape(at: url, expected: VideoMediaShape(width: expected.width, height: expected.height,
            frameCount: expected.frameCount, frameRate: expected.frameRate), policy: SoundTrack(requiredAudioSampleRate: policy.requiredAudioSampleRate),
            timeoutSeconds: timeoutSeconds)
        try result.validate(matching: expected)
        return result
    }

    /// Bounded import of either silent H264 or H264 with one AAC track. An import
    /// never acquires a model identity from the media that happens to be present.
    public static func inspectImported(at url: URL, timeoutSeconds: Double = 60) async throws -> VideoAssetMetadata {
        try await inspectShape(at: url, expected: nil, policy: nil, timeoutSeconds: timeoutSeconds)
    }

    static func inspectCopy(at url: URL, request: InferenceRequest?, archived: WorkflowMediaOutput? = nil) async throws -> VideoAssetMetadata {
        switch request?.input {
        case .video(let video)?: return try await inspect(at: url, expected: video)
        case .declared(let call)?: return try await inspect(at: url, call: call, archived: archived)
        default: return try await inspectImported(at: url)
        }
    }

    private struct SoundTrack: Sendable { let requiredAudioSampleRate: Int? }

    static func inspect(at url: URL, call: EngineInvocation, archived: WorkflowMediaOutput? = nil) async throws -> VideoAssetMetadata {
        let format = try DeclaredVideoFormat(call, archived: archived)
        let shape = VideoMediaShape(width: format.width, height: format.height, frameCount: format.frameCount,
                                    frameRate: format.frameRate)
        // A signed generation has its own rational clock. A 17-frame output
        // played at 1/8 fps is valid even though imports stop at 120 seconds.
        try shape.validateGeneratedClock()
        let inspected = try await inspectShape(at: url, expected: shape,
            policy: SoundTrack(requiredAudioSampleRate: format.policy.requiredAudioSampleRate), timeoutSeconds: 60)
        try inspected.validate(matching: format)
        return inspected
    }

    private static func inspectShape(at url: URL, expected: VideoMediaShape?, policy: SoundTrack?,
                                     timeoutSeconds: Double) async throws -> VideoAssetMetadata {
        guard timeoutSeconds.isFinite, timeoutSeconds > 0 else {
            throw VideoInspectionError.invalid("检查期限必须是正有限秒数", presentationCode: "media.video.invalid.invalidInspectionDeadline")
        }
        let maximumBytes = try expected.map { try readBudget(for: $0) } ?? (512 * 1_024 * 1_024)
        let controller = VideoInspectionCancellation(
            deadline: ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        )

        return try await withTaskCancellationHandler {
            let deadline = Task<Void, Never> {
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
                catch { return }
                controller.stop(.timedOut)
            }
            do {
                let metadata = try await inspectFile(at: url, expected: expected, policy: policy,
                                                     maximumBytes: maximumBytes,
                                                     controller: controller)
                try controller.finishSuccessfully()
                deadline.cancel()
                _ = await deadline.result
                return metadata
            } catch {
                deadline.cancel()
                _ = await deadline.result
                let terminalError = controller.terminalError
                controller.finishAfterFailure()
                if let terminalError { throw terminalError }
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            controller.stop(.cancelled)
        }
    }

    public static func contentSHA256(at url: URL, maximumBytes: UInt64) throws -> String {
        let opened = try VideoSafeFile.open(url, maximumBytes: maximumBytes)
        defer { Darwin.close(opened.descriptor) }
        let digest = try VideoSafeFile.sha256(descriptor: opened.descriptor,
                                              byteCount: opened.identity.size,
                                              checkpoint: .contentHashChunk,
                                              hook: VideoInspectionTestHooks.checkpoint)
        try VideoSafeFile.verifyUnchanged(url, descriptor: opened.descriptor,
                                          initialIdentity: opened.identity,
                                          maximumBytes: maximumBytes)
        return digest
    }

    private static func inspectFile(at url: URL, expected requestedShape: VideoMediaShape?,
                                    policy: SoundTrack?, maximumBytes: UInt64,
                                    controller: VideoInspectionCancellation) async throws -> VideoAssetMetadata {
        let opened = try VideoSafeFile.open(url, maximumBytes: maximumBytes)
        defer { Darwin.close(opened.descriptor) }
        VideoInspectionTestHooks.reach(.descriptorOpened)
        try VideoSafeFile.validateMP4(descriptor: opened.descriptor, byteCount: opened.identity.size)
        let initialHash = try VideoSafeFile.sha256(descriptor: opened.descriptor,
                                                   byteCount: opened.identity.size,
                                                   controller: controller,
                                                   checkpoint: .initialHashChunk,
                                                   hook: VideoInspectionTestHooks.checkpoint)
        try controller.check()

        let loader = VideoDescriptorResourceLoader(
            descriptor: opened.descriptor, byteCount: opened.identity.size,
            checkpoint: VideoInspectionTestHooks.checkpoint
        )
        let assetURL = URL(string: "dverified-video://verified/asset.mp4")!
        let asset = AVURLAsset(url: assetURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        controller.install(loader: loader)
        controller.install(asset: asset)
        defer {
            loader.requestStop()
            asset.cancelLoading()
            asset.resourceLoader.setDelegate(nil, queue: nil)
            loader.stopAndDrain()
        }
        try controller.check()

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard videoTracks.count == 1 else {
            throw VideoInspectionError.invalid("MP4 必须且只能包含一条视频轨", presentationCode: "media.video.invalid.mp4RequiresOneVideoTrack")
        }
        let hasAudio = !audioTracks.isEmpty
        guard audioTracks.count <= 1 else {
            throw VideoInspectionError.invalid("MP4 包含额外的音轨、视频轨或其他轨道", presentationCode: "media.video.invalid.mp4HasExtraTracks")
        }
        if hasAudio {
            let allTracks = try await asset.load(.tracks)
            guard allTracks.count == 2 else {
                throw VideoInspectionError.invalid("音视频 MP4 包含额外轨道", presentationCode: "media.video.invalid.audiovisualMp4HasExtraTracks")
            }
        }
        let movieDuration: CMTime?
        if hasAudio {
            movieDuration = try VideoSafeFile.movieDuration(
                descriptor: opened.descriptor, byteCount: opened.identity.size, controller: controller)
        } else {
            movieDuration = nil
        }
        if let policy {
            guard hasAudio == (policy.requiredAudioSampleRate != nil) else {
                throw VideoInspectionError.invalid("音轨数量与执行配方不符", presentationCode: "media.video.invalid.audioTrackCountMismatch")
            }
        }
        let track = videoTracks[0]
        let transform = try await track.load(.preferredTransform)
        guard requestedShape == nil || transform == .identity else {
            throw VideoInspectionError.invalid("视频轨方向变换必须为恒等变换", presentationCode: "media.video.invalid.videoTransformMustBeIdentity")
        }
        let descriptions = try await track.load(.formatDescriptions)
        guard !descriptions.isEmpty,
              requestedShape == nil || descriptions.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 }) else {
            throw VideoInspectionError.invalid("视频轨必须只使用 H264 编码", presentationCode: "media.video.invalid.videoCodecMustBeH264")
        }
        let expected: VideoMediaShape
        let imported: VideoImportFindings?
        if let requestedShape {
            expected = requestedShape
            imported = nil
        } else {
            // Discover only from the same descriptor-backed asset and deadline used
            // by the full decoder. No second URL open or unbounded probe is allowed.
            try controller.check()
            let frame = try await track.load(.minFrameDuration)
            try controller.check()
            let range = try await track.load(.timeRange)
            try controller.check()
            // An initial empty edit can hide a delayed picture behind a zero track start.
            let segments = try await track.load(.segments)
            try controller.check()
            let pictureStart = segments.first(where: { !$0.isEmpty })?.timeMapping.target.start ?? range.start
            let start = range.start == .zero ? pictureStart : range.start
            let findings = VideoImportFindings(transform: transform, start: start,
                codecs: descriptions.map { CMFormatDescriptionGetMediaSubType($0) })
            imported = findings
            let duration = start == range.start ? range.duration : CMTimeSubtract(CMTimeRangeGetEnd(range), start)
            guard let description = descriptions.first,
                  frame.isNumeric, frame > .zero, frame.value <= Int32.max,
                  duration.isNumeric, duration > .zero else {
                throw findings.unsupported ?? .invalid("需要明确恒定帧时钟", presentationCode: "media.video.invalid.constantFrameClockRequired")
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            let count = duration.seconds / frame.seconds
            let invalidCount = VideoInspectionError.limit("导入视频帧数必须有界且与时长一致", presentationCode: "media.video.limit.importedFrameCountInvalid")
            guard count.isFinite, count > 0, count <= 7200 else {
                throw findings.unsupported ?? invalidCount
            }
            guard abs(count - count.rounded()) < 0.000001,
                  exactTime(duration, equals: CMTimeMultiply(frame, multiplier: Int32(count.rounded()))) else {
                throw findings.variableRate(invalidCount)
            }
            // The container may encode 24 fps as 12288/512. Canonicalize the
            // rational clock so imported and generated records describe the same media.
            var a = Int64(frame.timescale), b = frame.value
            while b != 0 { let remainder = a % b; a = b; b = remainder }
            expected = VideoMediaShape(width: Int(dimensions.width), height: Int(dimensions.height),
                frameCount: Int(count.rounded()), frameRate: .init(numerator: frame.timescale / Int32(a),
                                                                 denominator: Int32(frame.value / a)))
            do { try expected.validateImportBudget() }
            catch {
                if let failure = findings.unsupported { throw failure }
                throw error
            }
        }
        guard descriptions.allSatisfy({ description in
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            return Int(dimensions.width) == expected.width && Int(dimensions.height) == expected.height
        }) else {
            if let failure = imported?.unsupported { throw failure }
            throw VideoInspectionError.invalid("编码尺寸与固定生成请求不一致", presentationCode: "media.video.invalid.encodedDimensionsMismatch")
        }

        let expectedDuration = CMTime(value: Int64(expected.frameCount) * Int64(expected.frameRate.denominator),
                                      timescale: expected.frameRate.numerator)
        let frameDuration = CMTime(value: Int64(expected.frameRate.denominator),
                                   timescale: expected.frameRate.numerator)
        let assetDuration = try await asset.load(.duration)
        let timeRange = try await track.load(.timeRange)
        let headerFailure = imported?.unsupported
        if headerFailure == nil {
            guard timeRange.start == .zero,
                  exactTime(timeRange.duration, equals: expectedDuration) else {
                throw VideoInspectionError.invalid("视频起点或有理数时长与固定生成请求不一致", presentationCode: "media.video.invalid.videoTimingMismatch")
            }
            if !hasAudio {
                guard exactTime(assetDuration, equals: expectedDuration) else {
                    throw VideoInspectionError.invalid("无声视频容器时长与请求不一致", presentationCode: "media.video.invalid.silentContainerDurationMismatch")
                }
            }
        }
        try controller.check()

        // A bounded compressed pass can identify VFR even for an unsupported header.
        // Never submit those samples to the decoder.
        do {
            try verifyCompressedTiming(asset: asset, track: track, expected: expected,
                                       allowsReordering: imported != nil || hasAudio, imported: imported,
                                       controller: controller)
        } catch {
            try controller.check()
            if let headerFailure {
                // Preserve a combined diagnosis if the compressed pass found
                // variable timing. A reader failure cannot erase header facts.
                if let timing = error as? VideoInspectionError,
                   case .invalid(_, _, let facts) = timing, facts["videoImportVariableRate"] == "true" {
                    throw timing
                }
                throw headerFailure
            }
            throw error
        }
        if let headerFailure { throw headerFailure }

        let audioTrack: InspectedAudioHeader?
        if let source = audioTracks.first, let movieDuration {
            audioTrack = try await inspectAudioHeader(
                source, assetDuration: assetDuration, movieDuration: movieDuration,
                videoDuration: expectedDuration,
                frameDuration: frameDuration, expectedSampleRate: policy?.requiredAudioSampleRate,
                controller: controller
            )
        } else {
            audioTrack = nil
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            AVVideoDecompressionPropertiesKey: [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false
            ]
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VideoInspectionError.invalid("无法建立独立的软件视频解码输出", presentationCode: "media.video.invalid.softwareDecodeOutputUnavailable")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw VideoInspectionError.invalid("无法开始完整视频解码：\(reader.error?.localizedDescription ?? "未知原因")", presentationCode: "media.video.invalid.videoDecodeStartFailed", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.unknown")))
        }

        do {
            try decodeEveryFrame(from: output, reader: reader, expected: expected,
                                 controller: controller)
        } catch {
            // AVAssetReader requires start/copy/cancel to remain on this single owner.
            cancelAndDrain(reader, output: output)
            throw error
        }
        guard reader.status == .completed else {
            reader.cancelReading()
            throw VideoInspectionError.invalid("视频未完整解码：\(reader.error?.localizedDescription ?? "读取被中断")", presentationCode: "media.video.invalid.videoDecodeIncomplete", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.interrupted")))
        }
        try controller.check()
        let audioMetadata: VideoAudioTrackMetadata?
        if let audioTrack {
            audioMetadata = try decodeEveryAudioSample(asset: asset, track: audioTrack.track,
                                                       sampleRate: audioTrack.sampleRate, channels: audioTrack.channels,
                                                       videoDuration: expectedDuration, frameDuration: frameDuration,
                                                       controller: controller)
            try controller.check()
        } else {
            audioMetadata = nil
        }
        VideoInspectionTestHooks.reach(.afterFullDecode)
        try controller.check()

        let finalHash = try VideoSafeFile.sha256(descriptor: opened.descriptor,
                                                 byteCount: opened.identity.size,
                                                 controller: controller,
                                                 checkpoint: .finalHashChunk,
                                                 hook: VideoInspectionTestHooks.checkpoint)
        guard finalHash == initialHash else {
            throw VideoInspectionError.changed("视频内容在检查期间发生改变", presentationCode: "media.video.changed.videoChangedDuringInspection")
        }
        try VideoSafeFile.verifyUnchanged(url, descriptor: opened.descriptor,
                                          initialIdentity: opened.identity,
                                          maximumBytes: maximumBytes)

        let metadata = VideoAssetMetadata(
            width: expected.width, height: expected.height, frameCount: expected.frameCount,
            frameRate: expected.frameRate,
            durationNumerator: Int64(expected.frameCount) * Int64(expected.frameRate.denominator),
            durationDenominator: expected.frameRate.numerator, codec: "h264", hasAudio: hasAudio,
            byteCount: opened.identity.size, contentSHA256: initialHash, audioTrack: audioMetadata
        )
        try metadata.validateStoredMedia()
        VideoInspectionTestHooks.reach(.beforeSuccessfulFinish)
        try controller.check()
        return metadata
    }

    private static func decodeEveryFrame(from output: AVAssetReaderTrackOutput,
                                         reader: AVAssetReader, expected: VideoMediaShape,
                                         controller: VideoInspectionCancellation) throws {
        let frameDuration = CMTime(value: Int64(expected.frameRate.denominator),
                                   timescale: expected.frameRate.numerator)
        var frameIndex = 0
        while true {
            try controller.check()
            VideoInspectionTestHooks.reach(.decodedSampleRead)
            try controller.check()
            guard let sample = output.copyNextSampleBuffer() else { break }
            try controller.check()
            guard frameIndex < expected.frameCount else {
                throw VideoInspectionError.invalid("解码帧数超过固定生成请求", presentationCode: "media.video.invalid.decodedFrameCountExceeded")
            }
            guard CMSampleBufferDataIsReady(sample) else {
                throw VideoInspectionError.invalid("视频包含未就绪的解码帧", presentationCode: "media.video.invalid.decodedFrameNotReady")
            }
            let expectedPTS = CMTime(value: Int64(frameIndex) * Int64(expected.frameRate.denominator),
                                     timescale: expected.frameRate.numerator)
            let actualPTS = CMSampleBufferGetPresentationTimeStamp(sample)
            let actualDuration = CMSampleBufferGetDuration(sample)
            guard exactTime(actualPTS, equals: expectedPTS) else {
                throw VideoInspectionError.invalid("第 \(frameIndex) 帧的解码 PTS 不连续", presentationCode: "media.video.invalid.decodedFramePTSDiscontinuous", arguments: ["frameIndex": String(describing: frameIndex)])
            }
            if actualDuration.isNumeric,
               (actualDuration <= .zero || !exactTime(actualDuration, equals: frameDuration)) {
                throw VideoInspectionError.invalid("第 \(frameIndex) 帧的解码时长与采样表矛盾", presentationCode: "media.video.invalid.decodedFrameDurationMismatch", arguments: ["frameIndex": String(describing: frameIndex)])
            }
            guard let image = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetWidth(image) == expected.width,
                  CVPixelBufferGetHeight(image) == expected.height else {
                throw VideoInspectionError.invalid("第 \(frameIndex) 帧未完整解码为预期尺寸", presentationCode: "media.video.invalid.decodedFrameDimensionsMismatch", arguments: ["frameIndex": String(describing: frameIndex)])
            }
            frameIndex += 1
        }
        guard reader.status == .completed, frameIndex == expected.frameCount else {
            throw VideoInspectionError.invalid(
                "视频完整解码得到 \(frameIndex) 帧，预期 \(expected.frameCount) 帧；\(reader.error?.localizedDescription ?? "读取未完成")"
            , presentationCode: "media.video.invalid.decodedFrameCountMismatch", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.incomplete")) .merging(["actualFrameCount": String(describing: frameIndex), "expectedFrameCount": String(describing: expected.frameCount)]) { _, value in value })
        }
    }

    private static func verifyCompressedTiming(asset: AVAsset, track: AVAssetTrack,
                                               expected: VideoMediaShape, allowsReordering: Bool, imported: VideoImportFindings?,
                                               controller: VideoInspectionCancellation) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VideoInspectionError.invalid("无法建立 H264 采样表检查器", presentationCode: "media.video.invalid.h264SampleInspectorUnavailable")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw VideoInspectionError.invalid("无法读取 H264 采样表：\(reader.error?.localizedDescription ?? "未知原因")", presentationCode: "media.video.invalid.h264SampleTableReadFailed", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.unknown")))
        }
        let frameDuration = CMTime(value: Int64(expected.frameRate.denominator),
                                   timescale: expected.frameRate.numerator)
        let expectedEnd = CMTime(value: Int64(expected.frameCount) * Int64(expected.frameRate.denominator),
                                 timescale: expected.frameRate.numerator)
        var frameIndex = 0
        var actualEnd = CMTime.invalid
        var grid = VideoPresentationGrid(frameDuration: frameDuration, frameCount: expected.frameCount,
                                         imported: imported)
        do {
            while true {
                try controller.check()
                VideoInspectionTestHooks.reach(.compressedSampleRead)
                try controller.check()
                guard let sample = output.copyNextSampleBuffer() else { break }
                try controller.check()
                let sampleCount = CMSampleBufferGetNumSamples(sample)
                if sampleCount == 0 {
                    // AVAssetReader may emit drain/empty-edit/end-duration markers.
                    // They carry no frame and cannot contribute to the PTS grid.
                    continue
                }
                guard sampleCount == 1, frameIndex < expected.frameCount else {
                    throw VideoInspectionError.invalid("H264 采样表不是每帧一个样本", presentationCode: "media.video.invalid.h264SamplesPerFrameInvalid")
                }
                let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                let rawDuration = CMSampleBufferGetDuration(sample)
                let rawDTS = CMSampleBufferGetDecodeTimeStamp(sample)
                if allowsReordering {
                    let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                    let duration = CMSampleBufferGetOutputDuration(sample)
                    try grid.record(pts: pts, duration: duration, dts: CMSampleBufferGetOutputDecodeTimeStamp(sample),
                                    rawPTS: rawPTS, rawDuration: rawDuration, rawDTS: rawDTS)
                    let end = CMTimeAdd(pts, duration)
                    if !actualEnd.isNumeric || end > actualEnd { actualEnd = end }
                } else {
                    let pts = rawPTS, duration = rawDuration, decodeTime = rawDTS
                    guard duration > .zero, exactTime(duration, equals: frameDuration) else {
                        throw VideoInspectionError.invalid("H264 样本时长不连续", presentationCode: "media.video.invalid.h264SampleDurationDiscontinuous")
                    }
                    let expectedPTS = CMTime(value: Int64(frameIndex) * Int64(expected.frameRate.denominator),
                                             timescale: expected.frameRate.numerator)
                    guard exactTime(pts, equals: expectedPTS) else {
                        throw VideoInspectionError.invalid("第 \(frameIndex) 个 H264 样本的 PTS 不连续", presentationCode: "media.video.invalid.h264SamplePTSDiscontinuous", arguments: ["frameIndex": String(describing: frameIndex)])
                    }
                    if decodeTime.isNumeric, !exactTime(decodeTime, equals: pts) {
                        throw VideoInspectionError.invalid("H264 视频包含重排帧", presentationCode: "media.video.invalid.h264ReorderedFrames")
                    }
                    actualEnd = CMTimeAdd(pts, duration)
                }
                frameIndex += 1
            }
            try controller.check()
        } catch {
            cancelAndDrain(reader, output: output)
            throw error
        }
        guard reader.status == .completed, frameIndex == expected.frameCount,
              (!allowsReordering || grid.isComplete),
              exactTime(actualEnd, equals: expectedEnd) else {
            throw VideoInspectionError.invalid("H264 采样表未证明完整帧数与有理数终点", presentationCode: "media.video.invalid.h264FrameCountOrEndpointUnverified")
        }
    }

    private struct InspectedAudioHeader {
        let track: AVAssetTrack
        let sampleRate: Int
        let channels: Int
    }

    private static func inspectAudioHeader(_ track: AVAssetTrack, assetDuration: CMTime,
                                           movieDuration: CMTime,
                                           videoDuration: CMTime, frameDuration: CMTime,
                                           expectedSampleRate: Int?,
                                           controller: VideoInspectionCancellation) async throws -> InspectedAudioHeader {
        try controller.check()
        let descriptions = try await track.load(.formatDescriptions)
        let range = try await track.load(.timeRange)
        try controller.check()
        guard !descriptions.isEmpty else { throw VideoInspectionError.invalid("AAC 音轨没有格式说明", presentationCode: "media.video.invalid.aacFormatDescriptionMissing") }
        var sampleRate: Int?
        var channels: Int?
        for description in descriptions {
            guard let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mFormatID == kAudioFormatMPEG4AAC,
                  let rate = Int(exactly: basic.mSampleRate),
                  VideoAudioTrackMetadata.supportsAAC(rate: rate, channels: Int(basic.mChannelsPerFrame)),
                  expectedSampleRate == nil || basic.mChannelsPerFrame == 2,
                  channels.map({ $0 == Int(basic.mChannelsPerFrame) }) ?? true,
                  expectedSampleRate.map({ $0 == rate }) ?? true,
                  sampleRate.map({ $0 == rate }) ?? true else {
                throw VideoInspectionError.invalid("AAC 声道或采样率与本次要求不符", presentationCode: "media.video.invalid.aacFormatMismatch")
            }
            sampleRate = rate
            channels = Int(basic.mChannelsPerFrame)
        }
        guard let sampleRate, let channels, range.start.isNumeric, range.duration.isNumeric,
              range.duration > .zero, assetDuration.isNumeric else {
            throw VideoInspectionError.invalid("AAC 音轨时间范围无效", presentationCode: "media.video.invalid.aacTimeRangeInvalid")
        }
        let tolerance = audioVisualTolerance(frameDuration: frameDuration, sampleRate: sampleRate)
        let audioEnd = CMTimeAdd(range.start, range.duration)
        guard audioEnd.isNumeric else { throw VideoInspectionError.invalid("AAC 音轨终点无效", presentationCode: "media.video.invalid.aacEndpointInvalid") }
        let trackEnd = max(videoDuration.seconds, audioEnd.seconds)
        guard assetDuration.timescale > 0, movieDuration.isNumeric,
              movieDuration.timescale > 0 else {
            throw VideoInspectionError.invalid("容器时钟无效", presentationCode: "media.video.invalid.containerClockInvalid")
        }
        let assetTick = 1 / Double(assetDuration.timescale)
        let movieTick = 1 / Double(movieDuration.timescale)
        guard abs(range.start.seconds) <= tolerance,
              abs(audioEnd.seconds - videoDuration.seconds) <= tolerance,
              // AVFoundation may report the video presentation end even when a
              // valid AAC tail makes mvhd longer. The raw movie clock below is
              // authoritative; the API summary must stay within the track ends.
              assetDuration.seconds >= min(videoDuration.seconds, audioEnd.seconds) - assetTick,
              assetDuration.seconds <= trackEnd + assetTick,
              abs(movieDuration.seconds - trackEnd) <= movieTick else {
            throw VideoInspectionError.invalid("AAC 音轨或容器时间线与视频不符", presentationCode: "media.video.invalid.aacContainerTimelineMismatch")
        }
        return InspectedAudioHeader(track: track, sampleRate: sampleRate, channels: channels)
    }

    private static func decodeEveryAudioSample(asset: AVAsset, track: AVAssetTrack,
                                               sampleRate: Int, channels: Int, videoDuration: CMTime,
                                               frameDuration: CMTime,
                                               controller: VideoInspectionCancellation) throws -> VideoAudioTrackMetadata {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoInspectionError.invalid("无法建立 AAC PCM 解码输出", presentationCode: "media.video.invalid.aacPCMOutputUnavailable") }
        reader.add(output)
        guard reader.startReading() else {
            throw VideoInspectionError.invalid("无法开始 AAC 完整解码：\(reader.error?.localizedDescription ?? "未知原因")", presentationCode: "media.video.invalid.aacDecodeStartFailed", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.unknown")))
        }
        var firstPTS: CMTime?
        var nextPTS: CMTime?
        var decodedCount: Int64 = 0
        do {
            while true {
                try controller.check()
                VideoInspectionTestHooks.reach(.audioDecodedSampleRead)
                try controller.check()
                guard let sample = output.copyNextSampleBuffer() else { break }
                try controller.check()
                guard CMSampleBufferDataIsReady(sample),
                      let format = CMSampleBufferGetFormatDescription(sample),
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      basic.mFormatID == kAudioFormatLinearPCM,
                      basic.mSampleRate == Double(sampleRate), basic.mChannelsPerFrame == UInt32(channels),
                      basic.mBitsPerChannel == 32,
                      (basic.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
                      (basic.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0,
                      (basic.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0,
                      basic.mFramesPerPacket == 1, basic.mBytesPerFrame == UInt32(channels * 4),
                      let bytes = CMSampleBufferGetDataBuffer(sample) else {
                    throw VideoInspectionError.invalid("AAC 未按原声道完整解码为 PCM", presentationCode: "media.video.invalid.aacStereoDecodeIncomplete")
                }
                let count = CMSampleBufferGetNumSamples(sample)
                let (minimumBytes, byteOverflow) = count.multipliedReportingOverflow(by: channels * 4)
                let (sum, countOverflow) = decodedCount.addingReportingOverflow(Int64(count))
                guard count > 0, !byteOverflow, !countOverflow,
                      CMBlockBufferGetDataLength(bytes) >= minimumBytes else {
                    throw VideoInspectionError.invalid("PCM 样本数量或数据长度无效", presentationCode: "media.video.invalid.pcmSampleCountOrLengthInvalid")
                }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let duration = CMTime(value: Int64(count), timescale: Int32(sampleRate))
                guard pts.isNumeric, !pts.isIndefinite,
                      nextPTS.map({ exactTime(pts, equals: $0) }) ?? true else {
                    throw VideoInspectionError.invalid("AAC PCM 时间线不连续", presentationCode: "media.video.invalid.aacPCMTimelineDiscontinuous")
                }
                let declaredDuration = CMSampleBufferGetDuration(sample)
                if declaredDuration.isNumeric && !exactTime(declaredDuration, equals: duration) {
                    throw VideoInspectionError.invalid("AAC PCM 时长与样本数矛盾", presentationCode: "media.video.invalid.aacPCMDurationMismatch")
                }
                if firstPTS == nil { firstPTS = pts }
                nextPTS = CMTimeAdd(pts, duration)
                decodedCount = sum
            }
            try controller.check()
        } catch {
            cancelAndDrain(reader, output: output)
            throw error
        }
        guard reader.status == .completed, let firstPTS, let nextPTS, decodedCount > 0,
              firstPTS.timescale > 0, nextPTS.isNumeric else {
            throw VideoInspectionError.invalid("AAC PCM 未完整解码：\(reader.error?.localizedDescription ?? "读取未完成")", presentationCode: "media.video.invalid.aacPCMDecodeIncomplete", arguments: DIssue.causeArguments(for: reader.error ?? DIssue(code: "media.read.incomplete")))
        }
        let tolerance = audioVisualTolerance(frameDuration: frameDuration, sampleRate: sampleRate)
        guard abs(firstPTS.seconds) <= tolerance,
              abs(nextPTS.seconds - videoDuration.seconds) <= tolerance else {
            throw VideoInspectionError.invalid("AAC PCM 与视频时间线未对齐", presentationCode: "media.video.invalid.aacPCMVideoTimelineMismatch")
        }
        return VideoAudioTrackMetadata(codec: "aac", sampleRate: sampleRate, channels: channels,
            decodedSampleCount: decodedCount, startNumerator: firstPTS.value,
            startDenominator: firstPTS.timescale, durationNumerator: decodedCount,
            durationDenominator: Int32(sampleRate))
    }

    private static func audioVisualTolerance(frameDuration: CMTime, sampleRate: Int) -> Double {
        frameDuration.seconds + 2 * 1024 / Double(sampleRate)
    }

    private static func cancelAndDrain(_ reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        if reader.status == .reading || reader.status == .unknown { reader.cancelReading() }
        while reader.status == .reading { _ = output.copyNextSampleBuffer() }
    }

    fileprivate static func exactTime(_ value: CMTime, equals expected: CMTime) -> Bool {
        value.isValid && value.isNumeric && !value.isIndefinite &&
            expected.isValid && expected.isNumeric && CMTimeCompare(value, expected) == 0
    }

    private static func readBudget(for expected: VideoMediaShape) throws -> UInt64 {
        let (pixels, pixelOverflow) = UInt64(expected.width).multipliedReportingOverflow(by: UInt64(expected.height))
        let (frameBytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 3)
        let (rawBytes, frameOverflow) = frameBytes.multipliedReportingOverflow(by: UInt64(expected.frameCount))
        let (budget, budgetOverflow) = rawBytes.addingReportingOverflow(1_048_576)
        guard !pixelOverflow, !byteOverflow, !frameOverflow, !budgetOverflow else {
            throw VideoInspectionError.limit("视频读取预算发生整数溢出", presentationCode: "media.video.limit.videoReadBudgetOverflow")
        }
        return budget
    }
}

/// Only import failures carry these facts. Older records and fixed generation
/// requests can use the same diagnostic codes without changing their meaning.
struct VideoImportFindings {
    let start: CMTime
    private var arguments: [String: String] = [:]

    init(transform: CGAffineTransform, start: CMTime, codecs: [FourCharCode]) {
        self.start = start
        if transform != .identity {
            // A nonidentity translation/scale alone is not evidence of rotation.
            let rotated = transform.b != 0 || transform.c != 0 || (transform.a < 0 && transform.d < 0)
            arguments[rotated ? "videoImportRotation" : "videoImportTransform"] = String(describing: transform)
        }
        if start.isNumeric, start != .zero {
            arguments["videoImportStart"] = "\(start.value)/\(start.timescale)"
        }
        if let codec = codecs.first(where: { $0 != kCMVideoCodecType_H264 }) {
            arguments["videoImportCodec"] = Self.codecName(codec)
        }
    }

    private static func codecName(_ codec: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: codec >> $0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return String(format: "0x%08X", codec) }
        let name = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        switch name {
        case "hvc1", "hev1": return "HEVC"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "mp4v": return "MPEG-4"
        case "": return String(format: "0x%08X", codec)
        default: return name
        }
    }

    var unsupported: VideoInspectionError? {
        if arguments["videoImportRotation"] != nil || arguments["videoImportTransform"] != nil {
            return .invalid("视频轨方向变换必须为恒等变换", presentationCode: "media.video.invalid.videoTransformMustBeIdentity", arguments: arguments)
        }
        if arguments["videoImportCodec"] != nil {
            return .invalid("视频轨必须只使用 H264 编码", presentationCode: "media.video.invalid.videoCodecMustBeH264", arguments: arguments)
        }
        if arguments["videoImportStart"] != nil {
            return .invalid("视频起点或有理数时长与固定生成请求不一致", presentationCode: "media.video.invalid.videoTimingMismatch", arguments: arguments)
        }
        return nil
    }

    func variableRate(_ diagnostic: VideoInspectionError) -> VideoInspectionError {
        var facts = arguments
        facts["videoImportVariableRate"] = "true"
        switch diagnostic {
        case .invalid(let text, let code, _): return .invalid(text, presentationCode: code, arguments: facts)
        case .limit(let text, let code, _): return .limit(text, presentationCode: code, arguments: facts)
        default: return diagnostic
        }
    }
}

/// Compressed samples arrive in decode order. Only the presentation clock
/// after MP4 edits must cover the exact grid, once per frame.
struct VideoPresentationGrid {
    private let frameDuration: CMTime
    private let frameCount: Int
    private let imported: VideoImportFindings?
    private var seen = Set<Int>()
    private var previousDTS: CMTime?
    private var previousRawDTS: CMTime?
    private var implicitDTS: Bool?

    init(frameDuration: CMTime, frameCount: Int, imported: VideoImportFindings?) {
        self.frameDuration = frameDuration
        self.frameCount = frameCount
        self.imported = imported
    }

    var isComplete: Bool { seen.count == frameCount }

    mutating func record(pts: CMTime, duration: CMTime, dts: CMTime,
                         rawPTS: CMTime, rawDuration: CMTime, rawDTS: CMTime) throws {
        guard duration > .zero, VideoMediaInspector.exactTime(duration, equals: frameDuration) else {
            let failure = VideoInspectionError.invalid("H264 样本时长不连续", presentationCode: "media.video.invalid.h264SampleDurationDiscontinuous")
            throw imported?.variableRate(failure) ?? failure
        }
        // Without a separate decode clock only display-order samples are valid.
        // Never fill a hole in an explicit DTS series or infer DTS for generated AV.
        let rawFailure = VideoInspectionError.invalid("H264 原始解码时间或时长无效", presentationCode: "media.video.invalid.h264DecodeTimingInvalid")
        let implicit = imported != nil && (!rawDTS.isValid || !dts.isValid)
        if implicit {
            guard !rawDTS.isValid || VideoMediaInspector.exactTime(rawDTS, equals: rawPTS),
                  !dts.isValid || VideoMediaInspector.exactTime(dts, equals: pts) else {
                throw rawFailure
            }
        }
        let rawDecode = implicit ? rawPTS : rawDTS
        let decode = implicit ? pts : dts
        guard rawDuration > .zero, VideoMediaInspector.exactTime(rawDuration, equals: frameDuration) else {
            throw imported?.variableRate(rawFailure) ?? rawFailure
        }
        guard rawPTS.isNumeric, rawDecode.isNumeric, !rawDecode.isIndefinite,
              implicitDTS.map({ $0 == implicit }) ?? true,
              previousRawDTS.map({ rawDecode > $0 }) ?? true else {
            throw rawFailure
        }
        guard pts.isNumeric, pts >= .zero else {
            throw VideoInspectionError.invalid("H264 展示时间无效", presentationCode: "media.video.invalid.h264PresentationTimeInvalid")
        }
        let start = imported?.start ?? .zero
        let relative = start == .zero ? pts : CMTimeSubtract(pts, start)
        let position = relative.seconds / frameDuration.seconds
        let coverage = VideoInspectionError.invalid("H264 展示时间未唯一覆盖完整帧网格", presentationCode: "media.video.invalid.h264PresentationCoverageInvalid")
        guard position.isFinite, position >= 0, position < Double(frameCount),
              let index = Int(exactly: position.rounded()), index < frameCount else { throw coverage }
        let expectedPTS = CMTime(value: Int64(index) * frameDuration.value, timescale: frameDuration.timescale)
        guard VideoMediaInspector.exactTime(relative, equals: expectedPTS) else {
            throw imported?.variableRate(coverage) ?? coverage
        }
        guard !seen.contains(index) else { throw coverage }
        guard decode.isNumeric, !decode.isIndefinite, decode <= pts,
              previousDTS.map({ decode > $0 }) ?? true else {
            throw VideoInspectionError.invalid("H264 解码时间无效或不递增", presentationCode: "media.video.invalid.h264DecodeTimeNotIncreasing")
        }
        seen.insert(index)
        previousDTS = decode
        previousRawDTS = rawDecode
        implicitDTS = implicit
    }
}

/// Decoded file geometry is separate from a model generation request.
private struct VideoMediaShape: Sendable {
    let width: Int
    let height: Int
    let frameCount: Int
    let frameRate: VideoFrameRate
    func validateGeneratedClock() throws {
        try frameRate.validate()
        let (_, overflow) = Int64(frameCount).multipliedReportingOverflow(by: Int64(frameRate.denominator))
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 32 * 1_024 * 1_024, (1...7200).contains(frameCount), !overflow,
              Double(frameRate.numerator) / Double(frameRate.denominator) <= 120 else {
            throw InferenceFailure.invalidRequest("Invalid generated video clock")
        }
    }
    func validateImportBudget() throws {
        try frameRate.validate()
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 32 * 1_024 * 1_024,
              (1...7200).contains(frameCount),
              Double(frameRate.numerator) / Double(frameRate.denominator) <= 120,
              Double(frameCount) * Double(frameRate.denominator) / Double(frameRate.numerator) <= 120 else {
            throw VideoInspectionError.limit("当前导入支持120秒以内、最多7200帧的有界视频；原件未改变", presentationCode: "media.video.limit.videoImportLimits")
        }
    }
}

enum VideoInspectionError: Error, LocalizedError, Sendable {
    case invalid(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case limit(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case changed(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case unavailable(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case io(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalid(let reason, _, _): "视频验证失败：\(reason)"
        case .limit(let reason, _, _): "视频超出安全读取范围：\(reason)"
        case .changed(let reason, _, _): "视频身份验证失败：\(reason)"
        case .unavailable(let reason, _, _): "视频文件不可用：\(reason)"
        case .io(let reason, _, _): "视频文件操作失败：\(reason)"
        case .timedOut: "视频检查超过期限，读取和解码已停止。"
        }
    }

    var presentation: DIssue {
        switch self {
        case .invalid(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.video.invalid", arguments: arguments)
        case .limit(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.video.limit", arguments: arguments)
        case .changed(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.video.changed", arguments: arguments)
        case .unavailable(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.video.unavailable", arguments: arguments)
        case .io(_, let code, let arguments): return .init(localizedDescription, code: code ?? "media.video.io", arguments: arguments)
        case .timedOut: return .init(localizedDescription, code: "media.video.timedOut")
        }
    }
}

private struct VideoFileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: UInt64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            throw VideoInspectionError.invalid("目标必须是本地普通文件", presentationCode: "media.video.invalid.localRegularFileRequired")
        }
        device = info.st_dev
        inode = info.st_ino
        size = UInt64(info.st_size)
        modificationSeconds = Int64(info.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changeSeconds = Int64(info.st_ctimespec.tv_sec)
        changeNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }
}

private enum VideoSafeFile {
    struct Opened {
        let descriptor: Int32
        let identity: VideoFileIdentity
    }

    static func open(_ url: URL, maximumBytes: UInt64) throws -> Opened {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.lastPathComponent.isEmpty,
              // standardizedFileURL folds an existing /private/var into the /var symlink.
              // Normalize lexically only. Every actual component is opened O_NOFOLLOW below.
              url.standardized.path == url.path else {
            throw VideoInspectionError.unavailable("文件路径不安全", presentationCode: "media.video.unavailable.unsafeFilePath")
        }
        let components = url.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
            throw VideoInspectionError.unavailable("文件路径不安全", presentationCode: "media.video.unavailable.unsafeFilePath")
        }

        var directory = Darwin.open("/", O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ioError() }
        for component in components.dropLast() {
            let next = openat(directory, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(directory)
            guard next >= 0 else {
                if failure == ELOOP || failure == ENOTDIR {
                    throw VideoInspectionError.unavailable("路径祖先包含符号链接或不是目录", presentationCode: "media.video.unavailable.unsafeAncestorPath")
                }
                throw ioError(failure)
            }
            directory = next
        }
        let descriptor = openat(directory, components.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let failure = errno
        Darwin.close(directory)
        guard descriptor >= 0 else {
            if failure == ELOOP { throw VideoInspectionError.unavailable("目标文件是符号链接", presentationCode: "media.video.unavailable.targetIsSymbolicLink") }
            throw ioError(failure)
        }
        do {
            let identity = try identity(descriptor: descriptor)
            guard identity.size > 0 else { throw VideoInspectionError.invalid("视频文件为空", presentationCode: "media.video.invalid.emptyVideoFile") }
            guard identity.size <= maximumBytes else {
                throw VideoInspectionError.limit("文件为 \(identity.size) 字节，读取预算为 \(maximumBytes) 字节", presentationCode: "media.video.limit.fileExceedsReadBudget", arguments: ["fileBytes": String(describing: identity.size), "maximumBytes": String(describing: maximumBytes)])
            }
            return Opened(descriptor: descriptor, identity: identity)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func verifyUnchanged(_ url: URL, descriptor: Int32, initialIdentity: VideoFileIdentity,
                                maximumBytes: UInt64) throws {
        let descriptorIdentity = try identity(descriptor: descriptor)
        guard descriptorIdentity == initialIdentity else {
            throw VideoInspectionError.changed("已打开文件在读取期间发生改变", presentationCode: "media.video.changed.openedFileChanged")
        }
        let reopened = try open(url, maximumBytes: maximumBytes)
        defer { Darwin.close(reopened.descriptor) }
        guard reopened.identity == initialIdentity else {
            throw VideoInspectionError.changed("路径在读取期间指向了不同文件", presentationCode: "media.video.changed.pathTargetChanged")
        }
    }

    static func validateMP4(descriptor: Int32, byteCount: UInt64) throws {
        guard byteCount >= 16 else { throw VideoInspectionError.invalid("MP4 文件头被截断", presentationCode: "media.video.invalid.mp4HeaderTruncated") }
        let prefix = try readExact(descriptor: descriptor, offset: 0, count: 16)
        guard String(bytes: prefix[4..<8], encoding: .ascii) == "ftyp" else {
            throw VideoInspectionError.invalid("文件不是 MP4 容器", presentationCode: "media.video.invalid.notMP4Container")
        }
        let boxSize = UInt64(big32(prefix, 0))
        guard boxSize >= 16, boxSize <= byteCount, boxSize <= 1_048_576 else {
            throw VideoInspectionError.invalid("MP4 ftyp 数据块长度无效", presentationCode: "media.video.invalid.mp4FileTypeBoxLengthInvalid")
        }
        let box = try readExact(descriptor: descriptor, offset: 0, count: Int(boxSize))
        var brands = [String(bytes: box[8..<12], encoding: .ascii) ?? ""]
        if box.count > 16 {
            for offset in stride(from: 16, to: box.count - 3, by: 4) {
                brands.append(String(bytes: box[offset..<(offset + 4)], encoding: .ascii) ?? "")
            }
        }
        let mp4Brands: Set<String> = ["isom", "iso2", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V "]
        guard !mp4Brands.isDisjoint(with: brands) else {
            throw VideoInspectionError.invalid("ISO 基础媒体文件未声明 MP4 兼容品牌", presentationCode: "media.video.invalid.mp4CompatibleBrandMissing")
        }
    }

    /// Read the movie header from the same verified descriptor. AVAsset.duration
    /// alone can be synthesized from track edits and miss a damaged mvhd duration.
    static func movieDuration(descriptor: Int32, byteCount: UInt64,
                              controller: VideoInspectionCancellation) throws -> CMTime {
        var offset: UInt64 = 0
        var visited = 0
        var result: CMTime?
        while offset < byteCount {
            try controller.check()
            let box = try readBox(descriptor: descriptor, offset: offset, limit: byteCount)
            visited += 1
            guard visited <= 10_000 else { throw VideoInspectionError.limit("MP4 数据块数量过多", presentationCode: "media.video.limit.tooManyMP4Boxes") }
            if box.type == "moov" {
                var childOffset = box.contentStart
                while childOffset < box.end {
                    try controller.check()
                    let child = try readBox(descriptor: descriptor, offset: childOffset, limit: box.end)
                    visited += 1
                    guard visited <= 10_000 else { throw VideoInspectionError.limit("MP4 数据块数量过多", presentationCode: "media.video.limit.tooManyMP4Boxes") }
                    if child.type == "mvhd" {
                        guard result == nil else { throw VideoInspectionError.invalid("MP4 包含重复电影头", presentationCode: "media.video.invalid.duplicateMP4MovieHeader") }
                        guard child.end - child.contentStart >= 1 else {
                            throw VideoInspectionError.invalid("MP4 电影头被截断", presentationCode: "media.video.invalid.mp4MovieHeaderTruncated")
                        }
                        let version = try readExact(descriptor: descriptor, offset: child.contentStart, count: 1)[0]
                        let needed: UInt64 = version == 0 ? 20 : 32
                        guard (version == 0 || version == 1), child.end - child.contentStart >= needed else {
                            throw VideoInspectionError.invalid("MP4 电影头版本或长度无效", presentationCode: "media.video.invalid.mp4MovieHeaderInvalid")
                        }
                        let fields = try readExact(descriptor: descriptor, offset: child.contentStart, count: Int(needed))
                        let scale = version == 0 ? big32(fields, 12) : big32(fields, 20)
                        let duration = version == 0 ? UInt64(big32(fields, 16)) : big64(fields, 24)
                        guard scale > 0, scale <= UInt32(Int32.max), duration > 0,
                              duration <= UInt64(Int64.max) else {
                            throw VideoInspectionError.invalid("MP4 电影头时长无效", presentationCode: "media.video.invalid.mp4MovieDurationInvalid")
                        }
                        result = CMTime(value: Int64(duration), timescale: Int32(scale))
                    }
                    childOffset = child.end
                }
            }
            offset = box.end
        }
        guard let result else { throw VideoInspectionError.invalid("MP4 缺少电影时长", presentationCode: "media.video.invalid.mp4MovieDurationMissing") }
        return result
    }

    private struct MP4Box {
        let type: String
        let contentStart: UInt64
        let end: UInt64
    }

    private static func readBox(descriptor: Int32, offset: UInt64, limit: UInt64) throws -> MP4Box {
        guard offset <= limit, limit - offset >= 8 else {
            throw VideoInspectionError.invalid("MP4 数据块头被截断", presentationCode: "media.video.invalid.mp4BoxHeaderTruncated")
        }
        let header = try readExact(descriptor: descriptor, offset: offset, count: 8)
        let type = String(bytes: header[4..<8], encoding: .ascii) ?? ""
        let shortSize = big32(header, 0)
        let headerSize: UInt64 = shortSize == 1 ? 16 : 8
        guard limit - offset >= headerSize else { throw VideoInspectionError.invalid("MP4 扩展数据块头被截断", presentationCode: "media.video.invalid.mp4ExtendedBoxHeaderTruncated") }
        let size: UInt64
        if shortSize == 1 {
            let extended = try readExact(descriptor: descriptor, offset: offset + 8, count: 8)
            size = big64(extended, 0)
        } else if shortSize == 0 {
            size = limit - offset
        } else {
            size = UInt64(shortSize)
        }
        guard size >= headerSize, size <= limit - offset else {
            throw VideoInspectionError.invalid("MP4 数据块长度无效", presentationCode: "media.video.invalid.mp4BoxLengthInvalid")
        }
        return MP4Box(type: type, contentStart: offset + headerSize, end: offset + size)
    }

    static func sha256(descriptor: Int32, byteCount: UInt64,
                       controller: VideoInspectionCancellation? = nil,
                       checkpoint: VideoInspectionTestCheckpoint,
                       hook: (@Sendable (VideoInspectionTestCheckpoint) -> Void)? = nil) throws -> String {
        var hasher = SHA256()
        var offset: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while offset < byteCount {
            try controller?.check()
            try Task.checkCancellation()
            hook?(checkpoint)
            try controller?.check()
            try Task.checkCancellation()
            let requested = Int(min(UInt64(buffer.count), byteCount - offset))
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.pread(descriptor, raw.baseAddress, requested, off_t(offset))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw VideoInspectionError.invalid("读取原始字节时提前结束", presentationCode: "media.video.invalid.rawByteReadEndedEarly") }
            hasher.update(data: Data(buffer[..<count]))
            offset += UInt64(count)
        }
        return DChecksum.hex(hasher.finalize())
    }

    private static func readExact(descriptor: Int32, offset: UInt64, count: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count)
        var completed = 0
        while completed < count {
            let readCount = result.withUnsafeMutableBytes { raw in
                Darwin.pread(descriptor, raw.baseAddress!.advanced(by: completed), count - completed,
                             off_t(offset + UInt64(completed)))
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else { throw VideoInspectionError.invalid("MP4 结构被截断", presentationCode: "media.video.invalid.mp4StructureTruncated") }
            completed += readCount
        }
        return result
    }

    private static func identity(descriptor: Int32) throws -> VideoFileIdentity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ioError() }
        return try VideoFileIdentity(info)
    }

    private static func big32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 |
            UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    private static func big64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { ($0 << 8) | UInt64(bytes[offset + $1]) }
    }

    private static func ioError(_ code: Int32 = errno) -> VideoInspectionError {
        .io(String(cString: strerror(code)), presentationCode: "media.video.io.system", arguments: ["systemCode": String(code)])
    }
}

enum VideoInspectionTestCheckpoint: Sendable, Equatable {
    case descriptorOpened
    case resourceRead
    case contentHashChunk
    case initialHashChunk
    case compressedSampleRead
    case decodedSampleRead
    case audioDecodedSampleRead
    case afterFullDecode
    case finalHashChunk
    case beforeSuccessfulFinish
}

enum VideoInspectionTestHooks {
    @TaskLocal static var checkpoint: (@Sendable (VideoInspectionTestCheckpoint) -> Void)?

    static func reach(_ value: VideoInspectionTestCheckpoint) {
        checkpoint?(value)
    }
}

private enum VideoInspectionStop: Sendable { case cancelled, timedOut }

/// AVFoundation's cancellation entry points are documented as callable across queues.
/// The lock makes the non-Sendable handles visible only long enough to stop them.
private final class VideoInspectionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: ContinuousClock.Instant
    private var stopReason: VideoInspectionStop?
    private var finished = false
    private var asset: AVAsset?
    private var loader: VideoDescriptorResourceLoader?

    init(deadline: ContinuousClock.Instant) {
        self.deadline = deadline
    }

    func install(asset: AVAsset) {
        lock.lock()
        let shouldStop = stopReason != nil || finished
        if !shouldStop { self.asset = asset }
        lock.unlock()
        if shouldStop { asset.cancelLoading() }
    }

    func install(loader: VideoDescriptorResourceLoader) {
        lock.lock()
        let shouldStop = stopReason != nil || finished
        if !shouldStop { self.loader = loader }
        lock.unlock()
        if shouldStop { loader.requestStop() }
    }

    func stop(_ reason: VideoInspectionStop) {
        lock.lock()
        if stopReason == nil, !finished { stopReason = reason }
        let asset = self.asset
        let loader = self.loader
        lock.unlock()
        asset?.cancelLoading()
        loader?.requestStop()
    }

    func check() throws {
        if ContinuousClock.now >= deadline { stop(.timedOut) }
        lock.lock()
        let reason = stopReason
        lock.unlock()
        switch reason {
        case .cancelled?: throw CancellationError()
        case .timedOut?: throw VideoInspectionError.timedOut
        case nil: try Task.checkCancellation()
        }
    }

    var terminalError: (any Error)? {
        lock.lock()
        let reason = stopReason
        lock.unlock()
        return switch reason {
        case .cancelled?: CancellationError()
        case .timedOut?: VideoInspectionError.timedOut
        case nil: nil
        }
    }

    func finishSuccessfully() throws {
        if ContinuousClock.now >= deadline { stop(.timedOut) }
        try Task.checkCancellation()
        lock.lock()
        let reason = stopReason
        if reason == nil { finished = true }
        asset = nil
        loader = nil
        lock.unlock()
        switch reason {
        case .cancelled?: throw CancellationError()
        case .timedOut?: throw VideoInspectionError.timedOut
        case nil: return
        }
    }

    func finishAfterFailure() {
        lock.lock()
        finished = true
        asset = nil
        loader = nil
        lock.unlock()
    }
}

private final class VideoDescriptorResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "DWorkbench.VideoMediaInspector.ResourceLoader")

    private let descriptor: Int32
    private let byteCount: UInt64
    private let checkpoint: (@Sendable (VideoInspectionTestCheckpoint) -> Void)?
    private let lock = NSLock()
    private var stopping = false

    init(descriptor: Int32, byteCount: UInt64,
         checkpoint: (@Sendable (VideoInspectionTestCheckpoint) -> Void)?) {
        self.descriptor = descriptor
        self.byteCount = byteCount
        self.checkpoint = checkpoint
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        do {
            try checkActive()
            if let information = loadingRequest.contentInformationRequest {
                information.contentType = AVFileType.mp4.rawValue
                information.contentLength = Int64(byteCount)
                information.isByteRangeAccessSupported = true
            }
            if let dataRequest = loadingRequest.dataRequest {
                try respond(to: dataRequest)
            }
            try checkActive()
            if !loadingRequest.isCancelled && !loadingRequest.isFinished { loadingRequest.finishLoading() }
        } catch {
            if !loadingRequest.isCancelled && !loadingRequest.isFinished { loadingRequest.finishLoading(with: error) }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // Requests execute serially. A queued cancellation is drained before descriptor close.
    }

    func stopAndDrain() {
        requestStop()
        queue.sync {}
    }

    func requestStop() {
        lock.lock()
        stopping = true
        lock.unlock()
    }

    private func respond(to request: AVAssetResourceLoadingDataRequest) throws {
        let requestedOffset = request.currentOffset != 0 ? request.currentOffset : request.requestedOffset
        guard requestedOffset >= 0, request.requestedLength >= 0 else {
            throw VideoInspectionError.invalid("AVFoundation 请求了无效字节范围", presentationCode: "media.video.invalid.avFoundationByteRangeInvalid")
        }
        let start = UInt64(requestedOffset)
        guard start <= byteCount else {
            throw VideoInspectionError.invalid("AVFoundation 请求超出已验证文件", presentationCode: "media.video.invalid.avFoundationReadBeyondFile")
        }
        let requestedEnd: UInt64
        if request.requestsAllDataToEndOfResource {
            requestedEnd = byteCount
        } else {
            let (end, overflow) = start.addingReportingOverflow(UInt64(request.requestedLength))
            guard !overflow else { throw VideoInspectionError.invalid("AVFoundation 字节范围溢出", presentationCode: "media.video.invalid.avFoundationByteRangeOverflow") }
            requestedEnd = min(end, byteCount)
        }
        var offset = start
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while offset < requestedEnd {
            try checkActive()
            checkpoint?(.resourceRead)
            try checkActive()
            let requested = Int(min(UInt64(buffer.count), requestedEnd - offset))
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.pread(descriptor, raw.baseAddress, requested, off_t(offset))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw VideoInspectionError.invalid("AVFoundation 读取已验证文件时提前结束", presentationCode: "media.video.invalid.avFoundationReadEndedEarly") }
            request.respond(with: Data(buffer[..<count]))
            offset += UInt64(count)
        }
    }

    private func checkActive() throws {
        lock.lock()
        let isStopping = stopping
        lock.unlock()
        if isStopping { throw CancellationError() }
    }
}
