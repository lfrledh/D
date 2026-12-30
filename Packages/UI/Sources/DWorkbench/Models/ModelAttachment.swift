import DCore
import DInference
import DInstallation
import Foundation

private struct InstallationView: InstallationReader {
    let root: ModelDirectory
    let allowed: Set<String>

    func read(_ relative: String, maximum: Int) throws -> Data {
        guard allowed.contains(relative), maximum > 0, maximum <= 16 * 1024 * 1024 else { throw AttachmentMismatch() }
        let before = try root.fileIdentity(relative)
        let result = try root.read(relative, maximum: maximum)
        guard try root.fileIdentity(relative) == before else { throw AttachmentMismatch() }
        return result
    }

    func tensorHeader(_ relative: String) throws -> (size: UInt64, data: Data) {
        guard allowed.contains(relative) else { throw AttachmentMismatch() }
        let fd = try root.openFile(relative)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let before = try ModelDirectory.identity(fd, regular: true)
        guard before.size >= 8, let prefix = try handle.read(upToCount: 8), prefix.count == 8 else {
            throw AttachmentMismatch()
        }
        let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
        guard length > 0, length <= 16 * 1024 * 1024, length <= UInt64(before.size - 8),
              let data = try handle.read(upToCount: Int(length)), data.count == Int(length),
              try ModelDirectory.identity(fd, regular: true) == before, try root.fileIdentity(relative) == before else {
            throw AttachmentMismatch()
        }
        return (UInt64(before.size), data)
    }
}

struct ModelAttachment: Sendable {
    private let inspector: any AttachmentInspection.Type
    private let entry: ModelCatalogEntry
    var accounting: any ConversionInspection.Type { inspector }
    var recipe: String { inspector.recipe }
    var retainedFilesDescriptionKey: String? { inspector.retainedFilesDescriptionKey }
    func matches(_ value: String?) -> Bool { value == recipe }
    var directory: String { inspector.directory }
    var completionLeaf: String { inspector.completionLeaf }
    var paths: Set<String> { inspector.leaves }

    static func requiresInspection(_ entry: ModelCatalogEntry) -> Bool {
        ModelPreparationPlan(entry).hasAttachment
    }

    /// Absence of a step is ordinary. A declared but unavailable step is an error.
    static func ifDeclared(_ entry: ModelCatalogEntry) throws -> Self? {
        if ModelConvertedPackage.applies(entry) { _ = try ModelConvertedPackage.inspector(for: entry) }
        guard requiresInspection(entry) else { return nil }
        return try Self(entry)
    }

    init(_ entry: ModelCatalogEntry) throws {
        guard let type = try ModelPreparationPlan(entry).inspector(for: .low) as? any AttachmentInspection.Type else {
            throw ModelLibraryError.unavailable("Installation inspector unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        try self.init(entry, inspector: type)
    }

    init(_ entry: ModelCatalogEntry, inspector: any AttachmentInspection.Type) throws {
        let leaves = inspector.leaves
        guard !inspector.recipe.isEmpty, !leaves.isEmpty, leaves.contains(inspector.completionLeaf),
              try ModelDirectory.parts(inspector.directory).count == 1,
              try leaves.allSatisfy({ try ModelDirectory.parts($0).count == 1 }),
              Set(leaves.map { $0.lowercased() }).count == leaves.count,
              !entry.files.contains(where: { $0.path.split(separator: "/").first?.lowercased() == inspector.directory.lowercased() })
        else { throw Self.invalid() }
        self.entry = entry
        self.inspector = inspector
    }

    private static func invalid() -> ModelLibraryError {
        .integrity("Prepared files do not match the installation recipe.", presentationCode: "model.failure.preparedExactModelMismatch")
    }

    private func sourceView(_ source: ModelDirectory) -> InstallationView {
        .init(root: source, allowed: Set(entry.files.map(\.path)))
    }
    func estimatedDerivedBytes(in source: ModelDirectory) throws -> UInt64 {
        do { return try inspector.estimate(in: sourceView(source)) }
        catch is AttachmentMismatch { throw Self.invalid() }
    }

    func requiredFiles(in root: ModelDirectory) throws -> [ModelFile] {
        let derived = try root.child(directory)
        return try entry.files + derivedFiles(in: derived, source: root).map {
            .init(path: directory + "/" + $0.path, size: $0.size, sha256: $0.sha256)
        }
    }

    func derivedFiles(in derived: ModelDirectory, source: ModelDirectory) throws -> [ModelFile] {
        func file(_ f: ModelFile) -> AttachmentFile { .init(path: f.path, size: f.size, sha256: f.sha256) }
        let files: [AttachmentFile]
        do {
            files = try inspector.inspect(InstallationView(root: derived, allowed: paths), source: sourceView(source),
                                          files: entry.files.map(file), previous: LegacyDecoderInventory.previous(entry).map(file))
        } catch is AttachmentMismatch { throw Self.invalid() }
        guard files.count == paths.count, Set(files.map(\.path)) == paths,
              files.allSatisfy({ $0.size > 0 && $0.sha256.utf8.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) }) else {
            throw Self.invalid()
        }
        return files.map { .init(path: $0.path, size: $0.size, sha256: $0.sha256) }
    }
}

public extension ModelResource {
    /// Visibility only. Cleanup rechecks the exact installation, lease and
    /// rebuild source on disk. A complete converted package is never an attachment.
    func showsAttachmentCleanup(for entry: ModelCatalogEntry?) -> Bool {
        guard record.storage == .managed, let recipe = control.preparationRecipe else { return false }
        if let entry {
            guard entry.id == record.catalogID, entry.revision == record.revision,
                  let attachment = try? ModelAttachment(entry) else { return false }
            return attachment.matches(recipe)
        }
        // Withdrawn catalogs can lack a display entry. Preserve access to the
        // existing cleanup action for known attachment receipts only.
        return SignedInspections.all.contains { id, type in
            guard id == type.engine, let attachment = type as? any AttachmentInspection.Type else { return false }
            return attachment.recipe == recipe
        }
    }
}
