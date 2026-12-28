import AVFoundation
import CoreMedia
import Foundation

/// Interleaved stereo PCM. sampleCount counts sample frames, not individual channel values.
package struct VideoAudioSequence: Sendable {
    package let rawURL: URL
    package let sampleRate: Int
    package let sampleCount: Int
    package let sha256: String

    package init(rawURL: URL, sampleRate: Int, sampleCount: Int, sha256: String) {
        self.rawURL = rawURL
        self.sampleRate = sampleRate
        self.sampleCount = sampleCount
        self.sha256 = sha256
    }

    package var bytesPerFrame: Int { sampleRate == 32_000 ? 8 : 4 }

    package func validatedByteCount(for video: VideoFrameSequence) throws -> Int64 {
        let (bytes, overflow) = sampleCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard rawURL.isFileURL, sampleRate == 32_000 || sampleRate == 48_000,
              sampleCount > 0, !overflow, sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw VideoMediaError.invalidInput("Invalid stereo PCM format, sample count, path or SHA-256.")
        }
        // Move the two AAC packets to the PCM side and compare exact rational times.
        // This also bounds the PCM spool by the admitted video duration before reading it.
        let rate = Int32(sampleRate)
        let (ticks, timeOverflow) = Int64(video.frameCount).multipliedReportingOverflow(by: Int64(video.fpsDenominator))
        guard !timeOverflow, video.frameCount > 0, video.fpsNumerator > 0, video.fpsDenominator > 0 else {
            throw VideoMediaError.invalidInput("Invalid video duration for PCM.")
        }
        let frame = CMTime(value: Int64(video.fpsDenominator), timescale: video.fpsNumerator)
        let duration = CMTime(value: ticks, timescale: video.fpsNumerator)
        let upper = CMTimeAdd(duration, frame)
        guard upper.isNumeric, !upper.hasBeenRounded,
              CMTime(value: Int64(sampleCount - 2048), timescale: rate) <= upper,
              CMTime(value: Int64(sampleCount + 2048), timescale: rate) >= CMTimeSubtract(duration, frame) else {
            throw VideoMediaError.invalidInput("PCM duration differs by more than one frame plus two AAC packets.")
        }
        return Int64(bytes)
    }

    package func pcmFormat() throws -> CMAudioFormatDescription {
        let flags = sampleRate == 32_000 ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
        var basic = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame), mChannelsPerFrame: 2,
            mBitsPerChannel: UInt32(bytesPerFrame * 4), mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &basic, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        ) == noErr, let format else {
            throw VideoMediaError.encoding("Could not describe the stereo PCM input.")
        }
        return format
    }

    package func sampleBuffer(_ data: Data, at offset: Int, format: CMAudioFormatDescription) throws -> CMSampleBuffer {
        guard !data.isEmpty, data.count.isMultiple(of: bytesPerFrame), offset >= 0, offset < sampleCount,
              data.count / bytesPerFrame <= sampleCount - offset else {
            throw VideoMediaError.invalidInput("Invalid stereo PCM block size or position.")
        }
        if sampleRate == 32_000 {
            let finite = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                stride(from: 0, to: bytes.count, by: 4).allSatisfy {
                    Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))).isFinite
                }
            }
            guard finite else { throw VideoMediaError.invalidInput("PCM contains a non-finite sample.") }
        }
        // AVAssetWriter can retain this buffer after append returns. Give CoreMedia its own copy.
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block
        ) == noErr, let block else {
            throw VideoMediaError.encoding("Could not allocate a PCM block.")
        }
        let status = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(sampleRate)),
            presentationTimeStamp: CMTime(value: Int64(offset), timescale: Int32(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var size = bytesPerFrame
        var buffer: CMSampleBuffer?
        guard status == noErr, CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: data.count / bytesPerFrame, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer
        ) == noErr, let buffer else {
            throw VideoMediaError.encoding("Could not prepare the PCM sample buffer.")
        }
        return buffer
    }
}
