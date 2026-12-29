import DCore
import DInference
import Foundation

/// Encodes the accepted approximate pitch notes as a deterministic listening aid.
///
/// This preview deliberately uses a plain sine wave. It preserves the analysis
/// selection's free timing, but does not reproduce the source timbre or dynamics.
public enum PitchNotePreview {
    public static func encodeWAV(result: PitchAnalysisResult) throws -> Data {
        try encodeWAV(result: result, didRenderBlock: nil)
    }

    /// Report complete PCM blocks at the existing cancellation boundaries.
    static func encodeWAV(result: PitchAnalysisResult, didRenderBlock: ((Int) -> Void)?) throws -> Data {
        try Task.checkCancellation()
        try result.validate()

        let notes = try PitchInterpretation(result: result).notes
        guard !notes.isEmpty else {
            throw InferenceFailure.invalidRequest("The pitch analysis contains no exchangeable notes.", presentationCode: "media.request.invalidRequest.pitchHasNoExchangeableNotes")
        }
        try Task.checkCancellation()

        let outputFrameCount = result.sampleCount * 3
        let dataByteCount = outputFrameCount * 2
        guard let size = UInt32(exactly: dataByteCount),
              let header = DWaveEncoding.pcm16.header(dataBytes: size, sampleRate: 48_000, channels: 1) else {
            throw InferenceFailure.invalidRequest("WAV output is too large.", presentationCode: "workflow.validation.wavOutputSize")
        }
        var wave = Data(count: header.count + dataByteCount)
        try wave.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) throws in
            header.copyBytes(to: bytes)
            var noteIndex = 0
            for outputFrame in 0..<outputFrameCount {
                if outputFrame & 4_095 == 0 {
                    if outputFrame > 0 { didRenderBlock?(outputFrame) }
                    try Task.checkCancellation()
                }

                while noteIndex < notes.count, outputFrame >= notes[noteIndex].endSample * 3 {
                    noteIndex += 1
                }

                var sample: Int16 = 0
                if noteIndex < notes.count {
                    let note = notes[noteIndex]
                    let startFrame = note.startSample * 3
                    let endFrame = note.endSample * 3
                    if outputFrame >= startFrame, outputFrame < endFrame {
                        sample = pcmSample(for: note, localFrame: outputFrame - startFrame,
                                           frameCount: endFrame - startFrame)
                    }
                }

                writeLittleEndian(UInt16(bitPattern: sample), at: 44 + outputFrame * 2, to: bytes)
            }
        }

        try Task.checkCancellation()
        return wave
    }

    private static func pcmSample(for note: PitchNote, localFrame: Int, frameCount: Int) -> Int16 {
        let attack = Double(localFrame) / 240
        let release = Double(frameCount - 1 - localFrame) / 240
        let envelope = min(1.0, min(attack, release))
        let frequency = 440 * pow(2, Double(note.midiNote - 69) / 12)
        let phase = 2 * Double.pi * frequency * Double(localFrame) / 48_000
        let value = sin(phase) * 0.2 * envelope * Double(Int16.max)
        return Int16(value.rounded(.toNearestOrAwayFromZero))
    }

    private static func writeLittleEndian(_ value: UInt16, at offset: Int,
                                          to bytes: UnsafeMutableRawBufferPointer) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

}
