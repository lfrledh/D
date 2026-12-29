import DInference
import Foundation
import MLXLMCommon

/// Use the signed declarations for local reads. Full digest checks belong to ModelLibrary.
package struct LocalModelFileSet: Sendable {
    package let revision: String
    package let files: [String: UInt64]
    package var selection: ModelFileSelection { ModelFileSelection(paths: Set(files.keys)) }
    package var weightNames: [String] { files.keys.filter { $0.hasSuffix(".safetensors") }.sorted() }
    package func admits(_ name: String) -> Bool { files[name] != nil }

    package func validateRequired(in directory: URL) throws {
        try AudioFileSystem.validateDirectory(directory, label: "Fixed text model")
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

    package static func declaration(_ revision: String) throws -> EngineDeclaration? {
        try declaration(revision, among: SignedEngineIndex.catalog.get().models)
    }

    static func declaration(_ revision: String, among models: [EngineDeclaration]) throws -> EngineDeclaration? {
        let candidates = models.filter { spec in
            spec.revision == revision && spec.tasks.contains { $0.task == .text }
        }
        guard candidates.count <= 1 else {
            throw InferenceFailure.invalidRequest("Ambiguous installed text revision.")
        }
        return candidates.first
    }

    package static func resolve(_ revision: String?) throws -> Self? {
        guard let revision, let model = try declaration(revision) else { return nil }
        var files = [String: UInt64]()
        for file in model.files {
            guard files.updateValue(file.size, forKey: file.path) == nil else {
                throw InferenceFailure.invalidRequest("Duplicate text model path.")
            }
        }
        return Self(revision: revision, files: files)
    }
}
