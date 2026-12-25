import CryptoKit
import Darwin
import Foundation

/// The fixed ACE decoder layout is an attachment to a complete model installation.
/// It never replaces the source components required by the official runtime.
enum ModelACEPreparation {
    static let directory = "D-ACE-F32-v1"
    static let recipe = "ace-xl-f32-ssd-v1"
    static let revision = "d06de46b4622f781cf07f4a013a67d591ca52819"
    static let checkpoint = "checkpoints/acestep-v15-xl-sft/"
    static let catalogID = "ace-step-1.5-xl-sft-f32-no-lm"
    // Historical installation ownership and decoder provenance only.
    static let legacyCode: [ModelFile] = [
        ("apg_guidance.py", UInt64(8340), "89ecdc4686e174225d6e6d304939d75892297dc3c19fbb11e04345dc3d4685db"),
        ("configuration_acestep_v15.py", UInt64(13225), "0d66f38eba6a3d1665c9449a1a52724d68354477bc88dcf02389640e3602a0c7"),
        ("modeling_acestep_v15_xl_base.py", UInt64(105981), "e367811c6d8cd9162e630da86622dd6edc9d5c2b7f605eadd68e69a227c35e88")
    ].map { name, size, digest in
        ModelFile(path: checkpoint + name, size: size, sha256: digest,
                  sourceRepository: "ACE-Step/acestep-v15-xl-sft", sourceRevision: revision, remotePath: name)
    }

    static func legacyInstallation(_ entry: ModelCatalogEntry) -> ModelCatalogEntry {
        let xl = entry.files.filter { $0.path.hasPrefix(checkpoint) }
        let companions = entry.files.filter { !$0.path.hasPrefix(checkpoint) }
        let files = (xl + legacyCode).sorted { $0.path < $1.path } + companions
        return .init(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
                     files: files, workflowProfileID: entry.workflowProfileID, workflowIdentity: entry.workflowIdentity,
                     preparation: entry.preparation, modelSpec: entry.modelSpec, memoryGuidance: entry.memoryGuidance,
                     provenance: entry.provenance, acquisitionDisclosure: entry.acquisitionDisclosure)
    }
    static func supports(_ entry: ModelCatalogEntry) -> Bool {
        entry.workflowProfileID == "d.music.ace-step-1.5-xl-sft" && entry.revision == revision
    }
    typealias Converter = @Sendable (URL, URL) async throws -> Void
    struct Source: Decodable { let converter: String; let files: [SourceFile] }
    struct SourceFile: Decodable { let path: String; let size: UInt64; let sha256: String }
    struct Manifest: Decodable { let schemaVersion: Int; let source: Source; let layerCount: Int; let files: [File] }
    struct File: Decodable { let name: String; let size: UInt64; let sha256: String; let parameters: [Parameter] }
    struct Parameter: Decodable {
        let sourceKey: String; let sourceShard: String; let targetKey: String
        let sourceShape: [UInt64]; let shape: [UInt64]; let dtype: String
    }
    private struct Tensor: Decodable { let dtype: String; let shape: [UInt64]; let data_offsets: [UInt64] }
    private struct Index: Decodable { let weight_map: [String: String] }
    private static func invalid() -> ModelLibraryError {
        .integrity("ACE prepared files do not match the complete exact F32 model recipe.", presentationCode: "model.failure.preparedExactModelMismatch")
    }
    private static func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (value, overflow) = a.addingReportingOverflow(b); guard !overflow else { throw invalid() }; return value
    }
    private static func count(_ shape: [UInt64]) throws -> UInt64 {
        guard shape.count <= 32 else { throw invalid() }
        return try shape.reduce(1) { count, dimension in
            let (value, overflow) = count.multipliedReportingOverflow(by: dimension)
            guard !overflow else { throw invalid() }; return value
        }
    }
    /// Header/index reads are bounded; no tensor allocation or model loading.
    private static func decoderTensors(in source: ModelDirectory) throws -> [String: (Tensor, String)] {
        let index = try JSONDecoder().decode(Index.self, from: source.read(checkpoint + "model.safetensors.index.json"))
        let shards = Set(index.weight_map.values)
        guard shards == Set((1...4).map { String(format: "model-%05d-of-00004.safetensors", $0) }) else { throw invalid() }
        var result: [String: (Tensor, String)] = [:]
        for shard in shards.sorted() {
            try Task.checkCancellation()
            let path = checkpoint + shard, before = try source.fileIdentity(path)
            let fd = try source.openFile(path), handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard let prefix = try handle.read(upToCount: 8), prefix.count == 8 else { throw invalid() }
            let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
            guard length > 0, length <= 16 * 1024 * 1024, before.size >= 8,
                  length <= UInt64(before.size - 8), let data = try handle.read(upToCount: Int(length)), data.count == Int(length),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid() }
            var ranges: [(UInt64, UInt64)] = []
            for (key, value) in object where key != "__metadata__" {
                let tensor = try JSONDecoder().decode(Tensor.self, from: JSONSerialization.data(withJSONObject: value))
                guard tensor.data_offsets.count == 2, let width = ["F32": UInt64(4), "BF16": 2, "F16": 2, "I64": 8, "I32": 4, "BOOL": 1][tensor.dtype] else { throw invalid() }
                let (size, overflow) = try count(tensor.shape).multipliedReportingOverflow(by: width)
                let start = tensor.data_offsets[0], end = tensor.data_offsets[1]
                guard !overflow, end >= start, end - start == size, end <= UInt64(before.size - 8) - length,
                      index.weight_map[key] == shard else { throw invalid() }
                ranges.append((start, end))
                if key.hasPrefix("decoder.") {
                    guard tensor.dtype == "F32", result[key] == nil else { throw invalid() }
                    result[key] = (tensor, shard)
                }
            }
            let sorted = ranges.sorted { $0.0 < $1.0 }
            guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.1 <= $1.0 }),
                  try source.fileIdentity(path) == before else { throw invalid() }
        }
        guard Set(result.keys) == Set(index.weight_map.keys.filter { $0.hasPrefix("decoder.") }), !result.isEmpty else { throw invalid() }
        return result
    }
    static func estimatedDerivedBytes(in source: ModelDirectory) throws -> UInt64 {
        let tensors = try decoderTensors(in: source)
        let bytes = try tensors.values.reduce(UInt64(0)) { try add($0, count($1.0.shape) * 4) }
        // Bounded headers/mapping manifest and publication metadata; data bytes come from headers.
        return try add(bytes, 4 * 1024 * 1024)
    }
    static func requiredFiles(in root: ModelDirectory, entry: ModelCatalogEntry) throws -> [ModelFile] {
        guard supports(entry) else { throw invalid() }
        let derived = try root.child(directory)
        return try entry.files + derivedFiles(in: derived, source: root, entry: entry).map {
            .init(path: directory + "/" + $0.path, size: $0.size, sha256: $0.sha256)
        }
    }
    static func derivedFiles(in derived: ModelDirectory, source: ModelDirectory, entry: ModelCatalogEntry) throws -> [ModelFile] {
        let data = try derived.read("manifest.json", maximum: 1024 * 1024)
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        var expected = entry.files.filter { $0.path.hasPrefix(checkpoint) }
        if entry.id == catalogID {
            // The same F32 conversion can be attached before or after the
            // inventory change. Accept exactly zero or all three pinned rows.
            expected.removeAll { legacyCode.contains($0) }
            if manifest.source.files.count == expected.count + legacyCode.count {
                expected += legacyCode
            }
        }
        guard supports(entry), manifest.schemaVersion == 1, manifest.layerCount == 32,
              manifest.source.converter == recipe, manifest.source.files.count == expected.count,
              Set(manifest.source.files.map(\.path)).count == expected.count,
              manifest.source.files.allSatisfy({ file in expected.contains { $0.path == file.path && $0.size == file.size && $0.sha256 == file.sha256 } }),
              manifest.files.count == 33, Set(manifest.files.map(\.name)) == Set(["resident.safetensors"] + (0..<32).map { String(format: "layer-%03d.safetensors", $0) }) else { throw invalid() }
        let tensors = try decoderTensors(in: source)
        var keys = Set<String>()
        for file in manifest.files {
            guard file.size > 8, file.sha256.count == 64, file.sha256.allSatisfy({ $0.isHexDigit }), !file.parameters.isEmpty else { throw invalid() }
            var targets = Set<String>()
            for parameter in file.parameters {
                guard keys.insert(parameter.sourceKey).inserted, targets.insert(parameter.targetKey).inserted,
                      let (tensor, shard) = tensors[parameter.sourceKey], parameter.sourceShard == shard,
                      parameter.dtype == "F32", parameter.sourceShape == tensor.shape else { throw invalid() }
                var name = String(parameter.sourceKey.dropFirst("decoder.".count)), shape = tensor.shape
                if name.hasPrefix("proj_in.1.") {
                    name = name.replacingOccurrences(of: "proj_in.1.", with: "proj_in.")
                    if name.hasSuffix(".weight") { guard shape.count == 3 else { throw invalid() }; shape.swapAt(1, 2) }
                } else if name.hasPrefix("proj_out.1.") {
                    name = name.replacingOccurrences(of: "proj_out.1.", with: "proj_out.")
                    if name.hasSuffix(".weight") { guard shape.count == 3 else { throw invalid() }; shape = [shape[1], shape[2], shape[0]] }
                }
                let group: String
                if name.hasPrefix("layers.") {
                    let parts = name.split(separator: ".", maxSplits: 2)
                    guard parts.count == 3, let layer = Int(parts[1]), (0..<32).contains(layer), String(layer) == parts[1] else { throw invalid() }
                    group = String(format: "layer-%03d.safetensors", layer); name = String(parts[2])
                } else { group = "resident.safetensors" }
                guard file.name == group, parameter.targetKey == name, parameter.shape == shape else { throw invalid() }
            }
        }
        guard keys == Set(tensors.keys) else { throw invalid() }
        return manifest.files.map { .init(path: $0.name, size: $0.size, sha256: $0.sha256) } + [
            .init(path: "manifest.json", size: UInt64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())]
    }
}
