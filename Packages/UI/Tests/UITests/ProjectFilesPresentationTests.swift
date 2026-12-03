import DInference
import Foundation
import Testing
@testable import DWorkbench
@testable import UI

private actor FilePresentationNoInferenceEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw WorkflowIssue("File presentation fixture does not execute inference.")
    }
}

@Suite("Project file status presentation")
struct ProjectFilesPresentationTests {
    @Test(arguments: [AssetRelocationResult.Outcome.ambiguous, .cancelled])
    @MainActor func technicalDisclosureRetainsResultDiagnostic(_ outcome: AssetRelocationResult.Outcome) {
        let failure = AssetFileOperationFailure(.checkFailed, diagnostic: "Fixture diagnostic")
        let result = AssetRelocationResult(id: UUID(), matched: false, message: "Other raw status", outcome: outcome,
            sourcePath: "/fixture/source.txt", failure: failure)
        let language = UILanguageStore(preferredLanguages: ["en"])
        let presentation = ProjectFilesMessage.result(result)
        #expect(presentation.diagnostic == nil)
        #expect(!presentation.text(language).contains(failure.diagnostic))
        #expect(presentation.resultDetails(result, language: language).components(separatedBy: "\n") ==
            [result.id.uuidString, failure.diagnostic, "/fixture/source.txt"])
    }

    @Test @MainActor func wrappedFileFailureKeepsStageAndActualUnderlyingCause() throws {
        let failure = AssetFileOperationFailure(.checkFailed, stage: .writtenCommit,
            destination: URL(fileURLWithPath: "/fixture/published.png"), diagnostic: "private original",
            cause: ProjectStoreError.io("private I/O text", presentationCode: "project.failure.systemError", arguments: ["systemCode": "28"]))
        let message = ProjectFilesMessage.failure(failure)
        #expect(message.key == "files.error.copyCommit")
        #expect(message.diagnostic?.contains("project.failure.systemError") == true)
        #expect(message.diagnostic?.contains("28") == true)
        #expect(message.diagnostic?.contains("writtenCommit") == true)
        #expect(message.diagnostic?.contains("private original") == false)
        let external = AssetFileOperationFailure(.authorization, diagnostic: "private external",
            cause: NSError(domain: NSPOSIXErrorDomain, code: 13))
        let detail = ProjectFilesMessage.failure(external).diagnostic ?? ""
        #expect(detail.contains(NSPOSIXErrorDomain) && detail.contains("13"))
    }

    @Test @MainActor func typedMessagesKeepOperationStageAndUserNamesAcrossLanguages() throws {
        #expect(AssetFileOperationFailure.classify(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)) == .missing)
        #expect(AssetFileOperationFailure.classify(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)) == .missing)
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale])
            let backup = ProjectFilesMessage.failure(ProjectBackupError.insufficientSpace, operation: .backup)
            let restore = ProjectFilesMessage.failure(ProjectBackupError.insufficientSpace, operation: .restore)
            #expect(backup.key == "files.error.backupSpace" && restore.key == "files.error.restoreSpace")
            #expect(backup.text(language) != restore.text(language))
            let damaged = ProjectFilesMessage.failure(ProjectBackupError.invalidPackage("incomplete backup requires opt-in"), operation: .restore)
            #expect(damaged.key == "files.error.invalidBackup")
            #expect(ProjectFilesMessage.failure(ProjectBackupError.invalidPackage("anything"), operation: .backup).key == "files.error.invalidBackupInput")
            let written = ProjectFilesMessage.failure(ProjectBackupError.posix(.init(operation: "sync", code: 28, published: true, existingBackup: false)), operation: .backup)
            #expect(written.key == "files.error.writtenSync")
            let existing = ProjectFilesMessage.failure(ProjectBackupError.posix(.init(operation: "read", code: 28, published: false, existingBackup: true)), operation: .restore)
            #expect(existing.key == "files.error.existingBackup")
            let mismatch = ProjectFilesMessage.failure(AssetFileOperationFailure(.contentMismatch, diagnostic: "arbitrary diagnostic"), operation: .relink)
            #expect(mismatch.key == "files.error.relinkMismatch")
            #expect(ProjectFilesMessage.failure(ProjectStoreError.externalModification).key == "files.error.projectChanged")
            let nodeID = UUID()
            let use = AssetKnownUse(id: "legacy-id-with-label", kind: .graph, title: "原名 Original", detail: "raw Branch then and UUID", graphID: nil, nodeID: nil, assetID: nil,
                displayName: "原名 Original", path: [.branchTrue, .mapBody, .node("用户名称 User", nodeID)], referenceID: "graph:fixed")
            #expect(ProjectFilesMessage.useTitle(use, language: language) == "原名 Original")
            let summary = ProjectFilesMessage.useSummary(use, language: language)
            #expect(summary.contains("用户名称 User"))
            #expect(!summary.contains("Branch then") && !summary.contains("UUID"))
            #expect(!summary.contains(workflowText(language, "files.use.mapBody")))
            #expect(ProjectFilesMessage.usePath(use, language: language).contains(workflowText(language, "files.use.mapBody")))
            let details = ProjectFilesMessage.useDetails(use, language: language)
            #expect(details.contains("graph:fixed") && details.contains("原名 Original"))
            #expect(details.contains((locale == "en" ? "Node" : "节点") + " 用户名称 User (" + nodeID.uuidString + ")"))
            #expect(!details.contains(use.id) && !details.contains(use.detail))
            let unnamed = AssetKnownUse(id: "asset:fixed", kind: .derivedAsset, title: UUID().uuidString, detail: "raw", graphID: nil, nodeID: nil, assetID: nil)
            #expect(ProjectFilesMessage.useTitle(unnamed, language: language) == workflowText(language, "files.use.derived"))
            #expect(ProjectFilesMessage.useDetails(unnamed, language: language).components(separatedBy: "\n") ==
                [unnamed.id, workflowText(language, "files.use.derived")])
            let result = AssetRelocationResult(id: UUID(), matched: false, message: "private diagnostic", outcome: .noMatch, assetName: "Same.txt")
            #expect(!ProjectFilesMessage.result(result).text(language).contains("private diagnostic"))
            #expect(workflowText(language, "files.move.help").contains(locale == "en" ? "will not be deleted" : "不会删除"))
        }
    }

    @Test func missingReferenceStaysMissingAndPartialResultStaysPartial() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("file-presentation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("fixed source".utf8).write(to: source)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Work.dproject"), name: "Work")
        let published = try await store.importWorkflowMediaFile(at: source, mode: .reference)
        let initial = try await store.assetLocationOverview(published.asset.id)
        #expect(ProjectFilesPresentation.selectedStatus(initial) == .verified)
        try FileManager.default.removeItem(at: source)
        let missing = try await store.assetLocationOverview(published.asset.id, deep: true)
        #expect(ProjectFilesPresentation.selectedStatus(missing) == .missing)
        let summary = try await store.projectFileOverview()
        #expect(summary.libraryAvailability.reduce(0) { $0 + $1.missing } == 1)
        #expect(summary.libraryAvailability.reduce(0) { $0 + $1.offline + $1.needsAuthorization } == 0)
        let results = try await store.collectProjectMedia()
        #expect(!ProjectFilesPresentation.allSucceeded(results))
        #expect(results.first?.failure?.issue == .missing)
        #expect(results.first?.failure?.diagnostic.contains("NSCocoaErrorDomain") == true)
        try await store.close()
    }

    @Test @MainActor func cancelledOperationRefreshesCommittedExternalPreviewsWithoutDiskError() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("file-cancel-refresh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsName = "D.FileCancel." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: settingsName))
        defer { settings.removePersistentDomain(forName: settingsName) }
        let engine = FilePresentationNoInferenceEngine()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "files.none",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        await owner.createProject(at: root.appendingPathComponent("Work.dproject"))
        let store = try #require(owner.currentStore)
        let instanceID = try #require(owner.manifest?.effectiveInstanceID)
        let firstSource = root.appendingPathComponent("first.txt")
        let secondSource = root.appendingPathComponent("second.txt")
        try Data("first external".utf8).write(to: firstSource)
        try Data("second external".utf8).write(to: secondSource)
        let first = try await store.importWorkflowMediaFile(at: firstSource, mode: .reference)
        await owner.refreshAfterFileOperation(store: store, instanceID: instanceID)
        #expect(owner.assetURLs[first.asset.id] != nil)
        let cancelledRefresh = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await owner.refreshAfterFileOperation(store: store, instanceID: instanceID)
        }
        await cancelledRefresh.value
        #expect(owner.assetURLs[first.asset.id] != nil)
        #expect(owner.errorMessage == nil)
        var displayedIDs: Set<UUID> = []
        let job = Task { @MainActor in
            let second = try await store.importWorkflowMediaFile(at: secondSource, mode: .reference)
            withUnsafeCurrentTask { $0?.cancel() }
            await ProjectFilesPresentation.refreshAfterOperation(store: store, instanceID: instanceID,
                onContentsChanged: { changedStore, changedInstance, refreshMedia in
                    await owner.refreshAfterFileOperation(store: changedStore, instanceID: changedInstance,
                        refreshMedia: refreshMedia)
                }, refreshOverview: {
                    let overview = try? await store.projectFileOverview(deep: false)
                    displayedIDs = Set(overview?.assets.map(\.asset.id) ?? [])
                })
            return second.asset.id
        }
        let secondID = try await job.value
        #expect(owner.manifest?.assets.contains(where: { $0.id == secondID }) == true)
        #expect(owner.assetURLs[first.asset.id] != nil)
        #expect(owner.assetURLs[secondID] != nil)
        #expect(displayedIDs == Set([first.asset.id, secondID]))
        #expect(owner.errorMessage == nil)
        try FileManager.default.removeItem(at: secondSource)
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: false)
        try await store.verifyAssetLocation(first.asset.id)
        await ProjectFilesPresentation.refreshAfterOperation(store: store, instanceID: instanceID,
            refreshMedia: false,
            onContentsChanged: { changedStore, changedInstance, refreshMedia in
                await owner.refreshAfterFileOperation(store: changedStore, instanceID: changedInstance,
                    refreshMedia: refreshMedia)
            }, refreshOverview: {})
        #expect(owner.manifest?.revision == (await store.snapshot()).revision)
        #expect(owner.errorMessage == nil)
        await owner.closeProject()
    }

    @Test @MainActor func manualBackupFlushesCanvasAndQuickAndRejectsFailedOrStaleSave() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("file-backup-drafts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsName = "D.FileBackup." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: settingsName))
        defer { settings.removePersistentDomain(forName: settingsName) }
        let engine = FilePresentationNoInferenceEngine()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "files.none",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        await owner.createProject(at: root.appendingPathComponent("Work.dproject"))
        await owner.openWorkflow()
        let store = try #require(owner.currentStore)
        let instanceID = try #require(owner.manifest?.effectiveInstanceID)
        let controller = try #require(owner.workflow)
        controller.addBlankGraph()
        controller.addNode(operationID: "d.text.input")
        let nodeID = try #require(controller.graph?.nodes.first?.id)
        controller.setParameter(nodeID: nodeID, key: "text", value: .text("new unsaved canvas edit"))
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("Models"))
        let quick = QuickGenerationController(store: store) { throw WorkflowIssue("No inference in backup fixture") }
        await quick.load()
        quick.select(operationID: "d.model.language", modelID: "test-model")
        let draftID = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("new unsaved quick edit"), draftID: draftID)
        let backup = root.appendingPathComponent("Good.dbackup")
        let receipt = try await ProjectFilesPresentation.createBackup(at: backup, store: store,
            instanceID: instanceID, modelLibrary: library, models: [], allowIncomplete: false,
            isActive: { owner.currentStore === store && owner.manifest?.effectiveInstanceID == instanceID },
            saveDrafts: { captured, id in
                try await owner.saveWorkflowForBackup(store: captured, instanceID: id)
                try await quick.flush()
            })
        #expect(receipt.complete)
        let restoredURL = root.appendingPathComponent("Restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        let archive = try #require(try await restored.workflowState().archive)
        #expect(archive.graphs.first?.nodes.first?.parameters["text"] == .text("new unsaved canvas edit"))
        let quickState = try await restored.quickCreationState()
        #expect(quickState.drafts.first(where: { $0.id == draftID })?.node.parameters["task"] == .text("new unsaved quick edit"))
        try await restored.close()

        let cancelledURL = root.appendingPathComponent("Cancelled.dbackup")
        let cancelledJob = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProjectFilesPresentation.createBackup(at: cancelledURL, store: store,
                instanceID: instanceID, modelLibrary: library, models: [], allowIncomplete: false,
                isActive: { owner.currentStore === store && owner.manifest?.effectiveInstanceID == instanceID },
                saveDrafts: { captured, id in try await owner.saveWorkflowForBackup(store: captured, instanceID: id) })
        }
        do { _ = try await cancelledJob.value; Issue.record("Cancelled backup must not be created") }
        catch is CancellationError {}
        #expect(!FileManager.default.fileExists(atPath: cancelledURL.path))

        controller.setParameter(nodeID: nodeID, key: "text", value: .text("must not back up"))
        controller.beforeHistorySave = { throw WorkflowIssue("controlled save failure") }
        let failedURL = root.appendingPathComponent("Failed.dbackup")
        do {
            _ = try await ProjectFilesPresentation.createBackup(at: failedURL, store: store,
                instanceID: instanceID, modelLibrary: library, models: [], allowIncomplete: false,
                isActive: { owner.currentStore === store && owner.manifest?.effectiveInstanceID == instanceID },
                saveDrafts: { captured, id in try await owner.saveWorkflowForBackup(store: captured, instanceID: id) })
            Issue.record("Failed canvas save must block backup")
        } catch {}
        #expect(!FileManager.default.fileExists(atPath: failedURL.path))
        controller.beforeHistorySave = {}
        try await controller.saveExplicitEdits()
        let otherURL = root.appendingPathComponent("Other.dproject")
        let staleURL = root.appendingPathComponent("Stale.dbackup")
        do {
            _ = try await ProjectFilesPresentation.createBackup(at: staleURL, store: store,
                instanceID: instanceID, modelLibrary: library, models: [], allowIncomplete: true,
                isActive: { owner.currentStore === store && owner.manifest?.effectiveInstanceID == instanceID },
                saveDrafts: { captured, id in
                    try await owner.saveWorkflowForBackup(store: captured, instanceID: id)
                    await owner.closeProject()
                    await owner.createProject(at: otherURL)
                })
            Issue.record("Stale instance must block backup")
        } catch {}
        #expect(owner.currentStore !== store)
        #expect(!FileManager.default.fileExists(atPath: staleURL.path))
        await owner.closeProject()
    }
}

extension ProjectFilesPresentationTests {
    @MainActor @Test func projectFailureUsesSavedCauseAndStructuredDetailsInEitherLanguage() throws {
        let error = ProjectStoreError.invalidProject("private owned raw sentence", presentationCode: "project.failure.unsupportedSchema", arguments: ["version": "99"])
        let value = ProjectFilesMessage.failure(error)
        #expect(value.key == "project.failure.unsupportedSchema")
        #expect(value.diagnostic?.contains("version: 99") == true)
        #expect(value.diagnostic?.contains("private owned") == false)
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            #expect(value.text(language).contains("99"))
            #expect(!value.text(language).contains("private owned"))
        }
        let published = ProjectFilesMessage.failure(ProjectBackupError.posix(.init(operation: "sync", code: 28, published: true, existingBackup: false)))
        #expect(published.key == "files.error.writtenSync")
        #expect(published.diagnostic?.contains("published: true") == true)
        #expect(published.diagnostic?.contains("systemCode: 28") == true)
        #expect(published.diagnostic?.contains("operation: sync") == true)
    }
}
