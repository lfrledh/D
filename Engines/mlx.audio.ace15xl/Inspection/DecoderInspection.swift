import DCore
import Foundation

/// A complete decoder is required alongside the original encoder, codec and
/// configuration files. Inspect tensor maps without allocating any weights.
public enum DecoderInspection: AttachmentInspection {
    public static let engine = "mlx.audio.ace15xl"
    public static let converter = "decoder-layers-f32"
    public static var retainedFilesDescriptionKey: String? { "modelManagement.local.aceDerived" }
    public static let version = 1
    public static let directory = "D-ACE-F32-v1"
    public static let recipe = "ace-xl-f32-ssd-v1"
    public static let completionLeaf = "manifest.json"
    public static let leaves = Set(["manifest.json", "resident.safetensors"] +
        (0..<32).map { String(format: "layer-%03d.safetensors", $0) })
    public static func permitsRoot(_ stage: String?) -> Bool { stage == nil }

    public static func branch(_ component: String, below path: [String]) -> ConversionBranch {
        switch path.count {
        case 0: return component.hasPrefix(".ace-convert-") || component == "Content" ? .exclusive : .reject
        case 1:
            let digest = component.count == 64 && component.allSatisfy(\.isHexDigit)
            return component.hasPrefix(".ace-prepare-") || component == "reused" || digest ? .exclusive : .reject
        default: return .reject
        }
    }

    public static func accountsFor(_ leaf: String, below path: [String]) -> Bool {
        !path.isEmpty && leaf != completionLeaf && leaves.contains(leaf)
    }

    private static let checkpoint = "checkpoints/acestep-v15-xl-sft/"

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
    private static func invalid() -> AttachmentMismatch { .init() }
    private static func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (value, overflow) = a.addingReportingOverflow(b); guard !overflow else { throw invalid() }; return value
    }
    private static func multiply(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (value, overflow) = a.multipliedReportingOverflow(by: b)
        guard !overflow else { throw invalid() }
        return value
    }
    private static func count(_ shape: [UInt64]) throws -> UInt64 {
        guard shape.count <= 32 else { throw invalid() }
        return try shape.reduce(1) { count, dimension in
            let (value, overflow) = count.multipliedReportingOverflow(by: dimension)
            guard !overflow else { throw invalid() }; return value
        }
    }
    /// Header/index reads are bounded; no tensor allocation or model loading.
    private static func decoderTensors(in source: any InstallationReader) throws -> [String: (Tensor, String)] {
        let index = try JSONDecoder().decode(Index.self, from: source.read(checkpoint + "model.safetensors.index.json", maximum: 16 * 1024 * 1024))
        let shards = Set(index.weight_map.values)
        guard shards == Set((1...4).map { String(format: "model-%05d-of-00004.safetensors", $0) }) else { throw invalid() }
        var result: [String: (Tensor, String)] = [:]
        for shard in shards.sorted() {
            try Task.checkCancellation()
            let (sizeOnDisk, data) = try source.tensorHeader(checkpoint + shard)
            guard sizeOnDisk >= 8, UInt64(data.count) <= sizeOnDisk - 8,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid() }
            var ranges: [(UInt64, UInt64)] = []
            for (key, value) in object where key != "__metadata__" {
                let tensor = try JSONDecoder().decode(Tensor.self, from: JSONSerialization.data(withJSONObject: value))
                guard tensor.data_offsets.count == 2, let width = ["F32": UInt64(4), "BF16": 2, "F16": 2, "I64": 8, "I32": 4, "BOOL": 1][tensor.dtype] else { throw invalid() }
                let (size, overflow) = try count(tensor.shape).multipliedReportingOverflow(by: width)
                let start = tensor.data_offsets[0], end = tensor.data_offsets[1]
                guard !overflow, end >= start, end - start == size, end <= sizeOnDisk - 8 - UInt64(data.count),
                      index.weight_map[key] == shard else { throw invalid() }
                ranges.append((start, end))
                if key.hasPrefix("decoder.") {
                    guard tensor.dtype == "F32", result[key] == nil else { throw invalid() }
                    result[key] = (tensor, shard)
                }
            }
            let sorted = ranges.sorted { $0.0 < $1.0 }
            guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.1 <= $1.0 }) else { throw invalid() }
        }
        guard Set(result.keys) == Set(index.weight_map.keys.filter { $0.hasPrefix("decoder.") }), !result.isEmpty else { throw invalid() }
        return result
    }
    public static func estimate(in source: any InstallationReader) throws -> UInt64 {
        let tensors = try decoderTensors(in: source)
        let bytes = try tensors.values.reduce(UInt64(0)) { try add($0, multiply(count($1.0.shape), 4)) }
        // Bounded headers/mapping manifest and publication metadata; data bytes come from headers.
        return try add(bytes, 4 * 1024 * 1024)
    }
    public static func inspect(_ derived: any InstallationReader, source: any InstallationReader,
                               files: [AttachmentFile], previous: [AttachmentFile]) throws -> [AttachmentFile] {
        let data = try derived.read("manifest.json", maximum: 1024 * 1024)
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        var expected = files.filter { $0.path.hasPrefix(checkpoint) }
        if !previous.isEmpty {
            expected.removeAll { previous.contains($0) }
            if manifest.source.files.count == expected.count + previous.count {
                expected += previous
            }
        }
        guard manifest.schemaVersion == 1, manifest.layerCount == 32,
              manifest.source.converter == recipe, manifest.source.files.count == expected.count,
              Set(manifest.source.files.map(\.path)).count == expected.count,
              manifest.source.files.allSatisfy({ file in expected.contains { $0.path == file.path && $0.size == file.size && $0.sha256 == file.sha256 } }),
              manifest.files.count == 33, Set(manifest.files.map(\.name)) == leaves.subtracting(["manifest.json"]) else { throw invalid() }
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
            .init(path: "manifest.json", size: UInt64(data.count), sha256: DChecksum.sha256(data))]
    }
}
