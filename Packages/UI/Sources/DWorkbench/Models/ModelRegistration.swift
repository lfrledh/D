import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    /// A caller with no explicit installation may only register a unique
    /// directly readable image at the exact selected root. No child inference.
    func registerImage(at selected: URL) async throws -> ModelID {
        let candidates = try await inspectLocalCandidates(at: selected, validatePrepared: nil)
        let images = try candidates.filter { choice in
            guard choice.supportsOriginal, !choice.prepared, choice.discovery == nil,
                  choice.foreignSource == nil,
                  try ModelDirectory.canonicalURL(choice.directory) == ModelDirectory.canonicalURL(selected) else { return false }
            let entry = try catalogEntry(choice.catalogID)
            return entry.revision == choice.revision && (entry.installationDeclaration?.tasks.contains { $0.task == .image }
                ?? (entry.imageProfile != nil))
        }
        guard images.count == 1, let choice = images.first else { throw ModelLibraryError.unsupportedLocalFiles }
        return try await registerExternal(at: selected, catalogID: choice.catalogID, selection: choice)
    }

    public func registerExisting(at selected: URL, catalogID: String,
                                 storage: ModelStorageKind = .external) async throws -> ModelID {
        guard storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let sourceID = try await registerExternal(at: selected, catalogID: catalogID)
        return storage == .managed ? try await copyExistingToLibrary(sourceID) : sourceID
    }

    func registerExternal(at selected: URL, catalogID: String, additionOwner: UUID? = nil,
                                  selection: ModelLocalFileSelection? = nil) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        try requireOffered(catalogID)
        let entry = try catalogEntry(catalogID)
        let scope = try ModelScopedLocation(selected, readOnly: true)
        let directory = try ModelDirectory(scope.url)
        try requireExternalLocation(directory)
        try selection?.validateOriginal(in: directory)
        try checkAttachmentSelection(directory)
        guard !disk.records.contains(where: { $0.record.storage == .managed &&
            $0.verifiedRoot?.sameNode(directory.identity) == true }) else {
            throw ModelLibraryError.busy("所选目录已属于 D 管理的安装，请使用现有记录。", presentationCode: "model.failure.managedSelectionExists")
        }
        if let existing = disk.records.first(where: { $0.record.catalogID == catalogID &&
            $0.record.storage == .external && $0.verifiedRoot?.sameNode(directory.identity) == true }) {
            _ = try resolved(existing)
            if existing.record.state == .installed { try registerResource(.init(rawValue: existing.record.id.rawValue)) }
            return existing.record.id
        }
        let id = ModelID()
        disk.records.append(StoredRecord(record: .init(id: id, catalogID: catalogID, revision: entry.revision,
            storage: .external, state: .registered, availability: .available, downloadedBytes: 0,
            totalBytes: entry.totalBytes, error: nil, directory: scope.url, activeLeaseCount: 0,
            registrationState: .pending), bookmark: scope.bookmark,
            recipeIdentity: try Self.recipeIdentity(entry)))
        externalScopes[id] = scope
        do { try persist() } catch { disk.records.removeAll { $0.record.id == id }; externalScopes[id] = nil; throw error }
        launchVerification(id, scope: scope, selection: selection)
        let worker = workers[id]
        await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
        try Task.checkCancellation()
        let completed = try stored(id)
        if cancelledOperations.contains(id) { throw ModelLibraryError.operationPaused }
        guard completed.record.state == .installed || completed.record.state == .preparationRequired else {
            throw ModelLibraryError.integrity(completed.record.error ?? "模型校验未完成。")
        }
        let verifiedRecord = try stored(id)
        mutate(id) { $0.record.registrationState = entry.preparation == .none ? .registered : .unregistered }
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = verifiedRecord }; throw error
        }
        return id
    }

    /// Creates a separate installation ID. The source registration and its bookmark
    /// remain available; the copy contains only fixed catalog files.
    public func copyExistingToLibrary(_ sourceID: ModelID) async throws -> ModelID {
        try await copyExistingToLibrary(sourceID, checkpoint: { _ in })
    }

    func managedCopy(of source: StoredRecord) -> StoredRecord? {
        disk.records.first {
            $0.record.catalogID == source.record.catalogID && $0.record.storage == .managed &&
                $0.control?.role == source.control?.role && $0.control?.parentResourceID?.modelID == source.record.id &&
                $0.control?.fileState != .deleted
        }
    }

    func copyExistingToLibrary(_ sourceID: ModelID,
                               checkpoint: @escaping @Sendable (UInt64) throws -> Void,
                               afterIndexRename: @escaping @Sendable () throws -> Void = {},
                               additionOwner: UUID? = nil) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner); try Task.checkCancellation()
        try recoverLocalPublication()
        try requireAttachmentRecovery(for: sourceID)
        let original = try stored(sourceID)
        try requireOffered(original.record.catalogID)
        guard original.record.storage == .external,
              [.installed, .preparationRequired].contains(original.record.state) else {
            throw ModelLibraryError.unavailable("请先校验保留原位置的模型，再复制到模型库。", presentationCode: "model.failure.externalVerificationRequired")
        }
        if let existing = managedCopy(of: original) {
            let id = existing.record.id
            try requireAttachmentRecovery(for: id)
            let reusable = try stored(id)
            guard [.installed, .preparationRequired].contains(reusable.record.state) else {
                throw ModelLibraryError.busy("已有同版本受管理安装尚未完成，请先处理该记录。", presentationCode: "model.failure.managedVersionIncomplete")
            }
            _ = try resolved(reusable)
            return id
        }
        // Copy only today's data inventory from a verified legacy original.
        let entry = try catalogEntry(original.record.catalogID)
        if ModelAttachment.requiresInspection(entry) { try requireAttachmentLibraryRecoveryCleared() }
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        try validateManagedRoot(root)
        let source = try resolved(original)
        let attachment = try ModelAttachment.ifDeclared(entry)
        let copyFiles: [ModelFile]
        if let attachment, attachment.matches(original.control?.preparationRecipe) {
            copyFiles = try attachment.requiredFiles(in: source)
        } else {
            copyFiles = try original.control?.role == .execution ? Self.preparedFiles(in: source, entry: entry) : entry.files
        }
        let verifiedSource = try stored(sourceID)
        let expectedFiles = try Self.verifiedCopyInventory(verifiedSource, entry: entry)
        let expected = ModelRequiredTree(files: expectedFiles, directories: verifiedSource.verifiedDirectories ?? [:])
        return try await publishIndependentCopy(original: original, source: source, root: root,
            entry: entry, copyFiles: copyFiles, expected: expected, checkpoint: checkpoint, afterIndexRename: afterIndexRename)
    }

    // A foreign source has a temporary lease only. No selectable external row,
    // parent link, bookmark, queue or credential is imported from its owner.
    func publishIndependentCopy(original: StoredRecord?, source: ModelDirectory, root: ModelDirectory,
        entry: ModelCatalogEntry, copyFiles: [ModelFile], expected: ModelRequiredTree,
        checkpoint: @escaping @Sendable (UInt64) throws -> Void,
        afterIndexRename: @escaping @Sendable () throws -> Void,
        foreignLibrary: ForeignInstallations? = nil) async throws -> ModelID {
        let sourceID = original?.record.id ?? ModelID()
        let totalBytes = copyFiles.reduce(UInt64(0)) { $0 + $1.size }
        try requireLocalSpace(totalBytes)
        guard try source.requiredTree(paths: Set(copyFiles.map(\.path))) == expected else {
            throw ModelLibraryError.integrity("原始模型必要文件已改变，请重新校验。", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let id = ModelID()
        copyKnownFiles = [:]
        let staging = try root.child("Staging")
        guard !(try Self.exists(id.description, in: staging)) else { throw ModelLibraryError.busy("暂存标识冲突，请重试。", presentationCode: "model.failure.stagingIdentityConflict") }
        let stage = try staging.child(id.description, create: true)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + entry.revision).utf8)
        let content: ModelDirectory
        do {
            try stage.atomicWrite(marker, to: "owner", replace: false)
            content = try stage.child("Content", create: true)
        } catch {
            let setupError = error
            do {
                if try Self.exists("owner", in: stage) {
                    let unfinished = try Self.exists("Content", in: stage) ? stage.child("Content") : nil
                    try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: unfinished)
                } else {
                    guard try stage.entries(expectedPaths: []).isEmpty,
                          unlinkat(staging.descriptor, id.description, AT_REMOVEDIR) == 0 else {
                        throw ModelLibraryError.unsafePath("复制暂存目录含未知文件，已保留。", presentationCode: "model.failure.copyUnknownStagingRetained")
                    }
                }
            } catch {
                throw ModelLibraryError.storage("复制未开始，暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copySetupCleanupIncomplete", arguments: DIssue.causeArguments(for: error))
            }
            throw setupError
        }
        let lease = ModelUsageLease(id: UUID(), modelID: sourceID,
                                    reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease; disk.revision &+= 1
        currentCopy = .init(sourceID: sourceID, copiedBytes: 0, totalBytes: totalBytes)
        defer {
            additionBytes -= min(additionBytes, currentCopy?.copiedBytes ?? 0)
            release(lease); copyJob = nil; currentCopy = nil; copyKnownFiles = [:]
            scheduleDownloads()
            disk.revision &+= 1
        }
        let job = Task.detached { [self] in
            try await content.copyRequired(copyFiles, from: source, expected: expected) { path, bytes, identity in
                await self.noteCopy(path: path, bytes: bytes, identity: identity, sourceID: sourceID, total: totalBytes)
                try checkpoint(bytes)
            }
            try Task.checkCancellation()
            return try content.verifyInstallation(entry, files: copyFiles)
        }
        copyJob = job
        var publishedFiles: [String: ModelFileIdentity]?
        var indexPublished = false
        do {
            let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            guard try source.requiredTree(paths: Set(copyFiles.map(\.path))) == expected,
                  try content.entries(expectedPaths: Set(copyFiles.map(\.path))) == verified else {
                throw ModelLibraryError.integrity("发布前原始文件或复制内容已改变。", presentationCode: "model.failure.copyChangedBeforePublication")
            }
            let installations = try root.child("Installations")
            try validateManagedRoot(root); try content.validateLocation()
            try foreignLibrary?.validateAuthority()
            var copiedControl = original?.control ?? .init(fileState: .verified, origin: .local)
            copiedControl.origin = .local; copiedControl.downloadOwner = nil
            copiedControl.executionCopyID = nil // A new independent installation never inherits an alias.
            copiedControl.parentResourceID = original.map { .init(rawValue: $0.record.id.rawValue) }
            let publishedRecord = StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                storage: .managed, state: original?.record.state ?? .installed,
                availability: .available, downloadedBytes: totalBytes, totalBytes: totalBytes,
                error: nil, directory: installations.url.appendingPathComponent(id.description), activeLeaseCount: 0, registrationState: original?.record.registrationState ?? .registered),
                recipeIdentity: try Self.recipeIdentity(entry), verifiedFiles: verified,
                verifiedRoot: content.identity, publicationRoot: content.identity,
                control: copiedControl)
            try stageLocalPublication(publishedRecord, stagePath: "Staging/" + id.description + "/Content")
            guard DFileIO.publish(stage.descriptor, "Content", installations.descriptor, id.description) else {
                throw ModelDirectory.failure("原子发布复制模型", presentationCode: "model.fileFailure.publishCopiedModel")
            }
            publishedFiles = verified
            guard fsync(installations.descriptor) == 0, fsync(stage.descriptor) == 0 else {
                throw ModelDirectory.failure("同步复制模型发布目录", presentationCode: "model.fileFailure.syncPublishedCopyDirectory")
            }
            try Task.checkCancellation()
            let installed = try installations.child(id.description)
            guard installed.identity.sameNode(content.identity),
                  try installed.entries(expectedPaths: Set(copyFiles.map(\.path))) == verified else {
                throw ModelLibraryError.integrity("发布后复制文件已改变，已保留原件。", presentationCode: "model.failure.copyChangedAfterPublication")
            }
            indexPublished = true // Published bytes are never deleted because index saving failed.
            do { try commitLocalPublication(publishedRecord, afterRename: afterIndexRename) }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced(let reason) = error {
                    indexPublished = true
                    throw ModelLibraryError.storage("复制模型及索引已发布，但索引目录同步未确认；已保留完整复制目录：\(installed.url.path)。\(reason.localizedDescription)", presentationCode: "model.failure.copyIndexSyncUnconfirmed", arguments: DIssue.causeArguments(for: reason).merging(["path": installed.url.path]) { _, value in value })
                }
                throw error
            }
            try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
            return id
        } catch {
            if indexPublished || (try? Self.exists("local-publication.json", in: stateDirectory)) == true {
                // The replacement index is already visible. Removing the copy would
                // leave a durable record pointing at missing content after reopen.
                try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
                throw error
            }
            if let publishedFiles {
                let installations = try root.child("Installations")
                let installed = try installations.child(id.description)
                guard installed.identity.sameNode(content.identity),
                      try installed.entries(expectedPaths: Set(copyFiles.map(\.path))) == publishedFiles else {
                    throw ModelLibraryError.unsafePath("复制目录发布后发生变化，未回退；原件与索引未覆盖。", presentationCode: "model.failure.publishedCopyRollbackRejected")
                }
                try installed.removeKnownFiles(publishedFiles)
                guard unlinkat(installations.descriptor, id.description, AT_REMOVEDIR) == 0,
                      fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("回退未登记的复制目录", presentationCode: "model.fileFailure.rollbackUnregisteredCopy") }
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil) }
                catch { throw ModelLibraryError.storage("复制未登记，发布内容已回退；暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copyRollbackCleanupIncomplete", arguments: DIssue.causeArguments(for: error)) }
            } else {
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: content) }
                catch { throw ModelLibraryError.storage("复制未登记，原件保留；暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copyCleanupIncomplete", arguments: DIssue.causeArguments(for: error)) }
            }
            throw error
        }
    }

    func noteCopy(path: String, bytes: UInt64, identity: ModelFileIdentity,
                          sourceID: ModelID, total: UInt64) {
        progressMutation = true
        defer { progressMutation = false }
        copyKnownFiles[path] = identity
        currentCopy = .init(sourceID: sourceID, copiedBytes: bytes, totalBytes: total)
        disk.revision &+= 1
    }

    func cleanupCopyStage(stage: ModelDirectory, staging: ModelDirectory, marker: Data,
                                  content: ModelDirectory?, knownDirectories: [String: ModelFileIdentity] = [:]) throws {
        guard try stage.read("owner") == marker else { throw ModelLibraryError.unsafePath("复制暂存所有权已改变，保留文件。", presentationCode: "model.failure.copyStagingOwnerChanged") }
        if let content {
            // A cancelled split copy may have created its second empty directory
            // before writing its first leaf. Only our exact still-empty directory
            // may be removed; unknown entries still make the normal guard fail.
            for (name, identity) in knownDirectories {
                let child = try content.child(name)
                guard child.identity.sameNode(identity) else { throw ModelLibraryError.unsafePath("Copy staging directory changed; files retained.", presentationCode: "model.failure.copyStagingDirectoryChanged") }
                if (try? child.entries(expectedPaths: []).isEmpty) == true {
                    guard unlinkat(content.descriptor, name, AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("Remove owned empty copy directory", presentationCode: "model.fileFailure.removeOwnedEmptyCopy") }
                }
            }
            let actual = try content.entries(expectedPaths: Set(copyKnownFiles.keys))
            guard actual == copyKnownFiles else { throw ModelLibraryError.unsafePath("复制暂存文件已改变，保留文件。", presentationCode: "model.failure.copyStagingFileChanged") }
            try content.removeKnownFiles(actual)
            guard unlinkat(stage.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("移除空复制暂存目录", presentationCode: "model.fileFailure.removeEmptyCopyStaging") }
        }
        let owner = try stage.fileIdentity("owner")
        try stage.removeKnownFiles(["owner": owner])
        guard unlinkat(staging.descriptor, stage.url.lastPathComponent, AT_REMOVEDIR) == 0,
              fsync(staging.descriptor) == 0 else { throw ModelDirectory.failure("移除空复制暂存任务", presentationCode: "model.fileFailure.removeEmptyCopyTask") }
    }

    public func rebind(_ id: ModelID, to selected: URL,
        preparedValidator: (@Sendable (URL) async throws -> ModelReference)? = nil) async throws {
        try requireAdmission(); try requireIdleWorker(); try requireAttachmentRecovery(for: id); try settlePreparedPublication(for: id)
        // Rebinding also owns the heavy-operation slot. Downloads enqueued while
        // its validator runs must be reconsidered after either outcome drains.
        defer { scheduleDownloads() }
        guard !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("模型仍用于运行或排队任务，不能重新定位。", presentationCode: "model.failure.modelRelocationBusy") }
        let previous = try stored(id)
        try Self.requireRelocatableArchive(previous)
        guard previous.record.storage == .external else {
            throw ModelLibraryError.busy("受管理模型请通过更换模型库位置来重新定位整个模型库。", presentationCode: "model.failure.managedRelocationRequired")
        }
        let candidate = try ModelScopedLocation(selected, readOnly: true)
        try requireOutsideLibraryStorage(ModelDirectory(candidate.url))
        try checkAttachmentSelection(ModelDirectory(candidate.url))
        let previousScope = externalScopes[id]
        cancelledOperations.remove(id)
        setState(id, .verifying)
        do { try persist() } catch { mutate(id) { $0 = previous }; throw error }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let entry = try await self.entry(for: id)
                let directory = try ModelDirectory(candidate.url)
                let verified: ModelRequiredTree
                if previous.control?.role == .execution {
                    guard let preparedValidator else { throw ModelLibraryError.unavailable("执行包验证引擎尚不可用。", presentationCode: "model.failure.preparedValidationEngineUnavailable") }
                    let reference = try await preparedValidator(directory.url)
                    guard reference.directory.standardizedFileURL == directory.url.standardizedFileURL,
                          reference.revision?.isEmpty == false,
                          previous.control?.executionRevision == nil || previous.control?.executionRevision == reference.revision else {
                        throw ModelLibraryError.integrity("执行包身份与原记录不符。", presentationCode: "model.failure.preparedRecordIdentityMismatch")
                    }
                    let job = Task.detached { try directory.verifyRequired(Self.preparedFiles(in: directory, entry: entry)) }
                    verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                } else {
                    let job = Task.detached { try Self.verifyExternal(directory, entry: entry) }
                    verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                }
                try Task.checkCancellation()
                await self.commitRebinding(id, scope: candidate, directory: directory, tree: verified, previous: previous, previousScope: previousScope)
            } catch { await self.rollbackRebinding(id, previous: previous, scope: previousScope, error: error) }
        }
        await workers[id]?.value
        if cancelledOperations.contains(id) { throw ModelLibraryError.operationPaused }
        guard try stored(id).record.error == nil else {
            throw ModelLibraryError.integrity(try stored(id).record.error ?? "重新定位未完成。")
        }
    }

    private func commitRebinding(_ id: ModelID, scope: ModelScopedLocation, directory: ModelDirectory,
                                 tree: ModelRequiredTree, previous: StoredRecord, previousScope: ModelScopedLocation?) {
        externalScopes[id] = scope
        mutate(id) {
            if let old = previous.record.directory, old.standardizedFileURL != directory.url.standardizedFileURL || previous.verifiedRoot?.sameNode(directory.identity) != true {
                $0.retiredLocations = (previous.retiredLocations ?? []) + [.init(url: old, root: previous.verifiedRoot)]
            }
            $0.bookmark = scope.bookmark
        }
        do {
            try verified(id, directory: directory, files: tree.files, directories: tree.directories)
            try persist()
            workers.removeValue(forKey: id)
        } catch {
            rollbackRebinding(id, previous: previous, scope: previousScope, error: error)
        }
    }
    private func rollbackRebinding(_ id: ModelID, previous: StoredRecord, scope: ModelScopedLocation?, error: any Error) {
        if error is CancellationError { cancelledOperations.insert(id) }
        externalScopes[id] = scope
        mutate(id) { $0 = previous; $0.record.error = "新位置校验未完成，已保留原位置：" + error.localizedDescription; $0.record.errorCode = "model.failure.relocationValidationIncomplete"; $0.record.errorArguments = DIssue.causeArguments(for: error) }
        do { try persist() }
        catch { mutate(id) { $0.record.error = "重新定位失败且状态暂未保存；原位置和文件仍保留。"; $0.record.errorCode = "model.failure.relocationStateNotSaved" } }
        workers.removeValue(forKey: id)
    }

    public func profile(for id: ModelID) throws -> ImageModelProfile {
        guard let profile = try entry(for: id).imageProfile else {
            throw ModelLibraryError.unavailable("所选模型没有已接线的旧图像推理配置。", presentationCode: "model.failure.legacyImageConfigurationMissing")
        }
        return profile
    }
    public func catalogEntry(for id: ModelID) throws -> ModelCatalogEntry { try entry(for: id) }
    public func resolve(_ id: ModelID) throws -> ModelReference {
        try resolveForUse(id).reference
    }
    // Resolve is a point-in-time check. Only acquire transfers the live
    // scope and shared lock to a usage lease, without an unlock/reopen gap.
    private func resolveForUse(_ id: ModelID) throws -> (reference: ModelReference, read: ForeignRead?) {
        try requireAdmission()
        try requireAttachmentRecovery(for: id, allowingFinalization: true)
        let value = try stored(id)
        try requireOffered(value.record.catalogID)
        if let copyID = value.control?.executionCopyID {
            let copy = try stored(copyID)
            guard copy.record.catalogID == value.record.catalogID, copy.record.revision == value.record.revision,
                  copy.control?.executionCopyID == nil, value.control?.automaticRegistrationRevoked != true else {
                throw ModelLibraryError.unavailable("The selected copy changed.", presentationCode: "model.failure.knownResourceRevisionMismatch")
            }
            return try resolveForUse(copyID)
        }
        guard value.record.registrationState == .registered, value.deletion == nil,
              value.control?.fileState != .deleted else {
            throw ModelLibraryError.unavailable("该资源未登记或文件已删除；请在模型与下载中处理。", presentationCode: "model.failure.resourceNotRegistered")
        }
        guard value.record.state == .installed else {
            if value.record.state == .preparationRequired {
                throw ModelLibraryError.unavailable("模型原始文件已校验，但仍需准备执行引擎；当前不能用于任务。", presentationCode: "model.failure.preparationStillRequired")
            }
            throw ModelLibraryError.unavailable("模型尚未完成安装和完整校验。", presentationCode: "model.failure.installationVerificationIncomplete")
        }
        do {
            let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
            let directory = try read?.source ?? resolved(value)
            if read != nil, value.record.availability != .available {
                mutate(id) { $0.record.availability = .available; $0.record.locationIssue = nil }
            }
            return (.init(directory: directory.url, revision: value.control?.executionRevision ?? value.record.revision,
                          installationID: id.rawValue), read)
        } catch {
            // Admission already found a problem. Publish only this resource's
            // current file state, without a view action or a whole-library scan.
            // Preserve the original diagnostic and never grant a lease on failure.
            checkAvailabilityNow(ids: [id])
            throw error
        }
    }
    public func canPrepareVideo(_ id: ModelID) throws -> Bool {
        guard try stored(id).record.state == .preparationRequired else { return false }
        let entry = try entry(for: id)
        switch try ModelPreparationPlan.package(for: entry) {
        case .assemble: return true
        case .convert: return conversions.converter(for: entry) != nil
        case .components, nil: return false
        }
    }
    /// A separate prepared copy is returned for the existing explicit-model
    /// registration path. Raw download records deliberately remain raw resources.
    public func prepareVideo(_ id: ModelID, in selectedParent: URL) async throws -> URL {
        try await prepareVideo(id, in: selectedParent, checkpoint: { _ in })
    }
    func prepareVideo(_ id: ModelID, in selectedParent: URL, checkpoint: @escaping @Sendable (Int) throws -> Void, managedOutput: ModelID? = nil,
                      completeAddition: (@Sendable (URL) async throws -> ModelReference)? = nil,
                      additionOwner: UUID? = nil) async throws -> URL {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        try requireAttachmentRecovery(for: id)
        guard try canPrepareVideo(id) else { throw ModelLibraryError.unavailable("此模型暂未提供原生准备操作。", presentationCode: "model.failure.nativePreparationUnavailable") }
        let original = try stored(id), entry = try entry(for: id)
        let source = try resolved(original)
        let scope = try ModelScopedLocation(selectedParent)
        let parent = try ModelDirectory(scope.url)
        let space = parent.identity.device == libraryRoot?.identity.device ? (entry.additionalPreparationBytes ?? 0) : 0
        try requireLocalSpace(space)
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease; disk.revision &+= 1
        let publicationID = managedOutput ?? (completeAddition == nil ? nil : ModelID())
        let name = managedOutput?.description ?? (entry.id + "-" + UUID().uuidString)
        let converter = conversions.converter(for: entry)
        let journal = stateDirectory
        let writeIntent: @Sendable (ModelDirectory, [String: ModelFileIdentity]) throws -> Void = { stage, files in
            guard let publicationID else { return }
            var control = ModelResourceControl(fileState: .verified, origin: .prepared)
            control.role = .execution; control.parentResourceID = .init(rawValue: id.rawValue)
            control.requiredPaths = files.keys.sorted(); control.preparationRecipe = original.recipeIdentity
            let tree = try stage.publicationTree(matching: files)
            let size = files.values.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let record = StoredRecord(record: .init(id: publicationID, catalogID: entry.id, revision: entry.revision,
                storage: managedOutput == nil ? .external : .managed, state: .installed, availability: .available, downloadedBytes: size, totalBytes: size,
                error: nil, directory: parent.url.appendingPathComponent(name), activeLeaseCount: 0, registrationState: .unregistered),
                recipeIdentity: original.recipeIdentity, verifiedFiles: files, verifiedDirectories: tree.directories,
                verifiedRoot: stage.identity, publicationRoot: stage.identity, control: control)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            if managedOutput != nil {
                try journal.atomicWrite(encoder.encode(LocalPublication(record: record, stagePath: "Installations/" + stage.url.lastPathComponent)), to: "local-publication.json", replace: true)
            } else {
                let intent = PreparedPublication(record: record, parentBookmark: scope.bookmark,
                    parentIdentity: parent.identity, stageLeaf: stage.url.lastPathComponent, finalLeaf: name)
                try journal.atomicWrite(encoder.encode(intent), to: "prepared-publication.json", replace: false)
            }
        }
        additionBytes = 0
        conversionReservation.remaining = space
        let conversion = Task.detached {
            switch try ModelPreparationPlan.package(for: entry) {
            case .convert(let implementation):
                guard let converter else {
                    throw ModelLibraryError.unavailable("Missing converter.", presentationCode: "model.failure.preparationUnavailable")
                }
                return try await ModelConvertedPackage.prepare(source: source, entry: entry, parent: parent, name: name,
                    externalRawProjection: original.record.storage == .external && implementation.permitsExternalSubset(repository: entry.repository, revision: entry.revision), converter: { selected, source, destination in
                        self.conversionReservation.track(parent, leaf: destination.lastPathComponent, using: implementation)
                        defer { self.conversionReservation.stopTracking() }
                        try await converter(selected, source, destination)
                        self.conversionReservation.remaining = 0
                    }, beforePublish: writeIntent)
            case .assemble:
                return try ModelVideoPreparation.prepare(source: source, entry: entry, parent: parent, name: name, checkpoint: checkpoint,
                    written: { bytes in self.conversionReservation.didWrite(bytes) }, beforePublish: writeIntent)
            case .components, nil:
                throw ModelLibraryError.unavailable("No preparation route.", presentationCode: "model.failure.preparationUnavailable")
            }
        }
        let job = Task { [weak self] in
            try await withTaskCancellationHandler {
                let url = try await conversion.value
                guard let self else { throw CancellationError() }
                // The tracked operation includes inventory publication, so shutdown
                // drains this commit before releasing scopes and the source lease.
                let child: ModelID
                if let publicationID, managedOutput == nil {
                    try await self.recoverPreparedPublication()
                    child = publicationID
                } else { child = try await self.recordPreparedOutput(url, parentID: id, managedID: managedOutput) }
                await self.conversionPublished(id, owner: lease.id)
                if let completeAddition {
                    try await self.registerDuringPreparation(child, parentID: id, owner: lease.id, validate: completeAddition)
                }
                return url
            } onCancel: { conversion.cancel() }
        }
        preparationJobs[id] = (job, lease, scope)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishPreparation(id, lease: lease, result: result)
        return try result.get()
    }
    private func conversionPublished(_ id: ModelID, owner: UUID) {
        if preparationJobs[id]?.lease.id == owner { conversionReservation.remaining = 0 }
    }
    private func finishPreparation(_ id: ModelID, lease: ModelUsageLease, result: Result<URL, any Error>) {
        if case .failure(let error) = result,
           case .resourceCleanupUnconfirmed = error as? InferenceFailure {
            // Retain the task, source lease and destination scope. A returned
            // error is not proof that the child process stopped using files.
            mutate(id) { $0.record.retainFailure(error) }
            return
        }
        if preparationJobs[id]?.lease.id == lease.id { preparationJobs.removeValue(forKey: id); conversionReservation.remaining = 0 }
        release(lease)
        scheduleDownloads()
    }
    public func acquire(_ id: ModelID) throws -> ModelUsageLease {
        let effectiveID = try stored(id).control?.executionCopyID ?? id
        guard !cleanupReservations.contains(id), !cleanupReservations.contains(effectiveID) else {
            throw ModelLibraryError.busy("Model files are being cleaned.", presentationCode: "model.failure.modelCleanupBusy")
        }
        let (reference, read) = try resolveForUse(id)
        let lease = ModelUsageLease(id: UUID(), modelID: effectiveID, reference: reference)
        foreignReads[lease.id] = read
        leases[lease.id] = lease; disk.revision &+= 1
        return lease
    }
    /// Pins an unchanged, verified raw installation for an optional backup.
    /// Preparation-required resources are valid backup sources, not inference inputs.
    public func acquireForBackup(_ id: ModelID) throws -> ModelUsageLease {
        try requireAdmission()
        try requireAttachmentRecovery(for: id, allowingFinalization: true)
        let value = try stored(id)
        guard value.control?.role != .execution else {
            throw ModelLibraryError.unavailable("Prepared execution-package backup is not supported by this backup format. The original package can be backed up separately.", presentationCode: "model.failure.preparedBackupUnsupported")
        }
        guard value.deletion == nil, value.control?.fileState != .deleted, [.installed, .preparationRequired].contains(value.record.state) else {
            throw ModelLibraryError.unavailable("模型尚未完成安装和完整校验，不能备份。", presentationCode: "model.failure.backupVerificationIncomplete")
        }
        let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
        let directory = try read?.source ?? resolved(value)
        let lease = ModelUsageLease(id: UUID(), modelID: id,
                                    reference: .init(directory: directory.url, revision: value.record.revision))
        foreignReads[lease.id] = read
        leases[lease.id] = lease; disk.revision &+= 1
        return lease
    }
    public func release(_ lease: ModelUsageLease) {
        guard leases[lease.id]?.modelID == lease.modelID else { return }
        foreignReads.removeValue(forKey: lease.id)
        leases.removeValue(forKey: lease.id); disk.revision &+= 1
    }

    public func preparationIdentity(for lease: ModelUsageLease) throws -> String? {
        guard leases[lease.id]?.modelID == lease.modelID else {
            throw ModelLibraryError.unavailable("Model usage has ended.", presentationCode: "modelManagement.targetChanged")
        }
        return try stored(lease.modelID).control?.preparationRecipe
    }

    public func remove(_ id: ModelID) async throws {
        try requireAdmission(); try requireIdleWorker()
        try requireAttachmentRecovery(for: id); try recoverLocalPublication(); try settlePreparedPublication(for: id)
        guard try attachmentIntent(for: id) == nil else {
            throw ModelLibraryError.busy("Model preparation is awaiting recovery.", presentationCode: "model.failure.preparationRecoveryPending")
        }
        guard !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("该模型仍用于运行或排队任务，不能移除。", presentationCode: "model.failure.modelRemovalBusy") }
        let value = try stored(id)
        if value.record.storage == .external || value.record.storage == .foreignLibrary {
            let previousRecords = disk.records, previousScope = externalScopes[id]
            disk.records.removeAll { $0.record.id == id }; externalScopes.removeValue(forKey: id)
            disk.downloads?.removeAll { $0.resourceID.modelID == id }
            do { try persist() } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                disk.records = previousRecords; externalScopes[id] = previousScope; throw error
            }
            return
        }
        setState(id, .verifying)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performRemoval(id, original: value)
                await self.finishRemoval(id)
            } catch { await self.workerEnded(id, error: error) }
        }
        await workers[id]?.value
        if let failure = disk.records.first(where: { $0.record.id == id }) {
            throw ModelLibraryError.storage(failure.record.error ?? "模型未移除。")
        }
    }

    private func performRemoval(_ id: ModelID, original: StoredRecord) async throws {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
        try validateManagedRoot(root)
        if try Self.exists("Installations/" + id.description, in: root) {
            guard original.verifiedRoot != nil else {
                throw ModelLibraryError.unsafePath("已发布目录尚无完整校验记录，请先恢复校验；未删除或遗忘该目录。", presentationCode: "model.failure.publishedValidationMissing")
            }
            let directory = try resolved(original)
            let entry = try entry(for: id)
            let files = try original.control?.role == .execution ? Self.preparedFiles(in: directory, entry: entry) : entry.files
            let job = Task.detached { try directory.verify(files) }
            let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            try validateManagedRoot(root)
            try directory.removeKnownFiles(verified)
            let installations = try root.child("Installations")
            guard unlinkat(installations.descriptor, id.description, AT_REMOVEDIR) == 0,
                  fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("移除空模型安装目录", presentationCode: "model.fileFailure.removeEmptyInstallation") }
        } else {
            let content = try stagingContent(id, create: true)
            let actual = try content.entries(expectedPaths: Set(try entry(for: id).files.map(\.path)))
            guard actual.allSatisfy({ path, identity in original.files[path]?.identity.sameNode(identity) == true }) else {
                throw ModelLibraryError.unsafePath("暂存目录包含未知或已替换的内容，未删除。", presentationCode: "model.failure.stagingContentChanged")
            }
            try Task.checkCancellation()
            try validateManagedRoot(root)
            try content.removeKnownFiles(actual)
        }
        // The marker and empty staging directory are owned independently of the published model.
        if try Self.exists("Staging/" + id.description, in: root) {
            let stage = try root.child("Staging/" + id.description)
            if try Self.exists("Content", in: stage) {
                guard unlinkat(stage.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("清理空暂存目录", presentationCode: "model.fileFailure.cleanupEmptyStaging") }
            }
            let expected = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + original.record.revision).utf8)
            guard try stage.read("owner") == expected else { throw ModelLibraryError.unsafePath("暂存目录所有权已改变，已停止清理。", presentationCode: "model.failure.stagingCleanupOwnerChanged") }
            let marker = try stage.fileIdentity("owner")
            try stage.removeKnownFiles(["owner": marker])
            let staging = try root.child("Staging")
            guard unlinkat(staging.descriptor, id.description, AT_REMOVEDIR) == 0,
                  fsync(staging.descriptor) == 0 else { throw ModelDirectory.failure("清理暂存任务", presentationCode: "model.fileFailure.cleanupStagingTask") }
        }
    }
    private func finishRemoval(_ id: ModelID) {
        let previous = disk.records
        disk.records.removeAll { $0.record.id == id }
        disk.downloads?.removeAll { $0.resourceID.modelID == id }
        do { try persist(); workers.removeValue(forKey: id) }
        catch { disk.records = previous; workerEnded(id, error: error) }
    }

    public func shutdown() async throws {
        guard indexFailure == nil else { return }
        accepting = false
        retryWake?.cancel(); retryWake = nil
        disk.queueState = .waitingForResume
        do {
            // The enclosing scan owns the security scope and shared lock across
            // individual hash jobs. Cancel every scan before draining any one.
            let inspections = localInspections
            for job in inspections.values { job.cancel() }
            for (id, job) in inspections {
                _ = await job.result
                localInspections[id] = nil
            }
            if let addition = localAddition {
                addition.job.cancel()
                _ = await addition.job.result
                finishLocalAddition(addition.id)
            }
            if let preparingAttachment = attachmentJob {
                preparingAttachment.cancel()
                _ = await preparingAttachment.result
            }
            let preparing = preparationJobs
            for task in preparing.values { task.job.cancel() }
            for (id, task) in preparing {
                let result = await task.job.result
                finishPreparation(id, lease: task.lease, result: result)
            }
            let pending = Array(workers.values)
            for worker in pending { worker.cancel() }
            for worker in pending { await worker.value }
            if let copyJob {
                copyJob.cancel()
                _ = await copyJob.result
                while self.copyJob != nil { await Task.yield() }
            }
            guard leases.isEmpty else { throw ModelLibraryError.busy("推理任务仍持有模型，请先取消并等待资源释放。", presentationCode: "model.failure.modelLeaseActive") }
            try persist()
            externalScopes = [:]; libraryRoot = nil; libraryLock = nil; rootScope = nil
        } catch {
            accepting = true
            throw error
        }
    }
}
