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


/// A marker on the application-created private task root is a request for
/// receipts, never deletion authority. Receipts are issued only by the writer
/// while it still owns the exclusive descriptor, not when reading by name.
public enum DPrivateOutput {
    private static let key = "com.d.temporary-chat.v1"

    public static func prepare(_ root: Int32) throws {
        var s = stat()
        guard fstat(root, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileWriteUnknown) }
        let flag = Data("\(s.st_dev):\(s.st_ino)".utf8)
        guard flag.withUnsafeBytes({ fsetxattr(root, key, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public static func record(_ file: Int32, in parent: Int32, under root: Int32, bytes: Data) throws {
        var id = stat(), d = stat(), f = stat()
        var flag = [UInt8](repeating: 0, count: 128)
        let count = flag.withUnsafeMutableBytes { fgetxattr(root, key, $0.baseAddress, $0.count, 0, 0) }
        guard count > 0, fstat(root, &id) == 0, Data(flag.prefix(count)) == Data("\(id.st_dev):\(id.st_ino)".utf8) else { return }
        guard fstat(file, &f) == 0, fstat(parent, &d) == 0, f.st_nlink == 1,
              f.st_mode & S_IFMT == S_IFREG, f.st_size == bytes.count else { throw CocoaError(.fileWriteUnknown) }
        var proof = Data("\(d.st_dev):\(d.st_ino):\(f.st_dev):\(f.st_ino):".utf8)
        proof.append(contentsOf: DChecksum.digest(bytes))
        guard proof.withUnsafeBytes({ fsetxattr(file, key, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
