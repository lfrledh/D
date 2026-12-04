import AppKit
import DInference
import DWorkbench
import Foundation
import Observation
import Synchronization
import Testing
@testable import UI

private actor PresentationOutcomeGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private actor PresentationEngine: InferenceEngine {
    let gate: PresentationOutcomeGate
    init(gate: PresentationOutcomeGate) { self.gate = gate }
    func submit(_ request: InferenceRequest, backendID: String) -> InferenceRun {
        InferenceRun(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {}, outcome: { [gate] in
            await gate.wait()
            return .cancelled
        })
    }
}

@Suite @MainActor
struct WorkbenchFacadeTests {
    @Test func opensSameDirectoryThroughFinderReferenceAndPanelURL() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Alias.dproject", isDirectory: true)
        let service = session(gate: PresentationOutcomeGate())
        let facade = WorkbenchModel(projectSession: service)
        await service.createProject(at: path)
        let project = try #require(service.manifest?.effectiveInstanceID)
        #expect(await facade.requestClose())
        let fileReference = try #require((path as NSURL).fileReferenceURL())
        let pathWithoutDirectoryHint = URL(fileURLWithPath: path.path, isDirectory: false)
        for (kind, incoming) in [("file reference", fileReference), ("path without directory hint", pathWithoutDirectoryHint), ("directory", path)] {
            let intent = facade.beginNavigationIntent()
            let before = service.workflowOpeningID
            let opened = await facade.openProject(at: incoming)
            let selected = incoming.standardizedFileURL.resolvingSymlinksInPath()
            let active = service.currentStore?.rootURL.standardizedFileURL.resolvingSymlinksInPath()
            #expect(opened, "Opening \(kind): URL equal=\(active == selected), path equal=\(active?.path == selected.path), issue=\(service.errorCode ?? "none")")
            #expect(service.workflowOpeningID != before)
            #expect(service.manifest?.effectiveInstanceID == project)
            let receipt = try #require(facade.finderPresentation(for: intent))
            #expect(facade.ownsFinderPresentation(receipt))
        }
        let bad = root.appendingPathComponent("Missing.dproject", isDirectory: true)
        let opening = service.workflowOpeningID
        #expect(await !facade.openProject(at: bad))
        #expect(service.workflowOpeningID == opening)
        #expect(await facade.requestClose())
    }

    @Test func finderCompletionBelongsToItsProjectAndLatestWorkbenchIntent() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = session(gate: PresentationOutcomeGate())
        let facade = WorkbenchModel(projectSession: service)
        await service.createProject(at: root.appendingPathComponent("A.dproject"))
        let intent = facade.beginNavigationIntent()
        let receipt = try #require(facade.finderPresentation(for: intent))
        #expect(facade.ownsFinderPresentation(receipt))
        // Later navigation may supersede the open while project loading is suspended.
        let gate = PresentationOutcomeGate()
        let staleIntentWasRejected = Task { await gate.wait(); return facade.finderPresentation(for: intent) == nil }
        let newer = facade.beginNavigationIntent()
        await gate.open()
        #expect(await staleIntentWasRejected.value)
        #expect(!facade.ownsFinderPresentation(receipt))
        let a = try #require(facade.finderPresentation(for: newer))
        await service.createProject(at: root.appendingPathComponent("B.dproject"))
        #expect(!facade.ownsFinderPresentation(a))
        let b = try #require(facade.finderPresentation(for: newer))
        #expect(facade.ownsFinderPresentation(b))
        facade.usesProjectQuick = false
        #expect(!facade.applyFinderPresentation(a))
        #expect(!facade.presentOpenedFinderProject(for: intent))
        #expect(facade.workbenchEntry == .quick)
        #expect(!facade.usesProjectQuick)
        // No attached view or delivery callback is needed to obtain the destination.
        #expect(facade.presentOpenedFinderProject(for: newer))
        #expect(!facade.presentOpenedFinderProject(for: newer))
        #expect(facade.workbenchEntry == .workflow)
        #expect(facade.usesProjectQuick)
        facade.workbenchEntry = .quick
        #expect(!facade.applyFinderPresentation(b))
        #expect(facade.workbenchEntry == .quick)
        await facade.closeProject()
        #expect(!facade.ownsFinderPresentation(b))
    }

    @Test func migratedDraftNamesAndStateFollowLanguageWithoutRenamingSavedUserContent() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let folder = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = PresentationOutcomeGate(), language = UILanguageStore(preferredLanguages: ["en"])
        let service = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: PresentationEngine(gate: gate), backendID: "fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        }, settings: UserDefaults(suiteName: "D.DraftLanguage.\(UUID())")!)
        let facade = WorkbenchModel(projectSession: service, language: language)
        await service.createProject(at: folder.appendingPathComponent("Drafts.dproject"))
        await facade.createTextDocument()
        let first = try #require(service.activeDocumentID)
        #expect(service.presentedDocument?.name == "New Draft")
        #expect(facade.textModelDisplayStatus.hasPrefix("Choose a Qwen2.5"))
        #expect(facade.textDocumentSaveStatus == "Draft saved in the project")
        try language.select("zh-Hans")
        await facade.createTextDocument()
        #expect(service.presentedDocument?.name == "新文稿")
        #expect(service.manifest?.documents.first { $0.id == first }?.name == "New Draft")
        #expect(facade.textDocumentSaveStatus == "正文已保存在项目中")
        #expect(await service.requestClose())
    }

    @Test func documentErrorKeepsSemanticReasonAndClearsItWithTheMessage() {
        let service = session(gate: PresentationOutcomeGate())
        let original = "原声备注或片段输入尚未提交。请保存，或明确放弃这些输入后再切换。"
        service.presentDocumentError(WorkflowIssue(original, code: "audio.navigation.unsubmitted"))
        #expect(service.errorMessage == original)
        #expect(service.errorCode == "audio.navigation.unsubmitted")
        let english = UILanguageStore(preferredLanguages: ["en"])
        #expect(english.text("audio.navigation.unsubmitted", fallback: "missing")
            .hasPrefix("There are unsubmitted audio notes or clip inputs."))
        service.errorMessage = "different failure"
        #expect(service.errorCode == nil)
        service.clearError()
        #expect(service.errorMessage == nil && service.errorCode == nil)
    }

    @Test func recentNavigationReportsOnlyFreshFailuresEvenWhenMessageRepeats() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let folder = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = session(gate: PresentationOutcomeGate()), facade = WorkbenchModel(projectSession: service)
        let project = folder.appendingPathComponent("Broken.dproject")
        await service.createProject(at: project)
        let recent = try #require(facade.recentProjects.first)
        #expect(await service.requestClose())
        try Data("{broken".utf8).write(to: project.appendingPathComponent(ProjectStore.manifestFilename))
        var failures: [WorkflowIssue] = []
        facade.errorMessage = "previous error"
        #expect(!(await facade.openRecentProject(id: "invalid", onFailure: { failures.append($0) })))
        #expect(failures.isEmpty)
        #expect(!(await facade.openRecentProject(id: recent.id, onFailure: { failures.append($0) })))
        #expect(failures.count == 1)
        let first = failures.first?.reason
        #expect(!(await facade.openRecentProject(id: recent.id, onFailure: { failures.append($0) })))
        #expect(failures.count == 2 && failures.last?.reason == first)
    }

    private func session(gate: PresentationOutcomeGate) -> ProjectSession {
        let engine = PresentationEngine(gate: gate)
        return ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "presentation.fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: UserDefaults(suiteName: "D.Presentation.\(UUID())")!)
    }

    @Test func facadeBindingsObserveServiceChangesWithoutDuplicatingState() {
        let service = session(gate: PresentationOutcomeGate())
        let facade = WorkbenchModel(projectSession: service)
        let changed = Mutex(false)
        withObservationTracking { _ = facade.prompt } onChange: { changed.withLock { $0 = true } }
        service.prompt = "Changed by a headless caller"
        #expect(changed.withLock { $0 })
        #expect(facade.prompt == service.prompt)
        facade.seedText = "-"
        #expect(service.seedText == "-")
    }

    @Test func scheduledGenerationRejectsNavigationABAEvenWhenGenerationIsStillAvailable() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let folder = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcomeGate = PresentationOutcomeGate()
        let service = session(gate: outcomeGate)
        await service.createProject(at: folder.appendingPathComponent("Navigation.dproject"))
        await service.registerModel(at: folder)
        service.prompt = "A remains available"
        let facade = WorkbenchModel(projectSession: service)
        let epoch = service.navigationEpoch, id = try #require(service.activeDocumentID)
        #expect(facade.canRunVisibleGeneration)
        let dispatchGate = PresentationOutcomeGate()
        let scheduled = Task {
            await dispatchGate.wait()
            return await facade.generateCaptured(mode: .image, epoch: epoch, documentID: id)
        }
        await service.createDocument(name: "B")
        await service.selectDocument(id: id)
        #expect(facade.canRunVisibleGeneration && service.navigationEpoch != epoch)
        await dispatchGate.open()
        #expect(!(await scheduled.value))
        #expect(service.manifest?.jobs.isEmpty == true)
        await outcomeGate.open()
        #expect(await facade.generateCaptured(mode: .image, epoch: service.navigationEpoch, documentID: id))
        let deadline = ContinuousClock.now + .seconds(5)
        while service.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(service.manifest?.jobs.count == 1)
        #expect(!service.isBusy)
        #expect(await service.requestClose())
    }

    @Test func removingPresentationDoesNotCancelOrAbandonAnOwnedTask() async throws {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("presentation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = PresentationOutcomeGate()
        let service = session(gate: gate)
        await service.createProject(at: folder.resolvingSymlinksInPath().appendingPathComponent("Headless.dproject"))
        try #require(service.manifest != nil, Comment(rawValue: service.errorMessage ?? "Project unavailable"))
        await service.registerModel(at: folder)
        var facade: WorkbenchModel? = WorkbenchModel(projectSession: service)
        facade?.prompt = "This job belongs to the application service"
        await facade?.generate()
        #expect(service.isBusy)
        weak let previousFacade = facade
        facade = nil
        #expect(previousFacade == nil)
        #expect(service.isBusy)
        await gate.open()
        let deadline = ContinuousClock.now + .seconds(5)
        while service.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!service.isBusy)
        let replacement = WorkbenchModel(projectSession: service)
        #expect(replacement.manifest?.jobs.first?.state == .cancelled)
        #expect(await service.requestClose())
    }
    @Test func facadeDocumentsAndComparisonKeepPersistentSelectionIndependent() async throws {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("exploration-presentation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.resolvingSymlinksInPath().appendingPathComponent("Exploration.dproject")
        let firstDocument = ProjectDocument(name: "First")
        let secondDocument = ProjectDocument(name: "Second")
        var assets: [ProjectAsset] = []
        var jobs: [ProjectJob] = []
        for index in 0..<2 {
            let jobID = UUID()
            let relative = "Tasks/\(jobID)-\(UUID())/image.png"
            let location = project.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<8 { for x in 0..<8 { bitmap.setColor(index == 0 ? .red : .blue, atX: x, y: y) } }
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: location)
            let asset = ProjectAsset(jobID: jobID, relativePath: relative, name: "Candidate \(index)")
            assets.append(asset)
            jobs.append(ProjectJob(id: jobID, documentID: firstDocument.id,
                request: .init(id: jobID, model: .init(directory: folder), input: .image(.init(
                    prompt: "Actual recipe \(index)", width: 512, height: 512, steps: 4, guidanceScale: 1, seed: UInt64(index)))),
                state: .completed, artifactIDs: [asset.id]))
        }
        var first = firstDocument
        first.selectedAssetID = assets[0].id
        let manifest = ProjectManifest(name: "Exploration", jobs: jobs, assets: assets,
            documents: [first, secondDocument], activeDocumentID: first.id)
        try JSONEncoder().encode(manifest).write(to: project.appendingPathComponent("project.json"))
        let service = session(gate: PresentationOutcomeGate())
        let facade = WorkbenchModel(projectSession: service)
        await facade.openProject(at: project)
        try #require(facade.manifest != nil, Comment(rawValue: facade.errorMessage ?? "No project"))
        #expect(facade.selectedAssetID == assets[0].id)
        facade.beginEditing()
        #expect(!(await facade.requestClose()))
        #expect(facade.editorCloseAttempted)
        #expect(facade.manifest != nil)
        facade.endEditing()
        facade.toggleComparisonCandidate(assets[0].id)
        facade.toggleComparisonCandidate(assets[1].id)
        facade.beginComparison()
        #expect(facade.isComparing)
        #expect(facade.comparisonAssetIDs == assets.map(\.id))
        #expect(facade.selectedAssetID == assets[0].id)
        await facade.endComparison()
        #expect(facade.selectedAssetID == assets[0].id)
        await facade.updateAsset(id: assets[1].id, name: "Chosen blue", note: "Better silhouette", isFavorite: true)
        await facade.adoptAsset(assets[1].id)
        await facade.selectAsset(assets[1].id)
        await facade.switchDocument(to: secondDocument.id)
        #expect(facade.visibleAssets.isEmpty)
        await facade.showAllArtworks()
        #expect(facade.visibleAssets.count == 2)
        await facade.selectAsset(assets[0].id)
        await facade.switchDocument(to: first.id)
        #expect(facade.selectedAssetID == assets[1].id)
        #expect(facade.activeDocument?.adoptedAssetID == assets[1].id)
        await facade.createDocument(name: "Third")
        await facade.renameDocument(id: try #require(facade.activeDocumentID), name: "Renamed")
        #expect(facade.documents.last?.name == "Renamed")
        #expect(await facade.requestClose())
        await facade.openProject(at: project)
        #expect(facade.documents.last?.name == "Renamed")
        #expect(facade.manifest?.assets.last?.name == "Chosen blue")
        #expect(facade.manifest?.assets.last?.note == "Better silhouette")
        #expect(facade.manifest?.assets.last?.isFavorite == true)
        #expect(await facade.requestClose())
    }

}
