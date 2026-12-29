import DInference
import DMLXBackend
import DCompiledEngines
import UI
import DWorkbench
import Foundation

/// Only factories compiled and signed with the application are eligible. No
/// type names, file paths, dynamic loading or code from a project/installation.
protocol SignedImageModule: Sendable {
    static var backendID: String { get }
    static var version: String { get }
    static func accepts(_ spec: CompiledImageRegistration) -> Bool
    static func install(registrations: [CompiledImageRegistration], artifactDirectory: URL) throws -> ModuleInstallation
}

/// Registration is part of the application signature. Factories only create
/// idle objects. Acquire model resources in the scheduled run, never at install.
protocol SignedTextModule: Sendable {
    static var backendID: String { get }
    static var version: String { get }
    static func accepts(_ spec: CompiledTextRegistration) -> Bool
    static func install(registrations: [CompiledTextRegistration], artifactDirectory: URL) throws -> ModuleInstallation
}

struct ModuleInstallation: Sendable {
    let backend: any InferenceBackend
    let adapters: [WorkflowModelAdapter]
    let cleanup: @Sendable () async throws -> Void
}

struct AppModelModules: Sendable {
    static let factories: [any SignedImageModule.Type] = []
    static let textFactories: [any SignedTextModule.Type] = []

    static func availableText(_ registrations: [CompiledTextRegistration],
                              from factories: [any SignedTextModule.Type],
                              reserved: Set<String>, artifactDirectory: URL,
                              rejected: (String, any Error) -> Void) throws -> [ModuleInstallation] {
        let invalid = InferenceFailure.invalidRequest("Inconsistent compiled text registration.")
        let groups = Dictionary(grouping: registrations.filter(\.offered), by: \.backendID)
        let ids = Dictionary(grouping: registrations, by: \.id)
        let revisions = Dictionary(grouping: registrations, by: \.revision)
        var result: [ModuleInstallation] = []
        for key in groups.keys.sorted() {
            try Task.checkCancellation()
            do {
                let providers = factories.filter { $0.backendID == key }
                guard providers.count == 1, let factory = providers.first, !reserved.contains(key),
                      let specs = groups[key] else { throw invalid }
                let eligible = specs.filter { spec in
                    ids[spec.id]?.count == 1 && revisions[spec.revision]?.count == 1 &&
                        spec.version == factory.version && factory.accepts(spec)
                }
                if eligible.count != specs.count { rejected(key, invalid) }
                guard !eligible.isEmpty else { continue }
                let module = try factory.install(registrations: eligible, artifactDirectory: artifactDirectory)
                let descriptor = module.backend.descriptor
                guard descriptor.id == key, descriptor.version == factory.version,
                      descriptor.capabilities == [.textGeneration],
                      module.adapters.count == eligible.count,
                      Set(module.adapters.map(\.modelRevision)) == Set(eligible.map(\.revision)),
                      eligible.allSatisfy({ spec in module.adapters.contains { adapter in
                          adapter.kind == .text && adapter.backendID == key &&
                              adapter.operationID == spec.operation && adapter.modelRevision == spec.revision &&
                              adapter.imageRecipe == nil && adapter.textCapability == spec.capability
                      } }) else { throw invalid }
                result.append(module)
            } catch is CancellationError { throw CancellationError() }
            catch { rejected(key, error) }
        }
        return result
    }
    typealias Validation = @Sendable (URL) async throws -> ModelReference
    struct Endpoint<Capability: Sendable>: Sendable {
        let id: String
        let capability: Capability
        let validate: Validation
    }
    private(set) var image: Endpoint<ImageExecutionCapability>?
    private(set) var text: Endpoint<TextExecutionCapability>?
    private(set) var video: Endpoint<VideoExecutionCapability>?
    private(set) var audio: Endpoint<AudioExecutionCapability>?
    private(set) var music: Endpoint<AudioExecutionCapability>?
    private(set) var pitchID: String?
    private(set) var adapters: [WorkflowModelAdapter] = []
    private(set) var videoAdapters: [WorkflowVideoAdapter] = []
    private(set) var backends: [any InferenceBackend] = []
    private(set) var mediaBindings: [String: WorkbenchSession.MediaBinding] = [:]
    private var previewByRevision: [String: EngineTextPreview] = [:]

    var textPreview: EngineTextPreview? {
        guard !previewByRevision.isEmpty else { return nil }
        return { [previewByRevision] reference, request in
            guard let revision = reference.revision, let preview = previewByRevision[revision] else {
                throw InferenceFailure.inputIntegrityChanged("Missing text preview binding")
            }
            return try await preview(reference, request)
        }
    }

    private var cleanups: [@Sendable () async throws -> Void] = []

    func cleanup() async throws {
        var failure: (any Error)?
        for cleanup in cleanups {
            do { try await cleanup() } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    static func assemble(artifactDirectory: URL, stages: BackendStageMonitor,
                         packages: [String: EngineResources], budget: UInt64) throws -> Self {
        let catalog = try ModelCatalog.entries()
        var local: URL?
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if AudioWorkbenchIsolation.isEnabled(environment: environment),
           let path = environment["D_AUDIO_BACKEND_CONFIGURATION"] {
            local = URL(fileURLWithPath: path)
        }
        #endif
        var result = Self()
        for entry in try CompiledEngines.entries(rejected: { NSLog("D rejected engine registration %@", $0) }) {
            try Task.checkCancellation()
            let factory = entry.implementation
            do {
                let resources = factory.package.flatMap { packages[$0.directory] }
                if let resources, resources.package != factory.package {
                    throw InferenceFailure.inputIntegrityChanged("Engine package layout changed")
                }
                let launch = EngineLaunch(models: entry.models, artifacts: artifactDirectory, budget: budget,
                    resources: resources, localConfiguration: local, observer: { await stages.record($0) })
                let installations = try factory.install(launch)
                var next = result
                for installation in installations {
                    try next.publish(installation, entry: entry, catalog: catalog)
                }
                result = next
            } catch is CancellationError { throw CancellationError() }
            catch {
                NSLog("D engine %@ unavailable (code %d)", entry.registration.id, (error as NSError).code)
            }
        }
        return result
    }

    private mutating func publish(_ installation: EngineInstallation, entry: CompiledEngines.Entry,
                                  catalog: [ModelCatalogEntry]) throws {
        let backend = installation.backend, id = backend.descriptor.id
        let invalid = InferenceFailure.inputIntegrityChanged("Engine registration or operation changed")
        guard !backends.contains(where: { $0.descriptor.id == id }), !installation.models.isEmpty,
              installation.models.allSatisfy({ entry.models.contains($0) }) else { throw invalid }
        let models = installation.models
        for spec in models {
            guard let schema = spec.tasks.first, let row = catalog.first(where: { $0.id == spec.id }),
                  row.revision == spec.revision, row.repository == spec.repository else { throw invalid }
            let validate: Validation = { url in
                let value = try await installation.validate(.init(directory: url, revision: spec.executionRevision), spec)
                guard value.revision == spec.executionRevision else { throw invalid }
                return value
            }
            // Unlisted installations may still require their historic read-only
            // validator. This never grants a selectable operation or a run.
            if !spec.offered, case .audio(let capability) = installation.capability, row.workflowProfileID == nil {
                guard audio == nil else { throw invalid }
                audio = .init(id: id, capability: capability, validate: validate)
                continue
            }
            guard spec.offered, WorkbenchModelAvailability.offers(catalogID: row.id) else { continue }
            guard let operation = row.workflowProfileID,
                  backend.descriptor.capabilities.contains(schema.task.capability) else { throw invalid }
            switch installation.capability {
            case .image(let capability, let reference):
                if row.imageProfile != nil {
                    guard image == nil else { throw invalid }
                    image = .init(id: id, capability: capability, validate: validate)
                } else {
                    let recipe = try WorkflowImageRecipe.configured(capability: capability, reference: reference, schema: schema)
                    adapters.append(.init(kind: .image, modelRevision: spec.executionRevision, operationID: operation,
                        title: spec.display.name, backendID: id, imageRecipe: recipe, validateModel: validate))
                }
            case .text(let capability):
                if schema.inputs["messages"] != nil {
                    guard let profile = try TextModelProfiles.registeredVLM().first(where: {
                        $0.repository == spec.repository && $0.revision == spec.revision && $0.operationID == operation
                    }), WorkbenchModelAvailability.offers(descriptorID: profile.id) else { continue }
                    adapters.append(.init(kind: .text, modelRevision: spec.executionRevision, operationID: operation,
                        title: spec.display.name, backendID: id, textCapability: capability, validateModel: { url in
                            let reference = try await TextModelProfiles.verifyVLM(at: url, profileID: profile.id)
                            guard reference.revision == spec.executionRevision else { throw invalid }
                            return try await installation.validate(reference, spec)
                        }))
                } else if text == nil {
                    text = .init(id: id, capability: capability, validate: { url in
                        let reference = try await TextModelProfiles.verify(at: url)
                        guard let candidate = models.first(where: { $0.executionRevision == reference.revision && $0.offered }),
                              WorkbenchModelAvailability.offers(configurationIdentity: "text:" + candidate.executionRevision) else {
                            throw DIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
                        }
                        return try await installation.validate(reference, candidate)
                    })
                }
            case .audio(let capability):
                guard music == nil else { throw invalid }
                music = .init(id: id, capability: capability, validate: validate)
            case .video(let capability):
                guard video == nil else { throw invalid }
                video = .init(id: id, capability: capability, validate: validate)
            case .task:
                if schema.task == .video {
                    guard let namespace = spec.executionNamespace, let profile = ExternalVideoExecutionProfile(rawValue: namespace),
                          profile.backendID == id, profile.modelIdentity == spec.executionRevision else { throw invalid }
                    videoAdapters.append(.init(profile: profile, validateModel: validate))
                } else {
                    if schema.task == .pitch { pitchID = id }
                    adapters.append(.init(kind: .init(engineTask: schema.task), modelRevision: spec.executionRevision,
                        operationID: operation, title: spec.display.name, backendID: id, validateModel: validate))
                }
            }
            if schema.task == .video || schema.task == .music {
                guard mediaBindings[spec.id] == nil else { throw invalid }
                mediaBindings[spec.id] = .init(backendID: id, project: installation.mediaInvocation)
            }
            if schema.task == .text, let preview = entry.implementation.textPreview {
                guard previewByRevision.updateValue(preview, forKey: spec.executionRevision) == nil else { throw invalid }
            }
        }
        backends.append(backend)
        cleanups.append(installation.cleanup)
    }

    // Optional implementations fail closed per engine. Opening a project and
    // exporting existing results must not depend on every engine being present.
    static func available(_ registrations: [CompiledImageRegistration], from factories: [any SignedImageModule.Type],
                          reserved: Set<String>, artifactDirectory: URL,
                          rejected: (String, any Error) -> Void) throws -> [ModuleInstallation] {
        let groups = Dictionary(grouping: registrations.filter(\.offered), by: \.backendID)
        var valid: [ModuleInstallation] = []
        for key in groups.keys.sorted() {
            try Task.checkCancellation()
            do {
                let providers = factories.filter { $0.backendID == key }
                let invalid = InferenceFailure.invalidRequest("Inconsistent compiled model registration.")
                guard providers.count == 1, let provider = providers.first, !reserved.contains(key),
                      let specs = groups[key] else { throw invalid }
                // Admission is per revision. Initialization and runtime ownership
                // remain per backend, including shared dependency failures.
                let revisions = Dictionary(grouping: specs, by: \.revision)
                let ids = Dictionary(grouping: specs, by: \.id)
                let accepted = specs.filter {
                    revisions[$0.revision]?.count == 1 && ids[$0.id]?.count == 1 &&
                        $0.version == provider.version && provider.accepts($0)
                }
                if accepted.count != specs.count { rejected(key, invalid) }
                guard !accepted.isEmpty else { continue }
                valid += try install(accepted, from: providers, reserved: reserved, artifactDirectory: artifactDirectory)
            } catch is CancellationError { throw CancellationError() }
            catch { rejected(key, error) }
        }
        return valid
    }

    static func install(_ registrations: [CompiledImageRegistration],
                        from factories: [any SignedImageModule.Type], reserved: Set<String>,
                        artifactDirectory: URL) throws -> [ModuleInstallation] {
        let groups = Dictionary(grouping: registrations.filter(\.offered), by: \.backendID)
        let invalid = InferenceFailure.invalidRequest("Inconsistent compiled model registration.")
        guard Set(factories.map { $0.backendID }).count == factories.count,
              Set(groups.keys).isDisjoint(with: reserved) else { throw invalid }
        return try groups.keys.sorted().map { key in
            guard let factory = factories.first(where: { $0.backendID == key }),
                  let specs = groups[key], Set(specs.map(\.revision)).count == specs.count,
                  Set(specs.map(\.id)).count == specs.count, specs.allSatisfy({ $0.version == factory.version && factory.accepts($0) }) else { throw invalid }
            let module = try factory.install(registrations: specs, artifactDirectory: artifactDirectory)
            let descriptor = module.backend.descriptor
            guard descriptor.id == key, descriptor.version == factory.version,
                  descriptor.capabilities.contains(.imageGeneration),
                  module.adapters.count == specs.count,
                  Set(module.adapters.map(\.modelRevision)) == Set(specs.map(\.revision)),
                  module.adapters.allSatisfy({ adapter in
                      adapter.kind == .image && adapter.backendID == key && adapter.imageRecipe != nil &&
                          specs.contains { $0.revision == adapter.modelRevision && $0.operation == adapter.operationID }
                  }) else { throw invalid }
            return module
        }
    }
}

extension BundledAudioEngine {
    func resources(at accessRoot: URL) -> EngineResources {
        .init(package: family, pythonExecutable: pythonExecutable, providerScript: providerScript, vendorDirectory: vendorDirectory,
              modelManifest: modelManifest, accessRoot: accessRoot, preparationScript: preparationScript,
              tool: { bundledTool($0) }, confirmUnchanged: { try confirmUnchanged() })
    }
}
