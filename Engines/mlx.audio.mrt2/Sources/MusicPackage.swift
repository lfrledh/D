import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let mrt2Music = Self(
        directory: "MRT2MusicEngine.dengine", kind: "d-mrt2-music-engine",
        script: "provider/d_audio_mrt2_backend.py", model: "model-manifests/mrt2-small.json", vendor: "vendor",
        dependencies: ["provider/d_audio_contract.py", "provider/d_audio_mrt2_contract.py", "provider/d_mrt2_export.py"])
}
