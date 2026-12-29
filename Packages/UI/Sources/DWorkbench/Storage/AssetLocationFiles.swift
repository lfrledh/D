import DInference
import Darwin
import Foundation

public struct AssetFileFingerprint: Codable, Sendable, Equatable {
    public let device: Int32
    public let inode: UInt64
    public let byteCount: Int64
    public let modifiedSeconds: Int64
    public let modifiedNanoseconds: Int64
    public let changedSeconds: Int64
    public let changedNanoseconds: Int64
    init(_ s: stat) {
        device = s.st_dev; inode = s.st_ino; byteCount = s.st_size
        modifiedSeconds = Int64(s.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(s.st_mtimespec.tv_nsec)
        changedSeconds = Int64(s.st_ctimespec.tv_sec); changedNanoseconds = Int64(s.st_ctimespec.tv_nsec)
    }
}

/// Opens only a user-selected file, never enumerates ancestors or follows links.
/// A read is a fixed bounded snapshot, verified before publication/use.
enum AssetLocationFiles {
    struct Read: Sendable { let data: Data; let fingerprint: AssetFileFingerprint }
    static func fingerprint(_ url: URL) throws -> AssetFileFingerprint {
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let fd = try ProjectFiles.openRelativeFile(url.lastPathComponent, in: parent)
        defer { Darwin.close(fd) }
        var opened = stat(), path = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(parent, url.lastPathComponent, &path, AT_SYMLINK_NOFOLLOW) == 0,
              AssetFileFingerprint(opened) == AssetFileFingerprint(path) else {
            throw ProjectStoreError.externalModification
        }
        return .init(opened)
    }
    static func read(_ url: URL, maximum: Int) throws -> Read {
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let fd = try ProjectFiles.openRelativeFile(url.lastPathComponent, in: parent)
        defer { Darwin.close(fd) }
        var before = stat(); guard fstat(fd, &before) == 0, before.st_size >= 0, before.st_size <= maximum else {
            throw ProjectStoreError.invalidProject("素材大小无法读取或超过格式预算。", presentationCode: "project.failure.assetSizeUnreadableOrOverBudget")
        }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 { if errno == EINTR { continue }; throw ProjectFiles.error() }
            guard data.count <= maximum - n else { throw ProjectStoreError.invalidProject("读取期间素材变大。", presentationCode: "project.failure.assetGrewDuringRead") }
            data.append(contentsOf: buffer[..<n])
        }
        var after = stat(), path = stat()
        guard fstat(fd, &after) == 0,
              fstatat(parent, url.lastPathComponent, &path, AT_SYMLINK_NOFOLLOW) == 0,
              AssetFileFingerprint(before) == AssetFileFingerprint(after),
              AssetFileFingerprint(after) == AssetFileFingerprint(path), data.count == after.st_size else {
            throw ProjectStoreError.externalModification
        }
        return .init(data: data, fingerprint: .init(after))
    }
    @TaskLocal static var didHash: (@Sendable () -> Void)?
    static func hash(_ data: Data) -> String {
        didHash?()
        return DChecksum.sha256(data)
    }
}
