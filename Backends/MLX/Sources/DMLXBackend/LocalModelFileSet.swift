import DInference
import Foundation
import MLXLMCommon

/// Frozen operational paths for registered Qwen revisions. Sizes come from the
/// corresponding DWorkbench catalog manifests; ModelLibrary owns full digest verification.
package struct LocalModelFileSet: Sendable {
    package let revision: String
    package let files: [String: UInt64]
    package var selection: ModelFileSelection { ModelFileSelection(paths: Set(files.keys)) }
    package var weightNames: [String] { files.keys.filter { $0.hasSuffix(".safetensors") }.sorted() }
    package func admits(_ name: String) -> Bool { files[name] != nil }

    package func validateRequired(in directory: URL) throws {
        try AudioFileSystem.validateDirectory(directory, label: "Fixed Qwen model")
        for (name, expected) in files {
            guard !name.contains("/"), name != ".", name != ".." else {
                throw InferenceFailure.invalidRequest("Invalid fixed model path.")
            }
            let url = directory.appendingPathComponent(name)
            let identity = try AudioFileSystem.regularFile(url, label: name, maximumBytes: expected)
            guard identity.size >= 0, UInt64(identity.size) == expected else {
                throw InferenceFailure.invalidRequest("Fixed model file is missing or changed: \(name)")
            }
        }
    }

    package static func resolve(_ revision: String?) throws -> Self? {
        // Only catalog revisions select a frozen file set. Other revision labels
        // retain the existing metadata and directory validation path.
        guard let revision, let files = catalog[revision] else { return nil }
        return Self(revision: revision, files: files)
    }
}
