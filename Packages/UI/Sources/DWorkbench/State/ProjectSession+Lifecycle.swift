import DInference
import Foundation
import Observation

extension ProjectSession {
    public var availableCreatorModes: [CreatorMode] {
        [.image] + (session?.textBackendID == nil ? [] : [.text]) + (audioEnabled ? [.audio] : []) + [.video]
    }
    /// The retained active document remains a storage fact while an empty workspace is visible.
    public var presentedDocument: ProjectDocument? {
        activeDocument.flatMap { CreatorMode($0.kind) == creatorMode ? $0 : nil }
    }
    func rememberProject() async {
        guard !isInternalWorkspace, !isTemporaryChatWorkspace,
              let manifest, let lease = projectLease else { return }
        await recents.remember(manifest, lease: lease, access: access) { projectLease?.id == lease.id }
    }
    @discardableResult public func openRecentProject(id: UUID) async -> Bool {
        guard let entry = recentProjects.first(where: { $0.effectiveInstanceID == id }), !isChangingProject else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await closeForProjectChange() else { return false }
        errorMessage = nil
        do {
            let lease = try await access.restore(entry.bookmark)
            do {
                let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames, expectedInstanceID: entry.instanceID)
                try await activate(candidate, lease: lease)
                advanceWorkflowOpening()
                return errorMessage == nil
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "最近项目暂不可用；请连接原磁盘或使用打开项目重新定位", contextCode: "state.context.recentProjectUnavailable"); return false }
    }

    @discardableResult public func selectCreatorMode(_ mode: CreatorMode) async -> Bool {
        guard manifest != nil, availableCreatorModes.contains(mode), navigationReady(),
              let store, !isChangingProject, !closePending else { return false }
        if let current = presentedDocument { lastDocuments[creatorMode] = current.id }
        if let id = lastDocuments[mode], documents.contains(where: { $0.id == id && CreatorMode($0.kind) == mode }) {
            return await selectDocument(id: id)
        }
        if let document = documents.first(where: { CreatorMode($0.kind) == mode }) {
            return await selectDocument(id: document.id)
        }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            creatorMode = mode
            advanceNavigation()
            showingAllArtworks = false
            audio?.resumeAdmissions()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前模态", contextCode: "state.context.draftSaveModeRetained"); return false }
    }

    public var isBusy: Bool { chat?.isBusy == true || recordings.hasChatCapture || projectQuick?.isRunning == true || projectQuick?.isImporting == true || workflow?.isRunning == true || workflow?.isSaving == true || !activeJobIDs.isEmpty || isTextWorking || audio?.isBusy == true }
    public var canGenerate: Bool {
        creatorMode == .image && manifest != nil && activeDocument?.kind == .image && !isTextWorking && ((selectedModelID != nil && selectedModelReady) || modelLease != nil)
        && !isChangingProject && !showingAllArtworks && !closePending && pendingSaves.isEmpty
        && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && activeJobIDs.count < 8
        && imageConfigurationError == nil
    }
    public var selectedAsset: ProjectAsset? { manifest?.assets.first { $0.id == selectedAssetID } }
    public var selectedJob: ProjectJob? {
        guard let asset = selectedAsset else { return nil }
        return manifest?.jobs.first { $0.id == asset.jobID }
    }

    public func clearError() { errorMessage = nil }
    public func presentDocumentError(_ error: any Error) {
        errorMessage = error.localizedDescription
        errorCode = DIssue.presentation(for: error)?.code; errorArguments = DIssue.presentation(for: error)?.arguments ?? [:]
    }

    var draft: ProjectDraft { imageDraft.value }

    func scheduleDraftSave() {
        imageDraft.didEdit()
        guard !isChangingProject, !closePending else { return }
        scheduleImageDebounce()
    }

    private func scheduleImageDebounce() {
        guard let store, let documentID = activeDocumentID, activeDocument?.kind == .image else { return }
        imageDraft.schedule(documentID: documentID, store: store,
            current: { [weak self] in self?.store === store },
            apply: { [weak self] in self?.applyManifest($0) },
            failed: { [weak self] in
                self?.report($0, context: "草稿暂未保存，请恢复项目磁盘访问后重试", contextCode: "state.context.draftSaveDiskRecovery")
            })
    }

    func flushDraft(to store: ProjectStore) async throws {
        try await text?.flush()
        // Admission is closed by navigation/close callers, so this is a stable final tail.
        // A selection already issued by the old view must finish before navigation or close.
        await selectionWriteTail?.value
        await metadataWriteTail?.value
        if activeDocument?.kind == .text { return }
        if activeDocument?.kind == .video { return }
        if activeDocument?.kind == .audio {
            guard await audio?.flushPendingWrites() != false else {
                throw ProjectStoreError.invalidTransition
            }
            return
        }
        guard let documentID = activeDocumentID else { return }
        try await imageDraft.flush(documentID: documentID, store: store,
            current: { self.store === store && activeDocumentID == documentID },
            apply: { applyManifest($0) })
    }

    func loadActiveDocument() {
        pitchResult = nil; pitchResultAssetID = nil; pitchStatus = nil
        parameterEditingErrors.removeAll()
        if let document = activeDocument {
            creatorMode = CreatorMode(document.kind)
            lastDocuments[creatorMode] = document.id
        }
        advanceNavigation()
        stopVideoPreview()
        if playbackDocumentID != activeDocumentID || activeDocument?.audioCreation == nil {
            audioCreationTransport.stopPlayback()
            playbackDocumentID = activeDocument?.audioCreation == nil ? nil : activeDocumentID
        }
        textBinding.bind(activeDocument?.textDraft, currentStore: { [weak self] in self?.store }, session: session,
            name: { [weak self] in self?.creationText("project.creation.textRewrite", "Text Rewrite Candidate") ?? "Text Rewrite Candidate" }
        ) { [weak self] manifest, refresh in
            guard let self else { return }
            self.applyManifest(manifest)
            if refresh { await self.refreshAssets() }
        }
        if let manifest { audio?.synchronize(manifest) }
        imageDraft.load(activeDocument?.draft ?? .init())
        selectedAssetID = activeDocument?.selectedAssetID
        advanceSelectionVersion()
        audio?.resumeAdmissions()
    }

    public func createProject(at url: URL) async {
        guard !isChangingProject else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await closeForProjectChange() else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let candidate = try await ProjectStore.create(at: url, name: url.deletingPathExtension().lastPathComponent, creationNames: creationNames)
            try await activate(candidate, selected: url)
            advanceWorkflowOpening()
        } catch { report(error, context: "无法创建项目", contextCode: "state.context.createProjectFailed") }
    }

    /// Returns the generation of the physically opened project. A partial recovery can change
    /// the visible store without completing this request.
    @discardableResult public func openProject(at url: URL,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> UUID? {
        guard !isChangingProject else { return nil }
        isChangingProject = true
        defer { isChangingProject = false }

        let lease: LocationAccess.Lease
        do { lease = try await access.acquire(selected: url) }
        catch {
            if let store, url.standardizedFileURL.resolvingSymlinksInPath().path == store.rootURL.path {
                report(error, context: "无法恢复项目访问权，请连接磁盘并重新选择项目", contextCode: "state.context.projectAccessRestoreFailed")
            } else if store != nil {
                report(error, context: "无法访问所选项目，请检查磁盘连接和权限", contextCode: "state.context.selectedProjectUnavailable")
            } else {
                report(error, context: "无法打开项目；请连接外置磁盘或重新选择项目", contextCode: "state.context.openProjectFailed")
            }
            return nil
        }
        if let store {
            do {
                if try await store.matchesLocation(lease.url) {
                    // Bookmarks and file pickers can represent the same directory
                    // with different URL values. Use the verified directory and path.
                    if lease.url.path == store.rootURL.path {
                        await access.release(projectLease)
                        projectLease = lease
                        await rememberProject()
                        if !isBusy { await recoverArtifacts(in: store) }
                        return completeProjectOpening(store, lease: lease)
                    }
                    return await relocateOpenProject(store, lease: lease)
                }
            } catch {
                await access.release(lease)
                report(error, context: "无法访问所选项目，请检查磁盘连接和权限", contextCode: "state.context.selectedProjectUnavailable")
                return nil
            }
        }
        guard await closeForProjectChange(confirmUnsaved: confirmUnsaved) else {
            await access.release(lease)
            return nil
        }
        do {
            let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames)
            try await activate(candidate, lease: lease)
            return completeProjectOpening(candidate, lease: lease)
        } catch {
            await access.release(lease)
            report(error, context: "无法打开项目；请连接外置磁盘或重新选择项目", contextCode: "state.context.openProjectFailed")
            return nil
        }
    }

    func completeProjectOpening(_ target: ProjectStore, lease: LocationAccess.Lease) -> UUID? {
        guard store === target, projectLease?.id == lease.id else { return nil }
        advanceWorkflowOpening()
        #if DEBUG
        finderFrameRequest = errorMessage == nil ? FinderOpenTiming.request : nil
        #endif
        return errorMessage == nil ? workflowOpeningID : nil
    }

    public var lastProject: LastProject { recents.lastProject }

    public func restoreLastProject(automatic: Bool = false, current: @MainActor () -> Bool = { true }) async {
        guard manifest == nil, !isInternalWorkspace, !isTemporaryChatWorkspace, !isChangingProject,
              current(), let bookmark = recents.lastBookmark else { return }
        let entry = recentProjects.first { $0.bookmark == bookmark }
        let prior = lastProject
        isChangingProject = true
        recents.setLast(.init(name: entry?.name, state: .restoring))
        defer {
            if lastProject.state == .restoring { recents.setLast(prior) }
            isChangingProject = false
        }
        do {
            let lease = try await access.restore(bookmark, withoutMounting: automatic)
            do {
                guard current(), !Task.isCancelled else { throw CancellationError() }
                let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames,
                                                             expectedInstanceID: entry?.instanceID)
                guard current(), !Task.isCancelled else {
                    try? await candidate.close()
                    throw CancellationError()
                }
                try await activate(candidate, lease: lease)
                advanceWorkflowOpening()
            } catch {
                await access.release(lease)
                throw error
            }
        } catch {
            guard current(), !Task.isCancelled else { return }
            let missing = await access.volumeMissing(for: bookmark)
            guard current(), !Task.isCancelled else { return }
            recents.setLast(.init(name: entry?.name, state: LastProject.failure(error, missingVolume: missing)))
            if !automatic {
                report(error, context: "上次的项目无法访问；请连接外置磁盘或使用“打开项目”重新定位", contextCode: "state.context.lastProjectUnavailable")
            }
        }
    }

    func activate(_ candidate: ProjectStore, selected: URL) async throws {
        let lease = try await access.acquire(selected: selected)
        do { try await activate(candidate, lease: lease) }
        catch { await access.release(lease); throw error }
    }

    /// Automatic creation history uses the existing Store and remains open while named projects change.
    public func activateInternalWorkspace(_ candidate: ProjectStore) async throws {
        guard store == nil, !isChangingProject else { throw ProjectStoreError.invalidTransition }
        isChangingProject = true
        defer { isChangingProject = false }
        isInternalWorkspace = true
        let lease = try await access.acquire(selected: candidate.rootURL)
        do {
            try await activate(candidate, lease: lease)
            advanceWorkflowOpening()
        }
        catch { await access.release(lease); throw error }
    }

    public func startTemporaryChat(in cacheParent: URL) async throws -> ProjectSession {
        guard !changingTemporaryChat, !closePending, !isChangingProject, let session, let store else { throw DIssue(code: "state.failure.workspaceNotReady") }
        if let existing = temporaryChatSession {
            guard let active = existing.temporaryChatStorage?.store, existing.currentStore === active,
                  existing.chat?.isLoaded == true, existing.chat?.selectedSession != nil,
                  !existing.closePending, !existing.isChangingProject else {
                throw DIssue(code: "state.failure.temporarySessionSwitching")
            }
            return existing
        }
        changingTemporaryChat = true; defer { changingTemporaryChat = false }
        let owned = try await ChatTemporaryStorage.create(in: cacheParent, name: creationText("chat.creation.temporaryWorkspace", "Temporary chat"), creationNames: creationNames)
        // Use the parent's scheduler with a capability bound to this exact cache.
        // Text-only hosts may still borrow the parent, but cannot generate media.
        let borrowed = session.borrowed(artifactStore: session.artifactStore ?? store)
        let directory = owned.store.artifactDirectory
        let child = ProjectSession(sessionFactory: { requested in
            guard requested.absoluteURL == directory.absoluteURL else { throw ProjectStoreError.invalidTransition }
            guard let factory = borrowed.temporaryFactory else { return borrowed }
            let scoped = try await factory(directory)
            guard scoped.artifactStore == nil, scoped.temporaryFactory == nil else {
                await scoped.shutdown()
                throw ProjectStoreError.invalidTransition
            }
            return scoped
        }, settings: settings,
            modelLibrary: modelLibrary, audioEnabled: audioEnabled, audioRecordingEnabled: audioRecordingEnabled,
            closeDecision: { .cancel })
        child.creationText = creationText
        child.isTemporaryChatWorkspace = true
        child.temporaryChatStorage = owned
        do {
            try await child.activateInternalWorkspace(owned.store)
            try Task.checkCancellation()
            guard self.store === store, !closePending, !isChangingProject,
                  let chat = child.chat, chat.isLoaded else {
                throw DIssue(child.chat?.error ?? "临时会话未打开。", code: child.chat?.errorCode ?? "project.failure.temporaryChatNotOpen", arguments: child.chat?.errorArguments ?? [:])
            }
            _ = try chat.newSession(title: creationText("refinement.shell.temporary", "Temporary chat"))
            child.refreshWorkflowModels()
            temporaryChatSession = child
            return child
        } catch {
            // Nothing was offered to the caller yet. A failed close retains
            // the owner for explicit drain, never as a ready conversation.
            child.closePending = true
            if child.currentStore == nil {
                if (try? await owned.store.close()) != nil { _ = try? owned.discardClosedStore() }
            } else if await child.closeDrainedProject() {
                _ = try? owned.discardClosedStore()
            } else {
                temporaryChatSession = child
            }
            throw error
        }
    }
    public enum TemporaryChatCloseResult: Sendable, Equatable { case notOpen, cleared, closedWithCache }
    @discardableResult public func endTemporaryChat() async throws -> TemporaryChatCloseResult {
        guard !changingTemporaryChat else { throw DIssue(code: "state.failure.temporarySessionSwitching") }
        guard let child = temporaryChatSession else { return .notOpen }
        changingTemporaryChat = true; defer { changingTemporaryChat = false }
        child.closePending = true; child.isChangingProject = true
        defer { child.closePending = false; child.isChangingProject = false }
        guard await child.prepareOwnedAudioNavigation() else { throw DIssue(code: "state.failure.recordingNotFinished") }
        try await child.chat?.discardTemporary()
        guard await child.closeDrainedProject() else { throw DIssue(child.errorMessage ?? "临时工作区尚未关闭。", code: child.errorCode ?? "state.failure.workspaceNotClosed", arguments: child.errorArguments) }
        let cleared = (try? child.temporaryChatStorage?.discardClosedStore()) == true
        child.temporaryChatStorage = nil
        temporaryChatSession = nil
        return cleared ? .cleared : .closedWithCache
    }

    func makeChatController(store candidate: ProjectStore) -> ChatController {
        let controller = ChatController(store: candidate, settings: settings, allowsSubmission: { [weak self] in
            guard let self else { return false }
            return self.store === candidate && !self.closePending && !self.isChangingProject
        }, ownsPersonalMemory: isInternalWorkspace && !isTemporaryChatWorkspace, isTemporary: isTemporaryChatWorkspace, personalMemoryProvider: { [weak self] in self?.personalChatOwner?() }) { [weak self] in
            guard let self, self.store === candidate else { throw DIssue(code: "state.failure.chatProjectClosedOrChanged") }
            return try self.makeExplicitOperationServices(allowDrainingQuick: self.chat?.isRunning == true)
        }
        let ephemeral = controller.isTemporary && temporaryChatStorage?.store === candidate &&
            session != nil && session?.artifactStore == nil
        if ephemeral, let session {
            controller.mediaPolicy.allowIsolatedGeneration(settings: settings, tasks: session.privateOutputTasks)
        }
        if !controller.isTemporary || ephemeral {
            controller.mediaOfferProvider = { [weak self, weak controller] id in
                guard let self, let controller, self.store === candidate, self.chat === controller,
                      controller.mediaPolicy.enabled else { return [] }
                let choices = await self.verifiedMediaOffers(sessionID: id)
                guard self.chat === controller, controller.mediaPolicy.enabled else { return [] }
                return controller.includingPreviousImage(choices.filter {
                    controller.mediaPolicy.permitsOutput($0.task)
                }, sessionID: id)
            }
        }
        controller.captureModel = { [weak self] identity in
            guard let self, self.store === candidate else { throw DIssue(code: "state.failure.chatProjectClosedOrChanged") }
            return try await self.captureChatModel(identity, store: candidate)
        }
        controller.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
        return controller
    }

    public var currentStore: ProjectStore? { store }
    public var hasUnsavedDocumentEdits: Bool {
        text?.hasUnsavedEdits == true || audio?.isDirty == true
            || (activeDocument?.kind == .image && (activeDocument?.draft != draft || imageDraft.saveFailed))
    }
    /// Child-editor Save uses the same writers as project navigation, but keeps
    /// the project, runtime and admission owner open. Failures propagate to its gate.
    public func saveDocumentEdits(documentID: UUID, navigationEpoch expectedEpoch: UInt64) async throws {
        guard let owner = store, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              !isChangingProject, !closePending else { throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged") }
        if let issue = audio?.navigationBlockIssue { throw issue }
        let textOwner = text
        try await textOwner?.flush()
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch else { throw CancellationError() }
        try await flushDraft(to: owner)
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch else { throw CancellationError() }
    }
    /// Explicit continuation from an existing document, without generation or
    /// replacement of either that document or a previously edited Quick draft.
    public func continueDocumentInQuick(documentID: UUID, navigationEpoch expectedEpoch: UInt64) async throws -> String {
        guard let owner = store, let document = activeDocument, document.id == documentID,
              navigationEpoch == expectedEpoch, !isBusy, !isChangingProject, !closePending,
              document.kind == .image || document.kind == .video else {
            throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        let capturedImage = draft, capturedVideo = activeDocument?.videoCreation, editVersion = imageDraft.revision
        let kind: WorkflowModelKind = document.kind == .image ? .image : .video
        let modelIdentity = defaultWorkflowModel(kind), capability = imageCapability
        try await flushDraft(to: owner)
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              imageDraft.revision == editVersion, draft == capturedImage, activeDocument?.videoCreation == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity else {
            throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        try rememberCurrentWorkflowModels()
        let copy: QuickDraft
        if document.kind == .image {
            let reference: WorkflowAssetReference?
            if let id = capturedImage.referenceImageAssetID { reference = try await owner.pinWorkflowAsset(id) }
            else { reference = nil }
            copy = try QuickProjectDraftTransfer.image(capturedImage, capability: capability,
                modelID: modelIdentity, title: document.name, reference: reference)
        } else {
            guard let capturedVideo else { throw DIssue(code: "state.failure.quickRecordNotLoaded") }
            copy = try QuickProjectDraftTransfer.video(capturedVideo, modelID: modelIdentity, title: document.name)
        }
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              imageDraft.revision == editVersion, draft == capturedImage, activeDocument?.videoCreation == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity else {
            throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        await enableProjectQuick()
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              imageDraft.revision == editVersion, draft == capturedImage, activeDocument?.videoCreation == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity,
              let quick = projectQuick, quick.store === owner else {
            throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        let appendedID = try quick.appendProjectDraft(copy)
        // Only this exact append can be opened for Retry Save. Loading an older
        // Quick draft is not evidence that this continuation was applied.
        do { try await quick.flush() }
        catch {
            guard quick.draft?.id == appendedID, quick.saveIssue != nil else { throw error }
        }
        return appendedID
    }
    public func canCancel(_ id: UUID) -> Bool {
        activeJobIDs.contains(id) && !cancellationRequests.contains(id)
        && liveStates[id] != .saving && liveStates[id] != .releasing
    }

    /// A reusable application operation; the caller chooses a destination and grants access.
    public func export(assetID: UUID, to url: URL) async {
        guard let store, !isChangingProject else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do { try await store.export(assetID: assetID, to: url) }
        catch { report(error, context: "导出失败；请使用新文件名并检查目标磁盘", contextCode: "state.context.exportFailed") }
    }

    func refreshAssets() async {
        guard let store, let manifest else { return }
        var urls: [UUID: URL] = [:]
        var firstFailure: Error?
        for asset in manifest.assets {
            do { urls[asset.id] = try await store.assetURL(for: asset) }
            catch is CancellationError { return }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        guard !Task.isCancelled else { return }
        guard self.store === store, self.manifest?.effectiveInstanceID == manifest.effectiveInstanceID,
              self.manifest?.revision == manifest.revision,
              self.manifest?.assets == manifest.assets else { return }
        assetURLs = urls
        if let firstFailure { report(firstFailure, context: "部分作品暂时无法读取，请检查项目所在磁盘", contextCode: "state.context.someResultsUnavailable") }
    }

    private static func verificationMetadataOnly(_ old: [ProjectAsset], _ new: [ProjectAsset]) -> Bool {
        guard old.count == new.count else { return false }
        for (before, after) in zip(old, new) {
            var oldAsset = before, newAsset = after
            oldAsset.fileLocations = nil; newAsset.fileLocations = nil
            guard oldAsset == newAsset else { return false }
            switch (before.fileLocations, after.fileLocations) {
            case (nil, nil): break
            case (nil, let current?):
                // Legacy package copies gain their first placement after a matching digest.
                guard current.locations.count == 1, current.preferredLocationID == before.id,
                      current.locations[0].id == before.id, current.locations[0].role == .projectCopy,
                      current.locations[0].url == nil, current.locations[0].bookmark == nil else { return false }
            case (let prior?, let current?):
                guard prior.sha256 == current.sha256, prior.byteCount == current.byteCount,
                      prior.preferredLocationID == current.preferredLocationID,
                      prior.locations.count == current.locations.count else { return false }
                for (previousLocation, currentLocation) in zip(prior.locations, current.locations) {
                    var comparison = currentLocation
                    comparison.fingerprint = previousLocation.fingerprint
                    comparison.lastVerifiedAt = previousLocation.lastVerifiedAt
                    guard comparison == previousLocation else { return false }
                }
            case (_?, nil): return false
            }
        }
        return true
    }

    /// Reconcile a file operation on the captured Store without reloading the workflow draft.
    public func refreshAfterFileOperation(store changedStore: ProjectStore, instanceID: UUID,
                                          refreshMedia: Bool = true) async {
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID else { return }
        let snapshot = await changedStore.snapshot()
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID,
              snapshot.effectiveInstanceID == instanceID else { return }
        let needsMediaRefresh = refreshMedia || !Self.verificationMetadataOnly(manifest?.assets ?? [], snapshot.assets)
        applyManifest(snapshot)
        if let workflow { await workflow.refreshAvailableAssets(instanceID: instanceID) }
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID else { return }
        if needsMediaRefresh { await refreshAssets() }
    }

    /// A manual backup deliberately includes the live canvas draft from this exact project instance.
    public func saveWorkflowForBackup(store captured: ProjectStore, instanceID: UUID) async throws {
        guard store === captured, manifest?.effectiveInstanceID == instanceID,
              !isChangingProject, !closePending else { throw DIssue(code: "state.failure.projectChangedBackupNotCreated") }
        if let workflow {
            guard workflow.services.store === captured, workflow.projectInstanceID == instanceID else {
                throw DIssue(code: "state.failure.workflowProjectChangedBackupNotCreated")
            }
            try await workflow.saveExplicitEdits()
        }
        if let projectQuick {
            guard projectQuick.store === captured else { throw DIssue(code: "state.failure.quickDraftProjectChanged") }
            try await projectQuick.flush()
        }
        if let chat {
            guard chat.store === captured else { throw DIssue(code: "state.failure.chatProjectChanged") }
            try await chat.prepareForBackup()
        }
        try Task.checkCancellation()
        guard store === captured, manifest?.effectiveInstanceID == instanceID,
              !isChangingProject, !closePending else { throw DIssue(code: "state.failure.projectChangedBackupNotCreated") }
    }


    /// App-level Quit only: do not confuse a read-only model validation lease
    /// with an active inference. Reopen admission if any later save gate refuses.
    public static func drainModelReadinessForTermination() async { await WorkflowModelReadiness.suspendAndDrain() }
    public static func resumeModelReadinessAfterTerminationCancelled() { WorkflowModelReadiness.resumeAdmission() }

    /// App termination's reversible preflight for the automatic workspace. Keep its Store
    /// and borrowed runtime usable until every other application owner has accepted Quit.
    public func prepareInternalForTermination() async -> Bool {
        // Reversible Quit preflight: other owners may still refuse termination.
        if let temporaryChatSession, !(await temporaryChatSession.prepareInternalForTermination()) { return false }
        guard isInternalWorkspace, !isRegisteringTextModel, !isChangingProject, !closePending,
              workflow?.hasPendingSaves != true, chat?.pendingSaveAttemptID == nil, text?.hasPendingCandidate != true else { return false }
        closePending = true; isChangingProject = true
        defer { closePending = false; isChangingProject = false; workflow?.cancelClosing(); audio?.resumeAdmissions() }
        guard await prepareOwnedAudioNavigation(), await drainForClose() else { return false }
        do {
            _ = await workflowOpenTask?.collectionWrite?.value
            try await workflow?.prepareForClose()
            try await chat?.prepareForTermination()
            if let store {
                try await flushDraft(to: store)
                for (id, outcome) in pendingSaves {
                    try await persist(id: id, outcome: outcome, store: store)
                    pendingSaves.removeValue(forKey: id)
                }
            }
            return true
        } catch { report(error, context: "退出前保存未完成", contextCode: "state.context.saveBeforeQuitIncomplete"); return false }
    }

    /// Used by project switching and native window/application close delegates.
    public func requestClose(decision: ProjectCloseDecision? = nil) async -> Bool {
        guard !isChangingProject else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        return await closeForProjectChange(decision: decision)
    }

    // The caller owns isChangingProject through close and any following activation.
    private func closeForProjectChange(decision: ProjectCloseDecision? = nil,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> Bool {
        guard !closePending else { return false }
        if isRegisteringTextModel { return false }
        if chat?.pendingSaveAttemptID != nil { reportIssue(DIssue(code: "state.notice.chatSaveBeforeClose")); return false }
        if projectQuick?.pendingSaveRunID != nil { reportIssue(DIssue(code: "state.notice.quickSaveBeforeClose")); return false }
        if workflow?.hasPendingSaves == true { reportIssue(DIssue(code: "state.notice.workflowSaveBeforeClose")); return false }
        if text?.hasPendingCandidate == true {
            reportIssue(DIssue(code: "state.notice.textDecisionBeforeClose"))
            return false
        }
        closePending = true
        defer { closePending = false }
        // The old store, its lease and every visible editor stay attached until the choice
        // is settled. Do not let a debounce silently save the draft behind the sheet.
        let oldStore = store
        var asking = false
        var discardEdits = false
        defer {
            if asking, let oldStore, store === oldStore { resumeProjectSwitchAutosaves() }
        }
        if let confirmUnsaved, store != nil {
            // Resolve an active operation under its existing wait/cancel decision first.
            // Its immutable result is never part of a later decision to discard editor input.
            if isBusy {
                // An unrelated run must not reject editable audio notes merely because
                // its owner needs draining. Only a live capture must finish before waiting.
                if (audio?.requiresCaptureDrain == true || recordings.hasChatCapture), !(await prepareOwnedAudioNavigation()) {
                    if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
                    return false
                }
                guard await drainForClose(decision: decision) else { audio?.resumeAdmissions(); return false }
                audio?.resumeAdmissions()
            }
            asking = true
            await pauseProjectSwitchAutosaves()
            if hasUnsavedDocumentEdits || workflow?.hasUnwrittenChanges == true
                || chat?.hasUnwrittenChanges == true || projectQuick?.hasUnwrittenChanges == true {
                switch await confirmUnsaved() {
                case .cancel: return false
                case .save:
                    if let audio, !(await audio.saveInputBeforeProjectSwitch()) {
                        if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
                        return false
                    }
                case .discard: discardEdits = true
                }
            }
        }
        guard await prepareOwnedAudioNavigation(discardInputs: discardEdits) else {
            if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        guard await drainForClose(decision: decision) else { audio?.resumeAdmissions(); return false }
        if discardEdits && (text?.hasUnpublishedRewrite == true
            || chat?.saveIssue != nil
            || projectQuick?.saveIssue != nil || workflow?.hasPendingSaves == true) {
            audio?.resumeAdmissions()
            reportIssue(DIssue(code: "workflow.controller.recoverSaveBeforeCompute"))
            return false
        }
        return await closeDrainedProject(discardEdits: discardEdits)
    }

    func drainForClose(decision: ProjectCloseDecision? = nil) async -> Bool {
        if isBusy {
            let selected = if let decision { decision } else { await closeDecision() }
            if selected == .keepOpen { return false }
            if selected == .cancel {
                await workflow?.cancel()
                await projectQuick?.cancel()
                await chat?.cancelAll()
                await text?.cancel()
                for id in activeJobIDs { await cancel(id) }
            }
            while isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        }
        return true
    }

    /// A deterministic action for harnesses/tests that have already chosen to cancel.
    public func cancelAndCloseProject() async -> Bool {
        guard !isRegisteringTextModel, !isChangingProject, !closePending else { return false }
        closePending = true
        isChangingProject = true
        defer { closePending = false; isChangingProject = false }
        guard await prepareOwnedAudioNavigation() else {
            if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        await workflow?.cancel()
        await projectQuick?.cancel()
        await chat?.cancelAll()
        await text?.cancel()
        for id in activeJobIDs { await cancel(id) }
        while isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        return await closeDrainedProject()
    }

    private func pauseProjectSwitchAutosaves() async {
        imageDraft.cancelDelay()
        text?.pauseProjectSwitchAutosave()
        projectQuick?.pauseProjectSwitchAutosave()
        chat?.pauseProjectSwitchAutosave()
        await imageDraft.waitForWrites()
        await text?.waitForAdmittedWrites()
        await projectQuick?.waitForAdmittedWrites()
        await chat?.waitForAdmittedWrites()
    }

    private func resumeProjectSwitchAutosaves() {
        text?.resumeProjectSwitchAutosave()
        projectQuick?.resumeProjectSwitchAutosave()
        chat?.resumeProjectSwitchAutosave()
        if activeDocument?.kind == .image && activeDocument?.draft != draft {
            scheduleImageDebounce()
        }
    }

    func navigationReady() -> Bool {
        guard !isTextWorking, !isRegisteringTextModel, text?.hasPendingCandidate != true else {
            reportIssue(DIssue(code: "state.notice.textDecisionBeforeSwitch"))
            return false
        }
        if let issue = audio?.navigationBlockIssue {
            presentDocumentError(issue)
            return false
        }
        return true
    }

    /// Audio navigation publishes the recording before releasing this chat's capture owner.
    /// Closing or changing documents must not start recognition as a side effect.
    func prepareOwnedAudioNavigation(discardInputs: Bool = false) async -> Bool {
        await recordings.prepareForNavigation(audio: audio, discardInputs: discardInputs)
    }

    func prepareAudioNavigation() async throws {
        stopVideoPreview()
        audioCreationTransport.stopPlayback()
        await cancelPitchAnalysis()
        if let id = activeDocumentID, activeDocument?.audioDraft != nil, let store {
            applyManifest(try await store.invalidatePitchCandidates(documentID: id))
        }
        guard await prepareOwnedAudioNavigation() else {
            throw ProjectStoreError.invalidTransition
        }
    }

    /// Replace only in a new document. Leave the source asset and every run immutable.
    package func createRewrittenDocument(name: String, source: TextDraftDocument,
        selection: TextRewriteSelection, replacement: String, expected: ProjectStore,
        epoch: UInt64, current: @MainActor () -> Bool) async throws -> ProjectTextController {
        guard navigationReady(), let store, store === expected, navigationEpoch == epoch, current(),
              !isChangingProject, !closePending, session?.textBackendID != nil else {
            throw DIssue(code: "container.issue.targetChanged")
        }
        let body = try selection.replacing(in: source, with: replacement)
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            try Task.checkCancellation()
            guard self.store === store, navigationEpoch == epoch, current(), !closePending else {
                throw DIssue(code: "container.issue.targetChanged")
            }
            let saved = try await store.createTextDocument(name: name, text: body)
            guard self.store === store else { throw DIssue(code: "container.issue.targetChanged") }
            applyManifest(saved)
            showingAllArtworks = false
            loadActiveDocument()
            guard let text, text.editor.document.id == saved.activeDocumentID,
                  text.editor.document.text.utf8.elementsEqual(body.utf8) else {
                throw DIssue(code: "container.issue.targetChanged")
            }
            text.rememberPrior(source)
            return text
        } catch {
            audio?.resumeAdmissions()
            throw error
        }
    }

    public func createTextDocument(name: String = "新文稿") async {
        guard navigationReady(), let store, !isChangingProject, !closePending,
              session?.textBackendID != nil else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createTextDocument(name: name))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "无法新建文稿，当前输入已保留", contextCode: "state.context.newDocumentFailed") }
    }

    public func editText(_ value: String, documentID: UUID) {
        guard !isChangingProject, !closePending, activeDocumentID == documentID else { return }
        text?.edit(value, documentID: documentID)
    }
    public func registerTextModel(at url: URL) async {
        guard !isBusy, !isChangingProject, !closePending, !isRegisteringTextModel,
              let registeredSession = session, let validator = registeredSession.validateTextModel else { return }
        let registeredStore = store
        isRegisteringTextModel = true
        defer { isRegisteringTextModel = false }
        do {
            let lease = try await access.acquire(selected: url)
            do {
                let reference = try await validator(lease.url)
                guard store === registeredStore, !closePending else {
                    await access.release(lease); return
                }
                try rememberCurrentWorkflowModels()
                try WorkflowModelBookmarks(settings: settings).remember(
                    identity: "text:" + (reference.revision ?? reference.directory.lastPathComponent),
                    kind: .text, name: reference.directory.lastPathComponent, bookmark: lease.bookmark)
                await setDirectory(.text, .init(reference: reference, lease: lease))
                settings.set(lease.bookmark, forKey: "workbench.textModelBookmark.v1")
                textModelState = (try? TextModelProfiles.modelStatus(for: reference)) ?? .unregistered
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "文字模型未能登记，未下载或更改任何权重", contextCode: "state.context.textModelRegistrationFailed") }
    }
    func stopVideoPreview() {
        videoPreviewIdentity = UUID()
        videoPreviewURL = nil
    }

    func report(_ error: Error, context: String, contextCode: String? = nil, code: String? = nil) {
        errorMessage = "\(context)。\n\(error.localizedDescription)"
        let presentation = DIssue.presentation(for: error)
        errorCode = code ?? contextCode ?? presentation?.code
        errorArguments = contextCode != nil || code != nil ? DIssue.causeArguments(for: error) : presentation?.arguments ?? [:]
    }
}
