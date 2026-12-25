// D-RC-01 A4. Run via test-save-crash.sh. The only writable project is
// created by the child in a fresh directory next to this test executable.
import Darwin
import Foundation
@testable import DWorkbench

@main
struct SaveCrash {
    enum Record: String, CaseIterable { case chat, quick }
    enum Stop: String, CaseIterable { case beforeRename, afterPublication }
    enum Failure: Error { case unexpected(String) }

    static func check(_ ok: Bool, _ detail: String) throws {
        if !ok { throw Failure.unexpected(detail) }
    }

    // The reader reconstructs the full expected values independently of the
    // interrupted writer. Use stable IDs, timestamps and exact Unicode bytes.
    static func id(_ n: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, n))
    }

    static func chat(updated: Bool) -> ChatState {
        var session = ChatSession(id: id(1), title: updated ? "Updated" : "Original")
        session.messages = [ChatMessage(id: id(2), parentID: nil, role: .user, text: "第一句")]
        session.draft = updated ? "e\u{301} / 草稿\n👩‍💻" : "draft"
        if updated {
            // Replace a one-message page, add a second page, keep a third
            // page belonging to the other conversation unchanged.
            let source = ChatImportedSource(format: ChatInterchange.sourceFormat, version: ChatInterchange.sourceVersion,
                                            sourceSHA256: String(repeating: "a", count: 64), sourceIndex: 1)
            session.messages.append(ChatMessage(id: id(3), parentID: id(2), role: .assistant,
                                                text: "Imported", importedSource: source))
            session.messages.append(ChatMessage(id: id(4), parentID: id(3), role: .user, text: "第二句"))
        }
        session.selectedLeafID = session.messages.last?.id
        var other = ChatSession(id: id(5), title: "Keep")
        other.messages = [ChatMessage(id: id(6), parentID: nil, role: .user, text: "Keep this page")]
        other.selectedLeafID = id(6)
        var state = ChatState()
        state.sessions = [session, other]
        state.selectedSessionID = session.id
        state.revision = updated ? 2 : 1
        return state
    }

    static func quick(updated: Bool) throws -> QuickCreationState {
        guard var node = WorkflowRegistry.standard.operation("d.model.language")?.definition.makeNode() else {
            throw Failure.unexpected("language operation")
        }
        node.id = id(7)
        node.parameters["task"] = .text("original")
        var draft = QuickDraft(id: "fixture", node: node)
        var state = QuickCreationState()
        state.runs = [QuickRunRecord(id: id(8), draft: draft, createdAt: Date(timeIntervalSinceReferenceDate: 1),
                                     status: .failed, outputs: [:], candidates: [], issue: "retained failure")]
        if updated {
            draft.node.parameters["task"] = .text("updated")
            state.runs.append(QuickRunRecord(id: id(9), draft: draft, createdAt: Date(timeIntervalSinceReferenceDate: 2),
                                             status: .completed, outputs: ["output": .data(.text("e\u{301} / 成果\n"))],
                                             candidates: [], issue: nil))
        }
        state.drafts = [draft]
        state.selectedDraftID = draft.id
        state.revision = updated ? 2 : 1
        return state
    }

    struct Trial: Sendable {
        let record: Record
        let stop: Stop
        let folder: URL
        var root: URL { folder.appendingPathComponent("fixture.dproject") }
        var marker: URL { folder.appendingPathComponent("checkpoint") }
        var manifest: URL { folder.appendingPathComponent("original-project.json") }
        var label: String { "\(record.rawValue) \(stop.rawValue) \(folder.lastPathComponent)" }

        func bytes(_ name: String) throws -> Data {
            try Data(contentsOf: root.appendingPathComponent(name))
        }

        func interrupt(at point: Stop) throws {
            guard point == stop else { return }
            try Data(point.rawValue.utf8).write(to: marker, options: .withoutOverwriting)
            guard Darwin.kill(getpid(), SIGKILL) == 0 else { throw Failure.unexpected("SIGKILL") }
            // Never unwind the writer's temporary-file cleanup before the signal.
            while true { _ = Darwin.pause() }
        }

        func write() async throws {
            guard mkdir(folder.path, 0o700) == 0 else { throw Failure.unexpected("new case directory") }
            let seed = try await ProjectStore.create(at: root, name: "A4")
            var initialChat = SaveCrash.chat(updated: false)
            var initialQuick = try SaveCrash.quick(updated: false)
            initialChat.revision = 0
            initialQuick.revision = 0
            try check(try await seed.saveChatState(initialChat, expectedRevision: 0) == 1, "seed chat")
            try check(try await seed.saveQuickCreationState(initialQuick, expectedRevision: 0) == 1, "seed Quick")
            try await seed.close()
            try bytes("project.json").write(to: manifest, options: .withoutOverwriting)
            let store = try await ProjectStore.open(at: root)
            let oldChat = try await store.chatState()
            let oldQuick = try await store.loadQuickCreationStateForWriting()
            try check(oldChat == SaveCrash.chat(updated: false), "old chat")
            try check(try oldQuick.state == SaveCrash.quick(updated: false), "old Quick")
            switch record {
            case .chat:
                var next = SaveCrash.chat(updated: true)
                next.revision = oldChat.revision
                _ = try await store.saveChatState(next, expectedRevision: oldChat.revision,
                    beforeRename: { try self.interrupt(at: .beforeRename) },
                    afterPublication: { try self.interrupt(at: .afterPublication) })
            case .quick:
                var next = try SaveCrash.quick(updated: true)
                next.revision = oldQuick.state.revision
                _ = try await store.saveQuickCreationState(next, expectedRevision: oldQuick.state.revision,
                    token: oldQuick.token, beforeRename: { try self.interrupt(at: .beforeRename) },
                    afterPublication: { try self.interrupt(at: .afterPublication) })
            }
            throw Failure.unexpected("missed checkpoint")
        }

        func verify() async throws {
            try check(try Data(contentsOf: marker) == Data(stop.rawValue.utf8), "checkpoint")
            let expectedChat = SaveCrash.chat(updated: record == .chat && stop == .afterPublication)
            let expectedQuick = try SaveCrash.quick(updated: record == .quick && stop == .afterPublication)
            let ledger = try ChatLedger.make(expectedChat)
            let quickBytes = try expectedQuick.checkedPublication()
            func verifyPages(_ value: ChatLedger, count: Int) throws {
                try check(value.additions.count == count, "expected \(count) external pages")
                for (sha, data) in value.additions {
                    try check(try bytes("\(ChatLedger.directory)/\(sha).json") == data, "page \(sha)")
                }
            }
            func verifyFiles() throws {
                try check(try bytes("project.json") == Data(contentsOf: manifest), "manifest changed")
                try check(try bytes("quick-chat.json") == ledger.bytes, "chat index")
                try verifyPages(ledger, count: expectedChat.revision == 2 ? 3 : 2)
                try check(try bytes("quick-creation.json") == quickBytes, "Quick bytes")
            }
            try verifyFiles()
            if stop == .beforeRename {
                // Prove that the candidate really reached the staging file.
                let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
                    .filter { $0.hasPrefix(".d-") && $0.hasSuffix(".partial") }
                guard names.count == 1, let name = names.first else { throw Failure.unexpected("staging file") }
                switch record {
                case .chat:
                    let staged = try ChatLedger.make(SaveCrash.chat(updated: true))
                    try check(try bytes(name) == staged.bytes, "staged index")
                    try verifyPages(staged, count: 3)
                case .quick:
                    try check(try bytes(name) == SaveCrash.quick(updated: true).checkedPublication(), "staged Quick")
                }
            }
            for _ in 0..<2 {
                let store = try await ProjectStore.open(at: root)
                try check(try await store.chatState() == expectedChat, "reopened chat")
                try check(try await store.quickCreationState() == expectedQuick, "reopened Quick")
                try await store.close()
                try verifyFiles()
            }
        }
    }

    static func main() async {
        let args = CommandLine.arguments
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { exit(2) }
        let base = executable.deletingLastPathComponent()
        guard base.lastPathComponent.hasPrefix("save-crash."),
              base.path == ProcessInfo.processInfo.environment["TMPDIR"],
              base.path == FileManager.default.currentDirectoryPath else {
            print("Use test-save-crash.sh with a dedicated test directory.")
            exit(2)
        }
        if args.count != 1 {
            guard args.count == 4, let record = Record(rawValue: args[1]), let stop = Stop(rawValue: args[2]),
                  let uuid = UUID(uuidString: args[3]) else { exit(2) }
            let trial = Trial(record: record, stop: stop, folder: base.appendingPathComponent(uuid.uuidString))
            alarm(60)
            do { try await trial.write() }
            catch { print("Child failed \(trial.label): \(error)") }
            exit(1)
        }
        var failed = false
        for record in Record.allCases {
            for stop in Stop.allCases {
                let uuid = UUID().uuidString
                let trial = Trial(record: record, stop: stop, folder: base.appendingPathComponent(uuid))
                do {
                    let child = Process()
                    child.executableURL = executable
                    child.arguments = [record.rawValue, stop.rawValue, uuid]
                    try child.run()
                    child.waitUntilExit()
                    try check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL,
                              "expected SIGKILL, got \(child.terminationReason) \(child.terminationStatus)")
                    try await trial.verify()
                    print("PASS \(trial.label) SIGKILL")
                } catch {
                    failed = true
                    print("FAIL \(trial.label): \(error)")
                }
            }
        }
        if failed { exit(1) }
    }
}
