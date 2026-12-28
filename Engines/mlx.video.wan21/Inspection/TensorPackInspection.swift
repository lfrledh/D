import DCore
import Foundation

public enum TensorPackInspection: ExecutionPackInspection {
    public static let engine = "mlx.video.wan21"
    public static let converter = "original-names-tensor-shards"
    public static let version = 1
    public static let marker = "D-VIDEO-PREPARED.json"
    public static let stagePrefix = ".d-wan-preparing-"

    public static func permitsExternalSubset(repository: String, revision: String) -> Bool {
        repository == "Wan-AI/Wan2.1-T2V-1.3B" && revision == "37ec512624d61f7aa208f7ea8140a131f93afc9a"
    }

    public static func permitsRoot(_ stage: String?) -> Bool {
        guard let stage else { return false }
        return stage.hasPrefix(stagePrefix) && !stage.contains("/")
    }

    public static func branch(_ component: String, below path: [String]) -> ConversionBranch {
        path.isEmpty && ["text", "vae", "diffusion", "tokenizer"].contains(component) ? .shared : .reject
    }

    public static func accountsFor(_ leaf: String, below path: [String]) -> Bool {
        path.count == 1 && path.first != "tokenizer" && leaf.hasSuffix(".safetensors") &&
            leaf.count == 16 && leaf.prefix(4).allSatisfy(\.isNumber)
    }

    private struct Manifest: Decodable {
        var schemaVersion: Int
        var complete: Bool
        var repository: String
        var revision: String
        var preparation: String
        var precision: [String: String]
        var tensors: [Tensor]
        var originals: [Original]
    }
    private struct Tensor: Decodable {
        var role: String; var name: String; var path: String
        var shape: [Int]; var dtype: String; var size: UInt64; var sha256: String
    }
    private struct Original: Decodable { var path: String; var size: UInt64; var sha256: String }

    public static func inspect(manifest data: Data, files source: [AttachmentFile], repository: String,
                               revision: String) throws -> [AttachmentFile] {
        let value = try JSONDecoder().decode(Manifest.self, from: data)
        guard permitsExternalSubset(repository: repository, revision: revision), value.schemaVersion == 1, value.complete,
              value.revision == revision, value.repository == "Wan-AI/Wan2.1-T2V-1.3B",
              value.preparation == "original-names-tensor-shards-v1",
              value.precision == ["text": "BF16", "diffusion": "BF16 with original FP32 time/head/modulation/norm tensors", "vae": "F32"],
              value.tensors.count == 1261,
              Set(value.originals.map(\.path)).count == value.originals.count,
              Set(value.originals.map(\.path)) == Set(source.map(\.path)),
              value.originals.allSatisfy({ original in source.contains { $0.path == original.path && $0.size == original.size && $0.sha256 == original.sha256 } }) else {
            throw InventoryFailure("Wan 执行包清单与固定原始模型或精度不一致。", presentationCode: "model.failure.wanPreparedManifestMismatch")
        }
        var counts: [String: Int] = [:], names = Set<String>(), paths = Set<String>()
        let files = try value.tensors.map { row -> AttachmentFile in
            let index = counts[row.role, default: 0]
            guard ["text", "diffusion", "vae"].contains(row.role),
                  row.path == String(format: "%@/%04d.safetensors", row.role, index),
                  !row.name.isEmpty, row.name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 46 }),
                  names.insert(row.role + ":" + row.name).inserted, paths.insert(row.path).inserted,
                  !row.shape.isEmpty, row.shape.count <= 5, row.shape.allSatisfy({ $0 > 0 && $0 <= Int(Int32.max) }),
                  row.size > 0, row.sha256.count == 64, row.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw InventoryFailure("Wan 执行包张量清单无效。", presentationCode: "model.failure.wanTensorManifestInvalid")
            }
            let fp32 = row.role == "vae" || (row.role == "diffusion" &&
                (["time_embedding.", "time_projection.", "head."].contains(where: row.name.hasPrefix) || row.name.hasSuffix(".modulation") || row.name.split(separator: ".").contains(where: { $0.hasPrefix("norm") })))
            guard row.dtype == (fp32 ? "F32" : "BF16") else { throw InventoryFailure("Wan 张量精度与既定转换不一致。", presentationCode: "model.failure.wanTensorPrecisionMismatch") }
            counts[row.role] = index + 1
            return .init(path: row.path, size: row.size, sha256: row.sha256)
        }
        guard counts == ["text": 242, "diffusion": 825, "vae": 194] else { throw InventoryFailure("Wan 模型张量不完整。", presentationCode: "model.failure.wanTensorsIncomplete") }
        let markerFile = AttachmentFile(path: marker, size: UInt64(data.count), sha256: DChecksum.sha256(data))
        let tokenizerFiles = WanTokenizerResource.files.map { AttachmentFile(path: $0.preparedPath, size: $0.size, sha256: $0.sha256) }
        return files + tokenizerFiles + [markerFile]
    }
}
