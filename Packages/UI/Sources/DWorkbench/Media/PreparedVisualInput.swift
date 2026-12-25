import CryptoKit
import Darwin
import DInference
import Foundation

/// Only normalized inputs own a file. Already compatible project resources stay
/// under the store's ownership, including its snapshots of external originals.
struct PreparedVisualInput: Sendable {
    let reference: TextImageReference
    private let file: OwnedVisualPNG?

    static func make(_ bytes: Data, mediaType: String, metadata: MediaMetadata,
                     url: URL?, sourceSHA256: String) async throws -> Self {
        try Task.checkCancellation()
        guard bytes.count <= ImageReferencePixels.maximumInputBytes else { throw ImageReferencePixelsError.inputTooLarge }
        guard let width = metadata.width, let height = metadata.height else {
            throw ImageReferencePixelsError.invalid
        }
        if let url, matches(mediaType, suffix: url.pathExtension.lowercased()) {
            guard ImageReferencePixels.mediaType(of: bytes) == mediaType else {
                throw ImageReferencePixelsError.formatMismatch
            }
            try ImageReferencePixels.checkPixelCount(width: width, height: height)
            let reference = TextImageReference(url: url, width: width, height: height,
                byteCount: UInt64(bytes.count), contentSHA256: sourceSHA256)
            try reference.validate()
            return .init(reference: reference, file: nil)
        }

        // Use the source extent, subject to the existing bounded thumbnail policy.
        // The text model still owns its configured visual processing budget.
        let product = try WorkflowImageProcessor.videoFrame(bytes, mediaType: mediaType,
            metadata: metadata, targetWidth: width, targetHeight: height)
        try Task.checkCancellation()
        let target = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("d-visual-\(UUID().uuidString).png")
        let digest = SHA256.hash(data: product.data).map { String(format: "%02x", $0) }.joined()
        let reference = TextImageReference(url: target, width: product.metadata.width ?? 0,
            height: product.metadata.height ?? 0, byteCount: UInt64(product.data.count), contentSHA256: digest)
        try reference.validate()
        return try .init(reference: reference, file: OwnedVisualPNG(product.data, at: target))
    }

    private static func matches(_ mediaType: String, suffix: String) -> Bool {
        switch mediaType {
        case "image/png": suffix == "png"
        case "image/jpeg": suffix == "jpg" || suffix == "jpeg"
        default: false
        }
    }

    func removeIfOwned() { file?.removeIfOwned() }
}

/// Retain the identity obtained from the exclusive writer, never from a
/// subsequent path lookup. A replacement or modified file is left alone.
struct OwnedVisualPNG: Sendable {
    private let url: URL
    private let fingerprint: AssetFileFingerprint

    init(_ bytes: Data, at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(fd) }
        var info = stat()
        do {
            try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
            guard fstat(fd, &info) == 0 else { throw ProjectFiles.error() }
        } catch {
            if fstat(fd, &info) == 0 { Self.remove(url, matching: AssetFileFingerprint(info)) }
            throw error
        }
        self.url = url
        fingerprint = AssetFileFingerprint(info)
    }

    func removeIfOwned() { Self.remove(url, matching: fingerprint) }

    private static func remove(_ url: URL, matching fingerprint: AssetFileFingerprint) {
        var current = stat()
        if lstat(url.path, &current) == 0, current.st_nlink == 1, AssetFileFingerprint(current) == fingerprint {
            _ = unlink(url.path)
        }
    }
}
