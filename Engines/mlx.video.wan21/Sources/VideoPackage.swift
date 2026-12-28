import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let video = Self(
        directory: "VideoEngine.dengine", kind: "d-video-engine", script: "provider/d_video_run.py",
        model: "model-manifests/wan21.json", vendor: "Vendor",
        dependencies: ["provider/d_video_model.py", "Vendor/wan21/__init__.py",
                       "Vendor/wan21/PROVENANCE.json", "Vendor/wan21/LICENSE-MIT.txt",
                       "Vendor/wan21/LICENSE-WAN-APACHE-2.0.txt"], maximumFiles: 20_000,
        preparation: "provider/d_video_prepare.py",
        preparationDependencies: ["python/lib/python3.12/site-packages/torch/__init__.py",
                                  "python/lib/python3.12/site-packages/safetensors/__init__.py"])
}
