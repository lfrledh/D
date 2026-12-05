import Foundation
import Observation

public struct AudioCaptureHandle: Sendable, Equatable {
    public let contextID: UUID
    public let captureID: UUID
}

/// A verified, read-only view of one registered original and its persisted draft.
public struct ProjectAudioInspection: Sendable {
    public let document: AudioDraftDocument
    public let asset: ProjectAsset
    public let url: URL
    public let metadata: AudioAssetMetadata
    public let waveform: [AudioPeak]

    public init(document: AudioDraftDocument, asset: ProjectAsset, url: URL,
                metadata: AudioAssetMetadata, waveform: [AudioPeak]) {
        self.document = document
        self.asset = asset
        self.url = url
        self.metadata = metadata
        self.waveform = waveform
    }
}

/// Owns the audio state for exactly one open-project context. Views never write the store.
@MainActor @Observable
public final class ProjectAudioController {
    public let contextID: UUID
    public let transport: AudioTransport
    public private(set) var document: AudioDraftDocument?
    public private(set) var inspection: ProjectAudioInspection?
    public private(set) var pendingCaptures: [AudioCaptureReservation] = []
    public private(set) var isInspecting = false
    public private(set) var isSaving = false
    public private(set) var isFinalizing = false
    public private(set) var errorMessage: String? {
        didSet { errorCode = nil; errorArguments = [:] }
    }
    public private(set) var errorCode: String?
    public private(set) var errorArguments: [String: String] = [:]

    /// Editor-owned input. These values are intentionally separate from the persisted draft.
    public private(set) var noteInput = ""
    public private(set) var clipNameInput = ""
    public private(set) var clipNoteInput = ""
    public private(set) var clipRangeInput: AudioFrameRange?
    /// Byte-sensitive editor generation also provides an Observation invalidation token.
    public private(set) var editorRevision: UInt64 = 0

    public var waveform: [AudioPeak] { inspection?.waveform ?? [] }
    public var metadata: AudioAssetMetadata? { inspection?.metadata }
    public var documentID: UUID? { document?.id }
    var requiresCaptureDrain: Bool {
        (isStartingRecording && !permissionRequestDetached) || isFinalizing
            || transport.state == .requestingPermission || transport.state == .recording
    }
    public var isBusy: Bool { isSaving || isInspecting || requiresCaptureDrain }
    /// Capture publication creates another document; never admit edits it could replace.
    public var canEdit: Bool {
        isActive && admissionsOpen && (!isStartingRecording || permissionRequestDetached)
            && !isFinalizing && transport.state != .requestingPermission
            && transport.state != .recording
    }
    public var hasUnsubmittedInput: Bool {
        _ = editorRevision
        guard let document else { return false }
        return !sameUTF8(noteInput, document.note) || !clipNameInput.isEmpty
            || !clipNoteInput.isEmpty || clipRangeInput != nil
    }
    public var isDirty: Bool { hasUnsubmittedInput || isSaving }
    public var navigationBlockIssue: WorkflowIssue? { navigationBlockIssue(discardInputs: false) }
    private func navigationBlockIssue(discardInputs: Bool) -> WorkflowIssue? {
        if hasUnsubmittedInput && !discardInputs {
            return WorkflowIssue("原声备注或片段输入尚未提交。请保存，或明确放弃这些输入后再切换。",
                code: "audio.navigation.unsubmitted")
        }
        if captureFailureBlocksNavigation {
            return WorkflowIssue("录音文件仍处于待恢复状态。请重试恢复，或明确选择保留待恢复文件后再关闭。",
                code: "audio.navigation.recovery")
        }
        return nil
    }
    public var navigationBlockMessage: String? { navigationBlockIssue?.reason }

    @ObservationIgnored private let store: ProjectStore
    @ObservationIgnored private let recordingEnabled: Bool
    @ObservationIgnored private let publish: @MainActor (ProjectManifest) -> Void
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    @ObservationIgnored private var finalizeTask: Task<Bool, Never>?
    @ObservationIgnored private var finalizeToken: UUID?
    @ObservationIgnored private var finalizingCaptureID: UUID?
    @ObservationIgnored private var activeCaptureID: UUID?
    @ObservationIgnored private var latestCaptureAttemptID: UUID?
    // Test-only suspension at the actual durable admission boundary.
    @ObservationIgnored var afterCaptureReservation: (() async -> Void)?
    @ObservationIgnored var afterCaptureLocation: (() async -> Void)?
    @ObservationIgnored private var activeCaptureURL: URL?
    @ObservationIgnored private var activeCaptureFile: AudioCaptureFile?
    @ObservationIgnored private var captureGeneration: UInt64 = 0
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var captureFailureBlocksNavigation = false
    private var isStartingRecording = false
    private var permissionRequestDetached = false
    @ObservationIgnored private var admissionsOpen = true
    @ObservationIgnored private var navigationPreparing = false

    init(contextID: UUID = UUID(), store: ProjectStore, transport: AudioTransport,
         recordingEnabled: Bool,
         publish: @escaping @MainActor (ProjectManifest) -> Void) {
        self.contextID = contextID
        self.store = store
        self.transport = transport
        self.recordingEnabled = recordingEnabled
        self.publish = publish
        transport.recordingDidFinish = { [weak self] url, error in
            self?.recordingFinished(url: url, error: error)
        }
    }

    /// Synchronizes persisted state without overwriting newer editor input for the same document.
    func synchronize(_ manifest: ProjectManifest) {
        pendingCaptures = manifest.pendingAudioCaptures
        let next = manifest.activeDocument?.kind == .audio ? manifest.activeDocument?.audioDraft : nil
        if next?.id != document?.id {
            transport.stopPlayback()
            document = next
            inspection = nil
            noteInput = next?.note ?? ""
            clipNameInput = ""
            clipNoteInput = ""
            clipRangeInput = nil
            editorRevision &+= 1
        } else if let next {
            document = next
        }
    }

    func resumeAdmissions() {
        if isActive, !navigationPreparing { admissionsOpen = true }
    }

    public func clearError() { errorMessage = nil }

    /// UI binding entry point. Identity makes a stale view unable to edit a replacement document.
    @discardableResult
    public func setNoteInput(_ value: String, contextID: UUID, documentID: UUID) -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID) else { return false }
        noteInput = value
        editorRevision &+= 1
        errorMessage = nil
        return true
    }

    /// UI binding entry point for a not-yet-submitted clip.
    @discardableResult
    public func setClipInput(name: String, range: AudioFrameRange?, note: String = "",
                             contextID: UUID, documentID: UUID) -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID) else { return false }
        clipNameInput = name
        clipRangeInput = range
        clipNoteInput = note
        editorRevision &+= 1
        errorMessage = nil
        return true
    }

    /// Explicitly discards only editor input; persisted media, drafts and captures are untouched.
    @discardableResult
    public func discardUnsubmittedInput(contextID: UUID, documentID: UUID) -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID), let document else { return false }
        noteInput = document.note
        clipNameInput = ""
        clipNoteInput = ""
        clipRangeInput = nil
        editorRevision &+= 1
        errorMessage = nil
        return true
    }

    /// The sheet's Save uses the same validated operations as the note and clip editors.
    func saveInputBeforeProjectSwitch() async -> Bool {
        guard hasUnsubmittedInput, let document else { return true }
        let id = document.id
        let hasClip = clipRangeInput != nil || !clipNameInput.isEmpty || !clipNoteInput.isEmpty
        if hasClip && clipRangeInput == nil {
            present(WorkflowIssue("片段范围尚未设置，原声稿没有改变。", code: "media.audio.clipRangeMissing"))
            return false
        }
        if !sameUTF8(noteInput, document.note), !(await saveNote(contextID: contextID, documentID: id)) { return false }
        if hasClip { return await addClip(contextID: contextID, documentID: id) }
        return true
    }

    public func saveNote(contextID: UUID, documentID: UUID) async -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID) else {
            rejectStaleEditor(); return false
        }
        let snapshot = noteInput
        let generation = editorRevision
        return await enqueue(.note(snapshot), contextID: contextID, documentID: documentID,
                             editorGeneration: generation)
    }

    public func addClip(contextID: UUID, documentID: UUID) async -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID),
              let range = clipRangeInput else {
            present(WorkflowIssue("片段范围尚未设置，原声稿没有改变。", code: "media.audio.clipRangeMissing"))
            return false
        }
        let clip = AudioClip(name: clipNameInput, range: range, note: clipNoteInput)
        let generation = editorRevision
        return await enqueue(.addClip(clip), contextID: contextID, documentID: documentID,
                             editorGeneration: generation)
    }

    public func selectFullAudio(contextID: UUID, documentID: UUID) async -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID) else {
            rejectStaleEditor(); return false
        }
        guard await enqueue(.selection(nil), contextID: contextID, documentID: documentID,
                            editorGeneration: nil) else { return false }
        return await prepareSelectedPlayback(contextID: contextID, documentID: documentID)
    }

    public func selectClip(id: UUID, contextID: UUID, documentID: UUID) async -> Bool {
        guard canEdit, matches(contextID: contextID, documentID: documentID),
              document?.clips.contains(where: { $0.id == id }) == true else {
            present(WorkflowIssue("找不到要选择的已保存片段。", code: "media.audio.savedClipSelectionMissing"))
            return false
        }
        guard await enqueue(.selection(id), contextID: contextID, documentID: documentID,
                            editorGeneration: nil) else { return false }
        return await prepareSelectedPlayback(contextID: contextID, documentID: documentID)
    }

    public func refreshInspection(contextID: UUID, documentID: UUID) async -> Bool {
        guard admissionsOpen, matches(contextID: contextID, documentID: documentID), !isInspecting else {
            return false
        }
        isInspecting = true
        defer { isInspecting = false }
        do {
            let value = try await store.inspectAudio(documentID: documentID)
            guard matches(contextID: contextID, documentID: documentID),
                  value.document == document else { return false }
            inspection = value
            guard preparePlayback(value, range: selectedRange(in: value.document)) else { return false }
            errorMessage = nil
            return true
        } catch {
            report(error, context: "原声音频检查失败；原件和草稿均未改变", code: "media.audio.inspectionFailed")
            return false
        }
    }

    public func exportOriginal(to destination: URL, contextID: UUID, documentID: UUID) async -> Bool {
        guard admissionsOpen, matches(contextID: contextID, documentID: documentID), let assetID = document?.assetID else {
            rejectStaleEditor(); return false
        }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        do {
            try await store.export(assetID: assetID, to: destination)
            guard matches(contextID: contextID, documentID: documentID) else { return false }
            errorMessage = nil
            return true
        } catch {
            report(error, context: "原声原件导出失败；请选择新的目标文件", code: "media.audio.originalExportFailed")
            return false
        }
    }

    public func exportClip(id: UUID, to destination: URL,
                           contextID: UUID, documentID: UUID) async -> Bool {
        guard admissionsOpen, matches(contextID: contextID, documentID: documentID),
              let range = document?.clips.first(where: { $0.id == id })?.range else {
            present(WorkflowIssue("找不到要导出的已保存片段。", code: "media.audio.savedClipExportMissing"))
            return false
        }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        do {
            try await store.exportAudioClip(documentID: documentID, range: range, to: destination)
            guard matches(contextID: contextID, documentID: documentID) else { return false }
            errorMessage = nil
            return true
        } catch {
            report(error, context: "原声片段导出失败；请选择新的目标文件", code: "media.audio.clipExportFailed")
            return false
        }
    }

    /// Exports an explicit half-open original-frame range without changing saved selection.
    public func exportRange(_ range: AudioFrameRange, to destination: URL,
                            contextID: UUID, documentID: UUID) async -> Bool {
        guard admissionsOpen, matches(contextID: contextID, documentID: documentID) else {
            rejectStaleEditor(); return false
        }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        do {
            try await store.exportAudioClip(documentID: documentID, range: range, to: destination)
            guard matches(contextID: contextID, documentID: documentID) else { return false }
            errorMessage = nil
            return true
        } catch {
            report(error, context: "原声范围导出失败；已保存选区没有改变", code: "media.audio.rangeExportFailed")
            return false
        }
    }

    /// Re-validates and prepares an explicit range for playback, without autoplay or persistence.
    public func preparePlayback(range: AudioFrameRange? = nil,
                                contextID: UUID, documentID: UUID) async -> Bool {
        guard admissionsOpen, matches(contextID: contextID, documentID: documentID) else {
            rejectStaleEditor(); return false
        }
        if inspection?.document.id != documentID {
            guard await refreshInspection(contextID: contextID, documentID: documentID) else { return false }
        }
        guard let inspection else { return false }
        return preparePlayback(inspection, range: range ?? selectedRange(in: document))
    }

    public func startRecording(name: String) async -> Bool {
        guard admissionsOpen, recordingEnabled else {
            report(AudioMediaError.unavailable("当前项目会话未启用录音能力", presentationCode: "media.audio.unavailable.projectRecordingNotEnabled"), context: "无法开始录音", code: "media.audio.captureStartFailed")
            return false
        }
        guard isActive, !isStartingRecording, activeCaptureID == nil, finalizeTask == nil,
              transport.state != .requestingPermission, transport.state != .recording else {
            present(WorkflowIssue("已有录音或最终化操作正在进行。", code: "media.audio.captureAlreadyActive"))
            return false
        }
        captureGeneration &+= 1
        let admissionGeneration = captureGeneration
        isStartingRecording = true
        permissionRequestDetached = false
        defer { isStartingRecording = false; permissionRequestDetached = false }
        transport.stopPlayback()
        do {
            // The reservation is durable before a permission request can suspend.
            let reservation = try await store.reserveAudioCapture(name: name)
            latestCaptureAttemptID = reservation.id
            if let afterCaptureReservation { await afterCaptureReservation() }
            let reservedManifest = await store.snapshot()
            pendingCaptures = reservedManifest.pendingAudioCaptures
            publish(reservedManifest)
            guard isActive, admissionGeneration == captureGeneration else { return false }
            let url = try await store.audioCaptureURL(id: reservation.id)
            if let afterCaptureLocation { await afterCaptureLocation() }
            guard isActive, admissionsOpen, admissionGeneration == captureGeneration else { return false }
            let generation = admissionGeneration
            activeCaptureID = reservation.id
            activeCaptureURL = url
            captureFailureBlocksNavigation = false
            errorMessage = nil
            try await transport.requestAndStartRecording(
                to: url,
                revalidate: { [weak self] in
                    guard let self, self.isActive, self.admissionsOpen,
                          self.captureGeneration == generation,
                          self.activeCaptureID == reservation.id else { throw CancellationError() }
                    let checkedURL = try await self.store.audioCaptureURL(id: reservation.id)
                    guard self.isActive, self.admissionsOpen,
                          self.captureGeneration == generation,
                          self.activeCaptureID == reservation.id else { throw CancellationError() }
                    guard checkedURL == url else {
                        throw AudioMediaError.io("录音预约位置已改变；原文件和预约已保留", presentationCode: "media.audio.io.recordingLocationChanged")
                    }
                },
                createCapture: { [weak self] in
                    guard let self, self.isActive, self.admissionsOpen,
                          self.captureGeneration == generation,
                          self.activeCaptureID == reservation.id else { throw CancellationError() }
                    let capture = try await self.store.createAudioCaptureFile(id: reservation.id)
                    guard self.isActive, self.admissionsOpen,
                          self.captureGeneration == generation,
                          self.activeCaptureID == reservation.id else { throw CancellationError() }
                    self.activeCaptureFile = capture
                    return capture
                }
            )
            guard isActive, generation == captureGeneration else { return false }
            return transport.state == .recording || finalizingCaptureID == reservation.id
        } catch is CancellationError {
            present(WorkflowIssue("录音许可请求已取消；预约已保留，可稍后恢复。", code: "media.audio.capturePermissionCancelled"))
            return false
        } catch {
            report(error, context: "录音未能开始；已登记的预约将保留供恢复", code: "media.audio.captureStartRetained")
            if transport.state == .failed { captureFailureBlocksNavigation = true }
            return false
        }
    }

    public func finishRecording() async -> Bool {
        guard isActive else { return false }
        if isStartingRecording, activeCaptureID == nil, finalizeTask == nil {
            // Admission may be suspended while the durable reservation is being
            // created. Fence that admission before it can request a device.
            permissionRequestDetached = true
            captureGeneration &+= 1
            return true
        }
        let wasRequestingPermission = transport.state == .requestingPermission
        do {
            _ = try transport.finishRecording()
            if wasRequestingPermission { permissionRequestDetached = true }
        } catch {
            report(error, context: "录音设备已停止，但文件需要稍后恢复", code: "media.audio.captureStoppedNeedsRecovery")
            captureFailureBlocksNavigation = true
        }
        if wasRequestingPermission, finalizeTask == nil {
            // AudioTransport may restore an older recordedURL and `.recorded` state. This
            // cancellation owns no device result, so detach only the new durable reservation.
            permissionRequestDetached = true
            captureGeneration &+= 1
            activeCaptureID = nil
            activeCaptureURL = nil
            activeCaptureFile = nil
            return true
        }
        guard let task = finalizeTask else {
            if transport.state == .idle, activeCaptureID != nil {
                // Permission was cancelled before a device started. Keep the durable reservation.
                captureGeneration &+= 1
                activeCaptureID = nil
                activeCaptureURL = nil
                activeCaptureFile = nil
                return true
            }
            return activeCaptureID == nil && !captureFailureBlocksNavigation
        }
        return await awaitFinalize(task)
    }

    /// A handle for this exact capture; neither a previous recordedURL nor the
    /// document selected by finalization can identify the result safely.
    public func startRecordingWithIdentity(name: String) async -> AudioCaptureHandle? {
        let previous = latestCaptureAttemptID
        guard await startRecording(name: name), let id = latestCaptureAttemptID, id != previous else { return nil }
        return .init(contextID: contextID, captureID: id)
    }

    public func finishRecordingAsset(_ identity: AudioCaptureHandle) async throws -> UUID {
        guard isActive, identity.contextID == contextID,
              activeCaptureID == nil || activeCaptureID == identity.captureID,
              finalizingCaptureID == nil || finalizingCaptureID == identity.captureID else {
            throw AudioMediaError.unavailable("此录音凭据已过期，未停止其他录音", presentationCode: "media.audio.unavailable.captureHandleExpired")
        }
        if activeCaptureID != nil || finalizeTask != nil {
            guard await finishRecording() else { throw AudioMediaError.unavailable(errorMessage ?? "录音尚未完成保存", presentationCode: errorCode ?? "media.audio.recordingNotSaved", arguments: errorArguments) }
        }
        let snapshot = await store.snapshot()
        guard isActive, let asset = snapshot.assets.first(where: { $0.id == identity.captureID }),
              asset.role == .original, asset.metadata.audio?.origin == .microphone else {
            throw AudioMediaError.unavailable("本次录音尚无已保存产物；原预约保留，不能使用以前的录音代替", presentationCode: "media.audio.unavailable.recordingHasNoSavedOutput")
        }
        return asset.id
    }

    public func retryPendingCapture(id: UUID) async -> Bool {
        guard isActive, pendingCaptures.contains(where: { $0.id == id }), finalizeTask == nil,
              transport.state != .recording, transport.state != .requestingPermission else {
            present(WorkflowIssue("找不到可恢复的录音预约，或另一音频操作尚未结束。", code: "media.audio.captureRecoveryUnavailable"))
            return false
        }
        return await awaitFinalize(scheduleFinalize(id: id, expectedURL: nil, capture: nil))
    }

    /// A narrow transition lane for retrying one already registered failed capture.
    func prepareForRecovery(id: UUID) async -> Bool {
        guard isActive, admissionsOpen,
              pendingCaptures.contains(where: { $0.id == id }),
              !isStartingRecording, finalizeTask == nil,
              transport.state != .recording, transport.state != .requestingPermission else {
            present(WorkflowIssue("待恢复录音当前不能安全重试；请先提交编辑并停止其他音频操作。", code: "media.audio.captureRetryUnavailable"))
            return false
        }
        admissionsOpen = false
        transport.stopPlayback()
        await writeTail?.value
        guard !hasUnsubmittedInput else {
            admissionsOpen = true
            present(navigationBlockIssue)
            return false
        }
        return true
    }

    /// Allows close while retaining the registered reservation and raw bytes for later recovery.
    @discardableResult
    public func keepPendingCaptureForRecovery(id: UUID) -> Bool {
        guard admissionsOpen, pendingCaptures.contains(where: { $0.id == id }),
              finalizingCaptureID == nil, transport.state != .recording,
              transport.state != .requestingPermission else { return false }
        captureGeneration &+= 1
        activeCaptureID = nil
        activeCaptureURL = nil
        activeCaptureFile = nil
        captureFailureBlocksNavigation = false
        errorMessage = nil
        return true
    }

    /// Called before generic inference draining so a recording never makes close wait on itself.
    func prepareForNavigation(discardInputs: Bool = false) async -> Bool {
        guard isActive else { return true }
        if let issue = navigationBlockIssue(discardInputs: discardInputs) {
            present(issue)
            return false
        }
        admissionsOpen = false
        navigationPreparing = true
        defer { navigationPreparing = false }
        transport.stopPlayback()
        // Wait only for reservation persistence, never for a suspended system permission dialog.
        while isStartingRecording && !permissionRequestDetached
                && transport.state != .requestingPermission {
            await Task.yield()
        }
        if transport.state == .requestingPermission || transport.state == .recording {
            guard await finishRecording() else { admissionsOpen = true; return false }
        }
        if let task = finalizeTask, !(await awaitFinalize(task)) { admissionsOpen = true; return false }
        await writeTail?.value
        if let issue = navigationBlockIssue(discardInputs: discardInputs) {
            present(issue)
            admissionsOpen = true
            return false
        }
        admissionsOpen = false
        return true
    }

    /// Drains already admitted draft writes without changing playback or admission state.
    func flushPendingWrites() async -> Bool {
        await writeTail?.value
        if hasUnsubmittedInput {
            present(navigationBlockIssue)
            return false
        }
        return true
    }

    func deactivateAfterClose() {
        isActive = false
        admissionsOpen = false
        captureGeneration &+= 1
        transport.shutdown()
        transport.recordingDidFinish = nil
    }

    private enum DraftMutation {
        case note(String)
        case addClip(AudioClip)
        case selection(UUID?)
    }

    private func enqueue(_ mutation: DraftMutation, contextID: UUID, documentID: UUID,
                         editorGeneration acknowledgedGeneration: UInt64?) async -> Bool {
        let preceding = writeTail
        let task = Task { @MainActor [weak self] () -> Bool in
            if let preceding { await preceding.value }
            guard let self else { return false }
            return await self.perform(mutation, contextID: contextID, documentID: documentID,
                                      acknowledgedGeneration: acknowledgedGeneration)
        }
        writeTail = Task { _ = await task.value }
        return await task.value
    }

    private func perform(_ mutation: DraftMutation, contextID: UUID, documentID: UUID,
                         acknowledgedGeneration: UInt64?) async -> Bool {
        guard matches(contextID: contextID, documentID: documentID), var next = document else {
            rejectStaleEditor(); return false
        }
        let expectedRevision = next.revision
        switch mutation {
        case .note(let note):
            next.note = note
        case .addClip(let clip):
            next.clips.append(clip)
        case .selection(let id):
            next.selectedClipID = id
        }
        let changed: Bool
        switch mutation {
        case .note(let note):
            changed = !sameUTF8(note, document?.note ?? "")
        case .addClip:
            changed = true
        case .selection(let id):
            changed = id != document?.selectedClipID
        }
        if !changed { return true }
        guard expectedRevision < UInt64.max else {
            report(ProjectStoreError.invalidProject("原声稿修订编号已耗尽。", presentationCode: "project.failure.audioDraftRevisionExhausted"), context: "原声稿未保存", code: "media.audio.draftNotSaved")
            return false
        }
        next.revision = expectedRevision + 1
        isSaving = true
        defer { isSaving = false }
        do {
            let updated = try await store.saveAudioDraft(next, documentID: documentID,
                                                         expectedRevision: expectedRevision)
            guard matches(contextID: contextID, documentID: documentID),
                  let saved = updated.documents.first(where: { $0.id == documentID })?.audioDraft,
                  saved == next else { return false }
            document = saved
            publish(updated)
            if case .addClip = mutation, acknowledgedGeneration == editorRevision {
                clipNameInput = ""
                clipNoteInput = ""
                clipRangeInput = nil
                editorRevision &+= 1
            }
            errorMessage = nil
            return true
        } catch {
            report(error, context: "原声稿尚未保存；输入仍保留在当前窗口", code: "media.audio.draftSaveFailed")
            return false
        }
    }

    private func prepareSelectedPlayback(contextID: UUID, documentID: UUID) async -> Bool {
        guard matches(contextID: contextID, documentID: documentID), let document else { return false }
        if inspection?.document.id != documentID || inspection?.document.revision != document.revision {
            guard await refreshInspection(contextID: contextID, documentID: documentID) else { return false }
        }
        guard let inspection else { return false }
        return preparePlayback(inspection, range: selectedRange(in: document))
    }

    private func recordingFinished(url: URL, error: String?) {
        guard isActive, let id = activeCaptureID, let expected = activeCaptureURL,
              url.standardizedFileURL == expected.standardizedFileURL else { return }
        if let error {
            let cause = WorkflowIssue(error, code: transport.errorCode, arguments: transport.errorArguments)
            present(WorkflowIssue("录音设备已关闭，预约和原始文件已保留：\(error)",
                code: "media.audio.captureClosedRetained", arguments: WorkflowIssue.causeArguments(for: cause)))
            captureFailureBlocksNavigation = true
            return
        }
        _ = scheduleFinalize(id: id, expectedURL: expected, capture: activeCaptureFile)
    }

    @discardableResult
    private func scheduleFinalize(id: UUID, expectedURL: URL?,
                                  capture: AudioCaptureFile?) -> Task<Bool, Never> {
        if finalizingCaptureID == id, let finalizeTask { return finalizeTask }
        let token = UUID()
        finalizingCaptureID = id
        finalizeToken = token
        isFinalizing = true
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                if self.finalizeToken == token {
                    self.finalizeTask = nil
                    self.finalizeToken = nil
                    self.finalizingCaptureID = nil
                    self.isFinalizing = false
                }
            }
            if let expectedURL, self.activeCaptureURL?.standardizedFileURL != expectedURL.standardizedFileURL {
                return false
            }
            do {
                let updated: ProjectManifest
                if let capture {
                    updated = try await self.store.finalizeAudioCapture(id: id, capture: capture)
                } else {
                    updated = try await self.store.finalizeAudioCapture(id: id)
                }
                guard self.isActive, self.finalizeToken == token else { return false }
                self.publish(updated)
                self.pendingCaptures = updated.pendingAudioCaptures
                self.activeCaptureID = nil
                self.activeCaptureURL = nil
                self.activeCaptureFile = nil
                self.captureFailureBlocksNavigation = false
                self.synchronize(updated)
                if let documentID = self.document?.id {
                    _ = await self.refreshInspection(contextID: self.contextID, documentID: documentID)
                }
                self.errorMessage = nil
                return true
            } catch {
                guard self.isActive, self.finalizeToken == token else { return false }
                self.report(error, context: "录音最终化失败；预约和原始文件均已保留，可显式重试", code: "media.audio.captureFinalizationFailed")
                self.captureFailureBlocksNavigation = true
                return false
            }
        }
        finalizeTask = task
        return task
    }

    private func awaitFinalize(_ task: Task<Bool, Never>) async -> Bool {
        let token = finalizeToken
        let result = await task.value
        if finalizeToken == token {
            finalizeTask = nil
            finalizeToken = nil
            finalizingCaptureID = nil
        }
        return result
    }

    private func matches(contextID: UUID, documentID: UUID) -> Bool {
        isActive && self.contextID == contextID && document?.id == documentID
    }

    private func rejectStaleEditor() {
        present(WorkflowIssue("原声编辑器所属的项目或文档已改变；未对当前文档执行操作。", code: "media.audio.editorTargetChanged"))
    }

    private func present(_ issue: WorkflowIssue?) {
        errorMessage = issue?.reason; errorCode = issue?.code; errorArguments = issue?.arguments ?? [:]
    }

    private func report(_ error: Error, context: String, code: String) {
        present(WorkflowIssue("\(context)。\n\(error.localizedDescription)", code: code,
                              arguments: WorkflowIssue.causeArguments(for: error)))
        transport.present(error)
    }

    private func selectedRange(in document: AudioDraftDocument?) -> AudioFrameRange? {
        guard let document, let selected = document.selectedClipID else { return nil }
        return document.clips.first(where: { $0.id == selected })?.range
    }

    @discardableResult
    private func preparePlayback(_ inspection: ProjectAudioInspection,
                                 range: AudioFrameRange?) -> Bool {
        do {
            try transport.preparePlayback(url: inspection.url,
                                          format: inspection.metadata.format,
                                          range: range)
            return true
        } catch {
            report(error, context: "原声已检查，但无法准备播放", code: "media.audio.playbackPreparationFailed")
            return false
        }
    }

    private func sameUTF8(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }
}
