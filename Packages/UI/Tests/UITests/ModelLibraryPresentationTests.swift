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
    @Test func rc01EmptyLibraryDefersPickerUntilOwnedQueueMount() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(workbenchStateDirectory: root)
        let model = ModelLibraryModel(library: library)
        model.isPresented = true
        let stale = try #require(model.stageEmptyLibraryDownload())
        #expect(model.workspace == "downloads" && model.acquisitionRequest == nil)
        model.isPresented = false
        model.isPresented = true
        stale()
        #expect(model.acquisitionRequest == nil)
        model.workspace = "resources"
        let replaced = try #require(model.stageEmptyLibraryDownload())
        model.clearSelectionContext()
        replaced()
        #expect(model.acquisitionRequest == nil)
        model.workspace = "resources"
        let current = try #require(model.stageEmptyLibraryDownload())
        current()
        let first = try #require(model.acquisitionRequest)
        #expect(first.catalogIDs.isEmpty && first.target == nil)
        model.acquisitionRequest = nil
        current()
        #expect(model.acquisitionRequest == nil)
        try await library.shutdown()
    }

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

    @Test func rc03FolderUsageOnlyDependsOnFileRoles() {
        let direct = ModelFolderUsage(preparation: .none, sourceBytes: 150, preparedBytes: nil)
        let converted = ModelFolderUsage(preparation: .required, sourceBytes: 150, preparedBytes: 90)
        let mixed = ModelFolderUsage(preparation: .none, sourceBytes: 150, preparedBytes: 90)
        #expect(direct.copyBytes == 150 && !direct.mayNeedPreparedCopy)
        #expect(converted.copyBytes == 90 && !converted.mayNeedPreparedCopy)
        #expect(mixed.copyBytes == 240 && mixed.mayNeedPreparedCopy)
        #expect(ModelFolderUsage(preparation: .none, sourceBytes: .max, preparedBytes: 1).copyBytes == nil)
        #expect(ModelFolderUsage(preparation: .required, sourceBytes: 10, preparedBytes: nil).copyBytes == nil)
    }

    @Test func rc03FolderRowsPreferDirectFilesWithoutHidingOtherRevisions() throws {
        typealias Row = ModelLibraryModel.LocalCandidateOption
        let entries = try ModelCatalog.entries()
        func item(_ id: String, direct: Bool, revision: String = "1") -> Row {
            let key = id + "/" + revision + (direct ? "-pack" : "-raw")
            return Row(id: key, title: key, selection: ModelLocalFileSelection(
                directory: URL(fileURLWithPath: "/fixture/" + key), catalogID: id, revision: revision,
                prepared: direct, supportsOriginal: direct, estimatedBytes: 123, rootIdentity: ModelFileIdentity(stat())))
        }
        let raw = item("ltx", direct: false), ready = item("ltx", direct: true)
        let h3 = item("h3", direct: false), other = item("ltx", direct: false, revision: "2")
        let ace = item("ace", direct: true)
        let rows = ModelLibraryModel.folderRows([raw, h3, ready, other, ace])
        #expect(rows.main.map(\.id) == [ready.id, ace.id, h3.id, other.id])
        #expect(rows.others.map(\.id) == [raw.id])
        for id in ["minimax-h3-fl2va-bf16", "wan21-t2v-1.3b-bf16", "ltx-2.5-bf16"] {
            let entry = try #require(entries.first { $0.id == id })
            let bytes = try #require(entry.folderUsage.copyBytes)
            #expect(bytes > 0)
            #expect(entry.folderUsage.copyBytes == entry.additionalPreparationBytes)
        }
        let split = try #require(entries.first { $0.id == "local-ltx-2.3-dev-q8-gemma3-q4-test-v1" })
        let marker = try JSONEncoder().encode(ExternalVideoModelManifest(profile: .ltx23Q8GemmaQ4))
        #expect(split.folderUsage.copyBytes == split.totalBytes + UInt64(marker.count))
        #expect(split.totalBytes > split.files.filter { $0.path.hasPrefix("model/") }.reduce(UInt64(0)) { $0 + $1.size })
        let music = try #require(entries.first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        #expect(music.preparation == .none)
        #expect(music.folderUsage.mayNeedPreparedCopy)
        #expect(!split.folderUsage.mayNeedPreparedCopy)
        #expect(music.folderUsage.copyBytes == music.totalBytes + 16_679_782_656)
    }

    @Test func start03PickerRequiresAbsentFilesAndDownloadRoute() {
        func snapshot(_ records: [ModelRecord]) -> ModelLibrarySnapshot {
            ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [], records: records,
                                 downloadCredentialConnected: false, copyProgress: nil)
        }
        #expect(PickerModelFacts.noLocalFiles(catalogID: "matched", inventory: snapshot([])))
        #expect(!PickerModelFacts.noLocalFiles(catalogID: nil, inventory: snapshot([])))
        var original = ModelRecord(id: ModelID(), catalogID: "matched", revision: "1", storage: .external,
            state: .installed, availability: .unavailable, downloadedBytes: 3, totalBytes: 3,
            error: nil, directory: nil, activeLeaseCount: 0)
        original.locationIssue = .offlineDrive
        #expect(!PickerModelFacts.noLocalFiles(catalogID: "matched", inventory: snapshot([original])))
        original.locationIssue = .fileAuthorization
        original.availability = .needsAuthorization
        #expect(!PickerModelFacts.noLocalFiles(catalogID: "matched", inventory: snapshot([original])))
    }
    @Test func missingFileNamesAreRestrictedToVerifiedCatalogPairs() throws {
        let entry = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let file = try #require(entry.files.first?.path)
        let key = "modelManagement.local.missingComponent"
        let detail = ModelLibraryModel.failure(code: key, arguments: ["model": entry.title, "file": file])
        #expect(detail.summaryKey == key)
        #expect(detail.arguments["file"] == file && detail.arguments["model"] == entry.title)
        for pair in [(entry.title, "/private/credentials"), ("unknown", file)] {
            let issue = ModelLibraryModel.failure(code: key, arguments: ["model": pair.0, "file": pair.1])
            #expect(issue.summaryKey == "modelRecovery.missing")
            #expect(issue.arguments.values.allSatisfy { $0 == "—" })
        }
    }

    @Test func lowMemoryConfirmationUsesExactPreparedModelIdentity() throws {
        for profile in ExternalVideoExecutionProfile.allCases {
            let descriptor = try #require(LowMemoryDecisionPanel.descriptor(
                revision: profile.modelIdentity, capability: .videoGeneration))
            #expect(descriptor.id == "video.model." + profile.rawValue)
            #expect(LowMemoryDecisionPanel.descriptor(revision: profile.modelIdentity,
                capability: .textGeneration) == nil)
            #expect(LowMemoryDecisionPanel.descriptor(revision: profile.modelIdentity + "-changed",
                capability: .videoGeneration) == nil)
        }
        #expect(LowMemoryDecisionPanel.descriptor(revision: nil, capability: .videoGeneration) == nil)
        let qwen = try #require(ModelNodeCatalog.entries.first { $0.id == "mlx-community/Qwen3.5-9B-4bit" })
        #expect(LowMemoryDecisionPanel.descriptor(revision: qwen.revision,
            capability: .textGeneration)?.id == qwen.id)
        for (id, capability) in [("flux2-klein-4b-bf16", InferenceCapability.imageGeneration),
                                 ("flux2-dev-bf16", .imageGeneration),
                                 ("ace-step-1.5-xl-sft-f32-no-lm", .audioGeneration)] {
            let descriptor = try #require(ModelNodeCatalog.entries.first { $0.id == id })
            #expect(LowMemoryDecisionPanel.descriptor(revision: descriptor.revision,
                capability: capability)?.id == id)
            #expect(LowMemoryDecisionPanel.descriptor(revision: descriptor.revision,
                capability: .textGeneration) == nil)
        }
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

    @Test func missingCopyLocationKeepsTypedReasonAcrossLanguageChanges() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("CopyLocation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let model = ModelLibraryModel(library: library)
        let failure = ModelLibraryError.libraryLocationRequired
        model.report(failure, context: "not a persistent translated identity")
        let key = try #require(model.errorCode)
        #expect(key == "modelManagement.local.libraryLocationRequired")
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"]), en = UILanguageStore(preferredLanguages: ["en"])
        #expect(zh.text(key, fallback: "") == "复制前请先选择模型库位置。")
        #expect(en.text(key, fallback: "") == "Choose a model library location before copying.")
        #expect(model.errorMessage == workflowText(nil, key, arguments: model.errorArguments))
        #expect(await library.snapshot().records.isEmpty)
        model.clearError()
        #expect(model.errorCode == nil && model.errorMessage == nil)
        try await library.shutdown()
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

    @Test func unsupportedLocalFolderKeepsTypedReasonAcrossLanguageChanges() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("UnsupportedLocal-" + UUID().uuidString)
        let source = root.appendingPathComponent("empty-model")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"))
        let model = ModelLibraryModel(library: library)
        await model.chooseLocalFiles(at: source)
        #expect(model.localFileSelection == nil && model.localFileChoices.isEmpty)
        let raw = try #require(model.errorMessage), key = try #require(model.errorCode)
        #expect(key == "modelManagement.local.noSupportedModel")
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"]), en = UILanguageStore(preferredLanguages: ["en"])
        #expect(zh.text(key, fallback: raw) != en.text(key, fallback: raw))
        #expect(model.errorMessage == raw && model.errorCode == key)
        #expect(await library.snapshot().records.isEmpty)
        model.clearError()
        #expect(model.errorMessage == nil && model.errorCode == nil)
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


extension ModelLibraryPresentationTests {
    @Test func closingAndSwitchingManagerRetainsActiveDownloadAndClearsOnlyTarget() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("ManagerLifecycle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: "presentation", title: "Presentation fixture", repository: "fixture/ui", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        try await library.configureRoot(at: root)
        let model = ModelLibraryModel(library: library)
        let task = try await library.enqueueDownloads([entry.id])[0]
        while await transfer.started == false { await Task.yield() }
        var selected = false
        model.presentSelection { _ in selected = true }
        model.configurationSelectionAction = { _ in selected = true }
        model.resourceSearch = "资源"; model.taskSearch = "fixture"; model.resourceFilter = "attention"
        model.selectedResource = task.resourceID; model.selectedTask = task.id
        model.workspace = "downloads"; model.isPresented = false; model.clearSelectionContext()
        model.workspace = "resources"
        await transfer.open()
        for _ in 0..<500 {
            await model.refresh()
            if model.snapshot?.downloads.first?.state == .completed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.snapshot?.downloads.first?.state == .completed)
        model.presentManagement()
        #expect(!selected && model.selectionAction == nil && model.configurationSelectionAction == nil)
        #expect(model.resourceSearch == "资源" && model.taskSearch == "fixture" && model.resourceFilter == "attention")
        #expect(model.selectedResource == task.resourceID && model.selectedTask == task.id)
        #expect(await transfer.count == 1)
        try await library.shutdown()
    }
}
private actor PresentationTransfer: ModelRangeTransport {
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
    @Test func unregisterDuringPreparationRefreshCannotRegisterExistingCopyAgain() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("NodeInitializationRevocation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = try ModelCatalog.entries(), bytes = Data(repeating: 0x41, count: 4096)
        let target = try #require(catalog.first { $0.id == ModelCatalog.flux2ID })
        let other = try #require(catalog.first { $0.id != target.id && $0.preparation == .none })
        let entries = [target, other].map { fixed in
            ModelCatalogEntry(id: fixed.id, title: "Initialization fixture", repository: "fixture/initialization", revision: fixed.revision,
                files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
                workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        }
        let transport = PresentationTransfer(), gate = NodeBindingGate()
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: entries, transport: transport)
        try await library.configureRoot(at: root)
        await transport.open()
        _ = try await library.enqueueDownloads([target.id], postAction: .register)
        for _ in 0..<500 {
            if (await library.snapshot()).downloads.first?.state == .completed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let resource = try #require((await library.snapshot()).resources.first { $0.record.catalogID == target.id })
        try #require(resource.record.registrationState == .registered)
        var registrationEvents = resource.control.events.filter { $0.action == "registered" }.count
        try await library.pauseQueue()
        let model = ModelLibraryModel(library: library)
        var entered = false, bound = false
        // Another real request makes the target's initial refresh suspend inside
        // reconciliation, without replacing snapshot or the production consumer.
        await model.prepareNode(operationID: try #require(other.workflowProfileID), identity: try #require(other.workflowIdentity), isCurrent: { true }) { _, _ in
            entered = true; await gate.wait()
        }
        try await library.resumeQueue()
        for _ in 0..<500 {
            if (await library.snapshot()).downloads.last?.state == .completed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let operation = try #require(target.workflowProfileID), identity = try #require(target.workflowIdentity)
        let prepare = Task { await model.prepareNode(operationID: operation, identity: identity, isCurrent: { true }) { _, _ in bound = true } }
        for _ in 0..<500 { if entered { break }; await Task.yield() }
        let callbackWasNotEntered = !entered
        await prepare.value
        registrationEvents = (await library.snapshot()).resources.first { $0.id == resource.id }!.control.events.filter { $0.action == "registered" }.count
        await model.unregisterResource(resource)
        await gate.open(); await prepare.value
        for _ in 0..<5 { await model.refresh() }
        #expect(callbackWasNotEntered && !bound && model.preparingNodeIdentities.isEmpty)
        let final = try #require(model.snapshot?.resources.first { $0.id == resource.id })
        #expect(final.record.registrationState == .unregistered && final.control.fileState == .verified)
        #expect(final.id == resource.id)
        #expect(final.control.events.filter { $0.action == "registered" }.count == registrationEvents)
        #expect(final.control.events.last?.action == "unregistered")
        #expect(model.snapshot?.downloads.count == 2)
        #expect(await transport.count == 2)
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func finiteReviewActiveAndDrainingDownloadsKeepRecoveryProtected(cancel: Bool) async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("ActiveRecovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: "active", title: "Active fixture", repository: "fixture/active", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        try await library.configureRoot(at: root)
        let model = ModelLibraryModel(library: library)
        var stopping: Task<Void, any Error>?
        do {
        let task = try await library.enqueueDownloads([entry.id])[0]
        for _ in 0..<500 {
            if await transfer.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await transfer.started)
        await model.refresh()
        #expect(model.hasActiveWork && model.activityCount == 1) // Resource + task count once.
        #expect(!model.canChooseRoot && !model.canChangeDownloadCredential)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: root) }
        await #expect(throws: ModelLibraryError.self) { try await library.disconnectDownloadCredential() }
        let active = try #require(model.snapshot?.downloads.first)
        stopping = Task {
            if cancel { try await library.cancelDownload(task.id, expected: .init(active)) }
            else { try await library.pauseDownload(task.id, expected: .init(active)) }
        }
        for _ in 0..<500 {
            await model.refresh()
            if model.snapshot?.downloads.first?.state == (cancel ? .cancelled : .paused) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.snapshot?.downloads.first?.state == (cancel ? .cancelled : .paused))
        #expect(model.records.first?.state == .downloading) // Worker still owns the range until it drains.
        #expect(model.hasActiveWork && model.activityCount == 1)
        #expect(!model.canChooseRoot && !model.canChangeDownloadCredential)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: root) }
        await #expect(throws: ModelLibraryError.self) { try await library.disconnectDownloadCredential() }
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(task.resourceID) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(task.resourceID.modelID) }
        let draining = try #require(model.snapshot?.downloads.first)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.continueDownload(draining.id, expectedGeneration: draining.generation, expected: .init(draining))
        }
        if !cancel {
            await #expect(throws: ModelLibraryError.self) { try await library.resumeQueue(includePaused: true) }
        }
        #expect(await library.snapshot().downloads == [draining])
        await transfer.open(); try await stopping?.value
        await model.refresh()
        #expect(!model.hasActiveWork && model.canChooseRoot && model.canChangeDownloadCredential)
        #expect(await transfer.count == 1)
        #expect(model.snapshot?.resources.first?.id == task.resourceID)
        try await library.shutdown()
        } catch {
            await transfer.open(); stopping?.cancel()
            _ = try? await stopping?.value
            try? await library.shutdown(); throw error
        }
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

extension ModelLibraryPresentationTests {
    @Test func nodeDraftDownloadJoinUsesExactRouteAndIdentity() throws {
        let catalog = try ModelCatalog.entries()
        for entry in catalog {
            if entry.id == "stable-audio-small-music" {
                #expect(entry.workflowProfileID == nil && entry.workflowIdentity == nil)
                #expect(ModelLibraryModel.nodeDownloadEntry(operationID: "d.music.generate", identity: "music:" + entry.revision, catalog: catalog) == nil)
                continue
            }
            let operation = try #require(entry.workflowProfileID), identity = try #require(entry.workflowIdentity)
            if entry.localPreparedOnly {
                #expect(ModelLibraryModel.nodeDownloadEntry(operationID: operation, identity: identity, catalog: catalog) == nil)
                continue
            }
            if operation == "d.model.language" {
                #expect(ModelLibraryModel.nodeDownloadEntry(operationID: "d.text.rewrite", identity: identity, catalog: catalog)?.id == entry.id)
                #expect(ModelLibraryModel.nodeDownloadEntry(operationID: WorkflowModelRoutes.qwen35, identity: identity, catalog: catalog) == nil)
            }
            #expect(ModelLibraryModel.nodeDownloadEntry(operationID: operation, identity: identity, catalog: catalog)?.id == entry.id)
            #expect(ModelLibraryModel.nodeDownloadEntry(operationID: "d.text.input", identity: identity, catalog: catalog) == nil)
            #expect(ModelLibraryModel.nodeDownloadEntry(operationID: operation, identity: identity + "-other", catalog: catalog) == nil)
            #expect(ModelLibraryModel.nodeDownloadEntry(operationID: operation, identity: identity, catalog: catalog + [entry]) == nil)
        }
    }

    @Test(arguments: ["new", "files-only", "existing-files", "paused", "target-changed", "bind-failed", "registration-failed", "raw-video", "delete-old-history"])
    func nodePreparationUsesExistingQueueAndExactCopy(scenario: String) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("NodePreparation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = try #require(ModelCatalog.entries().first { scenario == "raw-video" ? $0.preparation != .none : $0.id == ModelCatalog.flux2ID })
        let bytes = Data(repeating: 0x41, count: 4096), transport = PresentationTransfer()
        let entry = ModelCatalogEntry(id: fixed.id, title: "Tiny isolated copy", repository: "fixture/node", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity, preparation: fixed.preparation)
        let faults = Mutex((armed: scenario == "registration-failed", count: 0))
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transport,
            checkpoint: { phase in
                if phase == "registration.beforeWrite" {
                    let fail = faults.withLock { value in value.count += 1; return value.armed }
                    if fail { throw ModelLibraryError.storage("isolated registration save failure") }
                }
            })
        try FileManager.default.createDirectory(at: root.appendingPathComponent("files"), withIntermediateDirectories: true)
        try await library.configureRoot(at: root.appendingPathComponent("files"))
        let model = ModelLibraryModel(library: library)
        model.start(); defer { model.stop() }
        var current = true, bound: [ModelID] = []
        let operation = try #require(entry.workflowProfileID), identity = try #require(entry.workflowIdentity)
        let bind: @MainActor (ModelID, @escaping @MainActor () -> Bool) async throws -> Void = { id, authorized in
            guard current, authorized() else { throw WorkflowIssue("stale target") }
            if scenario == "bind-failed" { throw WorkflowIssue("isolated adapter validation failure") }
            let lease = try await library.acquire(id); await library.release(lease)
            bound.append(id)
        }
        do {
            var oldTask: ModelDownloadTask?
            if scenario == "delete-old-history" {
                try await library.pauseQueue()
                let old = try await library.enqueueDownloads([entry.id], postAction: .register)[0]
                try await library.cancelDownload(old.id)
                oldTask = try #require((await library.snapshot()).downloads.first)
                try await library.resumeQueue()
            }
            if scenario == "paused" { try await library.pauseQueue() }
            if ["files-only", "existing-files"].contains(scenario) {
                _ = try await library.enqueueDownloads([entry.id], postAction: .filesOnly)
            }
            if scenario == "existing-files" {
                await transport.open()
                for _ in 0..<500 {
                    if (await library.snapshot()).downloads.first?.state == .completed { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let task = try #require((await library.snapshot()).downloads.first)
                try #require(task.state == .completed)
                try await library.clearDownloadHistory([task.id])
            }
            await model.prepareNode(operationID: operation, identity: identity, isCurrent: { current }, bind: bind)
            if model.preparingNodeIdentities.contains(identity) {
                await model.prepareNode(operationID: operation, identity: identity, isCurrent: { current }, bind: bind)
            }
            if let oldTask {
                #expect(model.preparingNodeIdentities.contains(identity))
                await model.deleteTask(oldTask, cleanupPartial: false)
                #expect(model.errorMessage == nil && model.preparingNodeIdentities.contains(identity))
                #expect(model.snapshot?.downloads.count == 1)
            }
            model.isPresented = false; model.clearSelectionContext() // Closing the manager cannot cancel the request.
            if scenario == "target-changed" { current = false }
            if scenario == "paused" {
                for _ in 0..<5 { await Task.yield() }
                #expect(model.snapshot?.queueState == .paused)
                #expect(await transport.count == 0 && bound.isEmpty)
            } else {
                await transport.open()
                for _ in 0..<500 {
                    if !model.preparingNodeIdentities.contains(identity), model.snapshot?.downloads.first?.state == .completed || scenario == "existing-files" { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                for _ in 0..<5 { await Task.yield() }
                let resource = try #require(model.snapshot?.resources.first)
                #expect(await transport.count == 1)
                #expect(resource.record.revision == entry.revision && resource.control.fileState == .verified)
                #expect(bound.isEmpty, "Accepted acquisition never binds the current view")
                if !["registration-failed", "raw-video"].contains(scenario) {
                    #expect(resource.record.registrationState == .registered)
                }
                #expect(model.preparingNodeIdentities.isEmpty)
                if scenario == "files-only" { #expect(model.snapshot?.downloads.first?.postAction == .filesOnly) }
                if scenario == "existing-files" { #expect(model.snapshot?.downloads.isEmpty == true) }
                if scenario == "registration-failed" {
                    #expect(faults.withLock { $0.count } == 1, "Refresh must not retry failed registration")
                    #expect(resource.record.registrationState == .pending) // Existing register intent is pending after its write fails.
                    #expect(!resource.control.events.contains { $0.action == "registered" })
                    #expect(model.errorMessage == workflowText(nil, "model.failure.storage"))
                    #expect(model.recovery?.diagnostic.contains("isolated registration") == false)
                    #expect(model.errorCode == "model.failure.storage")
                    faults.withLock { $0.armed = false }
                    try await library.pauseQueue() // Unrelated save cannot resurrect success.
                }
                if scenario == "bind-failed" { #expect(model.errorMessage == nil, "The view callback must not run after acquisition") }
                if ["new", "target-changed", "bind-failed"].contains(scenario) {
                    let task = try #require(model.snapshot?.downloads.first)
                    #expect((model.returnTarget(for: task) != nil) == (scenario != "target-changed"))
                    #expect(!model.isPresented)
                    await model.confirmReturn(task)
                    #expect(bound.isEmpty)
                    model.isPresented = true
                    await model.confirmReturn(task)
                    await model.confirmReturn(task)
                    #expect(bound == (scenario == "new" ? [resource.record.id] : []))
                    if scenario == "bind-failed" { #expect(model.errorMessage != nil) }
                }
                if scenario == "target-changed" { #expect(model.errorMessage == nil, "Navigation after acceptance must not reject service completion") }
                if scenario == "raw-video" { #expect(model.preparationNotice != nil && resource.record.state == .preparationRequired) }
            }
            await transport.open(); try await library.shutdown()
            let disk = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("state/index.json"))) as? [String: Any]
            #expect(disk != nil)
            let coldState = root.appendingPathComponent("cold-state")
            try FileManager.default.createDirectory(at: coldState, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appendingPathComponent("state/index.json"), to: coldState.appendingPathComponent("index.json"))
            let cold = try await ModelLibrary(stateDirectory: coldState, catalog: [entry], transport: transport)
            let readback = await cold.snapshot()
            #expect(readback.resources.first?.record.id == model.snapshot?.resources.first?.record.id)
            if scenario == "registration-failed" {
                #expect(readback.resources.first?.record.registrationState == .pending)
                #expect(readback.resources.first?.control.events.contains { $0.action == "registered" } == false)
            }
            try await cold.shutdown()
        } catch { await transport.open(); try? await library.shutdown(); throw error }
    }
}

extension ModelLibraryPresentationTests {
    @Test(arguments: [false, true])
    func explicitUnregisterRevokesNodePreparationBeforeOrAfterPresentation(duringBinding: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("NodeRevocation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let bytes = Data(repeating: 0x41, count: 4096), transport = PresentationTransfer()
        let entry = ModelCatalogEntry(id: fixed.id, title: "Revocation copy", repository: "fixture/revocation", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transport)
        try await library.configureRoot(at: root)
        let model = ModelLibraryModel(library: library), gate = NodeBindingGate()
        var entered = false, bound = false
        await model.prepareNode(operationID: try #require(entry.workflowProfileID), identity: try #require(entry.workflowIdentity), isCurrent: { true }) { _, authorized in
            entered = true
            if duringBinding { await gate.wait() }
            guard authorized() else { throw WorkflowIssue("Preparation authorization revoked") }
            bound = true
        }
        await transport.open()
        for _ in 0..<500 {
            if (await library.snapshot()).downloads.first?.state == .completed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let resource = try #require((await library.snapshot()).resources.first)
        try #require(resource.record.registrationState == .registered)
        var refresh: Task<Void, Never>?
        if duringBinding {
            refresh = Task { await model.refresh() }
            await refresh?.value
            #expect(!entered, "No completion binding is retained")
        }
        await model.unregisterResource(resource)
        await gate.open(); await refresh?.value
        for _ in 0..<5 { await model.refresh() }
        #expect(!bound && model.preparingNodeIdentities.isEmpty)
        #expect(model.snapshot?.resources.first?.record.registrationState == .unregistered)
        #expect(model.snapshot?.resources.first?.control.fileState == .verified)
        #expect(await transport.count == 1)
        try await library.shutdown()
    }
}
private actor NodeBindingGate {
    var continuation: CheckedContinuation<Void, Never>?
    var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func open() { released = true; continuation?.resume(); continuation = nil }
}

extension ModelLibraryPresentationTests {
    @Test func preparedDraftRegistersWithoutBindingOrEditingGraphOrSubmitting() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("NodeProjectBinding-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let bytes = Data(repeating: 0x41, count: 4096), transport = PresentationTransfer(), engine = PreparationNoInference()
        let entry = ModelCatalogEntry(id: fixed.id, title: "Tiny integration fixture", repository: "fixture/project", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            imageProfile: fixed.imageProfile, workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transport)
        try await library.configureRoot(at: root)
        let suite = "D.NodePreparation." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let owner = ProjectSession(sessionFactory: { _ in WorkbenchSession(engine: engine, backendID: "fixture-never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in }) },
            settings: settings, modelLibrary: library)
        await owner.createProject(at: root.appendingPathComponent("Fixture.dproject")); await owner.openWorkflow()
        let controller = try #require(owner.workflow), identity = try #require(entry.workflowIdentity), operation = try #require(entry.workflowProfileID)
        controller.addNode(operationID: operation, modelID: identity)
        let node = try #require(controller.graph?.nodes.last), target = try #require(controller.modelSelectionTarget(nodeID: node.id))
        try await controller.saveExplicitEdits()
        let graph = controller.graphs, undo = controller.canUndo, store = try #require(owner.currentStore)
        let before = await store.snapshot(), model = ModelLibraryModel(library: library)
        await model.prepareNode(operationID: operation, identity: identity, isCurrent: { controller.isCurrent(target) }) { id, authorized in
            _ = try await owner.selectWorkflowInstallation(id: id) { choice in
                try owner.checkWorkflowModelSelection(target: target, controller: controller)
                guard authorized(), choice.id == identity else { throw WorkflowIssue("Changed exact target") }
            }
        }
        await transport.open()
        for _ in 0..<500 {
            await model.refresh()
            if model.preparingNodeIdentities.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.errorMessage == nil)
        let record = try #require(model.snapshot?.resources.first?.record)
        #expect(owner.workflowInstallationID(for: identity) == nil, "Acquisition must not rewrite an explicit installation choice")
        owner.observeModelAvailability(try #require(model.snapshot))
        for _ in 0..<500 {
            if owner.explicitModelReadiness[identity] == .available { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(owner.explicitModelReadiness[identity] == .available, "The event-owned check must finish without another view action")
        #expect(controller.graph?.nodes.contains { $0.parameters["modelID"]?.string == identity } == true)
        #expect(controller.graphs == graph && controller.canUndo == undo)
        #expect((await store.snapshot()).revision == before.revision)
        #expect((await engine.submissions) == 0)
        #expect(record.activeLeaseCount == 0 && record.registrationState == .registered)
        let resource = try #require(model.snapshot?.resources.first)
        let downloads = model.snapshot?.downloads
        await model.unregisterResource(resource)
        #expect(model.preparationNotice != nil)
        await model.registerResource(try #require(model.snapshot?.resources.first))
        #expect(model.errorMessage == nil && model.preparationNotice == nil)
        #expect(model.snapshot?.resources.first?.record.registrationState == .registered)
        #expect(model.snapshot?.downloads == downloads)
        #expect(controller.graphs == graph && controller.canUndo == undo)
        #expect((await engine.submissions) == 0)
        await owner.closeProject(); try await library.shutdown()
    }
}
private actor PreparationNoInference: InferenceEngine {
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1; throw WorkflowIssue("Fixture must not infer")
    }
}

extension ModelLibraryPresentationTests {
    @Test func explicitManagerDestinationsDoNotInheritLastPageOrSelectionTarget() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("ManagerRoutes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let model = ModelLibraryModel(library: library)
        var selected = false
        model.presentSelection { _ in selected = true }
        model.workspace = "downloads"; model.presentManagement()
        #expect(model.workspace == "resources" && model.selectionAction == nil && !selected)
        model.presentDownloads()
        #expect(model.workspace == "downloads" && model.selectionAction == nil)
        model.presentSelection { _ in selected = true }
        #expect(model.workspace == "resources" && model.selectionAction != nil && !selected)
        model.presentDownloads()
        #expect(model.selectionAction == nil && !selected)
        try await library.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    private struct RecoveryTransfer: ModelRangeTransport {
        let denied: Bool
        func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
            if denied {
                throw WorkflowIssue("Synthetic HTTP refusal", code: "model.failure.sourceAccessDenied",
                                    arguments: ["status": "403"])
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
    }

    @Test(arguments: [false, true])
    func downloadRecoveryIsScopedToFailureOwnerAndCredential(denied: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("DownloadRecovery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = ModelCatalogEntry(id: "recovery", title: "Fixture", repository: "fixture/recovery",
            revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: 4096, sha256: String(repeating: "b", count: 64))])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry],
            transport: RecoveryTransfer(denied: denied), credentialServices: .init(validate: { _ in },
                insert: { _, _ in }, read: { _ in "hf_controlled" }, remove: { _ in }))
        try await library.configureRoot(at: root)
        let model = ModelLibraryModel(library: library)
        await model.refresh()
        _ = try await library.enqueueDownloads([entry.id])
        for _ in 0..<500 {
            await model.refresh()
            if model.snapshot?.downloads.first?.state == .failed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let task = try #require(model.snapshot?.downloads.first)
        #expect(task.state == .failed)
        var checks = ModelLibraryModel.AccessChecks()
        let plan = model.downloadRecovery(for: task, checks: checks)
        if denied {
            #expect(task.errorCode == "model.failure.sourceAccessDenied")
            #expect(plan.actions == [.setToken, .checkAccess] && plan.recommended == .setToken)
            try await model.connectDownloadToken("hf_controlled_first", saveToKeychain: false)
            let scope = try #require(model.accessScope(for: task))
            model.requestAcquisition(catalogIDs: [entry.id])
            let request = try #require(model.acquisitionRequest)
            let catalogScope = try #require(model.accessScope(for: entry, requestID: request.id))
            var catalogChecks = ModelLibraryModel.AccessChecks()
            catalogChecks.begin(catalogScope)
            catalogChecks.finish(catalogScope, current: catalogScope, outcome: .verified)
            #expect(catalogChecks.result(for: catalogScope) == .verified)
            checks.begin(scope)
            #expect(model.downloadRecovery(for: task, checks: checks).actions.isEmpty)
            checks.finish(scope, current: scope, outcome: .verified)
            #expect(model.downloadRecovery(for: task, checks: checks).actions == [.retry])
            try await model.connectDownloadToken("hf_controlled_second", saveToKeychain: false)
            let replacement = try #require(model.accessScope(for: task))
            #expect(model.downloadCredentialConnected && replacement != scope)
            let fresh = try #require(model.accessScope(for: entry, requestID: request.id))
            #expect(catalogChecks.result(for: fresh) == nil)
            await model.confirmAcquisition(requestID: request.id, entries: [entry], register: true, useTarget: false,
                                           credentialVersion: catalogScope.credentialVersion)
            #expect(model.acquisitionRequest?.id == request.id)
            await #expect(throws: ModelLibraryError.self) {
                _ = try await library.enqueueDownloads([entry.id], startIfIdle: false, credentialVersion: catalogScope.credentialVersion)
            }
            model.acquisitionRequest = nil
            #expect(model.accessScope(for: entry, requestID: request.id) == nil)
            #expect(checks.result(for: replacement) == nil)
            #expect(model.downloadRecovery(for: task, checks: checks).actions == [.setToken, .checkAccess])
            await model.continueTask(task, credentialVersion: scope.credentialVersion)
            #expect(model.snapshot?.downloads == [task])
            let failure = ModelLibraryModel.failure(code: task.errorCode, arguments: task.errorArguments ?? [:])
            checks.begin(replacement)
            checks.finish(replacement, current: replacement, outcome: .failed(failure))
            #expect(checks.result(for: replacement) == .failed(failure))
            await model.removeDownloadCredential()
            #expect(checks.result(for: model.accessScope(for: task)) == nil)
        } else {
            #expect(task.errorCode == "modelRecovery.space")
            #expect(task.errorArguments?["systemCode"] == String(ENOSPC))
            #expect(plan.actions == [.retry] && plan.recommended == .retry)
        }
        try await library.pauseQueue()
        await model.refresh()
        let oldScope = try #require(model.accessScope(for: task))
        checks.begin(oldScope)
        await model.continueTask(task, queueOnly: true)
        let current = try #require(model.snapshot?.downloads.last)
        #expect(current.id != task.id && current.state == .queued)
        checks.finish(oldScope, current: model.accessScope(for: task), outcome: .verified)
        #expect(checks.result(for: oldScope) == nil)
        let history = model.downloadRecovery(for: task, checks: checks)
        #expect(history.actions.isEmpty && history.recommended == nil && model.accessScope(for: task) == nil)
        await model.deleteTask(task, cleanupPartial: false)
        #expect(model.snapshot?.downloads == [task, current])
        try await library.shutdown()
    }

    @Test func downloadManagerButtonsPreserveQueueScopeAndDrainPresentation() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("ManagerCommands-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: "manager-command", title: "Manager command fixture", repository: "fixture/ui", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        try await library.configureRoot(at: root)
        let model = ModelLibraryModel(library: library)
        await model.refresh(); await model.pauseQueue(); await model.enqueue([entry.id], register: true)
        let queued = try #require(model.snapshot?.downloads.first)
        #expect(!model.queueIsRunning)
        #expect(await transfer.count == 0)
        await model.cancelTask(queued.id, keepPartial: true)
        let stopped = try #require(model.snapshot?.downloads.first)
        model.errorMessage = "Previous command failed"
        await model.continueTask(stopped)
        #expect(model.errorMessage == nil && !model.queueIsRunning)
        let resumed = try #require(model.snapshot?.downloads.last)
        #expect(resumed.id != stopped.id && resumed.postAction == .register)
        #expect(model.currentDownloadResource(for: stopped) == nil && !model.canContinueDownload(stopped))
        #expect(model.currentDownloadResource(for: resumed) != nil)
        await model.resumeQueue()
        for _ in 0..<500 { if await transfer.started { break }; await Task.yield() }
        await model.refresh()
        let active = try #require(model.snapshot?.downloads.last)
        let pause = Task { await model.pauseTask(active) }
        for _ in 0..<500 { if model.pendingActions[active.resourceID.modelID] != nil { break }; await Task.yield() }
        if case .pausing? = model.pendingActions[active.resourceID.modelID] { } else { Issue.record("Pause must remain pending until the transfer drains") }
        #expect(model.pendingDownloadAction(for: stopped) == nil)
        #expect(model.pendingDownloadAction(for: active) != nil)
        await transfer.open(); await pause.value
        #expect(model.pendingActions[active.resourceID.modelID] == nil)
        #expect(model.snapshot?.downloads.last?.state == .paused)
        await model.continueTask(try #require(model.snapshot?.downloads.last))
        for _ in 0..<500 { await model.refresh(); if model.snapshot?.downloads.last?.state == .completed { break }; try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.snapshot?.downloads.last?.state == .completed)
        #expect(model.snapshot?.resources.first?.record.registrationState == .registered)
        let completed = try #require(model.snapshot?.downloads.last)
        await model.deleteTask(completed, cleanupPartial: false)
        #expect(model.errorMessage == nil)
        #expect(model.currentDownloadResource(for: stopped) == nil && !model.canContinueDownload(stopped))
        let before = await transfer.count
        await model.continueTask(stopped)
        #expect(model.errorMessage != nil)
        #expect(model.errorCode == "model.failure.downloadTaskMissing" || model.errorCode == "model.failure.downloadTaskChanged")
        #expect(await transfer.count == before)
        #expect(model.snapshot?.resources.first?.control.fileState == .verified)
        #expect(model.snapshot?.downloads.count == 1)
        try await library.shutdown()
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

    @Test(arguments: ["zh-Hans", "en"])
    func unknownCatalogUsesLanguageResourceWithoutOpeningPanel(locale: String) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("QualityLanguage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096)
        let entry = ModelCatalogEntry(id: "quality-language", title: "Official fixture name", repository: "fixture/language", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry])
        let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
        let model = ModelLibraryModel(library: library, language: language)
        await model.refresh()
        let before = await library.snapshot()
        await model.registerExisting(catalogID: "unknown-fixture")
        #expect(model.errorMessage == (locale == "en" ? "The selected model is not in the built-in model catalog." : "所选模型不在内置模型目录中。"))
        #expect(!model.isChoosingLocation && model.globalOperation == nil)
        #expect(await library.snapshot() == before)
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try bytes.write(to: source.appendingPathComponent("payload.bin"))
        let id = try await library.registerExisting(at: source, catalogID: entry.id)
        await model.refresh()
        let record = try #require(model.snapshot?.records.first)
        #expect(model.status(for: record) == (locale == "en" ? "Files verified; the execution engine needs separate validation" : "文件已校验；执行引擎需单独验证"))
        var prepared = false
        await model.prepareVideo(id) { _, _ in prepared = true }
        #expect(!prepared && !model.isChoosingLocation)
        #expect(model.errorMessage?.contains(language.text("modelManagement.prepareEngineUnavailable", fallback: "MISSING")) == true)
        #expect(try Data(contentsOf: source.appendingPathComponent("payload.bin")) == bytes)
        try await library.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    @Test(arguments: ["forward", "reverse", "retry", "cancel", "stale"])
    func lastCompletionAcrossTwoAcquisitionsIsDrainedWithoutPolling(order: String) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("QualityBinding-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = Array(try ModelCatalog.entries().filter { $0.preparation == .none && $0.workflowIdentity != nil && $0.workflowProfileID != nil }.prefix(2))
        #expect(fixed.count == 2)
        let bytes = Data(repeating: 0x41, count: 4096)
        let entries = fixed.map { item in
            ModelCatalogEntry(id: item.id, title: item.title, repository: "fixture/events", revision: item.revision,
                files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
                workflowProfileID: item.workflowProfileID, workflowIdentity: item.workflowIdentity)
        }
        let transfer = PresentationTransfer(), gate = NodeBindingGate()
        await transfer.open()
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: entries, transport: transfer)
        try await library.configureRoot(at: root)
        try await library.pauseQueue()
        let model = ModelLibraryModel(library: library)
        model.start(); defer { model.stop() }
        var entered = false, bound: [ModelID] = []
        var firstCurrent = true
        await model.prepareNode(operationID: try #require(entries[0].workflowProfileID), identity: try #require(entries[0].workflowIdentity), targetTitle: "A", isCurrent: { firstCurrent }) { id, authorized in
            entered = true; await gate.wait()
            guard authorized() else { return }; bound.append(id)
        }
        await model.prepareNode(operationID: try #require(entries[1].workflowProfileID), identity: try #require(entries[1].workflowIdentity), targetTitle: "B", isCurrent: { true }) { id, authorized in
            guard authorized() else { return }; bound.append(id)
        }
        let first = try #require(model.snapshot?.downloads.first { $0.catalogID == entries[0].id })
        let second = try #require(model.snapshot?.downloads.first { $0.catalogID == entries[1].id })
        if order == "stale" {
            try await library.pauseDownload(first.id, expected: .init(first))
            let paused = await library.snapshot().downloads[0]
            let next = try await library.continueDownload(first.id, expectedGeneration: paused.generation,
                                                          queueOnly: true, expected: .init(paused))
            #expect(first.id == next.id && first.generation != next.generation)
            await model.cancelTask(first, keepPartial: true)
            #expect(model.errorCode == "model.failure.downloadTaskChanged")
            await model.pauseTask(first)
            #expect(model.errorCode == "model.failure.downloadTaskChanged")
            await model.deleteTask(first, cleanupPartial: true)
            #expect(model.errorCode == "model.failure.downloadTaskChanged")
            #expect(await library.snapshot().downloads == [next, second])
            #expect(await transfer.count == 0)
            model.clearError()
        }
        if order == "reverse" { try await library.moveWaitingDownload(second.id, before: first.id) }
        if order == "retry" { await transfer.failOnce() }
        if order == "cancel" { await model.cancelTask(first, keepPartial: true) }
        model.isPresented = false; model.clearSelectionContext()
        try await library.resumeQueue()
        await gate.open()
        if order == "retry" {
            for _ in 0..<500 {
                if model.snapshot?.downloads.first(where: { $0.id == first.id })?.state == .failed,
                   model.preparingNodeIdentities.isEmpty { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let failed = try #require(model.snapshot?.downloads.first { $0.id == first.id && $0.state == .failed })
            model.isPresented = true
            let problem = try #require(model.recovery)
            #expect(problem.action == .viewDownload && problem.recommended)
            await model.recover(problem, action: .viewDownload)
            #expect(model.selectedTask == failed.id)
            await model.continueTask(failed)
            let retried = try #require(model.selectedTask)
            await model.recover(problem, action: .viewDownload)
            #expect(model.selectedTask == retried && retried != first.id)
            #expect(model.returnTarget(for: failed) == nil)
        }
        let expected = order == "cancel" ? 1 : 2
        for _ in 0..<500 {
            if model.preparingNodeIdentities.isEmpty && model.snapshot?.resources.filter({ $0.record.registrationState == .registered }).count == expected { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!entered && bound.isEmpty)
        #expect(model.snapshot?.resources.filter { $0.record.registrationState == .registered }.count == expected)
        #expect(model.preparingNodeIdentities.isEmpty)
        #expect(await library.availabilityCheckCount == 1, "Configure root only; byte events cannot scan files")
        #expect(await transfer.count == expected + (order == "retry" ? 1 : 0))
        let a = try #require(model.snapshot?.downloads.last { $0.catalogID == entries[0].id })
        let b = try #require(model.snapshot?.downloads.first { $0.id == second.id })
        if order == "reverse" {
            let earlier = try #require(b.completedAt), later = try #require(a.completedAt)
            #expect(earlier <= later)
        }
        model.isPresented = true
        firstCurrent = false
        let identityA = try #require(entries[0].workflowIdentity)
        #expect(!model.isAwaitingExplicitReturn(identityA))
        #expect(model.returnTarget(for: a) == nil)
        await model.confirmReturn(a)
        #expect(!entered && bound.isEmpty)
        #expect(model.returnTarget(for: b) == "B")
        let identityB = try #require(entries[1].workflowIdentity)
        #expect(model.isAwaitingExplicitReturn(identityB))
        firstCurrent = true
        #expect(model.returnTarget(for: a) == (order == "cancel" ? nil : "A"))
        await model.confirmReturn(b)
        #expect(bound == [second.resourceID.modelID])
        #expect(model.returnTarget(for: b) == nil)
        #expect(!model.isAwaitingExplicitReturn(identityB))
        model.isPresented = true
        await model.confirmReturn(a)
        if order == "cancel" {
            #expect(!entered && bound.count == 1)
        } else {
            #expect(entered && bound == [second.resourceID.modelID, first.resourceID.modelID])
        }
        #expect(model.returnTarget(for: a) == nil)
        await model.volumeChanged(URL(fileURLWithPath: "/Volumes/Unrelated-Quality-Fixture"))
        #expect(await library.availabilityCheckCount == 1, "Unrelated volume notification must not scan this library")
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

extension ModelLibraryPresentationTests {
    @Test func confirmedQueueOnlyCannotStartAfterResume() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("Acquisition-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let entry = ModelCatalogEntry(id: fixed.id, title: "Isolated request", repository: "fixture/request", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        try await library.configureRoot(at: root)
        try await library.pauseQueue()
        let model = ModelLibraryModel(library: library); await model.refresh()
        model.requestAcquisition(catalogIDs: [entry.id])
        let request = try #require(model.acquisitionRequest)
        try await library.resumeQueue()
        await model.confirmAcquisition(requestID: request.id, entries: [entry], register: true, useTarget: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transfer.count == 0)
        await transfer.open()
        try await library.shutdown()
    }

    @Test func acquisitionRequestDefaultsAndFailureDoNotEnqueueOrLoseSelection() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("Acquisition-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let entry = ModelCatalogEntry(id: fixed.id, title: "Isolated request", repository: "fixture/request", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let fault = Mutex(true)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer,
            checkpoint: { phase in if phase == "enqueue.beforeWrite", fault.withLock({ $0 }) { throw ModelLibraryError.storage("isolated enqueue failure") } })
        try await library.configureRoot(at: root); try await library.pauseQueue()
        let model = ModelLibraryModel(library: library); await model.refresh()
        var bound = false
        await model.requestNodeAcquisition(operationID: try #require(entry.workflowProfileID), identity: try #require(entry.workflowIdentity), title: "Captured node", isCurrent: { true }) { _, _ in bound = true }
        let request = try #require(model.acquisitionRequest)
        #expect(request.catalogIDs == [entry.id] && request.target?.title == "Captured node")
        #expect(await library.snapshot().downloads.isEmpty && !bound)
        model.requestAcquisition(catalogIDs: []) // Cannot replace an unsubmitted request.
        #expect(model.acquisitionRequest?.id == request.id)
        await model.confirmAcquisition(requestID: request.id, entries: [entry], register: false, useTarget: false)
        #expect(model.acquisitionRequest?.id == request.id && model.errorMessage != nil)
        #expect(await library.snapshot().downloads.isEmpty && !bound)
        fault.withLock { $0 = false }
        await model.confirmAcquisition(requestID: request.id, entries: [entry], register: false, useTarget: false)
        let snapshot = await library.snapshot(), task = try #require(snapshot.downloads.first)
        #expect(task.postAction == .filesOnly && task.acquisitionSnapshot != nil && snapshot.queueState == .paused && !bound)
        #expect(model.acquisitionRequest == nil)
        model.requestAcquisition(catalogIDs: [entry.id]); let next = try #require(model.acquisitionRequest)
        await model.confirmAcquisition(requestID: request.id, entries: [entry], register: true, useTarget: false)
        let afterStale = await library.snapshot()
        #expect(model.acquisitionRequest?.id == next.id && afterStale.downloads.first?.postAction == .filesOnly)
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {
    @Test func acquisitionUsesVerifiedExternalCopyWithoutManagedDownload() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("AcquisitionExternal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: fixed.id, title: "Exact fixture", repository: "fixture/external", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let source = root.appendingPathComponent("source"); try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try bytes.write(to: source.appendingPathComponent("payload.bin"))
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        let id = try await library.registerExisting(at: source, catalogID: entry.id)
        let model = ModelLibraryModel(library: library); await model.refresh()
        let resources = ModelLibraryModel.acquisitionResources(entry, snapshot: model.snapshot)
        #expect(resources.count == 1 && resources[0].record.storage == .external)
        var bound: ModelID?
        await model.requestNodeAcquisition(operationID: try #require(entry.workflowProfileID), identity: try #require(entry.workflowIdentity),
            title: "Exact fixture", isCurrent: { true }) { selected, authorized in
            #expect(authorized()); bound = selected
        }
        let request = try #require(model.acquisitionRequest)
        let beforeEvents = resources[0].control.events
        await model.confirmExistingRegistration(requestID: request.id, resource: resources[0], useTarget: true)
        let afterUse = await library.snapshot()
        #expect(afterUse.resources.first?.control.events == beforeEvents, "Selecting a registered model must not register it again")
        #expect(bound == id && model.acquisitionRequest == nil && model.errorMessage == nil)
        #expect(model.snapshot?.downloads.isEmpty == true && model.snapshot?.resources.count == 1)
        #expect(await transfer.count == 0)
        #expect(try Data(contentsOf: source.appendingPathComponent("payload.bin")) == bytes)
        try await library.shutdown()
    }

    @Test func existingAcquisitionCopiesKeepExactTargetAndRevokeStaleSelection() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("AcquisitionCopies-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixed = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
        let bytes = Data(repeating: 0x41, count: 4096), transfer = PresentationTransfer()
        let entry = ModelCatalogEntry(id: fixed.id, title: "Exact copies", repository: "fixture/copies", revision: fixed.revision,
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            workflowProfileID: fixed.workflowProfileID, workflowIdentity: fixed.workflowIdentity)
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry], transport: transfer)
        var ids: [ModelID] = []
        for name in ["missing", "ready"] {
            let source = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try bytes.write(to: source.appendingPathComponent("payload.bin"))
            ids.append(try await library.registerExisting(at: source, catalogID: entry.id))
        }
        try FileManager.default.removeItem(at: root.appendingPathComponent("missing/payload.bin"))
        do { _ = try await library.resolve(ids[0]); Issue.record("Missing original unexpectedly resolved") }
        catch { /* Execution admission publishes only the failed installation. */ }
        let model = ModelLibraryModel(library: library); await model.refresh()
        var current = true, bound: [ModelID] = []
        var delayFailure = false
        var pending: CheckedContinuation<Void, Error>?
        func show() async throws {
            await model.requestNodeAcquisition(operationID: try #require(entry.workflowProfileID), identity: try #require(entry.workflowIdentity),
                title: "Captured target", isCurrent: { current }) { id, authorized in
                if delayFailure { try await withCheckedThrowingContinuation { pending = $0 } }
                #expect(authorized()); _ = try await library.resolve(id)
                #expect(authorized()); bound.append(id)
            }
            let request = try #require(model.acquisitionRequest)
            model.showExistingAcquisition(requestID: request.id, entry: entry)
            #expect(model.acquisitionRequest == nil && model.selectionIdentity == entry.workflowIdentity)
            #expect(model.currentSelectionTitle == "Captured target" && bound.isEmpty)
        }
        try await show()
        let select = try #require(model.selectionAction)
        await select(ids[0]); #expect(bound.isEmpty && model.errorMessage != nil)
        await select(ModelID()); #expect(bound.isEmpty)
        current = false; await select(ids[1]); #expect(bound.isEmpty)
        current = true; model.presentManagement(); await select(ids[1]); #expect(bound.isEmpty)
        try await show()
        let live = try #require(model.selectionAction)
        await live(ids[1]); #expect(bound == [ids[1]] && !model.isPresented)
        await live(ids[1]); #expect(bound == [ids[1]], "Completed picker cannot bind twice")
        #expect(await transfer.count == 0 && model.snapshot?.downloads.isEmpty == true)
        bound = []; try await show(); delayFailure = true
        let suspended = try #require(model.selectionAction)
        let selecting = Task { await suspended(ids[1]) }
        for _ in 0..<100 where pending == nil { await Task.yield() }
        let continuation = try #require(pending)
        model.presentManagement(); model.errorMessage = "New view diagnostic"
        continuation.resume(throwing: WorkflowIssue("Old selection failed"))
        await selecting.value
        #expect(bound.isEmpty && model.errorMessage == "New view diagnostic")
        model.requestAcquisition() // Ordinary catalog selection starts without a preselected ID.
        let browse = try #require(model.acquisitionRequest)
        model.showExistingAcquisition(requestID: browse.id, entry: entry)
        #expect(model.selectionAction == nil && model.selectionIdentity == nil && model.workspace == "resources")
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {


    @Test func localFileSubmissionClearsOnlyCommittedDraft() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("LocalDraft-" + UUID().uuidString)
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x41, count: 4096)
        let file = source.appendingPathComponent("payload.bin")
        try bytes.write(to: file)
        let entry = ModelCatalogEntry(id: "local-draft", title: "Local draft fixture", repository: "fixture/ui", revision: String(repeating: "a", count: 40),
            files: [.init(path: "payload.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry])
        let model = ModelLibraryModel(library: library)
        await model.chooseLocalFiles(at: source, catalogID: entry.id)
        #expect(model.localFileSelection != nil)
        try Data(repeating: 0x42, count: 4096).write(to: file)
        let failed = await model.submitLocalFiles(storage: .external)
        #expect(!failed && model.localFileSelection != nil && model.errorMessage != nil)
        let afterFailure = await library.snapshot()
        #expect(afterFailure.records.allSatisfy { $0.registrationState != .registered })
        try bytes.write(to: file)
        await model.chooseLocalFiles(at: source, catalogID: entry.id)
        let saved = await model.submitLocalFiles(storage: .external)
        #expect(saved && model.localFileSelection == nil && model.errorMessage == nil)
        let afterSuccess = await library.snapshot()
        #expect(afterSuccess.records.filter { $0.registrationState == .registered }.count == 1)
        let duplicate = await model.submitLocalFiles(storage: .external)
        let afterDuplicate = await library.snapshot()
        #expect(!duplicate && afterDuplicate.records == afterSuccess.records)
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {
    @Test func localSubmissionUsesCapturedRestoreIdentityAndRejectsReplacedDraft() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("CapturedLocal-" + UUID().uuidString)
        let a = root.appendingPathComponent("restore-a"), b = root.appendingPathComponent("restore-b")
        for folder in [a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data("isolated exact local model".utf8)
        for folder in [a, b] { try data.write(to: folder.appendingPathComponent("weights.bin")) }
        let entry = ModelCatalogEntry(id: "captured-local", title: "Captured local fixture", repository: "fixture/local", revision: String(repeating: "a", count: 40),
            files: [.init(path: "weights.bin", size: UInt64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry])
        let model = ModelLibraryModel(library: library)
        await model.chooseLocalFiles(at: a, catalogID: entry.id, revision: entry.revision)
        let original = try #require(model.captureLocalSubmission())
        await model.chooseLocalFiles(at: b, catalogID: entry.id, revision: entry.revision)
        #expect(!model.isCurrentLocalSubmission(original))
        #expect(await model.submitLocalFiles(original, storage: .external) == nil)
        #expect((await library.snapshot()).records.isEmpty)
        let current = try #require(model.captureLocalSubmission())
        model.selectedResource = ModelResourceID(rawValue: UUID())
        let added = try #require(await model.submitLocalFiles(current, storage: .external))
        // The action returns the committed identity; selection is not its output channel.
        model.selectedResource = ModelResourceID(rawValue: UUID())
        #expect(added != model.selectedResource)
        let record = try #require((await library.snapshot()).records.first { $0.id.rawValue == added.rawValue })
        #expect(record.registrationState == .registered)
        #expect(model.localFileSelection == nil && model.isCurrentLocalSubmission(current))
        model.clearLocalDraft()
        #expect(!model.isCurrentLocalSubmission(current))
        #expect((await library.snapshot()).records.count == 1)
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {
    @Test func localFolderDropResolvesFinderFileReferenceWithoutChangingSource() throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("FinderDrop-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("original.bin"), bytes = Data("unchanged".utf8)
        try bytes.write(to: file)
        let reference = try #require((root as NSURL).fileReferenceURL())
        let resolved = try ModelLocalFilesForm.droppedFileURL(reference.dataRepresentation)
        #expect(resolved.standardizedFileURL == root.standardizedFileURL)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(throws: (any Error).self) {
            try ModelLocalFilesForm.droppedFileURL(Data("https://example.com/model".utf8))
        }
    }
}


private actor LocalInspectionGate {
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
    @Test func foreignInstallationsWithSameCatalogRequireExplicitChoice() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data(repeating: 0x41, count: 4096)
        let entry = ModelCatalogEntry(id: "local-draft", title: "Local draft fixture", repository: "fixture/ui",
            revision: String(repeating: "a", count: 40), files: [.init(path: "payload.bin", size: UInt64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let owner = try await ModelLibrary(stateDirectory: root.appendingPathComponent("owner"), catalog: [entry])
        try await owner.configureRoot(at: directory)
        try await owner.shutdown()
        let parent = directory.appendingPathComponent(".d-model-library/Installations")
        for _ in 0..<2 {
            let leaf = parent.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: false)
            try bytes.write(to: leaf.appendingPathComponent("payload.bin"))
        }
        let reader = try await ModelLibrary(stateDirectory: root.appendingPathComponent("reader"), catalog: [entry])
        let model = ModelLibraryModel(library: reader)
        await model.refresh()
        await model.chooseLocalFiles(at: directory, catalogID: entry.id)
        let options = model.localCandidateOptions
        try #require(options.count == 2)
        #expect(Set(options.map(\.id)).count == 2)
        #expect(options.allSatisfy { $0.title.contains($0.selection.directory.lastPathComponent) })
        #expect(model.localFileSelection == nil)
        model.selectLocalCandidate(entry.id)
        #expect(model.captureLocalSubmission() == nil)
        model.selectLocalCandidate(options[0].id)
        let stale = try #require(model.captureLocalSubmission())
        model.selectLocalCandidate(options[1].id)
        #expect(model.selectedLocalCandidateID == options[1].id)
        #expect(await model.submitLocalFiles(stale, storage: .external) == nil)
        #expect(await reader.snapshot().records.isEmpty)
        #expect(await model.submitLocalFiles(storage: .external))
        let snapshot = await reader.snapshot()
        #expect(snapshot.records.count == 1)
        #expect(snapshot.records.first?.directory == options[1].selection.directory)
        #expect(snapshot.downloads.isEmpty)
        try await reader.shutdown()
    }

    @Test func localInspectionClaimsDropBeforeLoadingAndRejectsClosedSurface() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("DropIntent-" + UUID().uuidString)
        let a = root.appendingPathComponent("slow", isDirectory: true), b = root.appendingPathComponent("new", isDirectory: true)
        for p in [a,b] { try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: a.appendingPathComponent("D-VIDEO-PACK.json"))
        let bytes = Data("valid".utf8); try bytes.write(to: b.appendingPathComponent("weights.bin"))
        let entry = ModelCatalogEntry(id: "drop-intent", title: "Drop intent fixture", repository: "fixture/local", revision: String(repeating: "a", count: 40),
            files: [.init(path:"weights.bin",size:UInt64(bytes.count),sha256:SHA256.hash(data:bytes).map {String(format:"%02x",$0)}.joined())])
        let library = try await ModelLibrary(stateDirectory:root.appendingPathComponent("state"),catalog:[entry])
        let model = ModelLibraryModel(library:library), firstGate = LocalInspectionGate()
        model.preparedValidator = { _ in await firstGate.wait(); throw CocoaError(.fileReadCorruptFile) }
        let first = Task { await model.chooseLocalFiles(at:a) }
        await firstGate.waitForStart()
        // B has arrived, but its provider has not finished. A must no longer publish.
        let newer = try #require(model.beginLocalInspection())
        await firstGate.open(); await first.value
        #expect(await firstGate.sawCancellation)
        #expect(model.isCurrentLocalInspection(newer) && model.errorMessage == nil && model.localFileSelection == nil)
        await model.chooseLocalFiles(at:b,inspectionID:newer)
        #expect(model.localFileSelection?.directory.standardizedFileURL == b.standardizedFileURL)
        let closingGate = LocalInspectionGate(); var visible = true
        model.preparedValidator = { _ in await closingGate.wait(); throw CocoaError(.fileReadCorruptFile) }
        let closing = Task { await model.chooseLocalFiles(at:a,acceptsResult:{visible}) }
        await closingGate.waitForStart(); visible = false
        await closingGate.open(); await closing.value
        #expect(model.errorMessage == nil && model.localFileSelection == nil)
        // Clearing the old draft must cancel its work immediately. Its eventual
        // completion must not clear the replacement's cancellation handle.
        model.isPresented = true
        let oldGate = LocalInspectionGate(), newGate = LocalInspectionGate()
        model.preparedValidator = { _ in await oldGate.wait(); throw CocoaError(.fileReadCorruptFile) }
        let old = Task { await model.chooseLocalFiles(at: a) }
        await oldGate.waitForStart()
        model.clearLocalDraft()
        model.preparedValidator = { _ in await newGate.wait(); throw CocoaError(.fileReadCorruptFile) }
        let replacement = Task { await model.chooseLocalFiles(at: a) }
        await newGate.waitForStart()
        await oldGate.open(); await old.value
        #expect(await oldGate.sawCancellation)
        model.isPresented = false
        await newGate.open(); await replacement.value
        #expect(await newGate.sawCancellation)
        #expect(model.errorMessage == nil && model.localFileChoices.isEmpty && model.localFileSelection == nil)

        let formGate = LocalInspectionGate()
        model.preparedValidator = { _ in await formGate.wait(); throw CocoaError(.fileReadCorruptFile) }
        let form = Task { await model.chooseLocalFiles(at: a) }
        await formGate.waitForStart()
        form.cancel()
        await formGate.open(); await form.value
        #expect(await formGate.sawCancellation)
        #expect(model.errorMessage == nil && model.localFileChoices.isEmpty && model.localFileSelection == nil)
        #expect((await library.snapshot()).records.isEmpty)
        try await library.shutdown()
    }
}


extension ModelLibraryPresentationTests {
    @Test func sameInstallationRecoveryPreservesTargetGuardAndClearsIntent() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent("RecoverySelection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ModelLibrary(stateDirectory: root)
        let model = ModelLibraryModel(library: library)
        let id = ModelID(), other = ModelID()
        var current = true
        model.presentSelection(selected: id, identity: "exact:model") { _ in }
        model.captureSelectionPresentation("Current conversation") { current }
        #expect(model.selectionDisabled(for: id))
        #expect(!model.selectionDisabled(for: other))
        model.presentSelection(selected: id, identity: "exact:model", allowsReselectingCurrent: true) { _ in }
        model.captureSelectionPresentation("Current conversation") { current }
        #expect(model.selectionID == id && model.selectionIdentity == "exact:model")
        #expect(!model.selectionDisabled(for: id))
        current = false
        #expect(model.selectionDisabled(for: id) && model.selectionDisabled(for: other))
        model.presentManagement()
        #expect(!model.allowsReselectingCurrent && model.selectionID == nil && model.selectionAction == nil)
        model.presentSelection(selected: id) { _ in }
        model.captureSelectionPresentation("New target") { true }
        #expect(model.selectionDisabled(for: id))
        try await library.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    @Test func nestedModelFailureChangesLanguageWithoutLosingCauseArguments() {
        let failure = ModelLibraryError.storage("保存状态文件：raw errno", presentationCode: "model.fileFailure.saveState", arguments: ["systemCode": "28"])
        let arguments = WorkflowIssue.causeArguments(for: failure)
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
    @Test func completedLocalCopyCanRetryThroughUIWithNoNewCopyBudget() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("LocalSpaceRetry-" + UUID().uuidString)
        let source = root.appendingPathComponent("source"), destination = root.appendingPathComponent("library")
        for url in [source, destination] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("exact small copy fixture".utf8)
        try bytes.write(to: source.appendingPathComponent("weights.bin"))
        let entry = ModelCatalogEntry(id: "space-ui", title: "Space fixture", repository: "fixture/ui", revision: String(repeating: "a", count: 40),
            files: [.init(path: "weights.bin", size: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let state = root.appendingPathComponent("state")
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: state, catalog: [entry])
        try await library!.configureRoot(at: destination)
        let selection = try await library!.inspectLocalFiles(at: source, catalogID: entry.id, validatePrepared: nil)
        let copy = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        try await library!.shutdown(); library = nil
        let reopened = try await ModelLibrary(stateDirectory: state, catalog: [entry], availableBytesOverride: 0)
        let model = ModelLibraryModel(library: reopened)
        await model.refresh(); await model.chooseLocalFiles(at: source, catalogID: entry.id)
        let restoredSelection = try #require(model.localFileSelection)
        let space = try #require(await model.localFileSpace(restoredSelection))
        #expect(space.additionalBytes == 0 && space.requiredFreeBytes == 0 && space.availableBytes == 0)
        // This is the real UI consumer and submission, not a duplicate capacity
        // predicate. Real metadata save errors still use the existing retry path.
        #expect(await model.submitLocalFiles(storage: .managed))
        #expect(model.errorMessage == nil)
        #expect(await reopened.snapshot().records.filter { $0.storage == .managed }.map(\.id) == [copy])
        try await reopened.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    @Test(arguments: [false, true])
    func localFormInspectsInitialSourceAfterMountWithoutCopying(restored: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("LocalFormMount-" + UUID().uuidString)
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("unchanged local form source".utf8)
        try bytes.write(to: source.appendingPathComponent("weights.bin"))
        let entry = ModelCatalogEntry(id: "local-form-mount", title: "Local form fixture",
            repository: "fixture/local", revision: String(repeating: "a", count: 40),
            files: [.init(path: "weights.bin", size: UInt64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry])
        let selection = try await library.inspectLocalFiles(at: source, catalogID: entry.id, validatePrepared: nil)
        let id = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        let model = ModelLibraryModel(library: library)
        await model.refresh()
        let before = await library.snapshot()
        #expect(model.canChooseRoot && !model.hasActiveWork)
        let restoredSource = ProjectRestoredModel(id: "restored-source", catalogID: entry.id,
            revision: entry.revision, directory: source, diagnostic: nil)
        var completions = 0
        for _ in 0..<2 {
            model.clearLocalDraft()
            let view = ModelLocalFilesForm(model: model, knownSource: restored ? restoredSource : nil,
                copyingModelID: restored ? nil : id, initialStorage: .managed) { _ in completions += 1 }
            let host = NSHostingView(rootView: AnyView(view))
            host.frame = NSRect(x: 0, y: 0, width: 680, height: 520)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<200 {
                host.layoutSubtreeIfNeeded()
                if model.localFileSelection != nil || model.errorMessage != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.localFileSelection?.catalogID == entry.id)
            #expect(model.localFileSelection?.directory.standardizedFileURL.path == source.standardizedFileURL.path)
            #expect(model.errorMessage == nil && !model.isChoosingLocation)
            // Opening or reopening this known-source form is not copy consent.
            #expect(completions == 0)
            #expect((await library.snapshot()).records == before.records)
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            window.contentView = nil
        }
        #expect(try Data(contentsOf: source.appendingPathComponent("weights.bin")) == bytes)
        try await library.shutdown()
    }
}

extension ModelLibraryPresentationTests {
    @Test(arguments: [ModelStorageKind.external, .managed])
    func completedLocalNoticeFollowsLanguageWithoutRepeatingOperation(storage: ModelStorageKind) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("LocalNotice-" + UUID().uuidString)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let managed = root.appendingPathComponent("library", isDirectory: true)
        for folder in [source, managed] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("exact source for a language-switch receipt".utf8)
        let file = source.appendingPathComponent("weights.bin")
        try bytes.write(to: file)
        let entry = ModelCatalogEntry(id: "local-notice", title: "Local notice fixture",
            repository: "fixture/local", revision: String(repeating: "a", count: 40),
            files: [.init(path: "weights.bin", size: UInt64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("state"), catalog: [entry])
        try await library.configureRoot(at: managed)
        let language = UILanguageStore(preferredLanguages: ["zh-Hans"])
        try language.select("zh-Hans")
        let model = ModelLibraryModel(library: library, language: language)
        await model.refresh()
        await model.chooseLocalFiles(at: source, catalogID: entry.id)
        #expect(await model.submitLocalFiles(storage: storage))
        let key = storage == .managed ? "modelManagement.local.copied" : "modelManagement.local.registered"
        let chinese = try #require(model.preparationNotice)
        #expect(chinese == language.text(key, fallback: ""))
        let completed = await library.snapshot()
        #expect(completed.records.count == (storage == .managed ? 2 : 1))
        #expect(completed.records.filter { $0.storage == .external }.count == 1)
        #expect(completed.records.filter { $0.storage == .managed }.count == (storage == .managed ? 1 : 0))
        #expect(model.globalOperation == nil)

        // This is the same property read by ModelLibraryView. A language change
        // must invalidate that existing observation, not just a later fresh view.
        let invalidated = Mutex(false)
        withObservationTracking {
            _ = model.preparationNotice
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        try language.select("en")
        #expect(invalidated.withLock { $0 })
        #expect(model.preparationNotice == language.text(key, fallback: ""))
        #expect(model.preparationNotice != chinese)
        #expect((await library.snapshot()).records == completed.records)
        #expect(model.localFileSelection == nil && model.globalOperation == nil)

        // Starting another accepted operation still clears the old success,
        // including when that later operation fails its unchanged file check.
        await model.chooseLocalFiles(at: source, catalogID: entry.id)
        try Data(repeating: 0x58, count: bytes.count).write(to: file)
        #expect(!(await model.submitLocalFiles(storage: storage)))
        #expect(model.preparationNotice == nil && model.errorMessage != nil)
        try language.select("zh-Hans")
        #expect(model.preparationNotice == nil)
        try bytes.write(to: file)
        try await library.shutdown()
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
        model.report(WorkflowIssue(secret, code: "model.failure.sourceAccessDenied", arguments: arguments), context: secret)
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
            let failure = try #require(ModelLibraryModel.failure(WorkflowIssue(secret, code: key, arguments: arguments), context: context))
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
