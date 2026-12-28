import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let aceMusic = Self(
        directory: "ACEMusicEngine.dengine", kind: "d-ace-music-engine", script: "provider/d_audio_ace_backend.py",
        model: "model-manifests/ace-xl-sft.json", vendor: "vendor",
        dependencies: ["provider/d_ace_ssd.py",
                       "provider/d_audio_ace_contract.py",
                       "provider/d_audio_contract.py",
                       "provider/d_audio_mrt2_contract.py",
                       "provider/d_ace_offline_runtime.py",
                       "vendor/acestep/handler.py",
                       "vendor/LICENSE"],
        maximumFiles: 40_000, maximumManifestBytes: 16 * 1024 * 1024,
        preparation: "provider/d_ace_prepare.py")
}
