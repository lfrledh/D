import DMLXBackend
import DCore
import DInference
import Foundation

extension DiffusionAudioEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? { .stableAudio }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let backend: MLXAudioBackend
        if let engine = context.resources {
            backend = try MLXAudioBackend(configuration: .init(
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
                artifactDirectory: context.artifacts, profile: .smMusic, accessBootstrapRoot: engine.accessRoot,
                confirmDeployment: engine.confirmUnchanged))
        } else {
            guard let local = try developmentBackend(context) else { return [] }
            backend = local
        }
        return [.init(backend, capability: .audio(backend.executionCapability)) { reference, _ in
            let audio = AudioRequest(operation: .generate, prompt: "Model registration", durationSeconds: 6, seed: 42, steps: 8)
            _ = try await backend.estimate(InferenceRequest.freeze(model: reference, input: .audio(audio)))
            return reference
        }]
    }

    private static func developmentBackend(_ context: EngineLaunch) throws -> MLXAudioBackend? {
        #if DEBUG
        guard let url = context.localConfiguration else { return nil }
        struct HostAudioConfiguration: Decodable {
            let pythonExecutable: URL
            let providerScript: URL
            let vendorDirectory: URL
            let modelManifest: URL
            let profile: AudioBackendProfile
            let licenseAcknowledged: Bool? // Legacy config field; not a rights or execution gate.
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 64 * 1024 + 1) ?? Data()
        guard data.count <= 64 * 1024 else {
            throw InferenceFailure.invalidRequest("Local audio engine configuration is too large.")
        }
        let host = try JSONDecoder().decode(HostAudioConfiguration.self, from: data)
        return try MLXAudioBackend(configuration: .init(pythonExecutable: host.pythonExecutable,
            providerScript: host.providerScript, vendorDirectory: host.vendorDirectory,
            modelManifest: host.modelManifest, artifactDirectory: context.artifacts,
            profile: host.profile))
        #else
        return nil
        #endif
    }

}

extension DiffusionAudioEngine: EngineCommandProvider {
    package static var command: EngineCommand {
        .audio(revision: AudioBackendConfiguration.registeredModelRevision,
               profiles: Set(AudioBackendProfile.allCases.map(\.rawValue))) {
            python, script, vendor, manifest, directory, name, accepted, timeout in
            guard let profile = AudioBackendProfile(rawValue: name) else {
                throw InferenceFailure.invalidRequest("Unsupported audio profile")
            }
            return try MLXAudioBackend(configuration: .init(pythonExecutable: python, providerScript: script,
                vendorDirectory: vendor, modelManifest: manifest, artifactDirectory: directory,
                profile: profile, licenseAcknowledged: accepted, timeoutSeconds: timeout))
        }
    }
}
