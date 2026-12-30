import Foundation

/// One metadata registration per signed implementation. No dynamic import name,
/// shell command or executable path is accepted in model data.
public struct EngineRegistration: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case native, subprocess }
    public let id: String
    public let version: Int
    public let implementationVersion: String?
    public let developmentOnly: Bool?
    public let signedTrialProcess: Bool?
    fileprivate var permitsTrial: Bool {
        developmentOnly == true && (mode == .native ||
            (mode == .subprocess && signedTrialProcess == true && converters.isEmpty))
    }
    public let mode: Mode
    public let tasks: [EngineTask]
    public let converters: [String: Int]
    public let requiresTensorLayout: Bool?
}

public struct EngineCatalog: Codable, Sendable, Equatable {
    public let engines: [EngineRegistration]
    public let models: [EngineDeclaration]

    public init(engines: [EngineRegistration], models: [EngineDeclaration], languageKeys: Set<String>) throws {
        self.engines = engines
        self.models = models
        try validate(languageKeys: languageKeys)
    }

    private init(engines: [EngineRegistration], models: [EngineDeclaration]) {
        self.engines = engines
        self.models = models
    }

    /// Filter the immutable app catalog before deriving operations, lookups or
    /// installation choices. The full input is still audited at build time.
    public func projection(includingDevelopment: Bool) -> Self {
        guard !includingDevelopment else { return self }
        let excluded = Set(engines.filter { $0.developmentOnly == true }.map(\.id))
        return .init(engines: engines.filter { !excluded.contains($0.id) },
                     models: models.filter { !excluded.contains($0.engine.id) })
    }

    #if DEBUG || D_EXTENSION_QA
    // Keep unaccepted siblings invisible even if a different model from the
    // same adapter is being exercised. Do not change the signed source data.
    var forExtensionTrial: Self {
        let allowed = Set(engines.filter { $0.permitsTrial || ($0.mode == .native && $0.developmentOnly != true) }.map(\.id))
        let trials = models.filter { $0.extensionTrial == true && !$0.offered && $0.commandOnly != true
            && allowed.contains($0.engine.id) && $0.preparation.isEmpty }
        let selected = Set(trials.map(\.engine.id))
        let release = projection(includingDevelopment: false)
        let present = Set(release.models.map(\.id))
        let chosen = Set(trials.map(\.id))
        let existing = release.models.map { chosen.contains($0.id) ? $0.enablingTrial() : $0 }
        let additional = trials.filter { !present.contains($0.id) }.map { $0.enablingTrial() }
        return .init(engines: engines.filter { $0.developmentOnly != true || selected.contains($0.id) },
                     models: existing + additional)
    }
    #endif

    public var forCurrentBuild: Self {
        #if D_EXTENSION_QA && !DEBUG
        forExtensionTrial
        #elseif DEBUG
        self
        #else
        projection(includingDevelopment: false)
        #endif
    }

    public func validate(languageKeys: Set<String>) throws {
        var implementations = [String: EngineRegistration]()
        for engine in engines {
            try requireModel(EngineDeclaration.identifier(engine.id) && engine.version > 0
                && engine.implementationVersion?.isEmpty != true && implementations[engine.id] == nil
                && (!engine.tasks.isEmpty || !engine.converters.isEmpty)
                && Set(engine.tasks).count == engine.tasks.count
                && engine.converters.allSatisfy { EngineDeclaration.identifier($0.key) && $0.value > 0 }, "engine")
            if let selected = engine.signedTrialProcess {
                try requireModel(selected && engine.mode == .subprocess && engine.permitsTrial &&
                    models.contains { $0.engine.id == engine.id && $0.extensionTrial == true },
                    "invalid signed trial process")
            }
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
            try requireModel((implementations[spec.engine.id]?.requiresTensorLayout == true) == (spec.tensorLayout != nil),
                             "missing or unexpected tensor layout")
            let internalEngine = implementations[spec.engine.id]?.developmentOnly == true
            try requireModel(!internalEngine || !spec.offered, "development-only engine cannot be offered")
            if let trial = spec.extensionTrial {
                let shared = !internalEngine && implementations[spec.engine.id]?.mode == .native &&
                    models.contains { $0.engine.id == spec.engine.id && $0.id != spec.id && $0.offered }
                try requireModel(trial && !spec.offered && spec.commandOnly != true && spec.preparation.isEmpty &&
                    (shared || implementations[spec.engine.id]?.permitsTrial == true), "ineligible engine trial")
            }
            try requireModel(internalEngine || !spec.preparation.contains {
                implementations[$0.engine]?.developmentOnly == true
            }, "shipping model depends on a development converter")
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
