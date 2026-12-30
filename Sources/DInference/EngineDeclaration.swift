import Foundation

/// The task axis is independent of the engine, model, installation and calling surface.
public enum EngineTask: String, Codable, CaseIterable, Sendable {
    case text = "text.generate", image = "image.generate", video = "video.generate"
    case music = "music.generate", speech = "speech.generate", pitch = "audio.pitch"

    public var capability: InferenceCapability {
        switch self {
        case .text: .textGeneration
        case .image: .imageGeneration
        case .video: .videoGeneration
        case .music, .speech: .audioGeneration
        case .pitch: .audioPitchAnalysis
        }
    }

    var ports: Set<String> {
        switch self {
        case .text: ["prompt", "messages", "images", "videos", "files", "tools"]
        case .image: ["prompt", "references"]
        case .video: ["prompt", "firstFrame", "lastFrame"]
        case .music: ["prompt", "lyrics", "notes", "chords", "referenceAudio", "sourceAudio"]
        case .speech: ["text"]
        case .pitch: ["audio"]
        }
    }
}

public enum EngineResidency: String, Codable, Sendable { case full, low }

/// Plain JSON, not an expression language. No executable path can be supplied by a project.
public struct EngineDeclaration: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public enum Digest: String, Codable, Sendable { case sha256, gitBlobSHA1 }
        public let digestAlgorithm: Digest?
        public let path: String
        public let size: UInt64
        public let sha256: String
        public let repository, revision: String?
    }
    public struct Display: Codable, Equatable, Sendable {
        public let family, name, precision, purposeKey: String
        public let componentPages: [String: String]?

        /// A provider credit is part of the signed display metadata. Never use it
        /// for downloads, discovery, or automatic network requests.
        public struct Attribution: Codable, Equatable, Sendable {
            public let text, url: String
            public var destination: URL? {
                guard !text.isEmpty, text.utf8.count <= 128,
                      text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                      text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      url.utf8.count <= 1024, let parsed = URL(string: url),
                      parsed.absoluteString == url, parsed.scheme == "https",
                      let host = parsed.host, !host.isEmpty,
                      parsed.user == nil, parsed.password == nil else { return nil }
                return parsed
            }
        }
        public let attribution: Attribution?

        /// These are explicit, user-opened pages, never automatic download sources.
        public static func componentURL(_ raw: String) -> URL? {
            guard raw.utf8.count <= 512, let url = URL(string: raw),
                  let host = url.host, ["github.com", "huggingface.co"].contains(host),
                  raw == "https://" + host + url.path else { return nil }
            let parts = url.path.dropFirst().components(separatedBy: "/")
            guard parts.count >= 3, parts.allSatisfy({ part in
                !part.isEmpty && part != "." && part != ".." &&
                    part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
            }) else { return nil }
            return url
        }
        public let engineLabel, identityLabel, precisionKey, operationTitle: String?
        public let deviceKey: String?
        public let parameterCount: UInt64?
        public let distilled: Bool?
        public let specifications: [EngineSpecification]?
    }
    public struct Binding: Codable, Equatable, Sendable {
        public let id: String
        public let minVersion: Int
        public let config: [String: TextJSONValue]
    }
    public struct Preparation: Codable, Equatable, Sendable {
        public let engine, converter: String
        public let version: Int
        public let residency: EngineResidency?
    }
    public let id, repository, revision: String
    /// Source revision is a download pin. Some installed formats instead
    /// use the content digest of a particular required file at execution.
    public let executionArtifact: String?
    public let tensorLayout: TensorLayout?

    /// Signed dimensions and file organization, independent of model naming.
    public struct TensorLayout: Codable, Equatable, Sendable {
        public let textShards, diffusionShards: Int
        public let nestedText: Bool
        public let hidden, width, layers, doubleBlocks, singleBlocks: Int
        public let vaeType: String
        public let packed8: Bool
        public let archivedProfile: String?
        public let matchArchivedRevision: Bool

        private func shards(_ stem: String, count: Int) -> [String] {
            guard (1...128).contains(count) else { return [] }
            if count == 1 { return [stem + ".safetensors"] }
            return (1...count).map { stem + String(format: "-%05d-of-%05d.safetensors", $0, count) }
        }
        public var textFiles: [String] { shards("text_encoder/model", count: textShards) }
        public var diffusionFiles: [String] {
            shards("transformer/diffusion_pytorch_model", count: diffusionShards)
        }
        public var decoderFile: String { "vae/diffusion_pytorch_model.safetensors" }

        func accepts(_ files: Set<String>) -> Bool {
            guard bounded else { return false }
            let required: Set<String> = ["text_encoder/config.json", "transformer/config.json", "vae/config.json"]
            return required.isSubset(of: files)
                && files.filter { $0.hasSuffix(".safetensors") } == Set(textFiles + diffusionFiles + [decoderFile])
                && files.contains("text_encoder/model.safetensors.index.json") == !packed8
                && files.contains("quantization.json") == packed8
                && (diffusionShards == 1 || files.contains("transformer/diffusion_pytorch_model.safetensors.index.json"))
        }

        public var bounded: Bool {
            (1...128).contains(textShards) && (1...128).contains(diffusionShards)
                && [hidden, width].allSatisfy { (1...131072).contains($0) } && width.isMultiple(of: 128)
                && [layers, doubleBlocks, singleBlocks].allSatisfy { (1...4096).contains($0) }
                && ["BF16", "F32"].contains(vaeType)
                && archivedProfile.map(EngineDeclaration.identifier) != false
        }
    }

    /// Optional signed namespace for prepared packages that identify one
    /// particular execution recipe at the same upstream revision.
    public let executionNamespace: String?
    /// Distinct configurations may execute at the same pinned repository revision.
    /// Scope the workflow choice, never the source pin or the engine reference.
    /// Optional manual method. Absence preserves the earlier editor and automatic admission.
    /// Nodes with inline note editing start with a signed, editable example.
    public let initialMelody: MelodyGrid?
    /// A prompt-only background music task, suitable for automatic composition templates.
    public let supportsScoring: Bool?
    /// An offline archive is verified by digest, never treated as a Git revision.
    public let localArchive: Bool?
    public let manualLowMemoryMethod: LowMemoryMethod?
    public let workflowNamespace: String?
    public var workflowRevision: String {
        (workflowNamespace.map { $0 + "@" } ?? "") + executionRevision
    }
    public var executionRevision: String {
        if let executionNamespace { return executionNamespace + "@" + revision }
        guard let executionArtifact else { return revision }
        return files.first { $0.path == executionArtifact }?.sha256 ?? ""
    }
    public let files: [File]
    public let acquisitionDisclosure: EngineAcquisitionDisclosure?
    public let display: Display
    public let engine: Binding
    public let tasks: [EngineTaskSchema]
    public let residency: [EngineResidency]
    public let memory: [String: UInt64]
    /// A byte-preserving layout operation belongs to the installation owner.
    /// It never changes the inference revision or invokes a numeric converter.
    public enum Assembly: String, Codable, Sendable { case folderWithManifest, localComponentSet }
    public let assembly: Assembly?
    public let preparedOutputBytes: UInt64?
    public let preparation: [Preparation]
    public var requiresAssembly: Bool { assembly != nil || preparation.contains { $0.residency == nil } }
    public private(set) var offered: Bool
    /// Only considered for a separately identified, compiled-in extension QA build.
    public let extensionTrial: Bool?

    #if DEBUG || D_EXTENSION_QA
    func enablingTrial() -> EngineDeclaration {
        var copy = self
        if extensionTrial == true && commandOnly != true { copy.offered = true }
        return copy
    }
    #endif
    /// An optional offline developer entry point, independent of App distribution.
    public let commandLine: Bool?
    /// Offline packages may be pinned by an archive digest. They have no
    /// App repository, workflow operation, or remote download endpoint.
    public let commandOnly: Bool?
    public var allowsCommand: Bool { commandLine ?? offered }
    public let verification: [String]

    /// Each component root must own a nonempty, disjoint portion of the signed files.
    /// The order is the order in which the picker asks for those directories.
    public var componentDirectories: [String]? {
        guard localArchive == true, case .array(let source)? = engine.config["componentDirectories"],
              source.count == 2, case .string(let first) = source[0], case .string(let second) = source[1],
              first.lowercased() != second.lowercased(), [first, second].allSatisfy({ name in
                  !name.isEmpty && ![".", ".."].contains(name) && !name.contains("/") &&
                  files.contains { $0.path.hasPrefix(name + "/") }
              }),
              files.allSatisfy({ $0.path.hasPrefix(first + "/") || $0.path.hasPrefix(second + "/") })
        else { return nil }
        return [first, second]
    }

    public func validate(engines: [String: Int], keys: Set<String>) throws {
        try requireModel(Self.identifier(id) && Self.identifier(engine.id)
            && engine.minVersion > 0 && (engines[engine.id] ?? 0) >= engine.minVersion, "engine binding")
        try requireModel(!repository.isEmpty && Self.pin(revision)
            && !files.isEmpty && Set(files.map { $0.path.lowercased() }).count == files.count, "source")
        if commandOnly == true {
            try requireModel(!offered && allowsCommand, "command-only model cannot be offered")
        }
        if engine.config["componentDirectories"] != nil {
            try requireModel(componentDirectories != nil, "component directories")
        }
        if let credit = display.attribution {
            try requireModel(credit.destination != nil, "model attribution")
        }
        if let pages = display.componentPages {
            try requireModel(componentDirectories.map(Set.init) == Set(pages.keys)
                && Set(pages.values).count == pages.count
                && pages.values.allSatisfy { Display.componentURL($0) != nil }, "component pages")
        }
        if localArchive == true {
            try requireModel(revision.utf8.count == 64 && assembly == nil && preparation.isEmpty
                && files.allSatisfy { $0.digestAlgorithm != .gitBlobSHA1 }, "local archive")
        }
        if supportsScoring == true {
            try requireModel(tasks.contains { $0.task == .music && $0.inputs["prompt"] != nil &&
                $0.inputs.allSatisfy { $0.key == "prompt" || !$0.value.required } }, "background music inputs")
        }

        if let layout = tensorLayout {
            try requireModel(layout.accepts(Set(files.map(\.path))) && tasks.contains { $0.task == .image }
                && engine.config["quantized"] == .bool(layout.packed8), "tensor layout")
        }
        if let initialMelody {
            try requireModel(!initialMelody.rows.isEmpty && initialMelody.rows.count <= 4096
                && tasks.contains(where: { $0.task == .music && $0.inputs["notes"] != nil }), "inline melody")
        }
        if manualLowMemoryMethod != nil {
            try requireModel(residency.contains(.low) && residency.contains(.full)
                && tasks.allSatisfy { !$0.parameters.contains(where: { $0.id == "loadingStrategy" }) }, "loading method")
        }
        if let workflowNamespace {
            try requireModel(workflowNamespace == id, "workflow namespace must be the declaration id")
        }
        if let executionNamespace {
            try requireModel(Self.identifier(executionNamespace) && executionArtifact == nil, "execution namespace")
        }
        if assembly != nil {
            try requireModel(executionNamespace != nil && preparation.isEmpty && preparedOutputBytes == nil,
                             "ambiguous package layout")
        }
        if let bytes = preparedOutputBytes {
            let total = files.reduce(UInt64(0)) { sum, file in
                let next = sum.addingReportingOverflow(file.size)
                return next.overflow ? .max : next.partialValue
            }
            try requireModel(bytes > 0 && bytes <= UInt64(Int64.max) && total <= UInt64(Int64.max) - bytes
                             && !preparation.isEmpty, "preparation size")
        }
        if let executionArtifact {
            try requireModel(files.contains { $0.path == executionArtifact && $0.digestAlgorithm != .gitBlobSHA1 },
                             "missing execution identity")
        }
        for file in files {
            try requireModel(!file.path.contains("\\") && !file.path.utf8.contains(0)
                && file.path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
                && file.size > 0 && file.sha256.utf8.count == (file.digestAlgorithm == .gitBlobSHA1 ? 40 : 64) && Self.pin(file.sha256)
                && (file.repository == nil) == (file.revision == nil)
                && file.repository?.isEmpty != true && Self.pin(file.revision ?? revision), "source file")
        }
        try requireModel(!display.name.isEmpty && !display.family.isEmpty && !display.precision.isEmpty
            && display.parameterCount != 0 && keys.contains(display.purposeKey)
            && display.precisionKey.map(keys.contains) != false && display.engineLabel?.isEmpty != true
            && display.deviceKey.map(keys.contains) != false && display.identityLabel?.isEmpty != true, "display")
        if let specifications = display.specifications {
            try requireModel(!specifications.isEmpty && Set(specifications.map(\.descriptorID)).count == specifications.count,
                             "specifications")
            for item in specifications {
                try item.validate(keys: keys)
                try requireModel(item.archive == nil || tasks.contains { $0.task == .music }, "archived music")
            }
        }
        if let info = acquisitionDisclosure {
            try requireModel(info.version == 2 && !info.checkedAt.isEmpty
                && !info.components.isEmpty && Set(info.components.map(\.id)).count == info.components.count,
                "disclosure")
            for component in info.components {
                try requireModel(!component.id.isEmpty && !component.scopes.isEmpty
                    && component.scopes.allSatisfy { keys.contains("modelAcquisition.scope." + $0) }
                    && component.license.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } != false
                    && !component.sources.isEmpty, "disclosure component")
                for source in component.sources {
                    try requireModel(source.url.scheme == "https" && source.url.host != nil && source.url.user == nil
                        && source.url.password == nil && !source.evidence.isEmpty &&
                        source.sha256.map { $0.utf8.count == 64 && Self.pin($0) } != false, "disclosure source")
                }
            }
        }
        try requireModel(!verification.isEmpty && verification.allSatisfy { !$0.isEmpty }
            && !memory.isEmpty && !residency.isEmpty && Set(residency).count == residency.count, "evidence or residency")
        // A conversion authorizes one signed action on one route. A different
        // converter cannot silently win because it appears earlier in the list.
        try requireModel(Set(preparation.map(\.residency)).count == preparation.count, "ambiguous preparation")
        for step in preparation {
            try requireModel((engines[step.engine] ?? 0) > 0 && Self.identifier(step.converter)
                && step.version > 0 && step.residency.map(residency.contains) != false, "preparation")
        }
        try requireModel(!tasks.isEmpty && Set(tasks.map(\.task)).count == tasks.count, "tasks")
        for schema in tasks { try schema.validate(keys: keys) }
    }

    static func identifier(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    static func pin(_ s: String) -> Bool {
        [40, 64].contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

func requireModel(_ condition: Bool, _ field: String) throws {
    guard condition else { throw InferenceFailure.invalidRequest("Invalid model contract: \(field)") }
}

/// Preserve the exact spelling of integral seeds through JSON (including UInt64.max).
public enum EngineScalar: Codable, Sendable, Equatable {
    case number(Decimal), text(String), flag(Bool)

    public init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if let value = try? box.decode(Bool.self) { self = .flag(value) }
        else if let value = try? box.decode(String.self) { self = .text(value) }
        else { self = .number(try box.decode(Decimal.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .number(let value): try box.encode(value)
        case .text(let value): try box.encode(value)
        case .flag(let value): try box.encode(value)
        }
    }
}

public struct EngineParameter: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case integer, decimal, boolean, text, seed }
    public enum Group: String, Codable, Sendable { case basic, advanced }
    public struct Step: Codable, Equatable, Sendable {
        public let base: Int64
        public let every: Int64
    }
    public let id, helpKey: String
    public let type: Kind
    public let group: Group
    public let unit: String?
    /// An opt-in field has an initial editor value but remains absent until selected.
    /// A missing seed or sampling penalty is not the same operation as sending zero.
    public let optional: Bool?
    public let `default`: EngineScalar
    public let min, max: Decimal?
    public let multipleOf: Int64?
    public let step: Step?
    public let fixed: EngineScalar?
    public let oneOf: [EngineScalar]?

    func check(_ value: EngineScalar) throws {
        try requireModel(fixed.map { $0 == value } != false && oneOf?.contains(value) != false, id)
        switch (type, value) {
        case (.boolean, .flag), (.text, .text):
            try requireModel(min == nil && max == nil && multipleOf == nil && step == nil, id)
        case (.integer, .number(let n)), (.decimal, .number(let n)), (.seed, .number(let n)):
            try requireModel(n.isFinite && min.map { n >= $0 } != false && max.map { n <= $0 } != false, id)
            if type == .seed {
                try requireModel(UInt64(n.description) != nil && step == nil && multipleOf == nil, id)
            } else if type == .integer || step != nil || multipleOf != nil {
                guard let integer = Int64(n.description) else { throw InferenceFailure.invalidRequest(id) }
                if let multipleOf { try requireModel(multipleOf > 0 && integer % multipleOf == 0, id) }
                if let step {
                    let (delta, overflow) = integer.subtractingReportingOverflow(step.base)
                    try requireModel(!overflow && step.every > 0 && delta >= 0 && delta % step.every == 0, id)
                }
            }
        default: throw InferenceFailure.invalidRequest("Wrong parameter type: \(id)")
        }
    }
}

public struct EngineTaskSchema: Codable, Sendable, Equatable {
    public struct Port: Codable, Sendable, Equatable {
        public let required: Bool
        public let maximum: Int?
    }
    public struct Condition: Codable, Sendable, Equatable {
        public let when: [String: EngineScalar]
        public let require, hide, forbid: [String]?
        public let fixed: [String: EngineScalar]?
    }
    public struct Product: Codable, Sendable, Equatable {
        public let factors: [String]
        public let limit: UInt64
    }
    public let task: EngineTask
    public let inputs: [String: Port]
    public let output: [String: TextJSONValue]
    public let parameters: [EngineParameter]
    public let maxProduct: [Product]?
    public let conditions: [Condition]?

    /// Optional editing advice. Never part of a frozen inference payload.
    public struct Sampling: Codable, Sendable, Equatable {
        public static let keys = ["temperature", "topP", "topK", "minP", "presencePenalty", "repetitionPenalty"]
        public let thinking, ordinary: [String: EngineScalar]
    }
    public enum ZeroBudget: String, Codable, Sendable { case reserveAnswerQuarter }
    public let recommendedSampling: Sampling?
    public let zeroThinkingBudget: ZeroBudget?

    func validate(keys: Set<String>) throws {
        try requireModel(!inputs.isEmpty && !output.isEmpty && Set(inputs.keys).isSubset(of: task.ports)
            && inputs.values.allSatisfy { ($0.maximum ?? 1) > 0 }, "ports")
        if task == .text {
            try requireModel(inputs["messages"]?.required != true || inputs["prompt"]?.required != true,
                             "conflicting conversation inputs")
        }
        let ids = Set(parameters.map(\.id))
        try requireModel(ids.count == parameters.count && ids.isDisjoint(with: inputs.keys), "parameter IDs")
        for p in parameters {
            try requireModel(EngineDeclaration.identifier(p.id) && keys.contains(p.helpKey)
                && (p.type == .seed) == (p.id == "seed") && !["residency", "modelID", "task", "messagesJSON", "toolsJSON", "outputMode"].contains(p.id), p.id)
            try p.check(p.default)
            for choice in p.oneOf ?? [] { try p.check(choice) }
        }
        let allowed = ids.union(inputs.keys)
        for rule in conditions ?? [] {
            let targets = (rule.require ?? []) + (rule.hide ?? []) + (rule.forbid ?? [])
            let fixed = Set((rule.fixed ?? [:]).keys)
            try requireModel((!targets.isEmpty || !fixed.isEmpty) && fixed.isSubset(of: ids)
                && fixed.isDisjoint(with: rule.forbid ?? []) && !rule.when.isEmpty && Set(targets).isSubset(of: allowed)
                && Set(rule.when.keys).isSubset(of: ids), "condition")
            for p in parameters {
                if let v = rule.when[p.id] { try p.check(v) }
                if let v = rule.fixed?[p.id] { try p.check(v) }
            }
        }
        for limit in maxProduct ?? [] {
            try requireModel(limit.limit > 0 && limit.factors.count >= 2
                && Set(limit.factors).isSubset(of: ids), "product")
        }
        if recommendedSampling != nil || zeroThinkingBudget != nil {
            try requireModel(task == .text && parameters.contains { $0.id == "thinking" && $0.type == .boolean },
                             "missing thinking switch")
        }
        if zeroThinkingBudget != nil {
            for id in ["maximumOutput", "thinkingBudget"] {
                try requireModel(parameters.contains { $0.id == id && $0.type == .integer }, id)
            }
        }
        if let profile = recommendedSampling {
            for (thinking, row) in [(true, profile.thinking), (false, profile.ordinary)] {
                try requireModel(Set(row.keys) == Set(Sampling.keys), "incomplete sampling advice")
                for (key, scalar) in row {
                    let field = parameters.first { $0.id == key }
                    guard case .number(let n) = scalar, field?.type == (key == "topK" ? .integer : .decimal),
                          n >= 0 || key == "presencePenalty",
                          (key != "topP" && key != "repetitionPenalty") || n > 0,
                          (key != "topP" && key != "minP") || n <= 1 else {
                        throw InferenceFailure.invalidRequest("Invalid sampling recommendation: " + key)
                    }
                }
                let values = row.merging(["thinking": .flag(thinking)]) { _, right in right }
                _ = try resolve(values, counts: [:], checkingDefaults: true)
            }
        }
        _ = try resolve([:], counts: [:], checkingDefaults: true)
    }

    public func hiddenFields(for values: [String: EngineScalar]) -> Set<String> {
        let filled = defaults.merging(values) { _, new in new }
        return Set((conditions ?? []).filter { rule in rule.when.allSatisfy { filled[$0] == $1 } }.flatMap { $0.hide ?? [] })
    }

    private var defaults: [String: EngineScalar] {
        var result = [String: EngineScalar]()
        for p in parameters where p.optional != true { result[p.id] = p.default }
        return result
    }

    func resolve(_ values: [String: EngineScalar], counts: [String: Int], checkingDefaults: Bool = false) throws -> [String: EngineScalar] {
        let defaults = self.defaults
        try requireModel(Set(values.keys).isSubset(of: parameters.map(\.id))
            && Set(counts.keys).isSubset(of: inputs.keys), "unsupported field")
        var result = defaults.merging(values) { _, new in new }
        var required = Set(inputs.filter { $0.value.required }.keys)
        var forbidden = Set<String>()
        for rule in conditions ?? [] where rule.when.allSatisfy({ result[$0] == $1 }) {
            for (key, fixed) in rule.fixed ?? [:] {
                try requireModel(result[key] == fixed, key)
                required.insert(key)
            }
            required.formUnion(rule.require ?? [])
            forbidden.formUnion(rule.forbid ?? [])
        }
        try requireModel(required.intersection(inputs.keys).isDisjoint(with: hiddenFields(for: values)),
                         "required input cannot be hidden")
        try requireModel(forbidden.isDisjoint(with: required) && forbidden.isDisjoint(with: values.keys)
            && forbidden.isDisjoint(with: counts.keys), "forbidden field")
        for key in forbidden { result.removeValue(forKey: key) }
        if !checkingDefaults {
            try requireModel(required.isSubset(of: Set(result.keys).union(counts.keys)), "missing field")
        }
        for (name, count) in counts {
            // A text template may distinguish an explicit empty tool list from
            // an omitted list. This cannot satisfy a required port.
            let emptyTools = count == 0 && task == .text && name == "tools" && !required.contains(name)
            try requireModel((count > 0 || emptyTools) && count <= (inputs[name]?.maximum ?? 1), name)
        }
        for p in parameters {
            if let value = result[p.id] {
                try p.check(value)
                // A closed decimal range cannot express the open lower bound.
                // Sampling receives Float, so reject positive values lost in conversion.
                if task == .text && p.id == "topP" {
                    guard case .number(let n) = value, n > 0, n <= 1,
                          NSDecimalNumber(decimal: n).floatValue > 0 else {
                        throw InferenceFailure.invalidRequest("topP")
                    }
                }
            }
        }
        for constraint in maxProduct ?? [] {
            var product: UInt64 = 1
            for name in constraint.factors {
                guard case let .number(n) = result[name], let factor = UInt64(n.description), factor > 0,
                      factor <= constraint.limit / product else { throw InferenceFailure.invalidRequest("Product limit") }
                product *= factor
            }
        }
        return result
    }
}
