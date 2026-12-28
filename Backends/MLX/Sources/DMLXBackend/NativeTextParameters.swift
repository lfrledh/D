import CryptoKit
import Darwin
import DCore
import Foundation
import DInference

/// Bind the editor's values once. Do not silently turn a missing setting into
/// zero, rewrite text, or infer an effective limit from a past request.
package struct NativeTextParameters {
    package let values: [String: EngineScalar]

    package init(values: [String: EngineScalar]) {
        self.values = values
    }

    package static func fields(for input: TextRequest) throws -> [String: EngineScalar] {
        func number(_ value: Float) throws -> EngineScalar {
            guard value.isFinite, let decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")),
                  Float(decimal.description) == value else { throw InferenceFailure.invalidRequest("Sampling precision") }
            return .number(decimal)
        }
        var fields: [String: EngineScalar] = [
            "maximumOutput": .number(Decimal(input.maxTokens)),
            "temperature": try number(input.temperature), "topP": try number(input.topP)
        ]
        if let limit = input.execution?.maximumPromptTokens { fields["maximumPromptTokens"] = .number(Decimal(limit)) }
        if let value = input.topK { fields["topK"] = .number(Decimal(value)) }
        if let value = input.minP { fields["minP"] = try number(value) }
        if let value = input.presencePenalty { fields["presencePenalty"] = try number(value) }
        if let value = input.repetitionPenalty { fields["repetitionPenalty"] = try number(value) }
        if let seed = input.seed { fields["seed"] = .number(Decimal(seed)) }
        if let template = input.chatTemplateOverride { fields["chatTemplate"] = .text(template) }
        return fields
    }

    private func read<T>(_ key: String, parse: (String) -> T?) throws -> T? {
        guard let field = values[key] else { return nil }
        guard case let .number(n) = field, let value = parse(n.description) else {
            throw InferenceFailure.invalidRequest(key)
        }
        return value
    }

    package func int(_ name: String) throws -> Int? { try read(name, parse: Int.init) }
    package func float(_ name: String) throws -> Float? { try read(name, parse: Float.init) }

    package func input(prompt: String, profile: ExecutionProfileReference, mode: EngineResidency,
               messages: [TextMessage]? = nil, tools: [TextToolDefinition]? = nil,
               images: [TextImageReference]? = nil, video: TextVideoReference? = nil,
               visual: TextVisualProcessing? = nil, thinking: TextThinkingOptions? = nil,
               seed: UInt64? = nil, template: String? = nil) throws -> TextRequest {
        guard let max = try int("maximumOutput"), let temperature = try float("temperature"),
              let topP = try float("topP") else { throw InferenceFailure.invalidRequest("Incomplete sampler") }
        let selection = try int("maximumPromptTokens").map {
            TextExecutionSelection(profile: profile, maximumPromptTokens: $0)
        }
        return try TextRequest(prompt: prompt, maxTokens: max, temperature: temperature, topP: topP, execution: selection,
            images: images, video: video, visualProcessing: visual, messages: messages, tools: tools,
            thinking: thinking, seed: seed, loadingStrategy: mode == .low ? .ssdLayered : .resident,
            chatTemplateOverride: template, topK: int("topK"), minP: float("minP"),
            presencePenalty: float("presencePenalty"), repetitionPenalty: float("repetitionPenalty"))
    }
}

package extension NativeEngineHost {
    /// Existing projects always supply the exact revision. Only a direct folder caller
    /// (e.g. the CLI) may resolve an omitted revision, and only from a unique file set.
    static func textDeclaration(for model: ModelReference, in models: [EngineDeclaration]) throws -> EngineDeclaration {
        let matches = try models.filter { spec in
            guard spec.offered else { return false }
            if let revision = model.revision { return spec.revision == revision }
            guard model.installationID == nil else { return false }
            try Task.checkCancellation()
            return spec.files.allSatisfy { f in
                let resource = model.directory.appendingPathComponent(f.path)
                guard let item = try? AudioFileSystem.regularFile(resource, label: f.path, maximumBytes: f.size)
                else { return false }
                return item.size >= 0 && UInt64(item.size) == f.size
            }
        }
        guard matches.count == 1, let spec = matches.first else { throw InferenceFailure.invalidRequest("Unknown text files") }
        if model.revision == nil {
            // Names and lengths only narrow down candidates. Verify all matching
            // bytes before assigning a pinned revision to an unlabelled directory.
            for file in spec.files {
                try Task.checkCancellation()
                let url = model.directory.appendingPathComponent(file.path)
                let (fd, identity) = try AudioFileSystem.openRegularFile(url, label: file.path)
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var sha = SHA256()
                var git = Insecure.SHA1()
                let gitBlob = file.digestAlgorithm == .gitBlobSHA1
                if gitBlob { git.update(data: Data("blob \(file.size)\0".utf8)) }
                var remaining = file.size
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let chunk = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))), !chunk.isEmpty
                    else { throw InferenceFailure.inputIntegrityChanged("Short model file") }
                    if gitBlob { git.update(data: chunk) } else { sha.update(data: chunk) }
                    remaining -= UInt64(chunk.count)
                }
                let hash = gitBlob ? DChecksum.hex(git.finalize()) : DChecksum.hex(sha.finalize())
                guard identity.size == file.size, hash == file.sha256,
                      try AudioFileSystem.regularFile(url, label: file.path, maximumBytes: file.size) == identity
                else { throw InferenceFailure.inputIntegrityChanged("Unregistered text files do not match the declaration") }
            }
        }
        return spec
    }
}
