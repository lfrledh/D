import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    struct AttachmentPublication: Codable {
        let record: StoredRecord
        let sourceFiles: [String: ModelFileIdentity]
        let stage: String
        let stageRoot: ModelFileIdentity
        let derived: [String: ModelFileIdentity]
    }
    func recoverAttachmentPublication(_ journal: AttachmentPublication, owner value: StoredRecord, name: String,
                                      identity: ModelFileIdentity, committed: inout Bool) throws {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.", presentationCode: "model.failure.libraryVolumeUnavailable")
        }
        let id = value.record.id, entry = try entry(for: id)
        let attachment = try ModelAttachment(entry)
        let sourcePaths = Set(entry.files.map(\.path)), prefix = attachment.directory + "/"
        let stage = journal.stage.split(separator: "/", omittingEmptySubsequences: false)
        let derived = Dictionary(uniqueKeysWithValues: journal.derived.map { (prefix + $0.key, $0.value) })
        let combined = journal.sourceFiles.merging(derived) { source, _ in source }
        guard value.record.storage == .managed, journal.record.record.storage == .managed,
              value.record.catalogID == journal.record.record.catalogID, value.record.revision == journal.record.record.revision,
              value.deletion == nil, value.control?.fileState == .verified, ModelAttachment.requiresInspection(entry),
              let consent = value.control?.weightPreparationConsent, consent == journal.record.control?.weightPreparationConsent,
              try LegacyDecoderInventory.recognizes(consent: consent, for: entry) || consent == conversions.identity(for: conversionSource(for: id), residency: .low),
              journal.record.control?.preparationRecipe == attachment.recipe,
              sourcePaths == Set(journal.sourceFiles.keys), Set(journal.derived.keys) == attachment.paths,
              combined == journal.record.verifiedFiles, journal.record.control?.requiredPaths == combined.keys.sorted(),
              stage.count == 3, stage[0] == "Staging", stage[2] == "Content",
              value.verifiedFiles == journal.sourceFiles || value.verifiedFiles == journal.record.verifiedFiles else {
            throw ModelLibraryError.integrity("Model preparation publication owner changed; files retained.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let leaf = String(stage[1]), containerPath = "Staging/" + leaf
        try validateAttachmentLeaf(leaf)
        let model = try root.child("Installations/" + id.description)
        guard value.verifiedRoot?.sameNode(model.identity) == true, journal.record.verifiedRoot?.sameNode(model.identity) == true,
              try model.requiredTree(paths: Set(journal.sourceFiles.keys)).files == journal.sourceFiles else {
            throw ModelLibraryError.integrity("Model preparation source changed; files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let isPublished = try Self.exists(attachment.directory, in: model)
        let prepared: ModelDirectory
        if isPublished {
            prepared = try model.child(attachment.directory)
            guard prepared.identity.sameNode(journal.stageRoot),
                  try prepared.entries(expectedPaths: attachment.paths) == journal.derived,
                  try model.entries(expectedPaths: Set(combined.keys)) == combined else {
                throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
            }
            committed = value.verifiedFiles == combined && value.control?.preparationRecipe == attachment.recipe
        } else {
            prepared = try root.child(journal.stage)
            guard prepared.identity.sameNode(journal.stageRoot), try prepared.entries(expectedPaths: attachment.paths) == journal.derived else {
                throw ModelLibraryError.integrity("Prepared staging files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
            }
            guard try model.entries(expectedPaths: sourcePaths) == journal.sourceFiles else {
                throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
            }
        }
        let intentName = attachmentJournalName(.preparation, for: id)
        let container: ModelDirectory?
        let intentIdentity: ModelFileIdentity?
        var marker: ModelFileIdentity?
        if let (intent, fileIdentity) = try attachmentIntent(for: id) {
            guard intent.leaf == leaf, intent.sourceRoot.sameNode(model.identity), intent.sourceFiles == journal.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            intentIdentity = fileIdentity
            container = try Self.exists(containerPath, in: root) ? root.child(containerPath) : nil
            if let container {
                marker = try attachmentStageOwner(in: container, intent: intent)
                let owned = marker.map { ["owner": $0] } ?? [:]
                let content = Dictionary(uniqueKeysWithValues: journal.derived.map { ("Content/" + $0.key, $0.value) })
                let expected = isPublished ? owned : owned.merging(content) { owner, _ in owner }
                guard (isPublished || marker != nil), try container.entries(expectedPaths: Set(expected.keys)) == expected else {
                    throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
                }
            }
        } else {
            let unknownPreparation = attachmentRecoveryFailures.values.contains { $0.journal == .preparation && $0.owner == nil }
            guard isPublished, !(try Self.exists(containerPath, in: root)), !unknownPreparation else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            container = nil; intentIdentity = nil
        }
        let (total, overflow) = journal.derived.values.reduce((entry.totalBytes, false)) { result, file in
            let (sum, overflow) = result.0.addingReportingOverflow(UInt64(clamping: file.size))
            return (sum, result.1 || overflow || file.size <= 0)
        }
        guard !overflow, total == journal.record.record.totalBytes, total == journal.record.record.downloadedBytes else {
            throw ModelLibraryError.integrity("Preparation size changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        let staging = try container.map { _ in try root.child("Staging") }
        if let container, let staging {
            try requireAttachmentRecoveryWriteAccess(to: staging, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
            try requireAttachmentRecoveryWriteAccess(to: container, presentationCode: isPublished ?
                "model.fileFailure.removeEmptyModelSubdirectory" : "model.fileFailure.recoverPreparedPublication")
        }
        let publicationCode = "model.fileFailure.recoverPreparedPublication"
        if !isPublished { try requireAttachmentRecoveryWriteAccess(to: model, presentationCode: publicationCode) }
        try validateAttachmentJournal(name, identity: identity)
        if let intentIdentity { try validateAttachmentJournal(intentName, identity: intentIdentity) }
        try syncAttachmentRecoveryState()
        var updated = value
        // Retain the current user registration and ownership fields.
        updated.verifiedFiles = combined
        updated.control?.preparationRecipe = attachment.recipe
        updated.control?.requiredPaths = combined.keys.sorted()
        updated.record = updated.record.replacingTotalBytes(total)
        updated.record.downloadedBytes = total
        var movedStage = false
        do {
            if !committed {
                try persistAttachmentRecovery(updated, purpose: "prepared") {
                    try validateAttachmentJournal(name, identity: identity)
                    if let intentIdentity { try validateAttachmentJournal(intentName, identity: intentIdentity) }
                    if !isPublished {
                        guard let container,
                              try prepared.entries(expectedPaths: attachment.paths) == journal.derived,
                              try model.entries(expectedPaths: sourcePaths) == journal.sourceFiles else {
                            throw ModelLibraryError.integrity("Preparation files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
                        }
                        try moveAttachmentRecoveryDirectory(prepared, from: container, leaf: "Content", to: model,
                                                     target: attachment.directory, code: publicationCode)
                        movedStage = true
                        try checkpoint("attachmentPublication.afterMove")
                        try syncAttachmentMove(container, model, code: publicationCode)
                    } else {
                        // An interruption can leave the earlier directory rename
                        // visible before its parent directories were synced.
                        try syncAttachmentMove(container ?? (try root.child("Staging")), model, code: publicationCode)
                    }
                    try checkpoint("attachmentPublication.beforeIndexRename")
                }
                committed = true
            }
        } catch {
            // An index that reached its atomic rename is authoritative. Before
            // that point, return only this recovery's verified move to its slot.
            if case ModelAtomicWriteError.publishedButUnsynced = error { committed = true; throw error }
            if movedStage, let container {
                do {
                    let moved = try model.child(attachment.directory)
                    guard moved.identity.sameNode(prepared.identity),
                          try moved.entries(expectedPaths: attachment.paths) == journal.derived else {
                        throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
                    }
                    try moveAttachmentRecoveryDirectory(moved, from: model, leaf: attachment.directory, to: container,
                                                 target: "Content", code: publicationCode)
                    try syncAttachmentMove(container, model, code: publicationCode)
                } catch let rollbackError {
                    throw attachmentRecoveryRollbackError(error, rollbackError: rollbackError)
                }
            }
            throw error
        }
        try validateAttachmentJournal(name, identity: identity)
        if let intentIdentity { try validateAttachmentJournal(intentName, identity: intentIdentity) }
        if let container, let staging {
            if let marker { try container.removeKnownFiles(["owner": marker]) }
            try checkpoint("attachmentStage.afterOwnerRemoval")
            try retireAttachmentStage(container: container, staging: staging, leaf: leaf)
        }
        if let intentIdentity { try retireAttachmentJournal(intentName, identity: intentIdentity) }
        try retireAttachmentJournal(name, identity: identity)
    }
    struct AttachmentIntent: Codable, Equatable {
        let id: ModelID
        let sourceRoot: ModelFileIdentity
        let sourceFiles: [String: ModelFileIdentity]
        let leaf: String
        let containerRoot: ModelFileIdentity
    }
    func validateAttachmentLeaf(_ leaf: String) throws {
        guard leaf.hasPrefix(AttachmentJournal.stagingPrefix), UUID(uuidString: String(leaf.dropFirst(AttachmentJournal.stagingPrefix.count))) != nil else {
            throw ModelLibraryError.integrity("Invalid preparation owner.", presentationCode: "model.failure.publicationOwnerChanged")
        }
    }
    func attachmentIntent(for id: ModelID) throws -> (AttachmentIntent, ModelFileIdentity)? {
        let name = attachmentJournalName(.preparation, for: id)
        if removedAttachmentJournalsAwaitingSync[name] != nil {
            guard !(try Self.exists(name, in: stateDirectory)) else {
                let error = ModelLibraryError.integrity("A different preparation journal occupies the retired name.",
                    presentationCode: "model.failure.publicationOwnerChanged")
                retainAttachmentRecoveryFailure(error, journal: .preparation, name: name, owner: nil, recordedID: nil,
                                         observedIdentity: try? stateDirectory.fileIdentity(name))
                throw error
            }
            try stateDirectory.validateLocation()
            try syncAttachmentJournalRemoval(stateDirectory.descriptor)
            removedAttachmentJournalsAwaitingSync[name] = nil
        }
        guard try Self.exists(name, in: stateDirectory) else { attachmentJournalOwners[name] = nil; return nil }
        let (value, identity) = try readAttachmentJournal(AttachmentIntent.self, name: name)
        try validateAttachmentLeaf(value.leaf)
        guard value.id == id else {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        return (value, identity)
    }
    private func completedAttachmentStage(for id: ModelID, matching expected: AttachmentIntent? = nil) throws -> Bool {
        let pending = try attachmentIntent(for: id)
        let current = pending?.0
        if let expected, current != expected {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        guard let (intent, identity) = pending, let root = libraryRoot else { return false }
        let name = attachmentJournalName(.preparation, for: id)
        let source = try resolved(stored(id))
        // Cleanup may have finished immediately before its small journal removal
        // failed. No weights exist at this exact address, so retry only that save.
        if !(try Self.exists("Staging/" + intent.leaf, in: root)) {
            guard source.identity.sameNode(intent.sourceRoot),
                  try source.requiredTree(paths: Set(intent.sourceFiles.keys)).files == intent.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation source changed.", presentationCode: "model.failure.sourceReverificationRequired")
            }
            try retireAttachmentJournal(name, identity: identity); return false
        }
        let container = try root.child("Staging/" + intent.leaf)
        guard source.identity.sameNode(intent.sourceRoot), container.identity.sameNode(intent.containerRoot),
              try source.requiredTree(paths: Set(intent.sourceFiles.keys)).files == intent.sourceFiles else {
            throw ModelLibraryError.integrity("Preparation source changed; files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        if !(try Self.exists("owner", in: container)) {
            guard try container.entries(expectedPaths: []).isEmpty else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
            try cleanAttachmentStage(container: container, intent: intent)
            try retireAttachmentJournal(name, identity: identity); return false
        }
        let attachment = try ModelAttachment(entry(for: id))
        guard try Self.exists("Content/" + attachment.completionLeaf, in: container) else { return false }
        let stage = try container.child("Content"), files = try attachment.derivedFiles(in: stage, source: source)
        let identities = try stage.entries(expectedPaths: Set(files.map(\.path)))
        guard Set(identities.keys) == Set(files.map(\.path)), files.allSatisfy({ identities[$0.path]?.size == Int64($0.size) }) else {
            throw ModelLibraryError.integrity("Preparation files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        return true // Header/closure admission only; full hashes are checked before publication.
    }
    func publishAttachmentFiles(_ id: ModelID, additionOwner: UUID? = nil) async throws {
        try requireIdleWorker(additionOwner: additionOwner); try requireAttachmentRecovery(for: id); try Task.checkCancellation()
        let original = try stored(id), entry = try entry(for: id)
        let active = try conversionSource(for: id)
        let attachment = try ModelAttachment(entry)
        guard ModelAttachment.requiresInspection(entry), original.record.storage == .managed,
              original.control?.weightPreparationConsent == (try conversions.identity(for: active, residency: .low)) else {
            throw ModelLibraryError.unavailable("Explicit model-copy preparation is required.", presentationCode: "modelManagement.local.lowMemoryCopyRequired")
        }
        if original.control?.preparationRecipe == attachment.recipe {
            try validateAttachedPackage(original, entry: entry); return
        }
        try requireAttachmentLibraryRecoveryCleared()
        guard let converter = conversions.converter(for: active, residency: .low), let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Explicit model-copy preparation is required.", presentationCode: "modelManagement.local.lowMemoryCopyRequired")
        }
        let source = try resolved(original)
        let resumeComplete = try completedAttachmentStage(for: id)
        let space = try resumeComplete ? 0 : attachment.estimatedDerivedBytes(in: source)
        try requireLocalSpace(space)
        let staging = try root.child("Staging")
        let intent: AttachmentIntent
        let container: ModelDirectory
        let intentName = attachmentJournalName(.preparation, for: id)
        let attachmentName = attachmentJournalName(.attachment, for: id)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        if let (previous, _) = try attachmentIntent(for: id) {
            intent = previous; container = try staging.child(previous.leaf)
            guard container.identity.sameNode(previous.containerRoot), source.identity.sameNode(previous.sourceRoot),
                  try source.requiredTree(paths: Set(previous.sourceFiles.keys)).files == previous.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
        } else {
            let leaf = AttachmentJournal.stagingPrefix + UUID().uuidString.lowercased()
            container = try staging.child(leaf, create: true)
            try container.atomicWrite(Data((disk.libraryID.uuidString + "\n" + leaf).utf8), to: "owner", replace: false)
            intent = .init(id: id, sourceRoot: source.identity, sourceFiles: original.verifiedFiles, leaf: leaf, containerRoot: container.identity)
            // Persist the bounded recovery address before any large conversion.
            // A later save failure can therefore retain and find complete output.
            do { try stateDirectory.atomicWrite(encoder.encode(intent), to: intentName, replace: false) }
            catch {
                if try Self.exists(intentName, in: stateDirectory) { recoverAttachmentJournal(.preparation, name: intentName) }
                else { try cleanAttachmentStage(container: container, intent: intent) }
                throw error
            }
            attachmentJournalOwners[intentName] = id
        }
        let owner = Data((disk.libraryID.uuidString + "\n" + intent.leaf).utf8)
        guard try container.read("owner") == owner else { throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged") }
        let stageURL = container.url.appendingPathComponent("Content")
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease
        var drained = true, complete = resumeComplete
        additionBytes = 0
        conversionReservation.remaining = space
        if !resumeComplete { conversionReservation.track(container, leaf: nil, using: attachment.accounting) }
        defer {
            conversionReservation.stopTracking()
            if drained { release(lease); attachmentJob = nil; conversionReservation.remaining = 0; scheduleDownloads() }
        }
        let job = Task {
            if !resumeComplete { try await converter(active, source.url, stageURL) }
        }
        attachmentJob = job
        do {
            try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            conversionReservation.remaining = 0
            let stage = try ModelDirectory(stageURL)
            let files = try attachment.derivedFiles(in: stage, source: source)
            let verify = Task.detached { try stage.verify(files) }
            let verified = try await withTaskCancellationHandler { try await verify.value } onCancel: { verify.cancel() }
            complete = true
            try Task.checkCancellation()
            guard try source.requiredTree(paths: Set(original.verifiedFiles.keys)).files == original.verifiedFiles else {
                throw ModelLibraryError.integrity("Model files changed during preparation.", presentationCode: "model.failure.sourceReverificationRequired")
            }
            var published = original
            for (path, identity) in verified { published.verifiedFiles[attachment.directory + "/" + path] = identity }
            published.control?.requiredPaths = published.verifiedFiles.keys.sorted()
            published.control?.preparationRecipe = attachment.recipe
            published.record = published.record.replacingTotalBytes(entry.totalBytes + files.reduce(0) { $0 + $1.size })
            published.record.downloadedBytes = published.record.totalBytes
            let journal = AttachmentPublication(record: published, sourceFiles: original.verifiedFiles,
                stage: "Staging/" + intent.leaf + "/Content", stageRoot: stage.identity, derived: verified)
            try checkpoint("attachmentPublication.beforeWrite")
            do { try stateDirectory.atomicWrite(encoder.encode(journal), to: attachmentName, replace: false) }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    attachmentJournalOwners[attachmentName] = id
                    retainAttachmentRecoveryFailure(error, journal: .attachment, name: attachmentName, owner: id, recordedID: id)
                }
                throw error
            }
            try finishAttachmentRecovery(.attachment, name: attachmentName, id: id)
        } catch {
            if case InferenceFailure.resourceCleanupUnconfirmed = error { drained = false }
            if drained, !complete, !(try Self.exists(attachmentName, in: stateDirectory)),
               (try? completedAttachmentStage(for: id, matching: intent)) == false {
                // A converter can publish complete Content and then fail while
                // syncing its parent. Retain that exact recoverable output (and
                // any uncertain identity); retry still verifies every hash before
                // publication. Only a proven incomplete stopped stage is retired.
                if try Self.exists("Staging/" + intent.leaf, in: root) {
                    try cleanAttachmentStage(container: container, intent: intent)
                }
                if let (_, identity) = try attachmentIntent(for: id) {
                    try retireAttachmentJournal(intentName, identity: identity)
                }
            }
            throw error
        }
    }
    private func attachmentStageOwner(in container: ModelDirectory, intent: AttachmentIntent) throws -> ModelFileIdentity? {
        guard container.identity.sameNode(intent.containerRoot) else {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        if try Self.exists("owner", in: container) {
            let identity = try container.fileIdentity("owner")
            guard try container.read("owner") == Data((disk.libraryID.uuidString + "\n" + intent.leaf).utf8),
                  try container.fileIdentity("owner") == identity else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            return identity
        }
        // The exact empty container can remain after owner removal.
        guard try container.entries(expectedPaths: []).isEmpty else {
            throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
        }
        return nil
    }
    private func cleanAttachmentStage(container: ModelDirectory, intent: AttachmentIntent) throws {
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        let marker = try attachmentStageOwner(in: container, intent: intent)
        var expected = marker.map { ["owner": $0] } ?? [:]
        let staging = try root.child("Staging")
        try requireAttachmentRecoveryWriteAccess(to: staging, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        try requireAttachmentRecoveryWriteAccess(to: container, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        if try Self.exists("Content", in: container) {
            let unused = try container.child("Content")
            let attachment = try ModelAttachment(entry(for: intent.id))
            let actual = try unused.entries(expectedPaths: attachment.paths)
            for (path, identity) in actual { expected["Content/" + path] = identity }
            let allowed = Set(expected.keys).union(["Content/" + attachment.completionLeaf])
            guard Set(actual.keys).isSubset(of: attachment.paths),
                  try container.entries(expectedPaths: allowed) == expected else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
            try requireAttachmentRecoveryWriteAccess(to: unused, presentationCode: "model.fileFailure.removeVerifiedModelFile")
            try unused.removeKnownFiles(actual)
            guard unlinkat(container.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("Remove preparation staging", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory") }
        } else {
            guard try container.entries(expectedPaths: Set(expected.keys)) == expected else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
        }
        if let marker { try container.removeKnownFiles(["owner": marker]) }
        try checkpoint("attachmentStage.afterOwnerRemoval")
        try retireAttachmentStage(container: container, staging: staging, leaf: intent.leaf)
    }
    private func retireAttachmentStage(container: ModelDirectory, staging: ModelDirectory, leaf: String) throws {
        try container.validateLocation(); try staging.validateLocation()
        guard unlinkat(staging.descriptor, leaf, AT_REMOVEDIR) == 0, fsync(staging.descriptor) == 0 else {
            throw ModelDirectory.failure("Remove preparation staging", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        }
    }

}

extension ModelLibrary {
    private func validateAttachedPackage(_ copy: StoredRecord, entry: ModelCatalogEntry) throws {
        let attachment = try ModelAttachment(self.entry(for: copy.record.id))
        guard copy.record.storage == .managed, copy.record.catalogID == entry.id, copy.record.revision == entry.revision,
              copy.record.state == .installed, copy.deletion == nil, copy.control?.fileState == .verified,
              copy.control?.preparationRecipe == attachment.recipe, copy.control?.executionCopyID == nil else {
            throw ModelLibraryError.unavailable("The prepared copy changed.", presentationCode: "modelManagement.targetChanged")
        }
        let directory = try resolved(copy)
        let files = try attachment.requiredFiles(in: directory)
        guard Set(files.map(\.path)) == Set(copy.verifiedFiles.keys),
              files.allSatisfy({ copy.verifiedFiles[$0.path]?.size == Int64(exactly: $0.size) }) else {
            throw ModelLibraryError.integrity("Prepared model files changed.", presentationCode: "model.failure.preparedExactModelMismatch")
        }
    }

    func acceptAttachedPackage(_ copy: StoredRecord, entry: ModelCatalogEntry) throws {
        try validateAttachedPackage(copy, entry: entry)
        let identity = try conversions.identity(for: entry, residency: .low)
        if copy.control?.weightPreparationConsent != identity {
            mutate(copy.record.id) { $0.control?.weightPreparationConsent = identity }
            do { try persist() }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                mutate(copy.record.id) { $0 = copy }; throw error
            }
        }
        if copy.record.registrationState != .registered || copy.control?.automaticRegistrationRevoked == true {
            try registerResource(.init(rawValue: copy.record.id.rawValue))
        }
    }
}

public extension ModelLibrary {
    /// Called only after the runtime selected an actual execution route. No weights
    /// are written while inspecting or waiting for the user's file-use decision.
    func modelFilePreparation(for request: InferenceRequest, entryToken: UUID) throws -> ModelFilePreparationProposal? {
        if let indexFailure { throw indexFailure }
        guard let entry = try DeclaredModel.preparationEntry(for: request, in: catalog,
                                                             supports: ModelAttachment.requiresInspection) else { return nil }
        let attachment = try ModelAttachment(entry)
        try requireAdmission()
        let directory = try ModelDirectory(request.model.directory)
        try checkAttachmentSelection(directory, allowingFinalization: true)
        let known = try knownResource(request.model, physical: directory.identity)
        if let known {
            guard known.record.catalogID == entry.id, known.record.revision == entry.revision else {
                throw ModelLibraryError.unavailable("Model changed.", presentationCode: "model.failure.knownResourceRevisionMismatch")
            }
        }
        if try Self.exists(attachment.directory, in: directory) {
            if let known, known.record.storage == .managed { try validateAttachedPackage(known, entry: entry); return nil }
            let files = try attachment.requiredFiles(in: directory)
            let current = try directory.requiredTree(paths: Set(files.map(\.path)))
            guard files.allSatisfy({ current.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.integrity("Prepared model files changed.", presentationCode: "model.failure.preparedExactModelMismatch") }
            return nil // Already complete, directly readable exact package: original use is valid.
        }
        if let known { try requireAttachmentFinalizationCleared(for: known.record.id) }
        let tree = try directory.requiredTree(paths: Set(entry.files.map(\.path)))
        guard entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.integrity("Model components are incomplete.", presentationCode: "model.failure.preparedExactModelMismatch") }
        let derived = try attachment.estimatedDerivedBytes(in: directory)
        let reusableID = known.flatMap { source -> ModelID? in
            guard source.record.storage == .external, let copy = managedCopy(of: source), copy.record.revision == entry.revision,
                  copy.control?.fileState == .verified, copy.deletion == nil,
                  copy.control?.automaticRegistrationRevoked != true else { return nil }
            return copy.record.id
        }
        if let reusableID { try requireAttachmentRecovery(for: reusableID) }
        let reusable = try reusableID.map { try stored($0) }
        let identity = try conversions.identity(for: entry, residency: .low)
        let readyCopy = reusable?.control?.preparationRecipe == attachment.recipe
        if let reusable, readyCopy { try validateAttachedPackage(reusable, entry: entry) }
        if !readyCopy {
            try requireAttachmentLibraryRecoveryCleared()
            guard conversions.converter(for: entry, residency: .low) != nil else { throw ModelLibraryError.unavailable("Model preparation engine is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            if let reusable { _ = try resolved(reusable) }
        }
        let managed = known?.record.storage == .managed
        let preparedCopy = try readyCopy || (reusable.map { try completedAttachmentStage(for: $0.record.id) } ?? false)
        let managedStage = try managed && known.map { try completedAttachmentStage(for: $0.record.id) } == true
        let addition = try addingBytes(preparedCopy || managedStage ? 0 : derived, managed || reusable != nil ? 0 : entry.totalBytes)
        var available: UInt64?
        if let root = libraryRoot {
            try validateManagedRoot(root); var status = statvfs()
            guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
            available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        }
        return .init(id: UUID(), entryToken: entryToken, source: request.model, catalogID: entry.id,
            sourceID: known?.record.id, reusableCopyID: reusable?.record.id, destination: libraryRoot?.url.appendingPathComponent("Installations"),
            retainedBytes: try addingBytes(entry.totalBytes, derived), additionalBytes: addition,
            requiredFreeBytes: try localRequiredFreeBytes(addition), availableBytes: available,
            alreadyAuthorized: (managed && known?.control?.weightPreparationConsent == identity) || reusable?.control?.weightPreparationConsent == identity,
            retainedFilesDescriptionKey: attachment.retainedFilesDescriptionKey,
            conversionReceipt: identity, sourceRoot: directory.identity, sourceTree: tree)
    }
    func localFileSpace(_ selection: ModelLocalFileSelection) throws -> ModelFileSpace? {
        let entry = try catalogEntry(selection.catalogID)
        let scope: ModelScopedLocation, source: ModelDirectory, foreignLibrary: ForeignInstallations?
        if let foreign = selection.foreignSource {
            (scope, foreignLibrary, source) = try openForeignSource(at: selection.directory, installation: selection.rootIdentity,
                revision: selection.revision, foreign: foreign, entry: entry)
        } else {
            (scope, source) = try openSelection(selection)
            foreignLibrary = nil
        }
        defer { withExtendedLifetime((scope, foreignLibrary)) {} }
        guard entry.revision == selection.revision, source.identity.sameNode(selection.rootIdentity) else {
            throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try checkAttachmentSelection(source, reusingCopyFor: entry.id)
        func add(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
            let (value, overflow) = lhs.addingReportingOverflow(rhs)
            guard !overflow else { throw ModelLibraryError.invalidCatalog("Model size overflow.", presentationCode: "model.failure.modelSizeOverflow") }
            return value
        }
        func size(_ files: [ModelFile], in directory: ModelDirectory? = nil) throws -> UInt64 {
            if let directory {
                let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
                guard files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) }) else {
                    throw ModelLibraryError.integrity("Model files changed.", presentationCode: "model.failure.preparedExactModelMismatch")
                }
            }
            return try files.reduce(0) { try add($0, $1.size) }
        }
        let original = disk.records.first {
            $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.deletion == nil &&
            $0.verifiedRoot?.sameNode(source.identity) == true &&
            ($0.control?.role == .execution) == selection.prepared
        }
        var retained: UInt64
        var additional: UInt64
        if selection.prepared {
            retained = try size(Self.preparedFiles(in: source, entry: entry), in: source)
            let existing = original.flatMap { owner in
                owner.record.storage == .managed ? owner : disk.records.first {
                    $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                    $0.control?.parentResourceID?.modelID == owner.record.id && $0.control?.role == .execution &&
                    $0.control?.fileState == .verified && $0.deletion == nil
                }
            }
            if let existing {
                let directory = try resolved(existing)
                retained = try size(Self.preparedFiles(in: directory, entry: entry), in: directory)
            }
            additional = existing == nil ? retained : 0
        } else if let components = selection.components {
            guard let other = components.other, let bookmark = components.secondaryGrant else { return nil }
            let grant = try ModelScopedLocation.restore(bookmark, readOnly: true)
            guard grant.url == other else { throw ModelLibraryError.unsupportedLocalFiles }
            defer { withExtendedLifetime(grant) {} }
            let directory = try ModelDirectory(grant.url)
            try requireOutsideLibraryStorage(source)
            try requireOutsideLibraryStorage(directory)
            try checkAttachmentSelection(directory, reusingCopyFor: entry.id)
            guard directory.identity == components.identity, let names = Self.componentNames(entry),
                  names.0 == components.primary, names.1 == components.supplemental else {
                throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
            let primary = try size(Self.componentFiles(entry, prefix: names.0 + "/"), in: source)
            retained = try add(primary, size(Self.componentFiles(entry, prefix: names.1 + "/"), in: directory))
            if let existing = matchingComponentCopy(entry, roots: [source.identity, directory.identity]) {
                _ = try size(entry.files, in: resolved(existing))
                additional = 0
            } else { additional = retained }
        } else if Self.localVideoProfile(entry) != nil {
            guard !selection.needsTextEncoder, let packBytes = Self.preparedPackBytes(for: entry) else { return nil }
            let companionScope = try selection.textEncoderDirectory.map(ModelScopedLocation.init)
            let companion = try companionScope.map { try ModelDirectory($0.url) }
            defer { withExtendedLifetime(companionScope) {} }
            guard !selection.splitVideoSource || companion?.identity == selection.textEncoderRootIdentity else {
                throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
            _ = try size(selection.splitVideoSource ? Self.videoSourceFiles(entry, prefix: "model/") : entry.files, in: source)
            if selection.splitVideoSource { _ = try size(Self.videoSourceFiles(entry, prefix: "text_encoder/"), in: companion) }
            let roots = [source.identity] + (companion.map { [$0.identity] } ?? [])
            let existing = disk.records.first {
                $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.record.storage == .managed &&
                $0.localSourceRoots?.count == roots.count && zip($0.localSourceRoots ?? [], roots).allSatisfy({ $0.sameNode($1) }) &&
                $0.control?.role == .execution && $0.control?.fileState == .verified &&
                $0.control?.automaticRegistrationRevoked != true && $0.deletion == nil
            }
            retained = packBytes
            if let existing {
                let directory = try resolved(existing)
                retained = try size(Self.preparedFiles(in: directory, entry: entry), in: directory)
            }
            additional = existing == nil ? retained : 0
        } else if let attachment = try ModelAttachment.ifDeclared(entry) {
            let rawBytes = try size(entry.files, in: source)
            let derived = try attachment.estimatedDerivedBytes(in: source)
            let copy = original.flatMap { owner in disk.records.first {
                $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                $0.control?.parentResourceID?.modelID == owner.record.id && $0.control?.role == owner.control?.role &&
                $0.control?.fileState == .verified && $0.deletion == nil
            } }
            let sourcePrepared = try Self.exists(attachment.directory, in: source)
            retained = try sourcePrepared ? size(attachment.requiredFiles(in: source), in: source) : add(rawBytes, derived)
            if let copy {
                let directory = try resolved(copy)
                let prepared = try copy.control?.preparationRecipe == attachment.recipe ||
                    (libraryAttachmentIssue == nil && completedAttachmentStage(for: copy.record.id))
                if try prepared && Self.exists(attachment.directory, in: directory) {
                    retained = try size(attachment.requiredFiles(in: directory), in: directory)
                }
                additional = prepared ? 0 : derived
            } else { additional = retained }
        } else {
            let rawBytes = try size(entry.files, in: source)
            let needsPreparation = entry.preparation == .required
            let existing = selection.isForeignInstallation ? independentCopy(for: entry) : original.flatMap { owner in disk.records.first {
                $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                $0.control?.parentResourceID?.modelID == owner.record.id &&
                $0.control?.role == (needsPreparation ? .execution : owner.control?.role) &&
                $0.control?.fileState == .verified && $0.deletion == nil
            } }
            // A downloaded raw installation remains in the library after packing.
            // An external original stays outside the managed-retained figure.
            let retainedRaw = needsPreparation && original?.record.storage == .managed ? rawBytes : 0
            if let existing {
                let directory = try resolved(existing)
                let files = needsPreparation ? try Self.preparedFiles(in: directory, entry: entry) : entry.files
                retained = try add(retainedRaw, size(files, in: directory)); additional = 0
            } else {
                let output: UInt64
                if let profile = ModelVideoPreparation.profile(for: entry) {
                    let marker = try ModelVideoPreparation.marker(profile: profile, revision: entry.revision)
                    output = try add(rawBytes, UInt64(marker.count))
                } else if needsPreparation {
                    guard let prepared = entry.pinnedOutputBytes else { return nil }
                    output = prepared
                } else { output = rawBytes }
                retained = try add(retainedRaw, output); additional = output
            }
        }
        var available: UInt64?
        if let root = libraryRoot {
            try validateManagedRoot(root); var status = statvfs()
            guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
            available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        }
        // These paths write one private stage and rename it in place. No second
        // publication copy exists; reserve full logical copy fallback plus the
        // same bounded metadata headroom as requireSpace, even on APFS.
        // A completed-copy retry performs no large write. Allow the existing save
        // path to try and report its own real I/O failure instead of reserving a
        // second copy budget (or 64 MiB) before every retry.
        return .init(destination: libraryRoot?.url.appendingPathComponent("Installations"), retainedBytes: retained,
            additionalBytes: additional, requiredFreeBytes: try localRequiredFreeBytes(additional), availableBytes: available)
    }
    func configureFilePreparationLocation(_ url: URL, proposal: ModelFilePreparationProposal) throws -> ModelFilePreparationProposal {
        if let id = proposal.sourceID { try requireAttachmentRecovery(for: id) }
        if let id = proposal.reusableCopyID { try requireAttachmentRecovery(for: id) }
        try requireAttachmentLibraryRecoveryCleared()
        let entry = try catalogEntry(proposal.catalogID), source = try ModelDirectory(proposal.source.directory)
        guard proposal.destination == nil, ModelAttachment.requiresInspection(entry),
              try proposal.validates(entry, directory: source, recipe: conversions.identity(for: entry, residency: .low)) else {
            throw ModelLibraryError.integrity("The confirmed source changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        if let sourceID = proposal.sourceID {
            let current = try stored(sourceID)
            guard current.record.storage == .external, current.record.revision == entry.revision,
                  current.verifiedRoot?.sameNode(source.identity) == true,
                  current.control?.automaticRegistrationRevoked != true, current.deletion == nil else {
                throw ModelLibraryError.unavailable("The model selection changed.", presentationCode: "modelManagement.targetChanged")
            }
        }
        try configureRoot(at: url, initialPreparationSource: proposal.sourceID)
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        var status = statvfs()
        guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
        return .init(id: proposal.id, entryToken: proposal.entryToken, source: proposal.source,
            catalogID: proposal.catalogID, sourceID: proposal.sourceID, reusableCopyID: proposal.reusableCopyID,
            destination: root.url.appendingPathComponent("Installations"), retainedBytes: proposal.retainedBytes,
            additionalBytes: proposal.additionalBytes, requiredFreeBytes: proposal.requiredFreeBytes,
            availableBytes: availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize),
            alreadyAuthorized: proposal.alreadyAuthorized, retainedFilesDescriptionKey: proposal.retainedFilesDescriptionKey,
            conversionReceipt: proposal.conversionReceipt,
            sourceRoot: proposal.sourceRoot, sourceTree: proposal.sourceTree)
    }
    /// The caller invokes this only after explicit confirmation or saved consent
    /// for this exact managed preparation. A global low-memory preference is not consent.
    func prepareModelFiles(_ proposal: ModelFilePreparationProposal) async throws -> ModelUsageLease {
        try requireAdmission(); try requireIdleWorker(); try Task.checkCancellation()
        let owner = UUID()
        let job = Task { try await performModelFilePreparation(proposal, owner: owner) }
        localAddition = (owner, job)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishLocalAddition(owner)
        return try acquire(result.get())
    }
    private func performModelFilePreparation(_ proposal: ModelFilePreparationProposal, owner: UUID) async throws -> ModelID {
        try requireAdmission(); try Task.checkCancellation()
        if let id = proposal.sourceID { try requireAttachmentRecovery(for: id) }
        if let id = proposal.reusableCopyID { try requireAttachmentRecovery(for: id) }
        let entry = try catalogEntry(proposal.catalogID), source = try ModelDirectory(proposal.source.directory)
        let attachment = try ModelAttachment(entry)
        guard ModelAttachment.requiresInspection(entry), try proposal.validates(entry, directory: source, recipe: conversions.identity(for: entry, residency: .low)),
              libraryRoot?.url.appendingPathComponent("Installations") == proposal.destination else {
            throw ModelLibraryError.integrity("The confirmed model or destination changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try checkAttachmentSelection(source, reusingCopyFor: entry.id)
        if let sourceID = proposal.sourceID {
            let current = try stored(sourceID)
            guard current.record.catalogID == entry.id, current.record.revision == entry.revision,
                  current.verifiedRoot?.sameNode(source.identity) == true,
                  current.control?.automaticRegistrationRevoked != true, current.deletion == nil,
                  current.control?.fileState == .verified else { throw ModelLibraryError.unavailable("The model selection changed.", presentationCode: "modelManagement.targetChanged") }
            let copy = current.record.storage == .managed ? current : managedCopy(of: current)
            if let expected = proposal.reusableCopyID, copy?.record.id != expected {
                throw ModelLibraryError.unavailable("The prepared copy changed.", presentationCode: "modelManagement.targetChanged")
            }
            if let copy, copy.control?.preparationRecipe == attachment.recipe {
                guard copy.control?.automaticRegistrationRevoked != true else {
                    throw ModelLibraryError.unavailable("The prepared copy is no longer registered for use.", presentationCode: "modelManagement.targetChanged")
                }
                try requireAttachmentRecoveryCleared(for: copy.record.id)
                try requireAttachmentFinalizationCleared(for: copy.record.id)
                try acceptAttachedPackage(copy, entry: entry)
                if sourceID != copy.record.id, current.control?.executionCopyID != copy.record.id {
                    try setExecutionCopy(copy.record.id, for: sourceID)
                }
                return copy.record.id
            }
        }
        try requireAttachmentLibraryRecoveryCleared()
        try requireLocalSpace(proposal.additionalBytes)
        additionBytes = proposal.additionalBytes
        defer { additionBytes = 0 }
        let sourceID: ModelID
        if let known = proposal.sourceID { sourceID = known }
        else { sourceID = try await registerExternal(at: source.url, catalogID: entry.id, additionOwner: owner) }
        let copyID: ModelID
        if try stored(sourceID).record.storage == .managed { copyID = sourceID }
        else { copyID = try await copyExistingToLibrary(sourceID, checkpoint: { _ in }, additionOwner: owner) }
        try Task.checkCancellation()
        mutate(copyID) { $0.control?.weightPreparationConsent = proposal.conversionReceipt }
        try persist()
        try await publishAttachmentFiles(copyID, additionOwner: owner)
        try Task.checkCancellation()
        guard try stored(sourceID).control?.automaticRegistrationRevoked != true,
              try stored(copyID).control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.unavailable("The model selection was removed during preparation. Files are retained.", presentationCode: "modelManagement.targetChanged")
        }
        try registerResource(.init(rawValue: copyID.rawValue))
        if sourceID != copyID {
            try setExecutionCopy(copyID, for: sourceID)
        }
        return copyID
    }
}

extension ModelLibrary {
    struct AttachmentCleanup: Codable {
        let id: ModelID
        let root: ModelFileIdentity
        let sourceFiles: [String: ModelFileIdentity]
        let derivedRoot: ModelFileIdentity
        let derivedFiles: [String: ModelFileIdentity]
    }
    func recoverAttachmentCleanup(_ value: AttachmentCleanup, owner current: StoredRecord, name: String,
                                   identity: ModelFileIdentity, committed: inout Bool) throws {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.", presentationCode: "model.failure.libraryVolumeUnavailable")
        }
        let entry = try entry(for: value.id)
        let attachment = try ModelAttachment(entry)
        guard current.record.storage == .managed, current.deletion == nil, ModelAttachment.requiresInspection(entry),
              current.control?.fileState == .verified else {
            throw ModelLibraryError.busy("Model files are still in use.", presentationCode: "model.failure.modelLeaseActive")
        }
        let directory = try root.child("Installations/" + value.id.description)
        guard directory.identity.sameNode(value.root), current.verifiedRoot?.sameNode(directory.identity) == true,
              Set(value.sourceFiles.keys) == Set(entry.files.map(\.path)),
              try directory.requiredTree(paths: Set(value.sourceFiles.keys)).files == value.sourceFiles else {
            throw ModelLibraryError.integrity("Reconstruction source changed; prepared files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let publishedLeaf = attachment.directory
        let isPublished = try Self.exists(publishedLeaf, in: directory)
        let prepared = Dictionary(uniqueKeysWithValues: value.derivedFiles.map { (attachment.directory + "/" + $0.key, $0.value) })
        let combined = value.sourceFiles.merging(prepared) { source, _ in source }
        let rawIndexed = current.verifiedFiles == value.sourceFiles && current.control?.preparationRecipe == nil
        guard Set(value.derivedFiles.keys) == attachment.paths,
              (current.verifiedFiles == combined && current.control?.preparationRecipe == attachment.recipe) || (!isPublished && rawIndexed) else {
            throw ModelLibraryError.integrity("Prepared file owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let live = isPublished ? combined : value.sourceFiles
        let actual = try directory.entries(expectedPaths: Set(live.keys))
        guard actual.allSatisfy({ live[$0.key] == $0.value }) else {
            throw ModelLibraryError.unsafePath("Deletion directory changed; files retained.", presentationCode: "model.failure.deletionDirectoryChanged")
        }
        // The existing journal authenticates a same-volume holding slot using
        // its installation ID and derived directory inode. No new journal payload.
        committed = rawIndexed
        let staging = try root.child("Staging")
        let retiredLeaf = AttachmentJournal.retiredPrefix + value.id.description
        let hasRetired = try Self.exists(retiredLeaf, in: staging)
        guard !isPublished || !hasRetired else {
            throw ModelLibraryError.integrity("attachment retirement slot is occupied.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        try validateAttachmentJournal(name, identity: identity)
        try syncAttachmentRecoveryState()
        if !rawIndexed {
            guard !leases.values.contains(where: { $0.modelID == value.id }) else {
                throw ModelLibraryError.busy("Model files are still in use.", presentationCode: "model.failure.modelLeaseActive")
            }
            let from = isPublished ? directory : staging
            let leaf = isPublished ? publishedLeaf : retiredLeaf
            let derived = try isPublished || hasRetired ? from.child(leaf) : nil
            let owned = try derived.map { try validateAttachmentCleanupLeaves($0, record: value, parent: from) }
            let code = "model.fileFailure.removeEmptyModelSubdirectory"
            var updated = current
            updated.verifiedFiles = value.sourceFiles
            updated.control?.preparationRecipe = nil; updated.control?.requiredPaths = nil
            updated.record = updated.record.replacingTotalBytes(entry.totalBytes); updated.record.downloadedBytes = entry.totalBytes
            var moved = false
            do {
                try persistAttachmentRecovery(updated, purpose: "attachmentCleanup") {
                    try validateAttachmentJournal(name, identity: identity)
                    guard try directory.entries(expectedPaths: Set(live.keys)) == actual else {
                        throw ModelLibraryError.unsafePath("Model files changed before attachment retirement.", presentationCode: "model.failure.deletionDirectoryChanged")
                    }
                    if let derived, let owned {
                        guard try derived.entries(expectedPaths: attachment.paths) == owned else {
                            throw ModelLibraryError.unsafePath("Prepared files changed before attachment retirement.", presentationCode: "model.failure.deletionDirectoryChanged")
                        }
                    }
                    if isPublished, let derived {
                        try moveAttachmentRecoveryDirectory(derived, from: directory, leaf: publishedLeaf, to: staging, target: retiredLeaf, code: code)
                        moved = true
                        try checkpoint("attachmentCleanup.afterMove")
                    }
                    if derived != nil { try syncAttachmentMove(directory, staging, code: code) }
                    try checkpoint("attachmentCleanup.beforeIndexRename")
                }
            } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { committed = true; throw error }
                if moved, let derived, let owned {
                    do {
                        let held = try staging.child(retiredLeaf)
                        guard held.identity.sameNode(derived.identity), try held.entries(expectedPaths: attachment.paths) == owned else {
                            throw ModelLibraryError.integrity("attachment retirement directory changed; retained.", presentationCode: "model.failure.deletionDirectoryChanged")
                        }
                        try moveAttachmentRecoveryDirectory(held, from: staging, leaf: retiredLeaf, to: directory, target: publishedLeaf, code: code)
                        try syncAttachmentMove(directory, staging, code: code)
                    } catch let rollbackError { throw attachmentRecoveryRollbackError(error, rollbackError: rollbackError) }
                }
                throw error
            }
            committed = true
        }

        // With the raw model durably indexed, this is disposal of the retired
        // inode. A failure leaves its journal pending without disabling the model.
        try validateAttachmentJournal(name, identity: identity)
        if try Self.exists(retiredLeaf, in: staging) {
            let retired = try staging.child(retiredLeaf)
            let files = try validateAttachmentCleanupLeaves(retired, record: value, parent: staging)
            try retired.removeRemainingKnownFiles(value.derivedFiles) { path in
                try checkpoint("attachmentCleanup.beforeUnlink." + path)
                guard let expected = files[path] else {
                    throw ModelLibraryError.unsafePath("attachment retirement leaf appeared after validation.", presentationCode: "model.failure.deletionDirectoryChanged")
                }
                try retired.requireAttachmentLeafRemoval(path, expected: expected)
            }
            try retired.validateLocation()
            guard unlinkat(staging.descriptor, retiredLeaf, AT_REMOVEDIR) == 0 else {
                throw ModelDirectory.failure("Remove retired attachment directory", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
            }
        }
        // Also confirm absence left by an earlier unlink whose sync failed.
        try syncAttachmentMove(directory, staging, code: "model.fileFailure.removeEmptyModelSubdirectory")
        try retireAttachmentJournal(name, identity: identity)
    }

    private func validateAttachmentCleanupLeaves(_ derived: ModelDirectory, record: AttachmentCleanup,
                                          parent: ModelDirectory) throws -> [String: ModelFileIdentity] {
        guard derived.identity.sameNode(record.derivedRoot) else {
            throw ModelLibraryError.integrity("Prepared file owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let attachment = try ModelAttachment(entry(for: record.id))
        let files = try derived.entries(expectedPaths: attachment.paths)
        guard files.allSatisfy({ record.derivedFiles[$0.key] == $0.value }) else {
            throw ModelLibraryError.unsafePath("Deletion directory changed; files retained.", presentationCode: "model.failure.deletionDirectoryChanged")
        }
        let code = "model.fileFailure.removeEmptyModelSubdirectory"
        try requireAttachmentRecoveryWriteAccess(to: parent, presentationCode: code)
        try requireAttachmentRecoveryWriteAccess(to: derived, presentationCode: "model.fileFailure.removeVerifiedFile")
        try ModelDirectory.requireAttachmentEntryChange(parent.descriptor, permissions: [ACL_DELETE_CHILD], code: code)
        try ModelDirectory.requireAttachmentEntryChange(derived.descriptor, permissions: [ACL_DELETE, ACL_DELETE_CHILD], code: code)
        for (path, identity) in files { try derived.requireAttachmentLeafRemoval(path, expected: identity) }
        return files
    }
}

public extension ModelLibrary {
    func recoveryRecordRevealURL(_ record: ModelAttachmentRecoveryRecord) throws -> URL {
        try stateDirectory.validateLocation()
        guard record.stateDirectory == stateDirectory.url else {
            throw ModelLibraryError.integrity("The recovery record location changed.")
        }
        if let (intent, _) = try? readAttachmentSetAsideIntent(), intent.name == record.name {
            let archive = libraryRoot.flatMap { try? setAsideArchive(intent, root: $0) }
            if let journal = verifiedSetAsideJournalURL(intent, archive: archive) { return journal }
            if let stage = verifiedSetAsideStageURL(intent, root: libraryRoot, archive: archive) { return stage }
            if let archive {
                if (try? archive.fileIdentity("README.txt")) == intent.readmeIdentity {
                    return archive.url.appendingPathComponent("README.txt")
                }
                return archive.url
            }
        }
        if let identity = record.identity, (try? stateDirectory.fileIdentity(record.name)) == identity {
            return stateDirectory.url.appendingPathComponent(record.name)
        }
        return stateDirectory.url
    }

    func confirmableAttachmentSetAside(_ record: ModelAttachmentRecoveryRecord) throws -> ModelAttachmentSetAsideConfirmation {
        do { return try planAttachmentSetAside(record) }
        catch { throw attachmentSetAsideFailure(error) }
    }

    func setAsideAttachmentRecoveryRecord(_ confirmation: ModelAttachmentSetAsideConfirmation) throws {
        do {
            try requireAdmission()
            try requireIdleWorker()
            try Task.checkCancellation()
            let current = try planAttachmentSetAside(confirmation.record)
            guard let root = libraryRoot, current.stage == confirmation.stage,
                  current.skippedStage == confirmation.skippedStage, current.pendingIntent == confirmation.pendingIntent,
                  current.stageObserved == confirmation.stageObserved, current.stageArchived == confirmation.stageArchived,
                  current.journalArchived == confirmation.journalArchived else {
                throw ModelLibraryError.integrity("The staging directory changed after confirmation was presented.")
            }
            // Keep validation, moves, rollback, and failure publication in one
            // actor turn. Other model operations cannot enter between renames.
            try archiveAttachmentSetAside(confirmation, root: root)
        } catch { throw attachmentSetAsideFailure(error) }
    }
}

public extension ModelLibrary {
    func clearRebuildableModelFiles(_ resource: ModelResourceID, expected: ModelResource? = nil) async throws {
        try requireAdmission(); try requireIdleWorker()
        let id = resource.modelID
        let wasCleaning = attachmentRecoveryFailures.values.contains { $0.journal == .cleanup && $0.owner == id }
        try requireAttachmentRecovery(for: id); try requireAttachmentLibraryRecoveryCleared()
        let original = try stored(id), entry = try entry(for: id)
        if wasCleaning, original.control?.preparationRecipe == nil { return }
        try requireReviewedResource(resource, expected)
        let attachment = try ModelAttachment(entry)
        guard original.record.storage == .managed, original.control?.preparationRecipe == attachment.recipe,
              !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("Model files are still in use or are not owned preparation files.", presentationCode: "model.failure.modelLeaseActive") }
        let directory = try resolved(original)
        cleanupReservations.insert(id)
        defer { cleanupReservations.remove(id); scheduleDownloads() }
        let verify = Task.detached { try directory.verifyRequired(entry.files) }
        let source = try await withTaskCancellationHandler { try await verify.value } onCancel: { verify.cancel() }
        try Task.checkCancellation()
        let prepared = try directory.child(attachment.directory)
        let files = original.verifiedFiles.reduce(into: [String: ModelFileIdentity]()) { result, pair in
            let prefix = attachment.directory + "/"
            if pair.key.hasPrefix(prefix) { result[String(pair.key.dropFirst(prefix.count))] = pair.value }
        }
        guard !files.isEmpty, try prepared.entries(expectedPaths: Set(files.keys)) == files else {
            throw ModelLibraryError.integrity("Prepared files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let name = attachmentJournalName(.cleanup, for: id)
        do {
            try stateDirectory.atomicWrite(encoder.encode(AttachmentCleanup(id: id, root: directory.identity,
                sourceFiles: source.files, derivedRoot: prepared.identity, derivedFiles: files)), to: name, replace: false)
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                attachmentJournalOwners[name] = id
                retainAttachmentRecoveryFailure(error, journal: .cleanup, name: name, owner: id, recordedID: id)
            }
            throw error
        }
        try finishAttachmentRecovery(.cleanup, name: name, id: id)
    }
}
