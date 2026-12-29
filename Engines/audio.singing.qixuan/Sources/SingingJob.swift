import DMLXBackend
import DInference
import Foundation

/// The standalone wire format never grants file access. Both roots come from
/// the process arguments. A saved request can only confirm those same roots.
public struct SingingJob: Sendable, Equatable, Codable {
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

    private struct Legacy: Decodable {
        enum Payload: Decodable { case singing(SingingRequest) }
        let id: UUID
        let input: Payload
        let model: ModelReference
        let memoryBudgetBytes: UInt64?
    }

    public static func readLegacy(_ bytes: Data, bank: ModelReference, vocoder: ModelReference) throws -> Self {
        guard bytes.count <= 2 * 1024 * 1024 else { throw InferenceFailure.invalidRequest("Oversized score") }
        var parser = AudioJSONParser(data: bytes, maximumDepth: 32)
        _ = try parser.parse()
        let old = try JSONDecoder().decode(Legacy.self, from: bytes)
        guard case .singing(let score) = old.input else { throw InferenceFailure.invalidRequest("Expected score") }
        guard old.model == bank && score.vocoder == vocoder else {
            throw InferenceFailure.inputIntegrityChanged("Changed score inputs")
        }
        return try freeze(id: old.id, model: bank, score: score, memoryBudgetBytes: old.memoryBudgetBytes)
    }
}
