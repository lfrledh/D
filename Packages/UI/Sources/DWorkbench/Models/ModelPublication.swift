import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    /// Capacity one, serialized with local copy/preparation. The intent precedes
    /// publication, carries exact root/leaves, and is retired only after durable index.
    func stageLocalPublication(_ record: StoredRecord, stagePath: String, afterRename: (@Sendable () throws -> Void)? = nil) throws {
        try recoverLocalPublication()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try stateDirectory.atomicWrite(encoder.encode(LocalPublication(record: record, stagePath: stagePath)), to: "local-publication.json", replace: false, afterRename: afterRename)
    }
    func recoverLocalPublication() throws {
        guard try Self.exists("local-publication.json", in: stateDirectory), let root = libraryRoot else { return }
        let pending = try JSONDecoder().decode(LocalPublication.self, from: stateDirectory.read("local-publication.json", maximum: 32 * 1024 * 1024))
        let record = pending.record, final = "Installations/" + record.record.id.description
        try validateManagedRoot(root)
        if !(try Self.exists(final, in: root)) {
            guard let stagePath = pending.stagePath else { throw ModelLibraryError.storage("Published model location is missing; recovery retained.", presentationCode: "model.failure.publishedRecoveryLocationMissing") }
            let stage = try root.child(stagePath)
            guard record.publicationRoot?.sameNode(stage.identity) == true,
                  try stage.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else { throw ModelLibraryError.integrity("Model recovery files changed; all files retained.", presentationCode: "model.failure.modelRecoveryFilesChanged") }
            let (parent, leaf) = try root.parent(stagePath); defer { Darwin.close(parent) }
            let destination = try root.child("Installations")
            guard DFileIO.publish(parent, leaf, destination.descriptor, record.record.id.description),
                  fsync(parent) == 0, fsync(destination.descriptor) == 0 else { throw ModelDirectory.failure("Recover model publication", presentationCode: "model.fileFailure.recoverModelPublication") }
        }
        let directory = try root.child(final)
        guard record.publicationRoot?.sameNode(directory.identity) == true,
              try directory.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else { throw ModelLibraryError.integrity("Published recovery identity changed; files retained.", presentationCode: "model.failure.publishedRecoveryIdentityChanged") }
        if !disk.records.contains(where: { $0.record.id == record.record.id }) { disk.records.append(record) }
        try persist(purpose: "localRecovery")
        try clearLocalPublication()
    }
    func settlePreparedPublication(for id: ModelID) throws {
        let name = "prepared-publication.json"
        guard try Self.exists(name, in: stateDirectory) else { return }
        let pending = try JSONDecoder().decode(PreparedPublication.self,
            from: stateDirectory.read(name, maximum: 32 * 1024 * 1024))
        // Unrelated resources remain usable even if this output's volume is absent.
        if pending.record.record.id == id { try recoverPreparedPublication() }
    }

    func recoverPreparedPublication() throws {
        let journal = "prepared-publication.json"
        guard try Self.exists(journal, in: stateDirectory) else { return }
        let pending = try JSONDecoder().decode(PreparedPublication.self,
            from: stateDirectory.read(journal, maximum: 32 * 1024 * 1024))
        var record = pending.record
        guard record.record.storage == .external, record.control?.role == .execution,
              let sourceID = record.control?.parentResourceID?.modelID,
              !pending.stageLeaf.contains("/"), pending.stageLeaf.hasPrefix(".d-"),
              !pending.finalLeaf.contains("/"), pending.finalLeaf != ".", pending.finalLeaf != ".." else {
            throw ModelLibraryError.integrity("Invalid prepared publication recovery record.", presentationCode: "model.failure.preparedRecoveryInvalid")
        }
        let source = try stored(sourceID)
        guard source.record.catalogID == record.record.catalogID, source.record.revision == record.record.revision,
              source.recipeIdentity == record.recipeIdentity else { throw ModelLibraryError.integrity("Prepared source identity changed; files retained.", presentationCode: "model.failure.preparedSourceChanged") }
        let scope = try ModelScopedLocation.restore(pending.parentBookmark), parent = try ModelDirectory(scope.url)
        guard pending.parentIdentity.sameNode(parent.identity),
              record.record.directory?.standardizedFileURL.path == parent.url.appendingPathComponent(pending.finalLeaf).standardizedFileURL.path else {
            throw ModelLibraryError.integrity("Prepared destination identity changed; files retained.", presentationCode: "model.failure.preparedDestinationChanged")
        }
        if !(try Self.exists(pending.finalLeaf, in: parent)) {
            let stage = try parent.child(pending.stageLeaf)
            guard record.publicationRoot?.sameNode(stage.identity) == true,
                  try stage.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else {
                throw ModelLibraryError.integrity("Prepared recovery files changed; all files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
            }
            guard DFileIO.publish(parent.descriptor, pending.stageLeaf, parent.descriptor, pending.finalLeaf),
                  fsync(parent.descriptor) == 0 else { throw ModelDirectory.failure("Recover prepared model publication", presentationCode: "model.fileFailure.recoverPreparedPublication") }
        }
        let directory = try parent.child(pending.finalLeaf)
        guard record.publicationRoot?.sameNode(directory.identity) == true,
              try directory.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else {
            throw ModelLibraryError.integrity("Published prepared model changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
        }
        let outputScope = try ModelScopedLocation(directory.url)
        record.bookmark = outputScope.bookmark
        if let index = disk.records.firstIndex(where: { $0.record.id == record.record.id }) {
            let existing = disk.records[index]
            guard existing.verifiedRoot?.sameNode(directory.identity) == true,
                  existing.verifiedFiles == record.verifiedFiles else { throw ModelLibraryError.integrity("Prepared inventory owner changed.", presentationCode: "model.failure.preparedInventoryOwnerChanged") }
            // Startup may have projected the journal before access was restored.
            // Persist the renewed scope without overwriting registration/revocation.
            disk.records[index].bookmark = outputScope.bookmark
        } else { disk.records.append(record) }
        externalScopes[record.record.id] = outputScope
        try persist(purpose: "prepared")
        try clearPublicationJournal(journal)
        preparedRecoveryIssue = nil
    }

    private func clearLocalPublication() throws { try clearPublicationJournal("local-publication.json") }
    func clearPublicationJournal(_ name: String, expected: ModelFileIdentity? = nil,
                                         syncAfterUnlink: ((Int32) throws -> Void)? = nil) throws {
        let identity = try expected ?? stateDirectory.fileIdentity(name)
        // The state directory also owns the index. Remove this exact journal,
        // not a whole-directory model-file set.
        let (parent, name) = try stateDirectory.parent(name)
        defer { Darwin.close(parent) }
        guard try stateDirectory.fileIdentity(name) == identity,
              unlinkat(parent, name, 0) == 0 else {
            throw ModelLibraryError.storage("Could not retire model publication recovery record.", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
        if let syncAfterUnlink {
            try syncAfterUnlink(parent)
        } else if fsync(parent) != 0 {
            throw ModelDirectory.failure("Sync model publication recovery removal", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
    }
    func commitLocalPublication(_ record: StoredRecord, afterRename: @escaping @Sendable () throws -> Void = {}) throws {
        // A preparer has already persisted its exact pre-publication intent.
        guard try Self.exists("local-publication.json", in: stateDirectory) else { throw ModelLibraryError.storage("Model publication recovery record is missing; files retained.", presentationCode: "model.failure.publicationRecoveryMissing") }
        let pending = try JSONDecoder().decode(LocalPublication.self, from: stateDirectory.read("local-publication.json", maximum: 32 * 1024 * 1024))
        guard pending.record.record.id == record.record.id else { throw ModelLibraryError.integrity("Model publication owner changed.", presentationCode: "model.failure.publicationOwnerChanged") }
        if !disk.records.contains(where: { $0.record.id == record.record.id }) { disk.records.append(record) }
        try persist(afterRename: afterRename)
        try clearLocalPublication()
    }
}
