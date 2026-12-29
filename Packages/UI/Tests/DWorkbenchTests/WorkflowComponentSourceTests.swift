import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Independent component roots", .serialized)
struct WorkflowComponentSourceTests {
    @Test func declaredFolders() throws {
        let catalog = try ModelCatalog.entries()
        let row = try #require(catalog.first { $0.id == "qixuan-2.7.0-bigvgan" })
        #expect(row.componentPages.compactMap(\.host) == ["github.com", "huggingface.co"])
        #expect(row.componentPages.map(\.absoluteString) == [
            "https://github.com/yqzhishen/qixuan-diffsinger/releases/tag/v2.7.0",
            "https://huggingface.co/nvidia/bigvgan_v2_44khz_128band_512x/tree/95a9d1dcb12906c03edd938d77b9333d6ded7dfb"
        ])
        #expect(!row.transferable)
        for rejected in ["file:///tmp/a/b", "http://github.com/a/b/c", "https://user@github.com/a/b/c",
                         "https://github.com.example.org/a/b/c", "https://github.com/a/b/../c",
                         "https://github.com/a/b/c?redirect=example.org"] {
            #expect(EngineDeclaration.Display.componentURL(rejected) == nil)
        }
        let spec = try #require(row.installationDeclaration)
        let json = try JSONEncoder().encode(spec)
        let encoded = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        for invalid in [[], ["bank", "bank"], ["bank", "missing"], ["bank", "../vocoder"]] {
            var fixture = encoded
            var engine = try #require(fixture["engine"] as? [String: Any])
            var config = try #require(engine["config"] as? [String: Any])
            config["componentDirectories"] = invalid
            engine["config"] = config
            fixture["engine"] = engine
            let bad = try JSONDecoder().decode(EngineDeclaration.self, from: JSONSerialization.data(withJSONObject: fixture))
            #expect(bad.componentDirectories == nil)
            do {
                try bad.validate(engines: [bad.engine.id: bad.engine.minVersion], keys: [])
                Issue.record("Accepted invalid component directories")
            } catch InferenceFailure.invalidRequest(let message, _, _) {
                #expect(message.contains("component directories"))
            }
        }
        let names = try #require(ModelLibrary.componentNames(row))
        let left = ModelLibrary.componentFiles(row, prefix: names.0 + "/")
        let right = ModelLibrary.componentFiles(row, prefix: names.1 + "/")
        #expect(!left.isEmpty && right.count == 3)
        #expect(left.count + right.count == row.files.count)
        #expect(Set(right.map(\.path)) == ["bigvgan_generator.pt", "config.json", "LICENSE"])
        #expect(catalog.filter { $0.installationDeclaration?.localArchive != true }
            .allSatisfy { ModelLibrary.componentNames($0) == nil })
    }

    /// Only opt in with a complete, disposable copy. Rename only the test's
    /// second copy, never the fixture location supplied by the caller.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_SCORE_COMPONENTS"] != nil))
    func materializeBothAndReopenOffline() async throws {
        let env = ProcessInfo.processInfo.environment
        let base = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]), isDirectory: true)
        let fixture = URL(fileURLWithPath: try #require(env["D_TEST_SCORE_COMPONENTS"]), isDirectory: true)
        let fm = FileManager.default
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("State", isDirectory: true)
        let destination = root.appendingPathComponent("Library", isDirectory: true)
        let inputs = root.appendingPathComponent("Inputs", isDirectory: true)
        for location in [state, destination, inputs] {
            try fm.createDirectory(at: location, withIntermediateDirectories: false)
        }
        let bank = inputs.appendingPathComponent("voice", isDirectory: true)
        let companion = inputs.appendingPathComponent("generator", isDirectory: true)
        try fm.copyItem(at: fixture.appendingPathComponent("bank"), to: bank)
        try fm.copyItem(at: fixture.appendingPathComponent("vocoder"), to: companion)
        let entry = try #require(try ModelCatalog.entries().first { $0.id == "qixuan-2.7.0-bigvgan" })
        var service: ModelLibrary! = try await ModelLibrary(stateDirectory: state)
        try await service.configureRoot(at: destination)
        let intact = try await service.inspectLocalFiles(at: fixture, catalogID: entry.id, validatePrepared: nil)
        #expect(intact.supportsOriginal && !intact.requiresComponent)
        let choices = try await service.inspectLocalCandidates(at: bank, validatePrepared: nil)
        let partial = try #require(choices.first)
        #expect(partial.needsComponent && !partial.supportsOriginal)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await service.registerLocalFiles(partial, storage: .managed, validatePrepared: nil)
        }
        await #expect(throws: (any Error).self) {
            _ = try await service.selectCompanion(partial, at: bank)
        }
        let reserved = inputs.appendingPathComponent(".d-model-library", isDirectory: true)
        try fm.moveItem(at: companion, to: reserved)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await service.selectCompanion(partial, at: reserved)
        }
        try fm.moveItem(at: reserved, to: companion)
        let ready = try await service.selectCompanion(partial, at: companion)
        #expect(!ready.needsComponent && !ready.supportsOriginal)
        await #expect(throws: (any Error).self) {
            _ = try await service.registerLocalFiles(ready, storage: .external, validatePrepared: nil)
        }
        let before = try await service.localFileSpace(ready)
        #expect(before?.additionalBytes == entry.totalBytes)
        let identifier = try await service.registerLocalFiles(ready, storage: .managed, validatePrepared: nil)
        let repeatSpace = try await service.localFileSpace(ready)
        #expect(repeatSpace?.additionalBytes == 0)
        let reused = try await service.registerLocalFiles(ready, storage: .managed, validatePrepared: nil)
        #expect(reused == identifier)
        service = nil
        try fm.moveItem(at: inputs, to: root.appendingPathComponent("Unavailable", isDirectory: true))
        let reopened = try await ModelLibrary(stateDirectory: state)
        let installed = try await reopened.resolve(identifier)
        #expect(installed.directory.path.hasPrefix(destination.path + "/"))
        let result = try ModelDirectory(installed.directory)
        _ = try result.verifyRequired(entry.files)
    }
}
