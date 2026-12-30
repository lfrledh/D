import DInference
import DInstallation
import Foundation

// Keep generic catalog and digest verification independent of image formats.
// These calls run in the same verification jobs as the full hashes. Only
// signed tensor layouts require an additional bounded read of their metadata.
extension ModelDirectory {
    func verifyInstallation(_ entry: ModelCatalogEntry, files: [ModelFile]) throws -> [String: ModelFileIdentity] {
        let verified = try verify(files)
        if let layout = try tensorLayout(entry) {
            try inspect(layout, verified: verified)
            try Task.checkCancellation()
            guard try entries(expectedPaths: Set(verified.keys)) == verified else {
                throw ModelLibraryError.integrity("Model files changed during tensor verification.",
                    presentationCode: "model.failure.modelDirectoryChangedDuringValidation")
            }
        }
        return verified
    }

    func verifyRequiredInstallation(_ entry: ModelCatalogEntry) throws -> ModelRequiredTree {
        let verified = try verifyRequired(entry.files)
        if let layout = try tensorLayout(entry) {
            try inspect(layout, verified: verified.files)
            try Task.checkCancellation()
            guard try requiredTree(paths: Set(verified.files.keys)) == verified else {
                throw ModelLibraryError.integrity("Model files changed during tensor verification.",
                    presentationCode: "model.failure.requiredFilesChangedDuringValidation")
            }
        }
        return verified
    }
    private func tensorLayout(_ entry: ModelCatalogEntry) throws -> EngineDeclaration.TensorLayout? {
        // Use the trusted catalog even when a repaired file list was supplied.
        // Preserve historic IDs and aliases but never accept a format from disk.
        let catalog = try DeclaredModel.catalog.get()
        let hasWeights = entry.files.contains { $0.path.hasSuffix(".safetensors") || $0.path == "model_index.json" }
        let matches = catalog.models.filter { row in
            guard let layout = row.tensorLayout, hasWeights || entry.repository == row.repository else { return false }
            return row.id == entry.id || (layout.matchArchivedRevision && row.revision == entry.revision)
                || (layout.archivedProfile != nil && entry.workflowProfileID == layout.archivedProfile)
        }
        guard matches.count <= 1 else { throw invalid("model_index.json") }
        return matches.first?.tensorLayout
    }

    private func inspect(_ layout: EngineDeclaration.TensorLayout, verified: [String: ModelFileIdentity]) throws {
        do {
            try layout.verify(paths: Set(verified.keys), metadata: { path in
                try read(path, maximum: 4 * 1024 * 1024)
            }, readHeader: { path in
                guard let identity = verified[path] else { throw invalid(path) }
                return try header(path, identity: identity)
            })
        } catch let error as TensorLayoutFailure {
            throw invalid(error.path)
        }
    }

    private func header(_ path: String, identity: ModelFileIdentity) throws -> (Data, Int) {
        let fd = try openFile(path)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard try ModelDirectory.identity(fd, regular: true) == identity,
              let prefix = try handle.read(upToCount: 8), prefix.count == 8 else { throw invalid(path) }
        let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
        guard length > 0, length <= 4 * 1024 * 1024, identity.size > 8 + Int64(length),
              let data = try handle.read(upToCount: Int(length)), data.count == Int(length) else { throw invalid(path) }
        guard try ModelDirectory.identity(fd, regular: true) == identity else { throw invalid(path) }
        return (data, Int(identity.size) - 8 - Int(length))
    }

    private func invalid(_ path: String) -> ModelLibraryError {
        .integrity("Invalid image weight layout: \(path)", presentationCode: TensorLayoutFailure.presentationCode,
                   arguments: ["path": path])
    }
}
