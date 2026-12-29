import DCore
import DInference
import DRuntime
import Foundation

/// This index ships inside the code signature. Never use a type or executable
/// name supplied by an installation, a document or a remote model catalog.
public enum SignedEngineIndex {
    package static func manifest(named resource: String) -> URL? {
        Bundle.module.url(forResource: resource, withExtension: "json")
    }

    public static let catalog = Result<EngineCatalog, Error> {
        guard let url = Bundle.module.url(forResource: "engine-catalog", withExtension: "json") else {
            throw InferenceFailure.invalidRequest("Missing engine catalog")
        }
        return try JSONDecoder().decode(EngineCatalog.self, from: Data(contentsOf: url)).forCurrentBuild
    }
}

public struct EngineResources: Sendable {
    public let package: EnginePackageLayout
    public let pythonExecutable, providerScript, vendorDirectory, modelManifest, accessRoot: URL
    public let preparationScript: URL?
    public let tool: @Sendable (String) -> URL?
    public let confirmUnchanged: @Sendable () throws -> Void

    public init(package: EnginePackageLayout, pythonExecutable: URL, providerScript: URL, vendorDirectory: URL, modelManifest: URL,
                accessRoot: URL, preparationScript: URL?, tool: @escaping @Sendable (String) -> URL?,
                confirmUnchanged: @escaping @Sendable () throws -> Void) {
        self.package = package
        self.pythonExecutable = pythonExecutable
        self.providerScript = providerScript
        self.vendorDirectory = vendorDirectory
        self.modelManifest = modelManifest
        self.accessRoot = accessRoot
        self.preparationScript = preparationScript
        self.tool = tool
        self.confirmUnchanged = confirmUnchanged
    }
}

/// Preparation retains the exact signed resource handles, never a project or
/// the session that owns the model library. The caller owns staging and publish.
public typealias EngineConversion = @Sendable (_ modelID: String, _ revision: String,
                                              _ source: URL, _ destination: URL) async throws -> Void

public typealias EngineTextPreview = @Sendable (ModelReference, TextRequest) async throws -> TextTemplatePreview

public protocol EngineFactory: Sendable {
    static var textPreview: EngineTextPreview? { get }
    static var engineID: String { get }
    static func install(_ context: EngineLaunch) throws -> [EngineInstallation]
    static var package: EnginePackageLayout? { get }
    static func conversion(resources: EngineResources, workspace: URL) throws -> EngineConversion?
}

public extension EngineFactory {
    static var textPreview: EngineTextPreview? { nil }
    static var package: EnginePackageLayout? { nil }
    static func conversion(resources: EngineResources, workspace: URL) throws -> EngineConversion? { nil }
}

public struct EngineLaunch: Sendable {
    public let models: [EngineDeclaration]
    public let artifacts: URL
    public let budget: UInt64
    public let resources: EngineResources?
    public let observer: @Sendable (MLXLifecycleEvent) async -> Void
    public let localConfiguration: URL?

    public init(models: [EngineDeclaration], artifacts: URL, budget: UInt64, resources: EngineResources?,
                localConfiguration: URL?, observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void) {
        self.models = models
        self.artifacts = artifacts
        self.budget = budget
        self.resources = resources
        self.localConfiguration = localConfiguration
        self.observer = observer
    }
}

/// The host binds validators to exact model declarations. No device is
/// acquired here. Validation, inference and cleanup share one backend owner.
public struct EngineInstallation: Sendable {
    public enum Capability: Sendable {
        case text(TextExecutionCapability)
        case image(ImageExecutionCapability, reference: ExecutionProfileReference?)
        case audio(AudioExecutionCapability)
        case video(VideoExecutionCapability)
        case task
    }

    public let backend: any InferenceBackend
    /// Reuse the engine's lossless argument projection without acquiring a device.
    public let mediaInvocation: @Sendable (InferenceRequest) throws -> EngineInvocation
    public let models: [EngineDeclaration]
    public let capability: Capability
    public let validate: @Sendable (ModelReference, EngineDeclaration) async throws -> ModelReference
    public let cleanup: @Sendable () async throws -> Void

    public init<E: ModelEngine>(_ backend: NativeEngineHost<E>, capability: Capability = .task,
                cleanup: @escaping @Sendable () async throws -> Void = {},
                validate: @escaping @Sendable (ModelReference, EngineDeclaration) async throws -> ModelReference) {
        self.backend = backend
        self.mediaInvocation = { request in
            let bound = try backend.projected(request)
            guard case .declared(let call) = bound.input, call.task.resultMediaType != nil,
                  bound.model == request.model, bound.id == request.id else {
                throw InferenceFailure.inputIntegrityChanged("Invalid media binding")
            }
            return call
        }
        self.models = backend.declarations
        self.capability = capability
        self.cleanup = cleanup
        self.validate = validate
    }
}

extension EngineLaunch {
    /// Signed helpers accept only a validated invocation. Their resource and
    /// installation checks remain owned by each adapter.
    package func declaredProcess<E: ModelEngine>(
        _ implementation: E, id: String
    ) throws -> NativeEngineHost<E> {
        try NativeEngineHost(implementation: implementation, id: id,
                             directory: artifacts, mode: .subprocess, defaultBudget: budget) { request, _ in
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
    }
}
