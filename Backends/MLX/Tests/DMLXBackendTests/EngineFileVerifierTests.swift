import CryptoKit
import DInference
import DMLXBackend
import Foundation
import Testing

struct EngineFileVerifierTests {
    @Test(arguments: [false, true])
    func shortFinalBlockAndReplacement(gitBlob: Bool) throws {
        let fm = FileManager.default
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) }
            ?? fm.temporaryDirectory
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data.bin")
        let bytes = Data(repeating: 231, count: (1 << 20) + 37)
        let pin = gitBlob ? Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes)
            .map { String(format: "%02x", $0) }.joined() :
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let record: [String: Any] = ["path": url.lastPathComponent, "size": bytes.count, "sha256": pin,
                                     "digestAlgorithm": gitBlob ? "gitBlobSHA1" : "sha256"]
        let file = try JSONDecoder().decode(EngineDeclaration.File.self, from: JSONSerialization.data(withJSONObject: record))
        try bytes.write(to: url)
        try EngineFileVerifier.verify(file, in: directory)
        for invalid in [bytes.dropLast() + Data([0]), bytes + Data([1]), Data(bytes.dropLast())] {
            try invalid.write(to: url, options: .atomic)
            #expect(throws: InferenceFailure.self) { try EngineFileVerifier.verify(file, in: directory) }
        }
    }
}
