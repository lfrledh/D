import CryptoKit
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Compiled text routes")
struct CompiledTextRouteTests {
    private func fixture(_ name: String, offered: Bool, extended: Bool = false) -> CompiledTextRegistration {
        .init(id: "fixture-" + name, repository: "fixture/" + name,
              revision: String(repeating: name, count: 40), title: "Fixture",
              backendID: "fixture.text", version: "1.0",
              operation: extended ? "fixture.multi" : "fixture.single",
              device: extended ? "GPU" : "CPU", precision: "F32", offered: offered,
              maximumPromptTokens: 1024, maximumOutputTokens: 512, contextTokens: 2048,
              defaultInput: 512, defaultOutput: 128, temperature: 0.5, topP: 0.9,
              orderedMessages: extended, rewrite: extended, layered: extended)
    }

    @Test func historyAndAdmissionStaySeparateForSharedContracts() {
        let old = fixture("a", offered: false), live = fixture("b", offered: true)
        let extended = fixture("c", offered: true, extended: true)
        #expect(old.operation == live.operation && old.revision != live.revision)
        #expect(old.supportsOperation(live.operation))
        #expect(!old.permitsOperation(live.operation))
        #expect(live.permitsOperation(old.operation))
        #expect(!live.permitsOperation(extended.operation))
        for module in [old, live, extended] {
            for legacy in ["d.model.language", WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
                #expect(!module.supportsOperation(legacy))
            }
            #expect(module.supportsOperation("d.text.rewrite") == module.rewrite)
            #expect(!module.rejectsLoading("resident"))
            #expect(!module.rejectsLoading("automatic"))
            #expect(module.rejectsLoading("ssdLayered") == !module.layered)
            #expect(module.rejectsLoading("staged"))
            #expect(module.rejectsLoading("unknown"))
            #expect(module.acceptsAdapter(operationID: module.operation, backendID: module.backendID,
                                          capability: module.capability) == module.offered)
            #expect(!module.acceptsAdapter(operationID: module.operation, backendID: "wrong", capability: module.capability))
            #expect(!module.acceptsAdapter(operationID: "d.text.rewrite", backendID: module.backendID, capability: module.capability))
            #expect(!module.acceptsAdapter(operationID: module.operation, backendID: module.backendID, capability: nil))
            let forged = TextExecutionCapability(maximumPromptTokens: 2048, maximumOutputTokens: 256)
            #expect(!module.acceptsAdapter(operationID: module.operation, backendID: module.backendID, capability: forged))
        }
    }

    @Test func withdrawalKeepsExplicitPreferencesAndFiltersAutomaticCandidates() {
        // Exercise resolution even when the optional module list is empty.
        let old = "audio:da6edc54ddba10bfd79a077102ded687f80e882b"
        let live = "audio:fixture", oldFile = ModelID(), liveFile = ModelID()
        func resolve(manual: String? = nil, project: String? = nil, quick: String? = nil,
                     compatible: Set<String>, unavailable: Set<String> = []) -> WorkflowModelResolution {
            .resolve(manual: manual, project: project, quick: quick, compatible: compatible,
                     installations: [old: [oldFile], live: [liveFile]], selected: [old: oldFile],
                     unavailable: unavailable, verifiedLegacy: [old])
        }
        for result in [resolve(manual: old, compatible: [live]), resolve(project: old, compatible: [old, live]),
                       resolve(quick: old, compatible: [live])] {
            #expect(result.identity == old && result.installation == oldFile)
            #expect(result.blocker == .withdrawn && !result.isAutomatic)
        }
        #expect(resolve(compatible: [old]).blocker == .withdrawn)
        #expect(resolve(compatible: [old, live]).installation == liveFile)
        #expect(resolve(compatible: [live], unavailable: [live]).blocker == .unavailable)
        #expect(resolve(compatible: ["audio:missing"]).blocker == .notInstalled)
        #expect(resolve(manual: live, compatible: [old]).blocker == .unsupported)
    }

    @Test(.enabled(if: !CompiledTextRegistration.all.isEmpty))
    func compiledCatalogAndDraftsUseExactWeightsEvenAfterWithdrawal() throws {
        let catalog = try ModelCatalog.entries()
        for module in CompiledTextRegistration.all {
            let entry = try #require(catalog.first { $0.id == module.id })
            let identity = "text:" + module.revision
            #expect(module.matches(entry))
            let descriptor = try #require(ReleaseModelDescriptors.entries.first { $0.id == module.id })
            #expect(WorkflowModelRoutes.kind(for: descriptor) == .text)
            #expect(descriptor.device == module.device && descriptor.precision == module.precision)
            #expect(descriptor.engine == module.backendID)
            #expect(WorkflowModelRoutes.isLanguage(module.operation))
            #expect(WorkflowModelRoutes.acceptsOrderedMessages(module.operation) == module.orderedMessages)
            #expect(WorkflowModelRoutes.rejectsTextLoading(modelIdentity: identity, strategy: "ssdLayered") == !module.layered)
            #expect(WorkbenchModelAvailability.offers(configurationIdentity: identity) == module.offered)
            #expect(WorkbenchModelAvailability.offers(descriptorID: module.id) == module.offered)
            #expect(WorkbenchModelAvailability.offers(catalogID: module.id) == module.offered)
            if !module.offered { #expect(!entry.acceptsDownload) }
            let supplied = CompiledTextRegistration.all.contains { $0.operation == module.operation && $0.offered }
            #expect(WorkflowModelRoutes.offersOperation(module.operation) == supplied)
            #expect(WorkflowModelRoutes.permitsSelection(operationID: module.operation, modelID: "") == supplied)
            #expect(!WorkflowModelRoutes.permitsSelection(operationID: module.operation, modelID: identity + "-unknown"))
            let record = ModelRecord(id: ModelID(), catalogID: entry.id, revision: entry.revision, storage: .external,
                state: .installed, availability: .available, downloadedBytes: entry.totalBytes, totalBytes: entry.totalBytes,
                error: nil, directory: nil, activeLeaseCount: 0)
            #expect(ModelLibrarySelection.canUse(record, entry: entry, hasPendingAction: false) == module.offered)
            #expect(!ModelLibrarySelection.canUse(record, entry: entry, hasPendingAction: true))
            for operation in [module.operation, "d.text.rewrite", "d.model.language", WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
                let supported = operation == module.operation || (operation == "d.text.rewrite" && module.rewrite)
                let draft = WorkflowModelRoutes.draftChoice(operationID: operation, modelID: identity)
                #expect((draft != nil) == supported)
                if let draft { #expect(WorkflowModelRoutes.operation(for: draft) == module.operation) }
                #expect(WorkflowModelRoutes.supports(entry, operationID: operation, identity: identity) == supported)
                #expect(WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: identity) == (supported && module.offered))
            }
            let spoof = ModelCatalogEntry(id: module.id, title: module.title, repository: "wrong/repository",
                revision: module.revision, files: entry.files, workflowProfileID: module.operation, workflowIdentity: identity)
            #expect(!WorkflowModelRoutes.supports(spoof, operationID: module.operation, identity: identity))
            #expect(!ModelLibrarySelection.canUse(record, entry: spoof, hasPendingAction: false))
            struct Document: Encodable {
                let schemaVersion: Int
                let entries: [ModelCatalogEntry]
            }
            let data = try JSONEncoder().encode(Document(schemaVersion: 1, entries: [spoof]))
            let pin = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(throws: ModelLibraryError.self) { try FrozenModelCatalog.decode(data, expectedSHA256: pin) }
        }
    }

    @Test(.enabled(if: !CompiledTextRegistration.all.isEmpty))
    func adapterMustValidateTheRegisteredRevision() async throws {
        let root = URL(fileURLWithPath: "/fixture")
        for module in CompiledTextRegistration.all {
            func adapter(_ revision: String) -> WorkflowModelAdapter {
                .init(kind: .text, modelRevision: module.revision, operationID: module.operation,
                      title: module.title, backendID: module.backendID, textCapability: module.capability,
                      validateModel: { .init(directory: $0, revision: revision) })
            }
            await #expect(throws: WorkflowIssue.self) {
                try await adapter("different").validateModel(root)
            }
            let exact = adapter(module.revision)
            if module.offered {
                let reference = try await exact.validateModel(root)
                #expect(reference.revision == module.revision)
            } else {
                await #expect(throws: WorkflowIssue.self) { try await exact.validateModel(root) }
            }
        }
    }
}
