import Darwin
import Foundation
import Testing
@testable import DWorkbench

@Suite("D-RC-01 A2 chat page isolation")
struct RCChatPageTests {
    private static func conversation(_ title: String, messages: [ChatMessage]) -> ChatSession {
        var session = ChatSession(title: title)
        session.messages = messages
        session.selectedLeafID = messages.last?.id
        return session
    }

    private static func sample() -> ChatState {
        let shared = ["first", "second"].map { ChatMessage(parentID: nil, role: .user, text: $0) }
        let tail = ChatMessage(parentID: nil, role: .user, text: "shared tail")
        var first = conversation("A", messages: shared + [tail])
        first.draft = "e\u{301} / preserved"
        first.systemPrompt = "original"
        first.assistanceExecutions = []
        var web = ChatWebOptions()
        web.allowed = true
        web.automaticSearch = true
        first.webOptions = web
        var choices = ChatContextChoices()
        choices.favoriteMessageIDs = [shared[0].id]
        choices.tags = ["tag"]
        choices.pinned = true
        first.contextChoices = choices
        var state = ChatState()
        state.selectedSessionID = first.id
        state.sessions = [first, conversation("B", messages: shared), conversation("C", messages: [tail])]
        return state
    }

    @Test(arguments: ["missing", "truncated", "changed", "unknown", "future", "symlink", "hardlink"])
    func sharedFaultPreservesBothHeadersAndAllPages(kind: String) async throws {
        try await withFixture { fixture in
            let project = fixture.project
            let store = try await ProjectStore.create(at: project, name: "Pages")
            let initial = Self.sample()
            try await store.saveChatState(initial, expectedRevision: 0)
            try await store.close()
            let file = project.appendingPathComponent("quick-chat.json")
            let original = try JSONDecoder().decode(ChatLedger.Index.self, from: Data(contentsOf: file))
            let ref = original.pages[0][0]
            #expect(ref == original.pages[1][0])
            #expect(original.pages[0][1] == original.pages[2][0])
            let damaged = project.appendingPathComponent(ref.path)
            let tail = project.appendingPathComponent(original.pages[0][1].path)
            let tailBytes = try Data(contentsOf: tail)
            let pristine = try Data(contentsOf: damaged)
            let target = fixture.directory.appendingPathComponent("outside")
            switch kind {
            case "missing":
                try FileManager.default.removeItem(at: damaged)
            case "truncated":
                try pristine.prefix(4).write(to: damaged)
            case "changed":
                var edit = pristine
                edit[0] ^= 1
                try edit.write(to: damaged)
            case "unknown", "future":
                let extra = kind == "unknown" ? #"{"unknown":true,"# : #"{"version":999,"#
                try (Data(extra.utf8) + pristine.dropFirst()).write(to: damaged)
            default:
                try FileManager.default.moveItem(at: damaged, to: target)
                if kind == "symlink" {
                    try FileManager.default.createSymbolicLink(at: damaged, withDestinationURL: target)
                } else {
                    try FileManager.default.linkItem(at: target, to: damaged)
                }
            }
            let root = try ProjectFiles.openDirectory(project)
            defer { Darwin.close(root) }
            var before = stat()
            let present = lstat(damaged.path, &before) == 0
            let opened = try await ProjectStore.open(at: project)
            var state = try await opened.chatState()
            try state.validate()
            #expect(state.sessions.map(\.isUnreadable) == [true, true, false])
            #expect(state.sessions.map(\.title) == ["A", "B", "C"])
            #expect(state.selectedSessionID == initial.selectedSessionID)
            #expect(state.sessions[0].webOptions == nil)
            #expect(state.sessions[0].messages.isEmpty)
            #expect(state.sessions[2] == initial.sessions[2])
            #expect(throws: WorkflowIssue.self) { try state.sessions[0].path(to: nil) }
            let index = try Data(contentsOf: file)
            #expect(try await opened.chatStorageUsage().usedBytes == index.count + ref.size + tailBytes.count)
            #expect(throws: WorkflowIssue.self) {
                try ChatLedger.includeHistory(for: index, in: root) { _, _ in Issue.record("Incomplete backup") }
            }

            // Reorder and replace the good transcript. Its old page must still
            // be protected by A, despite the fault before it in that session.
            state.sessions.swapAt(0, 2)
            let replacement = ChatMessage(parentID: nil, role: .user, text: "new")
            state.sessions[0].messages = [replacement]
            state.sessions[0].selectedLeafID = replacement.id
            state.selectedSessionID = state.sessions[0].id
            state.revision = try await opened.saveChatState(state, expectedRevision: state.revision)
            state.sessions[0].draft = "another save"
            state.revision = try await opened.saveChatState(state, expectedRevision: state.revision)
            try await opened.close()
            let saved = try Data(contentsOf: file)
            let updated = try JSONDecoder().decode(ChatLedger.Index.self, from: saved)
            for i in 0...1 {
                let before = try ChatLedger.encoder().encode(original.header.sessions[i])
                #expect(try ChatLedger.encoder().encode(updated.header.sessions[2 - i]) == before)
                #expect(updated.pages[2 - i] == original.pages[i])
            }
            #expect(!String(decoding: saved, as: UTF8.self).contains("isUnreadable"))
            #expect(try Data(contentsOf: tail) == tailBytes)
            var after = stat()
            #expect((lstat(damaged.path, &after) == 0) == present)
            if present { #expect(AssetFileFingerprint(after) == AssetFileFingerprint(before)) }
            let reopened = try await ProjectStore.open(at: project)
            let reread = try await reopened.chatState()
            #expect(reread == state)
            // A repair is a foreign edit too. Only a fresh open may adopt it.
            if present { try FileManager.default.removeItem(at: damaged) }
            try pristine.write(to: damaged, options: .withoutOverwriting)
            await #expect(throws: ProjectStoreError.self) {
                _ = try await reopened.saveChatState(reread, expectedRevision: reread.revision)
            }
            #expect(try Data(contentsOf: file) == saved)
            try await reopened.close(preserveExternalChanges: true)
            let repaired = try ChatLedger.decode(saved, in: root)
            #expect(repaired.state.sessions[2] == initial.sessions[0])
            #expect(repaired.state.sessions[1] == initial.sessions[1])
        }
    }

    @Test func unsupportedPageWithMatchingDigestCannotEnterBackup() async throws {
        try await withFixture { fixture in
            let root = try ProjectFiles.openDirectory(fixture.directory)
            defer { Darwin.close(root) }
            var source = Self.sample()
            source.sessions = [source.sessions[0]]
            var original = try ChatLedger.make(source)
            let first = original.pages[0][0]
            let body = try #require(original.additions[first.sha])
            try original.stage(in: root, prior: nil)
            let future = Data(#"{"futureField":true,"#.utf8) + body.dropFirst()
            let ref = ChatLedger.Ref(sha: AssetLocationFiles.hash(future), size: future.count)
            try future.write(to: fixture.directory.appendingPathComponent(ref.path), options: .withoutOverwriting)
            var index = try JSONDecoder().decode(ChatLedger.Index.self, from: original.bytes)
            index.pages[0][0] = ref
            let bytes = try ChatLedger.encoder().encode(index)
            let loaded = try ChatLedger.decode(bytes, in: root)
            #expect(loaded.state.sessions[0].isUnreadable)
            #expect(try ChatLedger.make(loaded.state).bytes == bytes)
            #expect(throws: WorkflowIssue.self) {
                try ChatLedger.includeHistory(for: bytes, in: root) { _, _ in Issue.record("Unsupported page") }
            }
            var next = try ChatLedger.make(loaded.state, previous: loaded)
            try next.stage(in: root, prior: loaded)
            let tail = fixture.directory.appendingPathComponent(index.pages[0][1].path)
            try Data(contentsOf: tail).write(to: tail, options: .atomic)
            #expect(throws: ProjectStoreError.self) { try next.verify(in: root) }
        }
    }

    @Test func missingDirectoryKeepsOnlyBrokenSessionAndAllowsNewWork() async throws {
        try await withFixture { fixture in
            let root = try ProjectFiles.openDirectory(fixture.directory)
            defer { Darwin.close(root) }
            var source = Self.sample()
            source.sessions = [source.sessions[0]]
            let original = try ChatLedger.make(source)
            let current = try ChatLedger.decode(original.bytes, in: root)
            #expect(current.state.sessions[0].isUnreadable)
            #expect(try ChatLedger.make(current.state).bytes == original.bytes)
            let expectedUsage = try original.usage()
            #expect(try current.usage() == expectedUsage)
            #expect(throws: WorkflowIssue.self) { try ChatLedger.make(current.state, inline: true) }

            var edited = current.state
            edited.sessions[0].draft = "overwrite"
            #expect(throws: WorkflowIssue.self) { try edited.validate() }
            #expect(throws: WorkflowIssue.self) { try ChatLedger.make(edited, previous: current) }
            edited.sessions[0] = ChatSession(id: source.sessions[0].id)
            #expect(throws: WorkflowIssue.self) { try ChatLedger.make(edited, previous: current) }
            #expect(throws: WorkflowIssue.self) { try ChatLedger.make(ChatState(), previous: current) }

            var deleted = current.state
            deleted.sessions[0].contextChoices?.deletedAt = Date(timeIntervalSince1970: 42)
            var soft = try ChatLedger.make(deleted, previous: current)
            try soft.stage(in: root, prior: current)
            let restored = try ChatLedger.decode(soft.bytes, in: root)
            #expect(restored.state.sessions[0].contextChoices?.deletedAt != nil)
            var next = restored.state
            next.sessions[0].contextChoices?.deletedAt = nil
            #expect(try ChatLedger.make(next, previous: restored).bytes == original.bytes)
            let folder = fixture.directory.appendingPathComponent(ChatLedger.directory)
            #expect(!FileManager.default.fileExists(atPath: folder.path))

            // Reproducing the missing content is not authority to recreate its page.
            var collision = next
            collision.sessions.append(Self.conversation("clone", messages: source.sessions[0].messages))
            #expect(throws: WorkflowIssue.self) {
                var rejected = try ChatLedger.make(collision, previous: restored)
                try rejected.stage(in: root, prior: restored)
            }
            next.sessions.append(Self.conversation("new", messages: [.init(parentID: nil, role: .user, text: "new")]))
            var saved = try ChatLedger.make(next, previous: restored)
            try saved.stage(in: root, prior: restored)
            try restored.verify(in: root)
            try saved.verify(in: root)
            let reread = try ChatLedger.decode(saved.bytes, in: root)
            #expect(reread.state.sessions[0].isUnreadable)
            #expect(reread.state.sessions[0].contextChoices?.deletedAt == nil)
            #expect(reread.state.sessions[1] == next.sessions[1])
            #expect(try ChatLedger.make(reread.state).bytes == saved.bytes)
            #expect(reread.pages[0] == original.pages[0])
            let missing = original.pages[0][0]
            let body = try #require(original.additions[missing.sha])
            try body.write(to: fixture.directory.appendingPathComponent(missing.path), options: .withoutOverwriting)
            #expect(throws: ProjectStoreError.self) { try saved.verify(in: root) }
        }
    }

    @Test func missingPagesNeverMaskIndexErrors() async throws {
        try await withFixture { fixture in
            let root = try ProjectFiles.openDirectory(fixture.directory)
            defer { Darwin.close(root) }
            let state = Self.sample()
            let original = try ChatLedger.make(state)
            let index = try JSONDecoder().decode(ChatLedger.Index.self, from: original.bytes)
            let ref = index.pages[0][0]
            func reject(_ edit: (inout ChatLedger.Index) -> Void) throws {
                var copy = index
                edit(&copy)
                let bytes = try ChatLedger.encoder().encode(copy)
                #expect(throws: (any Error).self) { try ChatLedger.decode(bytes, in: root) }
            }
            try reject { $0.header.version += 1 }
            try reject { $0.header.selectedSessionID = UUID() }
            try reject { $0.header.sessions[0].title = "" }
            try reject { $0.header.sessions[0].messages = state.sessions[0].messages }
            try reject { $0.header.sessions[1] = $0.header.sessions[0] }
            try reject { $0.header.sessions[0].contextChoices?.adoptedRevisionIDs = [UUID()] }
            try reject { $0.pages.removeLast() }
            try reject { $0.pages[0].append(ref) }
            try reject { $0.pages[1][0] = .init(sha: ref.sha, size: ref.size + 1) }
            try reject { $0.pages[0][1] = .init(sha: "../outside", size: 1) }
            try reject { $0.pages[0][1] = .init(sha: String(repeating: "A", count: 64), size: 1) }
            try reject { $0.pages[0][1] = .init(sha: ref.sha, size: 0) }
            try reject { $0.pages[0][0] = .init(sha: ref.sha, size: Int.max) }
            let unknown = Data(#"{"unknown":true,"#.utf8) + original.bytes.dropFirst()
            #expect(throws: WorkflowIssue.self) { try ChatLedger.decode(unknown, in: root) }
            let embedded = try ChatLedger.make(state, inline: true)
            var bad = try JSONDecoder().decode(ChatLedger.Index.self, from: embedded.bytes)
            bad.inline?[ref.sha] = Data()
            let bytes = try ChatLedger.encoder().encode(bad)
            #expect(throws: WorkflowIssue.self) { try ChatLedger.decode(bytes, in: root) }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try ChatLedger.decode(original.bytes, in: root)
            }
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        }
    }
}
