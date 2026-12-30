import Foundation
import DInference
import Testing
@testable import DWorkbench

@Suite("Release model shared contracts")
struct ReleaseModelContractTests {
    // G03: regenerate with only Dev offered=false. Its pinned history must still
    // decode, but a complete installation must no longer grant any new selection.
    @Test func r5ImageSupplyAndHistoricalIdentity() throws {
        let entries = try ModelCatalog.entries()
        let dev = try #require(entries.first { $0.id == "flux2-dev-bf16" })
        #expect(dev.id == FluxDevRegistration.id)
        #expect(dev.revision == FluxDevRegistration.revision)
        #expect(dev.workflowProfileID == WorkflowModelRoutes.fluxDev)
        let registrations = [(dev.id, FluxDevRegistration.offered)]
            + KleinRegistration.all.map { ($0.id, $0.offered) }
            + CompiledImageRegistration.all.map { ($0.id, $0.offered) }
        var offeredOperations = Set<String>()
        for (id, offered) in registrations {
            let entry = try #require(entries.first { $0.id == id })
            let operation = try #require(entry.workflowProfileID)
            if offered { offeredOperations.insert(operation) }
            let identity = "image:" + entry.revision
            var node = try #require(WorkflowRegistry.standard.operation(operation)).definition.makeNode()
            node.parameters["modelID"] = .text(identity)
            let loaded = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
            try WorkflowRegistry.standard.validate(loaded)
            #expect(loaded == node)
            let draft = try #require(WorkflowModelRoutes.draftChoice(operationID: loaded.operationID, modelID: identity))
            #expect(WorkflowModelRoutes.operation(for: draft) == operation)
            #expect(WorkbenchModelAvailability.offers(catalogID: id) == offered)
            #expect(WorkbenchModelAvailability.offers(descriptorID: id) == offered)
            #expect(WorkbenchModelAvailability.offers(configurationIdentity: identity) == offered)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: identity) == offered)
            let record = ModelRecord(id: ModelID(), catalogID: id, revision: entry.revision, storage: .managed,
                state: .installed, availability: .available, downloadedBytes: entry.totalBytes,
                totalBytes: entry.totalBytes, error: nil, directory: nil, activeLeaseCount: 0)
            #expect(ModelLibrarySelection.canUse(record, entry: entry, hasPendingAction: false) == offered)
            let snapshot = ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [entry], records: [record],
                downloadCredentialConnected: false, copyProgress: nil,
                resources: [.init(record: record, control: .init(fileState: .verified, origin: .local))])
            #expect(snapshot.uniqueRunnableResource(identity: identity)?.record.id == (offered ? record.id : nil))
            #expect(snapshot.records == [record])
            let downloadable = offered && !CompiledImageRegistration.all.contains { $0.id == id }
            #expect(entry.acceptsDownload == downloadable)
        }
        for op in [WorkflowModelRoutes.fluxDev, "d.image.generate"] {
            #expect(WorkflowModelRoutes.offersOperation(op) == offeredOperations.contains(op))
        }
    }

    @Test func r5WithdrawnQuickPreferenceDoesNotPickAnotherInstallation() throws {
        for entry in try ModelCatalog.entries() {
            guard let identity = entry.workflowIdentity else { continue }
            let offered = WorkbenchModelAvailability.offers(catalogID: entry.id)
            if let text = TextModelProfiles.definitions.first(where: { $0.catalogID == entry.id }) {
                #expect(offered == text.offered)
                #expect(WorkbenchModelAvailability.offers(descriptorID: text.profile.id) == text.offered)
                #expect(WorkflowModelRoutes.permitsSelection(operationID: text.profile.operationID, modelID: identity) == text.offered)
                #expect(entry.acceptsDownload == text.offered)
            }
            let selected = ModelID(), alternate = ModelID()
            let choice = WorkflowModelResolution.resolve(manual: nil, project: nil, quick: identity,
                compatible: [identity, "alternate"], installations: [identity: [selected], "alternate": [alternate]],
                selected: [identity: selected], unavailable: [])
            #expect(choice.identity == identity && choice.installation == selected && choice.source == .quick)
            #expect(choice.isAutomatic == offered)
            #expect(choice.blockerCode == (offered ? nil : "model.availability.notInThisVersion"))
            let automatic = WorkflowModelResolution.resolve(manual: nil, project: nil, quick: nil,
                compatible: [identity], installations: [identity: [selected]], selected: [:], unavailable: [])
            #expect(automatic.identity == (offered ? identity : nil))
            #expect(automatic.isAutomatic == offered)
        }
    }

    @Test func r5DevDownloadAdmission() async throws {
        let fixture = try ReleaseLibraryFixture()
        defer { fixture.clean() }
        let dev = try #require(try ModelCatalog.entries().first { $0.id == "flux2-dev-bf16" })
        let transport = ReleaseFixtureTransport(contents: [:])
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [dev], transport: transport,
            sourceBaseURL: URL(string: "http://127.0.0.1:54321"), availableBytesOverride: 1 << 40)
        try await library.configureRoot(at: fixture.destination)
        // The fixture origin disables network probes even before the supply fix.
        do {
            try await library.checkCatalogAccess(catalogID: dev.id)
            Issue.record("Fixture origin unexpectedly accepted a probe")
        } catch let failure as ModelLibraryError {
            let code = FluxDevRegistration.offered ? "model.failure.configurationModelOriginMissing" : "model.availability.notInThisVersion"
            #expect(failure.presentation.code == code)
        }
        do {
            let tasks = try await library.enqueueDownloads([dev.id], startIfIdle: false)
            #expect(FluxDevRegistration.offered && tasks.map(\.catalogID) == [dev.id])
        } catch let failure as ModelLibraryError {
            #expect(!FluxDevRegistration.offered)
            #expect(failure.presentation.code == "model.availability.notInThisVersion")
        }
        let snapshot = await library.snapshot()
        #expect(snapshot.records.count == (FluxDevRegistration.offered ? 1 : 0))
        #expect(await transport.paths.isEmpty)
        try await library.shutdown()
    }

    @Test func historicalEffectPreservesFrozenBytes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for (id, tag) in [("d.value.export", WorkflowEffect.pure), ("d.asset.reference", .human), ("d.text.remove-blank-lines", .pure)] {
            let op = try #require(WorkflowRegistry.standard.operation(id)).definition
            let old = WorkflowPlannedStep(node: op.makeNode(), inputs: [], effect: tag)
            let bytes = try encoder.encode(old)
            let loaded = try JSONDecoder().decode(WorkflowPlannedStep.self, from: bytes)
            #expect(loaded.effect == op.executionEffect)
            #expect(try encoder.encode(loaded) == bytes)
            var current = loaded
            current.effect = try #require(op.executionEffect)
            #expect(loaded == current)
            current.sourceSignature = "different"
            #expect(loaded != current)
        }
    }

    @Test func textDefinitionFileClosureAndPresentationAgreeWithAcquisition() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let locales = try ["en", "zh-Hans"].map { locale in
            let url = root.appendingPathComponent("Packages/UI/Sources/UI/Resources/Localization/\(locale).json")
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            return try #require((object as? [String: Any])?["strings"] as? [String: String])
        }
        for entry in try ModelCatalog.entries() where entry.workflowIdentity?.hasPrefix("text:") == true {
            let relative = try #require(entry.provenance)
            let files: [ModelFile]
            if let registration = CompiledTextRegistration.identity("text:" + entry.revision) {
                struct ModuleProof: Decodable {
                    let contractVersion: Int
                    let identity, operation, backendID, filesSHA256: String
                    let offered: Bool
                }
                let proof = try JSONDecoder().decode(ModuleProof.self, from: Data(contentsOf: root.appendingPathComponent(relative)))
                #expect(proof.contractVersion == 1 && registration.matches(entry))
                #expect(proof.identity == entry.workflowIdentity && proof.operation == registration.operation)
                #expect(proof.offered == registration.offered && proof.backendID == registration.backendID)
                let url = root.appendingPathComponent("Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json")
                let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
                let entries = try #require(raw?["entries"] as? [[String: Any]])
                let source = try #require(entries.first { $0["id"] as? String == entry.id })
                let manifestFiles = try #require(source["files"] as? [[String: Any]])
                let canonical = try JSONSerialization.data(withJSONObject: manifestFiles, options: [.sortedKeys, .withoutEscapingSlashes])
                #expect(AssetLocationFiles.hash(canonical) == proof.filesSHA256)
                files = try JSONDecoder().decode([ModelFile].self, from: canonical)
            } else {
                let manifest = try JSONDecoder().decode(TextModelManifest.self,
                    from: Data(contentsOf: root.appendingPathComponent(relative)))
                #expect(manifest.repository == entry.repository && manifest.revision == entry.revision)
                #expect(!entry.files.isEmpty && entry.preparation == .none)
                files = try manifest.files.map { file -> ModelFile in
                    let algorithms: [String: ModelDigestAlgorithm] = ["sha256": .sha256, "git-blob-sha1": .gitBlobSHA1]
                    let algorithm = try #require(algorithms[file.algorithm])
                    return ModelFile(path: file.name, size: file.size, sha256: file.checksum, digestAlgorithm: algorithm)
                }
            }
            #expect(Set(files.map(\.path)).count == files.count)
            #expect(entry.files == files)
            // A numeric precision label such as "4-bit" is already language independent.
            for locale in locales {
                let prefix = "modelManagement.catalog." + entry.id
                #expect(locale[prefix + ".memory"]?.isEmpty == false)
                if entry.modelSpec.contains(where: { !$0.isASCII }) {
                    #expect(locale[prefix + ".spec"]?.isEmpty == false)
                }
            }
        }
    }

    @MainActor @Test func installationObservationsNeverAliasDifferentCopiesOrInferSelection() throws {
        let a = ModelID(), b = ModelID()
        var table = ProjectSession.InstallationObservations()
        let first = ProjectSession.ModelAvailabilityObservation(installation: a, record: nil, control: nil)
        let other = ProjectSession.ModelAvailabilityObservation(installation: b, record: nil, control: nil)
        table.replace(.automatic("x"), with: [])
        #expect(table[.automatic("x")] == [])
        #expect(table[.selected("x")] == nil)
        table.replace(.automatic("x"), with: [first, other])
        table.select("y", row: first)
        table.select("x", row: other)
        #expect(table[.automatic("x")] == nil)
        #expect(table[.selected("x")] == [other])
        #expect(table[.selected("y")] == [first])
        table.select("x", row: first)
        #expect(table[.selected("x")] == [first])
    }

    @Test func catalogDraftsRespectExactIdentityAndSupply() throws {
        for op in ["d.model.language", WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
            let supplied = TextModelProfiles.definitions.contains { $0.profile.operationID == op && $0.offered }
            #expect(WorkflowModelRoutes.permitsSelection(operationID: op, modelID: "") == supplied)
        }
        let legacyRewrite = TextModelProfiles.definitions.contains {
            $0.offered && ($0.factory == .qwen2 || $0.additionalOperations.contains("d.text.rewrite"))
        }
        let compiledRewrite = CompiledTextRegistration.all.contains { $0.rewrite && $0.offered }
        #expect(WorkflowModelRoutes.offersOperation("d.text.rewrite") == (legacyRewrite || compiledRewrite))
        for entry in try ModelCatalog.entries() {
            guard let identity = entry.workflowIdentity, let operation = entry.workflowProfileID else { continue }
            let draft = try #require(WorkflowModelRoutes.draftChoice(operationID: operation, modelID: identity),
                                     "No projection for \(entry.id)")
            #expect(draft.id == identity)
            #expect(WorkflowModelRoutes.operation(for: draft) == operation)
            let offered = WorkbenchModelAvailability.offers(catalogID: entry.id)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: identity) == offered)
            if draft.kind == .image {
                #expect(WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: identity) == (entry.imageProfile != nil))
                #expect(!WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: "image:other"))
                if entry.imageProfile != nil {
                    var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
                    old["workflowIdentity"] = nil
                    func decode(_ object: [String: Any]) throws -> ModelCatalogEntry {
                        try JSONDecoder().decode(ModelCatalogEntry.self, from: JSONSerialization.data(withJSONObject: object))
                    }
                    let legacy = try decode(old)
                    #expect(WorkflowModelRoutes.usesPrimaryImageBackend(legacy, identity: identity))
                    var altered = old
                    altered["id"] = "fixture-foreign"
                    let foreign = try decode(altered)
                    #expect(!WorkflowModelRoutes.usesPrimaryImageBackend(foreign, identity: identity))
                    altered = old
                    altered["revision"] = String(repeating: "f", count: 40)
                    let revision = try decode(altered)
                    #expect(!WorkflowModelRoutes.usesPrimaryImageBackend(revision, identity: "image:" + revision.revision))
                }
            }
            if draft.kind == .text, let module = CompiledTextRegistration.identity(identity) {
                #expect(module.matches(entry))
                #expect(WorkbenchModelAvailability.offers(descriptorID: module.id) == offered)
                #expect(WorkflowModelRoutes.acceptsOrderedMessages(operation) == module.orderedMessages)
            } else if draft.kind == .text {
                let profile = try #require(TextModelProfiles.definitions.first { $0.catalogID == entry.id })
                #expect(profile.profile.repository == entry.repository)
                #expect(WorkbenchModelAvailability.offers(descriptorID: profile.profile.id) == offered)
                #expect(WorkflowModelRoutes.acceptsOrderedMessages(operation) == (profile.factory == .qwenVLM))
            }
        }
    }

    @Test func modelDefinitionMatchesLegacyTextContracts() throws {
        let legacy = try TextModelProfiles.registered(), vlm = try TextModelProfiles.registeredVLM()
        let catalog = try ModelCatalog.entries().filter { $0.workflowIdentity?.hasPrefix("text:") == true }
        let original = Set((legacy + vlm).map(\.revision))
        let compiled = Set(CompiledTextRegistration.all.map(\.revision))
        #expect(original.isDisjoint(with: compiled))
        #expect(Set(catalog.map(\.revision)) == original.union(compiled))
        for profile in legacy + vlm {
            let entry = try #require(catalog.first { $0.revision == profile.revision })
            let id = "text:" + profile.revision, visual = vlm.contains(profile)
            let op = try #require(entry.workflowProfileID)
            #expect(entry.repository == profile.repository && entry.workflowIdentity == id)
            #expect(WorkflowModelRoutes.operation(for: .init(id: id, kind: .text, displayName: "unrelated")) == op)
            #expect(WorkflowModelRoutes.draftChoice(operationID: op, modelID: id)?.id == id)
            #expect(WorkflowModelRoutes.supports(entry, operationID: "d.text.rewrite", identity: id) == (!visual || entry.id == "qwen35-9b-q4"))
            let definition = try #require(WorkflowRegistry.standard.operation(op)?.definition)
            #expect(definition.inputs.map(\.id) == (visual ? ["task", "content", "images", "video"] : ["task", "content"]))
            #expect(definition.outputs.map(\.id) == ["output", "raw"])
            var node = definition.makeNode()
            node.parameters["modelID"] = .text(id)
            #expect(node.parameters["loadingStrategy"] == .text("automatic"))
            #expect((node.parameters["messagesJSON"] != nil) == visual)
            if visual { try ChatState.validateNode(node) }
            else { #expect(throws: DIssue.self) { try ChatState.validateNode(node) } }
        }
    }

    @Test func releaseContractsUseRealNamesAndOrderedVisualPorts() throws {
        let registry = WorkflowRegistry.standard
        for (id, name) in [(WorkflowModelRoutes.qwen35, "Qwen3.5-9B"), (WorkflowModelRoutes.qwen38, "Qwen3.8-27B")] {
            let definition = try #require(registry.operation(id)?.definition)
            #expect(definition.title == name)
            #expect(definition.inputs.first { $0.id == "images" }?.assetListKind == .image)
            let videoPort = try #require(definition.inputs.first { $0.id == "video" })
            #expect(videoPort.kinds == [.video, .list] && videoPort.assetListKind == .video)
            let single = WorkflowAssetReference(projectID: UUID(), assetID: UUID(), kind: .video, sha256: String(repeating: "a", count: 64))
            #expect(try videoPort.resolveAssets(.asset(single)) == [single])
            try registry.validate(definition.makeNode())
        }
        for id in ["d.image.generate", WorkflowModelRoutes.fluxDev] {
            let definition = try #require(registry.operation(id)?.definition)
            #expect(definition.title.hasPrefix("FLUX.2-"))
            #expect(definition.inputs.first { $0.id == "ref" }?.assetListKind == .image)
            try registry.validate(definition.makeNode())
        }
    }
    @Test func descriptiveReleasePortsComeFromExecutableDefinitions() throws {
        for descriptor in ReleaseModelDescriptors.entries {
            let projection = try #require(descriptor.operations.first)
            let definition = try #require(WorkflowRegistry.standard.operation(projection.id)?.definition)
            #expect(projection.inputs.map(\.id) == definition.inputs.map(\.id))
            #expect(projection.outputs.map(\.id) == definition.outputs.map(\.id))
            #expect(projection.parameters.map(\.id) == definition.fields.map(\.id))
            #expect(descriptor.availability == .evaluation)
        }
    }
    @Test func recipesPreserveAllReferencesAndRejectCrossFamilyProfile() throws {
        let refs = ["a", "b"].map { value in ImageReference(url: URL(fileURLWithPath: "/fixture/" + value + ".rgb"),
            sha256: String(repeating: value, count: 64), byteCount: 512 * 512 * 3, width: 512, height: 512) }
        let registry = WorkflowRegistry.standard
        for (id, recipe) in [("d.image.generate", WorkflowImageRecipe.klein(capability: .scalableKlein4B)),
                              (WorkflowModelRoutes.fluxDev, WorkflowImageRecipe.fluxDev(capability: .flux2Dev))] {
            let node = try #require(registry.operation(id)?.definition.makeNode())
            let request = try recipe.request(node: node, prompt: "ordered", seed: 42, references: refs)
            #expect(try request.resolvedReferences() == refs)
            if id == WorkflowModelRoutes.fluxDev {
                #expect(request.guidanceScale == 4 && request.steps == 50)
                let capability = ImageExecutionCapability.flux2Dev
                try capability.validate(request)
                #expect(capability.supportsReferenceImage)
                #expect(capability.contract.inputRoles.contains(.image))
                #expect(registry.operation(id)?.definition.inputs.contains { $0.assetListKind == .image } == true)
            }
        }
        let duplicate = WorkflowDataItem(value: .asset(.init(projectID: UUID(), assetID: UUID(), kind: .image, sha256: String(repeating: "a", count: 64))))
        let port = WorkflowPortDefinition("ref", "", kinds: [.image, .list], assetListKind: .image)
        #expect(throws: DIssue.self) { try port.resolveAssets(.data(.list(element: .asset(.image), items: [duplicate, duplicate]))) }
    }
    @Test func imageLoadingChoiceIsSharedExplicitAndBackwardCompatible() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.image.generate")?.definition)
        var node = definition.makeNode()
        node.parameters.removeValue(forKey: "loadingStrategy")
        node.parameters.removeValue(forKey: "memoryBudgetGiB")
        let before = node
        try WorkflowRegistry.standard.validate(node)
        #expect(node == before)
        var oldACE = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.ace)?.definition.makeNode())
        oldACE.parameters.removeValue(forKey: "loadingStrategy"); oldACE.parameters.removeValue(forKey: "memoryBudgetGiB")
        try WorkflowRegistry.standard.validate(oldACE)
        #expect(try WorkflowACEOperation.request(node: oldACE, prompt: "original", lyrics: "", reference: nil, source: nil).ace?.loadingStrategy == .resident)
        let recipe = WorkflowImageRecipe.klein(capability: .scalableKlein4B)
        #expect(try recipe.request(node: node, prompt: "full model", seed: 7, references: []).loadingStrategy == .staged)
        node.parameters["loadingStrategy"] = .text("ssdLayered")
        try WorkflowRegistry.standard.validate(node)
        #expect(try recipe.request(node: node, prompt: "full model", seed: 7, references: []).loadingStrategy == .ssdLayered)
        node.parameters["loadingStrategy"] = .text("invented")
        #expect(throws: (any Error).self) { try WorkflowRegistry.standard.validate(node) }
        var dev = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.fluxDev)?.definition.makeNode())
        dev.parameters["loadingStrategy"] = .text("ssdLayered")
        // R4 added the real Dev layered backend; both shared entry points must
        // now preserve that explicit choice, without changing the old default.
        try WorkflowRegistry.standard.validate(dev)
        let devRecipe = WorkflowImageRecipe.fluxDev(capability: .flux2Dev)
        #expect(try devRecipe.request(node: dev, prompt: "unchanged", seed: 7, references: []).loadingStrategy == .ssdLayered)
        dev.parameters.removeValue(forKey: "loadingStrategy")
        #expect(try devRecipe.request(node: dev, prompt: "unchanged", seed: 7, references: []).loadingStrategy == .staged)
        dev.parameters["loadingStrategy"] = .text("invented")
        #expect(throws: (any Error).self) { try WorkflowRegistry.standard.validate(dev) }
        #expect(throws: (any Error).self) { try devRecipe.request(node: dev, prompt: "unchanged", seed: 7, references: []) }
    }
    @Test func assetListSchemaRejectsContradictorySingleKindAndUnsupportedOutputAnnotation() throws {
        let contradictory = WorkflowPortDefinition("input", "Input", kinds: [.audio, .list], assetListKind: .image)
        let typed = WorkflowPortDefinition("output", "Output", kinds: [.list], assetListKind: .image)
        for definition in [
            WorkflowOperationDefinition(id: "fixture.bad-kind", title: "Fixture", detail: "CPU", inputs: [contradictory], outputs: []),
            WorkflowOperationDefinition(id: "fixture.output", title: "Fixture", detail: "CPU", inputs: [], outputs: [typed])
        ] {
            #expect(throws: DIssue.self) { try WorkflowRegistry(operations: [
                WorkflowOperation(definition: definition, execute: { _, _ in .outputs([:]) })]) }
        }
    }
    @Test func videoFramePortsAndRecipePreserveIndependentConditions() throws {
        let registry = WorkflowRegistry.standard
        let frame = VideoFrameReference(url: URL(fileURLWithPath: "/isolated/first.png"), width: 64, height: 64,
            byteCount: 123, contentSHA256: String(repeating: "a", count: 64))
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(registry.operation(recipe.operationID)?.definition)
            #expect(definition.inputs.contains { $0.id == "firstFrame" && !$0.required })
            #expect(definition.inputs.contains { $0.id == "lastFrame" } == (profile == .h3BF16Full))
            let node = definition.makeNode()
            let request = try recipe.request(node: node, prompt: "Unchanged prompt", seed: 42, firstFrame: frame)
            #expect(request.firstFrame == frame)
            #expect(request.lastFrame == nil)
            if profile == .h3BF16Full {
                #expect(try recipe.request(node: node, prompt: "Unchanged prompt", seed: 42, lastFrame: frame).lastFrame == frame)
            } else {
                #expect(throws: (any Error).self) { try recipe.request(node: node, prompt: "Unchanged prompt", seed: 42, lastFrame: frame) }
            }
        }
        #expect(!registry.operation("d.video.generate")!.definition.inputs.contains { $0.kinds.contains(.image) })
    }
    @Test func orderedAssetPortChecksActualMembersAndPreservesOrder() throws {
        let port = WorkflowPortDefinition("references", "参考图", kinds: [.image, .list], required: false, assetListKind: .image)
        let project = UUID()
        let a = WorkflowAssetReference(projectID: project, assetID: UUID(), kind: .image, sha256: String(repeating: "a", count: 64))
        let b = WorkflowAssetReference(projectID: project, assetID: UUID(), kind: .image, sha256: String(repeating: "b", count: 64))
        #expect(try port.resolveAssets(.asset(a)) == [a])
        let ordered = WorkflowValue.data(.list(element: .asset(.image), items: [.init(value: .asset(b)), .init(value: .asset(a))]))
        #expect(try port.resolveAssets(ordered) == [b, a])
        let invalid: [WorkflowValue] = [
            .data(.list(element: .asset(.image), items: [])),
            .data(.list(element: .text, items: [.init(value: .text("not an image"))])),
            .data(.list(element: .asset(.image), items: [.init(value: .text("false declaration"))]))
        ]
        let operation = WorkflowOperation(definition: .init(id: "fixture.asset-list", title: "Fixture", detail: "CPU", inputs: [port], outputs: []), execute: { _, _ in .outputs([:]) })
        let registry = try WorkflowRegistry(operations: [operation])
        let node = operation.definition.makeNode()
        try registry.validateInputs(["references": ordered], node: node, connectedPorts: [])
        for value in invalid {
            #expect(throws: DIssue.self) { try registry.validateInputs(["references": value], node: node, connectedPorts: []) }
        }
    }

    private static func r51ReleaseCatalogData() throws -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try Data(contentsOf: root.appendingPathComponent(
            "Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json"))
    }

    private static func r51DecodeWithMatchingDigest(_ data: Data) throws {
        _ = try FrozenModelCatalog.decode(data, expectedSHA256: AssetLocationFiles.hash(data))
    }

    @Test func r51ReleaseCatalogMatchesBundledEntries() throws {
        let data = try Self.r51ReleaseCatalogData()
        let raw = try JSONSerialization.jsonObject(with: data)
        let entries = try #require((raw as? [String: Any])?["entries"] as? [[String: Any]])
        let ids = Set(entries.compactMap { $0["id"] as? String })
        try #require(entries.count == ids.count)
        try Self.r51DecodeWithMatchingDigest(data)
        let frozen = try FrozenModelCatalog.entries()
        #expect(frozen.count == entries.count)
        #expect(Set(frozen.map(\.id)) == ids)
        let loaded = try ModelCatalog.entries()
        let signed = try DeclaredModel.catalog.get().models
        let offline = Set(signed.filter { $0.commandOnly == true }.map(\.id))
        #expect(ids.isDisjoint(with: offline))
        #expect(signed.filter { offline.contains($0.id) }.allSatisfy { !$0.offered && $0.allowsCommand })
        let expected = ids.union(signed.map(\.id)).subtracting(offline)
        #expect(loaded.count == expected.count)
        #expect(Set(loaded.map(\.id)) == expected)
    }

    @Test func r51RejectsInvalidDevAccessWithMatchingDigest() throws {
        let raw = try JSONSerialization.jsonObject(with: Self.r51ReleaseCatalogData())
        var catalog = try #require(raw as? [String: Any])
        var entries = try #require(catalog["entries"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { $0["id"] as? String == "flux2-dev-bf16" })
        var disclosure = try #require(entries[index]["acquisitionDisclosure"] as? [String: Any])
        let original = try #require(disclosure["access"] as? String)
        func encoded(access: String) throws -> Data {
            disclosure["access"] = access
            entries[index]["acquisitionDisclosure"] = disclosure
            catalog["entries"] = entries
            return try JSONSerialization.data(withJSONObject: catalog, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let control = try encoded(access: original)
        try Self.r51DecodeWithMatchingDigest(control)
        // Decoder vocabulary only. The generator separately enforces model-specific terms.
        for value in ["publicRepository", "readToken", "sourceWebsiteApproval", "unverified"] {
            try Self.r51DecodeWithMatchingDigest(encoded(access: value))
        }
        for value in ["publicRepo", "unknown-access"] {
            let invalid = try encoded(access: value)
            do {
                try Self.r51DecodeWithMatchingDigest(invalid)
                Issue.record("Accepted invalid access \(value)")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.last?.stringValue == "access")
                #expect(context.codingPath.dropLast().last?.stringValue == "acquisitionDisclosure")
                #expect(context.codingPath.dropLast(2).last?.intValue == index)
            }
        }
        let repaired = try encoded(access: original)
        #expect(repaired == control)
        try Self.r51DecodeWithMatchingDigest(repaired)
    }
}
