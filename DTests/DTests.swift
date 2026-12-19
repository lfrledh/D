import CryptoKit
import Foundation
@testable import DWorkbench
import DInference
import DMLXBackend
import Testing
@testable import D

@MainActor
struct WorkbenchCloseTests {
    @Test func simultaneousWindowCloseAndQuitShareOneDecisionAndDrain() async {
        let prompt = SuspendedCloseDecision()
        let gate = CloseRequestGate { await prompt.decide() }
        let windowClose = Task { await gate.prepareToClose() }
        await prompt.waitUntilRequested()

        // The direct second request enters the gate before this queued answer is processed.
        Task { @MainActor in prompt.answer(true) }
        let quit = await gate.prepareToClose()
        let closed = await windowClose.value
        #expect(quit && closed)
        #expect(prompt.requestCount == 1)
    }

    @Test func choosingKeepEditingAllowsALaterCloseAttempt() async {
        var count = 0
        let gate = CloseRequestGate {
            count += 1
            return count == 2
        }
        #expect(await gate.prepareToClose() == false)
        #expect(await gate.prepareToClose() == true)
        #expect(count == 2)
    }
}

@MainActor
private final class SuspendedCloseDecision {
    private(set) var requestCount = 0
    private var answerContinuation: CheckedContinuation<Bool, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?

    func decide() async -> Bool {
        requestCount += 1
        return await withCheckedContinuation { continuation in
            answerContinuation = continuation
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilRequested() async {
        if answerContinuation != nil { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func answer(_ approved: Bool) {
        answerContinuation?.resume(returning: approved)
        answerContinuation = nil
    }
}


@MainActor
struct AudioDeploymentIsolationTests {
    @Test func musicEngineUsesAnIndependentBackendAndRejectsChangedDeployment() async throws {
        let fixture = try TinyBundledEngine(family: .mrt2Music)
        defer { fixture.remove() }
        let suite = "D.Tests.MusicDeployment." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let session = try await AppSessionFactory.makeSession(
            artifactDirectory: fixture.root.appendingPathComponent("tasks"),
            bundledMusicEngine: fixture.engine,
            audioAccessRoot: fixture.root.appendingPathComponent("access"))
        #expect(session.textBackendID != nil)
        #expect(session.audioBackendID == nil)
        #expect(session.musicBackendID == "mlx.audio.mrt2")
        try Data("changed".utf8).write(to: fixture.engine.providerScript)
        let validate = try #require(session.validateMusicModel)
        await #expect(throws: (any Error).self) { _ = try await validate(fixture.root.appendingPathComponent("missing-model")) }
        await session.shutdown()
    }

    @Test(arguments: ["provider/d_ltx_gemma3.py", "provider/Patches/ltx23-gemma3-streaming.json",
                      "provider/Patches/ltx23-gemma3-streaming.patch"])
    func externalVideoVerifiesGemma3BeforeUse(missing: String) throws {
        let fixture = try TinyBundledEngine(family: .externalVideo)
        defer { fixture.remove() }
        let resources = fixture.root.appendingPathComponent("Resources")
        let bundle = resources.appendingPathComponent("ExternalVideoEngine.dengine")
        let manifest = bundle.appendingPathComponent("engine.json")
        var header = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        let files = try #require(header["files"] as? [[String: Any]])
        header["files"] = files.filter { $0["path"] as? String != missing }
        try JSONSerialization.data(withJSONObject: header).write(to: manifest)
        try FileManager.default.removeItem(at: bundle.appendingPathComponent(missing))
        do {
            _ = try BundledAudioEngine.resolve(resourceDirectory: resources, family: .externalVideo)
            Issue.record("Incomplete video engine was accepted")
        } catch {
            #expect(error.localizedDescription.contains("required engine file is absent from engine.json: " + missing))
        }
    }

    @Test func groupedAndLegacyEnginesAreExplicitAndNeverAmbiguouslyChosen() throws {
        let fixture = try TinyBundledEngine()
        defer { fixture.remove() }
        let resources = fixture.root.appendingPathComponent("Resources")
        let original = resources.appendingPathComponent("AudioEngine.dengine")
        let grouped = resources.appendingPathComponent("Engines")
        try FileManager.default.createDirectory(at: grouped, withIntermediateDirectories: false)
        let moved = grouped.appendingPathComponent("AudioEngine.dengine")
        try FileManager.default.moveItem(at: original, to: moved)
        #expect(try BundledAudioEngine.resolve(resourceDirectory: resources)?.providerScript.path.hasPrefix(moved.path) == true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try BundledAudioEngine.resolve(resourceDirectory: resources) }
    }

    @Test func largeEngineStartupReadsEveryFileBeforeAccepting() async throws {
        let fixture = try TinyBundledEngine(family: .aceMusic, additionalFiles: 1024)
        defer { fixture.remove() }
        let resources = fixture.root.appendingPathComponent("Resources")
        let engine = try await BundledAudioEngine.resolveForStartup(resourceDirectory: resources, family: .aceMusic)
        #expect(engine?.providerScript == fixture.engine.providerScript)
        let path = resources.appendingPathComponent(BundledAudioEngine.Family.aceMusic.directory)
        for relative in ["vendor/r5-0", "vendor/r5-1023"] {
            let url = path.appendingPathComponent(relative)
            try Data("damaged".utf8).write(to: url)
            await #expect(throws: (any Error).self) {
                try await BundledAudioEngine.resolveForStartup(resourceDirectory: resources, family: .aceMusic)
            }
            try Data("fixture".utf8).write(to: url)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BundledAudioEngine.resolveForStartup(resourceDirectory: resources, family: .aceMusic)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func groupedEngineRootCannotBeASymlink() throws {
        let fixture = try TinyBundledEngine()
        defer { fixture.remove() }
        let resources = fixture.root.appendingPathComponent("Resources")
        try FileManager.default.createSymbolicLink(at: resources.appendingPathComponent("Engines"), withDestinationURL: resources)
        #expect(throws: (any Error).self) { try BundledAudioEngine.resolve(resourceDirectory: resources) }
    }

    @Test func audioBackendsAssembleWithoutLocalRightsAssertions() async throws {
        let audio = try TinyBundledEngine(), music = try TinyBundledEngine(family: .mrt2Music)
        defer { audio.remove(); music.remove() }
        let session = try await AppSessionFactory.makeSession(artifactDirectory: audio.root.appendingPathComponent("tasks"),
            bundledAudioEngine: audio.engine, bundledMusicEngine: music.engine,
            audioAccessRoot: audio.root.appendingPathComponent("access"))
        #expect(session.audioBackendID == "mlx.audio.sa3")
        #expect(session.musicBackendID == "mlx.audio.mrt2")
        #expect(session.validateAudioModel != nil && session.validateMusicModel != nil)
        await session.shutdown()
    }

    @Test func accessDirectoryFailureKeepsNonAudioSessionAvailable() async throws {
        let fixture = try TinyBundledEngine()
        defer { fixture.remove() }
        let availability = WorkbenchBootstrap.prepareAudioEngine(resolve: { fixture.engine },
            prepareAccess: { throw CocoaError(.fileWriteNoPermission) })
        #expect(availability.engine == nil)
        #expect(availability.issue?.code == "app.engine.audioUnavailable")
        let session = try await AppSessionFactory.makeSession(artifactDirectory: fixture.root.appendingPathComponent("tasks"),
            bundledAudioEngine: availability.engine)
        #expect(session.textBackendID != nil)
        #expect(session.audioBackendID == nil)
        await session.shutdown()
    }

    @Test(arguments: ["provider/d_ace_prepare.py", "provider/d_ace_ssd.py"])
    func incompleteACEPackageCannotOfferPreparation(missing: String) throws {
        let fixture = try TinyBundledEngine(family: .aceMusic)
        defer { fixture.remove() }
        let bundle = fixture.engine.providerScript.deletingLastPathComponent().deletingLastPathComponent()
        let url = bundle.appendingPathComponent("engine.json")
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let files = try #require(manifest["files"] as? [[String: Any]])
        try FileManager.default.removeItem(at: bundle.appendingPathComponent(missing))
        manifest["files"] = files.filter { ($0["path"] as? String) != missing }
        try JSONSerialization.data(withJSONObject: manifest).write(to: url, options: .atomic)
        do {
            _ = try BundledAudioEngine.resolve(resourceDirectory: bundle.deletingLastPathComponent(), family: .aceMusic)
            Issue.record("Incomplete ACE engine")
        } catch { #expect(String(describing: error).contains(missing)) }
    }

    @Test func changedPitchEngineDoesNotBlockOtherBackends() async throws {
        let fixture = try TinyBundledEngine(family: .pitch)
        defer { fixture.remove() }
        try fixture.engine.confirmUnchanged()
        try Data("changed".utf8).write(to: fixture.engine.providerScript)
        #expect(throws: (any Error).self) { try fixture.engine.confirmUnchanged() }
        let session = try await AppSessionFactory.makeSession(artifactDirectory: fixture.root.appendingPathComponent("tasks"),
            audioAccessRoot: fixture.root.appendingPathComponent("access"), bundledPitchEngine: fixture.engine)
        #expect(session.textBackendID != nil)
        #expect(session.pitchBackendID == nil)
        await session.shutdown()
    }

    @Test func engineChangedAfterStartupDoesNotPreventProjectSession() async throws {
        let fixture = try TinyBundledEngine()
        defer { fixture.remove() }
        try Data("changed".utf8).write(to: fixture.engine.providerScript)
        #expect(throws: (any Error).self) { try fixture.engine.confirmUnchanged() }
        let suite = "D.Tests.AudioDeployment." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let session = try await AppSessionFactory.makeSession(artifactDirectory: fixture.root.appendingPathComponent("tasks"),
            bundledAudioEngine: fixture.engine,
            audioAccessRoot: fixture.root.appendingPathComponent("access"))
        #expect(session.textBackendID != nil)
        #expect(session.audioBackendID != nil)
        // The bundled engine remains rejected at audio admission, before model reads.
        let validate = try #require(session.validateAudioModel)
        await #expect(throws: (any Error).self) { _ = try await validate(fixture.root.appendingPathComponent("missing-model")) }
        await session.shutdown()
    }
}

private struct TinyBundledEngine {
    let root: URL
    let engine: BundledAudioEngine
    init(family: BundledAudioEngine.Family = .stableAudio, additionalFiles: Int = 0) throws {
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        root = base.appendingPathComponent("D-audio-deployment-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tasks"), withIntermediateDirectories: true)
        let resources = root.appendingPathComponent("Resources")
        let music = family == .mrt2Music
        let bundle = resources.appendingPathComponent(family.directory)
        let provider = family.script
        let files = (family == .pitch || family == .aceMusic) ? family.required : family == .externalVideo ? [
            "python/bin/python3", "provider/app_video_driver.py", "provider/d_audio_access.py",
            "model-manifests/h3-fl2va-bf16.json", "native/h3", "native/h3_shaders.metal", "native/ffmpeg", "native/ffprobe",
            "provider/Resources/h3-fl2va-bf16.json", "provider/Resources/ltx23-bf16.json", "provider/Resources/ltx23-q8-test.json",
            "provider/Resources/ltx25-bf16.json", "model-manifests/ltx25-bf16.json",
            "provider/Patches/ltx25-gemma4-streaming.json", "provider/Patches/ltx25-gemma4-streaming.patch",
            "provider/d_ltx_gemma3.py", "provider/Patches/ltx23-gemma3-streaming.json", "provider/Patches/ltx23-gemma3-streaming.patch"
        ] : music
            ? ["python/bin/python3", provider, "provider/d_audio_contract.py", "provider/d_audio_access.py",
               "provider/d_audio_mrt2_contract.py", "provider/d_mrt2_export.py", "model-manifests/mrt2-small.json", "vendor/example"]
            : ["python/bin/python3", provider, "provider/d_audio_contract.py", "provider/d_audio_sa3.py",
               "provider/d_audio_access.py", "model-manifests/sm-music.json", "vendor/example"]
        let bytes = Data("fixture".utf8)
        var records: [[String: Any]] = []
        for path in files + (0..<additionalFiles).map({ "vendor/r5-\($0)" }) {
            let url = bundle.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: path == "python/bin/python3" ? 0o755 : 0o644], ofItemAtPath: url.path)
            records.append(["path": path, "sizeBytes": bytes.count,
                            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                            "executable": path == "python/bin/python3"])
        }
        let manifest: [String: Any] = ["schemaVersion": 1, "kind": family.kind, "pythonABI": "3.12",
            "pythonExecutable": "python/bin/python3", "providerScript": provider,
            "vendorDirectory": family.vendor, "modelManifestsDirectory": "model-manifests", "files": records]
        try JSONSerialization.data(withJSONObject: manifest).write(to: bundle.appendingPathComponent("engine.json"))
        let resolved = try BundledAudioEngine.resolve(resourceDirectory: resources, family: family)
        engine = try #require(resolved)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

struct OptionalModelIsolationTests {
    private enum TextEngine: SignedTextModule {
        static let backendID = "test.text.engine"
        static let version = "1"
        static func accepts(_ spec: CompiledTextRegistration) -> Bool { spec.precision == "F32" }
        static func install(registrations: [CompiledTextRegistration], artifactDirectory: URL) throws -> ModuleInstallation {
            #expect(registrations.map(\.id) == ["good"])
            throw CancellationError()
        }
    }

    @Test func textModulesRequireExactFactoryAndIsolateBadSiblings() throws {
        func module(_ id: String, _ precision: String = "F32") -> CompiledTextRegistration {
            .init(id: id, repository: "test/local", revision: id, title: id, backendID: TextEngine.backendID,
                  version: "1", operation: "d.model.fixture", device: "CPU", precision: precision, offered: true,
                  maximumPromptTokens: 96, maximumOutputTokens: 32, contextTokens: 128,
                  defaultInput: 72, defaultOutput: 16, temperature: 0.6, topP: 1,
                  orderedMessages: false, rewrite: false, layered: false)
        }
        for factories: [any SignedTextModule.Type] in [[], [TextEngine.self, TextEngine.self]] {
            var errors = [String]()
            let skipped = try AppModelModules.availableText([module("good")], from: factories,
                reserved: [], artifactDirectory: FileManager.default.temporaryDirectory) { id, _ in errors.append(id) }
            #expect(skipped.isEmpty && errors == [TextEngine.backendID])
        }
        var errors = [String]()
        #expect(throws: CancellationError.self) {
            _ = try AppModelModules.availableText([module("bad", "Q4"), module("good")],
                from: [TextEngine.self], reserved: [], artifactDirectory: FileManager.default.temporaryDirectory) {
                    id, _ in errors.append(id)
                }
        }
        #expect(errors == [TextEngine.backendID])
    }

    private enum Incompatible: SignedImageModule {
        static let backendID = "test.unavailable"
        static let version = "1"
        static func accepts(_ spec: CompiledImageRegistration) -> Bool { spec.precision == "F32" }
        static func install(registrations: [CompiledImageRegistration], artifactDirectory: URL) throws -> ModuleInstallation {
            Issue.record("Incompatible adapter was installed")
            throw CancellationError()
        }
    }

    private enum SharedEngine: SignedImageModule {
        static let backendID = "test.shared"
        static let version = "1"
        static func accepts(_ spec: CompiledImageRegistration) -> Bool { spec.precision == "F32" }
        static func install(registrations: [CompiledImageRegistration], artifactDirectory: URL) throws -> ModuleInstallation {
            #expect(registrations.map(\.id) == ["good"])
            throw CancellationError() // Stop before allocating an engine.
        }
    }

    @Test func oneMalformedSiblingDoesNotSuppressAnAcceptedModel() {
        func row(_ id: String, _ precision: String) -> CompiledImageRegistration {
            .init(id: id, repository: "test/local", revision: id, title: id, backendID: SharedEngine.backendID,
                  version: "1", recipe: "recipe", operation: "d.image.generate", device: "CPU",
                  precision: precision, offered: true)
        }
        var rejected = [String]()
        #expect(throws: CancellationError.self) {
            _ = try AppModelModules.available([row("bad", "Q8"), row("good", "F32")],
                from: [SharedEngine.self], reserved: [], artifactDirectory: FileManager.default.temporaryDirectory) {
                    key, _ in rejected.append(key)
                }
        }
        #expect(rejected == [SharedEngine.backendID])
    }

    @Test func missingAndIncompatibleFactoriesRejectOnlyTheirOwnRegistrations() throws {
        let invalid = CompiledImageRegistration(id: "wrong", repository: "test/local", revision: "a",
            title: "sample", backendID: Incompatible.backendID, version: "1", recipe: "recipe",
            operation: "d.image.generate", device: "CPU", precision: "F16", offered: true)
        let root = FileManager.default.temporaryDirectory
        for factories: [any SignedImageModule.Type] in [[], [Incompatible.self], [Incompatible.self, Incompatible.self]] {
            var rejected = [String]()
            let available = try AppModelModules.available([invalid], from: factories, reserved: [], artifactDirectory: root) {
                key, _ in rejected.append(key)
            }
            #expect(available.isEmpty && rejected == [invalid.backendID])
            #expect(throws: InferenceFailure.self) {
                _ = try AppModelModules.install([invalid], from: factories, reserved: [], artifactDirectory: root)
            }
        }
    }
}
