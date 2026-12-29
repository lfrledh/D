import Foundation
import DInference

public extension WorkflowModelKind {
    init(engineTask task: EngineTask) {
        self = switch task {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music, .speech: .music
        case .pitch: .pitch
        }
    }
}

/// Only a build-validated resource supplies operations. A document can reference
/// one of these identifiers, never supply a new implementation or a schema.
struct DeclaredModel: Sendable {
    let model: EngineDeclaration
    let schema: EngineTaskSchema
    var task: EngineTask { schema.task }
    var id: String { "d.engine." + task.rawValue + "." + model.id }
    var identity: String { kind.rawValue + ":" + model.workflowRevision }
    var ordered: Bool { task == .text && schema.inputs["messages"] != nil }
    var kind: WorkflowModelKind { .init(engineTask: task) }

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
        return try JSONDecoder().decode(EngineCatalog.self, from: Data(contentsOf: url)).forCurrentBuild
    }
    // S2 uses the original form and operation for existing installations until
    // S3 replaces those projections. Never give one model two operations.
    static let supplied = (try? catalog.get().models) ?? []
    static func operationTitle(_ profile: String) -> String? {
        guard let entry = (try? FrozenModelCatalog.entries())?.first(where: { $0.workflowProfileID == profile }) else { return nil }
        return supplied.first { $0.id == entry.id }?.display.operationTitle
    }

    static let availability: [String: Bool] = {
        var result = Dictionary(supplied.flatMap { model in
            model.tasks.map { (DeclaredModel(model: model, schema: $0).identity, model.offered) }
        }, uniquingKeysWith: { $0 && $1 })
        // Never offer an unqualified revision when only namespaced choices exist.
        // Preserve an explicit original route if another model still owns it.
        for model in supplied where model.workflowNamespace != nil {
            for task in model.tasks {
                let key = WorkflowModelKind(engineTask: task.task).rawValue + ":" + model.executionRevision
                if result[key] == nil { result[key] = false }
            }
        }
        return result
    }()
    /// Preserve the acquisition recipe of a historical, installable row while
    /// enabling an exact signed declaration to supply its first execution route.
    private static let newEntries = Result<[EngineDeclaration], Error> {
        let existing = try FrozenModelCatalog.entries()
        return try catalog.get().models.filter { model in
            guard model.commandOnly != true else { return false }
            guard let row = existing.first(where: { $0.id == model.id }) else { return true }
            return row.workflowProfileID == nil && row.workflowIdentity == nil && row.imageProfile == nil &&
                row.installationDeclaration == model && model.offered
        }
    }
    static let routes: [DeclaredModel] = (try? newEntries.get().flatMap { model in
        model.tasks.map { DeclaredModel(model: model, schema: $0) }
    }) ?? []
    static func route(_ id: String) -> Self? { routes.first { $0.id == id } }

    var entry: ModelCatalogEntry {
        .init(id: model.id, title: model.display.name, repository: model.repository, revision: model.revision,
              files: model.installationFiles, workflowProfileID: id, workflowIdentity: identity,
              preparation: model.requiresAssembly ? .required : .none, modelSpec: model.display.precision,
              provenance: model.repository + "@" + model.revision, acquisitionDisclosure: model.acquisitionDisclosure,
              localPreparedOnly: model.assembly == .localComponentSet)
    }

    static func inventory() throws -> [ModelCatalogEntry] {
        var rows = try FrozenModelCatalog.entries()
        for model in try newEntries.get() {
            guard let first = model.tasks.first else { throw InferenceFailure.invalidRequest("Missing task") }
            let route = DeclaredModel(model: model, schema: first)
            if let index = rows.firstIndex(where: { $0.id == model.id }) {
                let old = rows[index]
                rows[index] = .init(id: old.id, title: old.title, repository: old.repository, revision: old.revision,
                    files: old.files, workflowProfileID: route.id, workflowIdentity: route.identity,
                    preparation: old.preparation, modelSpec: old.modelSpec, memoryGuidance: old.memoryGuidance,
                    provenance: old.provenance, acquisitionDisclosure: old.acquisitionDisclosure, localPreparedOnly: old.localPreparedOnly)
            } else { rows.append(route.entry) }
        }
        return rows
    }
}

extension EngineParameter {
    func field() throws -> WorkflowFieldDefinition {
        switch (type, self.default) {
        case (.seed, .number(let value)): return .init(id, helpKey, .text(multiline: false), .text(value.description))
        case (.text, .text(let value)):
            if let choices = oneOf {
                let names = choices.compactMap { if case .text(let option) = $0 { return option }; return nil }
                guard names.count == choices.count, names.contains(value) else { throw InferenceFailure.invalidRequest(id) }
                return .init(id, helpKey, .choice(names), .text(value))
            }
            return .init(id, helpKey, .text(multiline: true), .text(value))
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

extension DeclaredModel {
    static func preparationEntry(for request: InferenceRequest, in entries: [ModelCatalogEntry],
                                 supports: (ModelCatalogEntry) -> Bool) throws -> ModelCatalogEntry? {
        let requiredID: String?
        switch request.input {
        case .declared(let invocation):
            let declarations = try DeclaredModel.catalog.get()
            guard let model = declarations.models.first(where: { $0.id == invocation.modelID }),
                  model.executionRevision == request.model.revision, model.offered,
                  model.tasks.contains(where: { $0.task == invocation.task }),
                  model.residency.contains(invocation.residency) else {
                throw ModelLibraryError.integrity("Changed preparation identity.", presentationCode: "model.failure.knownResourceRevisionMismatch")
            }
            // Unconditional conversions take place on acquisition. Only a step for the
            // selected residency can require an extra copy decision at execution time.
            let steps = model.preparation.filter { $0.residency == invocation.residency }
            guard !steps.isEmpty else { return nil }
            guard steps.count == 1, let step = steps.first, step.engine == model.engine.id,
                  declarations.engines.contains(where: { $0.id == step.engine && $0.converters[step.converter] == step.version })
            else { throw ModelLibraryError.unavailable("No matching converter.", presentationCode: "model.failure.preparedValidationUnavailable") }
            requiredID = model.id
        case .audio where request.explicitLowMemoryMethod != nil:
            requiredID = nil
        default: return nil
        }
        guard let entry = entries.first(where: {
            (requiredID == nil || requiredID == $0.id) && $0.revision == request.model.revision && supports($0)
        }) else {
            if requiredID == nil { return nil }
            throw ModelLibraryError.unavailable("Missing installation recipe.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        return entry
    }
}


extension EngineDeclaration {
    var installationFiles: [ModelFile] {
        files.map {
            .init(path: $0.path, size: $0.size, sha256: $0.sha256,
                  digestAlgorithm: $0.digestAlgorithm == .gitBlobSHA1 ? .gitBlobSHA1 : .sha256,
                  sourceRepository: $0.repository, sourceRevision: $0.revision)
        }
    }
}

extension DeclaredModel {
    // Keep the set of reserved IDs independent from successful offer checks.
    // Dropping a declaration must never turn a signed installation into a
    // user-provided directory with the same identifier.
    private static let reserved = Set(supplied.map(\.id)).union(
        (try? FrozenModelCatalog.entries().map(\.id)) ?? [])
    private static let active = authorizedIDs(in: supplied, rows: ModelCatalog.publicInventory)
    static func authorizedIDs(in declarations: [EngineDeclaration], rows: [ModelCatalogEntry]) -> Set<String> {
        Set(rows.compactMap { entry in
            guard let spec = entry.availableDeclaration, declarations.contains(spec) else { return nil }
            return entry.id
        })
    }
    static func permitsInstallation(_ id: String) -> Bool {
        reserved.contains(id) ? active.contains(id) : !RetiredEditorIdentities.catalog.contains(id)
    }
}

extension ModelCatalogEntry {
    /// Local inventory is sufficient for inspection. Selecting or downloading
    /// also requires the exact signed origin, operation and execution identity.
    var availableDeclaration: EngineDeclaration? {
        guard let model = installationDeclaration, model.offered,
              let canonical = ModelCatalog.publicInventory.first(where: { $0.id == id }),
              canonical.installationDeclaration == model,
              canonical.files == files, canonical.imageProfile == imageProfile,
              let operation = workflowProfileID, canonical.workflowProfileID == operation,
              let identity = workflowIdentity, canonical.workflowIdentity == identity,
              model.tasks.contains(where: { DeclaredModel(model: model, schema: $0).identity == identity })
        else { return nil }
        return model
    }

    func selectionIdentity(_ kind: WorkflowModelKind, _ revision: String) -> String {
        if let spec = installationDeclaration, spec.executionRevision == revision,
           spec.workflowNamespace != nil {
            return kind.rawValue + ":" + spec.workflowRevision
        }
        return kind.rawValue + ":" + revision
    }

    func matchesExecution(_ kind: WorkflowModelKind, _ revision: String?, _ identity: String) -> Bool {
        guard let revision, selectionIdentity(kind, revision) == identity else { return false }
        if let op = workflowProfileID, let route = DeclaredModel.route(op) {
            return route.identity == identity && route.model == availableDeclaration && route.model.executionRevision == revision
        }
        return true
    }

    /// A source revision and an executable file digest can be different.
    /// No inference from a filename, an arbitrary revision or a model label.
    var directArtifactRevision: String? {
        guard preparation == .none, let model = availableDeclaration,
              model.executionArtifact != nil else { return nil }
        return model.executionRevision
    }
}
