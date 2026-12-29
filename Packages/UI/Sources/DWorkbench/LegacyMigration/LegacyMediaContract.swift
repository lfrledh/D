import DInference

/// Frozen output facts for the last pre-receipt projects. Never infer audio
/// from the file being validated, and never use this list for model admission.
/// No file paths, weights, executors or editable settings live here.
enum LegacyMediaContract {
    private struct Entry {
        let revision: String
        let output: WorkflowMediaOutput
    }

    static func video(revision: String) -> WorkflowMediaOutput? {
        let matches = entries.filter { $0.output.task == .video && $0.revision == revision }
        return matches.count == 1 ? matches.first?.output : nil
    }

    static func output(modelID: String, revision: String?, task: EngineTask) -> WorkflowMediaOutput? {
        entries.first { $0.revision == revision && $0.output.modelID == modelID && $0.output.task == task }?.output
    }

    private static let entries: [Entry] = [
        .init(revision: "d06de46b4622f781cf07f4a013a67d591ca52819",
              output: .init(modelID: "ace-step-1.5-xl-sft-f32-no-lm", task: .music,
                            output: ["channels": .int(2), "deliveredFrameProfile": .string("ace-step-1.5-xl-sft-mlx-f32-v1"), "format": .string("audio/wav"), "sampleRate": .int(48000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "ltx-2.3-dev-bf16-full-v1@cfc837526e56abf8657823a0ae192eec3a40177d",
              output: .init(modelID: "local-ltx-2.3-dev-bf16-full-v1", task: .video,
                            output: ["audio": .bool(true), "format": .string("video/mp4"), "sampleRate": .int(48000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "ltx-2.3-dev-q8-gemma3-q4-test-v1@6671a7572a530862d1d60ce393b5d93491e3f76b",
              output: .init(modelID: "local-ltx-2.3-dev-q8-gemma3-q4-test-v1", task: .video,
                            output: ["audio": .bool(true), "format": .string("video/mp4"), "sampleRate": .int(48000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "ltx-2.5-dev-bf16-full-v1@e378b7e1b50fcb1795fce74219b40bb0b1ede1e2",
              output: .init(modelID: "ltx-2.5-bf16", task: .video,
                            output: ["audio": .bool(true), "format": .string("video/mp4"), "sampleRate": .int(48000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "minimax-h3-fl2va-bf16-full-v1@42ed227ee7df40d41602854ae760620d6eb651fe",
              output: .init(modelID: "minimax-h3-fl2va-bf16", task: .video,
                            output: ["audio": .bool(true), "format": .string("video/mp4"), "sampleRate": .int(32000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "010aa0dcb0dfd27b24f0ad07b4dad63e8f9521cc",
              output: .init(modelID: "mrt2-small-export-v1", task: .music,
                            output: ["channels": .int(2), "format": .string("audio/wav"), "sampleRate": .int(48000)],
                            frameRate: 25, requiresFrames: true)),
        .init(revision: "fe8ee7c95883d327a2b7facbbe832a7a53e1344918dc791ca83fc23b08034110",
              output: .init(modelID: "qixuan-2.7.0-bigvgan", task: .music,
                            output: ["channels": .int(1), "format": .string("audio/wav"), "sampleRate": .int(44100)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "85e237c12c027371202489a0ec509ded67b5e4b5",
              output: .init(modelID: "qwen3-tts-12hz-0.6b-customvoice", task: .speech,
                            output: ["channels": .int(1), "format": .string("audio/wav"), "sampleRate": .int(24000)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "da6edc54ddba10bfd79a077102ded687f80e882b",
              output: .init(modelID: "stable-audio-medium", task: .music,
                            output: ["channels": .int(2), "format": .string("audio/wav"), "sampleRate": .int(44100)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "da6edc54ddba10bfd79a077102ded687f80e882b",
              output: .init(modelID: "stable-audio-small-music", task: .music,
                            output: ["channels": .int(2), "format": .string("audio/wav"), "sampleRate": .int(44100)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "da6edc54ddba10bfd79a077102ded687f80e882b",
              output: .init(modelID: "stable-audio-small-sfx", task: .music,
                            output: ["channels": .int(2), "format": .string("audio/wav"), "sampleRate": .int(44100)],
                            frameRate: nil, requiresFrames: false)),
        .init(revision: "37ec512624d61f7aa208f7ea8140a131f93afc9a",
              output: .init(modelID: "wan21-t2v-1.3b-bf16", task: .video,
                            output: ["audio": .bool(false), "format": .string("video/mp4")],
                            frameRate: nil, requiresFrames: false)),
    ]
}
