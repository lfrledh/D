import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct ReleaseModelCatalogTests {
    @Test func taskCategoryCoversEveryDeclaredInput() {
        let expected: [EngineTask: WorkflowModelKind] = [
            .text: .text, .image: .image, .video: .video, .music: .music, .speech: .music, .pitch: .pitch
        ]
        #expect(Set(expected.keys) == Set(EngineTask.allCases))
        for task in EngineTask.allCases {
            #expect(WorkflowModelKind(engineTask: task) == expected[task])
        }
    }

    @Test func imageDraftAndSelectionRespectTheInstalledAdapterContract() throws {
        let catalog = try ModelCatalog.entries()
        let images = try FrozenModelCatalog.entries().filter { $0.workflowIdentity?.hasPrefix("image:") == true }
        #expect(images.allSatisfy { catalog.contains($0) })
        #expect(images.count == 3)
        for entry in images {
            let identity = try #require(entry.workflowIdentity)
            let route = try #require(entry.workflowProfileID)
            let choice = try #require(WorkflowModelRoutes.draftChoice(operationID: route, modelID: identity))
            #expect(choice.kind == .image && WorkflowModelRoutes.operation(for: choice) == route)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: route, modelID: identity))
            let wrong = route == WorkflowModelRoutes.fluxDev ? "d.image.generate" : WorkflowModelRoutes.fluxDev
            #expect(!WorkflowModelRoutes.permitsSelection(operationID: wrong, modelID: identity))
            #expect(WorkflowModelRoutes.draftChoice(operationID: wrong, modelID: identity) == nil)
            let free = WorkflowModelSelectionTarget(graphID: UUID(), nodeID: UUID(), operationID: route,
                                                    kind: .image, previousIdentity: "")
            try free.validateSelection(identity)
            for other in images where other.id != entry.id {
                let otherID = try #require(other.workflowIdentity)
                let fixed = WorkflowModelSelectionTarget(graphID: free.graphID, nodeID: free.nodeID,
                    operationID: route, kind: .image, previousIdentity: identity)
                #expect(throws: DIssue.self) { try fixed.validateSelection(otherID) }
                if other.workflowProfileID != route {
                    #expect(throws: DIssue.self) { try free.validateSelection(otherID) }
                }
            }
        }
    }

    @Test func declarationsSeparateAcquisitionFromOptionalResidency() throws {
        let declarations = try DeclaredModel.catalog.get().models
        let released = try ModelCatalog.entries()
        let seed = try #require(declarations.first)
        var fixture = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(seed)) as? [String: Any])
        for conditional in [false, true] {
            var conversion: [String: Any] = ["engine": "test", "converter": "fixture", "version": 1]
            if conditional { conversion["residency"] = "low" }
            fixture["preparation"] = [conversion]
            let bytes = try JSONSerialization.data(withJSONObject: fixture)
            let example = try JSONDecoder().decode(EngineDeclaration.self, from: bytes)
            let entry = DeclaredModel(model: example, schema: try #require(example.tasks.first)).entry
            #expect(entry.preparation == (conditional ? .none : .required))
        }
        for declaration in declarations {
            if declaration.commandOnly == true {
                #expect(!released.contains { $0.id == declaration.id } && declaration.allowsCommand && !declaration.offered)
                continue
            }
            for task in declaration.tasks {
                let projection = DeclaredModel(model: declaration, schema: task).entry
                let installed = try #require(released.first { $0.id == declaration.id })
                #expect(projection.preparation == installed.preparation)
                #expect(projection.localPreparedOnly == installed.localPreparedOnly)
                #expect(projection.revision == declaration.revision)
                let prefix = WorkflowModelKind(engineTask: task.task).rawValue
                #expect(projection.workflowIdentity == prefix + ":" + declaration.workflowRevision)
                #expect(projection.workflowIdentity?.hasSuffix(declaration.executionRevision) == true)
            }
        }
    }

    @Test func revivedMusicKeepsItsAcquisitionRecipeAndRejectsLegacyAliases() throws {
        let id = "stable-audio-small-music"
        let release = try #require(try ModelCatalog.entries().first { $0.id == id })
        let declaration = try #require(DeclaredModel.supplied.first { $0.id == id })
        let task = try #require(declaration.tasks.first)
        let binding = DeclaredModel(model: declaration, schema: task)
        #expect(declaration.offered)
        #expect(declaration.revision == release.revision)
        #expect(binding.identity == "music:" + id + "@" + release.revision)
        #expect(!WorkbenchModelAvailability.offers(configurationIdentity: "music:" + release.revision))
        #expect(WorkbenchModelAvailability.offers(catalogID: id))
        #expect(WorkbenchModelAvailability.offers(configurationIdentity: binding.identity))
        #expect(!WorkbenchModelAvailability.offers(configurationIdentity: "audio:" + release.revision))
        #expect(DeclaredModel.route(binding.id)?.model == declaration)
        let original = try #require(try FrozenModelCatalog.entries().first { $0.id == id })
        #expect(original.workflowIdentity == nil)
        #expect(try ModelLibrary.recipeIdentity(original) == ModelLibrary.recipeIdentity(release))
        #expect(release.acquisitionDisclosure == original.acquisitionDisclosure)
        for legacy in ["sm-music", "sm-sfx", "medium"] {
            #expect(!WorkbenchModelAvailability.offers(descriptorID: legacy))
        }
    }

    @Test func newCatalogModelNodesDoNotEncodeDefaultAsUserFixedLoading() throws {
        for entry in try ModelCatalog.entries() {
            let route = try #require(entry.workflowProfileID)
            let definition = try #require(WorkflowRegistry.standard.operation(route)?.definition)
            if let declaration = DeclaredModel.route(route) {
                // The request builder supplies automatic. A newly created draft
                // must not freeze an inherited preference as a manual override.
                let node = definition.makeNode()
                if declaration.model.manualLowMemoryMethod != nil {
                    #expect(node.parameters["loadingStrategy"] == .text("automatic"))
                } else { #expect(node.parameters["loadingStrategy"] == nil) }
                #expect(node.parameters["memoryStrategySelection"] == nil)
                #expect(node.parameters["modelID"] == .text(declaration.identity))
                continue
            }
            if entry.id == "swift-f0-0.1.2-cpu-v1" { continue }
            let node = definition.makeNode()
            #expect(node.parameters["loadingStrategy"] == .text("automatic")
                || node.parameters["memoryStrategySelection"] == .text("automatic"),
                "New catalog entry must defer to the global decision: \(entry.id)")
        }
    }

    @Test func legacyLoadingFieldsStayAbsentAndExplicitChoicesStayFixed() throws {
        for route in ["d.model.language", "d.text.rewrite", "d.video.generate", "d.music.generate"] {
            var node = try #require(WorkflowRegistry.standard.operation(route)?.definition).makeNode()
            #expect(node.parameters["loadingStrategy"] == .text("automatic"))
            node.parameters.removeValue(forKey: "loadingStrategy")
            if ["d.model.language", "d.text.rewrite"].contains(route) { node.parameters.removeValue(forKey: "memoryBudgetGiB") }
            let stored = node
            try WorkflowRegistry.standard.validate(node)
            #expect(node == stored && node.parameters["loadingStrategy"] == nil)
            node.parameters["loadingStrategy"] = .text("resident")
            try WorkflowRegistry.standard.validate(node)
            #expect(node.parameters["loadingStrategy"] == .text("resident"))
        }
    }

    @Test func normalizedCatalogUsesProcessedResourcePath() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repo = here.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let resource = repo.appendingPathComponent("Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json")
        let pin = resource.deletingPathExtension().appendingPathExtension("sha256")
        let digest = try String(contentsOf: pin, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = try FrozenModelCatalog.decode(Data(contentsOf: resource), expectedSHA256: digest)
        #expect(try FrozenModelCatalog.entries() == source)
        let actual = try ModelCatalog.entries()
        for (old, row) in zip(source, actual) {
            if old.workflowProfileID == nil, let declaration = row.availableDeclaration {
                let profile = try #require(declaration.tasks.first)
                let binding = DeclaredModel(model: declaration, schema: profile)
                #expect(row.workflowProfileID == binding.id && row.workflowIdentity == binding.identity)
                #expect(try ModelLibrary.recipeIdentity(row) == ModelLibrary.recipeIdentity(old))
                #expect(row.files == old.files && row.acquisitionDisclosure == old.acquisitionDisclosure)
            } else { #expect(old == row) }
        }
        #expect(actual.count >= source.count)
    }

    @Test func catalogIntegrityIsIndependentOfReleaseCount() throws {
        struct Fixture: Encodable {
            let schemaVersion: Int
            let entries: [ModelCatalogEntry]
        }
        func encoded(_ entries: [ModelCatalogEntry], version: Int = 1) throws -> Data {
            try JSONEncoder().encode(Fixture(schemaVersion: version, entries: entries))
        }
        func pin(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        let entries = try ModelCatalog.entries()
        let first = try #require(entries.first)
        let second = try #require(entries.dropFirst().first)
        let one = try encoded([first])
        let two = try encoded([first, second])
        #expect(try FrozenModelCatalog.decode(one, expectedSHA256: pin(one)) == [first])
        #expect(try FrozenModelCatalog.decode(two, expectedSHA256: pin(two)) == [first, second])
        #expect(throws: ModelLibraryError.self) { try FrozenModelCatalog.decode(one, expectedSHA256: pin(two)) }
        let changed = try encoded([second])
        #expect(throws: ModelLibraryError.self) { try FrozenModelCatalog.decode(changed, expectedSHA256: pin(one)) }
        let emptyFiles = ModelCatalogEntry(id: first.id, title: first.title, repository: first.repository,
                                          revision: first.revision, files: [])
        let alias = ModelCatalogEntry(id: "alternate", title: first.title, repository: first.repository,
            revision: first.revision, files: first.files, workflowProfileID: first.workflowProfileID,
            workflowIdentity: first.workflowIdentity)
        let unpaired = ModelCatalogEntry(id: first.id, title: first.title, repository: first.repository,
            revision: first.revision, files: first.files, workflowIdentity: first.workflowIdentity)
        let invalid = try [encoded([]), encoded([first, first]), encoded([emptyFiles]), encoded([first], version: 2),
                           encoded([first, alias]), encoded([unpaired])]
        for data in invalid {
            #expect(throws: ModelLibraryError.self) { try FrozenModelCatalog.decode(data, expectedSHA256: pin(data)) }
        }
    }

    @Test func textIdentitiesPinOperationPrecisionAndCompleteFiles() throws {
        let entries = try ModelCatalog.entries()
        let profiles = try TextModelProfiles.registered() + TextModelProfiles.registeredVLM()
        for profile in profiles {
            let entry = try #require(entries.first { $0.workflowIdentity == "text:" + profile.revision })
            let identity = try #require(entry.workflowIdentity)
            #expect(try TextModelProfiles.validatesFiles(entry))
            #expect(profile.operationID == entry.workflowProfileID)
            let allowed = WorkbenchModelAvailability.offers(catalogID: entry.id)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: profile.operationID, modelID: identity) == allowed)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: "d.text.rewrite", modelID: identity)
                == (allowed && (profile.operationID == "d.model.language" || entry.id == "qwen35-9b-q4")))
            #expect(WorkflowModelRoutes.permitsSelection(operationID: "d.model.language", modelID: identity)
                == (allowed && (profile.operationID == "d.model.language" || profile.operationID == WorkflowModelRoutes.qwen35)))
            let wrong = profile.operationID == WorkflowModelRoutes.qwen35 ? WorkflowModelRoutes.qwen38 : WorkflowModelRoutes.qwen35
            #expect(!WorkflowModelRoutes.permitsSelection(operationID: wrong, modelID: identity))
            for (op, files) in [(wrong, entry.files), (profile.operationID, Array(entry.files.dropLast()))] {
                let invalid = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository,
                    revision: entry.revision, files: files, workflowProfileID: op, workflowIdentity: identity)
                #expect(try !TextModelProfiles.validatesFiles(invalid))
            }
        }
    }

    @Test func aKnownRouteAloneDoesNotAuthenticateTheInstallation() throws {
        let all = try ModelCatalog.entries()
        let selectable = all.filter { $0.preparation == .none && $0.installationDeclaration?.offered == true }
        try #require(!selectable.isEmpty)
        let active = DeclaredModel.authorizedIDs(in: DeclaredModel.supplied, rows: all)
        for e in all where e.installationDeclaration?.offered == true {
            #expect(active.contains(e.id))
            let filtered = DeclaredModel.supplied.filter { $0.id != e.id }
            #expect(DeclaredModel.authorizedIDs(in: filtered, rows: all) == active.subtracting([e.id]))
        }
        for e in selectable {
            let identity = try #require(e.workflowIdentity)
            let record = ModelRecord(id: ModelID(), catalogID: e.id, revision: e.revision, storage: .managed,
                state: .installed, availability: .available, downloadedBytes: e.totalBytes,
                totalBytes: e.totalBytes, error: nil, directory: nil, activeLeaseCount: 0)
            func usable(_ entry: ModelCatalogEntry) -> Bool {
                ModelLibrarySelection.canUse(record, entry: entry, hasPendingAction: false)
            }
            func offered(_ entry: ModelCatalogEntry) -> Bool {
                let matching = ModelRecord(id: record.id, catalogID: entry.id, revision: entry.revision, storage: record.storage,
                    state: record.state, availability: record.availability, downloadedBytes: entry.totalBytes,
                    totalBytes: entry.totalBytes, error: nil, directory: nil, activeLeaseCount: 0)
                let snapshot = ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [entry], records: [matching],
                    downloadCredentialConnected: false, copyProgress: nil,
                    resources: [.init(record: matching, control: .init(fileState: .verified, origin: .local))])
                return snapshot.uniqueRunnableResource(identity: identity) != nil
            }
            #expect(usable(e) && offered(e), "\(e.id)")
            var files = e.files
            let f = try #require(files.first)
            files[0] = ModelFile(path: f.path, size: f.size, sha256: f.sha256, digestAlgorithm: f.digestAlgorithm,
                sourceRepository: f.sourceRepository, sourceRevision: f.sourceRevision, remotePath: "another/path",
                source: f.source)
            let wrongOrigin = ModelCatalogEntry(id: e.id, title: e.title, repository: e.repository,
                revision: e.revision, files: files, imageProfile: e.imageProfile,
                workflowProfileID: e.workflowProfileID, workflowIdentity: identity)
            #expect(!usable(wrongOrigin) && !offered(wrongOrigin), "\(e.id)")
            #expect(!wrongOrigin.acceptsDownload)
            let alias = ModelCatalogEntry(id: "unregistered", title: e.title, repository: e.repository,
                revision: e.revision, files: e.files, imageProfile: e.imageProfile,
                workflowProfileID: e.workflowProfileID, workflowIdentity: identity)
            #expect(!offered(alias) && !alias.acceptsDownload)
            let noRoute = ModelCatalogEntry(id: e.id, title: e.title, repository: e.repository,
                revision: e.revision, files: files, imageProfile: .flux2Klein)
            #expect(!usable(noRoute))
        }
    }

    @Test func verifiedWorkflowChoicesRequireKnownRouteAndNoPreparation() throws {
        let entries = try ModelCatalog.entries()
        func record(_ entry: ModelCatalogEntry) -> ModelRecord {
            .init(id: ModelID(), catalogID: entry.id, revision: entry.revision, storage: .managed,
                  state: .installed, availability: .available, downloadedBytes: entry.totalBytes,
                  totalBytes: entry.totalBytes, error: nil, directory: nil, activeLeaseCount: 0)
        }
        for id in ["qwen35-9b-q4", "mrt2-small-export-v1", "flux2-dev-bf16", "flux2-klein-4b-bf16"] {
            let entry = try #require(entries.first { $0.id == id })
            #expect(ModelLibrarySelection.canUse(record(entry), entry: entry, hasPendingAction: false))
            #expect(!ModelLibrarySelection.canUse(record(entry), entry: entry, hasPendingAction: true))
        }
        for id in ["minimax-h3-fl2va-bf16", "ltx-2.5-bf16", "wan21-t2v-1.3b-bf16"] {
            let entry = try #require(entries.first { $0.id == id })
            #expect(!ModelLibrarySelection.canUse(record(entry), entry: entry, hasPendingAction: false))
        }
        let qwen = try #require(entries.first { $0.id == "qwen35-9b-q4" })
        let absentRoute = ModelCatalogEntry(id: qwen.id, title: qwen.title, repository: qwen.repository,
            revision: qwen.revision, files: qwen.files, workflowProfileID: "d.model.unknown",
            workflowIdentity: qwen.workflowIdentity)
        #expect(!ModelLibrarySelection.canUse(record(absentRoute), entry: absentRoute, hasPendingAction: false))
        let wrongIdentity = ModelCatalogEntry(id: qwen.id, title: qwen.title, repository: qwen.repository,
            revision: qwen.revision, files: qwen.files, workflowProfileID: WorkflowModelRoutes.qwen35,
            workflowIdentity: "text:other-revision")
        #expect(!ModelLibrarySelection.canUse(record(wrongIdentity), entry: wrongIdentity, hasPendingAction: false))
        let klein = try ModelCatalog.flux2()
        let legacy = ModelCatalogEntry(id: klein.id, title: klein.title, repository: klein.repository,
                                       revision: klein.revision, files: klein.files, imageProfile: .flux2Klein)
        #expect(ModelLibrarySelection.canUse(record(legacy), entry: legacy, hasPendingAction: false))
        var notInstalled = record(legacy)
        notInstalled.state = .preparationRequired
        #expect(!ModelLibrarySelection.canUse(notInstalled, entry: legacy, hasPendingAction: false))
        notInstalled.state = .installed
        notInstalled.availability = .unavailable
        #expect(!ModelLibrarySelection.canUse(notInstalled, entry: legacy, hasPendingAction: false))
    }

    @Test func installationChoicesUseExactCatalogExecutionIdentity() throws {
        for entry in try ModelCatalog.entries() {
            guard let identity = entry.workflowIdentity, let operation = entry.workflowProfileID,
                  let kind = WorkflowRegistry.standard.operation(operation)?.definition.modelKind else { continue }
            let choice = WorkflowModelChoice(id: identity, kind: kind, displayName: entry.title)
            #expect(WorkflowModelRoutes.operation(for: choice) == operation, "\(entry.id)")
            #expect(WorkflowModelRoutes.operation(for: .init(id: identity + "-changed", kind: kind, displayName: entry.title)) == nil)
            let wrongKind: WorkflowModelKind = kind == .text ? .video : .text
            #expect(WorkflowModelRoutes.operation(for: .init(id: identity, kind: wrongKind, displayName: entry.title)) == nil)
            if identity != kind.rawValue + ":" + entry.revision {
                #expect(WorkflowModelRoutes.operation(for: .init(id: kind.rawValue + ":" + entry.revision,
                    kind: kind, displayName: entry.title)) == nil, "A raw revision must not stand in for an exact execution identity")
            }
        }
    }

    /// These assertions describe this release only, not the loader schema.
    @Test func allFrozenProfilesAndPinsArePresent() throws {
        let catalog = try ModelCatalog.entries()
        // Check each optional registration in addition to the fixed release snapshot.
        let modules = CompiledTextRegistration.all
        for module in modules {
            let entry = try #require(catalog.first { $0.id == module.id })
            #expect(module.matches(entry))
        }
        let frozen = try FrozenModelCatalog.entries()
        let extras = DeclaredModel.supplied.filter { spec in spec.commandOnly != true && !frozen.contains { $0.id == spec.id } }
        for offline in DeclaredModel.supplied where offline.commandOnly == true {
            #expect(!catalog.contains { $0.id == offline.id } && offline.allowsCommand && !offline.offered)
        }
        let entries = frozen.filter { entry in !modules.contains { $0.id == entry.id } }
        #expect(catalog.count == 20 + modules.count + extras.count)
        for original in frozen {
            let row = try #require(catalog.first { $0.id == original.id })
            #expect(try ModelLibrary.recipeIdentity(row) == ModelLibrary.recipeIdentity(original))
            #expect(row.title == original.title && row.memoryGuidance == original.memoryGuidance)
            #expect(row.acquisitionDisclosure == original.acquisitionDisclosure)
        }
        for spec in extras {
            let row = try #require(catalog.first { $0.id == spec.id })
            #expect(row.repository == spec.repository && row.revision == spec.revision)
            #expect(row.installationDeclaration == spec)
            #expect(WorkbenchModelAvailability.offers(catalogID: row.id) == spec.offered)
            for task in spec.tasks {
                let model = DeclaredModel(model: spec, schema: task)
                let draft = try #require(WorkflowModelRoutes.draftChoice(operationID: model.id, modelID: model.identity))
                #expect(draft.kind == model.kind && draft.id == model.identity)
                #expect(WorkflowModelRoutes.permitsSelection(operationID: model.id, modelID: model.identity) == spec.offered)
                #expect(!WorkflowModelRoutes.permitsSelection(operationID: model.id, modelID: model.identity + "-wrong"))
                #expect(WorkflowModelRoutes.draftChoice(operationID: model.id, modelID: model.identity + "-wrong") == nil)
                let fixed = WorkflowModelSelectionTarget(graphID: UUID(), nodeID: UUID(), operationID: model.id,
                    kind: model.kind, previousIdentity: model.identity)
                #expect(throws: DIssue.self) { try fixed.validateSelection(model.identity + "-wrong") }
            }
        }
        #expect(Set(catalog.map(\.id)).count == catalog.count)
        #expect(entries.count == 20)
        #expect(Set(entries.map(\.id)).count == 20)
        #expect(entries.filter { !$0.localPreparedOnly }.count == 18)
        for id in ["qwen35-9b-bf16", "qwen35-9b-q4", "qwen38-27b-bf16", "qwen38-27b-q4",
                   "flux2-klein-4b-q8", "flux2-klein-4b-bf16", "flux2-dev-bf16",
                   "minimax-h3-fl2va-bf16", "ltx-2.5-bf16", "wan21-t2v-1.3b-bf16",
                   "mrt2-small-export-v1", "ace-step-1.5-xl-sft-f32-no-lm"] {
            #expect(entries.contains { $0.id == id })
        }
        #expect(entries.first { $0.id == "qwen35-9b-bf16" }?.revision == "c202236235762e1c871ad0ccb60c8ee5ba337b9a")
        #expect(entries.first { $0.id == "flux2-dev-bf16" }?.revision == "26afe3a78bb242c0a8bb181dcc8937bb16e5c66c")
        #expect(entries.first { $0.id == "wan21-t2v-1.3b-bf16" }?.preparation == .required)
        #expect(entries.first { $0.id == "minimax-h3-fl2va-bf16" }?.preparation == .required)
        #expect(entries.first { $0.id == "ltx-2.5-bf16" }?.preparation == .required)
        let ltx = try #require(entries.first { $0.id == "ltx-2.5-bf16" })
        #expect(ltx.files.contains { $0.size > 16 * 1024 * 1024 * 1024 })
        let ace = try #require(entries.first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        #expect(ace.files.count == 19)
        #expect(ace.totalBytes == 21_498_162_647)
        #expect(ace.revision == "d06de46b4622f781cf07f4a013a67d591ca52819")
        #expect(ace.files.allSatisfy { !$0.path.hasSuffix(".py") && $0.remotePath?.hasSuffix(".py") == false })
        #expect(ace.files.contains { $0.sourceRepository == "ACE-Step/Ace-Step1.5" && $0.path.hasPrefix("checkpoints/vae/") })
        #expect(ace.files.contains { $0.sourceRepository == "ACE-Step/acestep-v15-xl-sft" && $0.remotePath == "config.json" })
        #expect(catalog.allSatisfy { !$0.files.isEmpty && $0.provenance != nil })
    }

    @Test func legacyFileAndEntryCodableDefaults() throws {
        let oldFile = Data(#"{"path":"config.json","size":3,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#.utf8)
        let file = try JSONDecoder().decode(ModelFile.self, from: oldFile)
        #expect(file.digestAlgorithm == .sha256)
        #expect(file.sourceRepository == nil && file.sourceRevision == nil && file.remotePath == nil)
        let encoded = try JSONEncoder().encode(file)
        #expect(try JSONDecoder().decode(ModelFile.self, from: encoded) == file)
        let oldEntry = try ModelCatalog.flux2()
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(oldEntry)) as! [String: Any]
        var legacy = object
        for key in ["workflowProfileID", "workflowIdentity", "preparation", "modelSpec", "memoryGuidance", "provenance"] {
            legacy.removeValue(forKey: key)
        }
        let decoded = try JSONDecoder().decode(ModelCatalogEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.imageProfile != nil)
        #expect(decoded.preparation == .none)
        #expect(decoded.files.count == 18)
    }

    @Test func verifiesSHA256AndGitBlobSHA1() throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let model = fixture.root.appendingPathComponent("mixed")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        let a = Data("sha-data".utf8), b = Data("git-data".utf8)
        try a.write(to: model.appendingPathComponent("a.bin"))
        try b.write(to: model.appendingPathComponent("b.bin"))
        let files = [ModelFile(path: "a.bin", size: UInt64(a.count), sha256: ReleaseLibraryFixture.sha256(a)),
                     ModelFile(path: "b.bin", size: UInt64(b.count), sha256: ReleaseLibraryFixture.gitBlob(b), digestAlgorithm: .gitBlobSHA1)]
        #expect(try ModelDirectory(model).verify(files).count == 2)
        var corrupt = b; corrupt[0] ^= 1
        try corrupt.write(to: model.appendingPathComponent("b.bin"))
        #expect(throws: ModelLibraryError.self) { try ModelDirectory(model).verify(files) }
    }

    @Test func separateRepositoriesWithSameFilenameInstallAtDistinctDestinations() async throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let a = Data("first".utf8), b = Data("second".utf8)
        let revision = String(repeating: "a", count: 40)
        let files = [
            ModelFile(path: "first/shared.bin", size: UInt64(a.count), sha256: ReleaseLibraryFixture.sha256(a),
                      sourceRepository: "source/first", sourceRevision: revision, remotePath: "shared.bin"),
            ModelFile(path: "second/shared.bin", size: UInt64(b.count), sha256: ReleaseLibraryFixture.sha256(b),
                      sourceRepository: "source/second", sourceRevision: revision, remotePath: "shared.bin")]
        let entry = ModelCatalogEntry(id: "mixed", title: "Mixed", repository: "source/main", revision: revision, files: files)
        let prefix = "/source/"
        let transport = ReleaseFixtureTransport(contents: [
            prefix + "first/resolve/" + revision + "/shared.bin": a,
            prefix + "second/resolve/" + revision + "/shared.bin": b])
        let library = try await fixture.library([entry], transport: transport)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: entry.id)
        let record = try await releaseWait(library, id: id)
        #expect(record.state == .installed, "\(record.error ?? "")")
        let installed = try #require(record.directory)
        #expect(try Data(contentsOf: installed.appendingPathComponent("first/shared.bin")) == a)
        #expect(try Data(contentsOf: installed.appendingPathComponent("second/shared.bin")) == b)
        #expect(await transport.paths.count == 2)
        try await library.shutdown()
    }

    @Test func preparationRequiredHasNoRunnableLeaseAndWrongImportFails() async throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let data = Data("raw".utf8)
        let file = ModelFile(path: "raw.bin", size: UInt64(data.count), sha256: ReleaseLibraryFixture.sha256(data))
        let entry = ModelCatalogEntry(id: "needs-preparation", title: "Raw", repository: "source/raw",
                                      revision: String(repeating: "b", count: 40), files: [file], preparation: .required)
        let transport = ReleaseFixtureTransport(contents: [
            "/source/raw/resolve/" + entry.revision + "/raw.bin": data])
        let library = try await fixture.library([entry], transport: transport)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: entry.id)
        #expect(try await releaseWait(library, id: id).state == .preparationRequired)
        await #expect(throws: ModelLibraryError.self) { try await library.acquire(id) }
        let source = fixture.root.appendingPathComponent("wrong-import")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: source.appendingPathComponent("raw.bin"))
        await #expect(throws: ModelLibraryError.self) {
            try await library.registerExisting(at: source, catalogID: entry.id)
        }
        try await library.shutdown()
    }

    @Test func changedComponentRecipeCannotReopenSameRevision() async throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let data = Data("fixed".utf8), revision = String(repeating: "c", count: 40)
        let first = ModelCatalogEntry(id: "recipe", title: "Recipe", repository: "source/main", revision: revision,
            files: [ModelFile(path: "model.bin", size: UInt64(data.count), sha256: ReleaseLibraryFixture.sha256(data),
                              sourceRepository: "source/component", sourceRevision: revision, remotePath: "model.bin")])
        let transport = ReleaseFixtureTransport(contents: [
            "/source/component/resolve/" + revision + "/model.bin": data])
        do {
            let library = try await fixture.library([first], transport: transport)
            try await library.configureRoot(at: fixture.destination)
            let id = try await library.install(catalogID: first.id)
            #expect(try await releaseWait(library, id: id).state == .installed)
            try await library.shutdown()
        }
        let changed = ModelCatalogEntry(id: first.id, title: first.title, repository: first.repository, revision: first.revision,
            files: [ModelFile(path: "model.bin", size: UInt64(data.count), sha256: ReleaseLibraryFixture.sha256(data),
                              sourceRepository: "source/other", sourceRevision: revision, remotePath: "model.bin")])
        do {
            _ = try await fixture.library([changed], transport: transport)
            Issue.record("Changed component reopened an existing recipe")
        } catch ModelLibraryError.integrity(let message, _, _) {
            #expect(message.contains("配方"))
        } catch {
            Issue.record("Expected changed recipe rejection, got \(error)")
        }
    }

    @Test(arguments: [401, 403])
    func deniedHTTPIsTypedAccessError(status: Int) async throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let server = try await ReleaseDeniedHTTPFixture(root: fixture.root, status: status)
        let output = fixture.root.appendingPathComponent("denied-output-\(status)")
        let fd = Darwin.open(output.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        defer { Darwin.close(fd) }
        guard fd >= 0 else { throw ModelLibraryError.storage("Fixture output could not be opened") }
        do {
            try await URLSessionModelRangeTransport(allowsLocalHTTP: true).download(
                .init(url: server.url, start: 0, end: 2, total: 3), to: fd)
            Issue.record("HTTP \(status) was accepted")
        } catch ModelLibraryError.accessDenied(let message, _, _) {
            #expect(message.contains(String(status)))
        } catch {
            Issue.record("Expected accessDenied for HTTP \(status), got \(error)")
        }
    }

    @Test func unsafeOrUnboundedCatalogIsRejectedBeforeStateWrite() async throws {
        let fixture = try ReleaseLibraryFixture(); defer { fixture.clean() }
        let revision = String(repeating: "a", count: 40)
        let digest = String(repeating: "b", count: 64)
        let invalid = [
            ModelCatalogEntry(id: "unsafe", title: "Unsafe", repository: "source/main", revision: revision,
                files: [ModelFile(path: "safe.bin", size: 1, sha256: digest, remotePath: "../escape")]),
            ModelCatalogEntry(id: "overflow", title: "Overflow", repository: "source/main", revision: revision,
                files: [ModelFile(path: "huge.bin", size: UInt64.max, sha256: digest)])]
        for entry in invalid {
            await #expect(throws: ModelLibraryError.self) {
                _ = try await fixture.library([entry], transport: ReleaseFixtureTransport(contents: [:]))
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.state.path))
    }
}
