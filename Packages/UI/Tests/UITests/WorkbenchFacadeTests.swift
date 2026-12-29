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

    enum SwitchCase: CaseIterable { case save, discard, cancel, saveFailure, clean }

    @Test(arguments: SwitchCase.allCases)
    func finderSwitchProtectsNamedProject(_ scenario: SwitchCase) async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.dproject"), b = root.appendingPathComponent("B.dproject")
        let relocated = root.appendingPathComponent("Unavailable.dproject")
        let second = try await ProjectStore.create(at: b, name: "B")
        try await second.close()
        let service = session(gate: PresentationOutcomeGate())
        let facade = WorkbenchModel(projectSession: service)
        await facade.createProject(at: a)
        let first = try #require(service.currentStore)
        let original = service.prompt
        let document = try #require(service.activeDocumentID)
        if scenario != .clean { facade.prompt = "Unsaved change" }
        var prompted = 0
        let opened = await facade.openProject(at: b, confirmUnsaved: {
            prompted += 1
            #expect(service.currentStore === first)
            #expect(service.activeDocumentID == document)
            // A remains exclusively owned; B has not been acquired. A long-running
            // sheet must not silently save changes during the usual 400ms debounce.
            #expect(Self.lockHeld(at: a) == true)
            #expect(Self.lockHeld(at: b) == false)
            try? await Task.sleep(for: .milliseconds(450))
            #expect(await first.snapshot().documents.first(where: { $0.id == document })?.draft.prompt == original)
            switch scenario {
            case .discard: return .discard
            case .cancel, .clean: return .cancel
            case .saveFailure:
                do { try FileManager.default.moveItem(at: a, to: relocated) }
                catch { Issue.record(error) }
                return .save
            case .save: return .save
            }
        })
        #expect(prompted == (scenario == .clean ? 0 : 1))
        if scenario == .cancel || scenario == .saveFailure {
            #expect(!opened)
            #expect(service.currentStore === first)
            #expect(Self.lockHeld(at: scenario == .saveFailure ? relocated : a) == true)
            #expect(Self.lockHeld(at: b) == false)
            #expect(facade.prompt == "Unsaved change")
            if scenario == .saveFailure {
                #expect(service.errorCode == "state.context.projectCloseSaveIncomplete")
                try FileManager.default.moveItem(at: relocated, to: a)
            }
            // Stay in A without an explicit save. The paused writer must resume after
            // Cancel and after a failed Save once the same QA volume is accessible.
            let deadline = ContinuousClock.now + .seconds(3)
            while await first.snapshot().documents.first(where: { $0.id == document })?.draft.prompt != "Unsaved change",
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(await first.snapshot().documents.first(where: { $0.id == document })?.draft.prompt == "Unsaved change")
        } else {
            #expect(opened)
            #expect(service.manifest?.name == "B")
            #expect(Self.lockHeld(at: b) == true)
            let reopened = try await ProjectStore.open(at: a)
            let saved = await reopened.snapshot()
            #expect(saved.documents.first(where: { $0.id == document })?.draft.prompt ==
                    (scenario == .save ? "Unsaved change" : original))
            try await reopened.close()
        }
        #expect(await facade.requestClose())
    }

    private static func lockHeld(at project: URL) -> Bool? {
        let fd = Darwin.open(project.appendingPathComponent(".project.lock").path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK ? true : nil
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
        facade.presentOpenedFinderProject(for: intent)
        #expect(facade.workbenchEntry == .quick)
        #expect(!facade.usesProjectQuick)
        // No attached view or delivery callback is needed to obtain the destination.
        facade.presentOpenedFinderProject(for: newer)
        #expect(facade.workbenchEntry == .workflow)
        #expect(facade.usesProjectQuick)
        facade.workbenchEntry = .quick
        #expect(!facade.applyFinderPresentation(b))
        #expect(facade.workbenchEntry == .quick)
        _ = await facade.requestClose()
        #expect(!facade.ownsFinderPresentation(b))
    }

    @Test func savedDraftNamesSurviveProjectCloseAndReopen() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let folder = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = PresentationOutcomeGate()
        let service = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: PresentationEngine(gate: gate), backendID: "fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        }, settings: UserDefaults(suiteName: "D.DraftLanguage.\(UUID())")!)
        let url = folder.appendingPathComponent("Drafts.dproject")
        await service.createProject(at: url)
        await service.createTextDocument(name: "New Draft")
        let first = try #require(service.activeDocumentID)
        await service.createTextDocument(name: "新文稿")
        let second = try #require(service.activeDocumentID)
        #expect(first != second)
        try #require(await service.requestClose())
        try #require(await service.openProject(at: url) != nil)
        #expect(service.manifest?.documents.first { $0.id == first }?.name == "New Draft")
        #expect(service.manifest?.documents.first { $0.id == second }?.name == "新文稿")
        #expect(await service.requestClose())
    }

    @Test func documentErrorKeepsSemanticReasonAndClearsItWithTheMessage() {
        let service = session(gate: PresentationOutcomeGate())
        let original = "原声备注或片段输入尚未提交。请保存，或明确放弃这些输入后再切换。"
        service.presentDocumentError(DIssue(original, code: "audio.navigation.unsubmitted"))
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
        var failures: [DIssue] = []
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
    @Test func documentSelectionAndCandidateEditsSurviveProjectReopen() async throws {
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
        await facade.updateAsset(id: assets[1].id, name: "Chosen blue", note: "Better silhouette", isFavorite: true)
        await facade.adoptAsset(assets[1].id)
        await facade.selectAsset(assets[1].id)
        try #require(!facade.isChangingProject && !facade.refuseEditorClose())
        #expect(await facade.projectSession.selectDocument(id: secondDocument.id))
        #expect(facade.visibleAssets.isEmpty)
        await facade.showAllArtworks()
        #expect(facade.visibleAssets.count == 2)
        await facade.selectAsset(assets[0].id)
        try #require(!facade.isChangingProject && !facade.refuseEditorClose())
        #expect(await facade.projectSession.selectDocument(id: first.id))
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
