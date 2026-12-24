import AVFoundation
import CryptoKit
import Darwin
@testable import DMLXBackend
import Foundation
import Testing
import VideoToolbox

@Suite("Generated H.264 and stereo AAC", .serialized)
struct VideoArtifactWriterTests {
    private let limits = VideoMediaLimits(maximumFrameBytes: 4_000_000, maximumOutputBytes: 8_000_000,
                                          timeoutSeconds: 30)

    private func directory() throws -> URL {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()
        let url = URL(fileURLWithPath: base, isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent("media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func bars(_ root: URL, frames: Int = 9, p: Int32 = 24, q: Int32 = 1) throws -> VideoFrameSequence {
        var row = Data()
        for index in 0..<8 {
            let rgb: [UInt8] = [index & 1 == 0 ? 0 : 255, index & 2 == 0 ? 0 : 255, index & 4 == 0 ? 0 : 255]
            for _ in 0..<32 { row.append(contentsOf: rgb) }
        }
        var data = Data()
        for _ in 0..<(128 * frames) { data.append(row) }
        let raw = root.appendingPathComponent("bars.rgb")
        try data.write(to: raw, options: .withoutOverwriting)
        return VideoFrameSequence(rawURL: raw, width: 256, height: 128, frameCount: frames,
                                  fpsNumerator: p, fpsDenominator: q, sha256: digest(data))
    }

    private func tone(_ root: URL, rate: Int, count: Int) throws -> VideoAudioSequence {
        var data = Data()
        for i in 0..<count {
            let value = sin(2 * Double.pi * 440 * Double(i) / Double(rate))
            for channel in [value * 0.5, value * 0.25] {
                if rate == 32_000 {
                    withUnsafeBytes(of: Float(channel).bitPattern.littleEndian) { data.append(contentsOf: $0) }
                } else {
                    withUnsafeBytes(of: Int16(channel * 32767).littleEndian) { data.append(contentsOf: $0) }
                }
            }
        }
        let raw = root.appendingPathComponent("tone.pcm")
        try data.write(to: raw, options: .withoutOverwriting)
        return VideoAudioSequence(rawURL: raw, sampleRate: rate, sampleCount: count, sha256: digest(data))
    }

    @Test("H3 retains the full F32 tail and LTX keeps rational video timing with shorter S16 audio",
          arguments: [32_000, 48_000])
    func stereoRoundTrip(rate: Int) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try bars(root, frames: rate == 32_000 ? 22 : 9, p: rate == 32_000 ? 24 : 30_000,
                             q: rate == 32_000 ? 1 : 1001)
        let audio = try tone(root, rate: rate, count: rate == 32_000 ? 29_600 : 14_400)
        let url = root.appendingPathComponent("mixed.mp4")
        let result = try await VideoArtifactWriter.encode(video, to: url, limits: limits, audio: audio)
        #expect(result.frameCount == video.frameCount)
        #expect(try digest(Data(contentsOf: url)) == result.sha256)
        #expect(result.colorInterpretation.contains("Rec.709"))
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.load(.tracks)
        #expect(tracks.count == 2)
        let sound = try #require(tracks.first { $0.mediaType == .audio })
        let range = try await sound.load(.timeRange)
        #expect(range.start == .zero)
        #expect(range.end == CMTime(value: Int64(audio.sampleCount), timescale: Int32(rate)))
        let picture = try #require(tracks.first { $0.mediaType == .video })
        let videoRange = try await picture.load(.timeRange)
        #expect(videoRange.end == CMTime(value: Int64(video.frameCount) * Int64(video.fpsDenominator),
                                        timescale: video.fpsNumerator))
        try checkBars(asset: asset, track: picture)
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.inspect(url, matching: video, limits: limits)
        }
        let short = VideoAudioSequence(rawURL: audio.rawURL, sampleRate: rate, sampleCount: audio.sampleCount - 1,
                                       sha256: audio.sha256)
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.inspect(url, matching: video, limits: limits, audio: short)
        }
        let otherRate = rate == 32_000 ? 48_000 : 32_000
        let wrongRate = VideoAudioSequence(rawURL: audio.rawURL, sampleRate: otherRate,
                                           sampleCount: audio.sampleCount * otherRate / rate, sha256: audio.sha256)
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.inspect(url, matching: video, limits: limits, audio: wrongRate)
        }
        // Damage only the movie clock. AVAsset may still synthesize a valid duration from track edits.
        var bytes = try Data(contentsOf: url)
        let body = try #require(bytes.range(of: Data("mvhd".utf8))?.upperBound)
        let duration = bytes[body] == 0 ? (body + 16)..<(body + 20) : (body + 24)..<(body + 32)
        bytes.resetBytes(in: duration)
        let damaged = root.appendingPathComponent("clock.mp4")
        try bytes.write(to: damaged, options: .withoutOverwriting)
        await #expect(throws: (any Error).self) {
            _ = try await VideoArtifactWriter.inspect(damaged, matching: video, limits: limits, audio: audio)
        }
    }

    private func checkBars(asset: AVAsset, track: AVAssetTrack) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        try #require(reader.canAdd(output))
        reader.add(output)
        try #require(reader.startReading())
        defer { if reader.status == .reading { reader.cancelReading() } }
        let sample = try #require(output.copyNextSampleBuffer())
        let image = try #require(CMSampleBufferGetImageBuffer(sample))
        try #require(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(image))
        let line = base.advanced(by: 64 * CVPixelBufferGetBytesPerRow(image)).assumingMemoryBound(to: UInt8.self)
        for bar in 0..<8 {
            for channel in 0..<3 {
                let expected = bar & (4 >> channel) == 0 ? 0 : 255
                #expect(abs(Int(line[(32 * bar + 16) * 4 + channel]) - expected) <= 3)
            }
        }
    }

    @Test("A silent one-frame movie has no AAC track and rejects a required audio stream")
    func silent() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try bars(root, frames: 1)
        let audio = try tone(root, rate: 48_000, count: 2000)
        let url = root.appendingPathComponent("silent.mp4")
        let result = try await VideoArtifactWriter.encode(video, to: url, limits: limits)
        let tracks = try await AVURLAsset(url: url).load(.tracks)
        #expect(result.frameCount == 1)
        #expect(tracks.map(\.mediaType) == [.video])
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.inspect(url, matching: video, limits: limits, audio: audio)
        }
    }

    @Test("PCM rate, exact sync boundary and arithmetic are checked before reading the spool")
    func pcmLimits() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try bars(root)
        func count(_ n: Int, rate: Int = 48_000) throws -> Int64 {
            try VideoAudioSequence(rawURL: root.appendingPathComponent("unused"), sampleRate: rate,
                                   sampleCount: n, sha256: video.sha256).validatedByteCount(for: video)
        }
        // 9 frames at 24 fps = 18,000 samples. One more frame plus two AAC packets = 4,048.
        #expect(try count(22_048) == 88_192)
        #expect(try count(13_952) == 55_808)
        for n in [0, 13_951, 22_049, Int.max] {
            #expect(throws: VideoMediaError.self) { _ = try count(n) }
        }
        #expect(throws: VideoMediaError.self) { _ = try count(16_538, rate: 44_100) }
    }

    @Test("Non-finite F32 is rejected even with a matching hash")
    func nonFinitePCM() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data([0, 0, 0, 0, 0, 0, 0xc0, 0x7f])
        let audio = VideoAudioSequence(rawURL: root.appendingPathComponent("invalid.pcm"),
                                       sampleRate: 32_000, sampleCount: 1, sha256: digest(data))
        let format = try audio.pcmFormat()
        #expect(throws: VideoMediaError.self) {
            _ = try audio.sampleBuffer(data, at: 0, format: format)
        }
    }

    @Test("Only hardware unavailability can trigger software re-encoding")
    func fallback() throws {
        let unavailable = NSError(domain: NSOSStatusErrorDomain, code: Int(kVTVideoEncoderNotAvailableNowErr))
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: unavailable])
        #expect(VideoArtifactWriter.isVideoEncoderUnavailable(wrapped))
        #expect(VideoArtifactWriter.isVideoEncoderUnavailable(
            NSError(domain: NSOSStatusErrorDomain, code: Int(kVTCouldNotFindVideoEncoderErr))))
        for error in [
            NSError(domain: NSOSStatusErrorDomain, code: Int(kVTVideoEncoderMalfunctionErr)),
            NSError(domain: NSOSStatusErrorDomain, code: Int(kVTVideoEncoderAuthorizationErr)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)),
            NSError(domain: AVFoundationErrorDomain, code: AVError.Code.encoderNotFound.rawValue,
                    userInfo: [AVErrorMediaTypeKey: AVMediaType.audio.rawValue]),
        ] {
            #expect(!VideoArtifactWriter.isVideoEncoderUnavailable(error))
        }
        #expect(try VideoArtifactWriter.checkedBitRate(pixelCount: 704 * 480, fps: 24) == 8_110_080)
        #expect(throws: VideoMediaError.self) {
            _ = try VideoArtifactWriter.checkedBitRate(pixelCount: Int.max, fps: 60)
        }
    }

    @Test("Bad hashes, size, links, budgets and cancellation leave the original spools and no partial MP4")
    func preservation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try bars(root)
        let audio = try tone(root, rate: 48_000, count: 18_000)
        let destination = root.appendingPathComponent("output.mp4")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: audio.rawURL)
        let badDigest = String(repeating: "0", count: 64)
        let wrongVideo = VideoFrameSequence(rawURL: video.rawURL, width: video.width, height: video.height,
                                            frameCount: 9, fpsNumerator: 24, fpsDenominator: 1, sha256: badDigest)
        for badAudio in [
            VideoAudioSequence(rawURL: audio.rawURL, sampleRate: 48_000, sampleCount: 18_000, sha256: badDigest),
            VideoAudioSequence(rawURL: audio.rawURL, sampleRate: 48_000, sampleCount: 17_999, sha256: audio.sha256),
            VideoAudioSequence(rawURL: audio.rawURL, sampleRate: 48_000, sampleCount: 18_001, sha256: audio.sha256),
            VideoAudioSequence(rawURL: link, sampleRate: 48_000, sampleCount: 18_000, sha256: audio.sha256),
        ] {
            await #expect(throws: VideoMediaError.self) {
                _ = try await VideoArtifactWriter.encode(video, to: destination, limits: limits, audio: badAudio)
            }
        }
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.encode(wrongVideo, to: destination, limits: limits, audio: audio)
        }
        for budget in [
            VideoMediaLimits(maximumFrameBytes: 256 * 128 * 3 - 1, maximumOutputBytes: 8_000_000, timeoutSeconds: 30),
            VideoMediaLimits(maximumFrameBytes: 4_000_000, maximumOutputBytes: 1, timeoutSeconds: 30),
            VideoMediaLimits(maximumFrameBytes: 4_000_000, maximumOutputBytes: 8_000_000, timeoutSeconds: .leastNonzeroMagnitude),
        ] {
            await #expect(throws: VideoMediaError.self) {
                _ = try await VideoArtifactWriter.encode(video, to: destination, limits: budget, audio: audio)
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VideoArtifactWriter.encode(video, to: destination, limits: limits, audio: audio)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(names.sorted() == ["bars.rgb", "link", "tone.pcm"])
        let result = try await VideoArtifactWriter.encode(video, to: destination, limits: limits, audio: audio)
        await #expect(throws: VideoMediaError.self) {
            _ = try await VideoArtifactWriter.encode(video, to: destination, limits: limits, audio: audio)
        }
        #expect(try digest(Data(contentsOf: destination)) == result.sha256)
        #expect(try digest(Data(contentsOf: audio.rawURL)) == audio.sha256)
        #expect(try digest(Data(contentsOf: video.rawURL)) == video.sha256)
    }
}
