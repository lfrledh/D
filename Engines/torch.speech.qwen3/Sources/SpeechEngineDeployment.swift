// Generated from process.json by scripts/check-engine-catalog.py. Do not edit.
#if DEBUG
import DCore
import DMLXBackend

public enum SpeechEngine {}

extension SpeechEngine: EngineFactory {
    public static let engineID = "torch.speech.qwen3"
    private static let layout = EnginePackageLayout(
        directory: "SpeechEngine.dengine", kind: "speech", script: "provider/speech.py",
        model: "model.json", vendor: "provider", dependencies: ["provider/speech_core.py", "provider/d_audio_contract.py", "provider/d_audio_process.py"])
    public static var package: EnginePackageLayout? { layout }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        try SignedAudioProcess.install(context, id: engineID, layout: layout,
            input: .text,
            configuration: ["maxFrames": .int(8192), "maxTokens": .int(1024)], workspace: 4294967296)
    }
}
#endif
