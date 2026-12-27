import DWorkbench
import Darwin
import Foundation
import Testing

@Suite struct CoreFileIOTests {
    @Test func bytesAreNotNormalized() {
        #expect(DChecksum.sha256(Data("abc".utf8)) ==
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(DChecksum.hex([UInt8(0), 1, 15, 16, 255]) == "00010f10ff")
        #expect(DChecksum.sha256(Data("é".utf8)) != DChecksum.sha256(Data("e\u{301}".utf8)))
    }

    @Test func stoppedWriteAndExclusivePublishPreserveExistingBytes() throws {
        let root = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let url = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        try #require(dir >= 0)
        defer { close(dir) }
        let file = openat(dir, "pending", O_WRONLY | O_CREAT | O_EXCL, 0o600)
        try #require(file >= 0)
        defer { close(file) }
        let destination = url.appendingPathComponent("current")
        let input = Data([0, 1, 2, 3, 4])
        try input.write(to: destination, options: .withoutOverwriting)
        var chunks = 0
        #expect(throws: CancellationError.self) {
            try input.withUnsafeBytes { bytes in
                try DFileIO.writeAll(bytes, to: file, chunkSize: 2, checkpoint: {
                    chunks += 1
                    if chunks == 2 { throw CancellationError() }
                }) { _ in POSIXError(.EIO) }
            }
        }
        let staged = url.appendingPathComponent("pending")
        #expect(try Data(contentsOf: staged) == input.prefix(2))
        for name in ["current", "../other", "./other", "invalid\u{0}suffix", "", ".", ".."] {
            let published = DFileIO.publish(dir, "pending", dir, name)
            let code = errno
            #expect(!published)
            #expect(code == (name == "current" ? EEXIST : EINVAL))
        }
        #expect(try Data(contentsOf: destination) == input)
        try input.dropFirst(2).withUnsafeBytes { bytes in
            try DFileIO.writeAll(bytes, to: file, chunkSize: 1) { _ in POSIXError(.EIO) }
        }
        try #require(DFileIO.publish(dir, "pending", dir, "other"))
        #expect(try Data(contentsOf: url.appendingPathComponent("other")) == input)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }
}
