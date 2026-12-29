import DWorkbench
import Foundation
import Testing

@Suite struct WaveLayoutTests {
    @Test func headersAndPeakKeepPrecisionAndRejectInvalidWidths() throws {
        let header = try #require(DWaveEncoding.float32.header(dataBytes: 8, sampleRate: 44_100, channels: 2))
        #expect(Array(header) == [
            82, 73, 70, 70, 44, 0, 0, 0, 87, 65, 86, 69, 102, 109, 116, 32, 16, 0, 0, 0,
            3, 0, 2, 0, 68, 172, 0, 0, 32, 98, 5, 0, 8, 0, 32, 0, 100, 97, 116, 97, 8, 0, 0, 0
        ])
        let values = Data([0, 0, 0, 191, 0, 0, 160, 63])
        let data = (Data([0xff]) + header + values).dropFirst()
        let parsed = try DWaveLayout.inspect(data)
        #expect(parsed.format.channels == 2 && parsed.format.bits == 32)
        #expect(parsed.finitePeak(in: data) == 1.25)
        #expect(parsed.finitePeak(in: header + Data(repeating: 255, count: 8)) == nil)
        #expect(DWaveEncoding.float32.header(dataBytes: 4, sampleRate: 48_000, channels: 2) == nil)
        #expect(DWaveEncoding.float32.header(dataBytes: 8, sampleRate: .max, channels: 2) == nil)
        #expect(DWaveEncoding.pcm16.header(dataBytes: .max, sampleRate: 48_000, channels: 1) == nil)
        #expect(DWaveEncoding.pcm16.header(dataBytes: 2, sampleRate: 48_000, channels: 0) == nil)
    }

    @Test func malformedChunksAndUnrelatedIOErrorsStayDistinct() throws {
        let header = try #require(DWaveEncoding.pcm16.header(dataBytes: 2, sampleRate: 48_000, channels: 1))
        var wav = header + Data([0, 0])
        #expect(try DWaveLayout.inspect(wav).pcm == 44..<46)
        #expect(throws: DWaveLayout.Invalid.container) { try DWaveLayout.inspect(header) }
        let dataChunk = wav.suffix(10)
        wav.append(dataChunk)
        wav[4] = 48
        #expect(throws: DWaveLayout.Invalid.duplicateData) { try DWaveLayout.inspect(wav) }
        var odd = header
        odd[4] = 37
        odd[40] = 1
        odd.append(7)
        #expect(throws: DWaveLayout.Invalid.padding) { try DWaveLayout.inspect(odd) }
        enum Fault: Error { case read, truncatedExtension }
        #expect(throws: Fault.read) {
            try DWaveLayout.inspect(count: 44) { _, _ in throw Fault.read }
        }
        var short = Data(header.prefix(36))
        short[4] = 28
        short[20] = 0xfe
        short[21] = 0xff
        #expect(throws: Fault.truncatedExtension) {
            try DWaveLayout.inspect(count: short.count, validate: {
                if $0.code == 0xfffe && $0.extendedCode == nil { throw Fault.truncatedExtension }
            }) { Array(short[$0..<($0 + $1)]) }
        }
    }

    @Test func largePayloadIsNotReadDuringInspection() throws {
        let header = try #require(DWaveEncoding.float32.header(dataBytes: 400_000_000, sampleRate: 48_000, channels: 2))
        var count = 0
        let layout = try DWaveLayout.inspect(count: 400_000_044) { start, size in
            count += size
            guard start + size <= header.count else { throw DWaveLayout.Invalid.body }
            return Array(header[start..<(start + size)])
        }
        #expect(count == 44 && layout.pcm == 44..<400_000_044)
    }
}
