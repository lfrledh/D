import Foundation

/// One metadata registration per signed implementation. No dynamic import name,
/// shell command or executable path is accepted in model data.
public struct EngineRegistration: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case native, subprocess }
    public let id: String
    public let version: Int
    public let implementationVersion: String?
    public let mode: Mode
    public let tasks: [EngineTask]
    public let converters: [String: Int]
}

public struct EngineCatalog: Codable, Sendable, Equatable {
    public let engines: [EngineRegistration]
    public let models: [EngineDeclaration]

    public init(engines: [EngineRegistration], models: [EngineDeclaration], languageKeys: Set<String>) throws {
        self.engines = engines
        self.models = models
        try validate(languageKeys: languageKeys)
    }

    public func validate(languageKeys: Set<String>) throws {
        var implementations = [String: EngineRegistration]()
        for engine in engines {
            try requireModel(EngineDeclaration.identifier(engine.id) && engine.version > 0
                && engine.implementationVersion?.isEmpty != true && implementations[engine.id] == nil
                && (!engine.tasks.isEmpty || !engine.converters.isEmpty)
                && Set(engine.tasks).count == engine.tasks.count
                && engine.converters.allSatisfy { EngineDeclaration.identifier($0.key) && $0.value > 0 }, "engine")
            implementations[engine.id] = engine
        }
        let versions = implementations.mapValues(\.version)
        let modelIDs = Set(models.map(\.id))
        var seen = Set<String>()
        var descriptors = Set<String>()
        var choices = Set<String>()
        for spec in models {
            for item in spec.display.specifications ?? [] {
                try requireModel(descriptors.insert(item.descriptorID).inserted
                    && (!modelIDs.contains(item.descriptorID) || (item.descriptorID == spec.id && item.archive == nil)),
                    "conflicting specification")
            }
            try spec.validate(engines: versions, keys: languageKeys)
            try requireModel(seen.insert(spec.id).inserted
                && Set(spec.tasks.map(\.task)).isSubset(of: implementations[spec.engine.id]?.tasks ?? []),
                "model registration")
            for task in spec.tasks {
                let group = task.task == .speech ? EngineTask.music : task.task
                try requireModel(choices.insert(group.rawValue + ":" + spec.workflowRevision).inserted,
                                 "ambiguous workflow identity")
            }
            for step in spec.preparation {
                try requireModel(implementations[step.engine]?.converters[step.converter] == step.version,
                                 "converter version")
            }
        }
    }
}
