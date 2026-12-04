import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
import OSLog
import UniformTypeIdentifiers

/// Presentation facade: native panels and view bindings live here. ProjectSession retains
/// every task and persistence transaction independently of this facade or any SwiftUI view.
@MainActor @Observable
public final class WorkbenchModel {
    // Local one-run R8 diagnostic. Only in-memory and window identities and fixed program states.
    public static func r8FinderEvent(_ phase: String, window: NSWindow? = nil, owner: WorkbenchModel? = nil,
                                     mount: Int = 0, detail: String = "") {
        let parts = ["R8HF", "phase=" + phase, "at=" + String(ProcessInfo.processInfo.systemUptime),
                     "wid=" + String(window?.windowNumber ?? -1), "visible=" + String(window?.isVisible == true),
                     "main=" + String(window?.isMainWindow == true), "appMain=" + String(NSApp.mainWindow?.windowNumber ?? -1),
                     "owner=" + String(owner.map { ObjectIdentifier($0).hashValue } ?? 0), "mount=" + String(mount), detail]
        let text = parts.joined(separator: " ")
        Logger(subsystem: "D.Workbench", category: "R8H2Warm").notice("\(text, privacy: .public)")
    }

    /// Shared by project-open delivery and the workbench that owns the visible destination.
    public private(set) var navigationIntent = UUID()

    private(set) var pendingFinderPresentation: FinderPresentation?

    @discardableResult public func beginNavigationIntent() -> UUID {
        pendingFinderPresentation = nil
        navigationIntent = UUID()
        return navigationIntent
    }

    public struct FinderPresentation: Equatable {
        let intent: UUID
        let instance: UUID
    }

    public func finderPresentation(for intent: UUID) -> FinderPresentation? {
        guard navigationIntent == intent, let instance = manifest?.effectiveInstanceID else { return nil }
        return FinderPresentation(intent: intent, instance: instance)
    }

    public func presentOpenedFinderProject(for intent: UUID) {
        guard let receipt = finderPresentation(for: intent) else {
            Self.r8FinderEvent("publishRejected", owner: self, detail: "intent=\(navigationIntent == intent) manifest=\(manifest != nil)")
            return
        }
        pendingFinderPresentation = receipt
        Self.r8FinderEvent("published", owner: self)
    }

    func consumeFinderPresentation(_ request: FinderPresentation) -> Bool {
        guard pendingFinderPresentation == request else { return false }
        pendingFinderPresentation = nil
        return ownsFinderPresentation(request)
    }

    public func ownsFinderPresentation(_ request: FinderPresentation) -> Bool {
        request.intent == navigationIntent && request.instance == manifest?.effectiveInstanceID
    }

    @ObservationIgnored let viewers = WorkflowViewerCoordinator()
    public func suspendContentViewers() { viewers.suspend() }
    var chatDisplaySettings = ChatDisplayPreferencesState()
    @ObservationIgnored var workflowCanvasViews = WorkflowCanvasViewStateStore()
    @ObservationIgnored private var chatReadingState = ChatReadingStateStore()
    func readingState(for chat: ChatController) -> ChatReadingStateStore {
        // A disappearing old view keeps its own state object; it cannot rebind or
        // erase the new project's snapshots through a late lifecycle callback.
        if !chatReadingState.isOwned(by: chat) {
            chatReadingState = ChatReadingStateStore()
            chatReadingState.bind(chat)
        }
        return chatReadingState
    }
    public let language: UILanguageStore?
    private func nativeText(_ key: String, arguments: [String: String] = [:]) -> String { workflowText(language, "workbench.native." + key, arguments: arguments) }
    private func reportNativeIssue(_ key: String, arguments: [String: String] = [:]) {
        projectSession.reportIssue(.init(nativeText(key, arguments: arguments), code: "workbench.native." + key, arguments: arguments))
    }
    public let projectSession: ProjectSession
    public let audioRecordingEnabled: Bool
    private let audioPanels: any AudioWorkbenchPanelProviding
    private var isChoosingLocation = false
    public private(set) var hasPendingEditor = false
    public private(set) var editorCloseAttempted = false
    private var pendingEditorCount = 0

    public func beginEditing() { pendingEditorCount += 1; hasPendingEditor = true; editorCloseAttempted = false }
    public func endEditing() { pendingEditorCount = max(0, pendingEditorCount - 1); hasPendingEditor = pendingEditorCount > 0; editorCloseAttempted = false }
    public func refuseEditorClose() -> Bool {
        guard hasPendingEditor else { return false }
        editorCloseAttempted = true
        NSSound.beep()
        return true
    }

    public var creatorMode: CreatorMode { projectSession.creatorMode }
    public var availableCreatorModes: [CreatorMode] { projectSession.availableCreatorModes }
    public var presentedDocument: ProjectDocument? { projectSession.presentedDocument }
    public var recentProjects: [RecentProjectSummary] {
        let entries = projectSession.recentProjects.map { RecentProjectSummary(id: $0.id.uuidString, name: $0.name, detail: nativeText("recent.open")) }
        if entries.isEmpty && projectSession.hasLegacyRecentProject {
            return [RecentProjectSummary(id: "last-project", name: nativeText("recent.last"), detail: nativeText("recent.openLegacy"))]
        }
        return entries
    }
    @discardableResult public func openRecentProject(id: String, onFailure: ((WorkflowIssue) -> Void)? = nil) async -> Bool {
        guard !isChangingProject, !isChoosingLocation, !refuseEditorClose() else { return false }
        projectSession.clearError()
        if id == "last-project" {
            guard projectSession.manifest == nil else { return false }
            viewers.suspend()
            await projectSession.restoreLastProject()
            reportNavigationFailure(onFailure)
            return projectSession.manifest != nil && projectSession.errorMessage == nil
        }
        guard let id = UUID(uuidString: id) else { return false }
        viewers.suspend()
        let opened = await projectSession.openRecentProject(id: id)
        if !opened { reportNavigationFailure(onFailure) }
        return opened
    }
    public func switchCreatorMode(_ mode: CreatorMode) async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        if await projectSession.selectCreatorMode(mode) { invalidateComparison() }
    }
    public func createVisibleDocument() async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        switch creatorMode {
        case .image: await createDocument()
        case .text: await createTextDocument()
        case .audio: await createAudioCreation()
        case .video: await createVideoCreation()
        }
    }
    public var visibleGenerationTitle: String {
        switch creatorMode { case .image: nativeText("action.image"); case .text: showingTextSources ? nativeText("action.sources") : nativeText("action.rewrite"); case .audio: nativeText("action.audio"); case .video: nativeText("action.video") }
    }
    public var showingTextSources = false
    public var canRunVisibleGeneration: Bool {
        guard presentedDocument != nil, !isChangingProject, !hasPendingEditor else { return false }
        return switch creatorMode { case .image: projectSession.canGenerate; case .text: showingTextSources ? projectSession.canAskTextSources : projectSession.canRewriteText; case .audio: projectSession.canGenerateAudioCreation; case .video: projectSession.canGenerateVideoCreation }
    }
    /// Checks at actual async execution, not when the menu closure was first rendered.
    @discardableResult public func generateCaptured(mode: CreatorMode, epoch: UInt64, documentID: UUID?, sourcesMode: Bool? = nil) async -> Bool {
        guard mode == creatorMode, epoch == projectSession.navigationEpoch,
              documentID == presentedDocument?.id, canRunVisibleGeneration else { return false }
        if let sourcesMode, mode == .text, sourcesMode != showingTextSources { return false }
        switch mode {
        case .video:
            guard let documentID else { return false }
            await projectSession.generateVideoCreation(contextID: projectSession.videoCreationContextID, documentID: documentID)
        case .image: await generate()
        case .text: if showingTextSources { await projectSession.askTextSources() } else { await projectSession.rewriteText() }
        case .audio:
            guard let documentID else { return false }
            await projectSession.generateAudioCreation(contextID: projectSession.audioCreationContextID, documentID: documentID)
        }
        return true
    }

    public func generateVisible() async {
        guard canRunVisibleGeneration else { return }
        switch creatorMode {
        case .video:
            guard let id = presentedDocument?.id else { return }
            await projectSession.generateVideoCreation(contextID: projectSession.videoCreationContextID, documentID: id)
        case .image: await generate()
        case .text: if showingTextSources { await projectSession.askTextSources() } else { await projectSession.rewriteText() }
        case .audio:
            guard let id = presentedDocument?.id else { return }
            await projectSession.generateAudioCreation(contextID: projectSession.audioCreationContextID, documentID: id)
        }
    }

    public var manifest: ProjectManifest? { projectSession.manifest }
    public var projectURL: URL? { projectSession.projectURL }
    public var modelName: String? { projectSession.modelName }
    public var modelStatus: String { projectSession.modelStatusCode.map { workflowText(language, $0) } ?? projectSession.modelStatus }
    public var selectedModelID: ModelID? { projectSession.selectedModelID }
    public var imageProfile: ImageModelProfile { projectSession.imageProfile }
    public var imageCapability: ImageExecutionCapability { projectSession.imageCapability }
    public var imageSettings: ImageGenerationSettings {
        get { projectSession.imageSettings }
        set { projectSession.imageSettings = newValue }
    }
    public var imageConfigurationError: String? { projectSession.imageConfigurationError }
    public var referenceImageAsset: ProjectAsset? { projectSession.referenceImageAsset }
    public var canUseSelectedImageReference: Bool {
        !isChangingProject && creatorMode == .image && activeDocument?.kind == .image && selectedAsset?.mediaType == "image/png"
    }
    public func useSelectedImageReference(documentID: UUID, navigationEpoch: UInt64) async {
        guard canUseSelectedImageReference, let id = selectedAsset?.id else { return }
        await projectSession.setImageReference(id, documentID: documentID, navigationEpoch: navigationEpoch)
    }
    public func clearImageReference(documentID: UUID, navigationEpoch: UInt64) async {
        await projectSession.setImageReference(nil, documentID: documentID, navigationEpoch: navigationEpoch)
    }
    public func chooseImageReference(documentID originID: UUID, navigationEpoch originEpoch: UInt64) async {
        guard !isChangingProject, let projectID = manifest?.id, let projectURL,
              let documentID = activeDocumentID, activeDocument?.kind == .image, creatorMode == .image,
              documentID == originID, projectSession.navigationEpoch == originEpoch else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("referencePNG.title")
        panel.message = nativeText("referencePNG.message")
        panel.allowedContentTypes = [.png]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url else { return }
        guard manifest?.id == projectID, self.projectURL == projectURL, activeDocumentID == documentID,
              creatorMode == .image, projectSession.navigationEpoch == originEpoch else {
            reportNativeIssue("referenceChanged")
            return
        }
        await projectSession.importImageReference(at: url, name: url.deletingPathExtension().lastPathComponent,
                                                 documentID: documentID, navigationEpoch: originEpoch)
    }
    public var executionRecommendations: ExecutionRecommendations? {
        .forMemory(bytes: ProcessInfo.processInfo.physicalMemory)
    }

    public var prompt: String {
        get { projectSession.prompt }
        set { projectSession.prompt = newValue }
    }
    public var randomSeed: Bool {
        get { projectSession.randomSeed }
        set { projectSession.randomSeed = newValue }
    }
    public var seedText: String {
        get { projectSession.seedText }
        set { projectSession.seedText = newValue }
    }
    public var selectedAssetID: UUID? { projectSession.selectedAssetID }
    public var documents: [ProjectDocument] { projectSession.documents }
    public var activeDocumentID: UUID? { projectSession.activeDocumentID }
    public var activeDocument: ProjectDocument? { projectSession.activeDocument }
    public var showingAllArtworks: Bool { projectSession.showingAllArtworks }
    public private(set) var comparisonSelection: [UUID] = []
    private var comparisonProjectID: UUID?
    private var comparisonProjectURL: URL?
    private var comparisonDocumentID: UUID?
    private var comparisonOriginalAssetID: UUID?
    private var comparisonWasAllArtworks = false
    public private(set) var comparisonAssetIDs: [UUID] = []
    public var visibleAssets: [ProjectAsset] {
        projectSession.visibleAssets
    }
    public var isComparing: Bool { comparisonAssetIDs.count == 2 && comparisonProjectID == manifest?.id && comparisonProjectURL == projectURL }

    public func createTextDocument() async {
        await endComparison()
        await projectSession.createTextDocument(name: nativeText("textDocumentDefault"))
    }
    public var textModelDisplayStatus: String {
        switch projectSession.textModelState {
        case .choose: nativeText("textModel.title")
        case .unavailable: nativeText("textModel.unavailable")
        case .unregistered: nativeText("textModel.unregistered")
        case .verified(let profile): nativeText(profile.validationStatus == .registeredAwaitingRealModelValidation
            ? "textModel.verifiedPending" : "textModel.verified", arguments: ["model": profile.displayTitle])
        }
    }
    public var textDocumentSaveStatus: String {
        guard let text = projectSession.text else { return "" }
        if let error = text.errorMessage { return ChatErrorText.display(error, code: text.errorCode, arguments: text.errorArguments, language: language) }
        return nativeText(text.isSaving ? "text.saving" : text.isDirty ? "text.unsaved" : "text.saved")
    }
    public func createVideoCreation() async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        await endComparison()
        await projectSession.createVideoCreation()
    }
    public func chooseVideoCreationModel(contextID: UUID, documentID: UUID) async {
        guard !isChangingProject, !isBusy,
              projectSession.videoCreationContextID == contextID, activeDocumentID == documentID else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("videoModel.title")
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url,
              projectSession.videoCreationContextID == contextID, activeDocumentID == documentID else { return }
        await projectSession.registerVideoModel(at: url)
    }
    public func exportVideoCreation(id: UUID, contextID: UUID, documentID: UUID) async {
        guard !isChangingProject, !isBusy,
              projectSession.videoCreationContextID == contextID, activeDocumentID == documentID,
              projectSession.videoCreationCandidates.contains(where: { $0.id == id }) else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSSavePanel()
        panel.title = nativeText("videoExport.title"); panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = nativeText("videoExport.filename")
        guard await panel.begin() == .OK, let url = panel.url,
              projectSession.videoCreationContextID == contextID, activeDocumentID == documentID else { return }
        await projectSession.exportVideoCreationAsset(id: id, to: url, contextID: contextID, documentID: documentID)
    }
    public func videoCreationActions(contextID: UUID, documentID: UUID) -> VideoCreationActions {
        let session = projectSession, epoch = session.navigationEpoch
        let current = { session.navigationEpoch == epoch && session.videoCreationContextID == contextID
            && session.activeDocumentID == documentID && session.creatorMode == .video }
        return VideoCreationActions(
            generate: { Task { guard current() else { return }; await session.generateVideoCreation(contextID: contextID, documentID: documentID) } },
            cancel: { Task { guard current() else { return }; await session.cancelVideoCreation(contextID: contextID, documentID: documentID) } },
            save: { Task { guard current() else { return }; _ = await session.saveVideoCreation(contextID: contextID, documentID: documentID) } },
            chooseModel: { Task { guard current() else { return }; await self.chooseVideoCreationModel(contextID: contextID, documentID: documentID) } },
            stop: { guard current() else { return }; session.stopVideoPreview() },
            select: { id in Task { guard current() else { return }; await session.mutateVideoCreationCandidate(.select(id), contextID: contextID, documentID: documentID) } },
            adopt: { id in Task { guard current() else { return }; await session.mutateVideoCreationCandidate(.adopt(id), contextID: contextID, documentID: documentID) } },
            preview: { id in Task { guard current() else { return }; await session.previewVideoAsset(id: id, contextID: contextID, documentID: documentID) } },
            export: { id in Task { guard current() else { return }; await self.exportVideoCreation(id: id, contextID: contextID, documentID: documentID) } },
            reject: { id, value in Task { guard current() else { return }; await session.mutateVideoCreationCandidate(.reject(id, value), contextID: contextID, documentID: documentID) } })
    }

    public func createAudioCreation(sourceAssetID: UUID? = nil) async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        await endComparison()
        await projectSession.createAudioCreation(sourceAssetID: sourceAssetID)
    }

    public func chooseAudioCreationModel(contextID: UUID, documentID: UUID) async {
        guard !isChangingProject, !isBusy,
              projectSession.audioCreationContextID == contextID, activeDocumentID == documentID else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("soundModel.title")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url,
              projectSession.audioCreationContextID == contextID, activeDocumentID == documentID else { return }
        await projectSession.registerAudioModel(at: url)
    }

    public func exportAudioCreation(id: UUID, contextID: UUID, documentID: UUID) async {
        guard !isChangingProject, !isBusy,
              projectSession.audioCreationContextID == contextID, activeDocumentID == documentID,
              let asset = manifest?.assets.first(where: { $0.id == id }),
              let format = asset.metadata.audio?.format else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSSavePanel()
        panel.title = nativeText("soundExport.title")
        panel.allowedContentTypes = [format.container == .caf ? UTType(filenameExtension: "caf")! : .wav]
        panel.nameFieldStringValue = nativeText("soundExport.filename", arguments: ["extension": format.container == .caf ? "caf" : "wav"])
        guard await panel.begin() == .OK, let url = panel.url,
              projectSession.audioCreationContextID == contextID, activeDocumentID == documentID else { return }
        await projectSession.exportAudioCreationAsset(id: id, to: url, contextID: contextID, documentID: documentID)
    }

    public func importMusicCondition(contextID: UUID, documentID: UUID) async {
        let session = projectSession
        guard !isChangingProject, !isBusy, session.audioCreationContextID == contextID,
              activeDocumentID == documentID, let draft = session.audioCreationDraft,
              draft.profile == .conditionedMusic else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("melodyImport.title")
        panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do {
            let imported = try ProjectStore.readMusicCondition(at: url)
            guard session.audioCreationContextID == contextID, activeDocumentID == documentID,
                  session.audioCreationDraft?.revision == draft.revision else { throw CancellationError() }
            var updated = draft; updated.music = imported.draft; updated.durationText = imported.durationText
            session.updateAudioCreationDraft(updated, contextID: contextID, documentID: documentID)
        } catch { projectSession.reportIssue(.init(error.localizedDescription, code: "workbench.native.melodyImport.failed", arguments: WorkflowIssue.causeArguments(for: error))) }
    }

    public func exportMusicCondition(contextID: UUID, documentID: UUID) async {
        let session = projectSession
        guard !isChangingProject, !isBusy, session.audioCreationContextID == contextID,
              activeDocumentID == documentID, let draft = session.audioCreationDraft,
              draft.profile == .conditionedMusic, let music = draft.music else { return }
        do {
            let data = try MusicConditionFile.encode(music, durationText: draft.durationText)
            isChoosingLocation = true
            defer { isChoosingLocation = false }
            let panel = NSSavePanel(); panel.title = nativeText("melodyExport.title")
            panel.nameFieldStringValue = nativeText("melodyExport.filename")
            guard await panel.begin() == .OK, let url = panel.url,
                  session.audioCreationContextID == contextID, activeDocumentID == documentID else { return }
            try ProjectStore.publishMusicCondition(data, to: url)
        } catch { projectSession.reportIssue(.init(error.localizedDescription, code: "workbench.native.melodyExport.failed", arguments: WorkflowIssue.causeArguments(for: error))) }
    }

    /// Every callback captures the rendered project/document identity before any file panel or await.
    public func exportPitchAnalysis() async {
        let session = projectSession
        guard !isChangingProject, !isBusy, let documentID = activeDocumentID,
              let assetID = session.pitchResultAssetID else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSSavePanel()
        panel.title = nativeText("pitchExport.title")
        panel.nameFieldStringValue = nativeText("pitchExport.filename")
        guard await panel.begin() == .OK, let url = panel.url,
              activeDocumentID == documentID, session.pitchResultAssetID == assetID else { return }
        await session.exportPitchAnalysis(to: url)
    }

    public func audioCreationActions(contextID: UUID, documentID: UUID) -> AudioCreationActions {
        let session = projectSession
        let epoch = session.navigationEpoch
        let current = { session.navigationEpoch == epoch && session.audioCreationContextID == contextID && session.activeDocumentID == documentID }
        return AudioCreationActions(
            generate: { Task { guard current() else { return }; await session.generateAudioCreation(contextID: contextID, documentID: documentID) } },
            cancel: { Task { guard current() else { return }; await session.cancelAudioCreation(contextID: contextID, documentID: documentID) } },
            save: { Task { _ = await session.saveAudioCreation(contextID: contextID, documentID: documentID) } },
            select: { id in Task { guard current() else { return }; await session.mutateAudioCreationCandidate(.select(id), contextID: contextID, documentID: documentID) } },
            play: { id in Task { guard current() else { return }; await session.playAudioCreationAsset(id: id, contextID: contextID, documentID: documentID) } },
            stop: {
                guard current() else { return }
                guard session.audioCreationContextID == contextID, session.activeDocumentID == documentID else { return }
                session.audioCreationTransport.stopPlayback()
            },
            adopt: { id in Task { guard current() else { return }; await session.mutateAudioCreationCandidate(.adopt(id), contextID: contextID, documentID: documentID) } },
            reject: { id, rejected in Task { guard current() else { return }; await session.mutateAudioCreationCandidate(.reject(id, rejected), contextID: contextID, documentID: documentID) } },
            export: { id in Task { guard current() else { return }; await self.exportAudioCreation(id: id, contextID: contextID, documentID: documentID) } },
            createFrom: { id in Task {
                guard current() else { return }
                guard session.audioCreationContextID == contextID, session.activeDocumentID == documentID else { return }
                await self.createAudioCreation(sourceAssetID: id)
            } },
            chooseModel: { Task { guard current() else { return }; await self.chooseAudioCreationModel(contextID: contextID, documentID: documentID) } },
            importCondition: { Task { guard current() else { return }; await self.importMusicCondition(contextID: contextID, documentID: documentID) } },
            exportCondition: { Task { guard current() else { return }; await self.exportMusicCondition(contextID: contextID, documentID: documentID) } })
    }

    public func chooseTextModel() async {
        guard !isChangingProject, !isBusy else { return }
        let epoch = projectSession.navigationEpoch
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("textModel.title")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, projectSession.navigationEpoch == epoch else { return }
        await projectSession.registerTextModel(at: url)
    }

    public func importTextSource(documentID: UUID, epoch: UInt64) async {
        guard !isChangingProject, projectSession.textSourcesEnabled, projectSession.navigationEpoch == epoch,
              projectSession.activeDocumentID == documentID, projectSession.textSources?.isSaving != true else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("textSource.title")
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url else { return }
        await projectSession.importTextSource(at: url, documentID: documentID, epoch: epoch)
    }

    public func createDocument(name: String? = nil) async {
        await endComparison()
        await projectSession.createDocument(name: name ?? nativeText("documentDefault"))
    }
    public func renameDocument(id: UUID, name: String) async {
        await projectSession.renameDocument(id: id, name: name)
    }
    public func switchDocument(to id: UUID) async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        if await projectSession.selectDocument(id: id) { invalidateComparison() }
    }
    public func showAllArtworks() async { await endComparison(); await projectSession.showAllArtworks() }
    public func selectAsset(_ id: UUID?) async { await projectSession.selectAsset(id) }
    public func updateAsset(id: UUID, name: String? = nil, note: String? = nil, isFavorite: Bool? = nil) async {
        await projectSession.updateCandidate(assetID: id, name: name, isFavorite: isFavorite, note: note)
    }
    public func adoptAsset(_ id: UUID) async { await projectSession.adoptAsset(id: id) }
    public func clearAdoptedAsset(documentID: UUID) async {
        await projectSession.clearAdoptedAsset(documentID: documentID)
    }
    public func revealAsset(_ id: UUID) async {
        if !showingAllArtworks, let asset = manifest?.assets.first(where: { $0.id == id }),
           let job = manifest?.jobs.first(where: { $0.id == asset.jobID }), job.documentID != activeDocumentID {
            await switchDocument(to: job.documentID)
        }
        await selectAsset(id)
    }
    public func forkFromAsset(_ id: UUID) async {
        let originalProjectID = manifest?.id
        var acknowledged = false
        if let warning = projectSession.forkCompatibilityIssue(for: id) {
            let alert = NSAlert()
            alert.messageText = nativeText("fork.title")
            alert.informativeText = workbenchIssueSummary(warning, language: language)
            alert.addButton(withTitle: nativeText("fork.continue"))
            alert.addButton(withTitle: nativeText("fork.cancel"))
            guard await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow) == .alertFirstButtonReturn else { return }
            acknowledged = true
        }
        guard originalProjectID == manifest?.id,
              manifest?.assets.contains(where: { $0.id == id }) == true else { return }
        await endComparison()
        guard originalProjectID == manifest?.id else { return }
        await projectSession.forkDocument(from: id, acknowledgeCurrentModel: acknowledged, name: nativeText("fork.documentDefault"))
    }
    public func toggleComparisonCandidate(_ id: UUID) {
        if comparisonProjectID != manifest?.id || comparisonProjectURL != projectURL {
            clearComparisonState()
            comparisonProjectID = manifest?.id
            comparisonProjectURL = projectURL
        }
        guard manifest?.assets.contains(where: { $0.id == id }) == true else { return }
        if comparisonSelection.contains(id) { comparisonSelection.removeAll { $0 == id } }
        else if comparisonSelection.count < 2 { comparisonSelection.append(id) }
    }
    public func beginComparison() {
        let available = Set(manifest?.assets.map(\.id) ?? [])
        guard comparisonSelection.count == 2, comparisonSelection.allSatisfy(available.contains) else { return }
        comparisonDocumentID = activeDocumentID
        comparisonOriginalAssetID = selectedAssetID
        comparisonWasAllArtworks = showingAllArtworks
        comparisonAssetIDs = comparisonSelection
        projectSession.automaticResultSelectionEnabled = false
    }
    public func endComparison() async {
        if isComparing, comparisonDocumentID == activeDocumentID,
           comparisonWasAllArtworks == showingAllArtworks {
            await projectSession.selectAsset(comparisonOriginalAssetID)
        }
        clearComparisonState()
    }
    /// Project replacement invalidates transient presentation without writing to the new store.
    public func invalidateComparison() { clearComparisonState() }
    private func clearComparisonState() {
        comparisonAssetIDs = []; comparisonSelection = []; comparisonProjectID = nil; comparisonProjectURL = nil
        comparisonDocumentID = nil; comparisonOriginalAssetID = nil
        projectSession.automaticResultSelectionEnabled = true
    }

    public var errorMessage: String? {
        get { projectSession.errorMessage }
        set { projectSession.errorMessage = newValue }
    }
    public var isChangingProject: Bool { projectSession.isChangingProject || isChoosingLocation }
    public var isBusy: Bool { projectSession.isBusy }
    public var canGenerate: Bool { projectSession.canGenerate && !isChoosingLocation }
    public var selectedAsset: ProjectAsset? { projectSession.selectedAsset }
    public var selectedJob: ProjectJob? { projectSession.selectedJob }
    public var phases: [UUID: String] { projectSession.phases }
    public var progress: [UUID: Double] { projectSession.progress }
    public var liveStates: [UUID: JobState] { projectSession.liveStates }
    public var assetURLs: [UUID: URL] { projectSession.assetURLs }
    public var activeJobIDs: Set<UUID> { projectSession.activeJobIDs }

    public init(sessionFactory: @escaping @Sendable (URL) async throws -> WorkbenchSession,
                settings: UserDefaults = .standard, modelLibrary: ModelLibrary? = nil,
                displaySettingsOwner: WorkbenchModel? = nil, appearanceDirectory: URL? = nil,
                audioEnabled: Bool = false, audioRecordingEnabled: Bool = false,
                audioTransport: AudioTransport? = nil,
                textSourcesEnabled: Bool = true,
                audioPanels: (any AudioWorkbenchPanelProviding)? = nil, language: UILanguageStore? = nil) {
        self.audioRecordingEnabled = audioRecordingEnabled
        self.language = language
        self.audioPanels = audioPanels ?? NativeAudioWorkbenchPanels(language: language)
        chatDisplaySettings = displaySettingsOwner?.chatDisplaySettings ?? ChatDisplayPreferencesState(settings: settings, appearanceDirectory: appearanceDirectory)
        workflowCanvasViews = displaySettingsOwner?.workflowCanvasViews ?? WorkflowCanvasViewStateStore(settings: settings)
        projectSession = ProjectSession(sessionFactory: sessionFactory, settings: settings,
                                        modelLibrary: modelLibrary, audioEnabled: audioEnabled,
                                        audioRecordingEnabled: audioRecordingEnabled,
                                        audioTransport: audioTransport,
                                        textSourcesEnabled: textSourcesEnabled,
                                        closeDecision: { await Self.chooseCloseDecision(language: language) })
        projectSession.creationText = { [weak language] key, fallback in language?.text(key, fallback: fallback) ?? fallback }
    }

    public private(set) var temporaryChatModel: WorkbenchModel?
    public func startTemporaryChat() async throws {
        let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("D/TemporaryChats", isDirectory: true)
        let child = try await projectSession.startTemporaryChat(in: cache)
        temporaryChatModel = WorkbenchModel(projectSession: child, audioRecordingEnabled: audioRecordingEnabled, language: language)
        temporaryChatModel?.chatDisplaySettings = chatDisplaySettings
    }
    public func endTemporaryChat() async throws {
        try await projectSession.endTemporaryChat(); temporaryChatModel = nil
    }

    /// A headless service can outlive or be presented by a new facade without transferring tasks.
    public init(projectSession: ProjectSession, audioRecordingEnabled: Bool = false,
                audioPanels: (any AudioWorkbenchPanelProviding)? = nil, language: UILanguageStore? = nil) {
        self.projectSession = projectSession
        projectSession.creationText = { [weak language] key, fallback in language?.text(key, fallback: fallback) ?? fallback }
        self.audioRecordingEnabled = audioRecordingEnabled
        self.language = language
        self.audioPanels = audioPanels ?? NativeAudioWorkbenchPanels(language: language)
    }

    public func clearError() { projectSession.clearError() }

    /// Shared native import action; the rendered origin is supplied by the caller.
    func audioImportAction(contextID: UUID, documentID: UUID?) -> () -> Void {
        { [weak self] in
            Task { await self?.importAudio(contextID: contextID, documentID: documentID) }
        }
    }

    public func importAudio() async {
        guard let contextID = projectSession.audio?.contextID else { return }
        await importAudio(contextID: contextID, documentID: activeDocumentID)
    }

    private func importAudio(contextID originContextID: UUID, documentID originDocumentID: UUID?) async {
        guard projectSession.audio?.contextID == originContextID,
              activeDocumentID == originDocumentID else {
            reportNativeIssue("importChanged")
            return
        }
        guard !projectSession.isChangingProject, !isChoosingLocation, let projectID = manifest?.id, let projectURL,
              let activeDocumentID,
              let controller = projectSession.audio else {
            rejectConcurrentAudioPanel()
            return
        }
        let contextID = controller.contextID
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        guard let source = await audioPanels.chooseAudioImport() else { return }
        guard manifest?.id == projectID, self.projectURL == projectURL,
              self.activeDocumentID == activeDocumentID,
              projectSession.audio === controller, controller.contextID == contextID else {
            reportNativeIssue("audioImportChanged")
            return
        }
        let name = source.deletingPathExtension().lastPathComponent
        if await projectSession.importAudio(at: source, name: name) {
            clearComparisonState()
        }
    }

    public func startAudioRecording() async {
        guard audioRecordingEnabled else {
            reportNativeIssue("microphoneUnavailable")
            return
        }
        _ = await projectSession.startAudioRecording(name: nativeText("recordingDefault"))
    }

    public func finishAudioRecording() async {
        _ = await projectSession.finishAudioRecording()
    }

    public func retryPendingAudioCapture(id: UUID, contextID: UUID,
                                         renderDocumentID: UUID?) async {
        guard validateRenderContext(contextID: contextID, documentID: renderDocumentID) else { return }
        _ = await projectSession.retryPendingAudioCapture(id: id)
    }

    public func keepPendingAudioCaptureForRecovery(id: UUID, contextID: UUID,
                                                   renderDocumentID: UUID?) {
        guard validateRenderContext(contextID: contextID, documentID: renderDocumentID) else { return }
        guard projectSession.keepPendingAudioCaptureForRecovery(id: id) else {
            reportNativeIssue("recordingRecoveryBusy")
            return
        }
    }

    public func exportOriginalAudio(contextID: UUID, documentID: UUID) async {
        guard let identity = activeAudioIdentity(contextID: contextID, documentID: documentID),
              let container = projectSession.audio?.metadata?.format.container else { return }
        let name = exportBaseName()
        let kind = AudioExportPanelKind.original(container)
        let request = AudioExportPanelRequest(
            kind: kind,
            suggestedName: "\(name).\(kind.filenameExtension)",
            title: nativeText("audioOriginalExport.title"),
            explanation: nativeText("audioOriginalExport.message", arguments: ["format": kind.filenameExtension.uppercased()])
        )
        guard let destination = await chooseAudioDestination(request),
              validate(identity),
              projectSession.audio?.metadata?.format.container == container,
              validateExtension(destination, kind: kind) else { return }
        _ = await projectSession.exportOriginalAudio(
            to: destination, contextID: identity.contextID, documentID: identity.documentID
        )
    }

    public func exportSavedAudioClip(id: UUID, contextID: UUID, documentID: UUID) async {
        guard let identity = activeAudioIdentity(contextID: contextID, documentID: documentID),
              let range = projectSession.audio?.document?.clips.first(where: { $0.id == id })?.range else {
            return
        }
        let kind = AudioExportPanelKind.float32WAVRange
        let request = rangeExportRequest(name: exportBaseName())
        guard let destination = await chooseAudioDestination(request), validate(identity),
              projectSession.audio?.document?.clips.first(where: { $0.id == id })?.range == range,
              validateExtension(destination, kind: kind) else {
            if validate(identity), projectSession.audio?.document?.clips.first(where: { $0.id == id })?.range != range {
                reportNativeIssue("clipChanged")
            }
            return
        }
        _ = await projectSession.exportAudioClip(
            id: id, to: destination, contextID: identity.contextID, documentID: identity.documentID
        )
    }

    public func exportAudioRange(_ range: AudioFrameRange, editorRevision: UInt64,
                                 contextID: UUID, documentID: UUID) async {
        guard let identity = activeAudioIdentity(contextID: contextID, documentID: documentID),
              let controller = projectSession.audio,
              controller.editorRevision == editorRevision,
              controller.clipRangeInput == range else {
            reportNativeIssue("audioExport.rangeChanged")
            return
        }
        let kind = AudioExportPanelKind.float32WAVRange
        let request = rangeExportRequest(name: exportBaseName())
        guard let destination = await chooseAudioDestination(request), validate(identity),
              controller.editorRevision == editorRevision, controller.clipRangeInput == range,
              validateExtension(destination, kind: kind) else {
            if validate(identity),
               controller.editorRevision != editorRevision || controller.clipRangeInput != range {
                reportNativeIssue("audioExport.rangeChangedWhileChoosing")
            }
            return
        }
        _ = await projectSession.exportAudioRange(
            range, to: destination, contextID: identity.contextID, documentID: identity.documentID
        )
    }

    private struct AudioIdentity {
        let projectID: UUID
        let projectURL: URL
        let controller: ProjectAudioController
        let contextID: UUID
        let documentID: UUID
    }

    private func activeAudioIdentity(contextID: UUID, documentID: UUID) -> AudioIdentity? {
        guard let projectID = manifest?.id, let projectURL, let controller = projectSession.audio,
              controller.contextID == contextID, controller.documentID == documentID,
              activeDocumentID == documentID,
              activeDocument?.kind == .audio else { return nil }
        return AudioIdentity(projectID: projectID, projectURL: projectURL, controller: controller,
                             contextID: controller.contextID, documentID: documentID)
    }

    private func validate(_ identity: AudioIdentity) -> Bool {
        guard manifest?.id == identity.projectID, projectURL == identity.projectURL,
              activeDocumentID == identity.documentID, activeDocument?.kind == .audio,
              projectSession.audio === identity.controller,
              projectSession.audio?.contextID == identity.contextID,
              projectSession.audio?.documentID == identity.documentID else {
            reportNativeIssue("audioOperation.identityChanged")
            return false
        }
        return true
    }

    private func validateRenderContext(contextID: UUID, documentID: UUID?) -> Bool {
        guard projectSession.audio?.contextID == contextID, activeDocumentID == documentID else {
            reportNativeIssue("audioOperation.documentChanged")
            return false
        }
        return true
    }

    private func chooseAudioDestination(_ request: AudioExportPanelRequest) async -> URL? {
        guard !isChoosingLocation else {
            rejectConcurrentAudioPanel()
            return nil
        }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        return await audioPanels.chooseAudioExport(request)
    }

    private func validateExtension(_ url: URL, kind: AudioExportPanelKind) -> Bool {
        guard url.pathExtension.caseInsensitiveCompare(kind.filenameExtension) == .orderedSame else {
            reportNativeIssue("audioExport.invalidExtension", arguments: ["extension": kind.filenameExtension])
            return false
        }
        return true
    }

    private func rangeExportRequest(name: String) -> AudioExportPanelRequest {
        AudioExportPanelRequest(
            kind: .float32WAVRange,
            suggestedName: nativeText("audioRangeExport.filename", arguments: ["name": name]),
            title: nativeText("audioRangeExport.title"),
            explanation: nativeText("audioRangeExport.message")
        )
    }

    private func exportBaseName() -> String {
        let candidate = activeDocument?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? nativeText("audioExport.defaultBaseName") : candidate
    }

    private func rejectConcurrentAudioPanel() {
        if isChoosingLocation {
            reportNativeIssue("audioPanel.alreadyOpen")
        }
    }
    public func canCancel(_ id: UUID) -> Bool { projectSession.canCancel(id) }
    public func cancel(_ id: UUID) async { await projectSession.cancel(id) }
    public func copySettings(from id: UUID) async {
        guard let asset = manifest?.assets.first(where: { $0.jobID == id }) else { return }
        await forkFromAsset(asset.id)
    }
    public func restoreLastProject() async { await projectSession.restoreLastProject() }
    public func recoverArtifacts() async {
        guard !isChoosingLocation else { return }
        await projectSession.recoverArtifacts()
    }
    public func generate() async {
        guard !isChoosingLocation else { return }
        await projectSession.generate()
    }
    public func selectModel(id: ModelID) async {
        guard !isChoosingLocation else { return }
        await projectSession.selectModel(id: id)
    }
    public func registerModel(at url: URL) async {
        guard !isChoosingLocation else { return }
        await projectSession.registerModel(at: url)
    }
    public func createProject(at url: URL) async {
        guard !refuseEditorClose() else { return }
        guard !isChoosingLocation else { return }
        viewers.suspend()
        await projectSession.createProject(at: url)
    }
    @discardableResult public func openProject(at url: URL) async -> Bool {
        guard !refuseEditorClose(), !isChoosingLocation, !isChangingProject else { return false }
        return await openSelectedProject(at: url)
    }

    private func openSelectedProject(at url: URL) async -> Bool {
        projectSession.clearError()
        viewers.suspend()
        guard let opened = await projectSession.openProject(at: url) else { return false }
        return !projectSession.isChangingProject && projectSession.workflowOpeningID == opened && projectSession.errorMessage == nil
    }
    public func closeProject() async { _ = await requestClose() }
    public func requestClose() async -> Bool {
        guard !refuseEditorClose() else { return false }
        guard !isChoosingLocation else { return false }
        viewers.suspend()
        workflowCanvasViews.flush()
        let closed = await projectSession.requestClose()
        if closed { chatReadingState.reset() }
        return closed
    }
    public func cancelAndCloseProject() async -> Bool {
        guard !refuseEditorClose() else { return false }
        guard !isChoosingLocation else { return false }
        viewers.suspend()
        workflowCanvasViews.flush()
        let closed = await projectSession.cancelAndCloseProject()
        if closed { chatReadingState.reset() }
        return closed
    }

    @discardableResult public func newProject(onFailure: ((WorkflowIssue) -> Void)? = nil) async -> Bool {
        guard !refuseEditorClose() else { return false }
        guard !isChangingProject, !isChoosingLocation else { return false }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSSavePanel()
        panel.title = nativeText("projectNew.title")
        panel.nameFieldStringValue = nativeText("projectNew.filename")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = ProjectDocumentType.allowedContentTypes
        panel.isExtensionHidden = false
        guard await panel.begin() == .OK, let url = panel.url else { return false }
        projectSession.clearError()
        viewers.suspend()
        await projectSession.createProject(at: url)
        reportNavigationFailure(onFailure)
        return projectSession.errorMessage == nil && projectSession.currentStore?.rootURL.standardizedFileURL == url.standardizedFileURL
    }

    @discardableResult public func openProject(onFailure: ((WorkflowIssue) -> Void)? = nil) async -> Bool {
        guard !refuseEditorClose() else { return false }
        guard !isChangingProject, !isChoosingLocation else { return false }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("projectOpen.title")
        panel.allowedContentTypes = ProjectDocumentType.allowedContentTypes
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url else { return false }
        let opened = await openSelectedProject(at: url)
        reportNavigationFailure(onFailure)
        return opened
    }

    // Called only after an actual operation, after its old error was cleared.
    // Cancelling a file panel or refusing to start never republishes an old error.
    private func reportNavigationFailure(_ callback: ((WorkflowIssue) -> Void)?) {
        guard let message = projectSession.errorMessage else { return }
        callback?(WorkflowIssue(message, code: projectSession.errorCode, arguments: projectSession.errorArguments))
    }

    public func registerModel() async {
        guard !isChangingProject, !isBusy else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSOpenPanel()
        panel.title = nativeText("imageModel.title")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url else { return }
        await projectSession.registerModel(at: url)
    }

    public func exportSelected() async {
        guard let id = selectedAssetID, !isChangingProject else { return }
        isChoosingLocation = true
        defer { isChoosingLocation = false }
        let panel = NSSavePanel()
        panel.title = nativeText("pngExport.title")
        panel.nameFieldStringValue = workflowText(language, "workbench.pngExport.defaultName", arguments: ["id": String(id.uuidString.prefix(8))]) + ".png"
        panel.allowedContentTypes = [.png]
        guard await panel.begin() == .OK, let url = panel.url else { return }
        await projectSession.export(assetID: id, to: url)
    }

    private static func chooseCloseDecision(language: UILanguageStore? = nil) async -> ProjectCloseDecision {
        let alert = NSAlert()
        alert.messageText = workflowText(language, "workbench.native." + "projectClose.title")
        alert.informativeText = workflowText(language, "workbench.native." + "projectClose.message")
        alert.addButton(withTitle: workflowText(language, "workbench.native." + "projectClose.wait"))
        alert.addButton(withTitle: workflowText(language, "workbench.native." + "projectClose.cancelTasks"))
        alert.addButton(withTitle: workflowText(language, "workbench.native." + "projectClose.keepEditing"))
        switch await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, cancelResponse: .alertThirdButtonReturn) {
        case .alertFirstButtonReturn: return .wait
        case .alertSecondButtonReturn: return .cancel
        default: return .keepOpen
        }
    }
}
