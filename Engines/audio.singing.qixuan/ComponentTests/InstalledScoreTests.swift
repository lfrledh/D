import DCore
import DInference
import DRuntime
@testable import DAdapterSingingEngine
@testable import DMLXBackend
import Foundation
import XCTest

final class InstalledScoreTests: XCTestCase {
    /// Opt-in only. The parent fixture provisions a clean test workspace and
    /// a pinned copy of both components, never a user's model library.
    func testPackagedVoiceProjection() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let enginePath = environment["D_TEST_SCORE_ENGINE"],
              let scratch = environment["D_TEST_SCORE_WORK"],
              let modelPath = environment["D_TEST_SCORE_FIXTURE"],
              let device = environment["D_TEST_SCORE_DEVICE"] else {
            throw XCTSkip("Requires isolated installed score fixtures")
        }
        let directory = URL(fileURLWithPath: scratch, isDirectory: true)
        let tasks = directory.appendingPathComponent("Tasks", isDirectory: true)
        let access = directory.appendingPathComponent("Access", isDirectory: true)
        for folder in [tasks, access] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let id = UUID()
        let model = ModelReference(directory: URL(fileURLWithPath: modelPath, isDirectory: true),
                                   revision: SingingBackendConfiguration.bankArchiveSHA256, installationID: UUID())
        let root = URL(fileURLWithPath: enginePath, isDirectory: true)
        let package = try XCTUnwrap(SingingEngine.package)
        // Only the ordinary app checks the complete signed engine inventory.
        // This host isolates execution and checks its verified package index.
        let index = try SingingSealedFile.capture(root.appendingPathComponent("engine.json"),
            label: "Score resource index", maximumBytes: nil, cancellable: true)
        let resources = EngineResources(package: package, pythonExecutable: root.appendingPathComponent("python/bin/python3"),
            providerScript: root.appendingPathComponent(package.script), vendorDirectory: root.appendingPathComponent(package.vendor),
            modelManifest: root.appendingPathComponent(package.model), accessRoot: access, preparationScript: nil,
            tool: { _ in nil }, confirmUnchanged: { try index.confirmUnchanged(cancellable: true) })
        let budget: UInt64 = 8 * 1024 * 1024 * 1024
        let adapter = InstalledScoreEngine(resources, root: tasks)
        let backend = try NativeEngineHost(implementation: adapter, id: SingingEngine.engineID, directory: tasks, mode: .subprocess,
                                            defaultBudget: budget) { _, _ in throw InferenceFailure.invalidRequest("Unexpected form") }
        let declaration = try XCTUnwrap(backend.declarations.first)
        let destination = tasks.appendingPathComponent((id.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
        var grid = try XCTUnwrap(declaration.initialMelody)
        if let lyrics = environment["D_TEST_SCORE_LYRICS"] {
            grid.updateLyrics(lyrics)
            grid.rows[1].pitch = "F4"
            grid.rows[2].pitch = "65"
        }
        let bytes = try JSONEncoder().encode(grid)
        let call = try declaration.invocation(for: .music, inputs: ["notes": [.text(String(decoding: bytes, as: UTF8.self))]],
            parameters: ["device": .text(device)], outputDirectory: destination)
        let request = try InferenceRequest.freeze(id: id, model: model, input: .declared(call), memoryBudgetBytes: budget)
        do {
            var invalid = grid
            let first = try XCTUnwrap(invalid.rows.firstIndex { !$0.rest && !$0.tie })
            invalid.rows[first].pinyin = "zzzz"
            let wrongID = UUID()
            let staging = tasks.appendingPathComponent((wrongID.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
            let badBytes = try JSONEncoder().encode(invalid)
            let badCall = try declaration.invocation(for: .music,
                inputs: ["notes": [.text(String(decoding: badBytes, as: UTF8.self))]],
                parameters: ["device": .text(device)], outputDirectory: staging)
            let bad = try InferenceRequest.freeze(id: wrongID, model: model, input: .declared(badCall), memoryBudgetBytes: budget)
            do {
                _ = try await backend.estimate(bad)
                XCTFail("Unlisted pinyin accepted")
            } catch InferenceFailure.invalidRequest(_, let code, _) {
                XCTAssertEqual(code, "melody.reading")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
            let estimate = try await backend.estimate(request)
            XCTAssertLessThanOrEqual(estimate.peakBytes, budget)
            let result = try await backend.execute(request) { _ in }
            await backend.release()
            XCTAssertEqual(result.artifacts.count, 1)
            XCTAssertEqual(result.artifacts.first?.url, destination.appendingPathComponent("job/output.wav"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("job/result.json").path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: access.path).isEmpty)
        } catch {
            await backend.release()
            throw error
        }
    }
}
