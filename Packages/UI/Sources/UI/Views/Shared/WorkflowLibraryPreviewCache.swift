import AVFoundation
import DWorkbench
import ImageIO
import SwiftUI

/// Owned by one browser state. Two bounded reads; video posters decode serially.
/// At most 64 / 32 MiB retained images. No playback is started by this cache.
actor WorkflowLibraryPreviewCache {
    struct Preview: Sendable {
        var image: CGImage?
        var excerpt: String?
        var characters: Int?
        var duration: Double?
        var waveform: [AudioPeak]?
        var cost: Int { (image.map { $0.bytesPerRow * $0.height } ?? 0) + (waveform?.count ?? 0) * 8 + (excerpt?.utf8.count ?? 0) }
    }
    private struct Entry { var preview: Preview; var used: UInt64 }
    private var entries: [String: Entry] = [:]
    private var tick: UInt64 = 0
    private var active = 0
    private var posterGenerators: [UUID: AVAssetImageGenerator] = [:]
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    private var posterBusy = false
    private var posterWaiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    private func acquirePoster(_ id: UUID) async throws {
        try Task.checkCancellation()
        if !posterBusy { posterBusy = true; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { posterWaiters.append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancelPosterWaiter(id) } }
        if Task.isCancelled { releasePoster(); throw CancellationError() }
    }
    private func cancelPosterWaiter(_ id: UUID) {
        guard let i = posterWaiters.firstIndex(where: { $0.0 == id }) else { return }
        posterWaiters.remove(at: i).1.resume(throwing: CancellationError())
    }
    private func releasePoster() {
        if posterWaiters.isEmpty { posterBusy = false }
        else { posterWaiters.removeFirst().1.resume() }
    }

    private func acquire(_ id: UUID) async throws {
        try Task.checkCancellation()
        if active < 2 { active += 1; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters.append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancel(id) } }
        if Task.isCancelled { release(); throw CancellationError() }
    }
    private func cancel(_ id: UUID) {
        guard let i = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: i).1.resume(throwing: CancellationError())
    }
    private func release() {
        if waiters.isEmpty { active -= 1 }
        else { waiters.removeFirst().1.resume() }
    }
    private func cancelPoster(_ id: UUID) { posterGenerators[id]?.cancelAllCGImageGeneration() }
    func preview(version: String?, pixels requested: Int, load: @MainActor @Sendable () async throws -> ProjectReadOnlyContent) async throws -> Preview {
        try await acquire(UUID()); defer { release() }
        let pixels = min(1024, max(160, requested))
        let key = version.map { $0 + "/\(pixels)" }
        tick &+= 1
        if let key, var hit = entries[key] { hit.used = tick; entries[key] = hit; return hit.preview }
        let content = try await load(); try Task.checkCancellation()
        let token = content.token
        var result = Preview()
        if token.kind == .vector {
            result.image = try WorkflowVectorPreview.decode(content.data, pixels: pixels)
        } else if token.kind == .image {
            guard let source = CGImageSourceCreateWithData(content.data as CFData, nil) else { throw DIssue(code: "viewer.imageUnreadable") }
            result.image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
            guard result.image != nil else { throw DIssue(code: "viewer.imagePreviewDecode") }
        } else if token.kind == .video {
            try await acquirePoster(UUID()); defer { releasePoster() }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("D-Poster-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("preview.mp4")
            try content.data.write(to: url, options: .withoutOverwriting)
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.maximumSize = CGSize(width: pixels, height: pixels); generator.appliesPreferredTrackTransform = true
            defer { generator.cancelAllCGImageGeneration() }
            let posterID = UUID(); posterGenerators[posterID] = generator
            defer { posterGenerators.removeValue(forKey: posterID) }
            result.image = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
                    generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, image, _, result, error in
                        if result == .succeeded, let image { continuation.resume(returning: image) }
                        else { continuation.resume(throwing: error ?? CancellationError()) }
                    }
                }
            } onCancel: { Task { await self.cancelPoster(posterID) } }
            let seconds = try await asset.load(.duration).seconds
            if seconds.isFinite, seconds >= 0 { result.duration = seconds }
        } else if token.kind == .audio {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("D-Waveform-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent(token.mediaType == "audio/x-caf" ? "preview.caf" : "preview.wav")
            try content.data.write(to: url, options: .withoutOverwriting)
            let inspection = try AudioMediaInspector.inspect(at: url, policy: .workflowOriginal)
            guard inspection.contentSHA256 == token.sha256 else { throw DIssue("Audio preview identity changed.", code: "viewer.audioIdentityChanged") }
            result.waveform = inspection.waveform
            result.duration = Double(inspection.format.frameCount) / inspection.format.sampleRate
        } else if let text = content.text { result.characters = text.count; result.excerpt = String(text.prefix(300)).replacingOccurrences(of: "\n", with: " ") }
        try Task.checkCancellation()
        if let key { entries[key] = .init(preview: result, used: tick) }
        while entries.count > 64 || entries.values.reduce(0, { $0 + $1.preview.cost }) > 32 * 1_024 * 1_024 {
            guard let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key else { break }
            entries.removeValue(forKey: oldest)
        }
        return result
    }
}
