import DMLXBackend
import DCore

public extension EnginePackageLayout {
    static let externalVideo = Self(
        directory: "ExternalVideoEngine.dengine", kind: "d-external-video-engine", script: "provider/app_video_driver.py",
        model: "model-manifests/h3-fl2va-bf16.json", vendor: "native",
        dependencies: ["provider/Resources/h3-fl2va-bf16.json",
                       "provider/Resources/ltx23-bf16.json",
                       "provider/Resources/ltx23-q8-test.json",
                       "provider/Resources/ltx25-bf16.json",
                       "model-manifests/ltx25-bf16.json",
                       "provider/d_ltx_gemma3.py",
                       "provider/Patches/ltx23-gemma3-streaming.json",
                       "provider/Patches/ltx25-gemma4-streaming.json",
                       "provider/Patches/ltx-reject-token-truncation.json",
                       "provider/Patches/ltx-raw.json",
                       "provider/Patches/h3-raw.json",
                       "provider/Patches/LTX-MIT-LICENSE.txt",
                       "Licenses/h3-MIT.txt",
                       "Licenses/h3-THIRD_PARTY_NOTICES.md"], nativeTools: ["h3", "h3_shaders.metal"])
}
