import DInference
import Foundation
import Observation

extension ProjectSession {
    public var prompt: String {
        get { imageDraft.value.prompt }
        set { imageDraft.value.prompt = newValue; scheduleDraftSave() }
    }
    public var randomSeed: Bool {
        get { imageDraft.value.randomSeed }
        set { imageDraft.value.randomSeed = newValue; scheduleDraftSave() }
    }
    public var seedText: String {
        get { imageDraft.value.seedText }
        set { imageDraft.value.seedText = newValue; scheduleDraftSave() }
    }
    public var imageSettings: ImageGenerationSettings {
        get { imageDraft.value.imageSettings }
        set { imageDraft.value.imageSettings = newValue; scheduleDraftSave() }
    }
    public var referenceImageAsset: ProjectAsset? {
        manifest?.assets.first { $0.id == referenceImageAssetID }
    }
    public var imageCapability: ImageExecutionCapability { session?.imageCapability ?? .verified512 }
    public var textCapability: TextExecutionCapability? { session?.textCapability }
    public var audioCapability: AudioExecutionCapability? { session?.audioCapability }
    public var musicCapability: AudioExecutionCapability? { session?.musicCapability }

    /// Transient field parsing errors block all submission paths, including shortcuts.
    /// They are not project content and must not leak across document navigation.
    public func setParameterEditingError(_ error: String?, for mode: CreatorMode, documentID: UUID?) {
        guard let documentID, activeDocumentID == documentID else { return }
        parameterEditingErrors[mode] = error
    }

    public var imageConfigurationError: String? {
        if let error = parameterEditingErrors[.image] { return error }
        if referenceImageAssetID != nil && !imageCapability.supportsReferenceImage {
            return "当前图像后端不支持参考编辑；请切换已支持该能力的模型部署。"
        }
        do { _ = try imageSettings.request(prompt: "validation", seed: 0, capability: imageCapability); return nil }
        catch { return error.localizedDescription }
    }
    public var documents: [ProjectDocument] { manifest?.documents ?? [] }
    public var activeDocumentID: UUID? { manifest?.activeDocumentID }
    public var activeDocument: ProjectDocument? { manifest?.activeDocument }
    public var documentJobs: [ProjectJob] {
        manifest?.jobs.filter { $0.documentID == activeDocumentID } ?? []
    }
    public var visibleAssets: [ProjectAsset] {
        guard let manifest else { return [] }
        guard activeDocument?.kind == .image || showingAllArtworks else { return [] }
        if showingAllArtworks { return manifest.assets.filter { $0.mediaType == "image/png" } }
        let jobs = Set(documentJobs.map(\.id))
        return manifest.assets.filter {
            $0.mediaType == "image/png"
                && ($0.id == activeDocument?.sourceAssetID || $0.id == referenceImageAssetID || $0.jobID.map(jobs.contains) == true)
        }
    }
    public var pitchIsBusy: Bool {
        !pitchAdmissions.isEmpty || documentJobs.contains { job in
            if job.request.input.pitchSource != nil { return activeJobIDs.contains(job.id) || pendingSaves[job.id] != nil }
            return false
        }
    }
    public var pitchIsStale: Bool {
        guard let result = pitchResult, let draft = audio?.document ?? activeDocument?.audioDraft else { return pitchResult != nil }
        if audio?.isDirty == true { return true }
        return (pitchResultAssetID.map { activeDocument?.pitchAnalysis?.expiredAssetIDs.contains($0) == true } ?? false)
            || result.source.documentID != draft.id || result.source.assetID != draft.assetID
            || result.source.documentRevision != draft.revision
    }
    public var pitchHasSaved: Bool {
        guard let id = pitchResultAssetID else { return false }
        return activeDocument?.pitchAnalysis?.acceptedAssetIDs.contains(id) == true
    }
    public var canAnalyzePitch: Bool {
        hasPitchEngine && !pitchModelIdentity.isEmpty && activeDocument?.audioDraft != nil && audio?.canEdit == true
            && audio?.hasUnsubmittedInput == false && !isChangingProject && !closePending
            && !isBusy && (activeDocument?.pitchAnalysis?.selectedAssetID == nil || pitchHasSaved)
    }

    public func analyzePitch() async {
        guard canAnalyzePitch, let documentID = activeDocumentID, let store, let session,
              let audio else { return }
        let contextID = audio.contextID
        let identity = pitchModelIdentity
        let id = UUID(); let preceding = admissionTail
        activeJobIDs.insert(id); liveStates[id] = .preparing; phases[id] = "正在准备原声音高分析"; phaseCodes[id] = "preparingPitch"
        pitchStatus = nil
        audio.transport.stopPlayback(); stopVideoPreview(); startPolling()
        let admission = Task { [self] in
            defer { pitchAdmissions.removeValue(forKey: id) }
            if let preceding { await preceding.value }
            do {
                guard await audio.flushPendingWrites() else { throw AudioMediaError.unavailable("请先保存原声输入", presentationCode: "media.audio.unavailable.saveSourceAudioFirst") }
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let binding = try await resolveWorkflowModel(.pitch, identity: identity, session: session)
                pitchRunBindings[id] = binding
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let reference = binding.reference
                let input = try await store.preparePitchInput(documentID: documentID, runID: id)
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let saved = Task<ProjectManifest, Error> { await store.snapshot() }
                let analysis = try binding.analysisInput(input, directory: (session.artifactStore ?? store).artifactDirectory)
                await admit(id: id, model: reference, input: analysis, documentID: documentID,
                            savedDraft: saved, store: store, session: session, backendID: binding.backendID)
            } catch {
                let cancelled = error is CancellationError
                await removeActive(id); phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id); liveStates.removeValue(forKey: id)
                pitchStatus = cancelled ? "识别已取消，原声保持不变。" : "识别未开始：" + error.localizedDescription
                pitchStatusCode = cancelled ? "state.pitch.cancelled" : "state.pitch.notStarted"; pitchStatusArguments = cancelled ? [:] : DIssue.causeArguments(for: error)
                if !cancelled { report(error, context: "音高分析未提交，原声保持不变", contextCode: "state.context.pitchNotSubmitted") }
            }
        }
        pitchAdmissions[id] = admission; admissionTail = admission
        await admission.value
    }

    public func cancelPitchAnalysis() async {
        let ids = Set(pitchAdmissions.keys).union(documentJobs.compactMap { job in
            if job.request.input.pitchSource != nil, activeJobIDs.contains(job.id) { return job.id }
            return nil
        })
        for id in ids { await cancel(id) }
    }

    public func refreshPitchAnalysis() async {
        let documentID = activeDocumentID
        guard let store, let id = activeDocument?.pitchAnalysis?.selectedAssetID else {
            pitchResult = nil; pitchResultAssetID = nil; return
        }
        do {
            let result = try await store.readPitchAnalysis(assetID: id)
            guard documentID == activeDocumentID, activeDocument?.pitchAnalysis?.selectedAssetID == id else { return }
            pitchResult = result; pitchResultAssetID = id
        } catch {
            guard documentID == activeDocumentID else { return }
            pitchResult = nil; pitchResultAssetID = id
            pitchStatus = "已保存分析暂不可读取：" + error.localizedDescription
            pitchStatusCode = "state.pitch.savedUnavailable"; pitchStatusArguments = DIssue.causeArguments(for: error)
        }
    }

    public func decidePitchAnalysis(accept: Bool) async {
        guard !isChangingProject, !pitchIsBusy, let store, let id = pitchResultAssetID,
              let documentID = activeDocumentID, !accept || !pitchIsStale else { return }
        do {
            let saved = try await store.decidePitchAnalysis(assetID: id, documentID: documentID, accept: accept)
            guard self.store === store, documentID == activeDocumentID else { return }
            applyManifest(saved)
            pitchStatus = accept ? "分析已保留，原始录音未改变。" : "候选已拒绝，原声与已保留分析未改变。"
            pitchStatusCode = accept ? "state.pitch.retained" : "state.pitch.rejected"
            await refreshPitchAnalysis()
        } catch {
            guard self.store === store, documentID == activeDocumentID else { return }
            pitchStatus = error.localizedDescription; pitchStatusCode = DIssue.presentation(for: error)?.code ?? "workflow.stepStatus.failed"; pitchStatusArguments = DIssue.presentation(for: error)?.arguments ?? [:]; report(error, context: "候选决定未保存，可重试", contextCode: "state.context.candidateDecisionNotSaved")
        }
    }

    public func exportPitchAnalysis(to url: URL) async {
        guard !isChangingProject, !pitchIsBusy, let store, let id = pitchResultAssetID else { return }
        let documentID = activeDocumentID
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await store.exportPitchAnalysis(assetID: id, to: url)
            guard self.store === store, documentID == activeDocumentID, pitchResultAssetID == id else { return }
            pitchStatus = "分析JSON已导出。"; pitchStatusCode = "state.pitch.exported"
        } catch {
            guard self.store === store, documentID == activeDocumentID else { return }
            pitchStatus = error.localizedDescription; pitchStatusCode = DIssue.presentation(for: error)?.code ?? "workflow.stepStatus.failed"; pitchStatusArguments = DIssue.presentation(for: error)?.arguments ?? [:]; report(error, context: "分析未导出；已有文件保持不变", contextCode: "state.context.analysisNotExported")
        }
    }

    func installAudioController(for audioStore: ProjectStore) {
        audio?.deactivateAfterClose()
        guard audioEnabled, let manifest else { audio = nil; return }
        let contextID = UUID()
        let transport = injectedAudioTransport ?? AudioTransport(recordingEnabled: audioRecordingEnabled)
        audio = ProjectAudioController(contextID: contextID, store: audioStore,
                                       transport: transport,
                                       recordingEnabled: audioRecordingEnabled) { [weak self] updated in
            guard let self, self.audio?.contextID == contextID else { return }
            let previousDocumentID = self.activeDocumentID
            self.applyManifest(updated)
            if previousDocumentID != self.activeDocumentID { self.loadActiveDocument() }
        }
        audio?.synchronize(manifest)
    }

    func admit(id: UUID, model: ModelReference, input: InferenceInput,
                       loadingSelection: InferenceLoadingSelection? = nil, documentID: UUID,
                       savedDraft: Task<ProjectManifest, Error>, store: ProjectStore, session: WorkbenchSession,
                       backendID: String? = nil, imageReferenceAssetID: UUID? = nil) async {
        do {
            let saved = try await savedDraft.value
            applyManifest(saved)
            let request = try InferenceRequest.freeze(id: id, model: model, input: input, loadingSelection: loadingSelection)
            let capturedVideo: ProjectDocument?
            if case .video = input { capturedVideo = saved.documents.first { $0.id == documentID } } else { capturedVideo = nil }
            applyManifest(try await store.enqueue(request: request, documentID: documentID,
                                                 capturedVideoDocument: capturedVideo,
                                                 capturedImageReferenceAssetID: imageReferenceAssetID,
                                                 artifactOwner: session.artifactStore))
            if cancellationRequests.contains(request.id) {
                await finish(id: request.id, outcome: .cancelled, store: store)
                return
            }
            stopVideoPreview()
            if cancellationRequests.contains(request.id) {
                await finish(id: request.id, outcome: .cancelled, store: store)
                return
            }
            let run = try await session.engine.submit(request, backendID: backendID ?? session.backendID)
            handles[run.id] = run
            phases[run.id] = cancellationRequests.contains(run.id) ? "正在取消" : "排队中"
            phaseCodes[run.id] = cancellationRequests.contains(run.id) ? "cancelling" : "queued"
            // This task belongs to the workbench, not to a SwiftUI view's lifetime.
            workers[run.id] = Task { [self] in
                do {
                    for try await event in run.events {
                        if case .progress(let completed, let total) = event, total > 0 {
                            progress[run.id] = min(1, max(0, Double(completed) / Double(total)))
                        }
                    }
                } catch {
                    // The authoritative outcome follows release, even after stream failure.
                }
                let outcome = await run.outcome()
                await finish(id: run.id, outcome: outcome, store: store)
            }
            if cancellationRequests.contains(run.id) { await run.cancel() }
        } catch {
            if error is CancellationError, cancellationRequests.contains(id),
               (await store.snapshot()).jobs.contains(where: { $0.id == id }) {
                await finish(id: id, outcome: .cancelled, store: store)
                return
            }
            let failure = (error as? InferenceFailure) ?? .backendFailed(error.localizedDescription)
            if (await store.snapshot()).jobs.contains(where: { $0.id == id }) {
                await finish(id: id, outcome: .failed(failure), store: store)
            } else {
                await removeActive(id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
                report(error, context: "任务未能保存，因此没有开始生成", contextCode: "state.context.jobSavePreventedGeneration")
            }
        }
    }

    public func cancel(_ id: UUID) async {
        guard activeJobIDs.contains(id) else { return }
        cancellationRequests.insert(id)
        imageAdmissions[id]?.cancel()
        pitchAdmissions[id]?.cancel()
        liveStates[id] = .cancelling
        phases[id] = "正在取消，等待计算结束并释放资源"; phaseCodes[id] = "cancellingDrain"
        if let run = handles[id] { await run.cancel() }
    }

    private func finish(id: UUID, outcome: RunOutcome, store: ProjectStore) async {
        liveStates[id] = .saving
        phases[id] = "正在保存作品与记录"; phaseCodes[id] = "saving"
        do {
            try await persist(id: id, outcome: outcome, store: store)
            pendingSaves.removeValue(forKey: id)
        } catch {
            pendingSaves[id] = outcome
            phases[id] = "保存未完成，请连接磁盘后重试恢复"; phaseCodes[id] = "saveRecovery"
            report(error, context: "计算已结束，但记录尚未保存。作品文件会保留；请使用“恢复作品”重试", contextCode: "state.context.computationFinishedSavePending")
        }
        await removeActive(id)
        if pendingSaves[id] == nil { phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id); liveStates.removeValue(forKey: id) }
        await refreshAssets()
        await refreshPitchAnalysis()
    }

    func persist(id: UUID, outcome: RunOutcome, store: ProjectStore) async throws {
        switch outcome {
        case .completed(let result):
            let origin = manifest?.jobs.first(where: { $0.id == id })?.documentID
            let selection = selectionVersion
            let localResult: InferenceResult
            if let owner = session?.artifactStore, owner !== store,
               let request = manifest?.jobs.first(where: { $0.id == id })?.request {
                localResult = try await store.copyRuntimeResult(result, request: request, from: owner)
            } else { localResult = result }
            applyManifest(try await store.complete(id: id, result: localResult, names: creationNames))
            if automaticResultSelectionEnabled, activeDocument?.kind == .image, !showingAllArtworks, origin == activeDocumentID, selection == selectionVersion,
               let assetID = manifest?.jobs.first(where: { $0.id == id })?.artifactIDs.first {
                await selectAsset(assetID)
            }
        case .cancelled:
            applyManifest(try await store.updateJob(id: id, state: .cancelled))
        case .failed(let failure):
            let presentation = DIssue.presentation(for: failure)
            applyManifest(try await store.updateJob(id: id, state: .failed, error: failure.localizedDescription,
                errorCode: presentation?.code, errorArguments: presentation?.arguments))
            report(failure, context: "生成失败", contextCode: "state.context.generationFailed")
        }
    }

    func removeActive(_ id: UUID) async {
        // The authoritative run outcome has drained and released compute before this point.
        // Hold the library lease through cancellation, then release before declaring the job idle.
        if let lease = usageLeases.removeValue(forKey: id), let modelLibrary {
            await modelLibrary.release(lease)
        }
        if let binding = pitchRunBindings.removeValue(forKey: id) { await binding.release() }
        activeJobIDs.remove(id)
        handles.removeValue(forKey: id)
        workers.removeValue(forKey: id)
        cancellationRequests.remove(id)
        if activeJobIDs.isEmpty { poller?.cancel(); poller = nil }
    }

    func startPolling() {
        guard poller == nil, let session else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                let snapshot = await session.status()
                guard let self, !Task.isCancelled else { return }
                for id in snapshot.queuedRunIDs where self.activeJobIDs.contains(id)
                    && !self.cancellationRequests.contains(id) && self.liveStates[id] != .saving {
                    self.phases[id] = "排队中"
                    self.phaseCodes[id] = "queued"
                    self.liveStates[id] = .queued
                }
                if let id = snapshot.activeRunID, self.activeJobIDs.contains(id), self.liveStates[id] != .saving {
                    self.phases[id] = self.cancellationRequests.contains(id)
                        ? "正在取消，等待计算结束并释放资源" : (snapshot.phase ?? "正在生成")
                    self.phaseCodes[id] = self.cancellationRequests.contains(id) ? "cancellingDrain" : snapshot.phaseCode(for: id)
                    self.liveStates[id] = self.cancellationRequests.contains(id) ? .cancelling : (snapshot.state ?? .generating)
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    public func recoverArtifacts() async {
        guard let store, !isBusy, !isChangingProject else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        await recoverArtifacts(in: store)
    }

    func recoverArtifacts(in store: ProjectStore) async {
        do {
            try await flushDraft(to: store)
            for (id, outcome) in pendingSaves {
                try await persist(id: id, outcome: outcome, store: store)
                pendingSaves.removeValue(forKey: id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
            }
            if let owner = session?.artifactStore, owner !== store {
                applyManifest(try await store.recoverSharedRuntimeArtifacts(from: owner, names: creationNames))
            } else { applyManifest(try await store.recoverPublishedArtifacts(names: creationNames)) }
            await refreshAssets()
        } catch { report(error, context: "恢复尚未完成，请确认项目磁盘可用且允许写入", contextCode: "state.context.recoveryIncomplete") }
    }

    /// Compatibility entry point: reuse always creates a separate creative document.
    public func copySettings(from jobID: UUID) async {
        guard let assetID = manifest?.jobs.first(where: { $0.id == jobID })?.artifactIDs.first else { return }
        await forkDocument(from: assetID)
    }

    public func createDocument(name: String = "新创作") async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createDocument(name: name))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "无法新建创作；当前输入已保留", contextCode: "state.context.newCreationFailed") }
    }

    /// Imports into project ownership and switches only after all current editor state is safe.
    public func importImageReference(at url: URL, name: String, documentID originID: UUID,
                                     navigationEpoch originEpoch: UInt64) async {
        guard navigationReady(), let store, let documentID = activeDocumentID,
              creatorMode == .image, documentID == originID, navigationEpoch == originEpoch,
              activeDocument?.kind == .image, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        let selection = selectionVersion
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await flushDraft(to: store)
            let updated = try await store.importImageReference(at: url, name: name, documentID: documentID)
            guard self.store === store, activeDocumentID == documentID else { return }
            applyManifest(updated)
            if selection == selectionVersion {
                selectedAssetID = updated.documents.first { $0.id == documentID }?.selectedAssetID
                advanceSelectionVersion()
            }
            referenceImageAssetID = updated.documents.first { $0.id == documentID }?.draft.referenceImageAssetID
            try await flushDraft(to: store)
            await refreshAssets()
        } catch { report(error, context: "参考图导入失败；原文件和当前输入已保留", contextCode: "state.context.referenceImportFailed") }
    }

    public func setImageReference(_ assetID: UUID?, documentID originID: UUID,
                                 navigationEpoch originEpoch: UInt64) async {
        guard let store, let documentID = activeDocumentID, activeDocument?.kind == .image,
              creatorMode == .image, documentID == originID, navigationEpoch == originEpoch,
              !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        let selection = selectionVersion
        do {
            try await flushDraft(to: store)
            let updated = try await store.setImageReference(assetID, documentID: documentID)
            guard self.store === store, activeDocumentID == documentID else { return }
            applyManifest(updated)
            if selection == selectionVersion {
                selectedAssetID = updated.documents.first { $0.id == documentID }?.selectedAssetID
                advanceSelectionVersion()
            }
            referenceImageAssetID = assetID
            try await flushDraft(to: store)
        } catch { report(error, context: "无法更换参考图；已有内容保留", contextCode: "state.context.referenceReplacementFailed") }
    }

    public func importAudio(at url: URL, name: String) async -> Bool {
        guard navigationReady(), let store, let audio, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            let contextID = audio.contextID
            let updated = try await store.importAudio(at: url, name: name)
            guard self.store === store, self.audio?.contextID == contextID else {
                audio.resumeAdmissions(); return false
            }
            applyManifest(updated)
            showingAllArtworks = false
            loadActiveDocument()
            guard let documentID = activeDocumentID else { return false }
            return await audio.refreshInspection(contextID: contextID, documentID: documentID)
        } catch {
            audio.resumeAdmissions()
            report(error, context: "原声导入失败；来源和当前文档均已保留", contextCode: "state.context.originalAudioImportFailed")
            return false
        }
    }

    public func startAudioRecording(name: String) async -> Bool {
        guard recordings.isIdle else { return false }
        guard audioRecordingEnabled else {
            reportIssue(DIssue(code: "state.notice.recordingUnavailable"))
            return false
        }
        guard navigationReady(), let store, let audio, !isChangingProject, !closePending else { return false }
        do { try await flushDraft(to: store) }
        catch { report(error, context: "当前文档尚未安全保存，不能开始录音", contextCode: "state.context.recordingBlockedBySave"); return false }
        let result = await audio.startRecording(name: name)
        if !result, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        return result
    }

    public func startChatRecording(sessionID: UUID, controller: ChatController, locale: String, recordingName: String = "Chat voice recording", transcriptName: String = "Speech transcription", draftName: String = "Transcription draft") async {
        guard chat === controller, !isBusy, !isChangingProject, !closePending, audioRecordingEnabled,
              let store, let audio, recordings.isIdle else { return }
        await recordings.startChat(sessionID: sessionID, controller: controller, store: store, audio: audio,
            locale: locale, recordingName: recordingName, transcriptName: transcriptName, draftName: draftName,
            prepare: { try await prepareRecording(store) },
            current: { chat === controller && self.store === store },
            failed: { report($0, context: "聊天录音未开始", contextCode: "state.context.chatRecordingNotStarted") })
    }

    public func finishChatRecording() async {
        await recordings.finishChat(current: { chat === $0 && store === $1 }) { error, recordingSaved in
            report(error, context: recordingSaved ? "原录音已保留；聊天转写未完成" : "录音尚未完成保存",
                code: recordingSaved ? "chat.recording.transcriptionIncomplete" : "chat.recording.saveIncomplete")
        }
    }

    private func prepareRecording(_ store: ProjectStore) async throws {
        try await flushDraft(to: store)
        stopVideoPreview()
        audioCreationTransport.stopPlayback()
    }

    public func startWorkflowRecording(nodeID: UUID, controller: WorkflowController) async {
        guard workflow === controller else { return }
        guard navigationReady() else {
            if let errorMessage { controller.reportIssue(.init(errorMessage, code: errorCode, arguments: errorArguments)) }
            return
        }
        guard workflow === controller, recordings.isIdle, !controller.isRunning,
              audioRecordingEnabled, let store, let audio,
              let target = controller.assetBindingTarget(nodeID: nodeID), !audio.isBusy, !isChangingProject, !closePending else { return }
        await recordings.startWorkflow(nodeID: nodeID, controller: controller, target: target, audio: audio,
            name: { creationText("project.creation.workflowRecording", "Workflow Recording") },
            prepare: { try await prepareRecording(store) },
            current: { workflow === controller && self.store === store && !isChangingProject && !closePending })
    }

    public func finishWorkflowRecording() async {
        await recordings.finishWorkflow { workflow === $0 }
    }

    public func prepareWorkflowPreview(_ reference: WorkflowAssetReference, controller: WorkflowController, requestID: UUID) async -> URL? {
        guard workflow === controller, !isBusy, !isChangingProject, !closePending, let store else { return nil }
        workflowPreviewReference = reference
        workflowPreviewRequestID = requestID
        do {
            let (url, asset) = try await store.workflowMedia(reference)
            try Task.checkCancellation()
            guard workflow === controller, self.store === store, workflowPreviewRequestID == requestID,
                  workflowPreviewReference == reference, !isBusy, !isChangingProject, !closePending else { return nil }
            stopVideoPreview()
            try Task.checkCancellation()
            guard workflow === controller, self.store === store, workflowPreviewReference == reference,
                  workflowPreviewRequestID == requestID,
                  !isBusy, !isChangingProject, !closePending else { return nil }
            audio?.transport.stopPlayback(); audioCreationTransport.stopPlayback()
            if reference.kind == .audio {
                guard let metadata = asset.metadata.audio else { throw AudioMediaError.invalidMedia("缺少已登记音频格式", presentationCode: "media.audio.invalidMedia.registeredAudioFormatMissing") }
                let policy = try await store.workflowAudioPlaybackPolicy(reference)
                try Task.checkCancellation()
                guard workflow === controller, self.store === store, workflowPreviewRequestID == requestID,
                      workflowPreviewReference == reference, !isBusy, !isChangingProject, !closePending else { return nil }
                try audioCreationTransport.preparePlayback(url: url, format: metadata.format, policy: policy)
            } else if reference.kind == .video {
                guard asset.metadata.video != nil else { throw AudioMediaError.invalidMedia("缺少已登记视频格式", presentationCode: "media.audio.invalidMedia.registeredVideoFormatMissing") }
                videoPreviewURL = url
            } else { throw AudioMediaError.unavailable("此资产不是音视频", presentationCode: "media.audio.unavailable.assetIsNotAudiovisual") }
            return url
        } catch { if workflowPreviewRequestID == requestID, !(error is CancellationError) { controller.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }; return nil }
    }

    public func playWorkflowAudio(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference, reference.kind == .audio, !isBusy else { return }
        do { try audioCreationTransport.play() } catch { workflow?.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func pauseWorkflowAudio(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference,
              reference.kind == .audio else { return }
        audioCreationTransport.pause()
    }
    public func endWorkflowPreview(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference else { return }
        workflowPreviewRequestID = nil; workflowPreviewReference = nil; audioCreationTransport.stopPlayback(); stopVideoPreview()
    }

    public func finishAudioRecording() async -> Bool {
        guard let audio, !isChangingProject, !closePending else { return false }
        let result = await audio.finishRecording()
        if !result, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        return result
    }

    public func retryPendingAudioCapture(id: UUID) async -> Bool {
        guard !isTextWorking, !isRegisteringTextModel, text?.hasPendingCandidate != true,
              let store, let audio, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await audio.prepareForRecovery(id: id) else {
            if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        do { try await flushDraft(to: store) }
        catch {
            audio.resumeAdmissions()
            report(error, context: "当前文档尚未安全保存，不能恢复录音", contextCode: "state.context.recordingRecoveryBlockedBySave")
            return false
        }
        let result = await audio.retryPendingCapture(id: id)
        if !result {
            audio.resumeAdmissions()
            if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        }
        return result
    }

    @discardableResult
    public func keepPendingAudioCaptureForRecovery(id: UUID) -> Bool {
        guard !isChangingProject, !closePending, let audio,
              audio.keepPendingCaptureForRecovery(id: id) else { return false }
        recordings.releaseForRecovery(audio: audio, id: id)
        return true
    }

    @discardableResult
    public func setAudioNoteInput(_ value: String, contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.setNoteInput(value, contextID: contextID, documentID: documentID) ?? false
    }

    @discardableResult
    public func setAudioClipInput(name: String, range: AudioFrameRange?, note: String = "",
                                  contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.setClipInput(name: name, range: range, note: note,
                                   contextID: contextID, documentID: documentID) ?? false
    }

    @discardableResult
    public func discardAudioEditorInput(contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.discardUnsubmittedInput(contextID: contextID, documentID: documentID) ?? false
    }

    public func saveAudioNote(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.saveNote(contextID: contextID, documentID: documentID) ?? false
    }

    public func addAudioClip(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.addClip(contextID: contextID, documentID: documentID) ?? false
    }

    public func selectFullAudio(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.selectFullAudio(contextID: contextID, documentID: documentID) ?? false
    }

    public func selectAudioClip(id: UUID, contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.selectClip(id: id, contextID: contextID, documentID: documentID) ?? false
    }

    public func refreshActiveAudioInspection(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.refreshInspection(contextID: contextID, documentID: documentID) ?? false
    }

    public func exportOriginalAudio(to url: URL, contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportOriginal(to: url, contextID: contextID, documentID: documentID) ?? false
    }

    public func exportAudioClip(id: UUID, to url: URL,
                                contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportClip(id: id, to: url, contextID: contextID, documentID: documentID) ?? false
    }

    public func exportAudioRange(_ range: AudioFrameRange, to url: URL,
                                 contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportRange(range, to: url, contextID: contextID,
                                        documentID: documentID) ?? false
    }

    public func prepareRecipePNG(assetID: UUID, disclosure: RecipeDisclosure) async throws -> Data {
        guard let store, !isChangingProject, !closePending else { throw ProjectStoreError.invalidTransition }
        return try await store.prepareRecipePNG(assetID: assetID, disclosure: disclosure)
    }

    public func createRecipeDocument(_ recipe: GenerationRecipe, expectedProjectID: UUID) async -> Bool {
        guard navigationReady() else { return false }
        guard let store, manifest?.id == expectedProjectID, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createRecipeDocument(recipe, name: creationText("project.creation.fromRecipe", "From PNG Recipe")))
            showingAllArtworks = false
            loadActiveDocument()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "无法从配方新建创作；当前输入已保留", contextCode: "state.context.recipeCreationFailed"); return false }
    }

    public func renameDocument(id: UUID, name: String) async {
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do { applyManifest(try await store.renameDocument(id: id, name: name)) }
        catch { report(error, context: "创作名称未能保存", contextCode: "state.context.creationNameSaveFailed") }
    }

    @discardableResult public func selectDocument(id: UUID) async -> Bool {
        guard navigationReady(), let target = documents.first(where: { $0.id == id }),
              availableCreatorModes.contains(CreatorMode(target.kind)),
              let store, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.selectDocument(id: id))
            showingAllArtworks = false
            loadActiveDocument()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前创作", contextCode: "state.context.draftSaveCreationRetained"); return false }
    }

    public func showAllArtworks() async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            showingAllArtworks = true
            advanceSelectionVersion()
            audio?.resumeAdmissions()
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前创作", contextCode: "state.context.draftSaveCreationRetained") }
    }

    public func selectAsset(_ id: UUID?) async {
        guard let store, !isChangingProject, !closePending else { return }
        if let id, !visibleAssets.contains(where: { $0.id == id }) { return }
        advanceSelectionVersion()
        let version = selectionVersion
        if showingAllArtworks { selectedAssetID = id; return }
        guard let documentID = activeDocumentID else { return }
        let preceding = selectionWriteTail
        let write = Task {
            if let preceding { await preceding.value }
            return try await store.setSelectedAsset(id, documentID: documentID)
        }
        selectionWriteTail = Task { _ = try? await write.value }
        do {
            let updated = try await write.value
            guard self.store === store else { return }
            applyManifest(updated)
            if activeDocumentID == documentID, !showingAllArtworks, version == selectionVersion {
                selectedAssetID = id
            }
        } catch { report(error, context: "作品选择未能保存", contextCode: "state.context.resultSelectionSaveFailed") }
    }

    private func queueMetadataWrite(
        _ operation: @escaping @Sendable () async throws -> ProjectManifest
    ) -> Task<ProjectManifest, Error> {
        let preceding = metadataWriteTail
        let write = Task {
            if let preceding { await preceding.value }
            return try await operation()
        }
        metadataWriteTail = Task { _ = try? await write.value }
        return write
    }

    public var canEditLibraryMetadata: Bool { store != nil && !isChangingProject && !closePending }

    /// Captures the actual writer and per-field baseline; unrelated annotation edits survive.
    public func saveAssetAnnotations(owner: ProjectStore, expected: ProjectAssetEditBaseline,
                                     name: String? = nil, note: String? = nil, isFavorite: Bool? = nil) async throws {
        guard canEditLibraryMetadata, store === owner, manifest?.id == expected.projectID,
              manifest?.effectiveInstanceID == expected.instanceID else { throw DIssue(code: "state.failure.assetInstanceChangedDraftNotSubmitted") }
        let write = queueMetadataWrite { [weak self] in
            guard await MainActor.run(body: { self?.store === owner && self?.manifest?.effectiveInstanceID == expected.instanceID }) else {
                throw DIssue(code: "state.failure.assetInstanceChangedDraftNotSubmitted")
            }
            return try await owner.updateAsset(id: expected.assetID, name: name, note: note, isFavorite: isFavorite, expected: expected)
        }
        let updated = try await write.value
        guard store === owner, manifest?.effectiveInstanceID == expected.instanceID else {
            throw DIssue(code: "state.failure.annotationsSavedToOriginalInstance")
        }
        applyManifest(updated)
        await workflow?.refreshAvailableAssets(instanceID: expected.instanceID)
    }

    public func updateCandidate(assetID: UUID, name: String? = nil, isFavorite: Bool? = nil, note: String? = nil) async {
        guard let owner = store, let manifest, let asset = manifest.assets.first(where: { $0.id == assetID }), canEditLibraryMetadata else { return }
        do { try await saveAssetAnnotations(owner: owner, expected: .init(project: manifest, asset: asset), name: name, note: note, isFavorite: isFavorite) }
        catch { if store === owner { report(error, context: "作品名称、收藏或备注未能保存", contextCode: "state.context.resultMetadataSaveFailed") } }
    }

    public enum AssetAdoption: Sendable {
        case adopt(assetID: UUID)
        case clear(documentID: UUID)
    }

    public func adoptAsset(_ action: AssetAdoption) async {
        guard let store, !isChangingProject, !closePending else { return }
        let documentID: UUID, assetID: UUID?
        switch action {
        case .adopt(let id):
            guard let asset = manifest?.assets.first(where: { $0.id == id }),
                  let owner = manifest?.jobs.first(where: { $0.id == asset.jobID })?.documentID else { return }
            documentID = owner
            assetID = id
        case .clear(let owner):
            documentID = owner
            assetID = nil
        }
        let write = queueMetadataWrite { try await store.adoptAsset(id: assetID, documentID: documentID) }
        do { applyManifest(try await write.value) }
        catch {
            switch action {
            case .adopt: report(error, context: "采用状态未能保存", contextCode: "state.context.adoptionSaveFailed")
            case .clear: report(error, context: "取消采用未能保存", contextCode: "state.context.revokeAdoptionSaveFailed")
            }
        }
    }

    public func forkCompatibilityIssue(for assetID: UUID) -> DIssue? {
        guard let asset = manifest?.assets.first(where: { $0.id == assetID }),
              let job = manifest?.jobs.first(where: { $0.id == asset.jobID }),
              case .image(let image)? = try? job.request.documentInput() else {
            return DIssue(code: "workbench.native.fork.missing")
        }
        guard (try? imageCapability.validate(image)) != nil,
              let revision = job.request.model.revision, revision == selectedModelRevision else {
            return DIssue(code: "workbench.native.fork.mismatch")
        }
        return nil
    }
}
