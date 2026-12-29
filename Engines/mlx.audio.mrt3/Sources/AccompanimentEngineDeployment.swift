// Generated from process.json by scripts/check-engine-catalog.py. Do not edit.
#if DEBUG || D_EXTENSION_QA
import DCore
import DInference
import DMLXBackend

public enum AccompanimentEngine {}

extension AccompanimentEngine: EngineFactory {
    private static let descriptor = BackendDescriptor(id: "mlx.audio.mrt3", version: "1", capabilities: [.audioGeneration])
    public static var engineID: String { descriptor.id }
    private static let layout = EnginePackageLayout(
        directory: "AccompanimentEngine.dengine", kind: "accompaniment", script: "provider/accompany.py",
        model: "model.json", vendor: "provider", dependencies: ["provider/d_mrt3_export.py", "provider/d_mrt2_export.py", "provider/d_audio_contract.py", "provider/d_audio_process.py"])
    public static var package: EnginePackageLayout? { layout }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        try SignedAudioProcess.install(context, descriptor: descriptor, layout: layout,
            input: .conditioned(maximumBytes: 4096, seconds: 120, allowed: ["role": ["bass", "drums", "other"]]),
            configuration: ["maxSourceSeconds": .int(120), "sampleRate": .int(48000)], workspace: 4294967296)
    }
}
#endif
