/// Signed package layout supplied by a compiled engine. A model declaration,
/// a project and a user installation cannot set executable paths.
public struct EnginePackageLayout: Sendable, Equatable {
    public let directory, kind, script, model, vendor: String
    public let dependencies: [String]
    public let nativeTools: [String]
    public let maximumFiles: Int
    public let maximumManifestBytes: Int
    public let preparation: String?
    public let preparationDependencies: [String]

    public init(directory: String, kind: String, script: String, model: String,
                vendor: String, dependencies: [String], maximumFiles: Int = 10_000,
                nativeTools: [String] = [], maximumManifestBytes: Int = 4 * 1024 * 1024,
                preparation: String? = nil, preparationDependencies: [String] = []) {
        self.maximumManifestBytes = maximumManifestBytes
        self.nativeTools = nativeTools
        self.maximumFiles = maximumFiles
        self.preparation = preparation
        self.preparationDependencies = preparationDependencies
        self.directory = directory
        self.kind = kind
        self.script = script
        self.model = model
        self.vendor = vendor
        self.dependencies = dependencies
    }

    public var required: [String] {
        ["python/bin/python3", script, model, "provider/d_audio_access.py"] + dependencies
            + nativeTools.map { vendor + "/" + $0 } + [preparation].compactMap { $0 }
    }
}
