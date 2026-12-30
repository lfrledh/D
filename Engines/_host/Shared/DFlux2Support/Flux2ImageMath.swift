// Scheduler calculations adapted from mzbac/flux2.swift at
// 959a4af7c0721c800851c84431ffd3fa1f353f1f (Apache-2.0).
// See Vendor/flux2-swift/LICENSE and Vendor/flux2-swift.provenance.json.
import DInference
import Flux2
import DMLXBackend
import Foundation
import MLX
import MLXNN

/// The real backend and independent numerical fixtures exercise these same operations.
package enum Flux2ImageMath {
    package struct ReferenceConditioning {
        package let latents: MLXArray
        package let ids: MLXArray
        package let referenceCount: Int

        package init(latents: MLXArray, ids: MLXArray, referenceCount: Int) {
            self.latents = latents
            self.ids = ids
            self.referenceCount = referenceCount
        }
    }

    package static func configure(scheduler: FlowMatchEulerDiscreteScheduler, latents: MLXArray, steps: Int) throws {
        guard steps > 0, latents.ndim == 3, latents.dim(0) > 0 else {
            throw InferenceFailure.backendFailed("Invalid packed latent shape or step count.")
        }
        let sigmas: [Float]?
        if scheduler.config.useFlowSigmas == true {
            sigmas = nil
        } else if steps == 1 {
            sigmas = [1]
        } else {
            let start: Float = 1
            let end: Float = 1 / Float(steps)
            let step = (end - start) / Float(steps - 1)
            sigmas = (0..<steps).map { start + Float($0) * step }
        }
        let mu = scheduler.config.useDynamicShifting ? empiricalMu(length: latents.dim(1), steps: steps) : nil
        try scheduler.setTimesteps(numInferenceSteps: steps, sigmas: sigmas, mu: mu)
        scheduler.setBeginIndex(0)
        guard scheduler.timestepsValues.count == steps else {
            throw InferenceFailure.backendFailed("The scheduler returned an unexpected number of steps.")
        }
    }

    private static func empiricalMu(length: Int, steps: Int) -> Float {
        let a1: Float = 8.73809524e-05
        let b1: Float = 1.89833333
        let a2: Float = 0.00016927
        let b2: Float = 0.45666666
        if length > 4300 { return a2 * Float(length) + b2 }
        let m200 = a2 * Float(length) + b2
        let m10 = a1 * Float(length) + b1
        let a = (m200 - m10) / 190.0
        let b = m200 - 200.0 * a
        return a * Float(steps) + b
    }

    @inline(never)
    package static func step(_ denoiser: Flux2Denoiser, current: MLXArray, timestep: Float,
                     promptEmbeds: MLXArray, textIDs: MLXArray, imageIDs: MLXArray,
                     referenceLatents: MLXArray? = nil, guidanceScale: Float? = nil) throws -> MLXArray {
        let time = MLX.full([current.dim(0)], values: timestep).asType(current.dtype)
        let guidance = guidanceScale.map { MLX.full([current.dim(0)], values: $0) }
        let output = try denoiser.step(
            latents: current, encoderHiddenStates: promptEmbeds, timestep: time,
            imgIds: imageIDs, txtIds: textIDs, imageLatents: referenceLatents, guidance: guidance,
            attentionMask: .none, modelTimestepScale: 0.001)
        MLX.eval(output.prevLatents)
        try requireFinite(output.prevLatents, name: "Denoised latents")
        return output.prevLatents
    }

    package static func referenceTensor(_ input: ImageReferenceInput, dtype: DType) throws -> MLXArray {
        let (pixels, overflow) = input.width.multipliedReportingOverflow(by: input.height)
        let (expected, byteOverflow) = pixels.multipliedReportingOverflow(by: 3)
        guard !overflow, !byteOverflow, input.rgb.count == expected else {
            throw InferenceFailure.invalidRequest("The frozen image reference RGB payload has an invalid length.")
        }
        let bytes = MLXArray(input.rgb, [1, input.height, input.width, 3], dtype: .uint8)
        // Match the pinned preprocessing exactly: normalization arithmetic is FP32.
        // Casting bytes first changes mid-range values such as 128 under BF16 rounding.
        let normalized = bytes.asType(.float32) / MLXArray(Float(127.5)) - MLXArray(Float(1))
        let image = normalized.transposed(0, 3, 1, 2).asType(dtype)
        MLX.eval(image)
        try requireFinite(image, name: "Reference pixels")
        return image
    }

    @inline(never)
    package static func prepareReference(vae: Flux2AutoencoderKL, images: [MLXArray],
                                 dtype: DType, targetBatch: Int = 1,
                                 checkpoint: () throws -> Void = { try Task.checkCancellation() }) throws -> ReferenceConditioning {
        guard targetBatch > 0, !images.isEmpty,
              images.allSatisfy({ $0.ndim == 4 && $0.dim(0) == 1 && $0.dim(1) == 3 }),
              images.count <= Int(Int32.max / 10) else {
            throw InferenceFailure.invalidRequest("References must be ordered NCHW RGB images with representable latent IDs.")
        }
        var sections: [MLXArray] = []
        var idSections: [MLXArray] = []
        sections.reserveCapacity(images.count)
        idSections.reserveCapacity(images.count)
        for (index, image) in images.enumerated() {
            try checkpoint()
            // The upstream helper encodes one image at a time. Evaluate each image before
            // beginning the next so cancellation can stop further VAE work.
            let part = try Flux2LatentPreparation.prepareImageLatents(
                images: [image], batchSize: targetBatch, vae: vae, dtype: dtype, imageIdScale: 10)
            MLX.eval(part.latents, part.ids)
            try checkpoint()
            let offset = MLXArray([Int32(index * 10), 0, 0, 0], [1, 1, 4])
            let ids = part.ids.asType(.int32) + offset
            MLX.eval(ids)
            sections.append(part.latents)
            idSections.append(ids)
            try checkpoint()
        }
        try checkpoint()
        let latents = sections.count == 1 ? sections[0] : MLX.concatenated(sections, axis: 1)
        let ids = idSections.count == 1 ? idSections[0] : MLX.concatenated(idSections, axis: 1)
        MLX.eval(latents, ids)
        try checkpoint()
        guard latents.ndim == 3, ids.ndim == 3,
              latents.dim(0) == targetBatch, ids.dim(0) == targetBatch,
              latents.dim(1) == ids.dim(1), ids.dim(2) == 4 else {
            throw InferenceFailure.backendFailed("FLUX.2 produced invalid reference conditioning geometry.")
        }
        let timeIDs = ids[.ellipsis, 0].asType(.int32).asArray(Int32.self)
        let tokensPerBatch = ids.dim(1)
        let expectedTimes = (1...images.count).map { Int32($0 * 10) }
        let ordered = (0..<targetBatch).allSatisfy { batch in
            let times = timeIDs[(batch * tokensPerBatch)..<((batch + 1) * tokensPerBatch)]
            var previous = Int32(0)
            var seen: [Int32] = []
            for value in times {
                if value != previous { seen.append(value); previous = value }
            }
            return seen == expectedTimes
        }
        guard ordered else {
            throw InferenceFailure.backendFailed("FLUX.2 produced invalid ordered reference conditioning IDs.")
        }
        try requireFinite(latents, name: "Reference latents")
        return ReferenceConditioning(latents: latents, ids: ids,
                                     referenceCount: images.count)
    }

    package static func prepareReference(vae: Flux2AutoencoderKL, image: MLXArray,
                                 dtype: DType, targetBatch: Int = 1) throws -> ReferenceConditioning {
        try prepareReference(vae: vae, images: [image], dtype: dtype, targetBatch: targetBatch)
    }

    package static func appendReferenceIDs(outputIDs: MLXArray,
                                   reference: ReferenceConditioning?) throws -> MLXArray {
        guard outputIDs.ndim == 3, outputIDs.dim(2) == 4,
              (outputIDs[.ellipsis, 0] .== MLXArray(Int32(0))).all().item(Bool.self) else {
            throw InferenceFailure.backendFailed("FLUX.2 produced invalid t0 output latent IDs.")
        }
        guard let reference else { return outputIDs }
        guard reference.ids.dim(0) == outputIDs.dim(0) else {
            throw InferenceFailure.backendFailed("Reference and output latent ID batches do not match.")
        }
        let combined = MLX.concatenated([outputIDs, reference.ids], axis: 1)
        MLX.eval(combined)
        return combined
    }

    /// Upstream VAE loading uses verify:none. Compare the tensors needed by the new
    /// encoder path against the fixed safetensors headers, then evaluate each loaded
    /// tensor so missing, random or non-finite encoder state cannot reach conditioning.
    package static func validateVAEEncoderWeightCoverage(vae: Flux2AutoencoderKL, snapshot: URL,
                                                 expectedDType: DType, fileSet: Flux2FileSet? = nil) throws {
        func required(_ name: String) -> Bool {
            name.hasPrefix("encoder.") || name.hasPrefix("quant_conv.") ||
                name == "bn.running_mean" || name == "bn.running_var"
        }
        let actual = Dictionary(uniqueKeysWithValues: vae.parameters().flattened())
            .filter { required($0.key) }
        guard !actual.isEmpty, actual.keys.contains(where: { $0.hasPrefix("encoder.") }),
              actual["bn.running_mean"] != nil, actual["bn.running_var"] != nil else {
            throw InferenceFailure.backendFailed("The loaded FLUX.2 VAE does not expose complete encoder state.")
        }

        let files = try Flux2WeightsLoader(snapshot: snapshot, fileSet: fileSet).listSafetensors(component: .vae)
        var expected: [String: [Int]] = [:]
        for file in files {
            let reader = try SafeTensorsReader(fileURL: file)
            for metadata in reader.allMetadata() where required(metadata.name) {
                guard expected[metadata.name] == nil else {
                    throw InferenceFailure.backendFailed("The FLUX.2 VAE repeats a required encoder tensor.")
                }
                let shape = metadata.shape
                expected[metadata.name] = shape.count == 4
                    ? [shape[0], shape[2], shape[3], shape[1]] : shape
            }
        }
        guard Set(actual.keys) == Set(expected.keys) else {
            throw InferenceFailure.backendFailed("The FLUX.2 VAE encoder tensor coverage is incomplete.")
        }
        var finiteChecks: [(String, MLXArray)] = []
        finiteChecks.reserveCapacity(actual.count)
        for (name, parameter) in actual {
            guard let expectedShape = expected[name], parameter.shape == expectedShape,
                  parameter.dtype == expectedDType else {
                throw InferenceFailure.backendFailed("The FLUX.2 VAE encoder tensor shape or dtype is invalid: \(name)")
            }
            finiteChecks.append((name, MLX.isFinite(parameter).all()))
        }
        MLX.eval(finiteChecks.map { $0.1 })
        for (name, check) in finiteChecks where !check.item(Bool.self) {
            throw InferenceFailure.backendFailed("VAE encoder tensor \(name) contains NaN or infinity.")
        }
    }

    @inline(never)
    package static func decode(vae: Flux2AutoencoderKL, latents: MLXArray, ids: MLXArray) throws -> MLXArray {
        let unpacked = try Flux2LatentUtils.unpackLatentsWithIds(latents, ids: ids)
        let input = try Flux2LatentUtils.denormalizeAndUnpatchify(unpacked, vae: vae)
        let decoded = vae.decode(input)
        MLX.eval(decoded)
        try requireFinite(decoded, name: "Decoded pixels")
        return decoded
    }

    package static func requireFinite(_ array: MLXArray, name: String) throws {
        guard MLX.isFinite(array).all().item(Bool.self) else {
            throw InferenceFailure.backendFailed("\(name) contain NaN or infinity.")
        }
    }
}
