import AudioToolbox
import DInference
import Foundation
import Observation
import Synchronization
import Testing
@testable import DWorkbench

private actor AudioSessionEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) throws -> InferenceRun {
        InferenceRun(id: request.id, events: AsyncThrowingStream { $0.finish() },
                     cancel: {}, outcome: { .cancelled })
    }
}

private actor AudioSessionGate {
    private(set) var reached = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        reached = true
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class SessionPlaybackDevice: AudioPlaybackDevice {
    var currentFrame: Int64 = 0
    private(set) var stopCount = 0
    private(set) var pauseCount = 0
    func playSegment(startFrame: Int64, frameCount: Int64,
                     completion: @escaping @MainActor @Sendable (String?) -> Void) throws -> Bool {
        currentFrame = startFrame
        return true
    }
    func pause() -> Int64 { pauseCount += 1; return currentFrame }
    func stop() { stopCount += 1 }
}

@MainActor
private final class SessionRecordingDevice: AudioRecordingDevice {
    let url: URL
    let capture: AudioCaptureFile
    var currentSeconds = 0.01
    var stopError: String?
    var corruptOnStop = false
    private(set) var stopCount = 0
    private var completion: (@MainActor @Sendable (AudioRecordingResult) -> Void)?

    init(capture: AudioCaptureFile) { self.capture = capture; self.url = capture.url }
    func start(completion: @escaping @MainActor @Sendable (AudioRecordingResult) -> Void) throws -> Bool {
        self.completion = completion
        return true
    }
    func stop(error: DIssue?) -> AudioRecordingResult {
        stopCount += 1
        if corruptOnStop, let descriptor = try? capture.duplicateDescriptor() {
            defer { Darwin.close(descriptor) }
            _ = ftruncate(descriptor, 0)
            _ = Data("truncated".utf8).withUnsafeBytes {
                Darwin.pwrite(descriptor, $0.baseAddress, $0.count, 0)
            }
        }
        return .init(url: url, error: error?.reason ?? stopError)
    }
    func finishFromDevice(error: String? = nil) {
        stopCount += 1
        completion?(.init(url: url, error: error))
    }
}

@MainActor
private final class SessionAudioFactory: AudioTransportDeviceFactory {
    var recordingError: AudioMediaError?
    var permissionResult = true
    var suspendPermission = false
    var permissionContinuation: CheckedContinuation<Bool, Never>?
    var configureRecording: ((SessionRecordingDevice) -> Void)?
    private(set) var permissionRequests = 0
    private(set) var playbacks: [SessionPlaybackDevice] = []
    private(set) var recordings: [SessionRecordingDevice] = []

    func requestRecordPermission() async -> Bool {
        permissionRequests += 1
        if suspendPermission {
            return await withCheckedContinuation { permissionContinuation = $0 }
        }
        return permissionResult
    }
    func resolvePermission(_ value: Bool) {
        permissionContinuation?.resume(returning: value)
        permissionContinuation = nil
    }
    func makePlayback(url: URL, expected: DDocuments.AudioFormatInfo) throws -> any AudioPlaybackDevice {
        let device = SessionPlaybackDevice()
        playbacks.append(device)
        return device
    }
    func makeRecording(capture: AudioCaptureFile) throws -> any AudioRecordingDevice {
        if let recordingError { throw recordingError }
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        let file = try capture.initializeAudioFile(format: &format)
        var samples: [Float] = [0, 0.25, -0.25, 0.5]
        var packets = UInt32(samples.count)
        let status = samples.withUnsafeMutableBytes {
            AudioFileWritePackets(file, false, UInt32($0.count), nil, 0, &packets, $0.baseAddress!)
        }
        let closeStatus = AudioFileClose(file)
        guard status == noErr, packets == UInt32(samples.count), closeStatus == noErr,
              capture.synchronize() == nil else {
            throw AudioMediaError.io("无法写入合成录音 fixture")
        }
        let device = SessionRecordingDevice(capture: capture)
        configureRecording?(device)
        recordings.append(device)
        return device
    }
}

@Suite("Project audio session", .serialized)
@MainActor
struct ProjectAudioSessionTests {
    @Test func recordingFailureForwardingRetainsTypedParametersAndRawDiagnostic() async throws {
        let f = try fixture("RecordingErrorParameters"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)
        factory.recordingError = .unavailable("Raw recording status -54", presentationCode: "media.audio.invalidMedia.audioFileTypeReadFailed", arguments: ["status": "-54"])
        #expect(!(await subject.startAudioRecording(name: "Isolated recording")))
        let audio = try #require(subject.audio)
        #expect(subject.errorMessage == audio.errorMessage)
        #expect(subject.errorCode == audio.errorCode && subject.errorCode != nil)
        #expect(subject.errorArguments == audio.errorArguments)
        #expect(subject.errorArguments.values.contains("-54"))
        #expect(subject.errorMessage?.contains("Raw recording status -54") == true)
        for pending in audio.pendingCaptures { _ = subject.keepPendingAudioCaptureForRecovery(id: pending.id) }
        #expect(await subject.cancelAndCloseProject())
    }

    @Test(arguments: [false, true]) func failedWorkflowCaptureCanBePreservedWithoutChangingCreatorMode(failsAtStop: Bool) async throws {
        let f = try fixture("WorkflowCaptureRecovery"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        let graph = controller.graph, mode = subject.creatorMode
        if failsAtStop { factory.configureRecording = { $0.corruptOnStop = true } }
        else { factory.recordingError = .unavailable("Controlled absent recording device") }
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        if failsAtStop { await subject.finishWorkflowRecording() }
        let pending = try #require(subject.audio?.pendingCaptures.first)
        let rawURL = f.project.appendingPathComponent(pending.relativePath)
        let original = try Data(contentsOf: rawURL)
        #expect(subject.workflowRecordingNodeID == (failsAtStop ? node.id : nil))
        controller.errorMessage = nil
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        #expect(controller.errorMessage?.contains("待恢复") == true)
        #expect(!(await subject.retryPendingAudioCapture(id: pending.id)))
        #expect(subject.keepPendingAudioCaptureForRecovery(id: pending.id))
        #expect(subject.workflowRecordingNodeID == nil)
        #expect(subject.creatorMode == mode && controller.graph == graph)
        #expect(subject.audio?.pendingCaptures == [pending])
        #expect(try Data(contentsOf: rawURL) == original)
        factory.recordingError = nil
        factory.configureRecording = nil
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        #expect(subject.workflowRecordingNodeID == node.id)
        await subject.finishWorkflowRecording()
        let ref = try #require(controller.graph?.nodes.first { $0.id == node.id }?.assetReference)
        #expect(ref.assetID != pending.id)
        #expect(subject.manifest?.pendingAudioCaptures == [pending])
        #expect(try Data(contentsOf: rawURL) == original)
        #expect(subject.manifest?.assets.first { $0.id == ref.assetID }?.metadata.audio?.origin == .microphone)
        #expect(await subject.requestClose())
    }

    @Test func workflowPreviewPauseAndCloseCannotControlANewerOwner() async throws {
        let f = try fixture("PreviewOwner"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        await controller.importFile(try source(in: f), nodeID: node.id)
        let reference = try #require(controller.graph?.nodes.first { $0.id == node.id }?.assetReference)
        let first = UUID(), second = UUID()
        #expect(await subject.prepareWorkflowPreview(reference, controller: controller, requestID: first) != nil)
        subject.playWorkflowAudio(reference, requestID: first)
        #expect(await subject.prepareWorkflowPreview(reference, controller: controller, requestID: second) != nil)
        subject.playWorkflowAudio(reference, requestID: second)
        let current = try #require(factory.playbacks.last)
        subject.pauseWorkflowAudio(reference, requestID: first)
        subject.endWorkflowPreview(reference, requestID: first)
        #expect(current.pauseCount == 0 && current.stopCount == 0)
        subject.pauseWorkflowAudio(reference, requestID: second)
        #expect(current.pauseCount == 1)
        let third = UUID()
        #expect(await subject.prepareWorkflowPreview(reference, controller: controller, requestID: third) != nil)
        subject.playWorkflowAudio(reference, requestID: third)
        let ordinary = try #require(factory.playbacks.last)
        #expect(ordinary !== current)
        subject.pauseWorkflowAudio(reference, requestID: second)
        subject.endWorkflowPreview(reference, requestID: second)
        #expect(ordinary.pauseCount == 0 && ordinary.stopCount == 0)
        #expect(await subject.requestClose())
    }

    @Test(arguments: [false, true]) func endingDuringReservationNeverStartsOrAdoptsADevice(afterLocation: Bool) async throws {
        let f = try fixture("CaptureAdmission"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow), audio = try #require(subject.audio)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        let gate = AudioSessionGate()
        if afterLocation { audio.afterCaptureLocation = { await gate.wait() } }
        else { audio.afterCaptureReservation = { await gate.wait() } }
        let start = Task { await subject.startWorkflowRecording(nodeID: node.id, controller: controller) }
        try await waitUntil { await gate.reached }
        await subject.finishWorkflowRecording(); await gate.open(); await start.value
        #expect(factory.permissionRequests == 0 && factory.recordings.isEmpty)
        #expect(subject.workflowRecordingNodeID == nil)
        #expect(subject.manifest?.pendingAudioCaptures.count == 1)
        #expect(controller.graph?.nodes.first { $0.id == node.id }?.assetReference == nil)
        #expect(await subject.requestClose())
    }

    @Test func workflowCaptureBindsExactAssetAndCloseClearsHandle() async throws {
        let f = try fixture("WorkflowCapture"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        #expect(subject.workflowRecordingNodeID == node.id)
        await subject.finishWorkflowRecording()
        let ref = try #require(controller.graph?.nodes.first { $0.id == node.id }?.assetReference)
        #expect(subject.manifest?.assets.first { $0.id == ref.assetID }?.metadata.audio?.origin == .microphone)
        #expect(subject.workflowRecordingNodeID == nil)
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        #expect(subject.workflowRecordingNodeID == node.id)
        #expect(await subject.requestClose())
        #expect(subject.workflowRecordingNodeID == nil)
        await subject.openProject(at: f.project); await subject.openWorkflow()
        let reopened = try #require(subject.workflow)
        await subject.startWorkflowRecording(nodeID: node.id, controller: reopened)
        #expect(subject.workflowRecordingNodeID == node.id)
        await subject.finishWorkflowRecording()
        #expect(subject.workflowRecordingNodeID == nil)
        #expect(factory.recordings.count == 3)
        #expect(await subject.requestClose())
    }

    @Test func relocationPreservesWorkflowOwnerUntilExplicitClose() async throws {
        let f = try fixture("WorkflowRelocation"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow), oldAudio = try #require(subject.audio)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        let device = try #require(factory.recordings.last)
        device.finishFromDevice()
        try await waitUntil { !oldAudio.isBusy }
        let graph = controller.graph, manifest = try #require(subject.manifest)
        let moved = f.root.appendingPathComponent("Moved workflow.dproject")
        try FileManager.default.moveItem(at: f.project, to: moved)
        await subject.openProject(at: moved)
        #expect(subject.workflow === controller && subject.audio === oldAudio)
        #expect(subject.workflowRecordingNodeID == node.id)
        #expect(controller.graph == graph && subject.manifest == manifest)
        #expect(subject.errorMessage?.contains("移回原位置") == true)
        // Follow the documented recovery in this private fixture; no asset is discarded.
        try FileManager.default.moveItem(at: moved, to: f.project)
        await subject.finishWorkflowRecording()
        #expect(subject.workflowRecordingNodeID == nil)
        #expect(controller.graph?.nodes.first { $0.id == node.id }?.assetReference != nil)
        await controller.save()
        #expect(await subject.requestClose())
        try FileManager.default.moveItem(at: f.project, to: moved)
        await subject.openProject(at: moved); await subject.openWorkflow()
        #expect(subject.workflow !== controller && subject.audio !== oldAudio)
        #expect(subject.manifest?.assets == manifest.assets)
        #expect(subject.workflow?.graph?.nodes.first { $0.id == node.id }?.assetReference != nil)
        #expect(await subject.requestClose())
    }

    @Test func workflowCaptureRefusesOtherRecorderAndCancelsOwnPermissionWait() async throws {
        let f = try fixture("WorkflowCaptureCancel"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.openWorkflow()
        let controller = try #require(subject.workflow)
        controller.addExample("file")
        let node = try #require(controller.graph?.nodes.first { $0.operationID == "d.asset.reference" })
        #expect(await subject.startAudioRecording(name: "unrelated"))
        let other = try #require(factory.recordings.first)
        await subject.startWorkflowRecording(nodeID: node.id, controller: controller)
        await subject.finishWorkflowRecording()
        #expect(other.stopCount == 0 && subject.workflowRecordingNodeID == nil)
        #expect(await subject.finishAudioRecording())
        factory.suspendPermission = true
        let start = Task { await subject.startWorkflowRecording(nodeID: node.id, controller: controller) }
        try await waitUntil { factory.permissionContinuation != nil }
        await subject.finishWorkflowRecording()
        factory.resolvePermission(true); await start.value
        #expect(subject.workflowRecordingNodeID == nil)
        #expect(factory.recordings.count == 1)
        #expect(controller.graph?.nodes.first { $0.id == node.id }?.assetReference == nil)
        #expect(await subject.requestClose())
    }

    @Test func closingChatCapturePublishesOriginalAndReleasesChatOwnerWithoutRecognition() async throws {
        let f = try fixture("ChatCaptureClose"); defer { cleanup(f) }
        let factory = SessionAudioFactory(), subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.enableProjectQuick()
        let chat = try #require(subject.chat)
        let id = try chat.newSession()
        await subject.startChatRecording(sessionID: id, controller: chat, locale: "en_US")
        #expect(subject.chatRecordingSessionID == id)
        #expect(subject.isBusy)
        let recorder = try #require(factory.recordings.last)
        #expect(await subject.cancelAndCloseProject())
        #expect(subject.chatRecordingSessionID == nil)
        #expect(recorder.stopCount == 1)
        #expect(!chat.isTranscribing && chat.speechDrafts.isEmpty)
        let reopened = try await ProjectStore.open(at: f.project)
        let manifest = try await reopened.snapshot()
        #expect(manifest.assets.contains { $0.metadata.audio?.origin == .microphone })
        #expect(try await reopened.chatState().sessions.first?.pendingSpeechDraft == nil)
        try await reopened.close()
    }

    private struct Fixture {
        let root: URL
        let project: URL
        let settings: UserDefaults
        let settingsName: String
    }

    @Test func closingChatWhilePermissionWaitsRejectsLateRecordingStart() async throws {
        let f = try fixture("ChatCapturePermission"); defer { cleanup(f) }
        let factory = SessionAudioFactory(); factory.suspendPermission = true
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project); await subject.enableProjectQuick()
        let chat = try #require(subject.chat), id = try chat.newSession()
        let starting = Task { await subject.startChatRecording(sessionID: id, controller: chat, locale: "en_US") }
        try await waitUntil { factory.permissionContinuation != nil }
        #expect(await subject.cancelAndCloseProject())
        #expect(subject.chatRecordingSessionID == nil)
        factory.resolvePermission(true); await starting.value
        #expect(factory.recordings.isEmpty && !chat.isTranscribing)
        let reopened = try await ProjectStore.open(at: f.project)
        #expect(await reopened.snapshot().pendingAudioCaptures.count == 1)
        try await reopened.close()
    }

    private func fixture(_ name: String) throws -> Fixture {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("audio-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settingsName = "D.ProjectAudioSessionTests.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: settingsName))
        return Fixture(root: root.resolvingSymlinksInPath(),
                       project: root.resolvingSymlinksInPath().appendingPathComponent("\(name).dproject"),
                       settings: settings, settingsName: settingsName)
    }

    private func cleanup(_ fixture: Fixture) {
        fixture.settings.removePersistentDomain(forName: fixture.settingsName)
        try? FileManager.default.removeItem(at: fixture.root)
    }

    private func session(_ fixture: Fixture, factory: SessionAudioFactory,
                         recording: Bool = false) -> ProjectSession {
        let engine = AudioSessionEngine()
        let transport = AudioTransport(recordingEnabled: recording, deviceFactory: factory)
        return ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "test.audio.session", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in },
            textBackendID: "test.text")
        }, settings: fixture.settings, audioEnabled: true,
        audioRecordingEnabled: recording, audioTransport: transport,
        audioCreationTransport: AudioTransport(recordingEnabled: false, deviceFactory: factory))
    }

    private func source(in fixture: Fixture, name: String = "source.wav") throws -> URL {
        let url = fixture.root.appendingPathComponent(name)
        try AudioTestMedia.writePCM(to: url, samples: [[0, 0.25, -0.5, 0.75]],
                                    sampleRate: 8_000, bitDepth: 32, floatingPoint: true)
        return url
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            if ContinuousClock.now >= deadline { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func importEditCloseReopenAndExportsPreserveBytesAndPreparePlayback() async throws {
        let f = try fixture("Lifecycle")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory)
        let input = try source(in: f)
        let inputBytes = try Data(contentsOf: input)

        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: input, name: "原声 🎙️"))
        let audio = try #require(subject.audio)
        let context = audio.contextID
        let documentID = try #require(audio.documentID)
        #expect(audio.transport.state == .recorded)
        #expect(!factory.playbacks.isEmpty)

        let note = "Cafe\u{301} 🎧"
        #expect(subject.setAudioNoteInput(note, contextID: context, documentID: documentID))
        #expect(await audio.saveNote(contextID: context, documentID: documentID))
        #expect(subject.setAudioClipInput(name: "片段", range: .init(startFrame: 1, endFrame: 3),
                                          note: "保留", contextID: context, documentID: documentID))
        #expect(await audio.addClip(contextID: context, documentID: documentID))
        let clip = try #require(audio.document?.clips.first)
        #expect(await subject.selectAudioClip(id: clip.id, contextID: context, documentID: documentID))

        let original = f.root.appendingPathComponent("original-export.wav")
        let clipped = f.root.appendingPathComponent("clip-export.wav")
        #expect(await subject.exportOriginalAudio(to: original, contextID: context, documentID: documentID))
        #expect(await subject.exportAudioClip(id: clip.id, to: clipped,
                                              contextID: context, documentID: documentID))
        #expect(try Data(contentsOf: original) == inputBytes)
        #expect(try AudioMediaInspector.inspect(at: clipped).format.frameCount == 2)

        #expect(await subject.requestClose())
        await subject.openProject(at: f.project)
        let reopened = try #require(subject.audio)
        let reopenedID = try #require(reopened.documentID)
        #expect(reopened.contextID != context)
        try #require(!subject.isChangingProject && !subject.closePending)
        try #require(subject.audio === reopened)
        #expect(await reopened.refreshInspection(contextID: reopened.contextID, documentID: reopenedID))
        #expect(reopened.inspection?.document == reopened.document)
        #expect(reopened.transport.state == .recorded)
        #expect(reopened.document?.note.utf8.elementsEqual(note.utf8) == true)
        #expect(reopened.document?.clips == [clip])
        #expect(!audio.setNoteInput("stale", contextID: context, documentID: documentID))
    }

    @Test
    func canonicallyEqualTextRemainsByteDirtyAndRapidSavesUseConsecutiveRevisions() async throws {
        let f = try fixture("UTF8")
        defer { cleanup(f) }
        let subject = session(f, factory: SessionAudioFactory())
        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: try source(in: f), name: "bytes"))
        let audio = try #require(subject.audio)
        let context = audio.contextID
        let documentID = try #require(audio.documentID)
        let composed = "é 🎼"
        let decomposed = "e\u{301} 🎼"
        #expect(composed == decomposed)
        #expect(!composed.utf8.elementsEqual(decomposed.utf8))

        #expect(subject.setAudioNoteInput(composed, contextID: context, documentID: documentID))
        #expect(await audio.saveNote(contextID: context, documentID: documentID))
        let observed = Mutex(false)
        withObservationTracking {
            _ = audio.hasUnsubmittedInput
        } onChange: {
            observed.withLock { $0 = true }
        }
        #expect(subject.setAudioNoteInput(decomposed, contextID: context, documentID: documentID))
        #expect(observed.withLock { $0 })
        #expect(audio.isDirty)
        let first = Task { await audio.saveNote(contextID: context, documentID: documentID) }
        await Task.yield()
        let newest = decomposed + "!"
        #expect(subject.setAudioNoteInput(newest, contextID: context, documentID: documentID))
        let second = Task { await audio.saveNote(contextID: context, documentID: documentID) }
        #expect(await first.value)
        #expect(await second.value)
        #expect(audio.document?.revision == 3)
        #expect(audio.document?.note.utf8.elementsEqual(newest.utf8) == true)
        #expect(!audio.isDirty)
    }

    @Test
    func invalidRangeAndDirtyInputBlockNavigationUntilExplicitDiscard() async throws {
        let f = try fixture("Dirty")
        defer { cleanup(f) }
        let subject = session(f, factory: SessionAudioFactory())
        await subject.createProject(at: f.project)
        let imageID = try #require(subject.activeDocumentID)
        #expect(await subject.importAudio(at: try source(in: f), name: "dirty"))
        let audio = try #require(subject.audio)
        let context = audio.contextID
        let documentID = try #require(audio.documentID)
        let originalDraft = try #require(audio.document)

        #expect(subject.setAudioClipInput(name: "bad", range: .init(startFrame: 0, endFrame: 99),
                                          contextID: context, documentID: documentID))
        #expect(!(await audio.addClip(contextID: context, documentID: documentID)))
        #expect(audio.document == originalDraft)
        #expect(audio.clipNameInput == "bad")
        await subject.selectDocument(id: imageID)
        #expect(subject.activeDocumentID == documentID)
        #expect(audio.navigationBlockIssue?.code == "audio.navigation.unsubmitted")
        #expect(subject.errorCode == "audio.navigation.unsubmitted")
        do {
            try await subject.saveDocumentEdits(documentID: documentID, navigationEpoch: subject.navigationEpoch)
            Issue.record("Unsubmitted audio input must retain its save gate")
        } catch let issue as DIssue {
            #expect(issue.code == "audio.navigation.unsubmitted")
        }
        #expect(!(await subject.requestClose()))

        #expect(subject.discardAudioEditorInput(contextID: context, documentID: documentID))
        for index in 0..<AudioLimits.maximumClips {
            #expect(subject.setAudioClipInput(name: "clip \(index)",
                range: .init(startFrame: 0, endFrame: 1),
                contextID: context, documentID: documentID))
            #expect(await audio.addClip(contextID: context, documentID: documentID))
        }
        #expect(subject.setAudioClipInput(name: "overflow", range: .init(startFrame: 0, endFrame: 1),
                                          contextID: context, documentID: documentID))
        #expect(!(await audio.addClip(contextID: context, documentID: documentID)))
        #expect(audio.document?.clips.count == AudioLimits.maximumClips)
        #expect(audio.clipNameInput == "overflow")
        #expect(subject.discardAudioEditorInput(contextID: context, documentID: documentID))
        await subject.selectDocument(id: imageID)
        #expect(subject.activeDocumentID == imageID)
        await subject.createTextDocument(name: "text")
        #expect(subject.activeDocument?.kind == .text)
        await subject.showAllArtworks()
        #expect(subject.visibleAssets.allSatisfy { $0.mediaType == "image/png" })
        #expect(!subject.visibleAssets.contains { $0.metadata.audio != nil })
    }

    @Test
    func externalSaveFailureKeepsPersistedDraftOriginalAndExactInputForRetry() async throws {
        let f = try fixture("Failure")
        defer { cleanup(f) }
        let subject = session(f, factory: SessionAudioFactory())
        let input = try source(in: f)
        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: input, name: "failure"))
        let audio = try #require(subject.audio)
        let context = audio.contextID
        let documentID = try #require(audio.documentID)
        let owned = try #require(audio.inspection?.url)
        let ownedBytes = try Data(contentsOf: owned)
        let manifestURL = f.project.appendingPathComponent(ProjectStore.manifestFilename)
        let originalManifestBytes = try Data(contentsOf: manifestURL)
        var external = try JSONDecoder().decode(ProjectManifest.self, from: originalManifestBytes)
        external.name += " external"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(external).write(to: manifestURL)

        let value = "unsaved e\u{301} 🔒"
        #expect(subject.setAudioNoteInput(value, contextID: context, documentID: documentID))
        #expect(!(await audio.saveNote(contextID: context, documentID: documentID)))
        #expect(audio.document?.revision == 0)
        #expect(audio.noteInput.utf8.elementsEqual(value.utf8))
        #expect(audio.isDirty)
        #expect(try Data(contentsOf: owned) == ownedBytes)

        try originalManifestBytes.write(to: manifestURL)
        #expect(await audio.saveNote(contextID: context, documentID: documentID))
        #expect(audio.document?.note.utf8.elementsEqual(value.utf8) == true)
    }

    @Test
    func disabledRecordingNeverReservesOrRequestsPermission() async throws {
        let f = try fixture("Disabled")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory, recording: false)
        await subject.createProject(at: f.project)
        #expect(!(await subject.startAudioRecording(name: "disabled")))
        #expect(factory.permissionRequests == 0)
        #expect(subject.manifest?.pendingAudioCaptures.isEmpty == true)
        #expect(factory.recordings.isEmpty)
    }

    @Test
    func cancelledPermissionDoesNotBlockCloseAndLateGrantCannotStartOrReuseContext() async throws {
        let f = try fixture("Permission")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        factory.suspendPermission = true
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)
        let oldContext = try #require(subject.audio?.contextID)
        let starting = Task { await subject.startAudioRecording(name: "pending") }
        try await waitUntil { factory.permissionContinuation != nil }
        #expect(subject.manifest?.pendingAudioCaptures.count == 1)
        #expect(await subject.finishAudioRecording())
        #expect(await subject.requestClose())
        factory.resolvePermission(true)
        #expect(!(await starting.value))
        #expect(factory.recordings.isEmpty)

        await subject.openProject(at: f.project)
        #expect(subject.audio?.contextID != oldContext)
        #expect(subject.manifest?.pendingAudioCaptures.count == 1)
        #expect(subject.audio?.transport.state != .recording)
    }

    @Test
    func cancellingSecondPermissionAfterSuccessfulRecordingKeepsOldRecordedURLButNotNewOwnership() async throws {
        let f = try fixture("SecondPermission")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)

        #expect(await subject.startAudioRecording(name: "first"))
        #expect(await subject.finishAudioRecording())
        let controller = try #require(subject.audio)
        let oldContext = controller.contextID
        let oldRecordedURL = try #require(controller.transport.recordedURL)
        #expect(controller.transport.state == .recorded)
        #expect(factory.recordings.count == 1)

        factory.suspendPermission = true
        let second = Task { await subject.startAudioRecording(name: "second pending") }
        try await waitUntil { factory.permissionContinuation != nil }
        let secondReservation = try #require(subject.manifest?.pendingAudioCaptures.first)
        #expect(secondReservation.id != subject.manifest?.assets.first?.id)
        #expect(await subject.finishAudioRecording())
        #expect(controller.transport.state == .recorded)
        #expect(controller.transport.recordedURL == oldRecordedURL)
        #expect(await subject.requestClose())

        factory.resolvePermission(true)
        #expect(!(await second.value))
        #expect(factory.recordings.count == 1)
        await subject.openProject(at: f.project)
        #expect(subject.audio?.contextID != oldContext)
        #expect(subject.manifest?.pendingAudioCaptures.contains(secondReservation) == true)
        #expect(subject.manifest?.assets.contains { $0.id == secondReservation.id } == false)
    }

    @Test
    func recordingStopsBeforeNavigationAndPreparedPlaybackIsReleasedBeforeRecording() async throws {
        let f = try fixture("Navigation")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)

        #expect(await subject.startAudioRecording(name: "from image"))
        let firstDevice = try #require(factory.recordings.first)
        #expect(!subject.keepPendingAudioCaptureForRecovery(id:
            try #require(subject.manifest?.pendingAudioCaptures.first?.id)))
        await subject.createDocument(name: "after recording")
        #expect(firstDevice.stopCount == 1)
        #expect(subject.audio?.transport.state != .recording)
        #expect(subject.activeDocument?.kind == .image)

        #expect(await subject.importAudio(at: try source(in: f, name: "prepared.wav"), name: "prepared"))
        let playback = try #require(factory.playbacks.last)
        #expect(subject.audio?.transport.state == .recorded)
        #expect(await subject.startAudioRecording(name: "after playback"))
        #expect(playback.stopCount == 1)
        #expect(await subject.finishAudioRecording())

        await subject.createTextDocument(name: "text source")
        #expect(await subject.startAudioRecording(name: "from text"))
        let textDevice = try #require(factory.recordings.last)
        await subject.selectDocument(id: try #require(subject.documents.first?.id))
        #expect(textDevice.stopCount == 1)
        #expect(subject.audio?.transport.state != .recording)
    }

    @Test
    func autostopSettlesOnceAndFinalizeFailureRetainsRegisteredRawForExplicitRetry() async throws {
        let f = try fixture("Finalize")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)

        #expect(await subject.startAudioRecording(name: "autostop"))
        let automatic = try #require(factory.recordings.last)
        automatic.finishFromDevice()
        try await waitUntil { subject.audio?.isBusy == false }
        #expect(automatic.stopCount == 1)
        #expect(subject.manifest?.pendingAudioCaptures.isEmpty == true)
        #expect(subject.manifest?.documents.filter { $0.kind == .audio }.count == 1)

        factory.configureRecording = { $0.corruptOnStop = true }
        #expect(await subject.startAudioRecording(name: "recoverable"))
        let reservation = try #require(subject.manifest?.pendingAudioCaptures.first)
        #expect(!(await subject.finishAudioRecording()))
        let raw = f.project.appendingPathComponent(reservation.relativePath)
        #expect(try Data(contentsOf: raw) == Data("truncated".utf8))
        #expect(subject.manifest?.pendingAudioCaptures.contains(reservation) == true)
        #expect(!(await subject.requestClose()))

        let controller = try #require(subject.audio)
        let currentDocument = try #require(controller.documentID)
        #expect(subject.setAudioNoteInput("blocks recovery", contextID: controller.contextID,
                                          documentID: currentDocument))
        #expect(!(await subject.retryPendingAudioCapture(id: reservation.id)))
        #expect(subject.manifest?.pendingAudioCaptures.contains(reservation) == true)
        #expect(!(await subject.retryPendingAudioCapture(id: UUID())))
        #expect(subject.discardAudioEditorInput(contextID: controller.contextID,
                                                documentID: currentDocument))

        try AudioTestMedia.writePCM(to: raw, samples: [[0, 0.1, 0.2, 0.3]],
                                    sampleRate: 8_000, bitDepth: 32, floatingPoint: true)
        factory.configureRecording = nil
        #expect(await subject.retryPendingAudioCapture(id: reservation.id))
        #expect(subject.manifest?.pendingAudioCaptures.contains(reservation) == false)
        #expect(subject.manifest?.assets.contains { $0.id == reservation.id } == true)
        let recoveredDocument = try #require(controller.documentID)
        #expect(recoveredDocument != currentDocument)
        #expect(controller.canEdit)
        #expect(subject.setAudioNoteInput("editable after recovery", contextID: controller.contextID,
                                          documentID: recoveredDocument))
        #expect(await controller.saveNote(contextID: controller.contextID, documentID: recoveredDocument))
        #expect(controller.document?.note == "editable after recovery")
        #expect(await subject.requestClose())
        await subject.openProject(at: f.project)
        #expect(subject.audio?.documentID == recoveredDocument)
        #expect(subject.audio?.document?.note == "editable after recovery")
    }

    @Test
    func relocationCreatesFreshStoreContextAndRejectsOldController() async throws {
        let f = try fixture("Relocate")
        defer { cleanup(f) }
        let subject = session(f, factory: SessionAudioFactory())
        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: try source(in: f), name: "move"))
        let old = try #require(subject.audio)
        let oldContext = old.contextID
        let oldDocument = try #require(old.documentID)
        let moved = f.root.appendingPathComponent("Moved.dproject")
        try FileManager.default.moveItem(at: f.project, to: moved)

        await subject.openProject(at: moved)
        let fresh = try #require(subject.audio)
        #expect(fresh.contextID != oldContext)
        #expect(!old.setNoteInput("old", contextID: oldContext, documentID: oldDocument))
        let freshDocument = try #require(fresh.documentID)
        #expect(subject.setAudioNoteInput("new", contextID: fresh.contextID, documentID: freshDocument))
        #expect(await fresh.saveNote(contextID: fresh.contextID, documentID: freshDocument))
        #expect(fresh.document?.note == "new")
        try #require(!subject.isChangingProject && !subject.closePending)
        try #require(subject.audio === fresh)
        #expect(await fresh.refreshInspection(contextID: fresh.contextID, documentID: freshDocument))
        #expect(fresh.inspection?.document == fresh.document)
    }

    @Test
    func closeClosesBothSessionAndControllerAdmissionBeforeSuspendedCleanup() async throws {
        let f = try fixture("CloseAdmission")
        defer { cleanup(f) }
        let gate = AudioSessionGate()
        let engine = AudioSessionEngine()
        let factory = SessionAudioFactory()
        let transport = AudioTransport(deviceFactory: factory)
        let subject = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "test.close.audio", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: { await gate.wait() }, validateModel: { _ in })
        }, settings: f.settings, audioEnabled: true, audioTransport: transport)
        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: try source(in: f), name: "close"))
        let controller = try #require(subject.audio)
        let context = controller.contextID
        let documentID = try #require(controller.documentID)

        let closing = Task { await subject.requestClose() }
        try await waitUntil { await gate.reached }
        #expect(!subject.setAudioNoteInput("late", contextID: context, documentID: documentID))
        #expect(!controller.setNoteInput("direct late", contextID: context, documentID: documentID))
        #expect(!(await controller.saveNote(contextID: context, documentID: documentID)))
        #expect(!(await controller.addClip(contextID: context, documentID: documentID)))
        #expect(!(await controller.refreshInspection(contextID: context, documentID: documentID)))
        #expect(controller.noteInput.isEmpty)
        await gate.open()
        #expect(await closing.value)
    }

    @Test
    func explicitRangeExportRejectsInvalidRangeWithoutChangingSavedSelection() async throws {
        let f = try fixture("Range")
        defer { cleanup(f) }
        let subject = session(f, factory: SessionAudioFactory())
        await subject.createProject(at: f.project)
        #expect(await subject.importAudio(at: try source(in: f), name: "range"))
        let audio = try #require(subject.audio)
        let context = audio.contextID
        let documentID = try #require(audio.documentID)
        let selectedBefore = audio.document?.selectedClipID
        let invalidTarget = f.root.appendingPathComponent("invalid-range.wav")
        #expect(!(await subject.exportAudioRange(.init(startFrame: 3, endFrame: 30),
                                                  to: invalidTarget, contextID: context,
                                                  documentID: documentID)))
        #expect(!FileManager.default.fileExists(atPath: invalidTarget.path))
        #expect(audio.document?.selectedClipID == selectedBefore)

        let target = f.root.appendingPathComponent("explicit-range.wav")
        #expect(await subject.exportAudioRange(.init(startFrame: 0, endFrame: 2), to: target,
                                               contextID: context, documentID: documentID))
        #expect(try AudioMediaInspector.inspect(at: target).format.frameCount == 2)
        #expect(audio.document?.selectedClipID == selectedBefore)
    }
    @Test
    func recordingPublicationCannotAcceptThenDropEditsFromThePreviousDocument() async throws {
        let f = try fixture("CaptureEditorAdmission")
        defer { cleanup(f) }
        let factory = SessionAudioFactory()
        let subject = session(f, factory: factory, recording: true)
        await subject.createProject(at: f.project)
        let sourceURL = try source(in: f)
        let originalBytes = try Data(contentsOf: sourceURL)
        #expect(await subject.importAudio(at: sourceURL, name: "previous original"))
        let controller = try #require(subject.audio)
        let context = controller.contextID
        let previous = try #require(controller.documentID)
        #expect(await subject.startAudioRecording(name: "new capture"))
        #expect(!subject.setAudioNoteInput("must not be accepted then discarded", contextID: context, documentID: previous))
        #expect(!subject.setAudioClipInput(name: "must not disappear", range: .init(startFrame: 0, endFrame: 2), contextID: context, documentID: previous))
        #expect(controller.noteInput.isEmpty)
        #expect(controller.clipNameInput.isEmpty)
        let recorder = try #require(factory.recordings.last)
        recorder.finishFromDevice()
        try await waitUntil { controller.isBusy == false }
        #expect(controller.documentID != previous)
        #expect(subject.manifest?.documents.first(where: { $0.id == previous })?.audioDraft?.note.isEmpty == true)
        #expect(try Data(contentsOf: sourceURL) == originalBytes)
        #expect(subject.manifest?.pendingAudioCaptures.isEmpty == true)
        #expect(await subject.requestClose())
    }

}
