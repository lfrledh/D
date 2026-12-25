import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("D-RC-01 A3 · Project files", .serialized)
struct RCProjectFaultTests {
    enum Fault: String, CaseIterable, Sendable {
        case missing, truncated, byte, unknown, future

        // Use a known value, not an arbitrary offset that might land on whitespace.
        func inject(at url: URL, marker: String, version: String? = "version") throws -> Data? {
            var data = try Data(contentsOf: url)
            var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            if let version {
                try #require(json[version] is Int)
            } else {
                try #require(json["version"] == nil)
            }
            switch self {
            case .missing:
                try FileManager.default.removeItem(at: url)
                return nil
            case .truncated:
                data = data.prefix(data.count / 2)
            case .byte:
                let range = try #require(data.range(of: Data(marker.utf8)))
                data[range.lowerBound] = 0x21 // Invalid UUID/operation, or changed content under a digest.
            case .unknown, .future:
                // Pages and history segments have no version. Probe a foreign key there.
                json[self == .unknown ? "rcExtension" : (version ?? "version")] = 9999
                data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            }
            try data.write(to: url, options: .atomic)
            return data
        }
    }

    private static func unchanged(_ url: URL, _ expected: Data?) {
        if let expected {
            #expect((try? Data(contentsOf: url)) == expected, "Modified or lost \(url.lastPathComponent)")
        } else {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test(arguments: Fault.allCases)
    func manifest(_ fault: Fault) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            let file = root.appendingPathComponent(ProjectStore.manifestFilename)
            let backup = root.appendingPathComponent("project.v20.backup.json")
            let seed = try await ProjectStore.create(at: root, name: "Manifest")
            var legacy = await seed.snapshot()
            try await seed.close()
            legacy.schemaVersion = 20
            let original = try ProjectFiles.manifestData(legacy)
            try original.write(to: file, options: .atomic)
            let migrated = try await ProjectStore.open(at: root)
            try await migrated.close()
            try #require(try Data(contentsOf: backup) == original)
            let bytes = try fault.inject(at: file, marker: legacy.id.uuidString, version: "schemaVersion")
            defer { Self.unchanged(backup, original) }
            do {
                let opened = try await ProjectStore.open(at: root)
                Self.unchanged(file, bytes)
                #expect(fault == .unknown, "Damaged manifest opened for editing")
                if fault == .unknown {
                    // If the reader accepts extensions, a normal edit must retain them.
                    do {
                        _ = try await opened.createTextDocument(name: "Edit")
                        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                        #expect(saved["rcExtension"] as? Int == 9999)
                    } catch is ProjectStoreError { Self.unchanged(file, bytes) }
                }
                try await opened.close()
            } catch let error as ProjectStoreError {
                let diagnostic = error.presentation
                #expect(diagnostic.code != nil && !diagnostic.reason.isEmpty)
                if fault == .future { #expect(error == .unsupportedSchema(9999)) }
                Self.unchanged(file, bytes)
            }
            let other = try await ProjectStore.create(at: fixture.directory.appendingPathComponent("Other.dproject"), name: "Other")
            _ = try await other.createTextDocument(name: "Independent")
            try await other.close()
        }
    }

    enum Record: String, CaseIterable, Sendable {
        case chatIndex, chatPage, quick, snapshot, segment, asset, personalReferences
    }

    private static func session(_ title: String) -> ChatSession {
        var session = ChatSession(title: title)
        let message = ChatMessage(parentID: nil, role: .user, text: title + "-message")
        session.messages = [message]
        session.selectedLeafID = message.id
        return session
    }

    @Test(arguments: Record.allCases, Fault.allCases)
    func projectRecord(_ record: Record, _ fault: Fault) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            let seed = try await ProjectStore.create(at: root, name: "A3")
            let text = Data("Independent".utf8)
            let good = try await seed.publishWorkflowAsset(data: text, mediaType: "text/plain",
                name: "Reference", operationID: "fixture").record.reference
            // Only the segment fixture needs a packed message table. No engine is constructed.
            let request = InferenceRequest(model: .init(directory: fixture.directory, revision: "fixture"),
                input: .text(.init(prompt: "", messages: [.init(role: .user, parts: [.text("Segment-body")])])))
            let response = try WorkflowTextResponseFile.encode(WorkflowLanguageContent(rawText: "Asset-body"))
            let result = try await seed.publishWorkflowAsset(data: response, mediaType: WorkflowTextResponseFile.mediaType,
                name: "Result", operationID: "fixture", request: record == .segment ? request : nil)
            let node = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
            var quick = QuickCreationState()
            quick.drafts = [.init(id: "draft", node: node)]
            quick.revision = try await seed.saveQuickCreationState(quick, expectedRevision: 0)
            var chat = ChatState()
            let first = Self.session("First"), second = Self.session("Second")
            if record == .personalReferences {
                chat.knowledgeDocuments = [.init(material: .init(name: "Reference", reference: good, textSnapshot: "Independent"))]
            } else {
                chat.sessions = [first, second]
                if record == .chatPage {
                    chat.knowledgeDocuments = [.init(material: .init(name: "Reference", reference: good, textSnapshot: "Independent"))]
                    chat.sessions[0].knowledgeScope = [good.assetID]
                }
                chat.selectedSessionID = second.id
            }
            chat.revision = try await seed.saveChatState(chat, expectedRevision: 0)
            var manifest = await seed.snapshot()
            let pointer = try #require(manifest.workflowSnapshot)
            let snapshot = root.appendingPathComponent(pointer.relativePath)
            let index = root.appendingPathComponent("quick-chat.json")
            let manifestURL = root.appendingPathComponent(ProjectStore.manifestFilename)
            let quickURL = root.appendingPathComponent("quick-creation.json")
            let asset = root.appendingPathComponent(result.asset.relativePath)
            try await seed.close()

            // Cold positive control exercises the exact disk format before each fault.
            let control = try await ProjectStore.open(at: root)
            let archive = try await control.workflowState().archive
            let revision = try #require(archive?.revision)
            try #require(try await control.workflowData(result.record.reference) == response)
            try #require(try await control.chatState() == chat)
            try #require(try await control.quickCreationState() == quick)
            try await control.close()

            let file: URL, marker: String, version: String?
            let protectedPages = try record == .chatIndex ? Self.pageCopies(index) : [:]
            defer { for (url, original) in protectedPages { Self.unchanged(url, original) } }
            switch record {
            case .chatIndex:
                file = index; marker = first.id.uuidString; version = "chatArchive"
            case .chatPage:
                let header = try JSONDecoder().decode(ChatLedger.Index.self, from: Data(contentsOf: index))
                let page = try #require(header.pages.first?.first)
                file = root.appendingPathComponent(page.path); marker = "First-message"; version = nil
            case .quick:
                file = quickURL; marker = node.operationID; version = "version"
            case .personalReferences:
                file = index; marker = good.assetID.uuidString; version = "version"
            case .snapshot:
                file = snapshot; marker = revision.uuidString; version = "version"
            case .segment:
                let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: snapshot)) as? [String: Any])
                let head = try #require(object["head"] as? String)
                file = root.appendingPathComponent(WorkflowHistory.directory + "/" + head + ".json")
                marker = "Segment-body"; version = nil
            case .asset:
                file = asset; marker = "Asset-body"; version = "version"
            }
            let bytes = try fault.inject(at: file, marker: marker, version: version)
            defer { Self.unchanged(file, bytes) }
            if record == .snapshot, fault == .unknown || fault == .future {
                // Reach schema handling, rather than failing the outer size/hash guard.
                let data = try #require(bytes)
                manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: data.count,
                                                  sha256: AssetLocationFiles.hash(data))
                try ProjectFiles.manifestData(manifest).write(to: manifestURL, options: .atomic)
            }
            let base = try Data(contentsOf: manifestURL)
            defer { Self.unchanged(manifestURL, base) }
            let opened = try await ProjectStore.open(at: root)
            #expect(try await opened.readOnlyAsset(id: good.assetID).data == text)
            if record != .snapshot && record != .segment {
                #expect(try await opened.workflowData(good) == text)
            }
            if record != .quick {
                #expect(try await opened.quickCreationState() == quick)
                quick.selectedDraftID = "draft"
                quick.revision = try await opened.saveQuickCreationState(quick, expectedRevision: quick.revision)
                #expect(try await opened.quickCreationState() == quick)
            } else {
                #expect(try await opened.chatState() == chat)
                chat.sessions[1].draft = "Independent"
                chat.revision = try await opened.saveChatState(chat, expectedRevision: chat.revision)
                #expect(try await opened.chatState() == chat)
            }
            switch record {
            case .chatIndex, .personalReferences:
                await Self.checkChatOwner(opened, personal: record == .personalReferences, missing: fault == .missing)
                if fault == .missing {
                    #expect(try await opened.chatState() == ChatState())
                } else {
                    await #expect(throws: (any Error).self) { _ = try await opened.chatState() }
                    await #expect(throws: (any Error).self) { _ = try await opened.saveChatState(.init(), expectedRevision: 0) }
                }
            case .chatPage:
                return try await Self.checkPage(opened, index: index, damaged: first, healthy: second)
            case .quick:
                if fault == .missing {
                    #expect(try await opened.quickCreationState() == QuickCreationState())
                } else {
                    await #expect(throws: (any Error).self) { _ = try await opened.quickCreationState() }
                    await #expect(throws: (any Error).self) { _ = try await opened.saveQuickCreationState(.init(), expectedRevision: 0) }
                }
            case .snapshot, .segment:
                #expect(try await opened.chatState() == chat)
                if record == .snapshot, fault == .unknown || fault == .future {
                    let state = try await opened.workflowState()
                    #expect(state.archive == nil)
                    #expect(state.originalBytes == bytes)
                    #expect(state.readOnlyCode == (fault == .future ? "workflow.readOnly.version" : "workflow.readOnly.fields"))
                } else {
                    await #expect(throws: (any Error).self) { _ = try await opened.workflowState() }
                }
                await #expect(throws: (any Error).self) {
                    _ = try await opened.saveWorkflow(graphs: [], runs: [], expectedRevision: revision)
                }
            case .asset:
                #expect(try await opened.chatState() == chat)
                await #expect(throws: (any Error).self) { _ = try await opened.workflowData(result.record.reference) }
                await #expect(throws: (any Error).self) { _ = try await opened.readOnlyAsset(id: result.asset.id) }
                if fault == .future {
                    let data = try #require(bytes)
                    #expect(throws: WorkflowIssue.self) { _ = try WorkflowTextResponseFile.decodeContent(data) }
                }
            }
            try await opened.close()
        }
    }

    private static func pageCopies(_ index: URL) throws -> [URL: Data] {
        let ledger = try JSONDecoder().decode(ChatLedger.Index.self, from: Data(contentsOf: index))
        var copies: [URL: Data] = [:]
        for page in ledger.pages.joined() {
            let url = index.deletingLastPathComponent().appendingPathComponent(page.path)
            copies[url] = try Data(contentsOf: url)
        }
        try #require(copies.count == 2)
        return copies
    }

    @MainActor private static func checkChatOwner(_ store: ProjectStore, personal: Bool, missing: Bool) async {
        let owner = ChatController(store: store, ownsPersonalMemory: personal) { throw WorkflowIssue("Unexpected inference") }
        await owner.load()
        #expect(owner.personalKnowledgeDocuments.isEmpty)
        #expect(owner.isLoaded == missing)
        if !missing {
            #expect(owner.error != nil)
            #expect(throws: (any Error).self) { _ = try owner.newSession() }
        }
    }

    @MainActor private static func checkPage(_ store: ProjectStore, index: URL, damaged: ChatSession, healthy: ChatSession) async throws {
        func references() throws -> [String] {
            let ledger = try JSONDecoder().decode(ChatLedger.Index.self, from: Data(contentsOf: index))
            let position = try #require(ledger.header.sessions.firstIndex { $0.id == damaged.id })
            try #require(ledger.pages.indices.contains(position))
            return ledger.pages[position].map { "\($0.sha):\($0.size)" }
        }
        let original = try references()
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected inference") }
        await chat.load()
        try #require(chat.isLoaded)
        let bad = try #require(chat.state.sessions.first { $0.id == damaged.id })
        #expect(bad.isUnreadable)
        #expect(bad.title == damaged.title)
        #expect(chat.selectedSession == healthy)
        #expect(!chat.canEditDraft(damaged.id))
        #expect(throws: (any Error).self) { try chat.updateDraft("Overwrite", sessionID: damaged.id) }
        let retainedSource = try #require(chat.state.knowledgeDocuments?.first?.id)
        #expect(throws: (any Error).self) { try chat.removeKnowledgeDocument(retainedSource) }
        #expect(chat.state.knowledgeDocuments?.first?.id == retainedSource)
        try chat.updateDraft("Still writable", sessionID: healthy.id)
        try await chat.prepareForTermination()
        try await store.close()
        #expect(try references() == original)
        let cold = try await ProjectStore.open(at: store.rootURL)
        let saved = try await cold.chatState()
        #expect(saved.sessions.count == 2)
        let retained = try #require(saved.sessions.first { $0.id == damaged.id })
        #expect(retained.isUnreadable && retained.title == damaged.title)
        let edited = try #require(saved.sessions.first { $0.id == healthy.id })
        #expect(!edited.isUnreadable && edited.messages == healthy.messages && edited.draft == "Still writable")
        try await cold.close()
    }

    @Test(arguments: Fault.allCases)
    func libraryMetadata(_ fault: Fault) async throws {
        try await withFixture { fixture in
            let file = fixture.directory.appendingPathComponent("shared-library.json")
            try await MainActor.run {
                let library = try SharedLibraryStore(fileURL: file)
                let tags = try library.createTags(["Tag"])
                let id = try #require(tags.first)
                let saved = try SharedLibraryStore(fileURL: file)
                try #require(saved.metadata.tags[id]?.name == "Tag")
                let bytes = try fault.inject(at: file, marker: id.uuidString, version: "schema")
                defer { Self.unchanged(file, bytes) }
                if fault == .missing {
                    #expect(try SharedLibraryStore(fileURL: file).metadata.tags.isEmpty)
                } else if fault == .future {
                    #expect(throws: SharedLibraryError.unsupportedSchema(9999)) { _ = try SharedLibraryStore(fileURL: file) }
                } else {
                    #expect(throws: SharedLibraryError.self) { _ = try SharedLibraryStore(fileURL: file) }
                }
                #expect(throws: SharedLibraryError.self) { _ = try library.createTags(["Late"]) }
            }
            let project = try await ProjectStore.create(at: fixture.project, name: "Independent")
            _ = try await project.createTextDocument(name: "Edit")
            try await project.close()
        }
    }
}
