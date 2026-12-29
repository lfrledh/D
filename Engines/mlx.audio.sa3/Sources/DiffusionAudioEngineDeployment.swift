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
            let root = engine.modelManifest.deletingLastPathComponent()
            let configs = try context.models.map { spec -> AudioBackendConfiguration in
                guard spec.engine.id == engineID,
                      case .string(let raw)? = spec.engine.config["profile"],
                      let profile = AudioBackendProfile(rawValue: raw) else {
                    throw InferenceFailure.invalidRequest("Invalid audio profile")
                }
                return .init(pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                    vendorDirectory: engine.vendorDirectory,
                    modelManifest: root.appendingPathComponent(profile.rawValue + ".json"),
                    artifactDirectory: context.artifacts, profile: profile, accessBootstrapRoot: engine.accessRoot,
                    confirmDeployment: engine.confirmUnchanged)
            }
            let implementation = try DiffusionAudioEngine(configurations: configs)
            backend = try MLXAudioBackend(implementation: implementation, id: engineID,
                directory: context.artifacts, mode: .subprocess, defaultBudget: context.budget) { _, _ in
                    throw InferenceFailure.invalidRequest("Audio requires an explicit model declaration")
                }
        } else {
            guard let local = try developmentBackend(context) else { return [] }
            backend = local
        }
        return [.init(backend, capability: .task) { reference, spec in
            guard backend.declarations.contains(spec), spec.offered else {
                throw InferenceFailure.inputIntegrityChanged("Unregistered audio declaration")
            }
            _ = try await backend.implementation.inspect(reference, residency: .full, declaration: spec)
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
