import DMLXBackend
import DInference
import Foundation

/// The standalone wire format never grants file access. Both roots come from
/// the process arguments. A saved request can only confirm those same roots.
struct SingingJob: Sendable, Equatable, Codable {
    public let id: UUID
    public let model: ModelReference
    public let score: SingingRequest
    public let memoryBudgetBytes: UInt64?

    public init(id: UUID = UUID(), model: ModelReference, score: SingingRequest, memoryBudgetBytes: UInt64? = nil) {
        self.id = id
        self.model = model
        self.score = score
        self.memoryBudgetBytes = memoryBudgetBytes
    }

    static func freeze(id: UUID, model: ModelReference, score: SingingRequest, memoryBudgetBytes: UInt64?) throws -> Self {
        let job = Self(id: id, model: model, score: score, memoryBudgetBytes: memoryBudgetBytes)
        try job.validate()
        return job
    }

    public func validate() throws {
        guard model.directory.isFileURL, model.directory.path.hasPrefix("/"),
              model.revision == SingingBackendConfiguration.bankArchiveSHA256,
              score.vocoder.revision == SingingBackendConfiguration.vocoderRevision,
              memoryBudgetBytes != 0 else {
            throw InferenceFailure.invalidRequest("Invalid model or budget for score")
        }
        try score.validate()
    }

    public static func readLegacy(_ bytes: Data, bank: ModelReference, vocoder: ModelReference) throws -> Self {
        guard bytes.count <= 2 * 1024 * 1024 else { throw InferenceFailure.invalidRequest("Oversized score") }
        var parser = AudioJSONParser(data: bytes, maximumDepth: 32)
        guard case .object(let raw) = try parser.parse(),
              Set(raw.keys).subtracting(["memoryBudgetBytes"]) == ["id", "input", "model"],
              case .string(let ident)? = raw["id"], let id = UUID(uuidString: ident),
              let source = raw["model"], let input = raw["input"],
              let payload = try input.object(exactKeys: ["singing"], context: "input")["singing"],
              let nested = try payload.object(exactKeys: ["_0"], context: "payload")["_0"] else {
            throw InferenceFailure.invalidRequest("Expected original score request")
        }
        let fields = try nested.object(exactKeys: ["profileID", "phrase", "pronunciations", "vowelIndices",
                                                  "qualification", "vocoder"], context: "legacy score")
        func matches(_ value: AudioJSONValue?, _ granted: ModelReference) throws -> Bool {
            guard let value, granted.installationID == nil else { return false }
            let pair = try value.object(exactKeys: ["directory", "revision"], context: "folder")
            return pair["directory"] == .string(granted.directory.absoluteString)
                && pair["revision"] == granted.revision.map(AudioJSONValue.string)
        }
        guard try matches(source, bank), try matches(fields["vocoder"], vocoder) else {
            throw InferenceFailure.inputIntegrityChanged("Changed score inputs")
        }
        let budget = try raw["memoryBudgetBytes"]?.requiredUInt64(context: "memoryBudgetBytes")
        return try SingingRequestWire.decodeFields(fields, id: id, model: bank, vocoder: vocoder, budget: budget)
    }
}
