/// Signed package layout supplied by a compiled engine. A model declaration,
/// a project and a user installation cannot set executable paths.
public struct EnginePackageLayout: Sendable, Equatable {
    public let directory, kind, script, model, vendor: String
    public let dependencies: [String]

    public init(directory: String, kind: String, script: String, model: String,
                vendor: String, dependencies: [String]) {
        self.directory = directory
        self.kind = kind
        self.script = script
        self.model = model
        self.vendor = vendor
        self.dependencies = dependencies
    }

    public var required: [String] {
        ["python/bin/python3", script, model, "provider/d_audio_access.py"] + dependencies
    }
}
