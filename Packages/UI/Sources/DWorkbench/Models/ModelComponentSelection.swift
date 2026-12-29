import DInference
import Foundation

extension ModelLibrary {
    static func componentNames(_ entry: ModelCatalogEntry) -> (String, String)? {
        guard entry.preparation == .none, !entry.localPreparedOnly,
              let spec = entry.installationDeclaration, spec.localArchive == true,
              case .array(let source)? = spec.engine.config["componentDirectories"], source.count == 2,
              case .string(let first) = source[0], case .string(let second) = source[1],
              first != second, [first, second].allSatisfy({ name in
                  !name.isEmpty && ![".", ".."].contains(name) && !name.contains("/") &&
                  entry.files.contains(where: { $0.path.hasPrefix(name + "/") })
              }),
              entry.files.allSatisfy({ $0.path.hasPrefix(first + "/") || $0.path.hasPrefix(second + "/") })
        else { return nil }
        return (first, second)
    }

    static func componentSelection(_ entry: ModelCatalogEntry, in directory: ModelDirectory, grant: Data) throws -> ModelLocalFileSelection? {
        guard let names = componentNames(entry) else { return nil }
        let files = componentFiles(entry, prefix: names.0 + "/")
        guard let tree = try? directory.requiredTree(paths: Set(files.map(\.path))),
              files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) }) else { return nil }
        return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
            supportsOriginal: false, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity,
            components: .init(primary: names.0, supplemental: names.1, primaryGrant: grant), originalTree: tree)
    }

    public func selectCompanion(_ selection: ModelLocalFileSelection, at url: URL) throws -> ModelLocalFileSelection {
        if selection.requiresComponent { return try selectLocalComponent(selection, at: url) }
        return try selectLocalTextEncoder(selection, at: url)
    }

    public func selectLocalComponent(_ selection: ModelLocalFileSelection, at url: URL) throws -> ModelLocalFileSelection {
        try requireOffered(selection.catalogID)
        let entry = try catalogEntry(selection.catalogID)
        guard entry.revision == selection.revision, let names = Self.componentNames(entry),
              var parts = selection.components, parts.primary == names.0, parts.supplemental == names.1,
              !selection.supportsOriginal, !selection.prepared else { throw ModelLibraryError.unsupportedLocalFiles }
        let scope = try ModelScopedLocation(url, readOnly: true)
        defer { withExtendedLifetime(scope) {} }
        let directory = try ModelDirectory(scope.url)
        try requireOutsideLibraryStorage(directory)
        try checkAttachmentSelection(directory, reusingCopyFor: entry.id)
        let files = Self.componentFiles(entry, prefix: names.1 + "/")
        let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
        guard !directory.identity.sameNode(selection.rootIdentity),
              files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) })
        else { throw ModelLibraryError.unsupportedLocalFiles }
        parts.other = directory.url
        parts.secondaryGrant = scope.bookmark
        parts.identity = directory.identity
        parts.tree = tree
        var choice = selection
        choice.components = parts
        return choice
    }

    func matchingComponentCopy(_ entry: ModelCatalogEntry, roots: [ModelFileIdentity]) -> StoredRecord? {
        disk.records.first { item in
            item.record.catalogID == entry.id && item.record.revision == entry.revision &&
            item.record.storage == .managed && item.record.registrationState == .registered &&
            item.localSourceRoots?.count == roots.count &&
            zip(item.localSourceRoots ?? [], roots).allSatisfy { $0.sameNode($1) } &&
            item.control?.role == .original && item.control?.fileState == .verified &&
            item.control?.automaticRegistrationRevoked != true && item.deletion == nil
        }
    }
}
