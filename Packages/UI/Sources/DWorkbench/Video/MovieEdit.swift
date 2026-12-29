import AVFoundation
import DInference
import Darwin
import Foundation

/// Media is supplied as verified content, never as a path from a saved graph.
enum MovieEdit: String, Sendable {
    case trim = "d.video.trim"
    case join = "d.video.join"
    case score = "d.video.score"

    private static var invalid: DIssue {
        DIssue("Invalid media or edit parameters.", code: "creative.video.invalid")
    }

    func validate(_ p: [String: WorkflowScalar]) throws {
        switch self {
        case .trim:
            if case .decimal(let start)? = p["startSeconds"], case .decimal(let end)? = p["endSeconds"] {
                guard p.count == 2, start.isFinite, end.isFinite, start >= 0, start < end else { throw Self.invalid }
                return
            }
            guard p.count == 2, let first = p["startFrame"]?.integer, let last = p["endFrame"]?.integer,
                  first >= 0, first < last, last <= 7200 else { throw Self.invalid }
        case .join:
            guard p.isEmpty else { throw Self.invalid }
        case .score:
            guard p.count == 5, let mode = p["shortMusic"]?.string, ["once", "loop"].contains(mode) else {
                throw Self.invalid
            }
            for field in ["volume", "original", "fadeIn", "fadeOut"] {
                let upper = field.hasPrefix("fade") ? 120.0 : 1.0
                guard let scalar = p[field]?.decimal, (0...upper).contains(scalar) else { throw Self.invalid }
            }
        }
    }

    /// Use the exact media time base. Round each boundary once, with an
    /// exclusive end, and reject an empty or out-of-media selection.
    func range(_ fields: [String: WorkflowScalar], frameCount: Int, period: CMTime) throws -> Range<Int> {
        guard (1...7200).contains(frameCount), period.isNumeric, period.value > 0, period.timescale > 0 else {
            throw Self.invalid
        }
        guard self == .trim else { return 0..<frameCount }
        try validate(fields)
        let first: Int, end: Int
        if let a = fields["startSeconds"]?.decimal, let b = fields["endSeconds"]?.decimal {
            let duration = CMTimeMultiply(period, multiplier: Int32(frameCount))
            guard duration.isNumeric, b <= duration.seconds else { throw Self.invalid }
            func index(_ value: Double) -> Int {
                Int((value * Double(period.timescale) / Double(period.value)).rounded())
            }
            first = index(a)
            end = index(b)
        } else {
            guard let a = fields["startFrame"]?.integer, let b = fields["endFrame"]?.integer else { throw Self.invalid }
            first = a
            end = b
        }
        guard first >= 0, first < end, end <= frameCount else { throw Self.invalid }
        return first..<end
    }

    func process(_ inputs: [Data], parameters p: [String: WorkflowScalar]) async throws -> TransformedMedia {
        try Task.checkCancellation()
        try validate(p)
        guard inputs.count == (self == .trim ? 1 : 2) else { throw Self.invalid }
        let scratch = try MediaScratch()
        defer { scratch.remove() }
        var urls = [URL]()
        for (i, bytes) in inputs.enumerated() {
            try Task.checkCancellation()
            let music = i == 1 && self == .score
            guard !bytes.isEmpty, bytes.count <= 512 * 1024 * 1024 else { throw Self.invalid }
            let suffix = music ? (bytes.starts(with: "caff".utf8) ? "caf" : "wav") : "mp4"
            let url = try scratch.stage(bytes, name: "\(i).\(suffix)")
            urls.append(url)
        }
        try scratch.validate()
        let timeline = AVMutableComposition()
        let settings = AVMutableVideoComposition()
        var canvas = CGSize.zero
        var when = CMTime.zero
        var frames = 0
        var clock = CMTime.invalid
        var layers: [AVMutableVideoCompositionInstruction] = []
        var mix: [AVMutableAudioMixInputParameters] = []
        for i in 0..<(self == .join ? 2 : 1) {
            try Task.checkCancellation()
            let media = try await VideoMediaInspector.inspectImported(at: urls[i])
            let asset = AVURLAsset(url: urls[i])
            guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Self.invalid }
            let orientation = try await video.load(.preferredTransform)
            let bounds = CGRect(x: 0, y: 0, width: media.width, height: media.height).applying(orientation)
            guard bounds.width > 0, bounds.height > 0, bounds.width <= 8192, bounds.height <= 8192 else {
                throw Self.invalid
            }
            let period = CMTime(value: Int64(media.frameRate.denominator), timescale: media.frameRate.numerator)
            let selection = try range(p, frameCount: media.frameCount, period: period)
            let first = selection.lowerBound, last = selection.upperBound
            let clip = CMTimeRange(start: CMTimeMultiply(period, multiplier: Int32(first)),
                                   duration: CMTimeMultiply(period, multiplier: Int32(last - first)))
            if i == 0 {
                clock = period
                canvas = bounds.size
                settings.frameDuration = clock
                settings.renderSize = canvas
            }
            // One rational clock for the whole timeline. For unlike rates, round
            // just the cut boundary to the nearest output frame, never retime audio.
            let count = Int((clip.duration.seconds / clock.seconds).rounded())
            guard count > 0, count <= 7200 - frames else { throw Self.invalid }
            frames += count
            let end = CMTimeMultiply(clock, multiplier: Int32(frames))
            guard end.seconds <= 120 else { throw Self.invalid }
            let interval = CMTimeRange(start: when, end: end)
            guard let destination = timeline.addMutableTrack(withMediaType: .video,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw Self.invalid
            }
            try destination.insertTimeRange(clip, of: video, at: when)
            if interval.duration != clip.duration {
                destination.scaleTimeRange(.init(start: when, duration: clip.duration), toDuration: interval.duration)
            }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: destination)
            let scale = min(canvas.width / bounds.width, canvas.height / bounds.height)
            let fit = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                tx: canvas.width / 2 - bounds.midX * scale, ty: canvas.height / 2 - bounds.midY * scale)
            layer.setTransform(orientation.concatenating(fit), at: when)
            let step = AVMutableVideoCompositionInstruction()
            step.timeRange = interval
            step.layerInstructions = [layer]
            layers.append(step)
            if media.hasAudio {
                guard let track = try await asset.loadTracks(withMediaType: .audio).first,
                      let sound = timeline.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw Self.invalid }
                let valid = try await track.load(.timeRange)
                let overlap = CMTimeRangeGetIntersection(valid,
                    otherRange: .init(start: clip.start, duration: min(clip.duration, interval.duration)))
                guard !overlap.isEmpty, overlap.isValid else { throw Self.invalid }
                let start = when + (overlap.start - clip.start)
                try sound.insertTimeRange(overlap, of: track, at: start)
                let volume = AVMutableAudioMixInputParameters(track: sound)
                volume.setVolume(Float(p["original"]?.decimal ?? 1), at: start)
                mix.append(volume)
            }
            when = end
        }
        if self == .score {
            mix.append(try await Self.music(urls[1], in: timeline, duration: when, parameters: p))
        }
        try Task.checkCancellation()
        // AVFoundation fills internal gaps but may stop AAC at the last audible clip.
        // Anchor the end with at most one second of actual silence, leaving other tracks intact.
        if !mix.isEmpty {
            let tracks = timeline.tracks(withMediaType: .audio)
            if tracks.allSatisfy({ CMTimeRangeGetEnd($0.timeRange) < when }) {
                let wave = try encodeFloat32WAV(samples: .init(repeating: 0, count: 48_000), sampleRate: 48_000)
                let silence = AVURLAsset(url: try scratch.stage(wave, name: "silence.wav"))
                guard let audio = try await silence.loadTracks(withMediaType: .audio).first,
                      let pad = timeline.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw Self.invalid }
                let span = min(when, CMTime(seconds: 1, preferredTimescale: 48_000))
                try pad.insertTimeRange(.init(start: .zero, duration: span), of: audio, at: when - span)
                mix.append(AVMutableAudioMixInputParameters(track: pad))
            }
        }
        settings.instructions = layers
        guard let export = AVAssetExportSession(asset: timeline, presetName: AVAssetExportPresetHighestQuality),
              export.supportedFileTypes.contains(.mp4) else { throw Self.invalid }
        export.timeRange = .init(start: .zero, duration: when)
        export.videoComposition = settings
        if !mix.isEmpty {
            let tracks = AVMutableAudioMix()
            tracks.inputParameters = mix
            export.audioMix = tracks
        }
        let output = scratch.url.appendingPathComponent("render.mp4")
        export.fileLengthLimit = 512 * 1024 * 1024
        try scratch.validate()
        do { try await export.export(to: output, as: .mp4) }
        catch { try Task.checkCancellation(); throw error }
        let verified = try AssetLocationFiles.fingerprint(output)
        try scratch.track(output, verified)
        try scratch.validate()
        try Task.checkCancellation()
        let video = try await VideoMediaInspector.inspectImported(at: output)
        guard video.width == Int(canvas.width), video.height == Int(canvas.height),
              video.frameCount == frames, video.hasAudio == !mix.isEmpty,
              CMTime(value: Int64(video.frameRate.denominator), timescale: video.frameRate.numerator) == clock else {
            throw DIssue("The exported video differs from the timeline.", code: "creative.video.resultMismatch")
        }
        let read = try AssetLocationFiles.read(output, maximum: 512 * 1024 * 1024)
        let data = read.data
        guard read.fingerprint == verified, video.contentSHA256 == DChecksum.sha256(data) else {
            throw ProjectStoreError.externalModification
        }
        try Task.checkCancellation()
        return .init(data: data, mediaType: "video/mp4", metadata: .init(width: video.width, height: video.height, video: video),
                     details: ["processor": "AVFoundation", "frames": String(frames)])
    }

    private static func music(_ url: URL, in timeline: AVMutableComposition, duration: CMTime,
                              parameters p: [String: WorkflowScalar]) async throws -> AVMutableAudioMixInputParameters {
        let audio = AVURLAsset(url: url)
        guard let track = try await audio.loadTracks(withMediaType: .audio).first,
              try await audio.loadTracks(withMediaType: .video).isEmpty,
              let destination = timeline.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw invalid }
        let range = try await track.load(.timeRange)
        guard range.duration.isNumeric, range.duration > .zero else { throw invalid }
        var end = CMTime.zero
        let loop = p["shortMusic"]?.string == "loop"
        guard !loop || duration.seconds / range.duration.seconds <= 7200 else { throw invalid }
        repeat {
            try Task.checkCancellation()
            let part = min(duration - end, range.duration)
            guard part > .zero else { throw invalid }
            try destination.insertTimeRange(.init(start: range.start, duration: part), of: track, at: end)
            end = end + part
        } while loop && end < duration
        let level = Float(p["volume"]?.decimal ?? 0)
        let up = CMTime(seconds: p["fadeIn"]?.decimal ?? 0, preferredTimescale: 48000)
        let down = CMTime(seconds: p["fadeOut"]?.decimal ?? 0, preferredTimescale: 48000)
        guard up + down <= end else { throw invalid }
        let parameters = AVMutableAudioMixInputParameters(track: destination)
        if up > .zero {
            parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: level, timeRange: .init(start: .zero, duration: up))
        } else { parameters.setVolume(level, at: .zero) }
        if down > .zero {
            parameters.setVolumeRamp(fromStartVolume: level, toEndVolume: 0,
                                     timeRange: .init(start: end - down, duration: down))
        }
        return parameters
    }
}

/// Only unlink files owned by this job, without following a replaced path.
final class MediaScratch {
    let url: URL
    private let folder: Int32
    private var known: [String: AssetFileFingerprint] = [:]

    init() throws {
        // Resolve only the system-provided scratch root, never caller-supplied paths.
        guard let root = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw ProjectStoreError.unsafePath("temporaryDirectory")
        }
        defer { free(root) }
        url = URL(fileURLWithPath: String(cString: root), isDirectory: true)
            .appendingPathComponent("media-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        folder = try ProjectFiles.openDirectory(url)
    }
    deinit { Darwin.close(folder) }

    private func originalFolder() -> Bool {
        var actual = stat(), opened = stat()
        return lstat(url.path, &actual) == 0 && fstat(folder, &opened) == 0 &&
            actual.st_dev == opened.st_dev && actual.st_ino == opened.st_ino
    }
    private func matches(_ name: String, _ earlier: AssetFileFingerprint) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && AssetFileFingerprint(info) == earlier
    }
    func validate() throws {
        guard originalFolder(), known.allSatisfy({ matches($0.key, $0.value) }) else {
            throw ProjectStoreError.externalModification
        }
    }
    func track(_ file: URL, _ recorded: AssetFileFingerprint) throws {
        guard file.deletingLastPathComponent().path == url.path,
              originalFolder(), matches(file.lastPathComponent, recorded) else {
            throw ProjectStoreError.externalModification
        }
        known[file.lastPathComponent] = recorded
    }
    func stage(_ data: Data, name: String) throws -> URL {
        guard originalFolder(), name.range(of: #"^[A-Za-z0-9_-]+\.[a-z0-9]+$"#, options: .regularExpression) != nil else {
            throw ProjectStoreError.externalModification
        }
        let file = url.appendingPathComponent(name)
        let descriptor = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ProjectFiles.error() }
        var recorded = false
        defer {
            if !recorded {
                var partial = stat()
                if fstat(descriptor, &partial) == 0, matches(name, AssetFileFingerprint(partial)) {
                    _ = unlinkat(folder, name, 0)
                }
            }
            Darwin.close(descriptor)
        }
        try data.withUnsafeBytes { bytes in
            for i in stride(from: 0, to: bytes.count, by: 65536) {
                try Task.checkCancellation()
                try ProjectFiles.writeAll(.init(rebasing: bytes[i..<min(i+65536, bytes.count)]), to: descriptor)
            }
        }
        var full = stat()
        guard fstat(descriptor, &full) == 0 else { throw ProjectFiles.error() }
        let fingerprint = AssetFileFingerprint(full)
        try track(file, fingerprint)
        recorded = true
        let written = try AssetLocationFiles.read(file, maximum: data.count)
        guard written.data == data, written.fingerprint == fingerprint else {
            throw ProjectStoreError.externalModification
        }
        return file
    }
    func remove() {
        for (name, fingerprint) in known where matches(name, fingerprint) {
            _ = unlinkat(folder, name, 0)
        }
        if originalFolder() { _ = rmdir(url.path) }
    }
}
