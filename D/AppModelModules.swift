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

struct ModuleInstallation: Sendable {
    let backend: any InferenceBackend
    let adapters: [WorkflowModelAdapter]
    let cleanup: @Sendable () async throws -> Void
}

struct AppModelModules: Sendable {
    static let factories: [any SignedImageModule.Type] = []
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
        let devBackend = try MLXFluxDevBackend(configuration: .init(artifactDirectory: artifactDirectory, profile: .flux2Dev))
        var modelAdapters: [WorkflowModelAdapter] = []
        for profile in try TextModelProfiles.registeredVLM()
            where WorkbenchModelAvailability.offers(descriptorID: profile.id) {
            let operation = profile.operationID
            modelAdapters.append(.init(kind: .text, modelRevision: profile.revision, operationID: operation,
                title: profile.displayTitle, backendID: vlmBackend.descriptor.id, textCapability: vlmBackend.executionCapability,
                validateModel: { directory in
                    let reference = try await TextModelProfiles.verifyVLM(at: directory, profileID: profile.id)
                    _ = try MLXQwenVLMBackend.validateModel(at: directory, revision: reference.revision)
                    return reference
                }))
        }
        for registration in KleinRegistration.all where registration.offered && registration.id != ModelCatalog.flux2ID {
            modelAdapters.append(.init(kind: .image, modelRevision: registration.revision,
                operationID: "d.image.generate", title: registration.title, backendID: backend.descriptor.id,
                imageRecipe: .klein(capability: backend.executionCapability),
                validateModel: { try await backend.validateModel(at: $0, revision: registration.revision) }))
        }
        modelAdapters.append(.init(kind: .image, modelRevision: MLXFluxDevBackend.revision,
            operationID: WorkflowModelRoutes.fluxDev, title: "FLUX.2-dev · BF16", backendID: devBackend.descriptor.id,
            imageRecipe: .fluxDev(capability: devBackend.executionCapability),
            validateModel: { try await devBackend.validateModel(at: $0) }))

        let primary: [any InferenceBackend] = [backend, textBackend, vlmBackend, devBackend]
        return Self(primaryImage: backend, primaryText: textBackend, adapters: modelAdapters, backends: primary) {
            var firstError: (any Error)?
            do { try await backend.cleanupUnpublishedArtifacts() } catch { firstError = error }
            do { try await devBackend.cleanupUnpublishedArtifacts() } catch { firstError = firstError ?? error }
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
                valid += try install(groups[key] ?? [], from: factories.filter { $0.backendID == key },
                                     reserved: reserved, artifactDirectory: artifactDirectory)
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
                  let specs = groups[key], specs.allSatisfy({ $0.version == factory.version && factory.accepts($0) }) else { throw invalid }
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
