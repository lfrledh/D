import DInference
import DMLXBackend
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
    let primaryImage: MLXImageBackend
    let primaryText: MLXTextBackend
    let adapters: [WorkflowModelAdapter]
    let backends: [any InferenceBackend]
    let cleanup: @Sendable () async throws -> Void

    static func assemble(artifactDirectory: URL, stages: BackendStageMonitor) throws -> Self {
        let backend = try MLXImageBackend(configuration: .init(artifactDirectory: artifactDirectory, profile: .scalableKlein4B),
                                         observer: { await stages.record($0) })
        let textBackend = try MLXTextBackend(configuration: .init(maximumPromptTokens: 32768, maximumOutputTokens: 8192), observer: { await stages.record($0) })
        let vlmBackend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: artifactDirectory,
            maximumPromptTokens: 262144, maximumOutputTokens: 262144), observer: { await stages.record($0) })
        let devBackend = FluxDevRegistration.offered ? try MLXFluxDevBackend(configuration: .init(artifactDirectory: artifactDirectory, profile: .flux2Dev)) : nil
        var modelAdapters: [WorkflowModelAdapter] = []
        let profiles = try TextModelProfiles.registeredVLM()
        for registration in vlmBackend.declarations where registration.offered {
            guard let profile = profiles.first(where: {
                $0.revision == registration.revision && $0.repository == registration.repository
            }), WorkbenchModelAvailability.offers(descriptorID: profile.id) else { continue }
            modelAdapters.append(.init(kind: .text, modelRevision: registration.revision, operationID: profile.operationID,
                title: registration.display.name, backendID: vlmBackend.descriptor.id, textCapability: vlmBackend.executionCapability,
                validateModel: { directory in
                    let reference = try await TextModelProfiles.verifyVLM(at: directory, profileID: profile.id)
                    try await vlmBackend.checkInstallation(reference, against: registration)
                    return reference
                }))
        }
        for registration in backend.declarations where registration.offered && registration.id != ModelCatalog.flux2ID {
            modelAdapters.append(.init(kind: .image, modelRevision: registration.revision,
                operationID: "d.image.generate", title: registration.display.name, backendID: backend.descriptor.id,
                imageRecipe: .klein(capability: backend.executionCapability),
                validateModel: { try await backend.validateModel(at: $0, revision: registration.revision) }))
        }
        var primary: [any InferenceBackend] = [backend, textBackend, vlmBackend]
        if let devBackend {
            primary.append(devBackend)
            for registration in devBackend.declarations where registration.offered {
                modelAdapters.append(.init(kind: .image, modelRevision: registration.revision,
                    operationID: WorkflowModelRoutes.fluxDev, title: registration.display.name, backendID: devBackend.descriptor.id,
                    imageRecipe: .fluxDev(capability: devBackend.executionCapability),
                    validateModel: { try await devBackend.validateModel(at: $0) }))
            }
        }
        return Self(primaryImage: backend, primaryText: textBackend, adapters: modelAdapters, backends: primary) {
            var firstError: (any Error)?
            do { try await backend.cleanupUnpublishedArtifacts() } catch { firstError = error }
            do { try await devBackend?.cleanupUnpublishedArtifacts() } catch { firstError = firstError ?? error }
            if let firstError { throw firstError }
        }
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
