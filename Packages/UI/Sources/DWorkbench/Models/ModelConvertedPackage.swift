import Darwin
import DCore
import DInference
import DInstallation
import Foundation

/// An acquisition-time converter publishes a complete, independently verified
/// execution package. Its trusted inspector owns the format, never the writes.
enum ModelConvertedPackage {
    static func applies(_ entry: ModelCatalogEntry) -> Bool {
        entry.installationDeclaration?.preparation.contains { $0.residency == nil } == true
    }

    static func inspector(for entry: ModelCatalogEntry) throws -> any ExecutionPackInspection.Type {
        let spec = entry.installationDeclaration
        let steps = spec?.preparation.filter { $0.residency == nil } ?? []
        guard steps.count == 1, let step = steps.first, step.engine == spec?.engine.id,
              entry.preparation == .required else {
            throw ModelLibraryError.invalidCatalog("Invalid package recipe.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
        }
        let matches = SignedInspections.all.filter { key, implementation in
            key == step.engine && implementation.engine == key && implementation.converter == step.converter &&
                implementation.version == step.version
        }
        guard matches.count == 1, let inspector = matches.first?.1 as? any ExecutionPackInspection.Type,
              try ModelDirectory.parts(inspector.marker).count == 1,
              inspector.stagePrefix.hasPrefix(".d-"), inspector.stagePrefix.utf8.count <= 219,
              try ModelDirectory.parts(inspector.stagePrefix).count == 1 else {
            throw ModelLibraryError.unavailable("Missing package inspector.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        return inspector
    }

    static func requiredFiles(in stage: ModelDirectory, entry: ModelCatalogEntry) throws -> [ModelFile] {
        let implementation = try inspector(for: entry)
        let data = try stage.read(implementation.marker, maximum: 2 * 1024 * 1024)
        guard entry.files.allSatisfy({ $0.digestAlgorithm == .sha256 }) else {
            throw ModelLibraryError.integrity("Invalid source digest.", presentationCode: "model.failure.preparedExactModelMismatch")
        }
        let raw = entry.files.map { AttachmentFile(path: $0.path, size: $0.size, sha256: $0.sha256) }
        let files: [AttachmentFile]
        do {
            files = try implementation.inspect(manifest: data, files: raw, repository: entry.repository, revision: entry.revision)
        } catch let error as InventoryFailure {
            throw ModelLibraryError.integrity(error.diagnostic, presentationCode: error.code)
        }
        guard Set(files.map { $0.path.lowercased() }).count == files.count,
              files.contains(.init(path: implementation.marker, size: UInt64(data.count), sha256: DChecksum.sha256(data))),
              try files.allSatisfy({ file in
                  try !ModelDirectory.parts(file.path).isEmpty && file.size > 0 && file.sha256.utf8.count == 64 &&
                    file.sha256.allSatisfy(\.isHexDigit)
              }) else {
            throw ModelLibraryError.integrity("Invalid package inventory.", presentationCode: "model.failure.preparedExactModelMismatch")
        }
        return files.map { .init(path: $0.path, size: $0.size, sha256: $0.sha256) }
    }

    static func verifiedFiles(in stage: ModelDirectory, entry: ModelCatalogEntry) throws -> [String: ModelFileIdentity] {
        try stage.verify(requiredFiles(in: stage, entry: entry))
    }

    static func prepare(source: ModelDirectory, entry: ModelCatalogEntry, parent: ModelDirectory,
                        name: String, externalRawProjection: Bool = false, converter: ModelConversionTable.Action, beforePublish: @Sendable (ModelDirectory, [String: ModelFileIdentity]) throws -> Void = { _, _ in }) async throws -> URL {
        let implementation = try inspector(for: entry)
        guard try ModelDirectory.parts(name).count == 1 else {
            throw ModelLibraryError.invalidCatalog("Invalid package name.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
        }
        guard !externalRawProjection || implementation.permitsExternalSubset(repository: entry.repository, revision: entry.revision) else {
            throw ModelLibraryError.invalidCatalog("Invalid component subset.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
        }
        let sourcePath = source.url.path + "/", targetPath = parent.url.appendingPathComponent(name).path + "/"
        guard !targetPath.hasPrefix(sourcePath), !sourcePath.hasPrefix(targetPath) else { throw ModelLibraryError.unsafePath("执行包位置不能与原始模型重叠。", presentationCode: "model.failure.preparedModelOverlap") }
        try parent.validateLocation()
        var existing = stat()
        guard fstatat(parent.descriptor, name, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw ModelLibraryError.unsafePath("执行包目标已存在；不会覆盖。", presentationCode: "model.failure.preparedDestinationExists") }
        let requiredPaths = Set(entry.files.map(\.path))
        let before = externalRawProjection ? try source.verifyRequired(entry.files) :
            ModelRequiredTree(files: try source.entries(expectedPaths: requiredPaths), directories: [:])
        guard Set(before.files.keys) == requiredPaths else { throw ModelLibraryError.integrity("原始模型清单不完整。", presentationCode: "model.failure.originalModelManifestIncomplete") }
        let stageName = implementation.stagePrefix + UUID().uuidString
        let stageURL = parent.url.appendingPathComponent(stageName, isDirectory: true)
        do {
            try Task.checkCancellation()
            try await converter(entry, source.url, stageURL)
            try Task.checkCancellation()
            let stage = try parent.child(stageName)
            let verified = try verifiedFiles(in: stage, entry: entry)
            let after = externalRawProjection ? try source.verifyRequired(entry.files) :
                ModelRequiredTree(files: try source.entries(expectedPaths: requiredPaths), directories: [:])
            guard after == before,
                  try stage.entries(expectedPaths: Set(verified.keys)) == verified else { throw ModelLibraryError.integrity("Source or execution package changed during preparation.", presentationCode: "model.failure.preparedFilesChangedBeforePublication") }
            try source.validateLocation(); try parent.validateLocation(); try stage.validateLocation()
            try Task.checkCancellation()
            try beforePublish(stage, verified)
            guard DFileIO.publish(parent.descriptor, stageName, parent.descriptor, name) else { throw ModelDirectory.failure("Publish execution package", presentationCode: "model.fileFailure.publishPreparedPackage") }
            guard fsync(parent.descriptor) == 0 else { throw ModelLibraryError.storage("The package was published but sync failed.", presentationCode: "model.failure.preparedDirectorySyncFailed", arguments: ["path": parent.url.appendingPathComponent(name).path]) }
            let published = try parent.child(name)
            guard published.identity.sameNode(stage.identity), try published.entries(expectedPaths: Set(verified.keys)) == verified else { throw ModelLibraryError.integrity("发布后身份改变，保留文件但拒绝登记。", presentationCode: "model.failure.publishedIdentityChanged") }
            return published.url
        } catch is CancellationError { throw CancellationError() }
        catch {
            if case .resourceCleanupUnconfirmed = error as? InferenceFailure { throw error }
            // The converter owns its incomplete-file identities and cleans them before
            // returning. Do not claim retained files when it removed its private stage.
            // A complete marker, unknown output or unconfirmed child cleanup is retained;
            // this layer must not infer deletion ownership from allowed tensor names.
            var remaining = stat()
            if fstatat(parent.descriptor, stageName, &remaining, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { throw error }
            throw ModelLibraryError.storage("Preparation incomplete: \(error.localizedDescription) (\(stageURL.path))", presentationCode: "model.failure.preparedCompletionUnconfirmed", arguments: DIssue.causeArguments(for: error).merging(["path": stageURL.path]) { _, value in value })
        }
    }
}
