@testable import DAdapterACEEngine
import DInference
import DRuntime
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized) struct ACEParameterProbe {
    @Test func conditions() throws {
        let directory = FileManager.default.temporaryDirectory
        let source = AudioSourceReference(url: directory.appendingPathComponent("source.wav"),
            sha256: String(repeating: "a", count: 64), frameCount: 288000, sampleRate: 48000, channels: 2)
        let cases: [AudioRequest] = [
            .init(operation: .generate, prompt: "calm", durationSeconds: 5.2, seed: 1, ace: .init()),
            .init(operation: .generate, prompt: "A warm acoustic song with gentle piano accompaniment.",
                  durationSeconds: 6, seed: 7,
                  ace: .init(vocal: .lyrics(text: "[Verse]\nLa la la, morning light\nLa la la, shining bright", language: "en"),
                    bpm: 100, keyScale: "C major", timeSignature: .four, steps: 50, guidanceScale: 7,
                    referenceAudio: source, loadingStrategy: .ssdLayered)),
            .init(operation: .variation, prompt: "harmony", durationSeconds: 6, seed: UInt64(UInt32.max),
                  ace: .init(steps: 7, guidanceScale: 1.75, editOptions: .cover(audioCoverStrength: 0.375, noiseStrength: 0.1)),
                  source: source),
            .init(operation: .inpaint, prompt: "interlude", durationSeconds: 6, seed: 0,
                  ace: .init(vocal: .lyrics(text: "欢迎", language: "zh"), keyScale: "", timeSignature: .three,
                             referenceAudio: source, editOptions: .repaint(strength: 0.62), loadingStrategy: .ssdLayered),
                  source: source, editRegion: .init(startFrame: 961, endFrame: 48003)),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var output = Data()
        for original in cases {
            try original.validate()
            let spec = try #require(ExternalACEBackend.catalog(id: ACEEngine.descriptor.id, mode: .subprocess).1.first)
            let call = try ACEEngine.invocation(original, spec, directory)
            let audio = try ACEEngine.audio(call)
            #expect(audio == original)
            let packet = ACEEngine.FrozenRequest(runID: "00000000-0000-4000-8000-000000000001",
                operation: audio.operation, prompt: audio.prompt, durationSeconds: audio.durationSeconds,
                seed: audio.seed, parameters: audio.parameters, source: audio.source, editRegion: audio.editRegion,
                requestedSource: audio.source?.url.absoluteString,
                requestedReference: audio.ace?.referenceAudio?.url.absoluteString)
            output.append(try encoder.encode(packet))
            output.append(10)
        }
        if let location = ProcessInfo.processInfo.environment["D_RECORD_ACE_FROZEN"] {
            try output.write(to: URL(fileURLWithPath: location), options: .withoutOverwriting)
        }
    }
}
