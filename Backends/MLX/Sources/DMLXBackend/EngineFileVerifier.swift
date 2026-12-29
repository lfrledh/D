import CryptoKit
import Darwin
import DCore
import DInference
import Foundation

/// Streaming verification for independently supplied engine files. Keep one
/// fixed buffer even when a detached task has no intermediate autorelease pool.
package enum EngineFileVerifier {
    package static func verify(_ file: EngineDeclaration.File, in model: URL) throws {
        try Task.checkCancellation()
        let url = model.appendingPathComponent(file.path)
        let (fd, before) = try AudioFileSystem.openRegularFile(url, label: file.path)
        defer { Darwin.close(fd) }
        let changed = InferenceFailure.inputIntegrityChanged(file.path)
        guard before.size == file.size else { throw changed }

        func check<H: HashFunction>(_ initial: H) throws {
            var hash = initial
            var count: UInt64 = 0
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            try buffer.withUnsafeMutableBytes { bytes in
                while true {
                    try Task.checkCancellation()
                    let n = Darwin.read(fd, bytes.baseAddress, bytes.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n >= 0 else { throw changed }
                    if n == 0 { break }
                    count += UInt64(n)
                    guard count <= file.size else { throw changed }
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes.baseAddress, count: n))
                }
            }
            guard count == file.size, DChecksum.hex(hash.finalize()) == file.sha256 else { throw changed }
        }

        if file.digestAlgorithm == .gitBlobSHA1 {
            var hash = Insecure.SHA1()
            hash.update(data: Data("blob \(file.size)\0".utf8))
            try check(hash)
        } else {
            try check(SHA256())
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before == AudioFileSystem.Identity(after),
              try AudioFileSystem.regularFile(url, label: file.path, maximumBytes: file.size) == before else {
            throw changed
        }
    }
}
