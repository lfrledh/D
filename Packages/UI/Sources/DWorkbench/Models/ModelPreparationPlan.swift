import Darwin
import DCore
import DInference
import DInstallation
import Foundation

/// Resolve only signed preparation steps. A low-residency attachment has a
/// different lifetime from a complete execution package, but never a weaker pin.
struct ModelPreparationPlan {
    private let declaration: EngineDeclaration?

    init(_ entry: ModelCatalogEntry) {
        declaration = entry.installationDeclaration ?? LegacyDecoderInventory.normalized(entry)?.installationDeclaration
    }

    enum Package {
        case components
        case assemble
        case convert(any ExecutionPackInspection.Type)
    }

    static func package(for entry: ModelCatalogEntry) throws -> Package? {
        let plan = Self(entry)
        if plan.hasConversion {
            guard !entry.localPreparedOnly, plan.declaration?.assembly == nil else {
                throw ModelLibraryError.invalidCatalog("Ambiguous package recipe.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
            }
            return .convert(try ModelConvertedPackage.inspector(for: entry))
        }
        if entry.localPreparedOnly { return .components }
        if ModelVideoPreparation.profile(for: entry) != nil { return .assemble }
        return nil
    }

    var hasAttachment: Bool { declaration?.preparation.contains { $0.residency != nil } == true }
    var hasConversion: Bool { declaration?.preparation.contains { $0.residency == nil } == true }

    func inspector(for residency: EngineResidency?) throws -> any ConversionInspection.Type {
        let steps = declaration?.preparation.filter { $0.residency == residency } ?? []
        guard steps.count == 1, let step = steps.first, step.engine == declaration?.engine.id,
              declaration?.preparation.allSatisfy({ $0.residency == nil || $0.residency == .low }) == true else {
            throw ModelLibraryError.invalidCatalog("Invalid package recipe.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
        }
        let matches = SignedInspections.all.filter { id, type in
            id == step.engine && type.engine == id && type.converter == step.converter && type.version == step.version
        }
        guard matches.count == 1, let type = matches.first?.1 else {
            throw ModelLibraryError.unavailable("Installation inspector unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        return type
    }
}

extension ModelDirectory {
    func publicationTree(matching files: [String: ModelFileIdentity]) throws -> ModelRequiredTree {
        let tree = try requiredTree(paths: Set(files.keys))
        guard tree.files == files else {
            throw ModelLibraryError.integrity("Changed publication inputs.", presentationCode: "model.failure.preparedFilesChangedAfterValidation")
        }
        return tree
    }

    /// Journal first, then guard the actual publication boundary. A callback
    /// can block on durable storage while a volume, file or task changes.
    /// Neither writer has authority to remove a complete package on failure.
    func publishVerifiedPackage(_ stage: ModelDirectory, as name: String, source: ModelDirectory,
                                original: ModelRequiredTree, files: [String: ModelFileIdentity], changedCode: String,
                                writeIntent: (ModelDirectory, [String: ModelFileIdentity]) throws -> Void) throws -> URL {
        let stageName = stage.url.lastPathComponent
        let paths = Set(files.keys)
        func check() throws {
            let current = try source.requiredTree(paths: Set(original.files.keys))
            guard current.files == original.files, original.directories.isEmpty || current == original else {
                throw ModelLibraryError.integrity("Original model changed.", presentationCode: "model.failure.sourceChangedDuringPreparation")
            }
            try validateLocation()
            try stage.validateLocation()
            guard try child(stageName).identity.sameNode(stage.identity),
                  try stage.entries(expectedPaths: paths) == files else {
                throw ModelLibraryError.integrity("Package changed before publication.", presentationCode: "model.failure.preparedFilesChangedBeforePublication")
            }
            try Task.checkCancellation()
        }
        try check()
        try writeIntent(stage, files)
        try check()
        guard DFileIO.publish(descriptor, stageName, descriptor, name) else {
            throw ModelDirectory.failure("Publish execution package", presentationCode: "model.fileFailure.publishPreparedPackage")
        }
        guard fsync(descriptor) == 0 else {
            throw ModelLibraryError.storage("The package was published but sync failed.", presentationCode: "model.failure.preparedDirectorySyncFailed",
                                            arguments: ["path": url.appendingPathComponent(name).path])
        }
        let published = try child(name)
        guard published.identity.sameNode(stage.identity),
              try published.entries(expectedPaths: paths) == files else {
            throw ModelLibraryError.integrity("Published package identity changed.", presentationCode: changedCode)
        }
        return published.url
    }
}
