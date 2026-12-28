import DInference
import DMLXBackend

public enum CompiledEngines {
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
