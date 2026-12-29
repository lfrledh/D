import DTestSupport
import AppKit
import SwiftUI
import Foundation
import DInference
import CryptoKit
import Darwin
import Observation
import Synchronization
import Testing
@testable import DWorkbench
@testable import UI

@Suite @MainActor
struct ModelLibraryPresentationTests {
    @Test func rc01WorkbenchShowsIndexIssueBeforeRefreshAndAfterClearingErrors() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let fresh = try await ModelLibrary(workbenchStateDirectory: root)
            #expect(fresh.indexFailure == nil)
            try await fresh.shutdown()
        }
        let index = root.appendingPathComponent("index.json")
        let bytes = Data(#"{"schemaVersion":99,"records":"future-format"}"#.utf8)
        try bytes.write(to: index)
        let library = try await ModelLibrary(workbenchStateDirectory: root)
        let model = ModelLibraryModel(library: library)
        #expect(model.indexIssue?.code == "model.library.indexNewer")
        #expect(!model.canChooseRoot && !model.canChangeDownloadCredential)
        model.requestAcquisition()
        #expect(model.isPresented && model.acquisitionRequest == nil)
        #expect(model.beginLocalInspection() == nil)
        await model.refresh(checkFiles: true)
        model.clearError()
        #expect(model.indexIssue?.code == "model.library.indexNewer")
        #expect(model.storageStatus?.downloadURL == nil)
        try await library.shutdown()
        #expect(try Data(contentsOf: index) == bytes)
    }

    @Test func r52StorageRefreshesOnEmptyLibraryDisconnect() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"))
        let model = ModelLibraryModel(library: library)
        #expect(model.storageStatus == nil)
        await model.refresh()
        #expect(model.storageStatus?.state == .unconfigured)
        #expect(await model.configureRoot(at: directory))
        #expect(model.rootURL?.path == directory.path)
        #expect(model.storageStatus?.connectedRootID == model.snapshot?.connectedRootID)
        let moved = root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: directory, to: moved)
        await model.volumeChanged(root)
        #expect(model.storageStatus?.state == .disconnected)
        #expect(model.storageStatus?.downloadURL == nil && model.storageStatus?.availableBytes == nil)
        #expect(model.snapshot?.connectedRootID == nil)
        try FileManager.default.moveItem(at: moved, to: directory)
        #expect(await model.configureRoot(at: directory))
        #expect(model.storageStatus?.state == .connected)
        try await library.shutdown()
    }

    @Test func foreignRootRecoveryIsScopedWithoutWritingToOtherLibrary() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let owner = try await ModelLibrary(stateDirectory: root.appendingPathComponent("one"))
        let guest = try await ModelLibrary(stateDirectory: root.appendingPathComponent("two"))
        try await owner.configureRoot(at: directory)
        let marker = directory.appendingPathComponent(".d-model-library/owner.json")
        let before = try Data(contentsOf: marker)
        let id = try #require(await owner.snapshot().connectedRootID)
        try await owner.configureRoot(at: directory)
        await #expect(throws: ModelLibraryError.self) {
            try await owner.enqueueDownloads([], expectedRoot: id)
        }
        let model = ModelLibraryModel(library: guest)
        await model.refresh()
        #expect(await model.configureRoot(at: directory) == false)
        let failure = try #require(model.recovery)
        #expect(failure.key == "model.failure.otherLibraryLocation")
        #expect(failure.recommended && failure.action == .chooseRoot)
        #expect(failure.actions.map(\.id) == [.chooseRoot, .reuseLibrary])
        #expect(failure.actions.filter(\.recommended).count == 1)
        for code in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [code])
            #expect(!language.text(failure.key, fallback: "").isEmpty)
            #expect(!language.text(failure.summaryKey, fallback: "").isEmpty)
            for action in failure.actions { #expect(!language.text(action.titleKey, fallback: "").isEmpty) }
        }
        model.clearError()
        await model.recover(failure)
        #expect(await model.recover(failure, action: .reuseLibrary) == nil)
        #expect(model.snapshot?.connectedRootID == nil)
        #expect(await guest.snapshot().downloads.isEmpty)
        #expect(try Data(contentsOf: marker) == before)
        try await guest.shutdown()
        try await owner.shutdown()
    }

    @Test func insufficientSpaceReportsTotalRequirementAndSafeDiagnostic() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("SpacePresentation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let model = ModelLibraryModel(library: library)
        let failure = ModelLibraryError.insufficientSpace(required: 4096, available: 1024)
        model.report(failure, context: "context must not be used as identity")
        #expect(model.errorMessage == workflowText(nil, "modelRecovery.spaceDetails", arguments: model.errorArguments))
        #expect(model.errorCode == "modelManagement.insufficientSpace")
        #expect(model.recovery?.action == .chooseRoot)
        #expect(model.recovery?.diagnostic.contains("ModelLibraryError") == true)
        #expect(model.errorArguments == ["required": ModelLibraryModel.formatBytes(4096), "available": ModelLibraryModel.formatBytes(1024)])
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"]), en = UILanguageStore(preferredLanguages: ["en"])
        let key = try #require(model.errorCode)
        #expect(workflowText(zh, key, arguments: model.errorArguments) != workflowText(en, key, arguments: model.errorArguments))
        model.errorMessage = "unrelated diagnostic"
        #expect(model.errorCode == nil && model.errorArguments.isEmpty)
        try await library.shutdown()
    }

    @Test func memoryRefreshPreservesPresentationWhileRealChangesStillPublish() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("LibraryPresentation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"))
        let model = ModelLibraryModel(library: library)
        await model.refresh()

        model.presentSelection(identity: "pitch:exact") { _ in }
        #expect(model.permitsSelection(identity: "pitch:exact"))
        #expect(!model.permitsSelection(identity: "pitch:other") && !model.permitsSelection(identity: nil))
        model.presentManagement()
        #expect(model.selectionIdentity == nil && model.selectionAction == nil)
        #expect(model.permitsSelection(identity: "text:other"))

        let idleChange = Mutex(false)
        withObservationTracking { _ = model.snapshot } onChange: { idleChange.withLock { $0 = true } }
        await model.refresh()
        await model.refresh()
        #expect(!idleChange.withLock { $0 }, "Unchanged memory refresh must not rebuild an open native menu")

        let location = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let realChange = Mutex(false)
        withObservationTracking { _ = model.snapshot } onChange: { realChange.withLock { $0 = true } }
        await model.configureRoot(at: location)
        #expect(model.errorMessage == nil)
        #expect(realChange.withLock { $0 })
        #expect(model.rootURL?.resolvingSymlinksInPath().path == location.resolvingSymlinksInPath().path)

        let settledChange = Mutex(false)
        withObservationTracking { _ = model.snapshot } onChange: { settledChange.withLock { $0 = true } }
        await model.refresh()
        #expect(!settledChange.withLock { $0 })
    }
}


actor PresentationTransfer: ModelRangeTransport {
    var started = false, count = 0
    private var released = false
    private var failNext = false
    func failOnce() { failNext = true }
    var continuation: CheckedContinuation<Void, Never>?
    func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
        count += 1; started = true
        if failNext { failNext = false; throw ModelLibraryError.download("isolated transfer failure") }
        if !released { await withCheckedContinuation { continuation = $0 } }
        let data = Data(repeating: 0x41, count: Int(range.end - range.start + 1))
        try ModelDirectory.write(data, to: descriptor)
        guard fsync(descriptor) == 0 else { throw ModelLibraryError.storage("Fixture fsync failed") }
    }
    func open() { released = true; continuation?.resume(); continuation = nil }
}

// DDM finite independent review regression — no window, file panel or credentials.
extension ModelLibraryPresentationTests {
    @Test(arguments: ["queued", "paused", "cancelled", "cleared"])
    func independentReviewWaitingRecordsDoNotBlockRecoveryControls(phase: String) async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("ManagerRecovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096)
        let transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: "recovery-presentation", title: "Recovery fixture",
            repository: "fixture/recovery", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"),
            catalog: [entry], transport: transfer)
        try await library.configureRoot(at: root)
        try await library.pauseQueue()
        let task = try await library.enqueueDownloads([entry.id])[0]
        if phase == "paused" { try await library.pauseDownload(task.id) }
        if phase == "cancelled" || phase == "cleared" { try await library.cancelDownload(task.id) }
        if phase == "cleared" { try await library.clearDownloadHistory([task.id]) }
        let model = ModelLibraryModel(library: library)
        await model.refresh()
        #expect(model.snapshot?.queueState == .paused)
        #expect(!model.hasActiveWork)
        #expect(model.activityCount == 0)
        #expect(model.canChooseRoot)
        #expect(model.canChangeDownloadCredential)
        #expect(await transfer.count == 0)
        // The row remains a managed partial resource, not an invisible orphan.
        #expect(model.snapshot?.resources.first?.id == task.resourceID)
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {
    @Test(arguments: [ModelInstallationState.downloading, .verifying, .publishing, .pausing, .queued])
    func finiteReviewProductionActivityProjectionCountsOwnedResourcesOnce(phase: ModelInstallationState) {
        let id = ModelID()
        let record = ModelRecord(id: id, catalogID: "fixture", revision: "fixture", storage: .managed,
            state: phase, availability: .available, downloadedBytes: 0, totalBytes: 1, error: nil,
            directory: nil, activeLeaseCount: 0, registrationState: .unregistered)
        var task = ModelDownloadTask(resourceID: .init(rawValue: id.rawValue), catalogID: "fixture", recipeIdentity: "fixture", postAction: .filesOnly)
        task.state = .downloading
        let snapshot = ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [], records: [record],
            downloadCredentialConnected: false, copyProgress: nil, downloads: [task])
        #expect(ModelLibraryModel.activityCount(in: snapshot) == 1)
        var taskOnly = snapshot; taskOnly.downloads = [task, task]
        #expect(ModelLibraryModel.activityCount(in: taskOnly) == 1)
        let recordOnly = ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [], records: [record], downloadCredentialConnected: false, copyProgress: nil)
        #expect(ModelLibraryModel.activityCount(in: recordOnly) == (phase == .queued ? 0 : 1))
        let copying = ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [], records: [], downloadCredentialConnected: false,
            copyProgress: .init(sourceID: id, copiedBytes: 0, totalBytes: 1))
        #expect(ModelLibraryModel.activityCount(in: copying) == 1)
        #expect(ModelLibraryModel.activityCount(in: nil) == 0)
    }
}


actor NodeBindingGate {
    var continuation: CheckedContinuation<Void, Never>?
    var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func open() { released = true; continuation?.resume(); continuation = nil }
}

actor PreparationNoInference: InferenceEngine {
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1; throw DIssue("Fixture must not infer")
    }
}


extension ModelLibraryPresentationTests {
    struct RecoveryTransfer: ModelRangeTransport {
        let denied: Bool
        func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
            if denied {
                throw DIssue("Synthetic HTTP refusal", code: "model.failure.sourceAccessDenied",
                                    arguments: ["status": "403"])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
    }

}

// QUALITY-CLOSEOUT-20261026: event-driven ownership, no manager lifetime timer.
extension ModelLibraryPresentationTests {
    @Test func idleObservationAndRepeatedOpenDoNotScanOrProjectPeriodically() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("QualityIdle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let model = ModelLibraryModel(library: library)
        model.start(); model.start(); defer { model.stop() }
        for _ in 0..<500 { if model.snapshot != nil { break }; await Task.yield() }
        #expect(model.snapshot != nil)
        #expect(await library.observationCount == 1)
        model.isPresented = true
        await model.refresh(checkFiles: true)
        let checks = await library.availabilityCheckCount
        let publications = await library.statePublicationCount
        let projections = model.preparationProjectionCount
        try await Task.sleep(for: .milliseconds(900))
        model.isPresented = false
        try await Task.sleep(for: .milliseconds(900))
        #expect(await library.availabilityCheckCount == checks)
        #expect(await library.statePublicationCount == publications)
        #expect(model.preparationProjectionCount == projections)
        model.stop()
        for _ in 0..<500 { if await library.observationCount == 0 { break }; await Task.yield() }
        #expect(await library.observationCount == 0)
        model.start()
        for _ in 0..<500 { if await library.observationCount == 1 { break }; await Task.yield() }
        #expect(await library.observationCount == 1)
        try await library.shutdown()
    }

}


extension ModelLibraryPresentationTests {
    @Test func destroyingIdlePresentationReleasesSubscriptionWithoutAnotherEvent() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("QualityLifetime-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        var model: ModelLibraryModel? = ModelLibraryModel(library: library)
        weak var weakModel = model
        model?.start()
        for _ in 0..<500 { if model?.snapshot != nil { break }; await Task.yield() }
        #expect(await library.observationCount == 1)
        model = nil
        for _ in 0..<500 { if await library.observationCount == 0 { break }; await Task.yield() }
        #expect(weakModel == nil)
        #expect(await library.observationCount == 0)
        try await library.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    @Test(arguments: [false, true])
    func missingTokenizerResourceButtonQueuesExactResourceWithoutResumingAll(clearHistory: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("TokenizerCommand-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(ModelCatalog.entries().first { $0.id == "wan21-t2v-1.3b-bf16" })
        let old = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
            files: Array(entry.files.prefix(3)), workflowProfileID: entry.workflowProfileID,
            workflowIdentity: entry.workflowIdentity, preparation: entry.preparation)
        let transfer = PresentationTransfer()
        var previous: ModelLibrary? = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"),
            catalog: [old], transport: transfer, availableBytesOverride: UInt64.max)
        try await previous!.configureRoot(at: root)
        let task = try await previous!.enqueueDownloads([old.id], postAction: .register, startIfIdle: false)[0]
        try await previous!.cancelDownload(task.id)
        if clearHistory { try await previous!.clearDownloadHistory([task.id]) }
        try await previous!.shutdown(); previous = nil
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"),
            catalog: [entry], transport: transfer, availableBytesOverride: UInt64.max)
        let model = ModelLibraryModel(library: library)
        await model.refresh()
        let resource = try #require(model.snapshot?.resources.first)
        #expect(resource.control.requiresTokenizerUpgrade == true)
        await model.continueResource(resource)
        #expect(model.errorMessage == nil)
        let queued = try #require(model.snapshot?.downloads.last)
        #expect(queued.resourceID == task.resourceID && queued.state == .queued)
        #expect(queued.postAction == (clearHistory ? .filesOnly : .register))
        await model.continueResource(resource)
        #expect(model.errorCode == "model.failure.downloadTaskChanged")
        #expect(model.snapshot?.downloads.last == queued)
        let requests = await transfer.count
        #expect(!model.queueIsRunning && requests == 0)
        try await library.shutdown()
    }
}











actor LocalInspectionGate {
    private var started = false
    private(set) var sawCancellation = false
    private var ready: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func wait() async {
        started = true; ready?.resume(); ready = nil
        await withCheckedContinuation { release = $0 }
        sawCancellation = Task.isCancelled
    }
    func waitForStart() async { if !started { await withCheckedContinuation { ready = $0 } } }
    func open() { release?.resume(); release = nil }
}



extension ModelLibraryPresentationTests {
    @Test func nestedModelFailureChangesLanguageWithoutLosingCauseArguments() {
        let failure = ModelLibraryError.storage("保存状态文件：raw errno", presentationCode: "model.fileFailure.saveState", arguments: ["systemCode": "28"])
        let arguments = DIssue.causeArguments(for: failure)
        let en = UILanguageStore(preferredLanguages: ["en"]), zh = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let english = workflowText(en, "model.failure.queueStateSaveFailed", arguments: arguments)
        let chinese = workflowText(zh, "model.failure.queueStateSaveFailed", arguments: arguments)
        #expect(english.contains("Save the state file: 28") && !english.contains("model.fileFailure"))
        #expect(chinese.contains("保存状态文件：28") && !chinese.contains("model.fileFailure"))
        #expect(arguments == ["causeCode": "model.fileFailure.saveState", "cause.systemCode": "28"])
    }
}

extension ModelLibraryPresentationTests {
    @Test func fileUseFollowsProvenanceRatherThanExecutionRole() throws {
        let cases: [(ModelStorageKind, ModelResourceOrigin, ModelFileUse)] = [
            (.external, .local, .original),
            (.external, .prepared, .copy),
            (.external, .download, .copy),
            (.external, .legacy, .unrecorded),
            (.managed, .local, .copy),
            (.managed, .prepared, .copy),
            (.managed, .download, .copy),
            (.managed, .legacy, .copy),
        ]
        for (storage, origin, expected) in cases {
            for role in [ModelResourceRole.original, .execution] {
                let record = ModelRecord(id: ModelID(), catalogID: "prepared-file-use", revision: "exact-model",
                    storage: storage, state: .installed, availability: .available,
                    downloadedBytes: 1, totalBytes: 1, error: nil, directory: nil,
                    activeLeaseCount: 0, registrationState: .registered)
                var control = ModelResourceControl(fileState: .verified, origin: origin)
                control.role = role
                // An execution package selected in place is still the user's original;
                // a generated package remains a copy even when its location is external.
                #expect(ModelResource(record: record, control: control).fileUse == expected)
                let savedRecord = try JSONEncoder().encode(record)
                let savedControl = try JSONEncoder().encode(control)
                let reopened = ModelResource(
                    record: try JSONDecoder().decode(ModelRecord.self, from: savedRecord),
                    control: try JSONDecoder().decode(ModelResourceControl.self, from: savedControl))
                #expect(reopened.fileUse == expected)
                #expect(reopened.record == record && reopened.control == control)
            }
        }
    }
}





extension ModelLibraryPresentationTests {
    @Test func recoveryDropsFreeTextAndScopesActionsToTheirOriginalRequest() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("RecoveryCodes-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let language = UILanguageStore(preferredLanguages: ["en"])
        let model = ModelLibraryModel(library: library, language: language)
        await model.refresh()
        let secret = "/Users/private/project?token=hf_test_secret"
        let arguments = ["originalDiagnostic": secret, "path": secret, "cause": secret,
                         "cause.originalDiagnostic": secret, "causeCode": secret, "status": "403"]
        model.requestAcquisition()
        model.report(DIssue(secret, code: "model.failure.sourceAccessDenied", arguments: arguments), context: secret)
        let auth = try #require(model.recovery)
        #expect(auth.actions.map(\.id) == [.chooseCredential] && auth.recommended)
        #expect(auth.arguments == ["status": "403"])
        #expect(model.errorMessage?.contains(secret) == false)
        let en = workflowText(language, auth.summaryKey, arguments: auth.arguments)
        try language.select("zh-Hans")
        #expect(en != workflowText(language, auth.summaryKey, arguments: auth.arguments))
        #expect(model.recovery == auth)
        model.acquisitionRequest = nil
        try #require(model.recovery?.actions.isEmpty == true)
        await model.recover(auth)
        #expect(!model.isChoosingLocation && !model.downloadCredentialConnected)
        let cases: [(String, ModelLibraryModel.FailureContext)] = [
            ("project.failure.collectionRequestIdentityMismatch", .collection),
            ("project.failure.alreadyExists", .save),
            ("model.failure.modelDigestMismatch", .model),
            ("model.failure.queueStateSaveFailed", .model),
            ("model.failure.libraryUsedByAnotherApp", .model)
        ]
        for (key, context) in cases {
            let failure = try #require(ModelLibraryModel.failure(DIssue(secret, code: key, arguments: arguments), context: context))
            #expect(failure.key == key && failure.actions.isEmpty)
            #expect(!failure.diagnostic.contains(secret) && !failure.arguments.values.contains(secret))
            for locale in ["en", "zh-Hans"] {
                try language.select(locale)
                let text = language.text(failure.summaryKey, fallback: "", arguments: failure.arguments)
                #expect(!text.isEmpty && !text.contains(secret) && !text.contains("{"))
            }
        }
        let unknown = ModelLibraryModel.failure(code: secret, arguments: arguments, context: .collection)
        #expect(unknown.key == "modelRecovery.collect" && !unknown.diagnostic.contains(secret))
        #expect(ModelLibraryModel.failure(CancellationError()) == nil)
        #expect(ModelLibraryModel.failure(CocoaError(.userCancelled)) == nil)
        #expect(ModelLibraryModel.failure(CocoaError(.fileWriteOutOfSpace), context: .save)?.key == "modelRecovery.space")
        #expect(await library.snapshot().downloads.isEmpty)
        try await library.shutdown()
    }

    // Selecting another folder supersedes the first offer even when inspection
    // fails. No previous confirmation may register files after that change.
    @Test func r5ReuseOriginalSupersedesStaleOfferAndNeedsNoCopySpace() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("Reuse-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old"), source = root.appendingPathComponent("source")
        let empty = root.appendingPathComponent("empty")
        for url in [old, source, empty] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let bytes = Data("shared source".utf8)
        let file = source.appendingPathComponent("weights.bin")
        try bytes.write(to: file)
        let entry = ModelCatalogEntry(id: "reuse-ui", title: "Reuse", repository: "fixture/reuse",
            revision: String(repeating: "a", count: 40), files: [.init(path: "weights.bin",
                size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let state = root.appendingPathComponent("owner")
        let owner = try await ModelLibrary(stateDirectory: state, catalog: [entry])
        try await owner.configureRoot(at: old)
        _ = try await owner.registerExisting(at: source, catalogID: entry.id)
        try await owner.shutdown()
        let index = state.appendingPathComponent("index.json")
        let before = try Data(contentsOf: index)
        let guest = try await ModelLibrary(stateDirectory: root.appendingPathComponent("guest"),
            catalog: [entry], availableBytesOverride: 1)
        let model = ModelLibraryModel(library: guest)
        await model.refresh()
        model.requestAcquisition(catalogIDs: [entry.id])
        #expect(await model.configureRoot(at: old) == false)
        let issue = try #require(model.recovery)
        let request = try #require(await model.recover(issue, action: .reuseLibrary))
        await model.inspectReuse(request, originals: source)
        let stale = try #require(model.captureLocalSubmission())
        await model.inspectReuse(request, originals: empty)
        #expect(model.localFileChoices.isEmpty && model.localFileSelection == nil)
        await model.inspectReuse(request, originals: source)
        #expect(await model.submitLocalFiles(stale, storage: .external) == nil)
        #expect(model.records.isEmpty && model.localFileSelection?.supportsOriginal == true)
        #expect(await model.submitLocalFiles(storage: .external))
        let record = try #require(model.records.first)
        #expect(record.storage == .external && model.rootURL == nil)
        let canonical = try ModelDirectory.canonicalURL(source)
        #expect(try await guest.resolve(record.id).directory.path == canonical.path)
        #expect(model.snapshot?.downloads.isEmpty == true)
        #expect(try Data(contentsOf: index) == before)
        #expect(try Data(contentsOf: file) == bytes)
        try await guest.shutdown()
    }

    @Test(arguments: [false, true])
    func conflictOpensReadOnlyInspectionAndPricesIndependentCopy(lowSpace: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("Reuse-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), old = root.appendingPathComponent("old")
        let destination = root.appendingPathComponent("destination"), ownerState = root.appendingPathComponent("owner")
        for url in [source, old, destination] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let bytes = Data("independent library bytes".utf8)
        let file = "weights.bin"
        try bytes.write(to: source.appendingPathComponent(file))
        let entry = ModelCatalogEntry(id: "reuse-ui", title: "Reuse", repository: "fixture/reuse",
            revision: String(repeating: "a", count: 40),
            files: [.init(path: file, size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let owner = try await ModelLibrary(stateDirectory: ownerState, catalog: [entry])
        try await owner.configureRoot(at: old)
        let original = try await owner.registerExisting(at: source, catalogID: entry.id)
        let managed = try await owner.copyExistingToLibrary(original)
        let mismatch = ModelCatalogEntry(id: "mismatch", title: "Mismatch", repository: entry.repository,
            revision: entry.revision, files: [.init(path: file, size: UInt64(bytes.count), sha256: String(repeating: "0", count: 64))])
        let conversion = ModelCatalogEntry(id: "convert", title: "Conversion", repository: entry.repository,
            revision: entry.revision, files: entry.files, preparation: .required)
        let guest = try await ModelLibrary(stateDirectory: root.appendingPathComponent("guest"),
                                           catalog: [entry, mismatch, conversion], availableBytesOverride: lowSpace ? 1 : nil)
        let model = ModelLibraryModel(library: guest)
        await model.refresh()
        model.requestAcquisition(catalogIDs: [entry.id])
        func begin() async throws -> ModelLibraryModel.ReuseRequest {
            let configured = await model.configureRoot(at: old)
            #expect(!configured)
            let issue = try #require(model.recovery)
            #expect(issue.key == "model.failure.otherLibraryLocation")
            return try #require(await model.recover(issue, action: .reuseLibrary))
        }
        let busy = try await begin()
        await model.inspectReuse(busy)
        #expect(model.errorCode == "model.failure.libraryUsedByAnotherApp" && model.localFileChoices.isEmpty)
        model.cancelReuse(busy)
        try await owner.shutdown()
        let index = ownerState.appendingPathComponent("index.json")
        let ownerIndex = try Data(contentsOf: index)
        let before = try ModelDirectory(old).entries()
        model.acquisitionRequest = nil
        model.requestAcquisition(catalogIDs: [mismatch.id])
        let corrupt = try await begin()
        await model.inspectReuse(corrupt)
        #expect(model.errorCode == "model.failure.modelDigestMismatch" && model.localFileChoices.isEmpty)
        #expect(model.errorMessage?.contains(file) == false)
        model.cancelReuse(corrupt)
        model.acquisitionRequest = nil
        model.requestAcquisition(catalogIDs: [conversion.id])
        let prepare = try await begin()
        await model.inspectReuse(prepare)
        #expect(model.errorCode == "modelManagement.local.noSupportedModel" && model.localFileChoices.isEmpty)
        await model.inspectReuse(prepare, originals: source)
        let raw = try #require(model.localFileSelection)
        #expect(raw.catalogID == conversion.id && !raw.supportsOriginal && !raw.requiresIndependentCopy)
        #expect(model.preparationBlock(for: raw) != nil)
        #expect(model.records.isEmpty && model.snapshot?.downloads.isEmpty == true)
        model.cancelReuse(prepare)
        model.acquisitionRequest = nil
        model.requestAcquisition(catalogIDs: [entry.id])
        let stale = try await begin()
        model.cancelReuse(stale)
        await model.inspectReuse(stale)
        #expect(model.localFileChoices.isEmpty)
        let inspection = try await begin()
        await model.inspectReuse(inspection)
        let selection = try #require(model.localFileSelection)
        #expect(!selection.requiresIndependentCopy && selection.supportsOriginal)
        #expect(model.records.isEmpty && model.snapshot?.downloads.isEmpty == true)
        let configured = await model.configureRoot(at: destination)
        #expect(model.snapshot?.connectedRootID != nil)
        #expect(model.rootURL?.standardizedFileURL.path == destination.standardizedFileURL.path)
        #expect(configured)
        #expect(model.isConnectedRoot(URL(fileURLWithPath: destination.path, isDirectory: true)))
        #expect(!model.isConnectedRoot(old))
        let space = try #require(await model.localFileSpace(selection))
        #expect(space.retainedBytes == entry.totalBytes && space.additionalBytes == entry.totalBytes)
        #expect(space.requiredFreeBytes == entry.totalBytes + 64 * 1024 * 1024)
        #expect(await model.submitLocalFiles(storage: .managed) == !lowSpace)
        if lowSpace {
            #expect(model.records.isEmpty && model.errorCode == "modelManagement.insufficientSpace")
            #expect(await model.submitLocalFiles(storage: .external))
            let reference = try #require(model.records.first)
            #expect(reference.storage.rawValue == "foreignLibrary" && reference.directory == selection.directory)
            #expect(reference.id != managed)
        } else {
            let copy = try #require(model.records.first)
            #expect(copy.id != managed && copy.storage == .managed)
            let repeatCost = try #require(await model.localFileSpace(selection))
            #expect(repeatCost.additionalBytes == 0 && repeatCost.requiredFreeBytes == 0)
            let repeated = try await begin()
            await model.inspectReuse(repeated)
            #expect(await model.submitLocalFiles(storage: .managed))
            #expect(model.records.map(\.id) == [copy.id])
        }
        #expect(model.snapshot?.downloads.isEmpty == true)
        #expect(try Data(contentsOf: index) == ownerIndex)
        #expect(try ModelDirectory(old).entries() == before)
        #expect(try Data(contentsOf: selection.directory.appendingPathComponent(file)) == bytes)
        try await guest.shutdown()
    }
}
