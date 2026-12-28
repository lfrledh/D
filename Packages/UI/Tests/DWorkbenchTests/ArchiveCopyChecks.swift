import Darwin
import Foundation
import Testing
@testable import DWorkbench

/// Offline archive exercise. The caller supplies independent scratch copies,
/// never an original project, workspace, installation or bookmark.
struct ArchiveCopyChecks {
    private struct Original: Decodable {
        let v: Int
        let original: String
        let assets: Int
        let expectedReadOnly: String?
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_ARCHIVE_COPIES"] != nil))
    func recoverStagedOriginals() async throws {
        let env = ProcessInfo.processInfo.environment
        let temp = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]), isDirectory: true)
        let name = try #require(env["D_TEST_ARCHIVE_COPIES"])
        try #require(name.range(of: #"^s5-copy[0-9]+$"#, options: .regularExpression) != nil)
        let copies = temp.appendingPathComponent(name, isDirectory: true)
        let decoder = JSONDecoder()
        let originals = try decoder.decode([String: Original].self,
            from: Data(contentsOf: copies.appendingPathComponent("scope.json")))
        try #require(!originals.isEmpty)
        for tag in originals.keys.sorted() {
            do {
                try #require(tag.range(of: #"^(personal|qa|bad)[0-9]+$"#, options: .regularExpression) != nil)
                let original = try #require(originals[tag])
                let source = copies.appendingPathComponent(tag + ".dproject")
                let dir = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: dir) }
                let root = dir.appendingPathComponent("isolated.dproject")
                try FileManager.default.copyItem(at: source, to: root)
                let live = root.appendingPathComponent("project.json")
                let before = try Data(contentsOf: live)
                try #require(AssetLocationFiles.hash(before) == original.original)
                let prior = try decoder.decode(ProjectManifest.self, from: before)
                try #require(prior.schemaVersion == original.v)
                let first = try await ProjectStore.open(at: root)
                let manifest = await first.snapshot()
                try #require(manifest.id == prior.id && manifest.schemaVersion == ProjectManifest.currentSchemaVersion)
                try #require(manifest.assets.count == original.assets)
                let workflow = try await first.workflowState()
                try #require(workflow.readOnlyCode == original.expectedReadOnly)
                try #require((workflow.archive == nil) == (original.expectedReadOnly != nil))
                if workflow.archive == nil {
                    let preserved = try #require(workflow.originalBytes)
                    let reason = try #require(workflow.readOnlyCode)
                    let pointer = try #require(manifest.workflowSnapshot)
                    let bytes = try Data(contentsOf: root.appendingPathComponent(pointer.relativePath))
                    try #require(AssetLocationFiles.hash(bytes) == pointer.sha256)
                    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    try #require(fd >= 0)
                    defer { Darwin.close(fd) }
                    let logical = try WorkflowHistory.read(bytes, in: fd)
                    try #require(logical.data == preserved)
                    print("read-only workflow \(tag) \(reason)")
                }
                let quick = try await first.quickCreationState()
                let chat = try await first.chatState()
                var previews = 0
                for asset in manifest.assets where asset.fileLocations == nil {
                    _ = try await first.readOnlyAsset(id: asset.id)
                    previews += 1
                }
                try await first.close()
                let after = try Data(contentsOf: live)
                let reopened = try await ProjectStore.open(at: root, migrationCheckpoint: { _ in
                    throw ProjectStoreError.externalModification
                })
                let second = await reopened.snapshot()
                try #require(second == manifest)
                let again = try await reopened.workflowState()
                try #require(workflow.readOnlyCode == again.readOnlyCode)
                try #require(workflow.originalBytes == again.originalBytes)
                try #require(workflow.archive?.runs == again.archive?.runs)
                if let pointer = manifest.workflowSnapshot {
                    let disk = try Data(contentsOf: root.appendingPathComponent(pointer.relativePath))
                    try #require(AssetLocationFiles.hash(disk) == pointer.sha256)
                }
                try await reopened.close()
                try #require(try Data(contentsOf: live) == after)
                if original.v != ProjectManifest.currentSchemaVersion {
                    let backup = root.appendingPathComponent("project.v\(original.v).backup.json")
                    let recovered = try Data(contentsOf: backup)
                    try #require(recovered == before)
                    let recovery = dir.appendingPathComponent("recovered.dproject")
                    try FileManager.default.copyItem(at: root, to: recovery)
                    try recovered.write(to: recovery.appendingPathComponent("project.json"), options: .atomic)
                    let chatName = "quick-chat.json"
                    let sourceChat = source.appendingPathComponent(chatName)
                    if FileManager.default.fileExists(atPath: sourceChat.path) {
                        let savedChat = root.appendingPathComponent("quick-chat.v\(original.v).backup.json")
                        let chatBytes = try Data(contentsOf: savedChat)
                        let originalChat = try Data(contentsOf: sourceChat)
                        try #require(chatBytes == originalChat)
                        try chatBytes.write(to: recovery.appendingPathComponent(chatName), options: .atomic)
                    }
                    let replica = try await ProjectStore.open(at: recovery)
                    let copy = await replica.snapshot()
                    try #require(copy.id == manifest.id && copy.documents == manifest.documents && copy.assets == manifest.assets)
                    let recoveredWorkflow = try await replica.workflowState()
                    try #require(recoveredWorkflow.readOnlyCode == workflow.readOnlyCode)
                    try #require(recoveredWorkflow.originalBytes == workflow.originalBytes)
                    try #require(recoveredWorkflow.archive?.runs == workflow.archive?.runs)
                    let restoredQuick = try await replica.quickCreationState()
                    let restoredChat = try await replica.chatState()
                    try #require(restoredQuick == quick)
                    try #require(restoredChat == chat)
                    for asset in copy.assets where asset.fileLocations == nil {
                        _ = try await replica.readOnlyAsset(id: asset.id)
                    }
                    try await replica.close()
                }
                try #require(try Data(contentsOf: source.appendingPathComponent("project.json")) == before)
                print("staged archive \(tag) v\(original.v) localPreviews \(previews) runs \(workflow.archive?.runs.count ?? -1)")
            } catch {
                Issue.record("Archive \(tag) stopped with \(String(describing: type(of: error)))")
            }
        }
    }
}
