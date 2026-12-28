import DInference
import DMLXBackend

public enum CompiledEngines {
    /// A CLI mode has one explicit binding. Adding an editor model cannot
    /// silently redirect an existing invocation or supply executable paths.
    package static func command(for task: EngineTask) throws -> EngineCommand {
        try command(for: task, catalog: SignedEngineIndex.catalog.get(), factories: implementations)
    }

    static func command(for task: EngineTask, catalog: EngineCatalog,
                        factories: [any EngineFactory.Type]) throws -> EngineCommand {
        let relevant = Set(catalog.engines.filter { $0.tasks.contains(task) }.map(\.id))
        let installed = try entries(for: catalog, factories: factories) { id in
            if relevant.contains(id) { throw InferenceFailure.unknownBackend(id) }
        }
        let options = installed.compactMap { entry -> EngineCommand? in
            guard entry.registration.tasks.contains(task),
                  let provider = entry.implementation as? any EngineCommandProvider.Type else { return nil }
            return provider.command
        }
        guard options.count == 1, let only = options.first else {
            throw InferenceFailure.invalidRequest("No unique command binding for " + task.rawValue)
        }
        return only
    }

    public struct Entry: Sendable {
        public let registration: EngineRegistration
        public let implementation: any EngineFactory.Type
        public let models: [EngineDeclaration]
    }

    /// Build checks and tests reject a partial index. At launch the app
    /// can report a rejected implementation without losing unrelated work.
    public static func entries(rejected: (String) throws -> Void = { throw InferenceFailure.unknownBackend($0) }) throws -> [Entry] {
        try entries(for: SignedEngineIndex.catalog.get(), factories: implementations, rejected: rejected)
    }

    static func entries(for catalog: EngineCatalog, factories: [any EngineFactory.Type],
                        rejected: (String) throws -> Void = { throw InferenceFailure.unknownBackend($0) }) throws -> [Entry] {
        let available = Dictionary(grouping: factories, by: { $0.engineID })
        let registrars = Dictionary(grouping: catalog.engines, by: \.id)
        let layouts = Dictionary(grouping: factories.compactMap { $0.package?.directory }, by: { $0 })
        var result: [Entry] = []
        for registration in catalog.engines {
            guard registrars[registration.id]?.count == 1, let group = available[registration.id],
                  group.count == 1, let implementation = group.first,
                  (implementation.package != nil) == (registration.mode == .subprocess),
                  implementation.package.map({ layouts[$0.directory]?.count == 1 }) ?? true else {
                try rejected(registration.id)
                continue
            }
            result.append(Entry(registration: registration, implementation: implementation,
                                models: catalog.models.filter { $0.engine.id == registration.id }))
        }
        for id in available.keys.sorted() where registrars[id] == nil { try rejected(id) }
        return result
    }
}
