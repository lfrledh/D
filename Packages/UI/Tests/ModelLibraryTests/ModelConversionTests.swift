import DInference
import Foundation
import Testing
@testable import DWorkbench

extension ModelConversionTable {
    static func fixture(_ entry: ModelCatalogEntry, residency: EngineResidency?,
                        converter: String = "test", version: Int = 1,
                        action: @escaping Action) throws -> Self {
        var table = Self()
        try table.bind(entry, engine: "fixture", converter: converter, version: version,
                       residency: residency, action: action)
        return table
    }
}

extension ModelCatalogEntry {
    // The deliberately small acquisition fixtures need matching in-memory
    // declarations. The product loader never takes these from the filesystem.
    func testInventory(using identifier: String? = nil) -> Self {
        do {
            let model = try #require(DeclaredModel.supplied.first { $0.id == (identifier ?? id) && $0.revision == revision })
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any])
            json["id"] = id
            json["repository"] = repository
            json["files"] = files.map { file -> [String: Any] in
                var value: [String: Any] = ["path": file.path, "size": file.size, "sha256": file.sha256,
                                            "digestAlgorithm": file.digestAlgorithm.rawValue]
                value["repository"] = file.sourceRepository
                value["revision"] = file.sourceRevision
                return value
            }
            let declaration = try JSONDecoder().decode(EngineDeclaration.self, from: JSONSerialization.data(withJSONObject: json))
            var entry = self
            entry.bindInstallation(in: [declaration])
            #expect(entry.installationDeclaration != nil)
            return entry
        } catch {
            Issue.record(error)
            return self
        }
    }
}

struct ModelConversionTests {
    @Test func assemblyRequiresMatchingSourceAndInventoryEvenForSameRevision() throws {
        let models = DeclaredModel.supplied.filter { $0.assembly != nil || $0.preparedOutputBytes != nil }
        #expect(!models.isEmpty)
        for declaration in models {
            let entry = try #require(ModelCatalog.entries().first { $0.id == declaration.id })
            #expect(entry.installationDeclaration == declaration)
            #expect(entry.requiresFormatConversion == declaration.preparation.contains { $0.residency == nil })
            #expect(entry.preparesAdditionalFiles == declaration.preparation.contains { $0.residency != nil })
            if declaration.preparation.contains(where: { $0.converter == "decoder-layers-f32" }) {
                #expect(entry.retainedFilesDescriptionKey == "modelManagement.local.aceDerived")
            } else if !entry.preparesAdditionalFiles {
                #expect(entry.retainedFilesDescriptionKey == nil)
            }
            let first = try #require(entry.files.first)
            let changed = ModelFile(path: first.path, size: first.size, sha256: String(repeating: "f", count: first.sha256.count),
                digestAlgorithm: first.digestAlgorithm, sourceRepository: first.sourceRepository, sourceRevision: first.sourceRevision)
            for (repository, files) in [("wrong/repository", entry.files), (entry.repository, [changed] + entry.files.dropFirst())] {
                let other = ModelCatalogEntry(id: entry.id, title: entry.title, repository: repository,
                    revision: entry.revision, files: files, preparation: entry.preparation, localPreparedOnly: entry.localPreparedOnly)
                #expect(other.installationDeclaration == nil)
                #expect(!other.requiresFormatConversion)
                #expect(!other.preparesAdditionalFiles)
                #expect(other.retainedFilesDescriptionKey == nil)
                #expect(ModelVideoPreparation.profile(for: other) == nil)
                #expect(other.additionalPreparationBytes == nil)
            }
        }
    }

    @Test func historicalLayerNoticeNeedsTheEntireLegacyInventory() throws {
        let current = try #require(ModelCatalog.entries().first { $0.id == LegacyDecoderInventory.catalogID })
        let legacy = LegacyDecoderInventory.legacyInstallation(current)
        #expect(legacy.installationDeclaration == nil)
        #expect(legacy.preparesAdditionalFiles)
        #expect(legacy.retainedFilesDescriptionKey == "modelManagement.local.aceDerived")
        var files = legacy.files
        let i = try #require(files.firstIndex { $0.path.hasSuffix(".py") })
        let file = files[i]
        files[i] = ModelFile(path: file.path, size: file.size, sha256: String(repeating: "f", count: 64),
            digestAlgorithm: file.digestAlgorithm, sourceRepository: file.sourceRepository,
            sourceRevision: file.sourceRevision, remotePath: file.remotePath, source: file.source)
        let altered = ModelCatalogEntry(id: legacy.id, title: legacy.title, repository: legacy.repository,
            revision: legacy.revision, files: files, workflowProfileID: legacy.workflowProfileID,
            workflowIdentity: legacy.workflowIdentity, preparation: legacy.preparation, modelSpec: legacy.modelSpec,
            memoryGuidance: legacy.memoryGuidance, provenance: legacy.provenance, acquisitionDisclosure: legacy.acquisitionDisclosure)
        #expect(!altered.preparesAdditionalFiles)
        #expect(altered.retainedFilesDescriptionKey == nil)
    }

    @Test func fixedSpaceAppliesOnlyToExactSourceInventories() throws {
        for entry in try ModelCatalog.entries() {
            guard let expected = entry.installationDeclaration?.preparedOutputBytes else { continue }
            #expect(entry.additionalPreparationBytes == expected)
            let other = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository,
                revision: entry.revision, files: Array(entry.files.dropFirst()), preparation: entry.preparation)
            #expect(other.additionalPreparationBytes == nil)
        }
    }

    @Test func missingConversionCannotGrantCopyPermission() throws {
        let table = ModelConversionTable()
        for entry in try ModelCatalog.entries() {
            #expect(table.converter(for: entry, residency: .low) == nil)
            #expect(throws: ModelLibraryError.self) { try table.identity(for: entry, residency: .low) }
        }
    }

    @Test func signedActionsRequireExactOriginVersionAndSelectedRoute() throws {
        let catalog = try DeclaredModel.catalog.get()
        var table = ModelConversionTable()
        let ids = Set(catalog.models.flatMap { $0.preparation.map(\.engine) })
        #expect(!ids.isEmpty)
        for id in ids {
            try table.register(engineID: id) { _, _, _ in }
            #expect(throws: InferenceFailure.self) { try table.register(engineID: id) { _, _, _ in } }
        }
        #expect(throws: InferenceFailure.self) { try table.register(engineID: UUID().uuidString) { _, _, _ in } }
        for declaration in catalog.models {
            let task = try #require(declaration.tasks.first)
            let entry = DeclaredModel(model: declaration, schema: task).entry
            for route: EngineResidency? in [nil, .low, .full] {
                let expected = declaration.offered && declaration.preparation.contains { $0.residency == route }
                #expect((table.converter(for: entry, residency: route) != nil) == expected)
                if expected {
                    let released = try #require(try ModelCatalog.entries().first { $0.id == entry.id })
                    #expect(table.converter(for: released, residency: route) != nil)
                }
                for index in 0...3 {
                    let other = ModelCatalogEntry(id: index == 0 ? "other" : entry.id, title: entry.title,
                        repository: index == 1 ? "other" : entry.repository, revision: index == 2 ? "other" : entry.revision,
                        files: index == 3 ? entry.files.map {
                            ModelFile(path: $0.path, size: $0.size, sha256: String(repeating: "0", count: $0.sha256.count),
                                      digestAlgorithm: $0.digestAlgorithm, sourceRepository: $0.sourceRepository,
                                      sourceRevision: $0.sourceRevision)
                        } : entry.files)
                    #expect(table.converter(for: other, residency: route) == nil)
                }
            }
        }
    }
}

extension ModelACEPreparationTests {
    @Test func declaredPreparationUsesTheSameFileConsentAndInstallation() async throws {
        let f = try ACEFileFixture(id: LegacyDecoderInventory.catalogID)
        defer { f.clean() }
        let library = try await f.library()
        try await library.configureRoot(at: f.destination)
        let spec = try #require(DeclaredModel.supplied.first { $0.id == f.entry.id })
        func request(_ ref: ModelReference, method: LowMemoryMethod?) throws -> InferenceRequest {
            let call = try spec.invocation(for: .music, inputs: ["prompt": [.text("fixture")]],
                parameters: ["seed": .number(42)], method: method, outputDirectory: f.root)
            return .init(model: ref, input: .declared(call))
        }
        let low = try request(f.request.model, method: .layered)
        let full = try request(f.request.model, method: nil)
        #expect(try await library.modelFilePreparation(for: full, entryToken: UUID()) == nil)
        let proposal = try #require(await library.modelFilePreparation(for: low, entryToken: UUID()))
        let old = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(!proposal.alreadyAuthorized && proposal.additionalBytes == old.additionalBytes)
        for table in [
            try ModelConversionTable.fixture(f.entry, residency: .low, converter: "changed") { _, _, _ in },
            try ModelConversionTable.fixture(f.entry, residency: .low, version: 2) { _, _, _ in }
        ] {
            let changed = try table.identity(for: f.entry, residency: .low)
            #expect(changed != proposal.conversionReceipt)
            #expect(try !proposal.validates(f.entry, directory: ModelDirectory(proposal.source.directory), recipe: changed))
        }
        let source = try ModelDirectory(proposal.source.directory)
        #expect(try proposal.validates(f.entry, directory: source, recipe: proposal.conversionReceipt))
        #expect(try !proposal.validates(f.entry, directory: source, recipe: "different-preparation-version"))
        #expect(proposal.retainedBytes == old.retainedBytes && proposal.catalogID == f.entry.id)
        #expect(!FileManager.default.fileExists(atPath: f.source.appendingPathComponent("D-ACE-F32-v1").path))
        let lease = try await library.prepareModelFiles(proposal)
        let new = try request(lease.reference, method: .layered)
        #expect(try await library.modelFilePreparation(for: new, entryToken: UUID()) == nil)
        await library.release(lease)
        try await library.shutdown()
    }
}
