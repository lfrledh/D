import Foundation

/// Canonical interleaved WAVE. Only the header is materialized here so export
/// can keep its existing descriptor, cancellation points and chunked writes.
public enum DWaveEncoding: Sendable {
    case pcm16, float32

    public func header(dataBytes: UInt32, sampleRate: UInt32, channels: UInt16) -> Data? {
        let bits: UInt16 = self == .pcm16 ? 16 : 32
        guard sampleRate > 0, channels > 0, dataBytes <= UInt32.max - 36,
              let align = UInt16(exactly: UInt32(channels) * UInt32(bits / 8)),
              dataBytes.isMultiple(of: UInt32(align)),
              let rate = UInt32(exactly: UInt64(align) * UInt64(sampleRate)) else { return nil }
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ field: T) {
            var little = field.littleEndian
            withUnsafeBytes(of: &little) { header.append(contentsOf: $0) }
        }
        append(36 + dataBytes)
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(self == .pcm16 ? 1 : 3))
        append(channels)
        append(sampleRate)
        append(rate)
        append(align)
        append(bits)
        header.append(contentsOf: "data".utf8)
        append(dataBytes)
        return header
    }
}
