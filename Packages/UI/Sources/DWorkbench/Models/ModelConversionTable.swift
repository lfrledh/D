import DInference
import Foundation

/// The installation owner authorizes a staging URL. The implementation is taken
/// only from installed code, never from a project, bookmark or local manifest.
public struct ModelConversionTable: Sendable {
    public typealias Action = @Sendable (ModelCatalogEntry, URL, URL) async throws -> Void
    private struct Key: Hashable {
        let id, repository, revision: String
        let residency: EngineResidency?
    }
    struct Contract: Sendable {
        let engine: String
        let converter: String
        let version: Int
        let residency: EngineResidency?
        let files: [ModelFile]
        let action: Action

        func matches(_ entry: ModelCatalogEntry) -> Bool { entry.matchesPinnedFiles(files) }

        func identity(for entry: ModelCatalogEntry) throws -> String {
            // The installation digest also binds remote paths, profile, and
            // download origins. Do not reuse consent on any recipe change.
            let source = try ModelLibrary.recipeIdentity(entry)
            return [engine, converter, String(version), residency?.rawValue ?? "acquire", source].joined(separator: "/")
        }
    }
    private var actions: [Key: Contract] = [:]
    public init() {}

    public mutating func register(engineID: String, action: @escaping Action) throws {
        let catalog = try DeclaredModel.catalog.get()
        guard let implementation = catalog.engines.first(where: { $0.id == engineID }) else {
            throw InferenceFailure.invalidRequest("Unknown preparation implementation")
        }
        var next = self
        for model in catalog.models where model.offered {
            for step in model.preparation where step.engine == engineID {
                guard implementation.converters[step.converter] == step.version,
                      model.preparation.filter({ $0.residency == step.residency }).count == 1 else {
                    throw InferenceFailure.invalidRequest("Unsupported or ambiguous preparation")
                }
                guard let task = model.tasks.first else { throw InferenceFailure.invalidRequest("Missing task") }
                let entry = DeclaredModel(model: model, schema: task).entry
                if step.residency != nil {
                    guard step.residency == .low else { throw InferenceFailure.invalidRequest("Unsupported attachment route") }
                    _ = try ModelAttachment(entry)
                } else {
                    _ = try ModelConvertedPackage.inspector(for: entry)
                }
                try next.bind(entry, engine: engineID, converter: step.converter, version: step.version,
                              residency: step.residency, action: action)
            }
        }
        self = next
    }

    mutating func bind(_ entry: ModelCatalogEntry, engine: String, converter: String, version: Int,
                       residency: EngineResidency?, action: @escaping Action) throws {
        let key = Key(id: entry.id, repository: entry.repository, revision: entry.revision, residency: residency)
        guard actions[key] == nil else { throw InferenceFailure.invalidRequest("Duplicate preparation") }
        actions[key] = Contract(engine: engine, converter: converter, version: version, residency: residency,
                                files: entry.files.sorted { $0.path < $1.path }, action: action)
    }

    private func binding(for entry: ModelCatalogEntry, residency: EngineResidency?) -> Contract? {
        let key = Key(id: entry.id, repository: entry.repository, revision: entry.revision, residency: residency)
        guard let contract = actions[key], contract.matches(entry) else { return nil }
        return contract
    }

    func converter(for entry: ModelCatalogEntry, residency: EngineResidency? = nil) -> Action? {
        guard let contract = binding(for: entry, residency: residency) else { return nil }
        return { selected, source, destination in
            guard contract.matches(selected),
                  try contract.identity(for: selected) == contract.identity(for: entry) else {
                throw InferenceFailure.inputIntegrityChanged("Preparation source changed")
            }
            try await contract.action(selected, source, destination)
        }
    }

    func identity(for entry: ModelCatalogEntry, residency: EngineResidency) throws -> String {
        guard let contract = binding(for: entry, residency: residency) else {
            throw ModelLibraryError.unavailable("Model preparation engine is unavailable.",
                                                presentationCode: "model.failure.preparedValidationUnavailable")
        }
        return try contract.identity(for: entry)
    }
}

extension ModelLibrary {
    static func recipeIdentity(_ entry: ModelCatalogEntry) throws -> String {
        struct Recipe: Encodable {
            let id: String
            let repository: String
            let revision: String
            let files: [ModelFile]
            let preparation: ModelPreparation
            let workflowProfileID: String?
            let workflowIdentity: String?
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // Workflow disambiguation does not change an existing on-disk installation.
        // Only strip a namespace for the exact registered operation and file pins.
        var recipeChoice = entry.workflowIdentity
        if let model = entry.installationDeclaration, model.workflowNamespace != nil,
           let op = entry.workflowProfileID, let route = DeclaredModel.route(op),
           route.model == model, route.identity == recipeChoice {
            recipeChoice = route.kind.rawValue + ":" + model.executionRevision
        }
        var profile = entry.workflowProfileID
        if let op = profile, let route = DeclaredModel.route(op),
           route.model == entry.installationDeclaration,
           route.identity == entry.workflowIdentity ||
            (route.model.workflowNamespace != nil &&
             entry.workflowIdentity == route.kind.rawValue + ":" + route.model.executionRevision),
           let row = try FrozenModelCatalog.entries().first(where: { $0.id == entry.id }),
           row.workflowProfileID == nil, row.workflowIdentity == nil, row.files == entry.files,
           row.installationDeclaration == route.model {
            profile = nil
            recipeChoice = nil
        }
        let recipe = Recipe(id: entry.id, repository: entry.repository, revision: entry.revision,
                            files: entry.files, preparation: entry.preparation,
                            workflowProfileID: profile, workflowIdentity: recipeChoice)
        return DChecksum.sha256(try encoder.encode(recipe))
    }
}

extension ModelCatalogEntry {
    func matchesPinnedFiles(_ files: [ModelFile]) -> Bool {
        // The resource index and the acquisition catalog can use different
        // remote paths. The stage consumes only the pinned local files.
        guard files.count == self.files.count else { return false }
        let sorted = self.files.sorted { $0.path < $1.path }
        return zip(files, sorted).allSatisfy { a, b in
            a.path == b.path && a.size == b.size && a.sha256 == b.sha256 && a.digestAlgorithm == b.digestAlgorithm
                && a.sourceRepository == b.sourceRepository && a.sourceRevision == b.sourceRevision
        }
    }

    var pinnedOutputBytes: UInt64? { installationDeclaration?.preparedOutputBytes }
}
