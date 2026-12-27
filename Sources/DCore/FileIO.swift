import CryptoKit
import Darwin
import Foundation

/// Hash and format the supplied bytes without interpreting their domain or normalizing text.
public enum DChecksum {
    private static let alphabet = Array("0123456789abcdef".utf8)

    public static func hex(_ bytes: some Sequence<UInt8>) -> String {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            result.append(alphabet[Int(byte >> 4)])
            result.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    public static func sha256(_ bytes: some DataProtocol) -> String {
        hex(digest(bytes))
    }

    public static func digest(_ bytes: some DataProtocol) -> SHA256.Digest {
        SHA256.hash(data: bytes)
    }
}

/// Callers retain leases, descriptor lifetimes, identity checks and durability policy.
/// Paths here are single components under already validated directory descriptors.
public enum DFileIO {
    public static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32,
                                chunkSize: Int = .max, checkpoint: () throws -> Void = {},
                                failure: (Int) -> any Error) throws {
        precondition(chunkSize > 0)
        var offset = 0
        while offset < bytes.count {
            try checkpoint()
            let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset),
                                     min(chunkSize, bytes.count - offset))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw failure(count) }
            offset += count
        }
    }

    /// Never use the name alone as evidence of ownership after an intervening callback.
    public static func matchesStagingFile(_ descriptor: Int32, in parent: Int32, name: String) -> Bool {
        guard isComponent(name) else { return false }
        var held = stat(), named = stat()
        return fstat(descriptor, &held) == 0 && held.st_mode & S_IFMT == S_IFREG && held.st_nlink == 1 &&
            fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && named.st_mode & S_IFMT == S_IFREG &&
            named.st_dev == held.st_dev && named.st_ino == held.st_ino && named.st_nlink == 1
    }

    /// A successful rename transfers ownership even if subsequent directory sync fails.
    /// Preserve errno for the caller's specific error and recovery path.
    public static func publish(_ source: Int32, _ staged: String, _ destination: Int32, _ name: String,
                               replacingVerifiedFile: Bool = false) -> Bool {
        guard isComponent(staged), isComponent(name) else { errno = EINVAL; return false }
        return renameatx_np(source, staged, destination, name, replacingVerifiedFile ? 0 : UInt32(RENAME_EXCL)) == 0
    }

    private static func isComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.utf8.contains(47) && !value.utf8.contains(0)
    }
}
