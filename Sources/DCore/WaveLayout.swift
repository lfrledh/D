import Foundation

/// RIFF boundaries are independent of the caller's allowed sample formats.
/// Read only headers, never the PCM payload or an entire unknown chunk.
public struct DWaveLayout: Sendable {
    public enum Invalid: Error {
        case container, chunkHeader, body, format, duplicateData, padding, missing
    }
    public struct Format: Sendable {
        public let code, channels, align, bits: UInt16
        public let rate, byteRate: UInt32
        public let extendedCode: UInt16?
    }
    public let format: Format
    public let pcm: Range<Int>

    /// Callers decide whether silence and amplitudes above full scale are valid.
    public func finitePeak(in data: Data) -> Float? {
        guard format.code == 3, format.bits == 32, pcm.count.isMultiple(of: 4),
              pcm.upperBound <= data.count else { return nil }
        return data.withUnsafeBytes { bytes -> Float? in
            var peak: Float = 0
            for index in stride(from: pcm.lowerBound, to: pcm.upperBound, by: 4) {
                let bits = bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self)
                let value = Float(bitPattern: UInt32(littleEndian: bits))
                guard value.isFinite else { return nil }
                peak = max(peak, abs(value))
            }
            return peak
        }
    }

    public static func inspect(_ data: Data) throws -> Self {
        try inspect(count: data.count) { offset, count in
            let start = data.startIndex + offset
            return Array(data[start..<(start + count)])
        }
    }

    public static func inspect(count: Int, validate: (Format) throws -> Void = { _ in },
                               read: (Int, Int) throws -> [UInt8]) throws -> Self {
        func u16(_ bytes: [UInt8], _ start: Int) -> UInt16 {
            UInt16(bytes[start]) | UInt16(bytes[start + 1]) << 8
        }
        func u32(_ bytes: [UInt8], _ start: Int) -> UInt32 {
            UInt32(u16(bytes, start)) | UInt32(u16(bytes, start + 2)) << 16
        }
        guard count >= 12 else { throw Invalid.container }
        let header = try read(0, 12)
        guard header.count == 12, header.starts(with: "RIFF".utf8),
              header.suffix(4).elementsEqual("WAVE".utf8),
              Int(u32(header, 4)) == count - 8 else { throw Invalid.container }
        var position = 12
        var format: Format?
        var pcm: Range<Int>?
        while position < count {
            guard count - position >= 8 else { throw Invalid.chunkHeader }
            let chunk = try read(position, 8)
            guard chunk.count == 8 else { throw Invalid.chunkHeader }
            let size = Int(u32(chunk, 4))
            let body = position + 8
            guard size <= count - body else { throw Invalid.body }
            if chunk.starts(with: "fmt ".utf8) {
                guard format == nil, size >= 16 else { throw Invalid.format }
                let bytes = try read(body, min(size, 40))
                guard bytes.count == min(size, 40) else { throw Invalid.body }
                let fields = Format(code: u16(bytes, 0), channels: u16(bytes, 2),
                                    align: u16(bytes, 12), bits: u16(bytes, 14),
                                    rate: u32(bytes, 4), byteRate: u32(bytes, 8),
                                    extendedCode: bytes.count == 40 ? u16(bytes, 24) : nil)
                try validate(fields)
                format = fields
            } else if chunk.starts(with: "data".utf8) {
                guard pcm == nil else { throw Invalid.duplicateData }
                pcm = body..<(body + size)
            }
            position = body + size + (size & 1)
            guard position <= count else { throw Invalid.padding }
        }
        guard let format, let pcm else { throw Invalid.missing }
        return Self(format: format, pcm: pcm)
    }
}
