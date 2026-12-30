import DInference
import Flux2
import Foundation
import MLX
import MLXNN

/// Non-omni text-to-image graph. One sample, one temporal slice, no classifier-free guidance.
struct TurboFlow {
    struct Shape {
        let axes: [Int]
        let heads, layers, refiners: Int
        static let release = Self(axes: [32, 48, 48], heads: 30, layers: 30, refiners: 2)
        var head: Int { axes.reduce(0, +) }
        var width: Int { heads * head }
    }
    let weights: [String: MLXArray]
    let shape: Shape
    var blocks: Flux2PinnedWeightSelection? = nil
    var packed: [String: Packed] = [:]

    struct Packed {
        let words, scales, biases: MLXArray
        var bytes: Int { words.nbytes + scales.nbytes + biases.nbytes }

        init(_ source: MLXArray) throws {
            guard source.dtype == .float32, source.ndim == 2, source.dim(0) > 0,
                  source.dim(1) > 0, source.dim(1) % 64 == 0 else { throw malformed }
            let p = MLX.quantized(source, groupSize: 64, bits: 4)
            guard let offsets = p.biases else { throw malformed }
            words = p.wq
            scales = p.scales
            biases = offsets
            guard words.dtype == .uint32, scales.dtype == .float32, biases.dtype == .float32,
                  words.shape == [source.dim(0), source.dim(1) / 8],
                  scales.shape == [source.dim(0), source.dim(1) / 64],
                  biases.shape == scales.shape else { throw malformed }
            MLX.eval(words, scales, biases)
        }

        func project(_ x: MLXArray) throws -> MLXArray {
            guard x.ndim >= 2, x.dim(-1) == words.dim(1) * 8, x.dtype == .float32 else { throw malformed }
            return MLX.quantizedMM(x, words, scales: scales, biases: biases,
                                   transpose: true, groupSize: 64, bits: 4)
        }
    }

    // A separate user-selected precision. Read, evaluate and release one matrix
    // at a time. Do not persist derived files or retain a per-step layer reader.
    static func residentQ4(from url: URL, files: Flux2FileSet) throws -> Self {
        let source = try Flux2PinnedWeightSelection(snapshot: url, component: .transformer,
                                                    fileSet: files) { _, type in type == .float32 }
        var fixed: [String: MLXArray] = [:]
        var matrices: [String: Packed] = [:]
        var total = 0
        for key in source.tensorNames.sorted() {
            try Task.checkCancellation()
            guard let value = try source.load(where: { $0 == key })[key],
                  value.nbytes <= 157_286_400 else { throw malformed }
            if value.ndim == 2 && key.hasSuffix(".weight") &&
                ["layers.", "noise_refiner.", "context_refiner."].contains(where: { key.hasPrefix($0) }) {
                try Task.checkCancellation()
                let q = try Packed(value)
                total += q.bytes
                matrices[key] = q
            } else {
                MLX.eval(value)
                total += value.nbytes
                fixed[key] = value
            }
            guard total <= 3_890_270_464 else { throw malformed }
        }
        try source.verifyFileIdentities()
        guard matrices.count == 270, total == 3_890_270_464 else { throw malformed }
        return Self(weights: fixed, shape: .release, packed: matrices)
    }

    static func layered(from url: URL, files: Flux2FileSet, shape: Shape) throws -> Self {
        let source = try Flux2PinnedWeightSelection(snapshot: url, component: .transformer,
                                                    fileSet: files) { _, type in type == .float32 }
        let base = try source.load { key in
            !["layers.", "noise_refiner.", "context_refiner."].contains { key.hasPrefix($0) }
        }
        return Self(weights: base, shape: shape, blocks: source)
    }
    private static let malformed = InferenceFailure.inputIntegrityChanged("Invalid image transformer input or weights")

    static func encode(_ prompt: String, from root: URL, files: Flux2FileSet, limit: Int,
                       dtype: DType, layered: Bool = false) throws -> (Flux2TokenBatch, MLXArray) {
        let tokenizer = try Flux2QwenTokenizer.load(from: root, maxLengthOverride: limit, fileSet: files)
        let tokens = try tokenizer.encode(prompts: [prompt], maxLength: limit, addGenerationPrompt: true,
                                          enableThinking: true, truncation: false)
        try Task.checkCancellation()
        let text = try layered
            ? Flux2Qwen3TextEncoder.loadLayered(from: root, dtype: dtype, fileSet: files)
            : Flux2Qwen3TextEncoder.load(from: root, dtype: dtype, fileSet: files)
        let length = Int(tokens.attentionMask.sum().item(Int32.self))
        guard length > 0 && length <= limit else { throw malformed }
        let hidden = try text.promptEmbeds(inputIds: tokens.inputIds, attentionMask: tokens.attentionMask,
                                            hiddenStateLayers: [text.configuration.hiddenLayers - 1])
        let features = hidden[0, 0..<length].asType(.float32)
        MLX.eval(features)
        return (tokens, features)
    }

    static func decode(_ x: MLXArray, from root: URL, files: Flux2FileSet, dtype: DType) throws -> MLXArray {
        let vae = try Flux2AutoencoderKL.load(from: root, dtype: dtype, fileSet: files)
        let rgb = vae.decode(x.asType(dtype) / Float(0.3611) + Float(0.1159)).asType(.float32)
        MLX.eval(rgb)
        return rgb
    }

    static func sigmas(steps: Int) throws -> [Float] {
        guard (2...1000).contains(steps) else { throw malformed }
        return (0..<steps).map { i in
            let s = Double(steps - 1 - i) / Double(steps - 1)
            return Float(3 * s / (1 + 2 * s))
        } + [0]
    }

    static func advance(_ x: MLXArray, prediction: MLXArray, from: Float, to: Float) -> MLXArray {
        // This transformer predicts the negative of the scheduler velocity.
        x.asType(.float32) + (from - to) * prediction.asType(.float32)
    }

    private func weight(_ name: String) throws -> MLXArray {
        guard let w = weights[name], w.dtype == .float32 else { throw Self.malformed }
        return w
    }

    private func linear(_ x: MLXArray, _ name: String, bias: Bool = false) throws -> MLXArray {
        let y: MLXArray
        if let q = packed[name + ".weight"] {
            y = try q.project(x)
        } else {
            let w = try weight(name + ".weight")
            guard w.ndim == 2, w.dim(1) == x.dim(-1) else { throw Self.malformed }
            y = matmul(x, w.T)
        }
        guard bias else { return y }
        let b = try weight(name + ".bias")
        guard b.shape == [y.dim(-1)] else { throw Self.malformed }
        return y + b
    }

    private func norm(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = try weight(name + ".weight")
        guard w.shape == [x.dim(-1)] else { throw Self.malformed }
        return MLXFast.rmsNorm(x, weight: w, eps: 1e-5)
    }

    private func padded(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let n = (32 - x.dim(0) % 32) % 32
        guard x.ndim == 2, x.dim(1) == shape.width else { throw Self.malformed }
        if n == 0 { return x }
        let token = try weight(name)
        guard token.shape == [1, shape.width] else { throw Self.malformed }
        return concatenated([x, broadcast(token, to: [n, shape.width])], axis: 0)
    }

    /// Independent time, row and column phases for pairs of adjacent features.
    private func phases(_ n: Int, positions: (Int) -> [Int]) -> MLXArray {
        let frequency = shape.axes.map { d in (0..<(d / 2)).map { pow(256.0, -2 * Double($0) / Double(d)) } }
        var values = [Float]()
        values.reserveCapacity(n * shape.head / 2)
        for i in 0..<n {
            for (pos, axis) in zip(positions(i), frequency) {
                for f in axis { values.append(Float(Double(pos) * f)) }
            }
        }
        return MLXArray(values, [1, n, 1, shape.head / 2])
    }

    private func block(_ x: MLXArray, _ name: String, _ phase: MLXArray, time: MLXArray?) throws -> MLXArray {
        try Task.checkCancellation()
        if let blocks {
            let tensors = try blocks.load { $0.hasPrefix(name + ".") }
            let local = Self(weights: tensors, shape: shape)
            let y = try local.block(x, name, phase, time: time)
            MLX.eval(y)
            try blocks.verifyFileIdentities()
            return y
        }
        let n = x.dim(0)
        let d = shape.width
        var a = try norm(x, name + ".attention_norm1")
        var modulation: [MLXArray] = []
        if let time {
            let p = try linear(time, name + ".adaLN_modulation.0", bias: true)
            guard p.shape == [1, 4 * d] else { throw Self.malformed }
            modulation = split(p, parts: 4, axis: -1)
            a = a * (1 + modulation[0])
        }
        let c = cos(phase), s = sin(phase)
        func project(_ key: String, rotate: Bool) throws -> MLXArray {
            let y = try linear(a, name + ".attention.to_" + key)
            guard y.shape == [n, d] else { throw Self.malformed }
            var h = y.reshaped(1, n, shape.heads, shape.head)
            if rotate {
                let r = try norm(h, name + ".attention.norm_" + key).reshaped(1, n, shape.heads, shape.head / 2, 2)
                let u = r[.ellipsis, 0], v = r[.ellipsis, 1]
                h = stacked([u * c - v * s, v * c + u * s], axis: -1).reshaped(h.shape)
            }
            return h.transposed(0, 2, 1, 3)
        }
        let attention = try MLXFast.scaledDotProductAttention(
            queries: project("q", rotate: true), keys: project("k", rotate: true),
            values: project("v", rotate: false), scale: 1 / sqrt(Float(shape.head)), mask: .none)
        let merged = attention.transposed(0, 2, 1, 3).reshaped(n, d)
        var output = try norm(linear(merged, name + ".attention.to_out.0"), name + ".attention_norm2")
        if time != nil { output = output * tanh(modulation[1]) }
        let residual = x + output
        var f = try norm(residual, name + ".ffn_norm1")
        if time != nil { f = f * (1 + modulation[2]) }
        let ff = name + ".feed_forward."
        let gated = try silu(linear(f, ff + "w1")) * linear(f, ff + "w3")
        var delta = try norm(linear(gated, ff + "w2"), name + ".ffn_norm2")
        if time != nil { delta = delta * tanh(modulation[3]) }
        return residual + delta
    }

    /// Fixed for one prompt. Only the image and joint blocks consume diffusion time.
    struct Caption {
        fileprivate let values, phase: MLXArray
    }

    func caption(_ text: MLXArray) throws -> Caption {
        guard text.ndim == 2, text.dim(0) > 0, text.dim(0) <= 512 else { throw Self.malformed }
        try Task.checkCancellation()
        var context = try padded(linear(norm(text, "cap_embedder.0"), "cap_embedder.1", bias: true), "cap_pad_token")
        let cp = phases(context.dim(0)) { [$0 + 1, 0, 0] }
        for i in 0..<shape.refiners {
            context = try block(context, "context_refiner.\(i)", cp, time: nil)
            MLX.eval(context)
        }
        MLX.eval(context, cp)
        try blocks?.verifyFileIdentities()
        return .init(values: context, phase: cp)
    }

    func predict(_ x: MLXArray, caption: Caption, sigma: Float) throws -> MLXArray {
        guard x.ndim == 4, x.dim(0) == 1, x.dim(1) == 16,
              (0...1).contains(sigma), x.dim(2) > 0, x.dim(3) > 0,
              x.dim(2) % 2 == 0, x.dim(3) % 2 == 0 else { throw Self.malformed }
        let h = x.dim(2) / 2, w = x.dim(3) / 2
        let t = (1000 - sigma * 1000)
        let angle = MLXArray((0..<128).map { i in t * exp(-log(Float(10000)) * Float(i) / 128) })
        let embedding = concatenated([cos(angle), sin(angle)]).reshaped(1, 256)
        let hidden = try linear(embedding, "t_embedder.mlp.0", bias: true)
        let time = try linear(silu(hidden), "t_embedder.mlp.2", bias: true)
        let patches = x.reshaped(16, h, 2, w, 2).transposed(1, 3, 2, 4, 0).reshaped(h * w, 64)
        var image = try padded(linear(patches, "all_x_embedder.2-1", bias: true), "x_pad_token")
        let context = caption.values
        let offset = context.dim(0) + 1
        let ip = phases(image.dim(0)) { $0 < h * w ? [offset, $0 / w, $0 % w] : [0, 0, 0] }
        let cp = caption.phase
        for i in 0..<shape.refiners {
            image = try block(image, "noise_refiner.\(i)", ip, time: time)
        }
        var joint = concatenated([image, context], axis: 0)
        let phase = concatenated([ip, cp], axis: 1)
        for i in 0..<shape.layers {
            joint = try block(joint, "layers.\(i)", phase, time: time)
            MLX.eval(joint)
        }
        let key = "all_final_layer.2-1."
        let scale = try linear(silu(time), key + "adaLN_modulation.1", bias: true)
        let y = MLXFast.layerNorm(joint, eps: 1e-6) * (1 + scale)
        let out = try linear(y, key + "linear", bias: true)
        guard out.dim(1) == 64 else { throw Self.malformed }
        return out[0..<(h * w)].reshaped(h, w, 2, 2, 16).transposed(4, 0, 2, 1, 3).reshaped(x.shape)
    }
}
