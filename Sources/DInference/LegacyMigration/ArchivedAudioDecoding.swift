import Foundation

// Pre-declaration workflow snapshots require the exact historical key sets.
// Keep their decoding separate from the live engine value constructors.

extension ACEVocalCondition: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "instrumental":
            try requireAudioKeys(decoder, allowed: ["kind"])
            self = .instrumental
        case "lyrics":
            try requireAudioKeys(decoder, allowed: ["kind", "text", "language"])
            self = .lyrics(text: try c.decode(String.self, forKey: .text),
                           language: try c.decode(String.self, forKey: .language))
        default: throw InferenceFailure.invalidRequest("Unknown ACE vocal condition.")
        }
    }
}

extension ACEEditOptions: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "cover":
            try requireAudioKeys(decoder, allowed: ["kind", "audioCoverStrength", "noiseStrength"])
            self = .cover(audioCoverStrength: try c.decode(Float.self, forKey: .audioCoverStrength),
                          noiseStrength: try c.decode(Float.self, forKey: .noiseStrength))
        case "repaint":
            try requireAudioKeys(decoder, allowed: ["kind", "strength"])
            self = .repaint(strength: try c.decode(Float.self, forKey: .strength))
        default: throw InferenceFailure.invalidRequest("Unknown ACE edit option.")
        }
    }
}

extension ACERequest: Decodable {
    public init(from decoder: Decoder) throws {
        try requireAudioKeys(decoder, allowed: ["executionProfile", "vocal", "bpm", "keyScale",
                                                "timeSignature", "steps", "guidanceScale",
                                                "referenceAudio", "editOptions", "loadingStrategy"])
        let c = try decoder.container(keyedBy: Keys.self)
        executionProfile = try c.decode(String.self, forKey: .executionProfile)
        vocal = try c.decode(ACEVocalCondition.self, forKey: .vocal)
        bpm = try c.decodeIfPresent(Int.self, forKey: .bpm)
        keyScale = try c.decodeIfPresent(String.self, forKey: .keyScale)
        timeSignature = try c.decodeIfPresent(ACETimeSignature.self, forKey: .timeSignature)
        steps = try c.decode(Int.self, forKey: .steps)
        guidanceScale = try c.decode(Float.self, forKey: .guidanceScale)
        referenceAudio = try c.decodeIfPresent(AudioSourceReference.self, forKey: .referenceAudio)
        editOptions = try c.decodeIfPresent(ACEEditOptions.self, forKey: .editOptions)
        loadingStrategy = try c.decodeIfPresent(ACELoadingStrategy.self, forKey: .loadingStrategy) ?? .resident
        try validate()
    }
}

extension AudioRequest: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        operation = try c.decode(AudioOperation.self, forKey: .operation)
        prompt = try c.decode(String.self, forKey: .prompt)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        seed = try c.decode(UInt64.self, forKey: .seed)
        source = try c.decodeIfPresent(AudioSourceReference.self, forKey: .source)
        editRegion = try c.decodeIfPresent(AudioEditRegion.self, forKey: .editRegion)
        if c.contains(.parameters) {
            try requireAudioKeys(decoder, allowed: ["operation", "prompt", "durationSeconds", "seed", "source", "editRegion", "parameters"])
            parameters = try c.decode(AudioSynthesisParameters.self, forKey: .parameters)
        } else {
            // Old project snapshots retain their exact flat diffusion representation.
            try requireAudioKeys(decoder, allowed: ["operation", "prompt", "durationSeconds", "seed", "source", "editRegion", "steps", "guidanceScale", "strength", "loadingStrategy"])
            parameters = .diffusion(.init(steps: try c.decode(Int.self, forKey: .steps),
                guidanceScale: try c.decode(Float.self, forKey: .guidanceScale),
                strength: try c.decode(Float.self, forKey: .strength),
                loadingStrategy: try c.decodeIfPresent(AudioDiffusionLoadingStrategy.self, forKey: .loadingStrategy)))
        }
        try validate()
    }
}

extension AudioDiffusionParameters: Decodable {
    public init(from decoder: Decoder) throws {
        try requireAudioKeys(decoder, allowed: ["steps", "guidanceScale", "strength", "loadingStrategy"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        steps = try c.decode(Int.self, forKey: .steps)
        guidanceScale = try c.decode(Float.self, forKey: .guidanceScale)
        strength = try c.decode(Float.self, forKey: .strength)
        loadingStrategy = try c.decodeIfPresent(AudioDiffusionLoadingStrategy.self, forKey: .loadingStrategy)
    }
}

extension AudioNoteSequence: Decodable {
    public init(from decoder: Decoder) throws {
        try requireAudioKeys(decoder, allowed: ["schemaVersion", "frameRate", "durationFrames", "notes"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        frameRate = try c.decode(Int.self, forKey: .frameRate)
        durationFrames = try c.decode(Int.self, forKey: .durationFrames)
        notes = c.contains(.notes) ? try c.decode([AudioNoteEvent].self, forKey: .notes) : nil
        try validate()
    }
}

extension AudioSynthesisParameters: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "diffusion":
            try requireAudioKeys(decoder, allowed: ["kind", "diffusion"])
            self = .diffusion(try c.decode(AudioDiffusionParameters.self, forKey: .diffusion))
        case "mrt2FixedV1":
            try requireAudioKeys(decoder, allowed: ["kind", "sequence"])
            self = .mrt2FixedV1(try c.decode(AudioNoteSequence.self, forKey: .sequence))
        case "aceStep15":
            try requireAudioKeys(decoder, allowed: ["kind", "ace"])
            self = .aceStep15(try c.decode(ACERequest.self, forKey: .ace))
        default: throw InferenceFailure.invalidRequest("Unsupported audio parameter family.")
        }
    }
}
