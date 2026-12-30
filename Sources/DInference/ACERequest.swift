import Foundation

/// Conditions supported by the pinned ACE-Step 1.5 XL SFT profile.
public enum ACEVocalCondition: Encodable, Sendable, Equatable {
    case instrumental
    case lyrics(text: String, language: String)

    enum Keys: String, CodingKey { case kind, text, language }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .instrumental: try c.encode("instrumental", forKey: .kind)
        case .lyrics(let text, let language):
            try c.encode("lyrics", forKey: .kind)
            try c.encode(text, forKey: .text)
            try c.encode(language, forKey: .language)
        }
    }
}

/// Official condition uses a meter string; no denominator is inferred by the host.
public enum ACETimeSignature: String, Codable, Sendable, Equatable {
    case two = "2", three = "3", four = "4", six = "6"
}

public enum ACEEditOptions: Encodable, Sendable, Equatable {
    case cover(audioCoverStrength: Float, noiseStrength: Float)
    case repaint(strength: Float)

    enum Keys: String, CodingKey {
        case kind, audioCoverStrength, noiseStrength, strength
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .cover(let cover, let noise):
            try c.encode("cover", forKey: .kind)
            try c.encode(cover, forKey: .audioCoverStrength)
            try c.encode(noise, forKey: .noiseStrength)
        case .repaint(let strength):
            try c.encode("repaint", forKey: .kind)
            try c.encode(strength, forKey: .strength)
        }
    }
}

/// Residency only: both strategies execute the complete original F32 model.
public enum ACELoadingStrategy: String, Codable, Sendable, Equatable {
    case resident
    case ssdLayered
}

public struct ACERequest: Encodable, Sendable, Equatable {
    public static let fixedProfile = "ace-step-1.5-xl-sft-mlx-f32-v1"
    public let executionProfile: String
    public let vocal: ACEVocalCondition
    public let bpm: Int?
    public let keyScale: String?
    public let timeSignature: ACETimeSignature?
    public let steps: Int
    public let guidanceScale: Float
    public let referenceAudio: AudioSourceReference?
    public let editOptions: ACEEditOptions?
    public internal(set) var loadingStrategy: ACELoadingStrategy

    public init(executionProfile: String = ACERequest.fixedProfile,
                vocal: ACEVocalCondition = .instrumental, bpm: Int? = nil,
                keyScale: String? = nil, timeSignature: ACETimeSignature? = nil,
                steps: Int = 50, guidanceScale: Float = 7,
                referenceAudio: AudioSourceReference? = nil,
                editOptions: ACEEditOptions? = nil,
                loadingStrategy: ACELoadingStrategy = .resident) {
        self.executionProfile = executionProfile; self.vocal = vocal
        self.bpm = bpm; self.keyScale = keyScale; self.timeSignature = timeSignature
        self.steps = steps; self.guidanceScale = guidanceScale
        self.referenceAudio = referenceAudio; self.editOptions = editOptions
        self.loadingStrategy = loadingStrategy
    }

    enum Keys: String, CodingKey {
        case executionProfile, vocal, bpm, keyScale, timeSignature, steps,
             guidanceScale, referenceAudio, editOptions, loadingStrategy
    }

    public func validate() throws {
        guard executionProfile == Self.fixedProfile, steps > 0,
              guidanceScale.isFinite, guidanceScale >= 0,
              bpm.map({ $0 > 0 }) ?? true,
              keyScale.map({ $0.utf8.count <= 128 && !$0.contains("\0") }) ?? true else {
            throw InferenceFailure.invalidRequest("Invalid ACE profile or music condition.")
        }
        switch vocal {
        case .instrumental: break
        case .lyrics(let text, let language):
            guard !text.contains("\0"), text.utf8.count <= 1_048_576,
                  !language.isEmpty, !language.contains("\0"), language.utf8.count <= 64 else {
                throw InferenceFailure.invalidRequest("Invalid ACE lyrics or language.")
            }
        }
        if let referenceAudio { try Self.validateReference(referenceAudio) }
        if let editOptions {
            switch editOptions {
            case .cover(let cover, let noise):
                guard cover.isFinite, (0...1).contains(cover), noise.isFinite,
                      (0...1).contains(noise) else {
                    throw InferenceFailure.invalidRequest("Invalid ACE cover strengths.")
                }
            case .repaint(let strength):
                guard strength.isFinite, (0...1).contains(strength) else {
                    throw InferenceFailure.invalidRequest("Invalid ACE repaint strength.")
                }
            }
        }
    }

    public static func validateReference(_ source: AudioSourceReference) throws {
        guard source.url.isFileURL, source.url.path.hasPrefix("/"),
              source.url.host == nil || source.url.host == "" || source.url.host == "localhost",
              source.frameCount > 0, source.sampleRate == 48_000, source.channels == 2,
              source.sha256.utf8.count == 64,
              source.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw InferenceFailure.invalidRequest("ACE requires an immutable stereo 48 kHz WAV reference.")
        }
    }
}
