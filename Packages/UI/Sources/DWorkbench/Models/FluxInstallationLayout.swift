import Foundation

// Keep generic catalog and digest verification independent of image formats.
// These calls run in the same verification jobs as the full hashes. Only the
// three FLUX.2 layouts need an additional bounded read of their metadata.
extension ModelDirectory {
    func verifyInstallation(_ entry: ModelCatalogEntry, files: [ModelFile]) throws -> [String: ModelFileIdentity] {
        let verified = try verify(files)
        if let layout = FluxInstallationLayout(entry) {
            try layout.check(in: self, verified: verified)
            try Task.checkCancellation()
            guard try entries(expectedPaths: Set(verified.keys)) == verified else {
                throw ModelLibraryError.integrity("Model files changed during FLUX.2 verification.",
                    presentationCode: "model.failure.modelDirectoryChangedDuringValidation")
            }
        }
        return verified
    }

    func verifyRequiredInstallation(_ entry: ModelCatalogEntry) throws -> ModelRequiredTree {
        let verified = try verifyRequired(entry.files)
        if let layout = FluxInstallationLayout(entry) {
            try layout.check(in: self, verified: verified.files)
            try Task.checkCancellation()
            guard try requiredTree(paths: Set(verified.files.keys)) == verified else {
                throw ModelLibraryError.integrity("Model files changed during FLUX.2 verification.",
                    presentationCode: "model.failure.requiredFilesChangedDuringValidation")
            }
        }
        return verified
    }
}

private enum FluxInstallationLayout {
    case kleinQ8, kleinBF16, dev

    init?(_ entry: ModelCatalogEntry) {
        // A profile or operation alone does not imply this on-disk format.
        // Independent CPU modules and injected single-file UI fixtures share them.
        let hasLayout = entry.files.contains { $0.path.hasSuffix(".safetensors") || $0.path == "model_index.json" }
        if let row = KleinRegistration.all.first(where: { $0.id == entry.id || $0.revision == entry.revision }) {
            guard hasLayout || entry.repository == row.repository else { return nil }
            self = row.q8 ? .kleinQ8 : .kleinBF16
        } else if entry.id == "flux2-dev-bf16" || entry.workflowProfileID == "d.image.flux2-dev" {
            guard hasLayout || entry.repository == "black-forest-labs/FLUX.2-dev" else { return nil }
            self = .dev
        } else {
            return nil
        }
    }

    private struct Tensor: Decodable {
        let dtype: String
        let shape: [Int]
        let data_offsets: [Int]

        var byteCount: Int? {
            guard let width = ["BF16": 2, "U32": 4, "F32": 4, "I64": 8][dtype], shape.count <= 8 else { return nil }
            var count = width
            for dim in shape {
                let (next, overflow) = count.multipliedReportingOverflow(by: dim)
                guard dim > 0, !overflow else { return nil }
                count = next
            }
            return count
        }
    }
    private struct Index: Decodable {
        let weight_map: [String: String]
    }
    private struct Quantization: Decodable {
        struct Layer: Decodable {
            let file, name: String
            let in_dim, out_dim: Int
            let shape: [Int]
        }
        let bits, group_size: Int
        let mode: String
        let layers: [Layer]
    }
    private struct Text: Decodable { let hidden_size, num_hidden_layers: Int }
    private struct Mistral: Decodable { let text_config: Text }
    private struct Transformer: Decodable {
        let num_layers, num_single_layers, num_attention_heads, attention_head_dim, joint_attention_dim: Int
    }
    private struct VAE: Decodable { let latent_channels: Int }

    private func invalid(_ path: String) -> ModelLibraryError {
        .integrity("Invalid FLUX.2 weight layout: \(path)", presentationCode: "model.failure.fluxWeightLayout",
                   arguments: ["path": path])
    }

    // DWorkbench cannot import the MLX reader. Read the length and JSON only,
    // through the existing no-follow descriptors. Offsets must tile the file.
    private func tensors(_ path: String, in directory: ModelDirectory,
                         identity: ModelFileIdentity) throws -> [String: Tensor] {
        let fd = try directory.openFile(path)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard try ModelDirectory.identity(fd, regular: true) == identity,
              let prefix = try handle.read(upToCount: 8), prefix.count == 8 else { throw invalid(path) }
        let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
        guard length > 0, length <= 4 * 1024 * 1024, identity.size > 8 + Int64(length),
              let data = try handle.read(upToCount: Int(length)), data.count == Int(length),
              let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              header.count <= 8192 else { throw invalid(path) }
        let payload = Int(identity.size) - 8 - Int(length)
        var result: [String: Tensor] = [:]
        let decoder = JSONDecoder()
        for (name, value) in header where name != "__metadata__" {
            guard !name.isEmpty, let object = value as? [String: Any], object.count == 3,
                  let tensor = try? decoder.decode(Tensor.self, from: JSONSerialization.data(withJSONObject: object)),
                  tensor.data_offsets.count == 2, let bytes = tensor.byteCount else { throw invalid(path) }
            let start = tensor.data_offsets[0], end = tensor.data_offsets[1]
            guard start >= 0, end > start, end <= payload, end - start == bytes else { throw invalid(path) }
            result[name] = tensor
        }
        var cursor = 0
        for tensor in result.values.sorted(by: { $0.data_offsets[0] < $1.data_offsets[0] }) {
            guard tensor.data_offsets[0] == cursor else { throw invalid(path) }
            cursor = tensor.data_offsets[1]
        }
        guard cursor == payload, try ModelDirectory.identity(fd, regular: true) == identity else { throw invalid(path) }
        return result
    }

    func check(in directory: ModelDirectory, verified: [String: ModelFileIdentity]) throws {
        func metadata<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            try Task.checkCancellation()
            guard verified[path] != nil else { throw invalid(path) }
            let bytes = try directory.read(path, maximum: 4 * 1024 * 1024)
            guard let value = try? JSONDecoder().decode(type, from: bytes) else { throw invalid(path) }
            return value
        }
        func shards(_ stem: String, count: Int) -> [String] {
            if count == 1 { return [stem + ".safetensors"] }
            return (1...count).map { stem + String(format: "-%05d-of-%05d.safetensors", $0, count) }
        }
        let text = shards("text_encoder/model", count: self == .dev ? 10 : 2)
        let dit = shards("transformer/diffusion_pytorch_model", count: self == .dev ? 7 : 1)
        let vae = "vae/diffusion_pytorch_model.safetensors"
        let paths = text + dit + [vae]
        guard Set(verified.keys.filter { $0.hasSuffix(".safetensors") }) == Set(paths) else {
            throw invalid("model_index.json")
        }

        var weights: [String: Tensor] = [:]
        var owners: [String: String] = [:]
        for path in paths {
            try Task.checkCancellation()
            guard let identity = verified[path] else { throw invalid(path) }
            let header = try tensors(path, in: directory, identity: identity)
            let component = String(path.prefix { $0 != "/" })
            for (name, tensor) in header {
                let key = component + "." + name
                guard owners[key] == nil else { throw invalid(path) }
                owners[key] = path
                weights[key] = tensor
            }
        }

        func checkIndex(_ path: String, component: String, shards: [String]) throws {
            let index = try metadata(Index.self, path)
            let prefix = component + "."
            let actual = owners.filter { $0.key.hasPrefix(prefix) }
            guard index.weight_map.count == actual.count,
                  Set(index.weight_map.values.map { component + "/" + $0 }) == Set(shards),
                  index.weight_map.allSatisfy({ owners[prefix + $0.key] == component + "/" + $0.value })
            else { throw invalid(path) }
        }

        let encoder = self == .dev ? "text_encoder.language_model.model." : "text_encoder.model."
        let hidden = self == .dev ? 5120 : 2560
        let width = self == .dev ? 6144 : 3072
        let layers = self == .dev ? 40 : 36
        let double = self == .dev ? 8 : 5
        let single = self == .dev ? 48 : 20
        guard weights[encoder + "norm.weight"]?.shape == [hidden],
              weights[encoder + "embed_tokens.weight"]?.shape.last == hidden else { throw invalid(text[0]) }
        let textPath = "text_encoder/config.json"
        let config: Text
        if self == .dev { config = try metadata(Mistral.self, textPath).text_config }
        else { config = try metadata(Text.self, textPath) }
        guard config.hidden_size == hidden, config.num_hidden_layers == layers else { throw invalid(textPath) }
        let transformer = try metadata(Transformer.self, "transformer/config.json")
        guard transformer.num_layers == double, transformer.num_single_layers == single,
              transformer.num_attention_heads == width / 128, transformer.attention_head_dim == 128,
              transformer.joint_attention_dim == 3 * hidden else { throw invalid("transformer/config.json") }
        guard try metadata(VAE.self, "vae/config.json").latent_channels == 32 else { throw invalid("vae/config.json") }

        let textIndex = "text_encoder/model.safetensors.index.json"
        if self != .kleinQ8 {
            try checkIndex(textIndex, component: "text_encoder", shards: text)
            guard verified["quantization.json"] == nil else { throw invalid("quantization.json") }
        } else {
            guard verified[textIndex] == nil else { throw invalid(textIndex) }
        }
        if self == .dev {
            try checkIndex("transformer/diffusion_pytorch_model.safetensors.index.json", component: "transformer", shards: dit)
        }

        var packed = Set<String>()
        if self == .kleinQ8 {
            let path = "quantization.json"
            let q = try metadata(Quantization.self, path)
            guard q.bits == 8, q.group_size == 64, q.mode == "affine" else { throw invalid(path) }
            for layer in q.layers {
                let key = layer.name + ".weight"
                guard layer.in_dim > 0, layer.out_dim > 0, layer.in_dim.isMultiple(of: 64),
                      layer.shape == [layer.out_dim, layer.in_dim], layer.file != vae,
                      owners[key] == layer.file, packed.insert(key).inserted,
                      weights[key]?.dtype == "U32", weights[key]?.shape == [layer.out_dim, layer.in_dim / 4]
                else { throw invalid(path) }
                for suffix in [".scales", ".biases"] {
                    let aux = layer.name + suffix
                    guard owners[aux] == layer.file, let tensor = weights[aux],
                          tensor.dtype == "F32" || tensor.dtype == "BF16",
                          tensor.shape == [layer.out_dim, layer.in_dim / 64] else { throw invalid(path) }
                    packed.insert(aux)
                }
            }
            guard packed.contains("transformer.context_embedder.weight"),
                  packed.contains(where: { $0.hasPrefix(encoder + "layers.") }) else { throw invalid(path) }
        }

        guard weights["transformer.context_embedder.weight"]?.shape ==
                [width, transformer.joint_attention_dim / (self == .kleinQ8 ? 4 : 1)] else { throw invalid(dit[0]) }
        let counter = "vae.bn.num_batches_tracked"
        guard weights.keys.filter({ $0.hasPrefix("vae.") }).count == 251,
              weights[counter]?.dtype == "I64", weights[counter]?.shape == [],
              weights["vae.encoder.conv_in.weight"]?.shape.count == 4,
              weights["vae.decoder.conv_out.weight"]?.shape.count == 4 else { throw invalid(vae) }
        for (key, tensor) in weights where key != counter && !packed.contains(key) {
            let expected = key.hasPrefix("vae.") && self == .dev ? "F32" : "BF16"
            guard tensor.dtype == expected else { throw invalid(owners[key] ?? key) }
        }
        // Check each block separately. Packed matrices store four 8-bit values
        // per U32, so a tiny tensor or oversized unrelated shard cannot stand in.
        func checkBlocks(_ prefix: String, count: Int, width: Int, minimum: Int, path: String) throws {
            var matrices = Set<Int>()
            var counts = Array(repeating: 0, count: count)
            for (name, tensor) in weights where name.hasPrefix(prefix) {
                let part = name.dropFirst(prefix.count).prefix { $0 != "." }
                guard let index = Int(part), String(index) == part, (0..<count).contains(index) else { throw invalid(path) }
                counts[index] += 1
                if name.hasSuffix(".weight"), tensor.shape.count == 2,
                   self != .kleinQ8 || tensor.dtype == "U32",
                   tensor.shape[0] >= width, tensor.shape[1] >= width / (tensor.dtype == "U32" ? 4 : 1) {
                    matrices.insert(index)
                }
            }
            guard matrices.count == count, counts.allSatisfy({ $0 >= minimum }) else { throw invalid(path) }
        }
        try checkBlocks(encoder + "layers.", count: layers, width: hidden, minimum: 9, path: text[0])
        try checkBlocks("transformer.transformer_blocks.", count: double, width: width, minimum: 16, path: dit[0])
        try checkBlocks("transformer.single_transformer_blocks.", count: single, width: width, minimum: 4, path: dit[0])
    }
}
