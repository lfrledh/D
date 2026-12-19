import DInference
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

@Suite("Atomic export with a single-file destination grant")
struct ProjectExportTests {
    @Test(arguments: [false, true]) func r5ExportNameCollision(directory: Bool) async throws {
        try await withExport { fixture, store, _, _ in
            let id = UUID(), name = "target-\(id.uuidString).dexport"
            let existing = fixture.directory.appendingPathComponent(name)
            if directory {
                try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
            } else { try Data([7]).write(to: existing) }
            await #expect(throws: ProjectStoreError.alreadyExists(name)) {
                _ = try await store.exportWorkflowDatum(.text("work"), format: "auto", name: "target",
                                                         exportID: id, directory: fixture.directory)
            }
            if directory { #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path).isEmpty) }
            else { #expect(try Data(contentsOf: existing) == Data([7])) }
        }
    }

    private enum Interrupted: Error { case atCheckpoint }

    @Test func r5PublishedDirectorySyncFailureRetainsFileAndBlocksOverwrite() async throws {
        try await withExport { fixture, store, asset, original in
            let destination = fixture.directory.appendingPathComponent("sync.png")
            let parent = try ProjectFiles.openDirectory(fixture.directory)
            defer { Darwin.close(parent) }
            // Only after the real rename, replace this test's own descriptor with a
            // pipe. fsync must fail without a close/reuse race or a disconnected disk.
            var ends = [Int32](repeating: -1, count: 2)
            let pipeStatus = Darwin.pipe(&ends)
            try #require(pipeStatus == 0)
            defer { Darwin.close(ends[0]); Darwin.close(ends[1]) }
            let reader = ends[0]
            let winner = Data("published before sync failure".utf8)
            // Interleave two real exclusive publishers. The winner reports uncertain
            // durability. The already-staged loser must still see an exact conflict.
            await #expect(throws: ProjectStoreError.alreadyExists(destination.path)) {
                try await store.export(assetID: asset.id, to: destination, checkpoint: { point in
                    guard case .contentDurable = point else { return }
                    do {
                        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: { inner in
                            if case .published(let url) = inner {
                                try #require(try Data(contentsOf: url) == winner)
                                try #require(Darwin.dup2(reader, parent) == parent)
                            }
                        }) { fd in
                            try winner.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                        }
                        Issue.record("A pipe cannot confirm directory durability")
                    } catch let error as ProjectStoreError {
                        #expect(error.presentation.code == "project.failure.exportPublishedDirectorySyncUnconfirmed")
                    }
                })
            }
            #expect(try Data(contentsOf: destination) == winner)
            await #expect(throws: ProjectStoreError.alreadyExists(destination.path)) {
                try await store.export(assetID: asset.id, to: destination)
            }
            #expect(try Data(contentsOf: destination) == winner)
            #expect(try Data(contentsOf: await store.assetURL(for: asset)) == original)
        }
    }

    @Test func racingDestinationIsPreservedAndSystemStagingIsCleaned() async throws {
        try await withExport { fixture, store, asset, original in
            let destination = fixture.directory.appendingPathComponent("race.png")
            let competingBytes = Data("The other writer's original".utf8)
            let staging = Mutex<URL?>(nil)
            await #expect(throws: ProjectStoreError.alreadyExists(destination.path)) {
                try await store.export(assetID: asset.id, to: destination, checkpoint: { point in
                    if case .contentDurable(let temporary) = point {
                        #expect(temporary.deletingLastPathComponent() != destination.deletingLastPathComponent())
                        #expect(try Data(contentsOf: temporary) == original)
                        staging.withLock { $0 = temporary }
                        try competingBytes.write(to: destination, options: .withoutOverwriting)
                    }
                })
            }
            #expect(try Data(contentsOf: destination) == competingBytes)
            #expect(try Data(contentsOf: await store.assetURL(for: asset)) == original)
            let temporary = try #require(staging.withLock { $0 })
            #expect(!FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
        }
    }

    @Test func actualPublishPermissionFailureDoesNotLeaveAnIncompleteTarget() async throws {
        try await withExport { fixture, store, asset, original in
            let folder = fixture.directory.appendingPathComponent("Output")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            let destination = folder.appendingPathComponent("failed.png")
            let staging = Mutex<URL?>(nil)
            await #expect(throws: ProjectStoreError.self) {
                try await store.export(assetID: asset.id, to: destination, checkpoint: { point in
                    if case .contentDurable(let temporary) = point {
                        staging.withLock { $0 = temporary }
                        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
                    }
                })
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(try Data(contentsOf: await store.assetURL(for: asset)) == original)
            let temporary = try #require(staging.withLock { $0 })
            #expect(!FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try await store.export(assetID: asset.id, to: destination)
            #expect(try Data(contentsOf: destination) == original)
        }
    }

    @Test(arguments: [false, true])
    func interruptionNeverDeletesPublishedOutput(afterPublication: Bool) async throws {
        try await withExport { fixture, store, asset, original in
            let destination = fixture.directory.appendingPathComponent("interrupted.png")
            let staging = Mutex<URL?>(nil)
            await #expect(throws: Interrupted.self) {
                try await store.export(assetID: asset.id, to: destination, checkpoint: { point in
                    switch point {
                    case .contentDurable(let temporary):
                        staging.withLock { $0 = temporary }
                        if !afterPublication { throw Interrupted.atCheckpoint }
                    case .published:
                        if afterPublication { throw Interrupted.atCheckpoint }
                    }
                })
            }
            if afterPublication { #expect(try Data(contentsOf: destination) == original) }
            else { #expect(!FileManager.default.fileExists(atPath: destination.path)) }
            #expect(try Data(contentsOf: await store.assetURL(for: asset)) == original)
            let temporary = try #require(staging.withLock { $0 })
            #expect(!FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
        }
    }

    @Test func exportNeverFollowsDestinationOrAncestorSymlinks() async throws {
        try await withExport { fixture, store, asset, _ in
            let original = fixture.directory.appendingPathComponent("outside.txt")
            let bytes = Data("Keep original bytes".utf8)
            try bytes.write(to: original)
            let alias = fixture.directory.appendingPathComponent("alias.png")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
            await #expect(throws: ProjectStoreError.self) { try await store.export(assetID: asset.id, to: alias) }
            #expect(try Data(contentsOf: original) == bytes)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path) == original.path)
            let directoryAlias = fixture.directory.appendingPathComponent("directory-alias")
            try FileManager.default.createSymbolicLink(at: directoryAlias, withDestinationURL: fixture.directory)
            await #expect(throws: ProjectStoreError.self) {
                try await store.export(assetID: asset.id, to: directoryAlias.appendingPathComponent("escaped.png"))
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("escaped.png").path))
        }
    }

    private func withExport(_ body: @Sendable (ProjectFixture, ProjectStore, ProjectAsset, Data) async throws -> Void) async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "导出验证")
            let request = fixture.request()
            _ = try await store.enqueue(request: request)
            let image = try fixture.publishPNG(jobID: request.id)
            let manifest = try await store.complete(id: request.id, result: .init(artifacts: [.init(url: image, mediaType: "image/png")]))
            let asset = try #require(manifest.assets.first)
            try await body(fixture, store, asset, Data(contentsOf: image))
            #expect(await store.snapshot() == manifest)
            try await store.close()
        }
    }
}
