import Darwin
import DInference
import DCore
import Foundation
import Testing
@testable import DWorkbench

private actor TemporaryFixtureEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw DIssue("This lifecycle fixture must not run inference")
    }
}
@Suite("Temporary chat ownership", .serialized) @MainActor
struct ChatTemporaryTests {
    @Test func onlyPrivateMediaBytesEnterTheOtherProject() async throws {
        let (_, destination, parent, settings) = try await fixture()
        let scope = try await ChatTemporaryStorage.create(in: parent)
        let ordinary = ChatMediaPolicy(), policy = ChatMediaPolicy()
        ordinary.configure(settings: settings, temporary: false)
        ordinary.setEnabled(false)
        policy.configure(settings: settings, temporary: true)
        policy.setEnabled(true)
        #expect(!policy.enabled && !policy.hasPrivateWorkspace)
        policy.allowIsolatedGeneration(settings: settings, tasks: [.image])
        #expect(policy.permitsOutput(.image) && !policy.permitsOutput(.music))
        #expect(!policy.permitsOutput(.video) && !policy.permitsOutput(.speech))
        #expect(ordinary.permitsOutput(.video) && ordinary.permitsOutput(.music))
        #expect(policy.hasPrivateWorkspace && !policy.enabled)
        policy.setEnabled(true)
        #expect(policy.enabled && !ordinary.enabled)
        let data = try WorkflowMusicPrograms.render(sequence: .init(clock: .seconds, notes: [], duration: 0.5), sampleRate: 16000)
        let ref = try await scope.store.publishWorkflowAsset(data: data, mediaType: "audio/wav",
            name: "private-source", operationID: "d.audio.trim", stepID: UUID(),
            details: ["prompt": "secret"]).record.reference
        let (audio, format) = try await scope.store.temporaryMedia(ref)
        #expect(audio == data)
        await #expect(throws: (any Error).self) {
            _ = try await destination.temporaryMedia(ref)
        }
        await #expect(throws: (any Error).self) {
            _ = try await destination.acceptPrivateResult(audio, type: format, name: "copy", digest: String(repeating: "0", count: 64))
        }
        let invalid = Data("private invalid audio or video".utf8)
        for type in ["audio/wav", "video/mp4"] {
            await #expect(throws: (any Error).self) {
                _ = try await destination.acceptPrivateResult(invalid, type: type, name: "bad", digest: DChecksum.sha256(invalid))
            }
            let folder = destination.artifactDirectory.deletingLastPathComponent().appendingPathComponent("WorkflowAssets")
            if FileManager.default.fileExists(atPath: folder.path) {
                let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
                #expect(!files.contains { $0.hasSuffix("content.wav") || $0.hasSuffix("content.mp4") })
            }
        }
        #expect(await destination.snapshot().assets.isEmpty)
        let result = try await destination.acceptPrivateResult(audio, type: format, name: "copy", digest: ref.sha256)
        #expect(result.projectID != ref.projectID && result.assetID != ref.assetID)
        let saved = try await destination.readOnlyAsset(id: result.assetID, reference: result)
        #expect(saved.metadata.record?.parents == [])
        #expect(saved.metadata.record?.metadata["prompt"] == nil)
        #expect(saved.metadata.record?.request == nil)
        try await scope.store.close()
        #expect(try scope.discardClosedStore())
        #expect(try await destination.workflowData(result) == data)
        try await destination.close()
    }

    @Test(arguments: ["image.png", ".image.partial"])
    func privateImageReceiptRequiresExactUnchangedOutput(_ leaf: String) async throws {
        let (_, store, parent, _) = try await fixture()
        let cache = try await ChatTemporaryStorage.create(in: parent)
        let run = UUID()
        let directory = cache.store.artifactDirectory.appendingPathComponent(run.uuidString + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent(leaf)
        let bytes = Data("private-output".utf8)
        let root = try ProjectFiles.openDirectory(cache.store.artifactDirectory)
        defer { Darwin.close(root) }
        let owner = try ProjectFiles.openRelativeDirectory(directory.lastPathComponent, in: root)
        defer { Darwin.close(owner) }
        let writer = openat(owner, leaf, O_WRONLY | O_CLOEXEC | O_EXCL | O_CREAT | O_NOFOLLOW, 0o600)
        try #require(writer >= 0)
        let stream = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
        try stream.write(contentsOf: bytes)
        try DPrivateOutput.record(writer, in: owner, under: root, bytes: bytes)
        try stream.close()
        let artifact = ArtifactReference(url: file, mediaType: "image/png")
        await #expect(throws: ProjectStoreError.self) {
            _ = try await cache.store.readWorkflowBackendImage(artifact, runID: UUID())
        }
        if leaf == "image.png" {
            let read = try await cache.store.readWorkflowBackendImage(artifact, runID: run)
            #expect(read == bytes)
        } else {
            await #expect(throws: ProjectStoreError.self) {
                _ = try await cache.store.readWorkflowBackendImage(artifact, runID: run)
            }
        }
        try await cache.store.close()
        let detached = parent.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: file, to: detached)
        try bytes.write(to: file, options: .withoutOverwriting)
        #expect(try !cache.discardClosedStore())
        #expect(try Data(contentsOf: file) == bytes)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: detached, to: file)
        #expect(try cache.discardClosedStore())
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try await store.close()
    }

    @Test func interruptedDiscardResumesOnlyTheRecordedRemainder() async throws {
        let (_, store, parent, _) = try await fixture()
        let other = try await ChatTemporaryStorage.create(in: parent)
        for cut in 1...32 {
            var cache: ChatTemporaryStorage? = try await ChatTemporaryStorage.create(in: parent)
            let path = try #require(cache?.root)
            var state = ChatState()
            let session = ChatSession(title: "discard")
            state.sessions = [session]; state.selectedSessionID = session.id
            try await cache?.store.saveChatState(state, expectedRevision: 0)
            try await cache?.store.close()
            do {
                try cache?.interruptDiscard(after: cut)
                #expect(cut >= 6 && !FileManager.default.fileExists(atPath: path.path))
                break
            } catch is CancellationError {}
            cache = nil
            if cut == 1 {
                let foreign = path.appendingPathComponent("Session.dproject/other")
                try Data([42]).write(to: foreign, options: .withoutOverwriting)
                try await ChatTemporaryStorage.recoverAbandoned(in: parent)
                #expect(try Data(contentsOf: foreign) == Data([42]))
                try FileManager.default.removeItem(at: foreign)
            }
            try await ChatTemporaryStorage.recoverAbandoned(in: parent)
            #expect(!FileManager.default.fileExists(atPath: path.path))
        }
        #expect(try await other.store.chatState().sessions.isEmpty)
        try await other.store.close(); try other.discardClosedStore()
        try await store.close()
    }
    @Test func isolatedMemoryBackupAndOriginalProtection() async throws {
        let (owner, longStore, parent, settings) = try await fixture()
        settings.set("long-term default", forKey: "D.Chat.NewSessionSystemPrompt.v1")
        let original = try await longStore.publishWorkflowAsset(data: Data("private original".utf8), mediaType: "text/plain", name: "original", operationID: "fixture").record.reference
        let child = try await owner.startTemporaryChat(in: parent)
        let chat = try #require(child.chat), id = try #require(chat.selectedSession?.id)
        #expect(chat.isTemporary && !chat.ownsPersonalMemory && chat.defaultSystemPrompt.isEmpty)
        #expect(chat.personalMemories.isEmpty && chat.personalKnowledgeDocuments.isEmpty)
        #expect(throws: (any Error).self) { try chat.setMemoryScopes([.personal], sessionID: id) }
        await #expect(throws: (any Error).self) { try await chat.writeMemory(.manual(text: "do not persist", scope: .personal)) }
        await #expect(throws: (any Error).self) { try await chat.prepareForBackup() }
        await #expect(throws: (any Error).self) { _ = try await chat.store.backupPlan() }
        #expect(try await longStore.chatState().sessions.isEmpty)
        try chat.updateDraft("temporary secret", sessionID: id); try await chat.flush()
        let root = chat.store.rootURL.deletingLastPathComponent()
        func verifyIsolation(_ name: String) async throws {
            let backup = parent.deletingLastPathComponent().appendingPathComponent(name + ".dbackup")
            let plan = try await longStore.backupPlan()
            _ = try await ProjectBackup.create(plan, at: backup)
            let receipt = try await ProjectBackup.verify(at: backup)
            #expect(receipt.complete)
            let files = try #require(FileManager.default.enumerator(at: backup, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL])
            for file in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let privateTextFound = try Data(contentsOf: file).range(of: Data("temporary secret".utf8)) != nil
                #expect(!privateTextFound)
            }
        }
        try await verifyIsolation("during")
        let result = try await owner.endTemporaryChat()
        #expect(result == .cleared)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try await verifyIsolation("after")
        let directory = parent.deletingLastPathComponent()
        var archive = directory.appendingPathComponent("during.dbackup")
        for n in 1...2 {
            let copy = directory.appendingPathComponent("copy-\(n).dproject")
            _ = try await ProjectStore.restoreBackup(at: archive, to: copy)
            let restored = try await ProjectStore.open(at: copy)
            #expect(try await restored.chatState().sessions.isEmpty)
            #expect(try await restored.workflowText(original) == "private original")
            archive = directory.appendingPathComponent("copy-\(n).dbackup")
            _ = try await restored.createBackup(at: archive)
            try await restored.close()
            for root in [copy, archive] {
                let entries = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL])
                for file in entries where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    #expect(try !Data(contentsOf: file).contains(Data("temporary secret".utf8)))
                }
            }
        }
        #expect(try await longStore.workflowText(original) == "private original")
        #expect(settings.string(forKey: "D.Chat.NewSessionSystemPrompt.v1") == "long-term default")
        #expect(throws: (any Error).self) { try chat.updateDraft("late", sessionID: id) }
        #expect(owner.temporaryChatSession == nil)
        #expect(await owner.cancelAndCloseProject())
    }
    @Test func closeWaitsOwnedFileActivityAndRejectsLateAdmission() async throws {
        let (owner, destination, parent, _) = try await fixture()
        let child = try await owner.startTemporaryChat(in: parent), chat = try #require(child.chat)
        let output = try await chat.store.publishWorkflowAsset(data: Data("admitted save".utf8), mediaType: "text/plain", name: "save", operationID: "fixture").record.reference
        let activity = try chat.beginExternalActivity()
        let root = chat.store.rootURL
        let closing = Task { try await owner.endTemporaryChat() }
        while !chat.isDiscarding { await Task.yield() }
        #expect(FileManager.default.fileExists(atPath: root.path))
        #expect(throws: (any Error).self) { _ = try chat.beginExternalActivity() }
        let retained = try await chat.retainTemporaryText(output, in: destination, admittedActivity: activity)
        chat.endExternalActivity(activity)
        try await closing.value
        #expect(try await destination.workflowText(retained) == "admitted save")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(await owner.cancelAndCloseProject())
    }
    @Test func explicitRetainedTextDoesNotCopyPrivateParents() async throws {
        let (owner, destination, parent, _) = try await fixture()
        let child = try await owner.startTemporaryChat(in: parent), chat = try #require(child.chat)
        let prompt = try await chat.store.publishWorkflowAsset(data: Data("private prompt".utf8), mediaType: "text/plain", name: "private", operationID: "fixture").record.reference
        let output = try await chat.store.publishWorkflowAsset(data: Data("selected output 🐈".utf8), mediaType: "text/plain", name: "answer", parents: [prompt], operationID: "fixture").record.reference
        let raw = TextResponse(rawText: "<think>private</think>final", reasoningText: "private",
                               finalText: "final", finishReason: .stop)
        let wire = try await chat.store.publishWorkflowAsset(data: WorkflowTextResponseFile.encode(raw),
            mediaType: WorkflowTextResponseFile.mediaType, name: "raw", operationID: "fixture").record.reference
        await #expect(throws: DIssue.self) { _ = try await chat.retainTemporaryText(wire, in: destination) }
        await #expect(throws: DIssue.self) { _ = try await destination.copyWorkflowAsset(output, from: chat.store) }
        #expect(try await destination.workflowState().archive?.assets.isEmpty == true)
        let retained = try await chat.retainTemporaryText(output, in: destination)
        let archive = try #require(try await destination.workflowState().archive)
        #expect(archive.assets.count == 1 && archive.assets[0].parents.isEmpty)
        #expect(archive.assets[0].request == nil && archive.assets[0].metadata["selectedContentSHA256"] == output.sha256)
        try await owner.endTemporaryChat()
        #expect(try await destination.workflowText(retained) == "selected output 🐈")
        #expect(await owner.cancelAndCloseProject())
    }
    @Test func quitPreflightPreservesTemporarySessionWhenAnotherOwnerMayRefuse() async throws {
        let (owner, _, parent, _) = try await fixture()
        let child = try await owner.startTemporaryChat(in: parent), chat = try #require(child.chat)
        let id = try #require(chat.selectedSession?.id)
        try chat.updateDraft("must survive cancelled Quit", sessionID: id)
        #expect(await owner.prepareInternalForTermination())
        #expect(owner.temporaryChatSession === child && !chat.isDiscarding)
        #expect(FileManager.default.fileExists(atPath: chat.store.rootURL.path))
        try chat.updateDraft("still editable", sessionID: id)
        try await owner.endTemporaryChat()
        #expect(await owner.cancelAndCloseProject())
    }
    @Test func abandonedTemporaryChatMustNotConsumeAnActiveSessionOrUnknownSibling() async throws {
        let (_, store, parent, _) = try await fixture()
        let other = try await ChatTemporaryStorage.create(in: parent)
        let unknown = parent.appendingPathComponent("TemporaryChat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: false)
        try Data("untouched".utf8).write(to: unknown.appendingPathComponent("original"))
        var abandoned: ChatTemporaryStorage? = try await ChatTemporaryStorage.create(in: parent)
        let path = try #require(abandoned?.root)
        let session = ChatSession(title: "Recovery check")
        var state = ChatState()
        state.sessions = [session]
        state.selectedSessionID = session.id
        try await abandoned?.store.saveChatState(state, expectedRevision: 0)
        try await abandoned?.store.close()
        abandoned = nil
        let resumed = try await ChatTemporaryStorage.create(in: parent)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(try Data(contentsOf: unknown.appendingPathComponent("original")) == Data("untouched".utf8))
        #expect(try await other.store.chatState().sessions.isEmpty)
        for item in [other, resumed] {
            try await item.store.close()
            try item.discardClosedStore()
        }
        try await store.close()
    }
    @Test func sandboxMetadataDoesNotHideVerifiedCacheOrAuthorizeOtherFiles() async throws {
        let (_, store, parent, _) = try await fixture()
        func metadata(_ url: URL, _ key: String) throws -> Data? {
            let size = getxattr(url.path, key, nil, 0, 0, XATTR_NOFOLLOW)
            if size < 0, errno == ENOATTR { return nil }
            try #require(size >= 0)
            var bytes = Data(count: size)
            let read = bytes.withUnsafeMutableBytes {
                getxattr(url.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            try #require(read == size)
            return bytes
        }
        @discardableResult func mark(_ url: URL, _ key: String) throws -> Data {
            if let existing = try metadata(url, key) { return existing }
            let data = Data("0083;00000000;Test;".utf8)
            let result = data.withUnsafeBytes { setxattr(url.path, key, $0.baseAddress, $0.count, 0, XATTR_CREATE | XATTR_NOFOLLOW) }
            try #require(result == 0)
            return data
        }
        for item in ["verified", "unknownAttribute", "replaced"] {
            var cache: ChatTemporaryStorage? = try await ChatTemporaryStorage.create(in: parent)
            let root = try #require(cache?.root)
            let project = root.appendingPathComponent("Session.dproject")
            let manifest = project.appendingPathComponent("project.json")
            try await cache?.store.close()
            cache = nil
            if item == "replaced" {
                try Data(contentsOf: manifest).write(to: manifest, options: .atomic)
            }
            let tag = try mark(manifest, "com.apple.quarantine")
            for url in [project.appendingPathComponent("Tasks"), project.appendingPathComponent(".project.lock")] {
                try mark(url, "com.apple.quarantine")
            }
            if item == "unknownAttribute" { try mark(manifest, "org.example.unrelated") }
            try await ChatTemporaryStorage.recoverAbandoned(in: parent)
            #expect(FileManager.default.fileExists(atPath: root.path) == (item != "verified"))
            #expect(FileManager.default.fileExists(atPath: manifest.path) == (item != "verified"))
            if item != "verified" {
                #expect(try metadata(manifest, "com.apple.quarantine") == tag)
            }
        }
        try await store.close()
    }
    @Test func unknownMaterialInsideTemporaryCacheStopsCleanup() async throws {
        let (owner, _, parent, _) = try await fixture()
        let child = try await owner.startTemporaryChat(in: parent)
        let chat = try #require(child.chat)
        try chat.updateDraft(UUID().uuidString, sessionID: #require(chat.selectedSession?.id))
        try await chat.flush()
        let file = chat.store.rootURL.appendingPathComponent("Audio/unknown")
        try Data("unrelated".utf8).write(to: file, options: .withoutOverwriting)
        let closed = try await owner.endTemporaryChat()
        #expect(closed == .closedWithCache && owner.temporaryChatSession == nil)
        let privateRoot = chat.store.rootURL
        await #expect(throws: DIssue.self) {
            let leak = try await ProjectStore.open(at: privateRoot)
            try await leak.close()
        }
        let copy = parent.appendingPathComponent("copy.dproject")
        await #expect(throws: DIssue.self) {
            try await ProjectBackup.copyReadOnlyProject(at: privateRoot, to: copy)
        }
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: file) == Data("unrelated".utf8))
        let retained = try await ChatTemporaryStorage.recoverAbandoned(in: parent)
        #expect(!retained)
        try FileManager.default.removeItem(at: file)
        let cleared = try await ChatTemporaryStorage.recoverAbandoned(in: parent)
        #expect(cleared && !FileManager.default.fileExists(atPath: chat.store.rootURL.path))
        #expect(await owner.cancelAndCloseProject())
    }

    @Test func heldLeaseDoesNotConsumeCleanupRetry() async throws {
        let (_, store, parent, _) = try await fixture()
        let owned = try await ChatTemporaryStorage.create(in: parent)
        try await owned.store.close()
        let fd = open(owned.store.rootURL.appendingPathComponent(".project.lock").path, O_RDONLY | O_NOFOLLOW)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        try owned.discardClosedStore()
        #expect(FileManager.default.fileExists(atPath: owned.root.path))
        try #require(flock(fd, LOCK_UN) == 0)
        try owned.discardClosedStore()
        #expect(!FileManager.default.fileExists(atPath: owned.root.path))
        try await store.close()
    }

    @Test func cleanupUnlinksOwnedLinkAndPreservesExternalTarget() async throws {
        let (_, store, parent, _) = try await fixture()
        let owned = try await ChatTemporaryStorage.create(in: parent)
        let outside = parent.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: owned.root.appendingPathComponent("link"), withDestinationURL: outside)
        try await owned.store.close(); try owned.discardClosedStore()
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
        try owned.discardClosedStore()
        try await store.close()
    }
    @Test func failedPrivateFactoryDoesNotPublishChildAndCanRetry() async throws {
        actor Factory {
            var first = true
            func make() throws -> WorkbenchSession {
                if first {
                    first = false
                    throw ProjectStoreError.invalidTransition
                }
                var value = WorkbenchSession(engine: TemporaryFixtureEngine(), backendID: "fixture",
                    status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                    shutdown: {}, cleanup: {}, validateModel: { _ in })
                value.privateOutputTasks = [.image]
                return value
            }
        }
        let factory = Factory()
        let (owner, store, parent, _) = try await fixture(factory: { _ in try await factory.make() })
        await #expect(throws: ProjectStoreError.self) {
            _ = try await owner.startTemporaryChat(in: parent)
        }
        #expect(owner.temporaryChatSession == nil)
        let child = try await owner.startTemporaryChat(in: parent)
        #expect(child.chat?.mediaWorkspaceAvailable == true)
        #expect(child.chat?.isTemporary == true)
        let same = try await owner.startTemporaryChat(in: parent)
        #expect(child === same)
        let closed = try await owner.endTemporaryChat()
        #expect(closed == .cleared)
        try await store.close()
    }
    private func fixture(factory: (@Sendable (URL) async throws -> WorkbenchSession)? = nil) async throws -> (ProjectSession, ProjectStore, URL, UserDefaults) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("TempChat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("LongTerm.dproject"), name: "long term")
        let runtime = WorkbenchSession(engine: TemporaryFixtureEngine(), backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let settings = try #require(UserDefaults(suiteName: "ChatTemporaryTests." + UUID().uuidString))
        let owner = ProjectSession(sessionFactory: { _ in
            var session = runtime.borrowed(artifactStore: store)
            session.temporaryFactory = factory
            return session
        }, settings: settings)
        try await owner.activateInternalWorkspace(store)
        return (owner, store, root.appendingPathComponent("Temporary"), settings)
    }
}
