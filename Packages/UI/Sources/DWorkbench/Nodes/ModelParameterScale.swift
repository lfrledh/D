import Foundation

/// Published rounded logical counts. Packed quantized file element counts are not parameter counts.
public struct ModelParameterScale: Equatable, Sendable {
    public enum Scope: Sendable { case total, languageModel, transformer, vocoder, officialPublished }
    public let publishedBillions: String
    public let activeBillions: String?
    public let scope: Scope
    public let sourceURLs: [String]
    public let checkedAt: String
    public let noteKey: String?
    public init(publishedBillions: String, activeBillions: String?, scope: Scope, sourceURLs: [String], checkedAt: String, noteKey: String? = nil) {
        self.publishedBillions = publishedBillions; self.activeBillions = activeBillions; self.scope = scope
        self.sourceURLs = sourceURLs; self.checkedAt = checkedAt; self.noteKey = noteKey
    }
}
public extension ModelNodeDescriptor {
    var parameterScale: ModelParameterScale? { ModelNodeCatalog.parameterScale(modelIdentity: modelIdentity, revision: revision) }
    var weightSummary: String? {
        if let value = ModelNodeCatalog.weightSummaries[modelIdentity + "@" + revision] { return value }
        guard ModelNodeCatalog.entries.contains(where: { $0.id == id && $0.modelIdentity == modelIdentity && $0.revision == revision }) else { return nil }
        if let module = CompiledTextRegistration.identity("text:" + revision), module.id == id {
            return module.precision
        }
        if let module = CompiledImageRegistration.all.first(where: { $0.id == id && $0.revision == revision }) {
            return module.precision
        }
        if let registration = KleinRegistration.all.first(where: { $0.id == id }) {
            return registration.q8 ? "model.spec.weight.q8Compute" : "BF16"
        }
        switch id {
        case "flux2-dev-bf16": return "BF16"
        case "sm-music", "sm-sfx", "medium": return "FP16 · codec FP32"
        case "wan21-t2v-1.3b-bf16-v1": return "model.spec.weight.wanMixed"
        case "ace-step-1.5-xl-sft-f32-no-lm": return "FP32"
        case "audio.singing.qixuan": return "model.spec.weight.acoustic"
        case "mrt2-small-export-v1": return "model.spec.weight.graphUnknown"
        case "swift-f0-0.1.2-cpu-v1": return "model.spec.weight.inputOnly"
        case "video.model.minimax-h3-fl2va-bf16-full-v1", "video.model.ltx-2.3-dev-bf16-full-v1", "video.model.ltx-2.5-dev-bf16-full-v1": return "BF16"
        case "video.model.ltx-2.3-dev-q8-gemma3-q4-test-v1": return "model.spec.weight.ltxMixed"
        default: return nil
        }
    }
    var unrecordedScaleReasonKey: String? {
        guard ModelNodeCatalog.entries.contains(where: { $0.id == id && $0.modelIdentity == modelIdentity && $0.revision == revision }) else { return nil }
        if KleinRegistration.all.contains(where: { $0.id == id && $0.q8 }) { return "model.spec.unknown.convertedCount" }
        switch id {
        case "sm-music", "sm-sfx": return "model.spec.unknown.stableAudioConflict"
        case "swift-f0-0.1.2-cpu-v1": return "model.spec.unknown.swiftVersion"
        case "video.model.ltx-2.5-dev-bf16-full-v1": return "model.spec.unknown.ltx25"
        default: return nil
        }
    }
}
public extension ModelNodeCatalog {
    fileprivate static let weightSummaries: [String: String] = Dictionary(
        (((try? TextModelProfiles.registered()) ?? []) + ((try? TextModelProfiles.registeredVLM()) ?? [])).map {
            ($0.repository + "@" + $0.revision, $0.quantizationBits == 0 ? "BF16" : "Q\($0.quantizationBits) · affine")
        }, uniquingKeysWith: { first, _ in first })
    static func parameterScale(modelIdentity: String, revision: String) -> ModelParameterScale? {
        if let node = TextModelProfiles.byRevision[revision], node.profile.repository == modelIdentity { return node.scale }
        if let profile = KleinRegistration.all.first(where: { !$0.q8 && $0.repository == modelIdentity && $0.revision == revision }) {
            return .init(publishedBillions: "4", activeBillions: nil, scope: .transformer, sourceURLs: ["https://huggingface.co/black-forest-labs/FLUX.2-klein-4B/raw/\(profile.revision)/README.md"], checkedAt: profile.scaleCheckedAt)
        }
        switch (modelIdentity, revision) {
        case ("black-forest-labs/FLUX.2-dev", "26afe3a78bb242c0a8bb181dcc8937bb16e5c66c"):
            // Public official model card; fixed revision README required authorization.
            return .init(publishedBillions: "32", activeBillions: nil, scope: .transformer,
                sourceURLs: ["https://huggingface.co/black-forest-labs/FLUX.2-dev"], checkedAt: "2026-10-21")
        case ("google/magenta-realtime-2 · mrt2_small", "010aa0dcb0dfd27b24f0ad07b4dad63e8f9521cc"):
            return .init(publishedBillions: "0.23", activeBillions: nil, scope: .transformer, sourceURLs: ["https://huggingface.co/google/magenta-realtime-2/blob/010aa0dcb0dfd27b24f0ad07b4dad63e8f9521cc/README.md"], checkedAt: "2026-10-21", noteKey: "model.spec.note.mrt2")
        case ("ACE-Step/acestep-v15-xl-sft", "d06de46b4622f781cf07f4a013a67d591ca52819"):
            return .init(publishedBillions: "4", activeBillions: nil, scope: .transformer, sourceURLs: ["https://huggingface.co/ACE-Step/acestep-v15-xl-sft/blob/d06de46b4622f781cf07f4a013a67d591ca52819/README.md"], checkedAt: "2026-10-21", noteKey: "model.spec.note.ace")
        case ("Wan-AI/Wan2.1-T2V-1.3B", "37ec512624d61f7aa208f7ea8140a131f93afc9a"):
            return .init(publishedBillions: "1.3", activeBillions: nil, scope: .transformer, sourceURLs: ["https://huggingface.co/Wan-AI/Wan2.1-T2V-1.3B/blob/37ec512624d61f7aa208f7ea8140a131f93afc9a/README.md"], checkedAt: "2026-10-21", noteKey: "model.spec.note.wan")
        case ("MiniMaxAI/MiniMax-H3 · FL2VA", "42ed227ee7df40d41602854ae760620d6eb651fe"):
            return .init(publishedBillions: "33", activeBillions: nil, scope: .transformer, sourceURLs: ["https://huggingface.co/MiniMaxAI/MiniMax-H3/blob/42ed227ee7df40d41602854ae760620d6eb651fe/README.md"], checkedAt: "2026-10-21", noteKey: "model.spec.note.minimax")
        case ("Qixuan 绮萱 2.7.0 DiffSinger/OpenUtau ONNX + nvidia/bigvgan_v2_44khz_128band_512x", "BigVGAN 95a9d1dcb12906c03edd938d77b9333d6ded7dfb · Qixuan 2.7.0 fixture-bound"):
            return .init(publishedBillions: "0.122", activeBillions: nil, scope: .vocoder, sourceURLs: ["https://huggingface.co/nvidia/bigvgan_v2_44khz_128band_512x/raw/95a9d1dcb12906c03edd938d77b9333d6ded7dfb/README.md"], checkedAt: "2026-10-21", noteKey: "model.spec.note.qixuan")
        case ("stabilityai/stable-audio-3-optimized / medium", "da6edc54ddba10bfd79a077102ded687f80e882b"):
            return .init(publishedBillions: "1.4", activeBillions: nil, scope: .transformer, sourceURLs: ["https://arxiv.org/html/2605.17991v1"], checkedAt: "2026-10-21", noteKey: "model.spec.note.stableAudio")
        case ("Lightricks/LTX · dev", "cfc837526e56abf8657823a0ae192eec3a40177d"):
            return .init(publishedBillions: "20.9", activeBillions: nil, scope: .officialPublished, sourceURLs: ["https://ltx.io/newsroom/ltx-2-3-offers-creative-intelligence-without-the-cloud-costs"], checkedAt: "2026-10-21", noteKey: "model.spec.note.ltx23")
        case ("Lightricks/LTX · dev", "6671a7572a530862d1d60ce393b5d93491e3f76b"):
            return .init(publishedBillions: "20.9", activeBillions: nil, scope: .officialPublished, sourceURLs: ["https://ltx.io/newsroom/ltx-2-3-offers-creative-intelligence-without-the-cloud-costs"], checkedAt: "2026-10-21", noteKey: "model.spec.note.ltx23q8")
        default: return nil
        }
    }
}
