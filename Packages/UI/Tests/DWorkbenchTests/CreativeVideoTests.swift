#if DEBUG
import AVFoundation
import DInference
@testable import DWorkbench
import Foundation
import Testing

@Suite(.serialized) @MainActor
struct CreativeVideoTests {
    private func music(_ url: URL, seconds: Double = 0.5) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let count = AVAudioFrameCount(48_000 * seconds)
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        samples.frameLength = count
        let channel = try #require(samples.floatChannelData?.pointee)
        for i in 0..<Int(count) {
            channel[i] = Float(0.5 * sin(2 * Double.pi * 880 * Double(i) / 48_000))
        }
        let output = try AVAudioFile(forWriting: url, settings: format.settings)
        try output.write(from: samples)
        output.close()
    }

    nonisolated static func readSound(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        try #require(reader.canAdd(out))
        reader.add(out)
        try #require(reader.startReading())
        var samples: [Float] = []
        while let buffer = out.copyNextSampleBuffer() {
            let bytes = try #require(CMSampleBufferGetDataBuffer(buffer))
            var packet = [Float](repeating: 0, count: CMBlockBufferGetDataLength(bytes) / 4)
            let rc = packet.withUnsafeMutableBytes { body in
                CMBlockBufferCopyDataBytes(bytes, atOffset: 0, dataLength: body.count, destination: body.baseAddress!)
            }
            try #require(rc == noErr)
            samples.append(contentsOf: packet)
        }
        try #require(reader.status == .completed)
        return samples
    }

    // Per-tone amplitude, using an integral number of cycles in each 50 ms slice.
    nonisolated static func level(_ x: [Float], _ t: Double, _ hz: Int) throws -> Double {
        let offset = Int(t * 48_000)
        try #require(x.count >= offset + 2400)
        var real = 0.0, imaginary = 0.0
        for i in 0..<2400 {
            let phase = 2.0 * Double.pi * Double(hz) * Double(i) / 48_000
            real += Double(x[offset+i]) * cos(phase)
            imaginary += Double(x[offset+i]) * sin(phase)
        }
        return hypot(real, imaginary) / 1200
    }

    @Test(arguments: [MovieEdit.trim, .join, .score])
    func savedEditWithAudio(_ kind: MovieEdit) async throws {
        try await savedEdit(kind, seconds: false)
    }

    @Test func trimBySecondsWithAudio() async throws {
        try await savedEdit(.trim, seconds: true)
    }

    @Test func trimUsesVerifiedClockAndRejectsMixedOrEmptyIntervals() throws {
        let period = CMTime(value: 1001, timescale: 30000)
        func frames(_ start: Double, _ end: Double) throws -> Range<Int> {
            try MovieEdit.trim.range(["startSeconds": .decimal(start), "endSeconds": .decimal(end)],
                                     frameCount: 30, period: period)
        }
        #expect(try frames(0.1, 0.5) == 3..<15)
        #expect(try frames(0, 1.001) == 0..<30)
        #expect(throws: (any Error).self) { try frames(0, 1.01) }
        #expect(throws: (any Error).self) { try frames(0.04, 0.043) }
        #expect(throws: (any Error).self) { try frames(0, .infinity) }
        #expect(throws: (any Error).self) {
            try MovieEdit.trim.validate(["startFrame": .integer(0), "endSeconds": .decimal(1)])
        }
    }

    private func savedEdit(_ kind: MovieEdit, seconds: Bool) async throws {
        let tmp = try MediaScratch()
        defer { try? FileManager.default.removeItem(at: tmp.url) }
        let input = tmp.url.appendingPathComponent("a.mp4")
        try await VideoTestMedia.writeMP4(to: input, width: 160, height: 96, frameCount: 24,
            frameRate: .init(numerator: 24), includeAudio: true, toneHz: 440)
        let store = try await CreativeWorkflowTests.makeStore()
        let a = try await store.importWorkflowMediaFile(at: input)
        var refs = [("input", a.record.reference)]
        var node = try #require(WorkflowRegistry.standard.operation(kind.rawValue)).definition.makeNode()
        switch kind {
        case .trim:
            if seconds {
                #expect(Set(node.parameters.keys) == ["startSeconds", "endSeconds"])
                node.parameters = ["startSeconds": .decimal(0.25), "endSeconds": .decimal(0.75)]
            } else {
                node.parameters = ["startFrame": .integer(6), "endFrame": .integer(18)]
            }
        case .join:
            let b = tmp.url.appendingPathComponent("b.mp4")
            try await VideoTestMedia.writeMP4(to: b, width: 96, height: 128, frameCount: 15,
                frameRate: .init(numerator: 15), includeAudio: true, toneHz: 660)
            let next = try await store.importWorkflowMediaFile(at: b)
            refs.append(("next", next.record.reference))
        case .score:
            let b = tmp.url.appendingPathComponent("music.wav")
            try music(b)
            let next = try await store.importWorkflowMediaFile(at: b)
            refs.append(("music", next.record.reference))
            node.parameters["fadeIn"] = .decimal(0.25)
            node.parameters["fadeOut"] = .decimal(0.25)
            node.parameters["shortMusic"] = .text("loop")
        }
        let bytes = try await CreativeWorkflowTests.roundTrip(store: store, node: node, inputs: refs)
        let url = tmp.url.appendingPathComponent("result.mp4")
        try bytes.write(to: url)
        let meta = try await VideoMediaInspector.inspectImported(at: url)
        let count = kind == .join ? 48 : kind == .trim ? 12 : 24
        #expect(meta.frameCount == count)
        #expect(meta.width == 160 && meta.height == 96)
        #expect(meta.frameRate == VideoFrameRate(numerator: 24))
        let samples = try await Self.readSound(url)
        let start = try Self.level(samples, 0.30, 440)
        #expect(start > 0.08)
        if kind == .join {
            #expect(try Self.level(samples, 1.35, 660) > 0.08)
            #expect(try Self.level(samples, 1.35, 440) < 0.03)
        } else if kind == .score {
            let peak = try Self.level(samples, 0.62, 880)
            #expect(peak > 0.1 && peak < 0.36)
            #expect(try Self.level(samples, 0.01, 880) < peak * 0.6)
            #expect(try Self.level(samples, 0.92, 880) < peak * 0.6)
        }
    }

    @Test(arguments: ["silent-then-sound", "sound-then-silent", "short.caf", "long.wav"])
    func partialSoundtrack(_ scenario: String) async throws {
        let tmp = try MediaScratch()
        defer { try? FileManager.default.removeItem(at: tmp.url) }
        let input = tmp.url.appendingPathComponent("base.mp4")
        let firstHasAudio = scenario == "sound-then-silent"
        try await VideoTestMedia.writeMP4(to: input, width: 160, height: 96, frameCount: 24,
            frameRate: .init(numerator: 24), includeAudio: firstHasAudio, toneHz: 440)
        let joining = scenario.contains("-")
        let kind: MovieEdit = joining ? .join : .score
        let second = tmp.url.appendingPathComponent(joining ? "more.mp4" : scenario)
        var node = try #require(WorkflowRegistry.standard.operation(kind.rawValue)).definition.makeNode()
        if joining {
            try await VideoTestMedia.writeMP4(to: second, width: 160, height: 96, frameCount: 24,
                frameRate: .init(numerator: 24), includeAudio: !firstHasAudio, toneHz: 440)
        } else {
            try music(second, seconds: scenario == "short.caf" ? 0.5 : 2)
            node.parameters["shortMusic"] = .text("once")
        }
        let result = try await kind.process([Data(contentsOf: input), Data(contentsOf: second)],
                                            parameters: node.parameters)
        let out = tmp.url.appendingPathComponent("out.mp4")
        try result.data.write(to: out)
        let sound = try await Self.readSound(out)
        let first = try Self.level(sound, 0.25, joining ? 440 : 880)
        let later = try Self.level(sound, joining ? 1.3 : 0.8, joining ? 440 : 880)
        #expect((firstHasAudio || !joining) ? first > 0.08 : first < 0.01)
        #expect((firstHasAudio || scenario == "short.caf") ? later < 0.01 : later > 0.08)
    }

    @Test func cancelledStagingDoesNotLeakInput() async throws {
        let job = Task { @MainActor in
            let tmp = try MediaScratch()
            defer { tmp.remove() }
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) {
                _ = try tmp.stage(Data(repeating: 7, count: 100_000), name: "input.mp4")
            }
            return tmp.url
        }
        let folder = try await job.value
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func changedScratchFileIsNotDeleted() throws {
        let tmp = try MediaScratch()
        defer { try? FileManager.default.removeItem(at: tmp.url) }
        let file = try tmp.stage(Data([1]), name: "input.mp4")
        let own = try tmp.stage(Data([2]), name: "clean.mp4")
        let other = tmp.url.appendingPathComponent("other")
        try Data([3]).write(to: other)
        try Data([4, 5]).write(to: file, options: .atomic)
        #expect(throws: ProjectStoreError.self) { try tmp.validate() }
        tmp.remove()
        #expect(try Data(contentsOf: file) == Data([4, 5]))
        #expect(try Data(contentsOf: other) == Data([3]))
        #expect(!FileManager.default.fileExists(atPath: own.path))
    }

    @Test(arguments: [MovieEdit.trim, .join, .score])
    func rejectedEdits(_ kind: MovieEdit) async throws {
        let node = try #require(WorkflowRegistry.standard.operation(kind.rawValue)).definition.makeNode()
        let bad = Array(repeating: Data("invalid".utf8), count: kind == .trim ? 1 : 2)
        await #expect(throws: (any Error).self) { try await kind.process(bad, parameters: node.parameters) }
        #expect(throws: DIssue.self) { try kind.validate(["bad": .decimal(.infinity)]) }
        let task = Task { try await kind.process(bad, parameters: node.parameters) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}
#endif
