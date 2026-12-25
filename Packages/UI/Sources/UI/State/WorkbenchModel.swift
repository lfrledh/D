import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
import UniformTypeIdentifiers

/// Presentation facade: native panels and view bindings live here. ProjectSession retains
/// every task and persistence transaction independently of this facade or any SwiftUI view.
@MainActor @Observable
public final class WorkbenchModel {
    /// Shared by project-open delivery and the workbench that owns the visible destination.
    public private(set) var navigationIntent = UUID()

    // A Finder document event can temporarily detach the singleton window's view.
    // Its destination belongs to the window's model across that transition.
    var workbenchEntry: DualWorkbenchView.Entry = .quick
    var usesProjectQuick = true

    @discardableResult public func beginNavigationIntent() -> UUID {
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
        guard let receipt = finderPresentation(for: intent) else { return }
        applyFinderPresentation(receipt)
    }

    @discardableResult func applyFinderPresentation(_ request: FinderPresentation) -> Bool {
        guard ownsFinderPresentation(request) else { return false }
        beginNavigationIntent()
        usesProjectQuick = true
        workbenchEntry = .workflow
        return true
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
    var didOfferLastProjectRecovery = false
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
    public var visibleAssets: [ProjectAsset] {
        projectSession.visibleAssets
    }

    public func createDocument(name: String? = nil) async {
        await projectSession.createDocument(name: name ?? nativeText("documentDefault"))
    }
    public func renameDocument(id: UUID, name: String) async {
        await projectSession.renameDocument(id: id, name: name)
    }
    public func switchDocument(to id: UUID) async {
        guard !isChangingProject, !refuseEditorClose() else { return }
        _ = await projectSession.selectDocument(id: id)
    }
    public func showAllArtworks() async { await projectSession.showAllArtworks() }
    public func selectAsset(_ id: UUID?) async { await projectSession.selectAsset(id) }
    public func updateAsset(id: UUID, name: String? = nil, note: String? = nil, isFavorite: Bool? = nil) async {
        await projectSession.updateCandidate(assetID: id, name: name, isFavorite: isFavorite, note: note)
    }
    public func adoptAsset(_ id: UUID) async { await projectSession.adoptAsset(id: id) }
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
    public var temporaryCleanupPending = false
    public func endTemporaryChat() async throws {
        let outcome = try await projectSession.endTemporaryChat()
        temporaryChatModel = nil
        if outcome == .closedWithCache { temporaryCleanupPending = true }
    }
    func retryTemporaryCleanup() async {
        do {
            let parent = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                appropriateFor: nil, create: false).appendingPathComponent("D/TemporaryChats", isDirectory: true)
            temporaryCleanupPending = !(try await ChatTemporaryStorage.recoverAbandoned(in: parent))
        } catch { temporaryCleanupPending = true }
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
        _ = await projectSession.importAudio(at: source, name: name)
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
    @discardableResult public func openProject(at url: URL,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> Bool {
        guard !refuseEditorClose(), !isChoosingLocation, !isChangingProject else { return false }
        return await openSelectedProject(at: url, confirmUnsaved: confirmUnsaved)
    }

    private func openSelectedProject(at url: URL,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> Bool {
        projectSession.clearError()
        let intent = navigationIntent
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var selected = url
        let attributes = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .isWritableKey, .isDirectoryKey])
        if attributes?.isDirectory == true && (attributes?.volumeIsReadOnly == true || attributes?.isWritable == false || ProjectBackup.requiresWritableCopy(at: url)) {
            let panel = NSSavePanel()
            panel.title = nativeText("readOnlyCopy")
            panel.nameFieldStringValue = url.lastPathComponent
            panel.allowedContentTypes = ProjectDocumentType.allowedContentTypes
            guard await panel.begin() == .OK, let target = panel.url, navigationIntent == intent else { return false }
            let granted = target.startAccessingSecurityScopedResource()
            defer { if granted { target.stopAccessingSecurityScopedResource() } }
            do { try await ProjectBackup.copyReadOnlyProject(at: url, to: target) }
            catch ProjectBackupError.incompleteRequiresConfirmation(let missing) {
                if navigationIntent == intent {
                    let paths = missing.prefix(8).joined(separator: "、")
                    projectSession.reportIssue(.init(paths, code: "workbench.native.readOnlyMissing",
                        arguments: ["count": String(missing.count), "files": paths]))
                }
                return false
            } catch {
                if navigationIntent == intent {
                    let reason = ["reason": error.localizedDescription]
                    projectSession.reportIssue(.init(nativeText("readOnlyFailure", arguments: reason),
                        code: "workbench.native.readOnlyFailure", arguments: reason))
                }
                return false
            }
            guard navigationIntent == intent else { return false }
            selected = target
        }
        guard let opened = await projectSession.openProject(at: selected, confirmUnsaved: {
            let choice: ProjectSwitchDecision
            if let confirmUnsaved { choice = await confirmUnsaved() }
            else { choice = await self.chooseProjectSwitchDecision() }
            return self.navigationIntent == intent ? choice : .cancel
        }) else { return false }
        viewers.reconcile()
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
        panel.isExtensionHidden = true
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

    private func chooseProjectSwitchDecision() async -> ProjectSwitchDecision {
        let alert = NSAlert()
        alert.messageText = workflowText(language, "childPanel.unsaved")
        alert.addButton(withTitle: workflowText(language, "childPanel.save"))
        alert.addButton(withTitle: workflowText(language, "childPanel.withoutSaving"))
        alert.addButton(withTitle: workflowText(language, "common.action.cancelPanel"))
        switch await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow, cancelResponse: .alertThirdButtonReturn, destructiveIndices: [1]) {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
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
