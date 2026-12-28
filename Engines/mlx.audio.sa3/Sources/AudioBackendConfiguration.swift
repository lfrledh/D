import DMLXBackend
import DCore
import Darwin
import DInference
import Foundation

public enum AudioBackendProfile: String, CaseIterable, Codable, Sendable {
    case smMusic = "sm-music"
    case smSFX = "sm-sfx"
    case medium
}

/// Explicit host-owned launch configuration. Constructing this value performs no I/O and
/// does not imply that model terms have been accepted.
public struct AudioBackendConfiguration: Sendable {
    public static let registeredModelRevision = "da6edc54ddba10bfd79a077102ded687f80e882b"
    public let pythonExecutable: URL
    public let providerScript: URL
    public let vendorDirectory: URL
    public let modelManifest: URL
    public let artifactDirectory: URL
    public let profile: AudioBackendProfile
    /// Legacy source compatibility only. Not evidence of rights and not an execution gate.
    public let licenseAcknowledged: Bool
    public let timeoutSeconds: Double
    public let cancellationGraceSeconds: Double
    /// Private application-container root; nil retains the standalone CLI launch path.
    public let accessBootstrapRoot: URL?
    /// Host-owned checks; neither closure requests new system permissions.
    public let confirmDeployment: (@Sendable () throws -> Void)?
    /// Legacy callback retained for source compatibility; the backend does not invoke it.
    public let modelUseAcknowledged: (@Sendable () async -> Bool)?

    public init(
        pythonExecutable: URL,
        providerScript: URL,
        vendorDirectory: URL,
        modelManifest: URL,
        artifactDirectory: URL,
        profile: AudioBackendProfile,
        licenseAcknowledged: Bool = false,
        timeoutSeconds: Double = 600,
        cancellationGraceSeconds: Double = 15,
        accessBootstrapRoot: URL? = nil,
        confirmDeployment: (@Sendable () throws -> Void)? = nil,
        modelUseAcknowledged: (@Sendable () async -> Bool)? = nil
    ) {
        self.pythonExecutable = pythonExecutable
        self.providerScript = providerScript
        self.vendorDirectory = vendorDirectory
        self.modelManifest = modelManifest
        self.artifactDirectory = artifactDirectory
        self.profile = profile
        self.licenseAcknowledged = licenseAcknowledged
        self.timeoutSeconds = timeoutSeconds
        self.cancellationGraceSeconds = cancellationGraceSeconds
        self.accessBootstrapRoot = accessBootstrapRoot
        self.confirmDeployment = confirmDeployment
        self.modelUseAcknowledged = modelUseAcknowledged
    }
}

struct ValidatedAudioConfiguration: Sendable {
    let pythonExecutable: URL
    let providerScript: URL
    let vendorDirectory: URL
    let modelManifest: URL
    let artifactDirectory: URL
    let profile: AudioBackendProfile
    let timeoutSeconds: Double
    let cancellationGraceSeconds: Double
}

extension AudioFileSystem {
    static func validate(_ configuration: AudioBackendConfiguration, modelDirectory: URL,
                         source: URL?) throws -> ValidatedAudioConfiguration {
        guard configuration.timeoutSeconds.isFinite, configuration.timeoutSeconds > 0,
              configuration.cancellationGraceSeconds.isFinite,
              configuration.cancellationGraceSeconds > 0 else {
            throw InferenceFailure.invalidRequest("Audio timeout and cancellation grace must be finite and positive.")
        }

        // The Python executable is the sole path for which a trusted host may supply a
        // system symlink. Resolve it first, then apply the same no-symlink walk.
        let suppliedPython = try absoluteLocal(configuration.pythonExecutable, label: "Python executable")
        let python = suppliedPython.resolvingSymlinksInPath().standardizedFileURL
        _ = try regularFile(python, label: "Python executable", maximumBytes: nil)
        guard Darwin.access(python.path, X_OK) == 0 else {
            throw invalidFile("Python executable is not executable")
        }

        let provider = try absoluteLocal(configuration.providerScript, label: "Audio provider script")
        _ = try regularFile(provider, label: "Audio provider script", maximumBytes: 16 * 1024 * 1024)
        let vendor = try absoluteLocal(configuration.vendorDirectory, label: "Audio vendor directory")
        try validateDirectory(vendor, label: "Audio vendor directory")
        let manifest = try absoluteLocal(configuration.modelManifest, label: "Audio model manifest")
        _ = try regularFile(manifest, label: "Audio model manifest", maximumBytes: 1_048_576)
        let artifacts = try absoluteLocal(configuration.artifactDirectory, label: "Audio artifact directory")
        try validateDirectory(artifacts, label: "Audio artifact directory")
        let model = try absoluteLocal(modelDirectory, label: "Audio model directory")
        try validateDirectory(model, label: "Audio model directory")
        guard !overlaps(model, vendor) else {
            throw InferenceFailure.invalidRequest("Audio model and vendor directories must be separate.")
        }

        var protectedInputs = [model, vendor, provider, manifest]
        if let source {
            let source = try absoluteLocal(source, label: "Audio source")
            _ = try regularFile(source, label: "Audio source", maximumBytes: 512 * 1024 * 1024)
            protectedInputs.append(source)
            guard !overlaps(source, model), !overlaps(source, vendor) else {
                throw InferenceFailure.invalidRequest("Audio source must be outside model and vendor directories.")
            }
        }
        guard protectedInputs.allSatisfy({ !overlaps(artifacts, $0) }) else {
            throw InferenceFailure.invalidRequest(
                "Audio artifact directory must be separate from model, vendor, manifest, provider, and source paths.")
        }

        return ValidatedAudioConfiguration(
            pythonExecutable: python, providerScript: provider, vendorDirectory: vendor,
            modelManifest: manifest, artifactDirectory: artifacts, profile: configuration.profile,
            timeoutSeconds: configuration.timeoutSeconds,
            cancellationGraceSeconds: configuration.cancellationGraceSeconds)
    }
}
