import DCore
import Darwin
import DInference
import Foundation

package struct AudioProviderArtifact: Sendable, Equatable {
    package let path: String
    package let sha256: String
    package let byteCount: UInt64
    package let frameCount: Int64
    package let sampleRate: Int
    package let channels: Int
    package let encoding: String

    package init(path: String, sha256: String, byteCount: UInt64, frameCount: Int64,
                 sampleRate: Int, channels: Int, encoding: String) {
        self.path = path
        self.sha256 = sha256
        self.byteCount = byteCount
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.channels = channels
        self.encoding = encoding
    }
}

package struct AudioProviderResult: Sendable, Equatable {
    package let artifact: AudioProviderArtifact
    package let snapshot: AudioJSONValue
}

private enum AudioProviderTerminal: Sendable, Equatable {
    case result(AudioProviderResult)
    case error(kind: String, message: String)
}

package enum AudioProviderProtocol {
    package static func parseResultSnapshot(_ data: Data, runID: UUID) throws -> AudioProviderResult {
        var parser = AudioJSONParser(data: data, maximumDepth: 32)
        let value = try parser.parse()
        let terminal = try parseEvent(value, runID: runID)
        guard case .result(let result) = terminal else {
            throw InferenceFailure.backendFailed("result.json does not contain the result terminal object.")
        }
        return result
    }

    private static func parseEvent(_ value: AudioJSONValue, runID: UUID) throws -> AudioProviderTerminal {
        let any = try value.objectAny(context: "terminal event")
        let type = try any["type"]?.requiredString(context: "terminal type")
        switch type {
        case "result":
            let object = try value.object(
                exactKeys: ["schemaVersion", "type", "runID", "artifact", "metadata"],
                context: "result event")
            try validateHeader(object, type: "result", runID: runID)
            _ = try object["metadata"]!.objectAny(context: "result metadata")
            let artifactObject = try object["artifact"]!.object(
                exactKeys: ["path", "sha256", "byteCount", "frameCount", "sampleRate", "channels", "encoding"],
                context: "result artifact")
            let byteCount = try artifactObject["byteCount"]!.requiredInteger(context: "artifact byteCount")
            let frameCount = try artifactObject["frameCount"]!.requiredInteger(context: "artifact frameCount")
            let sampleRate = try artifactObject["sampleRate"]!.requiredInteger(context: "artifact sampleRate")
            let channels = try artifactObject["channels"]!.requiredInteger(context: "artifact channels")
            guard byteCount > 0, sampleRate > 0, sampleRate <= Int64(Int.max),
                  channels > 0, channels <= Int64(Int.max) else {
                throw InferenceFailure.backendFailed("Invalid numerical result artifact metadata.")
            }
            let artifact = AudioProviderArtifact(
                path: try artifactObject["path"]!.requiredString(context: "artifact path"),
                sha256: try artifactObject["sha256"]!.requiredString(context: "artifact SHA-256"),
                byteCount: UInt64(byteCount), frameCount: frameCount,
                sampleRate: Int(sampleRate), channels: Int(channels),
                encoding: try artifactObject["encoding"]!.requiredString(context: "artifact encoding"))
            return .result(AudioProviderResult(artifact: artifact, snapshot: value))
        case "error":
            let object = try value.object(
                exactKeys: ["schemaVersion", "type", "runID", "kind", "message"], context: "error event")
            try validateHeader(object, type: "error", runID: runID)
            let kind = try object["kind"]!.requiredString(context: "error kind")
            let message = try object["message"]!.requiredString(context: "error message")
            guard ["invalidRequest", "configuration", "output", "engine", "cancelled", "inputMutation"].contains(kind),
                  !message.isEmpty else {
                throw InferenceFailure.backendFailed("Invalid provider error terminal event.")
            }
            return .error(kind: kind, message: message)
        default:
            throw InferenceFailure.backendFailed("Unknown audio provider terminal event type.")
        }
    }

    private static func validateHeader(_ object: [String: AudioJSONValue], type: String,
                                       runID: UUID) throws {
        let schema = try object["schemaVersion"]!.requiredInteger(context: "event schemaVersion")
        let actualType = try object["type"]!.requiredString(context: "event type")
        let actualRunID = try object["runID"]!.requiredString(context: "event runID")
        guard schema == 1, actualType == type,
              UUID(uuidString: actualRunID)?.uuidString.lowercased() == runID.uuidString.lowercased(),
              actualRunID == actualRunID.lowercased() else {
            throw InferenceFailure.backendFailed("Wrong schema, type, or canonical runID in provider event.")
        }
    }
}

package extension AudioJSONValue {
    func objectAny(context: String) throws -> [String: AudioJSONValue] {
        guard case .object(let object) = self else {
            throw InferenceFailure.backendFailed("\(context) must be an object.")
        }
        return object
    }
}

package enum AudioWAV {
    package struct SourceInfo: Sendable {
        package let sampleEncoding: String
        package let sha256: String
    }

    package static func validateSource(_ url: URL, reference: AudioSourceReference) throws -> SourceInfo {
        let (data, _) = try AudioFileSystem.readRegularFile(
            url, label: "Audio source", maximumBytes: 512 * 1024 * 1024)
        let parsed = try parse(data, outputOnly: false)
        guard parsed.sampleRate == reference.sampleRate, parsed.channels == reference.channels,
              parsed.frameCount == reference.frameCount else {
            throw InferenceFailure.invalidRequest("Audio source WAV metadata does not match its frozen reference.")
        }
        let digest = DChecksum.sha256(data)
        guard digest == reference.sha256 else {
            throw InferenceFailure.invalidRequest("Audio source SHA-256 does not match its frozen reference.")
        }
        return SourceInfo(sampleEncoding: parsed.encoding, sha256: digest)
    }

    package static func validateOutput(_ url: URL, claim: AudioProviderArtifact,
                               expectedFrames: Int64, expectedSampleRate: Int = 44_100,
                               expectedChannels: Int = 2, requireNonzero: Bool = false) throws -> ArtifactReference {
        guard expectedFrames > 0, [44_100, 48_000].contains(expectedSampleRate), [1, 2].contains(expectedChannels) else {
            throw InferenceFailure.backendFailed("Invalid expected audio frame count or unregistered sample rate.")
        }
        let expectedPCM = UInt64(expectedFrames).multipliedReportingOverflow(by: UInt64(expectedChannels * 4))
        guard expectedFrames > 0, !expectedPCM.overflow,
              expectedPCM.partialValue <= UInt64.max - 1_048_576 else {
            throw InferenceFailure.backendFailed("Expected audio output size is not representable.")
        }
        let maximum = expectedPCM.partialValue + 1_048_576
        let (data, _) = try AudioFileSystem.readRegularFile(url, label: "Generated audio WAV",
                                                            maximumBytes: maximum)
        let parsed = try parse(data, outputOnly: true, expectedSampleRate: expectedSampleRate,
                               expectedChannels: expectedChannels, requireNonzero: requireNonzero)
        let digest = DChecksum.sha256(data)
        guard claim.path == url.path, claim.sha256 == digest,
              claim.byteCount == UInt64(data.count), claim.frameCount == expectedFrames,
              claim.sampleRate == expectedSampleRate, claim.channels == expectedChannels, claim.encoding == "float32",
              parsed.frameCount == expectedFrames, parsed.sampleRate == expectedSampleRate,
              parsed.channels == expectedChannels, parsed.encoding == "float32" else {
            throw InferenceFailure.backendFailed("Generated WAV or provider artifact metadata failed independent validation.")
        }
        return ArtifactReference(url: url, mediaType: "audio/wav")
    }

    private struct Parsed {
        let sampleRate: Int
        let channels: Int
        let frameCount: Int64
        let encoding: String
    }

    private static func parse(_ data: Data, outputOnly: Bool,
                              expectedSampleRate: Int = 44_100, expectedChannels: Int = 2,
                              requireNonzero: Bool = false) throws -> Parsed {
        guard data.count >= 12, data.prefix(4) == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8),
              UInt64(u32(data, 4)) + 8 == UInt64(data.count) else {
            throw InferenceFailure.backendFailed("Invalid or truncated RIFF/WAVE container.")
        }
        var offset = 12
        var format: (code: UInt16, channels: UInt16, rate: UInt32, byteRate: UInt32,
                     align: UInt16, bits: UInt16)?
        var pcmRange: Range<Int>?
        while offset < data.count {
            guard offset + 8 <= data.count else { throw InferenceFailure.backendFailed("Truncated WAV chunk header.") }
            let id = data[offset..<(offset + 4)]
            let length = Int(u32(data, offset + 4))
            let body = offset + 8
            guard length >= 0, body <= data.count, length <= data.count - body else {
                throw InferenceFailure.backendFailed("WAV chunk length exceeds the container.")
            }
            if id == Data("fmt ".utf8) {
                guard format == nil, length >= 16 else {
                    throw InferenceFailure.backendFailed("Missing or duplicate WAV format chunk.")
                }
                format = (u16(data, body), u16(data, body + 2), u32(data, body + 4),
                          u32(data, body + 8), u16(data, body + 12), u16(data, body + 14))
            } else if id == Data("data".utf8) {
                guard pcmRange == nil else { throw InferenceFailure.backendFailed("Duplicate WAV data chunk.") }
                pcmRange = body..<(body + length)
            }
            let padded = length + (length & 1)
            guard padded <= data.count - body else { throw InferenceFailure.backendFailed("Truncated WAV chunk padding.") }
            offset = body + padded
        }
        guard offset == data.count, let format, let pcmRange,
              format.channels == expectedChannels, format.rate == expectedSampleRate else {
            throw InferenceFailure.backendFailed("WAV must contain one \(expectedChannels)-channel \(expectedSampleRate) Hz PCM stream.")
        }
        let bytesPerSample = Int(format.bits / 8)
        guard format.bits.isMultiple(of: 8), bytesPerSample > 0,
              Int(format.align) == Int(format.channels) * bytesPerSample,
              UInt64(format.byteRate) == UInt64(format.rate) * UInt64(format.align),
              pcmRange.count.isMultiple(of: Int(format.align)) else {
            throw InferenceFailure.backendFailed("WAV block alignment or sample width is invalid.")
        }
        let encoding: String
        if format.code == 3, format.bits == 32 {
            encoding = "float32"
            var sample = pcmRange.lowerBound
            var hasNonzero = false
            while sample < pcmRange.upperBound {
                let value = Float(bitPattern: u32(data, sample))
                guard value.isFinite else {
                    throw InferenceFailure.backendFailed("WAV contains a nonfinite float32 sample.")
                }
                hasNonzero = hasNonzero || value != 0
                sample += 4
            }
            guard !requireNonzero || hasNonzero else {
                throw InferenceFailure.backendFailed("Generated WAV is entirely silent.")
            }
        } else if !outputOnly, format.code == 1, [16, 24, 32].contains(Int(format.bits)) {
            encoding = "int\(format.bits)"
        } else {
            throw InferenceFailure.backendFailed("Unsupported WAV sample encoding.")
        }
        return Parsed(sampleRate: Int(format.rate), channels: Int(format.channels),
                      frameCount: Int64(pcmRange.count / Int(format.align)), encoding: encoding)
    }


    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}
