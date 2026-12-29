@testable import DAdapterPackVideoEngine
import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite("External video publication and terminal ownership (CPU fixtures)", .serialized)
struct ExternalVideoBackendTests {
    @Test func ltxUsesOriginalBytesForEverySolidColor() throws {
        let colors: [[UInt8]] = [[255,255,255], [255,255,0], [0,255,255], [0,255,0],
                                 [255,0,255], [255,0,0], [0,0,255], [0,0,0], [60,103,126]]
        for rgb in colors {
            let png = try ImagePNG.encode(rgb: Array(repeating: rgb, count: 64 * 64).flatMap { $0 },
                                          width: 64, height: 64)
            let result = try VideoConditioning.prepare(png, h3: false, cover: false, width: 256, height: 256)
            #expect(result == png)
            let h3 = try VideoConditioning.prepare(png, h3: true, cover: false, width: 64, height: 64)
            #expect(h3.count == 64 * 64 * 3)
            #expect(Array(h3.prefix(3)) == rgb)
        }
    }

    private actor Events {
        var values: [InferenceOutput] = []
        func append(_ value: InferenceOutput) { values.append(value) }
    }

    @Test func orderedProgressSurvivesFullLogPipesAndRejectsUntrustedCounts() async throws {
        for mode in ["steps", "wrong-total", "truncated", "symlink"] {
            let fixture = try Fixture(), backend = try fixture.backend(mode: mode, access: true)
            defer { fixture.sparseFiles.discard() }
            let events = Events()
            let result = try await backend.execute(fixture.request()) { await events.append($0) }
            await backend.release()
            let artifact = try #require(result.artifacts.first)
            var expected: [InferenceOutput] = [.videoPhase(.loading)]
            if mode == "steps" || mode == "truncated" { expected.append(.progress(completed: 1, total: 2)) }
            if mode == "steps" { expected += [.progress(completed: 2, total: 2), .videoPhase(.decoding)] }
            expected += [.videoPhase(.writing), .artifact(artifact)]
            #expect(await events.values == expected)
            if mode == "symlink" {
                let link = artifact.url.deletingLastPathComponent().appendingPathComponent("progress.v1")
                #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
            }
        }
    }

    @Test func failedStepConsumerStillDrainsBeforeReleasingCompute() async throws {
        let fixture = try Fixture(), backend = try fixture.backend(mode: "steps-wait")
        defer { fixture.sparseFiles.discard() }
        do {
            _ = try await backend.execute(fixture.request()) { event in
                if case .progress = event { throw CancellationError() }
            }
            Issue.record("Should have stopped on the step event")
        } catch is CancellationError {}
        await backend.release()
        let next = try fixture.backend(mode: "success")
        _ = try await next.execute(fixture.request()) { _ in }
        await next.release()
    }

    @Test func planRejectsEmptyComponentsAndChangedWeightsBeforeExecution() async throws {
        var fixture = try Fixture(empty: true)
        let backend = try fixture.backend(mode: "success")
        defer { fixture.sparseFiles.discard() }
        let request = fixture.request()
        await #expect(throws: (any Error).self) { _ = try await backend.lowMemoryPlans(for: request) }
        for component in ["model", "text_encoder"] {
            try Data("fixed fixture weights".utf8).write(to: fixture.model.appendingPathComponent(component + "/weights.safetensors"))
        }
        await #expect(throws: (any Error).self) { _ = try await backend.lowMemoryPlans(for: request) }
        try fixture.populate()
        let plan = try #require(try await backend.lowMemoryPlans(for: request).first)
        try await backend.validate(plan, for: request)
        guard case .video(let original) = request.input, case .video(let selected) = plan.request.input else { Issue.record("Expected video"); return }
        #expect(original == selected) // Fixture already explicitly selects streaming; guidance/seed remain intact.
        let file = fixture.model.appendingPathComponent("model/weights.safetensors")
        let held = fixture.root.appendingPathComponent("held.safetensors")
        try FileManager.default.moveItem(at: file, to: held)
        try Data(contentsOf: held).write(to: file)
        await #expect(throws: (any Error).self) { try await backend.validate(plan, for: request) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: held)
        await #expect(throws: (any Error).self) { _ = try await backend.lowMemoryPlans(for: request) }
    }

    @Test func ltx23StreamingStagesFitDefaultBudgetWithoutAdmittingWholeTower() async throws {
        for profile in [ExternalVideoExecutionProfile.ltx23BF16Full, .ltx23Q8GemmaQ4] {
            let fixture = try Fixture(profile: profile), backend = try fixture.backend(mode: "success")
            defer { fixture.sparseFiles.discard() }
            let request = fixture.request()
            let streaming = try await backend.estimate(request)
            // Covers the measured 1024-token BF16 stage with planning headroom.
            #expect(streaming.peakBytes > 8_075_320_348)
            #expect(streaming.peakBytes < 12 * 1_073_741_824)
            let resident = try await backend.estimate(fixture.request(streamWeights: false))
            #expect(resident.peakBytes > 12 * 1_073_741_824)
            #expect(resident.peakBytes > streaming.peakBytes)
        }
    }
    @Test func rawIntegrityAndPublicationAreIndependentOfTheProvider() async throws {
        for mode in ["old-result", "bad-hash", "wrong-rate", "missing-pcm", "alias", "existing"] {
            let fixture = try Fixture()
            defer { fixture.sparseFiles.discard() }
            let backend = try fixture.backend(mode: mode)
            await #expect(throws: (any Error).self) {
                _ = try await backend.execute(fixture.request()) { event in
                    switch event {
                    case .videoPhase, .progress: break
                    default: Issue.record("Unexpected publication")
                    }
                }
            }
            await backend.release()
            let runs = try FileManager.default.contentsOfDirectory(at: fixture.outputs, includingPropertiesForKeys: nil)
            let run = try #require(runs.first)
            let output = run.appendingPathComponent("output.mp4")
            if mode == "existing" {
                #expect(try Data(contentsOf: output) == Data("original".utf8))
            } else {
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
            #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("audio.pcm").path))
            if mode != "alias" {
                #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("frames.rgb").path))
            }
        }
    }

    @Test func successSurvivesReleaseAndAnotherExecution() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let backend = try fixture.backend(mode: "success")
        for _ in 0..<2 {
            let request = fixture.request()
            let result = try await backend.execute(request) { _ in }
            await backend.release()
            let file = try #require(result.artifacts.first?.url)
            #expect(file.lastPathComponent == "output.mp4")
            let bytes = try Data(contentsOf: file)
            #expect(bytes.count > 0)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(result.metadata["sha256"] == digest)
            let run = file.deletingLastPathComponent()
            #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("frames.rgb").path))
            #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("audio.pcm").path))
            let report = try #require(result.metadata["mediaRecordPath"])
            #expect(report == run.appendingPathComponent("inspection.json").path)
            #expect(result.metadata["recordPath"] == run.appendingPathComponent("result.json").path)
            let inspection = try JSONDecoder().decode(VideoMediaInspection.self,
                from: Data(contentsOf: URL(fileURLWithPath: report)))
            #expect(inspection.sha256 == digest && inspection.frameCount == 9)
        }
    }

    @Test func changedFrozenInputWinsOverNonzeroExitAndReleases() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let backend = try fixture.backend(mode: "mutate-input")
        do {
            _ = try await backend.execute(fixture.request()) { event in
                    switch event {
                    case .videoPhase, .progress: break
                    default: Issue.record("No result after input mutation")
                    }
                }
            Issue.record("Expected protected input failure")
        } catch InferenceFailure.inputIntegrityChanged { }
        catch { Issue.record("Wrong error: \(error)") }
        await backend.release()
        let token = UUID(); try await MLXExecutionLease.shared.acquire(token)
        await MLXExecutionLease.shared.relinquish(token)
    }

    @Test func bootstrapRemainderReportsFailureWithoutPoisoningComputeLease() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let backend = try fixture.backend(mode: "bootstrap-remainder", access: true)
        do {
            _ = try await backend.execute(fixture.request()) { event in
                    switch event {
                    case .videoPhase, .progress: break
                    default: Issue.record("Cleanup failure must precede publication")
                    }
                }
            Issue.record("Expected bootstrap cleanup failure")
        } catch InferenceFailure.backendFailed { }
        catch { Issue.record("Wrong error: \(error)") }
        await backend.release()
        let directories = try FileManager.default.contentsOfDirectory(at: fixture.access, includingPropertiesForKeys: nil)
        try #require(directories.count == 1)
        #expect(FileManager.default.fileExists(atPath: directories[0].appendingPathComponent("unknown-marker").path))
        let next = try fixture.backend(mode: "success")
        _ = try await next.execute(fixture.request()) { _ in }
        await next.release()
    }

    @Test func incomplete25PackCannotBecomeReady() async throws {
        let fixture = try Fixture(profile: .ltx25BF16Full, empty: true)
        defer { fixture.sparseFiles.discard() }
        let backend = try fixture.backend(mode: "success")
        do {
            _ = try await backend.validateModel(at: fixture.model)
            Issue.record("A manifest without the fixed LTX 2.5 resources must fail registration")
        } catch let InferenceFailure.invalidRequest(message, _, _) {
            let spec = try #require(backend.declarations.first)
            #expect(spec.executionRevision == fixture.profile.modelIdentity)
            let missing = try #require(spec.files.first)
            #expect(message.contains(spec.display.name + " component " + missing.path + ":"))
        }
    }

    @Test func firstFrameIsFrozenIndependentlyAndKeepsSourceProvenance() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let frame = try fixture.frame()
        let backend = try fixture.backend(mode: "success")
        let result = try await backend.execute(fixture.request(firstFrame: frame)) { _ in }
        await backend.release()
        #expect(result.metadata["firstFrameSHA256"] == frame.contentSHA256)
        #expect(result.metadata["firstFrameSourceURL"] == frame.url.absoluteString)
        let record = try #require(result.metadata["recordPath"])
        let run = URL(fileURLWithPath: record).deletingLastPathComponent()
        let frozen = run.appendingPathComponent("first-frame.png")
        var originalStat = stat(), frozenStat = stat()
        #expect(lstat(frame.url.path, &originalStat) == 0 && lstat(frozen.path, &frozenStat) == 0)
        #expect(originalStat.st_ino != frozenStat.st_ino)
        #expect(try Data(contentsOf: frame.url) == Data(contentsOf: frozen))
    }

    @Test func sourceOrPrivateFrameMutationWinsAfterProcessDrain() async throws {
        for mode in ["mutate-source", "mutate-source-fail", "replace-frame"] {
            let fixture = try Fixture()
            defer { fixture.sparseFiles.discard() }
            let frame = try fixture.frame()
            let backend = try fixture.backend(mode: mode)
            do {
                _ = try await backend.execute(fixture.request(firstFrame: frame)) { event in
                    switch event {
                    case .videoPhase, .progress: break
                    default: Issue.record("Changed frame must not publish")
                    }
                }
                Issue.record("Expected frame integrity failure")
            } catch InferenceFailure.inputIntegrityChanged { }
            catch { Issue.record("Wrong error: \(error)") }
            await backend.release()
        }
    }

    @Test func mismatchedOrSymlinkedSourceCannotLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let frame = try fixture.frame()
        let backend = try fixture.backend(mode: "success")
        let wrong = VideoFrameReference(url: frame.url, width: frame.width, height: frame.height,
            byteCount: frame.byteCount, contentSHA256: String(repeating: "0", count: 64))
        await #expect(throws: InferenceFailure.self) {
            _ = try await backend.execute(fixture.request(firstFrame: wrong)) { _ in }
        }
        await backend.release()
        let dimensions = VideoFrameReference(url: frame.url, width: 3, height: frame.height,
            byteCount: frame.byteCount, contentSHA256: frame.contentSHA256)
        let dimensionBackend = try fixture.backend(mode: "success")
        await #expect(throws: InferenceFailure.self) {
            _ = try await dimensionBackend.execute(fixture.request(firstFrame: dimensions)) { _ in }
        }
        await dimensionBackend.release()
        let held = fixture.root.appendingPathComponent("held-source.png")
        try FileManager.default.moveItem(at: frame.url, to: held)
        try FileManager.default.createSymbolicLink(at: frame.url, withDestinationURL: held)
        let next = try fixture.backend(mode: "success")
        await #expect(throws: InferenceFailure.self) {
            _ = try await next.execute(fixture.request(firstFrame: frame)) { _ in }
        }
        await next.release()
    }

    @Test func sourceMutationWinsOverCancellationAfterOwnedChildDrains() async throws {
        let fixture = try Fixture()
        defer { fixture.sparseFiles.discard() }
        let frame = try fixture.frame()
        let backend = try fixture.backend(mode: "mutate-source-wait")
        let execution = Task { try await backend.execute(fixture.request(firstFrame: frame)) { _ in } }
        let marker = fixture.root.appendingPathComponent("mutation-ready")
        let deadline = ContinuousClock.now + .seconds(8)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let observed = FileManager.default.fileExists(atPath: marker.path)
        execution.cancel()
        do { _ = try await execution.value; Issue.record("Changed source must fail even on cancellation") }
        catch InferenceFailure.inputIntegrityChanged { }
        catch { Issue.record("Wrong terminal failure: \(error)") }
        await backend.release()
        #expect(observed)
        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token)
        await MLXExecutionLease.shared.relinquish(token)
    }
}

private struct SparseFiles: Sendable {
    // Synthetic tensors only, never recurse into a fixture or touch a replacement.
    var files: [(URL, AudioFileSystem.Identity)] = []
    func discard() {
        for (url, captured) in files {
            if let current = try? AudioFileSystem.regularFile(url, label: "fixture", maximumBytes: nil),
               current == captured {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

private struct Fixture {
    private(set) var sparseFiles = SparseFiles()
    let root: URL, model: URL, outputs: URL, access: URL, script: URL
    let profile: ExternalVideoExecutionProfile
    init(profile: ExternalVideoExecutionProfile = .ltx23Q8GemmaQ4, empty: Bool = false) throws {
        let parent = try #require(ProcessInfo.processInfo.environment["D_TEST_EXTERNAL_VIDEO_ROOT"])
        root = URL(fileURLWithPath: parent).appendingPathComponent("backend-" + UUID().uuidString)
        self.profile = profile
        model = root.appendingPathComponent("pack"); outputs = root.appendingPathComponent("outputs")
        access = root.appendingPathComponent("access"); script = root.appendingPathComponent("provider/provider.py")
        for item in [model.appendingPathComponent("model"), model.appendingPathComponent("text_encoder"), outputs, access, script.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        }
        if !empty { try populate() }
        try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile))
            .write(to: model.appendingPathComponent(ExternalVideoModelManifest.filename))
    }
    // Sparse files preserve the exact admitted path and size without copying weights.
    // The simulated driver never opens the contents as a tensor.
    mutating func populate() throws {
        let volume = try model.resourceValues(forKeys: [.volumeSupportsSparseFilesKey])
        try #require(volume.volumeSupportsSparseFiles == true, "A sparse-capable test volume is required")
        let declarations = try ExternalVideoBackend.catalog(id: PackVideoEngine.id, mode: .subprocess).1
        let spec = try #require(declarations.first { $0.executionRevision == profile.modelIdentity })
        for file in spec.files {
            let url = model.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: file.size)
            let identity = try AudioFileSystem.regularFile(url, label: "fixture", maximumBytes: file.size)
            sparseFiles.files.append((url, identity))
        }
    }

    func backend(mode: String, access useAccess: Bool = false) throws -> ExternalVideoBackend {
        let code = "mode = " + String(reflecting: mode) + "\n" + #"""
        import sys,json,hashlib,pathlib
        import app_video_driver
        def release(): pass
        def run(spec, job, emit):
            assert job['engineTimeout'] == 10
            request=pathlib.Path(job['request']); raw=request.read_bytes(); wire=json.loads(raw)
            assert spec['executionNamespace']==wire['request']['profile']
            run=request.parent; pack=pathlib.Path(job['pack']); manifest=(pack/'D-VIDEO-PACK.json').read_bytes()
            with app_video_driver._report_steps(run, wire['request']['steps'], emit):
                progress=run/'progress.v1'
                if mode in ('steps','steps-wait'):
                    import time
                    sys.stdout.write('x'*350000)
                    sys.stderr.write('y'*350000)
                    with progress.open('x') as f:
                        f.write('step 1 2\nste'); f.flush()
                        time.sleep(30 if mode=='steps-wait' else 0.15)
                        f.write('p 2 2\ndecoding\n')
                if mode=='wrong-total': progress.write_text('step 1 3\ndecoding\n')
                if mode=='truncated': progress.write_text('step 1 2\nstep 2 2')
                if mode=='symlink':
                    target=run/'not-progress'; target.write_text('step 1 2\nstep 2 2\ndecoding\n')
                    progress.symlink_to(target)
            if mode=='mutate-input':
                request.write_bytes(b'changed'); sys.exit(7)
            if mode in ('mutate-source','mutate-source-fail','mutate-source-wait'):
                (run.parent.parent/'source.png').write_bytes(b'changed source')
            if mode=='mutate-source-wait':
                import time
                (run.parent.parent/'mutation-ready').write_text('ready')
                time.sleep(30)
            if mode=='mutate-source-fail': sys.exit(7)
            if mode=='replace-frame':
                frame=run/wire['request']['first_frame']['file']
                held=run/'held-frame.png'; frame.rename(held); frame.symlink_to(held)
            if mode=='bootstrap-remainder': pathlib.Path('unknown-marker').write_text('retain me')
            rgb=run/'frames.rgb'; pcm=run/'audio.pcm'
            rgb.write_bytes(bytes(64 * 64 * 3 * 9))
            pcm.write_bytes(bytes(18000 * 4))
            result={'schema':'d.external-video.app-result.v2','run_id':wire['run_id'],
              'request_sha256':hashlib.sha256(raw).hexdigest(),'manifest_sha256':hashlib.sha256(manifest).hexdigest(),
              'profile':wire['request']['profile'],'published':False,
              'video_file':rgb.name,'video_sha256':hashlib.sha256(rgb.read_bytes()).hexdigest(),
              'audio_file':pcm.name,'audio_sha256':hashlib.sha256(pcm.read_bytes()).hexdigest(),
              'audio_samples':18000,'audio_sample_rate':48000}
            if mode=='bad-hash': result['video_sha256']='f'*64
            if mode=='wrong-rate': result['audio_sample_rate']=32000
            if mode=='missing-pcm': pcm.unlink()
            if mode=='old-result': result['schema']='d.external-video.app-result.v1'
            if mode=='existing': (run/'output.mp4').write_bytes(b'original')
            if mode=='alias':
                import os
                os.link(rgb, run/'held.bin')
            if 'first_frame' in wire['request']:
                result['frame_conditions']={'first_frame_sha256':wire['request']['first_frame']['content_sha256'],
                    'first_prepared_frame_sha256':hashlib.sha256((run/'first-prepared.png').read_bytes()).hexdigest()}
            (run/'result.json').write_text(json.dumps(result))
            return hashlib.sha256(raw).hexdigest()
        """#
        let module = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Python/app_video_driver.py")
        try Data(contentsOf: module).write(to: script.deletingLastPathComponent().appendingPathComponent(module.lastPathComponent))
        try Data(code.utf8).write(to: script)
        return try ExternalVideoBackend(configuration: .init(profile: profile,
            pythonExecutable: URL(fileURLWithPath: "/usr/bin/python3"), providerScript: script,
            artifactDirectory: outputs, accessBootstrapRoot: useAccess ? access : nil,
            timeoutSeconds: 10, cancellationGraceSeconds: 0.2))
    }
    func frame() throws -> VideoFrameReference {
        let data = try ImagePNG.encode(rgb: Array(repeating: 0, count: 64 * 64 * 3), width: 64, height: 64)
        let source = root.appendingPathComponent("source.png")
        try data.write(to: source)
        return .init(url: source, width: 64, height: 64, byteCount: UInt64(data.count),
                     contentSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
    func request(firstFrame: VideoFrameReference? = nil, streamWeights: Bool = true) -> InferenceRequest {
        .init(model: .init(directory: model, revision: profile.modelIdentity),
            input: .video(.init(prompt: "CPU fixture", negativePrompt: "", width: 64, height: 64,
                frameCount: 9, frameRate: .init(numerator: 24), steps: 2,
                guidanceScale: 1, scheduleShift: 1, seed: 42, executionProfile: profile.reference,
                adapterOptions: .ltx(streamWeights: streamWeights, spatiotemporalGuidance: 0),
                firstFrame: firstFrame)))
    }
}
