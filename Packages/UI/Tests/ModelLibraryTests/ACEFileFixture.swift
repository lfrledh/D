import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
import Synchronization
@testable import DWorkbench

struct ACEFileFixture: Sendable {
    let root: URL, source: URL, state: URL, destination: URL
    let entry: ModelCatalogEntry
    static var temporaryDirectory: URL {
        ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func tensor(_ keys: [String]) throws -> Data {
        var offset = 0, header: [String: Any] = [:]
        for key in keys.sorted() { header[key] = ["dtype": "F32", "shape": [1], "data_offsets": [offset, offset + 4]]; offset += 4 }
        let raw = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var size = UInt64(raw.count).littleEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }; data += raw; data += Data(repeating: 0, count: offset); return data
    }
    init(managedParent: URL? = nil, id: String = "ace-fixture") throws {
        let temp = Self.temporaryDirectory
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        root = try ModelDirectory.canonicalURL(temp).appendingPathComponent("D-ACEFiles-" + UUID().uuidString)
        source = root.appendingPathComponent("source"); state = root.appendingPathComponent("state", isDirectory: true)
        destination = managedParent?.appendingPathComponent("D-ACESetAside-" + UUID().uuidString)
            ?? root.appendingPathComponent("library")
        let prefix = LegacyDecoderInventory.checkpoint
        var contents: [String: Data] = ["tokenizer/config.json": Data("{}".utf8), "vae/weights.bin": Data([1, 2, 3]), "embedding/weights.bin": Data([4, 5])]
        var index: [String: String] = [:]
        for shard in 1...4 {
            let name = String(format: "model-%05d-of-00004.safetensors", shard)
            var keys = (0..<32).filter { $0 % 4 + 1 == shard }.map { "decoder.layers.\($0).weight" }
            if shard == 1 { keys.append("decoder.norm.weight") }
            for key in keys { index[key] = name }
            contents[prefix + name] = try Self.tensor(keys)
        }
        contents[prefix + "model.safetensors.index.json"] = try JSONSerialization.data(withJSONObject: ["weight_map": index], options: [.sortedKeys])
        contents[prefix + "config.json"] = Data("{\"num_hidden_layers\":32}".utf8)
        let item = ModelCatalogEntry(id: id, title: "ACE file closure CPU fixture", repository: "fixture/ace", revision: LegacyDecoderInventory.revision,
            files: contents.sorted { $0.key < $1.key }.map { .init(path: $0.key, size: UInt64($0.value.count), sha256: Self.digest($0.value)) },
            workflowProfileID: "d.music.ace-step-1.5-xl-sft", workflowIdentity: "music:" + LegacyDecoderInventory.revision)
        entry = item.testInventory(using: LegacyDecoderInventory.catalogID)
        for (path, data) in contents {
            let target = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    }
    func prepare(_ source: URL, _ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var files: [[String: Any]] = []
        for index in -1..<32 {
            let name = index < 0 ? "resident.safetensors" : String(format: "layer-%03d.safetensors", index)
            let key = index < 0 ? "decoder.norm.weight" : "decoder.layers.\(index).weight"
            let targetKey = index < 0 ? "norm.weight" : "weight"
            let data = try Self.tensor([targetKey]); try data.write(to: destination.appendingPathComponent(name))
            files.append(["name": name, "size": data.count, "sha256": Self.digest(data), "parameters": [[
                "sourceKey": key, "sourceShard": String(format: "model-%05d-of-00004.safetensors", index < 0 ? 1 : index % 4 + 1),
                "targetKey": targetKey, "sourceShape": [1], "shape": [1], "dtype": "F32"]]])
        }
        let sourceFiles = entry.files.filter { $0.path.hasPrefix(LegacyDecoderInventory.checkpoint) }.map { ["path": $0.path, "size": $0.size, "sha256": $0.sha256] as [String: Any] }
        let manifest: [String: Any] = ["schemaVersion": 1, "layerCount": 32, "source": ["converter": "ace-xl-f32-ssd-v1", "files": sourceFiles], "files": files]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: destination.appendingPathComponent("manifest.json"))
    }
    func library(available: UInt64? = nil, checkpoint: @escaping @Sendable (String) throws -> Void = { _ in }) async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: state, catalog: [entry], availableBytesOverride: available, conversions: .fixture(entry, residency: .low, action: { _, source, destination in try self.prepare(source, destination) }), checkpoint: checkpoint)
    }
    var request: InferenceRequest {
        .init(model: .init(directory: source, revision: entry.revision), input: .audio(.init(operation: .generate, prompt: "fixture", durationSeconds: 6, seed: 42,
            ace: .init(vocal: .instrumental, steps: 8, guidanceScale: 1, loadingStrategy: .ssdLayered))))
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    var installations: URL { destination.appendingPathComponent(".d-model-library/Installations") }
    var staging: URL { destination.appendingPathComponent(".d-model-library/Staging") }
    func pendingContent() throws -> ModelDirectory {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: state.appendingPathComponent("ace-preparation.json")))
        let intent = try #require(object as? [String: Any])
        let leaf = try #require(intent["leaf"] as? String)
        return try ModelDirectory(staging.appendingPathComponent(leaf + "/Content"))
    }
}
