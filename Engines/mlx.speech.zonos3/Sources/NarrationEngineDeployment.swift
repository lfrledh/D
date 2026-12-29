// Generated from process.json by scripts/check-engine-catalog.py. Do not edit.
#if DEBUG || D_EXTENSION_QA
import DCore
import DInference
import DMLXBackend

public enum NarrationEngine {}

extension NarrationEngine: EngineFactory {
    private static let descriptor = BackendDescriptor(id: "mlx.speech.zonos3", version: "1", capabilities: [.audioGeneration])
    public static var engineID: String { descriptor.id }
    private static let layout = EnginePackageLayout(
        directory: "NarrationEngine.dengine", kind: "narration", script: "provider/synthesize.py",
        model: "model.json", vendor: "provider", dependencies: ["provider/d_audio_process.py", "provider/d_audio_contract.py", "provider/zonos/__init__.py", "provider/zonos/backbone.py", "provider/zonos/base.py", "provider/zonos/codec.py", "provider/zonos/config.py", "provider/zonos/gdn_kernel.py", "provider/zonos/generation.py", "provider/zonos/model.py", "provider/zonos/textnorm.py", "provider/zonos/weights.py"])
    public static var package: EnginePackageLayout? { layout }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        try SignedAudioProcess.install(context, descriptor: descriptor, layout: layout,
            input: .text,
            configuration: ["maxTokens": .int(2000), "sampleRate": .int(44100)], workspace: 4294967296)
    }
}
#endif
