import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let stableAudio = Self(
        directory: "AudioEngine.dengine", kind: "d-audio-engine", script: "provider/d_audio_backend.py",
        model: "model-manifests/sm-music.json", vendor: "vendor",
        dependencies: ["model-manifests/sm-sfx.json", "model-manifests/medium.json", "provider/d_audio_contract.py",
                       "provider/d_audio_sa3.py"])
}
