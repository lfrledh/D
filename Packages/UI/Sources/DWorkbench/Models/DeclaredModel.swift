import Foundation
import DInference

/// Only a build-validated resource supplies operations. A document can reference
/// one of these identifiers, never supply a new implementation or a schema.
struct DeclaredModel: Sendable {
    let model: EngineDeclaration
    let schema: EngineTaskSchema
    var task: EngineTask { schema.task }
    var id: String { "d.engine." + task.rawValue + "." + model.id }
    var identity: String { kind.rawValue + ":" + model.executionRevision }
    var ordered: Bool { task == .text && schema.inputs["messages"] != nil }
    var kind: WorkflowModelKind {
        switch task {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music, .speech: .music
        case .pitch: .pitch
        }
    }

    var output: WorkflowDataKind {
        switch kind {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music: .audio
        case .pitch: .pitch
        }
    }

    static let catalog = Result<EngineCatalog, Error> {
        guard let url = Bundle.module.url(forResource: "declared-engine-index", withExtension: "json") else {
            throw InferenceFailure.invalidRequest("Missing engine catalog")
        }
        return try JSONDecoder().decode(EngineCatalog.self, from: Data(contentsOf: url))
    }
    // S2 uses the original form and operation for existing installations until
    // S3 replaces those projections. Never give one model two operations.
    static let supplied = (try? catalog.get().models) ?? []
    static func operationTitle(_ profile: String) -> String? {
        guard let entry = (try? FrozenModelCatalog.entries())?.first(where: { $0.workflowProfileID == profile }) else { return nil }
        return supplied.first { $0.id == entry.id }?.display.operationTitle
    }

    static let availability: [String: Bool] = Dictionary(supplied.flatMap { model in
        model.tasks.map { (DeclaredModel(model: model, schema: $0).identity, model.offered) }
    }, uniquingKeysWith: { $0 && $1 })
    private static let newEntries = Result<[EngineDeclaration], Error> {
        let existing = Set(try FrozenModelCatalog.entries().map(\.id))
        return try catalog.get().models.filter { !existing.contains($0.id) }
    }
    static let routes: [DeclaredModel] = (try? newEntries.get().flatMap { model in
        model.tasks.map { DeclaredModel(model: model, schema: $0) }
    }) ?? []
    static func route(_ id: String) -> Self? { routes.first { $0.id == id } }

    var entry: ModelCatalogEntry {
        .init(id: model.id, title: model.display.name, repository: model.repository, revision: model.revision,
              files: model.files.map {
                  .init(path: $0.path, size: $0.size, sha256: $0.sha256,
                        digestAlgorithm: $0.digestAlgorithm == .gitBlobSHA1 ? .gitBlobSHA1 : .sha256,
                        sourceRepository: $0.repository, sourceRevision: $0.revision)
              }, workflowProfileID: id, workflowIdentity: identity, modelSpec: model.display.precision)
    }

    static func entries() throws -> [ModelCatalogEntry] {
        try newEntries.get().map { model in
            guard let first = model.tasks.first else { throw InferenceFailure.invalidRequest("Missing task") }
            return DeclaredModel(model: model, schema: first).entry
        }
    }
}

extension EngineParameter {
    func field() throws -> WorkflowFieldDefinition {
        switch (type, self.default) {
        case (.seed, .number(let value)): return .init(id, helpKey, .text(multiline: false), .text(value.description))
        case (.text, .text(let value)): return .init(id, helpKey, .text(multiline: true), .text(value))
        case (.boolean, .flag(let value)): return .init(id, helpKey, .flag, .flag(value))
        case (.integer, .number(let value)):
            if let number = Int(value.description) { return .init(id, helpKey, .integer, .integer(number)) }
        case (.decimal, .number(let value)):
            if let number = Double(value.description), number.isFinite {
                return .init(id, helpKey, .decimal, .decimal(number))
            }
        default: break
        }
        throw InferenceFailure.invalidRequest(id)
    }

    func scalar(_ value: WorkflowScalar?) throws -> EngineScalar {
        switch (type, value) {
        case (.seed, .text(let digits)):
            if let number = UInt64(digits), String(number) == digits { return .number(Decimal(number)) }
        case (.integer, .integer(let n)): return .number(Decimal(n))
        case (.decimal, .decimal(let n)) where n.isFinite:
            if let exact = Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX")) {
                return .number(exact)
            }
        case (.text, .text(let text)): return .text(text)
        case (.boolean, .flag(let flag)): return .flag(flag)
        default: break
        }
        throw InferenceFailure.invalidRequest(id)
    }
}
