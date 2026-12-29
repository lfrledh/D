import DInference
@testable import DCompiledEngines
import DMLXBackend
import Foundation
import Testing

struct CompiledRegistrationTests {
    @Test func commandUsesOnlyRegisteredDeveloperProviders() throws {
        let entries = try CompiledEngines.entries()
        let catalog = try SignedEngineIndex.catalog.get()
        for task in EngineTask.allCases {
            #expect(throws: InferenceFailure.self) { try CompiledEngines.command(for: task, modelID: "missing") }
            for spec in catalog.models {
                guard spec.allowsCommand, spec.tasks.contains(where: { $0.task == task }),
                      let selected = entries.first(where: { $0.registration.id == spec.engine.id }),
                      selected.implementation is any EngineCommandProvider.Type else {
                    #expect(throws: InferenceFailure.self) { try CompiledEngines.command(for: task, modelID: spec.id) }
                    continue
                }
                let command = try CompiledEngines.command(for: task, modelID: spec.id)
                for removed in entries {
                    let remaining = entries.filter { $0.registration != removed.registration }.map(\.implementation)
                    if removed.registration == selected.registration {
                        #expect(throws: InferenceFailure.self) {
                            try CompiledEngines.command(for: task, modelID: spec.id, catalog: catalog, factories: remaining)
                        }
                    } else {
                        _ = try CompiledEngines.command(for: task, modelID: spec.id, catalog: catalog, factories: remaining)
                    }
                }
                switch (task, command) {
                case (.text, .text), (.image, .image), (.music, .audio), (.video, .video): break
                default: Issue.record("Unexpected command binding: \(task)")
                }
            }
        }
    }

    @Test func standaloneScopeRejectsRelocationAndInstallationSubstitution() async throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let folder = URL(fileURLWithPath: "/isolated-a", isDirectory: true)
        let spec = try #require(catalog.models.first { m in
            m.offered && m.tasks.contains { $0.task == .text } &&
                (try? CompiledEngines.command(for: .text, modelID: m.id)) != nil
        })
        guard case .text(let factory) = try CompiledEngines.command(for: .text, modelID: spec.id) else {
            Issue.record("Missing text command")
            return
        }
        let backend = try factory(.init(), { _ in })
        let scoped = try backend.scoped(to: folder, declaration: spec)
        let call = try spec.invocation(for: .text, inputs: ["prompt": [.text("test")]], parameters: [:],
                                       outputDirectory: FileManager.default.temporaryDirectory)
        for model in [ModelReference(directory: folder, revision: spec.executionRevision, installationID: UUID()),
                      ModelReference(directory: folder.appendingPathComponent("other"), revision: spec.executionRevision)] {
            let request = try InferenceRequest.freeze(model: model, input: .declared(call))
            await #expect(throws: InferenceFailure.inputIntegrityChanged("Command scope changed")) {
                try await scoped.estimate(request)
            }
        }
    }

    @Test func signedIndexHasOneImplementationPerEntry() throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let entries = try CompiledEngines.entries()
        #expect(!entries.isEmpty)
        #expect(entries.map(\.registration) == catalog.engines)
        #expect(Set(entries.flatMap(\.models).map(\.id)) == Set(catalog.models.map(\.id)))
        let deployments = entries.compactMap { $0.implementation.package?.directory }
        #expect(Set(deployments).count == deployments.count)
        let implementations = entries.map(\.implementation)
        let first = try #require(implementations.first)
        #expect(throws: InferenceFailure.self) {
            try CompiledEngines.entries(for: catalog, factories: [first] + implementations)
        }
        #expect(throws: InferenceFailure.self) {
            try CompiledEngines.entries(for: catalog, factories: Array(implementations.dropFirst()))
        }
    }

    @Test func missingOrDuplicateFactoriesAreIsolatedWhenOpeningAProject() throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let entries = try CompiledEngines.entries()
        let implementations = entries.map(\.implementation)
        for id in ["missing"] + catalog.models.filter({ !$0.allowsCommand }).map(\.id) {
            #expect(throws: InferenceFailure.self) { try CompiledEngines.commandEntry(modelID: id) }
        }
        for missing in implementations {
            for supplied in [implementations.filter({ $0.engineID != missing.engineID }), implementations + [missing]] {
                var failures = [String]()
                let rest = try CompiledEngines.entries(for: catalog, factories: supplied) { failures.append($0) }
                #expect(failures == [missing.engineID])
                #expect(rest.map(\.registration) == catalog.engines.filter { $0.id != missing.engineID })
                for spec in catalog.models where spec.allowsCommand {
                    if spec.engine.id == missing.engineID {
                        #expect(throws: InferenceFailure.self) {
                            try CompiledEngines.commandEntry(modelID: spec.id, catalog: catalog, factories: supplied)
                        }
                        continue
                    }
                    let (bound, entry) = try CompiledEngines.commandEntry(
                        modelID: spec.id, catalog: catalog, factories: supplied)
                    let original = try #require(entries.first { $0.registration.id == spec.engine.id })
                    #expect(bound == spec)
                    #expect(entry.registration == original.registration)
                    #expect(ObjectIdentifier(entry.implementation) == ObjectIdentifier(original.implementation))
                }
            }
        }
    }

    @Test func allRegisteredKeysAreRequiredByTheSignedCatalog() throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let keys = SignedEngineIndex.registrationKeys(for: catalog.models)
        try catalog.validate(languageKeys: keys)
        // Prove the backend projection includes every device, disclosure and
        // evidence key, without weakening validation of an incomplete bundle.
        for model in catalog.models {
            let local = SignedEngineIndex.registrationKeys(for: [model])
            let versions = [model.engine.id: model.engine.minVersion]
            try model.validate(engines: versions, keys: local)
            for key in local {
                #expect(throws: InferenceFailure.self) {
                    try model.validate(engines: versions, keys: local.subtracting([key]))
                }
            }
        }
    }

    @Test func removingAnyImplementationWithItsModelsLeavesOtherBindingsUnchanged() throws {
        let entries = try CompiledEngines.entries()
        for removed in entries {
            let others = entries.filter { $0.registration.id != removed.registration.id }
            let models = others.flatMap(\.models)
            let keys = SignedEngineIndex.registrationKeys(for: models)
            let reduced = try EngineCatalog(engines: others.map(\.registration), models: models, languageKeys: keys)
            let installed = try CompiledEngines.entries(for: reduced, factories: others.map(\.implementation))
            #expect(installed.map(\.registration) == others.map(\.registration))
            #expect(installed.flatMap(\.models) == models)
        }
    }
}
