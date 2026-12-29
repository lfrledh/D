import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    func recordPreparedOutput(_ url: URL, parentID: ModelID, managedID: ModelID? = nil) throws -> ModelID {
        let parent = try stored(parentID), scope = try ModelScopedLocation(url), directory = try ModelDirectory(scope.url)
        let files = try directory.entries()
        let tree = try directory.requiredTree(paths: Set(files.keys))
        let id = managedID ?? ModelID()
        var control = ModelResourceControl(fileState: .verified, origin: .prepared)
        control.role = .execution; control.parentResourceID = .init(rawValue: parentID.rawValue)
        control.preparationRecipe = parent.recipeIdentity; control.lastVerified = now(); control.requiredPaths = files.keys.sorted()
        // The preparer owns publication. Inventory conservatively treats the output
        // as external; this command never authorizes arbitrary output deletion.
        let publishedRecord = StoredRecord(record: .init(id: id, catalogID: parent.record.catalogID, revision: parent.record.revision,
            storage: managedID == nil ? .external : .managed, state: .installed, availability: .available,
            downloadedBytes: files.values.reduce(0) { $0 + UInt64(max(0, $1.size)) },
            totalBytes: files.values.reduce(0) { $0 + UInt64(max(0, $1.size)) }, error: nil, directory: scope.url,
            activeLeaseCount: 0, registrationState: .unregistered), bookmark: scope.bookmark,
            recipeIdentity: parent.recipeIdentity, verifiedFiles: tree.files, verifiedDirectories: tree.directories,
            verifiedRoot: directory.identity, publicationRoot: managedID == nil ? nil : directory.identity, control: control)
        externalScopes[id] = scope
        if managedID != nil { try commitLocalPublication(publishedRecord) }
        else { disk.records.append(publishedRecord); event(id, "prepared"); try persist(purpose: "prepared") }
        return id
    }
    /// Only an explicit preparation/add command opts in. Old files-only download
    /// intent is unchanged. Keep the preparation slot until validation and save end.
    public func prepareAndRegisterVideo(_ id: ModelID, in parent: URL,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelResourceID {
        if let child = try preparedAdditionResource(for: id) {
            try await registerPreparedResource(child, validate: validate)
            return child
        }
        let output = try await prepareVideo(id, in: parent, checkpoint: { _ in }, completeAddition: validate)
        guard let child = try preparedAdditionResource(for: id), try stored(child.modelID).record.directory?.standardizedFileURL.path == output.standardizedFileURL.path else {
            throw ModelLibraryError.integrity("Prepared model identity changed after addition.", presentationCode: "model.failure.preparedIdentityChangedAfterAddition")
        }
        return child
    }

    /// A retry reuses a uniquely identified published child, never a latest row.
    public func preparedAdditionResource(for parentID: ModelID) throws -> ModelResourceID? {
        try requireAdmission(); try recoverPreparedPublication()
        return try preparedChild(of: stored(parentID)).map { .init(rawValue: $0.record.id.rawValue) }
    }
    func preparedChild(of parent: StoredRecord) throws -> StoredRecord? {
        let parentID = parent.record.id
        let children = disk.records.filter { $0.control?.parentResourceID?.modelID == parentID &&
            $0.control?.role == .execution && $0.control?.fileState == .verified && $0.deletion == nil &&
            $0.recipeIdentity == parent.recipeIdentity && $0.record.catalogID == parent.record.catalogID &&
            $0.record.revision == parent.record.revision }
        guard children.count <= 1 else { throw ModelLibraryError.integrity("More than one prepared copy matches this source; select the exact copy in the model library.", presentationCode: "model.failure.preparedCopiesAmbiguous") }
        return children.first
    }

    func registerDuringPreparation(_ id: ModelID, parentID: ModelID, owner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        guard preparationJobs[parentID]?.lease.id == owner, leases[owner]?.modelID == parentID else {
            throw ModelLibraryError.integrity("Model preparation owner changed.", presentationCode: "model.failure.preparationOwnerChanged")
        }
        let original = try stored(id), directory = try resolved(original)
        guard original.control?.parentResourceID?.modelID == parentID, original.control?.role == .execution,
              original.control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.integrity("Prepared model addition was revoked or changed.", presentationCode: "model.failure.preparedAdditionRevoked")
        }
        let lease = ModelUsageLease(id: UUID(), modelID: id,
            reference: .init(directory: directory.url, revision: original.record.revision))
        leases[lease.id] = lease
        defer { release(lease) }
        do {
            try Task.checkCancellation()
            let reference = try await validate(directory.url)
            try Task.checkCancellation()
            guard preparationJobs[parentID]?.lease.id == owner, leases[owner]?.modelID == parentID,
                  try stored(id).control?.automaticRegistrationRevoked != true else {
                throw ModelLibraryError.integrity("Model preparation owner changed.", presentationCode: "model.failure.preparationOwnerChanged")
            }
            try commitPreparedRegistration(id, reference: reference, original: original)
        } catch { preparedRegistrationFailed(id, error: error); throw error }
    }

    public func registerPreparedResource(_ resource: ModelResourceID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        try await registerPreparedResource(resource, additionOwner: nil, validate: validate)
    }
    private func registerPreparedResource(_ resource: ModelResourceID, additionOwner: UUID?,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        let id = resource.modelID
        try requireAttachmentRecovery(for: id)
        try settlePreparedPublication(for: id)
        let original = try stored(id)
        guard original.control?.role == .execution, original.control?.fileState == .verified else {
            throw ModelLibraryError.unavailable("该资源不是已确认的执行包。", presentationCode: "model.failure.preparedResourceUnconfirmed")
        }
        let directory = try resolved(original)
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: directory.url, revision: original.record.revision))
        leases[lease.id] = lease
        // Keep the heavy-operation slot until adapter validation and persistence finish.
        // Keep a typed D-owned reason across the existing worker's persisted
        // raw diagnostic. The result belongs only to this awaited registration.
        let typedFailure = Mutex<DIssue?>(nil)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let reference = try await validate(directory.url)
                try Task.checkCancellation()
                try await self.commitPreparedRegistration(id, reference: reference, original: original)
            } catch {
                if let issue = error as? DIssue { typedFailure.withLock { $0 = issue } }
                await self.preparedRegistrationFailed(id, error: error)
            }
            await self.release(lease)
            await self.preparedRegistrationEnded(id)
        }
        let worker = workers[id]
        await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
        if let error = try stored(id).record.error {
            // Preserve cancellation only on failure. A committed registration
            // must not turn into a cancellation because its caller stopped late.
            try Task.checkCancellation()
            if let issue = typedFailure.withLock({ $0 }) { throw issue }
            throw ModelLibraryError.unavailable(error)
        }
    }
    private func commitPreparedRegistration(_ id: ModelID, reference: ModelReference, original: StoredRecord) throws {
        let current = try resolved(original)
        guard reference.directory.standardizedFileURL == current.url.standardizedFileURL, reference.revision?.isEmpty == false else {
            throw ModelLibraryError.integrity("执行包验证返回错误的资源身份。", presentationCode: "model.failure.preparedValidationIdentityMismatch")
        }
        mutate(id) { $0.control?.executionRevision = reference.revision; $0.record.registrationState = .registered; $0.record.error = nil; $0.control?.automaticRegistrationRevoked = false }
        event(id, "registered")
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = original }; throw error
        }
    }
    private func preparedRegistrationFailed(_ id: ModelID, error: any Error) {
        mutate(id) { $0.record.retainFailure(error) }; try? persist()
    }
    private func preparedRegistrationEnded(_ id: ModelID) { workers[id] = nil; scheduleDownloads() }
}

extension ModelLibrary {
    /// Explicit full verification, separate from registration and selection.
    public func reverifyResource(_ resource: ModelResourceID,
        preparedValidator: (@Sendable (URL) async throws -> ModelReference)? = nil) async throws {
        try requireAdmission(); try requireIdleWorker()
        let id = resource.modelID
        try requireAttachmentRecovery(for: id)
        let original = try stored(id)
        guard !leases.values.contains(where: { $0.modelID == id }), original.deletion == nil,
              (original.control?.fileState != .partial || (original.needsTokenizerUpgrade == true && original.record.storage == .external && original.control?.role != .execution)),
              original.control?.fileState != .deleted else {
            throw ModelLibraryError.busy("资源正在使用、未完成或已删除，不能完整校验。", presentationCode: "model.failure.fullVerificationUnavailable")
        }
        if original.record.storage == .foreignLibrary {
            try await reverifyForeignRecord(original)
            return
        }
        // External rebind already verifies and preserves the original registration.
        if original.record.storage == .external {
            guard let url = original.record.directory else { throw ModelLibraryError.unavailable("原位置尚不可用。", presentationCode: "model.failure.originalLocationUnavailable") }
            try await rebind(id, to: url, preparedValidator: preparedValidator)
            return
        }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
        try validateManagedRoot(root)
        let directory = try root.child("Installations/" + id.description)
        let remountTree: ModelRequiredTree?
        if original.verifiedRoot?.sameNode(directory.identity) != true {
            // Explicit revalidation only. Admission and runtime FD checks remain strict;
            // root relocation alone never makes a model runnable.
            guard original.control?.role != .execution,
                  let expected = original.verifiedRoot,
                  expected.device == disk.rootDeviceBeforeRemount,
                  expected.device != directory.identity.device,
                  expected.inode == directory.identity.inode,
                  let volume = disk.rootVolumeUUID,
                  try root.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString == volume else {
                throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged")
            }
            let current = try directory.requiredTree(paths: Set(original.verifiedFiles.keys))
            guard !original.verifiedFiles.isEmpty,
                  current.files.allSatisfy({ path, identity in
                      identity.device == directory.identity.device &&
                          original.verifiedFiles[path]?.sameVersionAfterRemount(identity, oldDevice: expected.device) == true
                  }),
                  (original.verifiedDirectories ?? [:]).allSatisfy({ path, identity in
                      identity.device == expected.device && current.directories[path]?.inode == identity.inode &&
                          current.directories[path]?.device == directory.identity.device
                  }) else { throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged") }
            remountTree = current
        } else { remountTree = nil }
        let entry = try entry(for: id)
        setState(id, .verifying)
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                setState(id, .failed)
                mutate(id) { $0.record.retainFailure(error) }
                try? persist()
            } else { mutate(id) { $0 = original } }
            throw error
        }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let job = Task.detached { try original.control?.role == .execution ? directory.verifyRequired(Self.preparedFiles(in: directory, entry: entry)) : Self.verifyExternal(directory, entry: entry) }
                let tree = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                if let remountTree, tree != remountTree {
                    throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged")
                }
                try await self.verified(id, directory: directory, files: tree.files, directories: tree.directories)
                if original.control?.role == .execution { await self.restoreVerifiedExecutionState(id, original: original) }
                await self.workerEnded(id, error: nil)
            } catch { await self.workerEnded(id, error: error) }
        }
        await workers[id]?.value
        if let error = try stored(id).record.error { throw ModelLibraryError.integrity(error) }
    }
    private func restoreVerifiedExecutionState(_ id: ModelID, original: StoredRecord) {
        mutate(id) { $0.record.state = .installed; $0.record.registrationState = original.record.registrationState }
        try? persist(purpose: "executionReverified")
    }
    // A checkpoint without even a recorded URL cannot use today's preference
    // to break a tie. Count offline sources too, but group generated children
    // with their source (a source and its execution copy are one selection).
    func checkLegacyInstallation(_ id: ModelID, reference: ModelReference, missingLocation: Bool) throws {
        if missingLocation {
            let catalog = try stored(id).record.catalogID
            let owners = Set(disk.records.compactMap { row -> ModelID? in
                guard row.record.catalogID == catalog, row.record.directory != nil else { return nil }
                if row.control?.role == .execution, let parent = row.control?.parentResourceID { return parent.modelID }
                return row.record.id
            })
            guard owners.count <= 1 else {
                throw ModelLibraryError.unavailable("Select the installation again.", presentationCode: "modelManagement.multipleFiles")
            }
        }
        try checkKnownResourceRegistration(reference)
    }
    public func checkKnownResourceRegistration(_ reference: ModelReference) throws {
        if let lease = try acquireKnownResource(reference) { release(lease) }
    }
}


extension ModelLocalFileSelection {
    func validateOriginal(in directory: ModelDirectory) throws {
        guard directory.identity == rootIdentity,
              try originalTree.map({ try directory.requiredTree(paths: Set($0.files.keys)) == $0 }) ?? true else {
            throw ModelLibraryError.integrity("Selected files changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
    }
}

extension ModelLibrary {
    func requireOutsideLibraryStorage(_ source: ModelDirectory) throws {
        if source.url.pathComponents.contains(where: { $0.lowercased() == ".d-model-library" }) {
            throw ModelLibraryError.unsafePath("Choose the source library root instead of its private storage.",
                                               presentationCode: "modelManagement.local.chooseLibraryRoot")
        }
    }

    func requireExternalLocation(_ source: ModelDirectory) throws {
        // Recovery can already have a live external owner inside our own
        // staging tree. Preserve its protection under the current lock only.
        // The chooser, rebind and library destination never get this exception.
        if let root = libraryRoot {
            let staging = root.url.path + "/Staging/"
            let path = source.url.path
            if path.hasPrefix(staging),
               !path.dropFirst(staging.count).split(separator: "/").contains(where: { $0.lowercased() == ".d-model-library" }) {
                try validateManagedRoot(root)
                return
            }
        }
        try requireOutsideLibraryStorage(source)
    }

    func requireStandaloneSource(_ source: ModelDirectory) throws {
        // An existing managed row can be selected for its own preparation or
        // retry. That exception never grants a destination or external rebind.
        if disk.records.contains(where: { $0.record.storage == .managed &&
            $0.verifiedRoot?.sameNode(source.identity) == true }) { return }
        try requireOutsideLibraryStorage(source)
    }

    struct ForeignInstallations {
        let root: ModelDirectory
        let installations: ModelDirectory
        let lock: ModelFileHandle
        let owner: UUID
        let markerIdentity: ModelFileIdentity
        let lockIdentity: ModelFileIdentity

        func validateAuthority() throws {
            try root.validateLocation()
            try installations.validateLocation()
            guard try root.fileIdentity("library.lock") == lockIdentity,
                  try root.read("owner.json", maximum: 64) == Data(owner.uuidString.utf8),
                  try root.fileIdentity("owner.json") == markerIdentity else {
                throw ModelLibraryError.integrity("Source library changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
        }
    }

    private func readOnlyInstallations(_ directory: ModelDirectory) throws -> ForeignInstallations {
        try requireOutsideLibraryStorage(directory)
        let root = try directory.child(".d-model-library")
        let lock = ModelFileHandle(try root.openFile("library.lock"))
        guard flock(lock.descriptor, LOCK_SH | LOCK_NB) == 0 else {
            throw ModelLibraryError.busy("Library in use.", presentationCode: "model.failure.libraryUsedByAnotherApp")
        }
        let marker = try root.fileIdentity("owner.json")
        let data = try root.read("owner.json", maximum: 64)
        guard let owner = UUID(uuidString: String(decoding: data, as: UTF8.self)),
              Data(owner.uuidString.utf8) == data, owner != disk.libraryID else {
            throw ModelLibraryError.unsupportedLocalFiles
        }
        let other = ForeignInstallations(root: root, installations: try root.child("Installations"), lock: lock,
            owner: owner, markerIdentity: marker, lockIdentity: try ModelDirectory.identity(lock.descriptor, regular: true))
        try other.validateAuthority()
        return other
    }

    /// Inspect only the published UUID directories of the explicitly selected
    /// library. Derived packs need their own validation and cannot be inferred
    /// from the presence of raw model files.
    private func foreignSelections(_ scope: ModelScopedLocation, directory: ModelDirectory,
                                   entries: [ModelCatalogEntry]) async throws -> [ModelLocalFileSelection] {
        try Task.checkCancellation()
        let other = try readOnlyInstallations(directory)
        defer { withExtendedLifetime((scope, other)) {} }
        let names = try FileManager.default.contentsOfDirectory(atPath: other.installations.url.path)
            .filter { UUID(uuidString: $0) != nil }.sorted()
        var results = [ModelLocalFileSelection]()
        let volumeUUID = try? directory.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let eligible = entries.filter { $0.preparation == .none && !$0.localPreparedOnly &&
            !ModelAttachment.requiresInspection($0) && Self.localVideoProfile($0) == nil }
        var rejected: (any Error)?
        for name in names {
            try Task.checkCancellation()
            let candidate: ModelDirectory
            do { candidate = try other.installations.child(name) }
            catch {
                // Validate the parent lease before skipping an unusable sibling.
                try Task.checkCancellation()
                try other.validateAuthority()
                rejected = error
                continue
            }
            for entry in eligible {
                try Task.checkCancellation()
                guard let tree = try? candidate.requiredTree(paths: Set(entry.files.map(\.path))),
                      entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) }) else { continue }
                let job = Task.detached {
                    try Task.checkCancellation()
                    return try candidate.verifyRequiredInstallation(entry)
                }
                do {
                    let checked = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                    try Task.checkCancellation()
                    guard checked == tree else { throw ModelLibraryError.unsupportedLocalFiles }
                    // An independent copy takes only pinned paths. In-place
                    // use exposes the whole directory to the engine.
                    let exact = (try? candidate.entries(expectedPaths: Set(checked.files.keys))) == checked.files
                    let grant = ModelLocalFileSelection.ForeignGrant(bookmark: scope.bookmark,
                        selectedRoot: directory.identity, owner: other.owner, root: other.root.identity,
                        installations: other.installations.identity, installationName: name,
                        marker: other.markerIdentity, lock: other.lockIdentity, volumeUUID: volumeUUID)
                    results.append(.init(directory: candidate.url, catalogID: entry.id, revision: entry.revision,
                        prepared: false, supportsOriginal: exact, estimatedBytes: entry.totalBytes,
                        rootIdentity: candidate.identity,
                        foreignSource: .init(grant: grant, tree: checked)))
                } catch {
                    try Task.checkCancellation()
                    rejected = error
                }
            }
        }
        try Task.checkCancellation()
        try other.validateAuthority()
        if results.isEmpty { throw rejected ?? ModelLibraryError.unsupportedLocalFiles }
        // A complete installation also supports copying. Keep every complete
        // choice, and only offer copy-only sources where none is complete.
        let complete = Set(results.filter(\.supportsOriginal).map(\.catalogID))
        return results.filter { $0.supportsOriginal || !complete.contains($0.catalogID) }
    }

    func independentCopy(for entry: ModelCatalogEntry) -> StoredRecord? {
        disk.records.first(where: { $0.record.catalogID == entry.id && $0.record.revision == entry.revision
            && $0.record.storage == .managed && $0.record.state == .installed && $0.control?.fileState == .verified
            && $0.record.registrationState == .registered && $0.deletion == nil && (try? resolved($0)) != nil })
    }

    func openForeignSource(at location: URL, installation: ModelFileIdentity, revision: String,
        foreign: ModelLocalFileSelection.ForeignSource, entry: ModelCatalogEntry) throws -> ForeignRead {
        let grant = foreign.grant
        let scope = try ModelScopedLocation.restore(grant.bookmark, readOnly: true)
        let selected = try ModelDirectory(scope.url)
        if let volume = grant.volumeUUID,
           try selected.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString != volume {
            throw ModelLibraryError.integrity("Library changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        guard selected.identity.sameNode(grant.selectedRoot), UUID(uuidString: grant.installationName) != nil else {
            throw ModelLibraryError.integrity("Library changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        let other = try readOnlyInstallations(selected)
        let source = try other.installations.child(grant.installationName)
        guard source.url == location, source.identity == installation,
              other.root.identity.sameNode(grant.root), other.installations.identity.sameNode(grant.installations),
              other.markerIdentity == grant.marker, other.lockIdentity == grant.lock,
              other.owner == grant.owner, entry.revision == revision, entry.preparation == .none,
              !entry.localPreparedOnly, !ModelAttachment.requiresInspection(entry), Self.localVideoProfile(entry) == nil,
              try source.requiredTree(paths: Set(entry.files.map(\.path))) == foreign.tree else {
            throw ModelLibraryError.integrity("Selected installation changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try other.validateAuthority()
        return (scope, other, source)
    }

    func openForeignRecord(_ value: StoredRecord) throws -> ForeignRead {
        try requireAttachmentRecoveryCleared(for: value.record.id)
        guard value.record.storage == .foreignLibrary, let grant = value.foreignGrant,
              let location = value.record.directory, let root = value.verifiedRoot,
              let directories = value.verifiedDirectories else { throw ModelLibraryError.unsupportedLocalFiles }
        let tree = ModelRequiredTree(files: value.verifiedFiles, directories: directories)
        let read = try openForeignSource(at: location, installation: root, revision: value.record.revision,
            foreign: .init(grant: grant, tree: tree), entry: entry(for: value.record.id))
        guard try read.source.entries(expectedPaths: Set(tree.files.keys)) == tree.files else {
            throw ModelLibraryError.integrity("Installation changed.", presentationCode: "model.failure.modelClosureMismatch")
        }
        try read.library.validateAuthority()
        return read
    }

    private func reverifyForeignRecord(_ original: StoredRecord) async throws {
        let id = original.record.id, owner = UUID()
        let read = try openForeignRecord(original)
        defer { withExtendedLifetime(read) {} }
        let entry = try entry(for: id)
        let job = Task.detached {
            guard try read.source.verifyInstallation(entry, files: entry.files) == original.verifiedFiles else {
                throw ModelLibraryError.integrity("Installation changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
            try read.library.validateAuthority()
            return id
        }
        localAddition = (owner, job)
        defer { finishLocalAddition(owner) }
        _ = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        try requireAdmission()
        let current = try stored(id)
        _ = try openForeignRecord(current)
        mutate(id) {
            $0.control?.lastVerified = now()
            $0.record.availability = .available
            $0.record.locationIssue = nil
        }
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = current }
            throw error
        }
    }

    // Only for an explicitly selected, digest-checked installation. Runtime
    // admission still requires openForeignRecord with the current grant.
    private func matchesForeignInstallation(_ existing: StoredRecord, selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource) -> Bool {
        let current = foreign.grant
        guard existing.record.storage == .foreignLibrary,
              existing.record.catalogID == selection.catalogID, existing.record.revision == selection.revision,
              let old = existing.foreignGrant, old.owner == current.owner,
              old.installationName == current.installationName,
              let installation = existing.verifiedRoot, let directories = existing.verifiedDirectories else { return false }

        let oldDevice = old.root.device, newDevice = current.root.device
        if let volume = old.volumeUUID {
            guard volume == current.volumeUUID else { return false }
        } else if oldDevice != newDevice {
            // Older grants embedded the volume in bookmark metadata. Reading
            // that metadata does not resolve the bookmark or open the old URL.
            guard let volume = NSURL.resourceValues(forKeys: [.volumeUUIDStringKey],
                fromBookmarkData: old.bookmark)?[.volumeUUIDStringKey] as? String,
                volume == current.volumeUUID else { return false }
        }
        func sameNode(_ a: ModelFileIdentity, _ b: ModelFileIdentity) -> Bool {
            a.device == oldDevice && b.device == newDevice && a.inode == b.inode
        }
        func sameVersion(_ a: ModelFileIdentity, _ b: ModelFileIdentity) -> Bool {
            sameNode(a, b) && (a == b || a.sameVersionAfterRemount(b, oldDevice: oldDevice))
        }
        guard sameNode(old.selectedRoot, current.selectedRoot), sameNode(old.root, current.root),
              sameNode(old.installations, current.installations),
              sameVersion(old.marker, current.marker), sameVersion(old.lock, current.lock),
              sameVersion(installation, selection.rootIdentity),
              directories.count == foreign.tree.directories.count,
              existing.verifiedFiles.count == foreign.tree.files.count else { return false }
        for (path, node) in directories {
            guard let fresh = foreign.tree.directories[path], sameNode(node, fresh) else { return false }
        }
        for (path, file) in existing.verifiedFiles {
            guard let fresh = foreign.tree.files[path], sameVersion(file, fresh) else { return false }
        }
        return true
    }

    private func registerForeignReference(_ selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource, entry: ModelCatalogEntry,
        source: ModelDirectory, library: ForeignInstallations) throws -> ModelID {
        guard selection.supportsOriginal,
              try source.entries(expectedPaths: Set(foreign.tree.files.keys)) == foreign.tree.files else {
            throw DIssue("Copy required.", code: "modelManagement.local.foreignIncomplete")
        }
        try library.validateAuthority()
        try Task.checkCancellation()
        let previous = disk.records
        let id: ModelID
        if let existing = previous.first(where: { matchesForeignInstallation($0, selection: selection, foreign: foreign) }) {
            id = existing.record.id
            try requireAttachmentRecoveryCleared(for: id)
            guard !leases.values.contains(where: { $0.modelID == id }) else {
                throw ModelLibraryError.busy("Model in use.", presentationCode: "model.failure.modelRelocationBusy")
            }
            mutate(id) {
                if let old = existing.record.directory, old != source.url {
                    $0.retiredLocations = (existing.retiredLocations ?? []) + [.init(url: old, root: existing.verifiedRoot)]
                }
                $0.foreignGrant = foreign.grant
                $0.record.registrationState = .registered
                $0.control?.automaticRegistrationRevoked = false
            }
        } else {
            id = ModelID()
            disk.records.append(StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                storage: .foreignLibrary, state: .installed, availability: .available, downloadedBytes: entry.totalBytes,
                totalBytes: entry.totalBytes, error: nil, directory: source.url, activeLeaseCount: 0),
                foreignGrant: foreign.grant, recipeIdentity: try Self.recipeIdentity(entry),
                control: .init(fileState: .verified, origin: .foreignLibrary)))
        }
        try verified(id, directory: source, files: foreign.tree.files, directories: foreign.tree.directories)
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk.records = previous
            throw error
        }
        return id
    }

    private func reuseForeignInstallation(_ selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource, storage: ModelStorageKind) async throws -> ModelID {
        let entry = try catalogEntry(selection.catalogID)
        let (scope, other, source) = try openForeignSource(at: selection.directory, installation: selection.rootIdentity,
            revision: selection.revision, foreign: foreign, entry: entry)
        defer { withExtendedLifetime((scope, other)) {} }
        if storage != .managed {
            return try registerForeignReference(selection, foreign: foreign, entry: entry, source: source, library: other)
        }
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        try validateManagedRoot(root)
        if let existing = independentCopy(for: entry) {
            _ = try resolved(existing)
            return existing.record.id
        }
        return try await publishIndependentCopy(original: nil, source: source, root: root, entry: entry,
            copyFiles: entry.files, expected: foreign.tree, checkpoint: { _ in }, afterIndexRename: {}, foreignLibrary: other)
    }

    /// A user-selected folder only. Layout/size narrows the fixed recipes; the
    /// accepted addition still verifies every pinned digest before registration.
    public func inspectLocalCandidates(at url: URL, catalogID: String? = nil, revision: String? = nil,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> [ModelLocalFileSelection] {
        try requireAdmission()
        try Task.checkCancellation()
        let id = UUID()
        let job = Task {
            try await performLocalInspection(at: url, catalogID: catalogID, revision: revision, validatePrepared: validatePrepared)
        }
        localInspections[id] = job
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        let registered = localInspections.removeValue(forKey: id)
        try Task.checkCancellation()
        guard accepting, registered != nil else { throw CancellationError() }
        return try result.get()
    }

    private func performLocalInspection(at url: URL, catalogID: String?, revision: String?,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> [ModelLocalFileSelection] {
        try Task.checkCancellation()
        if let catalogID { try requireOffered(catalogID) }
        let scope = try ModelScopedLocation(url, readOnly: true), directory = try ModelDirectory(scope.url)
        defer { withExtendedLifetime(scope) {} }
        try requireStandaloneSource(directory)
        let entries = catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) && (catalogID == nil || $0.id == catalogID) && (revision == nil || $0.revision == revision) }
        if try Self.exists(".d-model-library", in: directory) {
            return try await foreignSelections(scope, directory: directory, entries: entries)
        }
        let prepared = try Self.exists("D-VIDEO-PACK.json", in: directory) || Self.exists("D-VIDEO-PREPARED.json", in: directory)
        let reference: ModelReference?
        if prepared {
            guard let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            reference = try await validatePrepared(directory.url)
        } else { reference = nil }
        var matches = [ModelLocalFileSelection]()
        for entry in entries {
            try Task.checkCancellation()
            if let reference {
                guard entry.workflowIdentity == "video:" + (reference.revision ?? ""),
                      reference.directory.standardizedFileURL == directory.url.standardizedFileURL else { continue }
                let files = try Self.preparedFiles(in: directory, entry: entry)
                let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
                guard files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { continue }
                matches.append(.init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: true,
                    supportsOriginal: true, estimatedBytes: files.reduce(0) { $0 + $1.size }, rootIdentity: directory.identity,
                    originalTree: tree))
            } else if Self.localVideoProfile(entry) != nil {
                if let selection = try? Self.inspectRawVideo(directory, entry: entry) { matches.append(selection) }
            } else if !entry.localPreparedOnly,
                      let tree = try? directory.requiredTree(paths: Set(entry.files.map(\.path))),
                      entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) {
                matches.append(.init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
                    supportsOriginal: entry.preparation == .none, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity,
                    preparationBytes: try ModelAttachment.ifDeclared(entry)?.estimatedDerivedBytes(in: directory),
                    originalTree: tree))
            } else if let partial = try Self.componentSelection(entry, in: directory, grant: scope.bookmark) {
                try requireOutsideLibraryStorage(directory)
                matches.append(partial)
            }
        }
        if matches.isEmpty, !prepared, catalogID == nil, revision == nil {
            matches = try await discoverChildren(of: directory, bookmark: scope.bookmark, entries: entries)
        }
        if matches.isEmpty, !prepared {
            // Offer a repair hint only. Never register, select or bypass a digest on a near match.
            var hints = [(entry: ModelCatalogEntry, file: String)]()
            var pathError: ModelLibraryError?
            for entry in entries where !entry.localPreparedOnly && Self.localVideoProfile(entry) == nil && entry.files.count >= 2 {
                var missing: String?
                var consistent = true
                for item in entry.files {
                    try Task.checkCancellation()
                    do {
                        if try directory.fileIdentity(item.path).size != Int64(item.size) {
                            consistent = false
                            break
                        }
                    } catch ModelLibraryError.fileAccess(_, ENOENT, _, _) {
                        if missing != nil { consistent = false; break }
                        missing = item.path
                    } catch let error as ModelLibraryError {
                        pathError = pathError ?? error
                        consistent = false
                        break
                    }
                }
                if consistent, let missing { hints.append((entry, missing)) }
            }
            if let error = pathError { throw error }
            if hints.count == 1, let hint = hints.first {
                throw ModelLibraryError.unavailable("Missing \(hint.file) for \(hint.entry.id)",
                    presentationCode: "modelManagement.local.missingComponent",
                    arguments: ["model": hint.entry.title, "file": hint.file])
            }
        }
        guard !matches.isEmpty else { throw ModelLibraryError.unsupportedLocalFiles }
        return matches
    }

    // Never invoke the recursive inspection/registration path here. Probe only
    // fixed filenames, sizes and identities. Markers are validated on explicit add.
    private func discoverChildren(of root: ModelDirectory, bookmark: Data,
                                  entries: [ModelCatalogEntry]) async throws -> [ModelLocalFileSelection] {
        var choices = [ModelLocalFileSelection]()
        var parents = [""]
        for depth in 1...2 {
            var next = [String]()
            for prefix in parents {
                try Task.checkCancellation()
                guard let parent = prefix.isEmpty ? root : try? root.child(String(prefix.dropLast())),
                      parent.identity.device == root.identity.device else { continue }
                let names: [String]
                do { names = try parent.discoveryChildren() }
                catch { try Task.checkCancellation(); if depth == 1 { throw error }; continue }
                for name in names {
                    try Task.checkCancellation()
                    await Task.yield()
                    let path = prefix + name
                    guard let child = try? parent.child(name), child.identity.device == root.identity.device,
                          (try? Self.exists(".d-model-library", in: child)) == false,
                          let pack = try? Self.exists("D-VIDEO-PACK.json", in: child),
                          let converted = try? Self.exists("D-VIDEO-PREPARED.json", in: child),
                          !converted else { continue }
                    for entry in entries where !entry.files.isEmpty {
                        try Task.checkCancellation()
                        var paths = entry.files.map { ($0.path, $0.size) }
                        var split = false
                        if pack {
                            if ModelVideoPreparation.profile(for: entry) != nil {
                                paths = paths.map { ("model/" + $0.0, $0.1) }
                            } else if !entry.localPreparedOnly { continue }
                            guard let marker = try? child.fileIdentity("D-VIDEO-PACK.json"),
                                  (1...65536).contains(marker.size) else { continue }
                            paths.append(("D-VIDEO-PACK.json", UInt64(marker.size)))
                        } else if entry.localPreparedOnly {
                            guard Self.localVideoProfile(entry) != nil,
                                  let raw = try? Self.inspectRawVideo(child, entry: entry) else { continue }
                            split = raw.splitVideoSource
                            if split { paths = Self.videoSourceFiles(entry, prefix: "model/").map { ($0.path, $0.size) } }
                        }
                        guard let first = paths.first,
                              (try? child.fileIdentity(first.0).size) == Int64(exactly: first.1),
                              let tree = try? child.requiredTree(paths: Set(paths.map { $0.0 })),
                              paths.allSatisfy({ tree.files[$0.0]?.size == Int64(exactly: $0.1) }) else { continue }
                        let added = disk.records.contains { stored in
                            guard stored.record.catalogID == entry.id, stored.record.revision == entry.revision,
                                  stored.deletion == nil, stored.verifiedRoot?.sameNode(child.identity) == true,
                                  stored.verifiedFiles == tree.files else { return false }
                            if stored.record.registrationState == .registered { return true }
                            return disk.records.contains {
                                $0.control?.parentResourceID?.modelID == stored.record.id &&
                                $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                                $0.record.registrationState == .registered && $0.deletion == nil
                            }
                        }
                        choices.append(.init(directory: child.url, catalogID: entry.id, revision: entry.revision,
                            prepared: pack, supportsOriginal: pack || entry.preparation == .none,
                            estimatedBytes: paths.reduce(UInt64(0)) { $0 + $1.1 }, rootIdentity: child.identity,
                            splitVideoSource: split, originalTree: tree,
                            discovery: .init(bookmark: bookmark, parent: root.identity, relativePath: path, added: added)))
                    }
                    if depth == 1, !pack { next.append(path + "/") }
                }
            }
            parents = next
        }
        try Task.checkCancellation()
        try root.validateLocation()
        return choices
    }

    func openSelection(_ selection: ModelLocalFileSelection) throws -> (ModelScopedLocation, ModelDirectory) {
        if let parts = selection.components {
            let scope = try ModelScopedLocation.restore(parts.primaryGrant, readOnly: true)
            let directory = try ModelDirectory(scope.url)
            try requireOutsideLibraryStorage(directory)
            guard scope.url == selection.directory else { throw ModelLibraryError.unsupportedLocalFiles }
            try selection.validateOriginal(in: directory)
            return (scope, directory)
        }
        guard let scan = selection.discovery else {
            let scope = try ModelScopedLocation(selection.directory, readOnly: true)
            return (scope, try ModelDirectory(scope.url))
        }
        let scope = try ModelScopedLocation.restore(scan.bookmark, readOnly: true)
        let parent = try ModelDirectory(scope.url)
        guard parent.identity.sameNode(scan.parent),
              let child = try? parent.child(scan.relativePath),
              child.url.standardizedFileURL == selection.directory.standardizedFileURL else {
            throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try selection.validateOriginal(in: child)
        return (scope, child)
    }

    /// Explicit chooser inspection only; never called from a view's body or idle refresh.
    public func inspectLocalFiles(at url: URL, catalogID: String,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> ModelLocalFileSelection {
        try requireOffered(catalogID)
        let entry = try catalogEntry(catalogID), scope = try ModelScopedLocation(url, readOnly: true)
        let directory = try ModelDirectory(scope.url)
        try requireStandaloneSource(directory)
        let isPrepared = try Self.exists("D-VIDEO-PACK.json", in: directory) || Self.exists("D-VIDEO-PREPARED.json", in: directory)
        if isPrepared {
            guard entry.preparation != .none, let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            let reference = try await validatePrepared(directory.url)
            guard reference.directory.standardizedFileURL == directory.url.standardizedFileURL,
                  entry.workflowIdentity == "video:" + (reference.revision ?? "") else {
                throw ModelLibraryError.integrity("Prepared files do not match this exact model and precision.", presentationCode: "model.failure.preparedExactModelMismatch")
            }
            return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: true, supportsOriginal: true,
                         estimatedBytes: nil, rootIdentity: directory.identity)
        }
        if Self.localVideoProfile(entry) != nil { return try Self.inspectRawVideo(directory, entry: entry) }
        guard !entry.localPreparedOnly else { throw ModelLibraryError.unsupportedLocalFiles }
        // Validate the selected layout before offering a file-use promise; full
        // content verification remains part of the accepted operation.
        if Self.componentNames(entry) != nil,
           (try? directory.requiredTree(paths: Set(entry.files.map(\.path)))) == nil,
           let partial = try Self.componentSelection(entry, in: directory, grant: scope.bookmark) {
            try requireOutsideLibraryStorage(directory)
            return partial
        }
        let tree = try directory.requiredTree(paths: Set(entry.files.map(\.path)))
        return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
                     supportsOriginal: entry.preparation == .none, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity,
                     preparationBytes: try ModelAttachment.ifDeclared(entry)?.estimatedDerivedBytes(in: directory),
                     originalTree: tree)
    }

    public func registerLocalFiles(_ selection: ModelLocalFileSelection, storage: ModelStorageKind,
        expectedRoot: UUID? = nil, validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(); try Task.checkCancellation()
        if storage == .managed {
            guard let root = libraryRoot, expectedRoot == nil || expectedRoot == connectionID else {
                throw ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged")
            }
            try validateManagedRoot(root)
        }
        let id = UUID()
        let job = Task { try await performLocalAddition(selection, storage: storage, validatePrepared: validatePrepared, owner: id) }
        localAddition = (id, job)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishLocalAddition(id)
        return try result.get()
    }
    func finishLocalAddition(_ id: UUID) {
        guard localAddition?.id == id else { return }
        localAddition = nil; scheduleDownloads()
    }
    func performLocalAddition(_ selection: ModelLocalFileSelection, storage: ModelStorageKind,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?, owner: UUID) async throws -> ModelID {
        try requireAdmission(); try Task.checkCancellation()
        try requireOffered(selection.catalogID)
        try recoverLocalPublication()
        if let foreign = selection.foreignSource {
            return try await reuseForeignInstallation(selection, foreign: foreign, storage: storage)
        }
        guard storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let (scope, directory) = try openSelection(selection)
        defer { withExtendedLifetime(scope) {} }
        try requireStandaloneSource(directory)
        try selection.validateOriginal(in: directory)
        let entry = try catalogEntry(selection.catalogID)
        guard entry.revision == selection.revision else { throw ModelLibraryError.integrity("Selected model revision changed.", presentationCode: "model.failure.selectedRevisionChanged") }
        try checkAttachmentSelection(directory, reusingCopyFor: storage == .managed ? entry.id : nil)
        if storage == .managed, let attachment = try ModelAttachment.ifDeclared(entry) {
            if let source = disk.records.first(where: {
                $0.record.storage == .external && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                    $0.verifiedRoot?.sameNode(directory.identity) == true
            }), let copy = managedCopy(of: source), copy.control?.preparationRecipe == attachment.recipe {
                _ = try resolved(source)
                try acceptAttachedPackage(copy, entry: entry)
                return copy.record.id
            }
            try requireAttachmentLibraryRecoveryCleared()
        }
        guard storage == .managed || selection.supportsOriginal else { throw DIssue("This format requires a model copy.", code: "modelManagement.local.originalUnsupported") }
        if selection.prepared {
            guard let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            return try await registerPreparedLocal(at: directory.url, entry: entry, storage: storage, additionOwner: owner, validate: validatePrepared)
        }
        if Self.localVideoProfile(entry) != nil {
            guard storage == .managed, let validatePrepared else { throw DIssue("This format requires a model copy.", code: "modelManagement.local.originalUnsupported") }
            return try await addRawVideo(selection, entry: entry, source: directory, owner: owner, validate: validatePrepared)
        }
        if selection.requiresComponent {
            guard storage == .managed, !selection.needsComponent else { throw ModelLibraryError.unsupportedLocalFiles }
            return try await publishComponents(selection, entry: entry, source: directory, owner: owner)
        }
        if storage == .managed, let space = try localFileSpace(selection), space.additionalBytes > 0 {
            try requireLocalSpace(space.additionalBytes)
            additionBytes = space.additionalBytes
        }
        defer { additionBytes = 0 }
        let prior = Dictionary(uniqueKeysWithValues: disk.records.map { ($0.record.id, $0.record.registrationState) })
        let source: ModelID
        if storage == .managed, entry.preparation == .required,
           let owned = disk.records.first(where: { $0.record.storage == .managed && $0.record.catalogID == entry.id &&
               $0.record.revision == entry.revision && $0.record.state == .preparationRequired &&
               $0.control?.role != .execution && $0.control?.fileState == .verified && $0.deletion == nil &&
               $0.verifiedRoot?.sameNode(directory.identity) == true }) {
            // Reuse this exact downloaded raw installation. Preparation creates
            // only the execution child, without re-registering/copying the raw bytes.
            _ = try resolved(owned); source = owned.record.id
        } else {
            source = try await registerExternal(at: directory.url, catalogID: entry.id, additionOwner: owner, selection: selection)
        }
        if storage == .external {
            // Only an explicit new original-file selection removes a previous
            // execution-copy binding. A missing copy never silently rebinds.
            if try stored(source).control?.executionCopyID != nil {
                try setExecutionCopy(nil, for: source)
            }
            return source
        }
        // Source inventory is provenance. A new copy request does not also
        // authorize the source as a second execution installation.
        if prior[source] != .registered, try stored(source).record.registrationState == .registered { try unregister(source) }
        if entry.preparation == .none {
            let result = try await copyExistingToLibrary(source, checkpoint: { _ in }, additionOwner: owner)
            if ModelAttachment.requiresInspection(entry) {
                let identity = try conversions.identity(for: entry, residency: .low)
                mutate(result) { $0.control?.weightPreparationConsent = identity }
                try persist()
                try await publishAttachmentFiles(result, additionOwner: owner)
            }
            try registerResource(.init(rawValue: result.rawValue))
            return result
        }
        guard let validatePrepared, let root = libraryRoot else { throw ModelLibraryError.unavailable("Choose a model library and a supported preparation engine.", presentationCode: "model.failure.libraryAndPreparerRequired") }
        try validateManagedRoot(root)
        // Retry an already published exact prepared child, including registration
        // failure, without rerunning conversion or copying the raw source first.
        if let prior = disk.records.first(where: { $0.control?.parentResourceID?.modelID == source &&
            $0.control?.role == .execution && $0.control?.fileState == .verified && $0.record.storage == .managed }) {
            try await registerPreparedResource(.init(rawValue: prior.record.id.rawValue), additionOwner: owner, validate: validatePrepared)
            return prior.record.id
        }
        let id = ModelID(), parent = try root.child("Installations")
        // Keep the preparation slot and parent/child leases through adapter
        // validation and registration persistence before dispatching queued work.
        _ = try await prepareVideo(source, in: parent.url, checkpoint: { _ in },
            managedOutput: id, completeAddition: validatePrepared, additionOwner: owner)
        return id
    }

    private func registerPreparedLocal(at url: URL, entry: ModelCatalogEntry, storage: ModelStorageKind, additionOwner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        let scope = try ModelScopedLocation(url, readOnly: true), source = try ModelDirectory(scope.url)
        if let owner = disk.records.first(where: { $0.record.storage == .managed && $0.verifiedRoot?.sameNode(source.identity) == true }) {
            guard owner.record.catalogID == entry.id, storage == .managed else { throw ModelLibraryError.busy("This folder already belongs to a managed installation; use its existing record.", presentationCode: "model.failure.managedFolderExistingRecord") }
            try await registerPreparedResource(.init(rawValue: owner.record.id.rawValue), additionOwner: additionOwner, validate: validate)
            return owner.record.id
        }
        let existing = disk.records.first { $0.record.catalogID == entry.id && $0.control?.role == .execution &&
            $0.record.storage == .external && $0.verifiedRoot?.sameNode(source.identity) == true }
        let sourceID: ModelID
        if let existing { sourceID = existing.record.id }
        else {
            let id = ModelID()
            let job = Task.detached { try source.verifyRequired(Self.preparedFiles(in: source, entry: entry)) }
            // Hold the same serialized heavy-operation slot through full verification,
            // adapter validation and record publication. Shutdown drains this task.
            workers[id] = Task { [weak self] in
                guard let self else { return }
                do {
                    let tree = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                    let reference = try await validate(source.url)
                    try Task.checkCancellation()
                    guard entry.workflowIdentity == "video:" + (reference.revision ?? ""),
                          reference.directory.standardizedFileURL == source.url.standardizedFileURL,
                          try source.requiredTree(paths: Set(tree.files.keys)) == tree else {
                        throw DIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
                    }
                    try await self.recordExternalPrepared(id, entry: entry, source: source, scope: scope, tree: tree, reference: reference)
                } catch { await self.setLocalRegistrationFailure(id, error: error) }
            }
            let worker = workers[id]
            await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
            workers[id] = nil
            defer { localRegistrationFailures[id] = nil; scheduleDownloads() }
            if let error = localRegistrationFailures[id] { throw error }
            try Task.checkCancellation()
            sourceID = id
        }
        if storage == .external {
            try await registerPreparedResource(.init(rawValue: sourceID.rawValue), additionOwner: additionOwner, validate: validate)
            return sourceID
        }
        let result = try await copyExistingToLibrary(sourceID, checkpoint: { _ in }, additionOwner: additionOwner)
        try await registerPreparedResource(.init(rawValue: result.rawValue), additionOwner: additionOwner, validate: validate)
        return result
    }
    static func preparedPackBytes(for entry: ModelCatalogEntry) -> UInt64? {
        guard let profile = localVideoProfile(entry),
              let marker = try? JSONEncoder().encode(ExternalVideoModelManifest(profile: profile)) else { return nil }
        let (size, overflow) = entry.totalBytes.addingReportingOverflow(UInt64(marker.count))
        return overflow ? nil : size
    }
    static func localVideoProfile(_ entry: ModelCatalogEntry) -> ExternalVideoExecutionProfile? {
        guard entry.localPreparedOnly, let declared = entry.installationDeclaration,
              declared.assembly == .localComponentSet, let namespace = declared.executionNamespace,
              let profile = ExternalVideoExecutionProfile(rawValue: namespace),
              entry.workflowIdentity == "video:" + profile.modelIdentity, entry.revision == profile.modelRevision else { return nil }
        return profile
    }
    static func videoSourceFiles(_ entry: ModelCatalogEntry, prefix: String) -> [ModelFile] {
        componentFiles(entry, prefix: prefix)
    }
    static func componentFiles(_ entry: ModelCatalogEntry, prefix: String) -> [ModelFile] {
        entry.files.filter { $0.path.hasPrefix(prefix) }.map {
            ModelFile(path: String($0.path.dropFirst(prefix.count)), size: $0.size,
                      sha256: $0.sha256, digestAlgorithm: $0.digestAlgorithm)
        }
    }
    private static func inspectRawVideo(_ directory: ModelDirectory, entry: ModelCatalogEntry) throws -> ModelLocalFileSelection {
        func matches(_ files: [ModelFile]) -> Bool {
            guard !files.isEmpty, let tree = try? directory.requiredTree(paths: Set(files.map(\.path))) else { return false }
            return files.allSatisfy { tree.files[$0.path]?.size == Int64($0.size) }
        }
        let combined = matches(entry.files)
        guard combined || matches(videoSourceFiles(entry, prefix: "model/")) else { throw ModelLibraryError.unsupportedLocalFiles }
        return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
            supportsOriginal: false, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity, splitVideoSource: !combined)
    }
    /// The companion is selected explicitly; no sibling-directory or whole-disk search.
    public func selectLocalTextEncoder(_ selection: ModelLocalFileSelection, at url: URL) throws -> ModelLocalFileSelection {
        guard selection.splitVideoSource, !selection.prepared else { throw ModelLibraryError.unsupportedLocalFiles }
        let entry = try catalogEntry(selection.catalogID)
        guard Self.localVideoProfile(entry) != nil, entry.revision == selection.revision else { throw ModelLibraryError.unsupportedLocalFiles }
        let scope = try ModelScopedLocation(url), directory = try ModelDirectory(scope.url)
        try requireOutsideLibraryStorage(directory)
        let files = Self.videoSourceFiles(entry, prefix: "text_encoder/")
        let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
        guard !files.isEmpty, files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.unsupportedLocalFiles }
        var result = selection; result.textEncoderDirectory = directory.url; result.textEncoderRootIdentity = directory.identity
        return result
    }
    private func noteCopyDirectory(_ path: String, identity: ModelFileIdentity) {
        copyKnownDirectories[path] = identity
    }
    private func addRawVideo(_ selection: ModelLocalFileSelection, entry: ModelCatalogEntry, source: ModelDirectory,
        owner: UUID, validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        guard let profile = Self.localVideoProfile(entry), libraryRoot != nil else { throw ModelLibraryError.libraryLocationRequired }
        let exactValidator: @Sendable (URL) async throws -> ModelReference = { url in
            let reference = try await validate(url)
            guard reference.revision == profile.modelIdentity, reference.directory.standardizedFileURL == url.standardizedFileURL else {
                throw DIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
            }
            return reference
        }
        return try await publishComponents(selection, entry: entry, source: source, owner: owner,
                                           profile: profile, validate: exactValidator)
    }

    func publishComponents(_ selection: ModelLocalFileSelection, entry: ModelCatalogEntry, source: ModelDirectory,
        owner: UUID, profile: ExternalVideoExecutionProfile? = nil,
        validate: (@Sendable (URL) async throws -> ModelReference)? = nil) async throws -> ModelID {
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        let pieces = selection.components
        if let pieces {
            guard profile == nil, validate == nil, !selection.splitVideoSource, selection.textEncoderDirectory == nil,
                  let pair = Self.componentNames(entry), pieces.primary == pair.0, pieces.supplemental == pair.1,
                  pieces.tree != nil, pieces.identity != nil, pieces.other != nil else {
                throw ModelLibraryError.unsupportedLocalFiles
            }
        } else if profile == nil || validate == nil { throw ModelLibraryError.unsupportedLocalFiles }
        let first = pieces?.primary ?? "model"
        let second = pieces?.supplemental ?? "text_encoder"
        let split = selection.splitVideoSource || pieces != nil
        let companionScope: ModelScopedLocation?
        if let pieces {
            guard let bookmark = pieces.secondaryGrant else { throw ModelLibraryError.unsupportedLocalFiles }
            companionScope = try ModelScopedLocation.restore(bookmark, readOnly: true)
            guard companionScope?.url == pieces.other else { throw ModelLibraryError.unsupportedLocalFiles }
        } else {
            companionScope = try selection.textEncoderDirectory.map(ModelScopedLocation.init)
        }
        let companion = try companionScope.map { try ModelDirectory($0.url) }
        guard !split || (companion != nil && companion?.identity == (pieces?.identity ?? selection.textEncoderRootIdentity)) else {
            throw ModelLibraryError.unsupportedLocalFiles
        }
        if let companion, pieces != nil {
            try requireOutsideLibraryStorage(source)
            try requireOutsideLibraryStorage(companion)
            try checkAttachmentSelection(companion, reusingCopyFor: entry.id)
            guard !companion.identity.sameNode(source.identity) else { throw ModelLibraryError.unsupportedLocalFiles }
        }
        try validateManagedRoot(root)
        let sourceRoots = [source.identity] + (companion.map { [$0.identity] } ?? [])
        let modelFiles = split ? Self.componentFiles(entry, prefix: first + "/") : entry.files
        let encoderFiles = split ? Self.componentFiles(entry, prefix: second + "/") : []
        let verification = Task.detached { () throws -> (ModelRequiredTree, ModelRequiredTree?) in
            let first = try source.verifyRequired(modelFiles)
            let second = try companion.map { try $0.verifyRequired(encoderFiles) }
            return (first, second)
        }
        let (modelTree, encoderTree) = try await withTaskCancellationHandler { try await verification.value } onCancel: { verification.cancel() }
        try Task.checkCancellation()
        if let pieces {
            guard modelTree == selection.originalTree, encoderTree == pieces.tree else {
                throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
        }
        // A completed copy or post-publication save retry uses the already durable
        // exact installation. It never recopies weights or re-enables a removed one.
        let prior = profile == nil ? matchingComponentCopy(entry, roots: sourceRoots) : disk.records.first(where: { $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
            $0.record.storage == .managed && $0.localSourceRoots?.count == sourceRoots.count &&
            zip($0.localSourceRoots ?? [], sourceRoots).allSatisfy({ $0.sameNode($1) }) &&
            $0.deletion == nil && $0.control?.role == .execution &&
            $0.control?.fileState == .verified && $0.control?.automaticRegistrationRevoked != true })
        if let prior {
            if let validate {
                try await registerPreparedResource(.init(rawValue: prior.record.id.rawValue), additionOwner: owner, validate: validate)
            } else {
                guard prior.record.registrationState == .registered else { throw ModelLibraryError.unsupportedLocalFiles }
                _ = try resolved(prior)
            }
            return prior.record.id
        }
        guard let space = try localFileSpace(selection) else { throw ModelLibraryError.unsupportedLocalFiles }
        try requireLocalSpace(space.additionalBytes)
        let id = ModelID(), staging = try root.child("Staging")
        let stage = try staging.child(id.description, create: true)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + entry.revision).utf8)
        try stage.atomicWrite(marker, to: "owner", replace: false)
        let content = try stage.child("Content", create: true)
        copyKnownFiles = [:]; copyKnownDirectories = [:]
        var journaled = false
        currentCopy = .init(sourceID: id, copiedBytes: 0, totalBytes: space.additionalBytes)
        defer { copyJob = nil; currentCopy = nil; copyKnownFiles = [:]; copyKnownDirectories = [:]; withExtendedLifetime(companionScope) {} }
        do {
        let descriptor = try profile.map { try JSONEncoder().encode(ExternalVideoModelManifest(profile: $0)) }
        let markerFiles: [ModelFile] = descriptor.map { [.init(path: ExternalVideoModelManifest.filename,
            size: UInt64($0.count), sha256: DChecksum.sha256($0))] } ?? []
        let required = entry.files + markerFiles
        let total = entry.totalBytes + UInt64(descriptor?.count ?? 0)
        // The existing serialized local-addition task owns this bounded copy.
        // Failure retains only this owned stage; originals are read-only.
        let copyCheckpoint = checkpoint
        let job = Task.detached { [self] in
            if split {
                let modelTarget = try content.child(first, create: true)
                await self.noteCopyDirectory(first, identity: modelTarget.identity)
                try await modelTarget.copyRequired(modelFiles, from: source, expected: modelTree) { path, bytes, identity in
                    await self.noteCopy(path: first + "/" + path, bytes: bytes, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
                guard let companion, let encoderTree else { throw ModelLibraryError.unsupportedLocalFiles }
                let encoderTarget = try content.child(second, create: true)
                await self.noteCopyDirectory(second, identity: encoderTarget.identity)
                try copyCheckpoint("localVideo.encoderCreated")
                let offset = modelFiles.reduce(UInt64(0)) { $0 + $1.size }
                try await encoderTarget.copyRequired(encoderFiles, from: companion, expected: encoderTree) { path, bytes, identity in
                    await self.noteCopy(path: second + "/" + path, bytes: bytes + offset, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
            } else {
                try await content.copyRequired(entry.files, from: source, expected: modelTree) { path, bytes, identity in
                    await self.noteCopy(path: path, bytes: bytes, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
            }
            if let descriptor {
                try content.atomicWrite(descriptor, to: ExternalVideoModelManifest.filename, replace: false)
                await self.noteCopy(path: ExternalVideoModelManifest.filename, bytes: space.additionalBytes, identity: try content.fileIdentity(ExternalVideoModelManifest.filename), sourceID: id, total: space.additionalBytes)
            }
            let verified = try content.verify(required)
            guard try source.requiredTree(paths: Set(modelFiles.map(\.path))) == modelTree,
                  try companion.map({ try $0.requiredTree(paths: Set(encoderFiles.map(\.path))) }) == encoderTree else {
                throw DIssue("Selected model files changed during preparation.", code: "modelManagement.local.filesChanged")
            }
            return verified
        }
        copyJob = job
        let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        copyJob = nil // Completed bytes no longer occupy the copy worker; localAddition still owns the transaction.
        try Task.checkCancellation()
        guard try content.entries(expectedPaths: Set(required.map(\.path))) == verified else {
            throw DIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
        }
        try source.validateLocation(); try companion?.validateLocation(); try validateManagedRoot(root)
        let installations = try root.child("Installations")
        var control = ModelResourceControl(fileState: .verified, origin: .local)
        if let profile { control.role = .execution; control.executionRevision = profile.modelIdentity }
        control.lastVerified = now()
        control.requiredPaths = required.map(\.path).sorted()
        let record = StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision, storage: .managed,
            state: .installed, availability: .available, downloadedBytes: total,
            totalBytes: total, error: nil, directory: installations.url.appendingPathComponent(id.description),
            activeLeaseCount: 0, registrationState: profile == nil ? .registered : .unregistered), recipeIdentity: try Self.recipeIdentity(entry),
            verifiedFiles: verified, verifiedRoot: content.identity, localSourceRoots: sourceRoots, publicationRoot: content.identity, control: control)
        try stageLocalPublication(record, stagePath: "Staging/" + id.description + "/Content", afterRename: { try copyCheckpoint("localVideo.journalPublished") })
        journaled = true
        guard DFileIO.publish(stage.descriptor, "Content", installations.descriptor, id.description),
              fsync(stage.descriptor) == 0, fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("Publish prepared model", presentationCode: "model.fileFailure.publishPreparedModel") }
        let installed = try installations.child(id.description)
        guard installed.identity.sameNode(content.identity),
              try installed.entries(expectedPaths: Set(required.map(\.path))) == verified else {
            throw ModelLibraryError.integrity("Published files changed.", presentationCode: "model.failure.copyChangedAfterPublication")
        }
        try commitLocalPublication(record)
        try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
        if let validate {
            try await registerPreparedResource(.init(rawValue: id.rawValue), additionOwner: owner, validate: validate)
        } else {
            _ = try resolved(stored(id))
        }
        return id
        } catch {
            if !journaled && (try? Self.exists("local-publication.json", in: stateDirectory)) == false {
                // Only files observed as this copy's own writes may be removed.
                // Changed/unknown entries cause cleanup to refuse, never guessed deletion.
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: content, knownDirectories: copyKnownDirectories) }
                catch { throw DIssue("Preparation stopped; changed staging files retained at \(stage.url.path): \(error.localizedDescription)", code: "modelManagement.local.stagingRetained") }
            }
            throw error
        }
    }
    static func preparedFiles(in directory: ModelDirectory, entry: ModelCatalogEntry) throws -> [ModelFile] {
        switch try ModelPreparationPlan.package(for: entry) {
        case .components:
            let data = try directory.read(ExternalVideoModelManifest.filename, maximum: 65_536)
            let manifest = try JSONDecoder().decode(ExternalVideoModelManifest.self, from: data)
            try manifest.validate()
            guard localVideoProfile(entry) == manifest.profile, entry.revision == manifest.modelRevision else {
                throw ModelLibraryError.integrity("Prepared pack differs from the exact local recipe.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
            }
            return entry.files + [.init(path: ExternalVideoModelManifest.filename, size: UInt64(data.count), sha256: DChecksum.sha256(data))]
        case .convert:
            return try ModelConvertedPackage.requiredFiles(in: directory, entry: entry)
        case .assemble:
            return try ModelVideoPreparation.requiredFiles(in: directory, entry: entry)
        case nil:
            throw ModelLibraryError.invalidCatalog("Unsupported prepared model recipe.", presentationCode: "model.failure.preparedRecipeUnsupported")
        }
    }
    private func recordExternalPrepared(_ id: ModelID, entry: ModelCatalogEntry, source: ModelDirectory,
        scope: ModelScopedLocation, tree: ModelRequiredTree, reference: ModelReference) throws {
        var control = ModelResourceControl(fileState: .verified, origin: .local)
        control.role = .execution; control.executionRevision = reference.revision
        control.lastVerified = now(); control.requiredPaths = tree.files.keys.sorted()
        let size = tree.files.values.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
        disk.records.append(.init(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
            storage: .external, state: .installed, availability: .available, downloadedBytes: size, totalBytes: size,
            error: nil, directory: source.url, activeLeaseCount: 0, registrationState: .unregistered), bookmark: scope.bookmark,
            recipeIdentity: try Self.recipeIdentity(entry), verifiedFiles: tree.files, verifiedDirectories: tree.directories,
            verifiedRoot: source.identity, control: control))
        externalScopes[id] = scope
        try persist(purpose: "localPreparedSource")
    }
    private func setLocalRegistrationFailure(_ id: ModelID, error: any Error) { localRegistrationFailures[id] = error }

}
