import Darwin
import CryptoKit
import DInference
import Foundation
import CoreFoundation

/// Explicit preparation of the fixed ACE F32 decoder files. The caller owns publication of
/// the private destination after this method returns successfully.
public struct ACEModelPreparationConfiguration: Sendable {
    public let pythonExecutable: URL
    public let providerScript: URL
    public let accessBootstrapRoot: URL?
    public let modelManifest: URL
    public let vendorDirectory: URL
    public let reusablePreparationRoot: URL?
    public let timeoutSeconds: Double
    public let cancellationGraceSeconds: Double

    public init(pythonExecutable: URL, providerScript: URL, modelManifest: URL, vendorDirectory: URL, reusablePreparationRoot: URL? = nil, accessBootstrapRoot: URL? = nil,
                timeoutSeconds: Double = 43_200, cancellationGraceSeconds: Double = 30) {
        self.pythonExecutable = pythonExecutable
        self.providerScript = providerScript
        self.modelManifest = modelManifest; self.vendorDirectory = vendorDirectory; self.reusablePreparationRoot = reusablePreparationRoot
        self.accessBootstrapRoot = accessBootstrapRoot
        self.timeoutSeconds = timeoutSeconds
        self.cancellationGraceSeconds = cancellationGraceSeconds
    }
}

public actor ACEModelPreparation {
    private let configuration: ACEModelPreparationConfiguration
    private var executing = false
    private var drained = true
    private var permit: UUID?
    private var access: AudioProviderAccess?
    private var scopedURLs: [URL] = []
    private var privateRun: (url: URL, device: dev_t, inode: ino_t)?

    public init(configuration: ACEModelPreparationConfiguration) throws {
        guard configuration.timeoutSeconds.isFinite, configuration.timeoutSeconds > 0,
              configuration.cancellationGraceSeconds.isFinite, configuration.cancellationGraceSeconds > 0 else {
            throw InferenceFailure.invalidRequest("ACE preparation deadlines must be positive and finite.")
        }
        self.configuration = configuration
    }

    public func prepare(source: URL, destination: URL) async throws {
        guard !executing, permit == nil, drained else {
            throw InferenceFailure.backendFailed("Previous ACE preparation has not fully drained.")
        }
        executing = true
        defer { executing = false }
        do {
            try await prepareOwned(source: source, destination: destination)
        } catch {
            let primary = error
            do { try await finishAfterDrain() }
            catch {
                throw InferenceFailure.backendFailed("ACE preparation failed: \(primary.localizedDescription); access cleanup: \(error.localizedDescription)")
            }
            throw primary
        }
        try await finishAfterDrain()
    }

    private func finishAfterDrain() async throws {
        guard drained else { return } // Quarantine keeps access and process-wide permit.
        var cleanupFailure: Error?
        if let access {
            self.access = nil
            do { try access.finish() }
            catch { cleanupFailure = error } // Retain unknown files, but a drained child owns no GPU work.
        }
        for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
        scopedURLs.removeAll()
        if let permit {
            self.permit = nil
            await MLXExecutionLease.shared.relinquish(permit)
        }
        if let run = privateRun {
            var identity = stat()
            if lstat(run.url.path, &identity) == 0, identity.st_dev == run.device, identity.st_ino == run.inode,
               identity.st_mode & S_IFMT == S_IFDIR,
               (try? FileManager.default.contentsOfDirectory(atPath: run.url.path)) == ["tmp"],
               (try? FileManager.default.contentsOfDirectory(atPath: run.url.appendingPathComponent("tmp").path))?.isEmpty == true,
               rmdir(run.url.appendingPathComponent("tmp").path) == 0, rmdir(run.url.path) == 0 {
                privateRun = nil
            } else {
                cleanupFailure = InferenceFailure.backendFailed("ACE preparation temporary directory changed; retained.")
            }
        }
        if let cleanupFailure { throw cleanupFailure }
    }

    private func prepareOwned(source: URL, destination: URL) async throws {
        try Task.checkCancellation()
        let source = try AudioFileSystem.absoluteLocal(source, label: "ACE original source")
        let destination = try AudioFileSystem.absoluteLocal(destination, label: "ACE private destination")
        let parent = destination.deletingLastPathComponent()
        try AudioFileSystem.validateDirectory(source, label: "ACE original source")
        try AudioFileSystem.validateDirectory(parent, label: "ACE destination parent")
        guard !AudioFileSystem.overlaps(source, destination), destination.lastPathComponent != "." else {
            throw InferenceFailure.invalidRequest("ACE originals and prepared output must be separate.")
        }
        var named = stat()
        if Darwin.lstat(destination.path, &named) == 0 {
            throw InferenceFailure.invalidRequest("ACE preparation never overwrites a destination.")
        }
        guard errno == ENOENT else {
            throw InferenceFailure.backendFailed("Cannot inspect ACE preparation destination.")
        }
        guard FileManager.default.isExecutableFile(atPath: configuration.pythonExecutable.path) else {
            throw InferenceFailure.invalidRequest("ACE preparation Python is unavailable.")
        }
        _ = try AudioFileSystem.readRegularFile(configuration.providerScript,
            label: "ACE preparation provider", maximumBytes: 1_048_576)
        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token, preparingModel: true)
        permit = token
        try Task.checkCancellation()
        for url in [source, parent, configuration.vendorDirectory] where url.startAccessingSecurityScopedResource() {
            scopedURLs.append(url)
        }
        // Empty temporary directories are retired after child drain. Unknown
        // contents are retained, never included in the published model.
        let run = parent.appendingPathComponent(".ace-prepare-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var runIdentity = stat()
        guard lstat(run.path, &runIdentity) == 0 else { throw InferenceFailure.backendFailed("Cannot inspect ACE preparation directory.") }
        privateRun = (run, runIdentity.st_dev, runIdentity.st_ino)
        let temporary = run.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var arguments = ["-B", configuration.providerScript.path,
                         "--source", source.path, "--destination", destination.path,
                         "--manifest", configuration.modelManifest.path,
                         "--vendor", configuration.vendorDirectory.path]
        var allowed = [source, parent, configuration.vendorDirectory]
        if let reuse = configuration.reusablePreparationRoot, FileManager.default.fileExists(atPath: reuse.path) {
            try AudioFileSystem.validateDirectory(reuse, label: "Existing ACE preparation")
            arguments += ["--reuse-root", reuse.path]
            allowed.append(reuse)
        }
        if let bootstrap = configuration.accessBootstrapRoot {
            access = try AudioProviderAccess.prepare(root: bootstrap, runID: token,
                directories: allowed)
            arguments += ["--access-manifest", access!.manifest.path, "--access-run-id", token.uuidString.lowercased()]
        }
        let environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
                           "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1",
                           "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1",
                           "HF_HOME": run.appendingPathComponent("cache/hf").path,
                           "XDG_CACHE_HOME": run.appendingPathComponent("cache").path,
                           "TMPDIR": temporary.path, "D_TEST_TEMP_DIR": temporary.path,
                           "PYTHONPYCACHEPREFIX": run.appendingPathComponent("pycache").path]
        let terminal = try await ExternalVideoProcess(executable: configuration.pythonExecutable,
            arguments: arguments, environment: environment, currentDirectory: access?.directory ?? run,
            timeoutSeconds: configuration.timeoutSeconds,
            cancellationGraceSeconds: configuration.cancellationGraceSeconds).run()
        drained = terminal.fullyDrained
        guard drained else {
            throw InferenceFailure.resourceCleanupUnconfirmed(
                "ACE preparation child cleanup is unconfirmed; permit retained. PID \(terminal.processID.map(String.init) ?? "unknown"). \(terminal.stderrTail)")
        }
        switch terminal.reason {
        case .cancelled: throw CancellationError()
        case .timedOut: throw InferenceFailure.backendFailed("ACE preparation timed out. \(terminal.stderrTail)")
        case .cleanupUnconfirmed:
            throw InferenceFailure.backendFailed("ACE preparation child contract failed. \(terminal.stderrTail)")
        case .exited: break
        }
        guard terminal.exitCode == 0 else {
            throw InferenceFailure.backendFailed("ACE preparation failed (exit \(terminal.exitCode.map(String.init) ?? "unknown")). \(terminal.stderrTail)")
        }
        try Task.checkCancellation()
        try AudioFileSystem.validateDirectory(destination, label: "Prepared ACE model files")
        try Task.checkCancellation()
    }
}
