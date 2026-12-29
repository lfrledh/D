import Foundation

/// An absent track supplies no condition. An explicit, empty track supplies
/// a timeline containing only rests. Never infer one from the other.
public extension EngineDeclaration {
    func noteInvocation(_ audio: AudioRequest, directory: URL) throws -> EngineInvocation {
        try audio.validate()
        guard let sequence = audio.noteSequence else {
            throw InferenceFailure.invalidRequest("Missing note timeline")
        }
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(audio.prompt)]]
        if let notes = sequence.notes {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            ports["notes"] = [.text(String(decoding: try encoder.encode(notes), as: UTF8.self))]
        }
        let call = try invocation(for: .music, inputs: ports, parameters: [
            "durationFrames": .number(Decimal(sequence.durationFrames)), "seed": .number(Decimal(audio.seed))
        ], outputDirectory: directory)
        guard try call.noteArguments() == audio else {
            throw InferenceFailure.inputIntegrityChanged("Note timeline changed")
        }
        return call
    }
}

public extension EngineInvocation {
    func noteArguments() throws -> AudioRequest {
        guard task == .music, inputs.keys.allSatisfy({ $0 == "prompt" || $0 == "notes" }),
              inputs["prompt"]?.count == 1, case .text(let prompt)? = inputs["prompt"]?.first,
              case .number(let length)? = parameters["durationFrames"],
              let frames = Int(length.description), let seed else {
            throw InferenceFailure.invalidRequest("Missing music inputs")
        }
        var notes: [AudioNoteEvent]?
        if let values = inputs["notes"] {
            guard values.count == 1, case .text(let source)? = values.first, source.utf8.count <= 1_048_576 else {
                throw InferenceFailure.invalidRequest("Invalid note data")
            }
            notes = try JSONDecoder().decode([AudioNoteEvent].self, from: Data(source.utf8))
        }
        let result = AudioRequest(prompt: prompt, seed: seed, noteSequence: .init(durationFrames: frames, notes: notes))
        try result.validate()
        return result
    }
}
