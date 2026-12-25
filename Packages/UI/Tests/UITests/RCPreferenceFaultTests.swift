import DWorkbench
import Foundation
import StoreKit
import Testing
@testable import UI

@Suite("D-RC-01 A3 · Local preferences and tips", .serialized)
@MainActor struct RCPreferenceFaultTests {
    enum Fault: String, CaseIterable, Sendable {
        case missing, truncated, byte, unknown, future

        func sample(_ original: Data, marker: String) throws -> Data? {
            switch self {
            case .missing: return nil
            case .truncated: return original.prefix(original.count / 2)
            case .byte:
                var data = original
                let range = try #require(data.range(of: Data(marker.utf8)))
                data[range.lowerBound] = 0x21
                return data
            case .unknown, .future:
                var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
                if self == .future { try #require(json["version"] is Int) }
                json[self == .unknown ? "rcExtension" : "version"] = 9999
                return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults, WorkflowCanvasViewContext) throws -> Void) throws {
        let suite = "D.RCPreferenceFaultTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let context = WorkflowCanvasViewContext(projectID: UUID(), rootGraphID: UUID(), bodyPath: [], instanceID: UUID())
        let seed = WorkflowCanvasViewStateStore(settings: defaults)
        seed.save(saved, for: context)
        seed.flush()
        try #require(ChatDisplayPreferencesState(settings: defaults).update(choice))
        try #require(ChatDisplayPreferencesState(settings: defaults).preferences == choice)
        try #require(WorkflowCanvasViewStateStore(settings: defaults).state(for: context) == saved)
        try body(defaults, context)
    }

    private var saved: WorkflowCanvasViewMemory {
        .init(zoom: 2, rawVisibleCenter: .init(x: 8, y: 9), selectedNodeID: nil)
    }
    private var choice: ChatDisplayPreferences {
        var value = ChatDisplayPreferences()
        value.theme = .dark
        return value
    }

    private func checkExtension(_ data: Data?) throws {
        let saved = try #require(data)
        let json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(json["rcExtension"] as? Int == 9999)
    }

    @Test(arguments: Fault.allCases)
    func appearance(_ fault: Fault) throws {
        try withDefaults { settings, context in
            let key = ChatDisplayPreferences.storageKey
            let original = try #require(settings.data(forKey: key))
            let bytes: Data?
            if fault == .future {
                // Only the nested local appearance has an in-band format version.
                var future = choice
                future.appearance?.local?.version = 9999
                try #require(future.appearance?.local?.version == 9999)
                bytes = try JSONEncoder().encode(future)
            } else {
                bytes = try fault.sample(original, marker: "glass")
            }
            settings.set(bytes, forKey: key)
            let owner = ChatDisplayPreferencesState(settings: settings)
            #expect(WorkflowCanvasViewStateStore(settings: settings).state(for: context) == saved)
            #expect(settings.data(forKey: key) == bytes)
            var edit = choice
            edit.theme = .light
            if fault == .missing {
                #expect(!owner.hasInvalidStoredRecord)
                #expect(owner.preferences == ChatDisplayPreferences())
                #expect(owner.update(edit))
                #expect(ChatDisplayPreferencesState(settings: settings).preferences == edit)
            } else if owner.hasInvalidStoredRecord {
                #expect(owner.preferences == ChatDisplayPreferences())
                #expect(!owner.update(edit))
                #expect(settings.data(forKey: key) == bytes)
            } else {
                #expect(fault == .unknown)
                #expect(owner.preferences == choice)
                if owner.update(edit) {
                    try checkExtension(settings.data(forKey: key))
                    #expect(ChatDisplayPreferencesState(settings: settings).preferences == edit)
                } else {
                    #expect(settings.data(forKey: key) == bytes)
                }
            }
        }
    }

    @Test(arguments: Fault.allCases)
    func windowViewport(_ fault: Fault) throws {
        try withDefaults { settings, context in
            let key = WorkflowCanvasViewStateStore.storageKey
            let graph = try #require(context.rootGraphID)
            let original = try #require(settings.data(forKey: key))
            let bytes = try fault.sample(original, marker: graph.uuidString)
            settings.set(bytes, forKey: key)
            let owner = WorkflowCanvasViewStateStore(settings: settings)
            #expect(ChatDisplayPreferencesState(settings: settings).preferences == choice)
            #expect(settings.data(forKey: key) == bytes)
            if fault == .missing || owner.invalidStoredRecord {
                #expect(owner.invalidStoredRecord == (fault != .missing))
                #expect(owner.state(for: context) == nil)
            } else {
                #expect(fault == .unknown)
                #expect(owner.state(for: context) == saved)
            }
            let next = WorkflowCanvasViewMemory(zoom: 1, rawVisibleCenter: .zero, selectedNodeID: nil)
            owner.save(next, for: context)
            owner.flush()
            #expect(owner.state(for: context) == next)
            if owner.invalidStoredRecord {
                #expect(owner.writeCount == 0)
                #expect(settings.data(forKey: key) == bytes)
            } else {
                if fault == .unknown { try checkExtension(settings.data(forKey: key)) }
                #expect(WorkflowCanvasViewStateStore(settings: settings).state(for: context) == next)
            }
        }
    }

    private struct NoCredentials: TipCredentialVault {
        func store(_ credential: String, for fact: TipReceipt) async throws {
            Issue.record("Unexpected credential write")
        }
    }

    @Test(arguments: Fault.allCases)
    func tipJournal(_ fault: Fault) async throws {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()
        let root = URL(fileURLWithPath: base, isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tip-journal.json")
        let scope = TipAccountScope(bundleID: "rc.fixture", environment: AppStore.Environment.xcode.rawValue, accountID: "A")
        func open() -> TipStore {
            TipStore(productIDs: ["tip"], bundleID: scope.bundleID, journalURL: file,
                     localTest: true, credentials: NoCredentials())
        }
        func receipt(_ id: String) -> TipReceipt {
            .init(transactionID: id, productID: "tip", bundleID: scope.bundleID,
                  environment: scope.environment, revoked: false, accountID: scope.accountID)
        }
        let first = receipt("1"), next = receipt("2")
        let seed = open()
        try #require(try seed.recordVerified(first))
        let duplicate = try open().recordVerified(first)
        try #require(!duplicate)
        let original = try Data(contentsOf: file)
        let bytes = try fault.sample(original, marker: scope.bundleID)
        if let bytes { try bytes.write(to: file, options: .atomic) }
        else { try FileManager.default.removeItem(at: file) }
        let tips = open()
        #expect((try? Data(contentsOf: file)) == bytes)
        let protected = tips.status == .uncertain
        if protected {
            #expect(fault != .missing)
            #expect(tips.diagnostic != nil)
        } else {
            #expect(fault == .missing || fault == .unknown)
            #expect(tips.status == .idle)
        }

        // Deliberately keep the failed owner alive during a real independent edit.
        let url = root.appendingPathComponent("Creator.dproject")
        let project = try await ProjectStore.create(at: url, name: "Creator")
        _ = try await project.createTextDocument(name: "Draft", text: "Independent")
        try await project.close()
        let reopened = try await ProjectStore.open(at: url)
        let manifest = await reopened.snapshot()
        #expect(manifest.activeDocument?.textDraft?.text == "Independent")
        try await reopened.close()

        // Exercise admission after a local scope is supplied, without StoreKit calls.
        let generation = tips.beginRecovery()
        try tips.acceptScope(scope, generation: generation)
        tips.endRecovery(generation: generation, succeeded: true)
        if protected {
            #expect(!tips.canCreateRequest)
            #expect(throws: (any Error).self) { _ = try tips.recordVerified(next) }
            #expect(try Data(contentsOf: file) == bytes)
        } else {
            #expect(tips.canCreateRequest)
            #expect(try tips.recordVerified(next))
            let data = try Data(contentsOf: file)
            let saved = try JSONDecoder().decode(TipJournal.self, from: data)
            #expect(saved.receipts[next.key] == next)
            if fault == .unknown {
                #expect(saved.receipts[first.key] == first)
                try checkExtension(data)
            }
        }
    }
}
