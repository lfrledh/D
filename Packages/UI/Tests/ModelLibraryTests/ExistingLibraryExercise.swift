import CryptoKit
import Foundation
import Testing
@testable import DWorkbench

/// Opt in with an existing, unmodified model and a new, isolated trial directory.
/// Keep the test library and evidence for the same-identifier upgrade trial.
struct ExistingLibraryExercise {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R5_LIBRARY_ROOT"] != nil))
    func adoptFullSizeLibraryReadOnly() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["D_R5_LIBRARY_ROOT"]), isDirectory: true)
        let source = URL(fileURLWithPath: try #require(env["D_R5_LIBRARY_MODEL"]), isDirectory: true)
        let fm = FileManager.default
        let entry = try #require(ModelCatalog.entries().first { $0.id == "qwen25-7b-q4" })
        let size = entry.files.reduce(UInt64(0)) { $0 + $1.size }
        try #require(!fm.fileExists(atPath: root.path) && size > 4_000_000_000)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        // A second attempt can point to this test's original fixture.
        // Never recreate the weights merely to reopen the reader.
        let fixture = env["D_R5_LIBRARY_FIXTURE"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root
        let old = fixture.appendingPathComponent("original-library")
        let new = root.appendingPathComponent("reader-library")
        let first = fixture.appendingPathComponent("old-state")
        let second = root.appendingPathComponent("new-state")
        try fm.createDirectory(at: new, withIntermediateDirectories: false)
        func free() throws -> Int {
            let value = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return try #require(value.volumeAvailableCapacity)
        }
        let managed: ModelID
        let original: URL
        if fixture == root {
            try #require(try free() > Int(size) * 2)
            try fm.createDirectory(at: old, withIntermediateDirectories: false)
            let owner = try await ModelLibrary(stateDirectory: first, catalog: [entry])
            try await owner.configureRoot(at: old)
            managed = try await owner.registerExisting(at: source, catalogID: entry.id, storage: .managed)
            original = try await owner.resolve(managed).directory
            try await owner.shutdown()
        } else {
            struct FixtureIndex: Decodable {
                struct Row: Decodable { let record: ModelRecord }
                let records: [Row]
            }
            let index = try Data(contentsOf: first.appendingPathComponent("index.json"))
            let saved = try JSONDecoder().decode(FixtureIndex.self, from: index)
            let row = try #require(saved.records.first { $0.record.storage == .managed }?.record)
            try #require(row.catalogID == entry.id && row.revision == entry.revision)
            managed = row.id
            original = try #require(row.directory)
            try #require(original.deletingLastPathComponent().standardizedFileURL.path ==
                old.appendingPathComponent(".d-model-library/Installations").standardizedFileURL.path)
        }
        let inventory = try ModelDirectory(old).entries()
        let index = first.appendingPathComponent("index.json")
        let bytes = try Data(contentsOf: index)
        let before = try free()
        let id: ModelID
        let empty: [String: ModelFileIdentity]
        let plan: ModelFileSpace
        do {
            let reader = try await ModelLibrary(stateDirectory: second, catalog: [entry])
            try await reader.configureRoot(at: new)
            empty = try ModelDirectory(new).entries()
            let matches = try await reader.inspectLocalCandidates(at: old, validatePrepared: nil)
            let choice = try #require(matches.first)
            try #require(matches.count == 1 && choice.supportsOriginal && choice.estimatedBytes == size)
            plan = try #require(await reader.localFileSpace(choice))
            id = try await reader.registerLocalFiles(choice, storage: .external, validatePrepared: nil)
            #expect(id != managed)
            try await reader.shutdown()
        }
        let reopened = try await ModelLibrary(stateDirectory: second, catalog: [entry])
        let state = await reopened.snapshot()
        let lease = try await reopened.acquire(id)
        #expect(lease.reference.directory.standardizedFileURL.path == original.standardizedFileURL.path)
        #expect(state.downloads.isEmpty && state.records.count == 1)
        #expect(state.records.first?.storage == .foreignLibrary)
        await reopened.release(lease)
        try await reopened.shutdown()
        #expect(try ModelDirectory(new).entries() == empty)
        #expect(try ModelDirectory(old).entries() == inventory)
        #expect(try Data(contentsOf: index) == bytes)
        let readerBytes = try Data(contentsOf: second.appendingPathComponent("index.json"))
        print("S12 pinned \(entry.revision) files \(entry.files.count) logical \(size) copyEstimate \(plan.additionalBytes) peak \(plan.requiredFreeBytes) referenceWeightBytes 0 freeBefore \(before) freeAfter \(try free()) indexes \(bytes.count) \(readerBytes.count)")
    }
}
