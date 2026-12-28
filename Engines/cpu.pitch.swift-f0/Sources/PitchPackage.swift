import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let pitch = Self(
        directory: "PitchEngine.dengine", kind: "d-pitch-engine", script: "provider/d_pitch_analysis_backend.py",
        model: "model-manifests/swift-f0.json", vendor: "python/lib/python3.12/site-packages/swift_f0",
        dependencies: ["python/lib/python3.12/site-packages/swift_f0/core.py"])
}
