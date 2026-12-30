import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

// Resource commands and the single persistent download scheduler share the existing
// library lock, file ledger and atomic index. Views never own these tasks.
extension ModelLibrary {
    func downloadForResource(_ id: ModelID) -> ModelDownloadTask? {
        guard let owner = disk.records.first(where: { $0.record.id == id })?.control?.downloadOwner else { return nil }
        return (disk.downloads ?? []).first { $0.resourceID.modelID == id && owner.matches($0) }
    }
    func isCurrentDownload(_ task: ModelDownloadTask) -> Bool {
        guard let value = try? stored(task.resourceID.modelID), value.deletion == nil,
              value.recipeIdentity == task.recipeIdentity, let control = value.control else { return false }
        return ModelResource(record: value.record, control: control).ownsDownload(task)
    }
    /// A menu can outlive both the transfer and the preparation that follows it.
    public struct DownloadCommand: Sendable {
        fileprivate let owner: ModelDownloadOwnership
        fileprivate let attemptID: UUID
        fileprivate let state: ModelDownloadState
        fileprivate let preparing: Bool
        fileprivate let postFailed: Bool

        public init(_ task: ModelDownloadTask) {
            owner = .init(task)
            attemptID = task.attemptID
            state = task.state
            preparing = task.preparationRunning == true
            postFailed = task.postActionError != nil
        }
    }

    func validateDownloadCommand(_ id: UUID, _ expected: DownloadCommand?, historyOnly: Bool = false) throws {
        if let indexFailure { throw indexFailure }
        guard let expected else { return } // Legacy callers address the current row.
        let task = disk.downloads![try taskIndex(id)]
        guard expected.owner.matches(task), task.attemptID == expected.attemptID, task.state == expected.state,
              expected.preparing == (task.preparationRunning == true),
              expected.postFailed == (task.postActionError != nil) else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
        // A terminal row may outlive ownership of the files. Only its
        // own exact history can be removed without current file ownership.
        if historyOnly && task.state == .cancelled && !expected.preparing { return }
        guard try stored(task.resourceID.modelID).control?.downloadOwner == expected.owner else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
    }

    private func taskIndex(_ id: UUID) throws -> Int {
        guard let index = disk.downloads?.firstIndex(where: { $0.id == id }) else {
            throw ModelLibraryError.unavailable("下载任务已不存在。", presentationCode: "model.failure.downloadTaskMissing")
        }
        return index
    }
    func event(_ id: ModelID, _ action: String, result: String? = nil) {
        mutate(id) {
            if $0.control == nil { $0.control = .init(fileState: .unchecked, origin: .local) }
            $0.control?.events.append(.init(action: action, date: now(), result: result))
            if ($0.control?.events.count ?? 0) > 24 { $0.control?.events.removeFirst() }
        }
    }
    public func enqueueDownloads(_ catalogIDs: [String], postAction: ModelDownloadPostAction = .filesOnly, startIfIdle: Bool = true, prepareAfterDownload: Bool = false, confirmedQueueOnly: Bool? = nil, expectedRoot: UUID? = nil, credentialVersion: UUID? = nil) throws -> [ModelDownloadTask] {
        try checkCredentialVersion(credentialVersion)
        if let expectedRoot, connectionID != expectedRoot || libraryLock == nil {
            throw ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        try requireAdmission()
        for id in catalogIDs { try requireOffered(id) }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("请先选择模型库位置。", presentationCode: "model.failure.librarySelectionRequired") }
        try validateManagedRoot(root)
        func existingResource(catalogID: String, recipe: String) -> StoredRecord? {
            disk.records.first { $0.record.storage == .managed && $0.record.catalogID == catalogID &&
                $0.recipeIdentity == recipe && $0.control?.fileState != .deleted && $0.deletion == nil }
        }
        let recipes = try catalogIDs.map { id in
            let entry = try catalogEntry(id)
            return (entry, try Self.recipeIdentity(entry))
        }
        for (entry, recipe) in recipes {
            if let existing = existingResource(catalogID: entry.id, recipe: recipe) { try requireAttachmentRecovery(for: existing.record.id) }
        }
        let previous = disk
        let held = snapshot().holdsNewDownloads
        if let confirmedQueueOnly, confirmedQueueOnly != held {
            throw ModelLibraryError.busy("Download intent changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        var result: [ModelDownloadTask] = []
        var registerExisting: [ModelResourceID] = []
        do {
        for (entry, recipe) in recipes {
            let catalogID = entry.id
            guard entry.transferable else { throw ModelLibraryError.unavailable("This fixed recipe accepts local files only.", presentationCode: "model.failure.localRecipeOnly") }
            let existing = existingResource(catalogID: catalogID, recipe: recipe)
            let id: ModelID
            if let existing {
                guard !cleanupReservations.contains(existing.record.id) else { throw ModelLibraryError.busy("这份模型文件正在清理，请稍后重试。", presentationCode: "model.failure.modelCleanupBusy") }
                id = existing.record.id
            } else {
                id = ModelID()
                disk.records.append(StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                    storage: .managed, state: .queued, availability: .available, downloadedBytes: 0,
                    totalBytes: entry.totalBytes, error: nil, directory: nil, activeLeaseCount: 0,
                    registrationState: .unregistered), recipeIdentity: recipe,
                    control: .init(fileState: .partial, origin: .download)))
                if postAction == .register, conversions.converter(for: entry, residency: .low) != nil {
                    let identity = try conversions.identity(for: entry, residency: .low)
                    mutate(id) { $0.control?.weightPreparationConsent = identity }
                }
            }
            if let deadline = try stored(id).control?.retryNotBefore, deadline > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(deadline.formatted()) 后再试。", presentationCode: "model.failure.sourceRetryDeadline", arguments: ["date": String(describing: deadline.formatted())])
            }
            if let current = downloadForResource(id), !current.state.isTerminal {
                result.append(current); continue
            }
            if try stored(id).control?.fileState == .verified {
                if postAction == .register { registerExisting.append(.init(rawValue: id.rawValue)) }
                if let prior = downloadForResource(id) { result.append(prior) }
                continue // do not invent another successful download for existing files
            }
            var task = ModelDownloadTask(resourceID: .init(rawValue: id.rawValue), catalogID: catalogID, recipeIdentity: recipe, postAction: postAction, createdAt: now(), acquisitionSnapshot: try .init(entry: entry, recipeIdentity: recipe))
            if prepareAfterDownload, postAction == .register, entry.preparation != .none {
                guard entry.additionalPreparationBytes != nil else {
                    throw ModelLibraryError.unavailable("Preparation accounting is unavailable for this recipe.", presentationCode: "model.failure.preparationUnavailable")
                }
                task.preparationConsent = recipe
            }
            disk.downloads = (disk.downloads ?? []) + [task]; result.append(task)
            mutate(id) { $0.control?.downloadOwner = .init(task); if postAction == .register { $0.control?.automaticRegistrationRevoked = false } }
            event(id, "downloadRequested")
        }
        if startIfIdle, !held, disk.queueState == .waitingForResume { disk.queueState = .running }
        if disk.downloads?.count != previous.downloads?.count { try requireQueueSpace() }
        try persist(purpose: "enqueue")
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
        for id in registerExisting { try registerResource(id) }
        scheduleDownloads()
        return result
    }
    public func registerResource(_ resource: ModelResourceID) throws { try registerResource(resource, clearingTask: nil) }
    func registerResource(_ resource: ModelResourceID, clearingTask: UUID?) throws {
        try requireAdmission()
        let id = resource.modelID
        try requireAttachmentRecovery(for: id)
        let value = try stored(id)
        try requireOffered(value.record.catalogID)
        guard value.deletion == nil, value.control?.role != .execution, value.control?.fileState == .verified, value.record.state == .installed else {
            throw ModelLibraryError.unavailable("文件须完整校验并完成必要准备，才能登记。", presentationCode: "model.failure.registrationPrerequisites")
        }
        let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
        defer { withExtendedLifetime(read) {} }
        if read == nil { _ = try resolved(value) }
        let previous = try stored(id), previousTasks = disk.downloads
        mutate(id) { $0.record.registrationState = .registered; $0.control?.automaticRegistrationRevoked = false }
        event(id, "registered")
        if let clearingTask { disk.downloads![try taskIndex(clearingTask)].postActionError = nil }
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            // Roll back the event together with registration. A later unrelated
            // save must not persist a success event for this failed command.
            mutate(id) { $0 = previous }; disk.downloads = previousTasks; throw error
        }
    }
    /// Confirmation sheets hold a value snapshot. Validate its owner, file
    /// state, verification, location and generation in the actor at mutation
    /// time. An automatic retry can publish a new copy under the same ID.
    func requireReviewedResource(_ id: ModelResourceID, _ expected: ModelResource?) throws {
        guard let expected else { return }
        // Checking or registering an already registered copy can append a
        // receipt without replacing its installation. Do not block a user's
        // explicit revocation because that check just completed.
        func identity(_ resource: ModelResource) -> ModelResourceControl {
            var value = resource.control
            value.lastAccessCheck = nil
            value.lastVerified = nil
            value.events = []
            value.automaticRegistrationRevoked = value.automaticRegistrationRevoked == true
            return value
        }
        guard expected.id == id, let current = snapshot().resources.first(where: { $0.id == id }),
              current.record == expected.record, identity(current) == identity(expected) else {
            throw ModelLibraryError.busy("Resource changed.", presentationCode: "model.failure.downloadResourceChanged")
        }
    }

    public func unregister(_ id: ModelID, expected: ModelResource? = nil) throws {
        try requireAdmission(); try requireAttachmentRecovery(for: id); try settlePreparedPublication(for: id)
        try requireReviewedResource(.init(rawValue: id.rawValue), expected)
        let value = try stored(id)
        guard !leases.values.contains(where: { $0.modelID == id }), workers[id] == nil,
              preparationJobs[id] == nil, currentCopy?.sourceID != id else {
            throw ModelLibraryError.busy("该资源正在使用、排队或准备，不能解除登记。", presentationCode: "model.failure.unregistrationBusy")
        }
        mutate(id) { $0.record.registrationState = .unregistered; $0.control?.automaticRegistrationRevoked = true }
        event(id, "unregistered")
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = value }; throw error
        }
    }
    private func matchesRevision(_ reference: ModelReference, _ value: StoredRecord) throws -> Bool {
        let entry = try entry(for: value.record.id)
        if let digest = entry.directArtifactRevision, value.record.revision == entry.revision,
           value.control?.role != .execution, reference.revision == digest { return true }
        return reference.revision == (value.control?.executionRevision ?? value.record.revision)
    }

    // Include offline and revoked rows. Filtering by availability or by the
    // currently held lease lets a legacy reference follow a different disk.
    func knownResource(_ reference: ModelReference, physical: ModelFileIdentity?) throws -> StoredRecord? {
        let path = reference.directory.standardizedFileURL.path
        if let id = reference.installationID {
            guard let selected = disk.records.first(where: { $0.record.id.rawValue == id }),
                  selected.record.directory?.standardizedFileURL.path == path else {
                throw ModelLibraryError.unavailable("Installation changed.", presentationCode: "state.failure.modelInstallationChangedOrRemoved")
            }
            return selected
        }
        let matches = disk.records.filter {
            $0.record.directory?.standardizedFileURL.path == path ||
                (physical != nil && $0.verifiedRoot?.sameNode(physical!) == true)
        }
        if disk.records.contains(where: { value in
            (value.retiredLocations ?? []).contains { prior in
                // A library reconnect can normalize a directory URL (e.g. its
                // trailing slash) without changing the installation at all.
                // Ignore only this record's own identical location and root.
                let oldPath = prior.url.standardizedFileURL.path
                if value.record.storage == .managed, oldPath == path,
                   value.record.directory?.standardizedFileURL.path == path,
                   let current = value.verifiedRoot, prior.root?.sameNode(current) == true { return false }
                return oldPath == path || (physical.map { prior.root?.sameNode($0) == true } ?? false)
            }
        }) {
            throw ModelLibraryError.unavailable("This resource location was retired. Select the registered copy explicitly.", presentationCode: "model.failure.resourceLocationRetired")
        }
        guard matches.count > 1 else { return matches.first }
        let compatible = try matches.filter { try matchesRevision(reference, $0) }
        guard let match = compatible.first else {
            throw ModelLibraryError.unavailable("Version mismatch.", presentationCode: "model.failure.knownResourceRevisionMismatch")
        }
        guard compatible.count == 1 else {
            throw ModelLibraryError.unavailable("Select the installation again.", presentationCode: "modelManagement.multipleFiles")
        }
        return match
    }

    /// Old URL caches must obey revocation too. Locate the exact known copy first;
    /// a missing/stale revision is never an escape from that copy's registration.
    public func acquireKnownResource(_ reference: ModelReference, catalogID: String? = nil) throws -> ModelUsageLease? {
        try requireAdmission()
        guard reference.directory.isFileURL, reference.directory.path.hasPrefix("/") else {
            throw ModelLibraryError.unsafePath("A local model folder is required.", presentationCode: "model.failure.absoluteDirectoryRequired")
        }
        let url = reference.directory.standardizedFileURL
        // Do not probe a private installation before restoring its root
        // capability and obtaining the lock. Unknown private URLs must not
        // fall through to the adapter's ordinary unregistered-file path.
        let privatePath = url.pathComponents.contains { $0.lowercased() == ".d-model-library" }
        let physical = privatePath || reference.installationID != nil ? nil : (try? ModelDirectory(url).identity)
        guard let value = try knownResource(reference, physical: physical) else {
            let canonical = privatePath ? nil : (try? ModelDirectory.canonicalURL(url))
            guard !privatePath, canonical?.pathComponents.contains(where: { $0.lowercased() == ".d-model-library" }) != true else {
                throw ModelLibraryError.unsafePath("Select the source library.", presentationCode: "modelManagement.local.chooseLibraryRoot")
            }
            return nil
        }
        // Distinct declared configurations may use the same files at the
        // same revision. The chosen installation must still match the request.
        if let catalogID, catalogID != value.record.catalogID {
            throw ModelLibraryError.unavailable("Installation belongs to another configuration.",
                presentationCode: "state.failure.modelInstallationChangedOrRemoved")
        }
        guard try matchesRevision(reference, value) else {
            try requireAttachmentRecovery(for: value.record.id, allowingFinalization: true)
            throw ModelLibraryError.unavailable("已知模型资源的版本引用不符。", presentationCode: "model.failure.knownResourceRevisionMismatch")
        }
        do { return try acquire(value.record.id) }
        catch let issue as ModelLibraryError { throw issue }
        catch is CancellationError { throw CancellationError() }
        catch where value.record.storage == .foreignLibrary {
            throw ModelLibraryError.unavailable(error.localizedDescription, presentationCode: "state.failure.modelInstallationChangedOrRemoved")
        }
    }
    public func clearDownloadHistory(_ ids: Set<UUID>, expected: DownloadCommand? = nil) throws {
        try requireAdmission()
        for id in ids {
            try validateDownloadCommand(id, expected)
            guard (disk.downloads ?? []).first(where: { $0.id == id })?.state.isTerminal == true, activeDownload?.task != id,
                  downloadPreparationID != id,
                  !(disk.downloads ?? []).contains(where: { $0.id == id && cleanupReservations.contains($0.resourceID.modelID) }) else {
                throw ModelLibraryError.busy("只能清除已完成、失败或取消的下载记录。", presentationCode: "model.failure.historyClearStateInvalid")
            }
        }
        let previous = disk.downloads
        disk.downloads?.removeAll { ids.contains($0.id) }
        do { try persist() } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk.downloads = previous; throw error
        }
    }
    @discardableResult public func continuePartial(_ resource: ModelResourceID, postAction: ModelDownloadPostAction? = nil, resumeQueue: Bool = true) throws -> ModelDownloadTask {
        try requireAdmission()
        try requireAttachmentRecovery(for: resource.modelID)
        let value = try stored(resource.modelID)
        try requireOffered(value.record.catalogID)
        guard !cleanupReservations.contains(resource.modelID), value.record.storage == .managed, value.deletion == nil, value.control?.fileState != .deleted else {
            throw ModelLibraryError.unavailable("该资源没有可继续的受管理下载。", presentationCode: "model.failure.managedDownloadNotResumable")
        }
        if let deadline = value.control?.retryNotBefore, deadline > now() {
            throw ModelLibraryError.busy("来源要求等待至 \(deadline.formatted()) 后再试。", presentationCode: "model.failure.sourceRetryDeadline", arguments: ["date": String(describing: deadline.formatted())])
        }
        if let current = downloadForResource(resource.modelID), current.state.isActive { return current }
        // The cancelling worker still needs its original generation to drain.
        guard activeDownload?.resource != resource.modelID else {
            throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress")
        }
        let previous = disk
        do {
        let index: Int
        if let current = downloadForResource(resource.modelID), !current.state.isTerminal {
            index = try taskIndex(current.id)
            if let earliest = current.earliestRetry, earliest > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(earliest.formatted()) 后再试。", presentationCode: "model.failure.sourceResumeDeadline", arguments: ["date": String(describing: earliest.formatted())])
            }
            // A held queue may not dispatch immediately. Invalidate commands
            // from before resume even if the task returns to the same phase.
            disk.downloads![index].generation = UUID()
            disk.downloads![index].state = .queued
            disk.downloads![index].automaticRetries = 0
            disk.downloads![index].earliestRetry = nil
        } else {
            var task = ModelDownloadTask(resourceID: resource, catalogID: value.record.catalogID,
                recipeIdentity: value.recipeIdentity!, postAction: postAction ?? downloadForResource(resource.modelID)?.postAction ?? .filesOnly, createdAt: now(),
                acquisitionSnapshot: downloadForResource(resource.modelID)?.acquisitionSnapshot)
            if let previous = downloadForResource(resource.modelID), previous.hasPreparationConsent,
               previous.recipeIdentity == task.recipeIdentity, task.postAction == .register {
                task.preparationConsent = previous.preparationConsent
            }
            if value.control?.fileState == .verified { task.state = .completed; task.completedAt = now() }
            if let earliest = downloadForResource(resource.modelID)?.earliestRetry, earliest > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(earliest.formatted()) 后再试。", presentationCode: "model.failure.sourceResumeDeadline", arguments: ["date": String(describing: earliest.formatted())])
            }
            disk.downloads = (disk.downloads ?? []) + [task]; index = disk.downloads!.count - 1
        }
        let owner = ModelDownloadOwnership(disk.downloads![index])
        mutate(resource.modelID) { $0.control?.downloadOwner = owner }
        if resumeQueue { disk.queueState = .running }
        if disk.downloads![index].state == .queued { setState(resource.modelID, .queued) }
        try requireQueueSpace()
        try persist(); if resumeQueue { queueError = nil }
        let task = disk.downloads![index]
        if task.state == .completed { finishPostAction(task.id) }
        scheduleDownloads(); return task
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
    }
    /// A row owns an exact attempt. It may enqueue only that request, never resume
    /// a globally paused queue or silently target a newer attempt on the same files.
    @discardableResult public func continueDownload(_ id: UUID, expectedGeneration: UUID, queueOnly: Bool? = nil, expected: DownloadCommand? = nil, credentialVersion: UUID? = nil) throws -> ModelDownloadTask {
        try checkCredentialVersion(credentialVersion)
        try validateDownloadCommand(id, expected)
        let task = disk.downloads![try taskIndex(id)]
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              [.paused, .failed, .cancelled].contains(task.state) else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
        let resource = try stored(task.resourceID.modelID)
        if let control = resource.control, isCurrentDownload(task),
           ModelResource(record: resource.record, control: control).needsCompletionReceipt(task) {
            // Only this installed attempt is acknowledged. Queue-wide admission
            // would also charge for (or resume) unrelated paused downloads.
            try requireAdmission()
            try requireIdleWorker()
            if let libraryRoot { try validateManagedRoot(libraryRoot) }
            _ = try resolved(resource)
            let previous = disk
            let index = try taskIndex(id)
            disk.downloads![index].state = .completed
            disk.downloads![index].completedAt = now()
            disk.downloads![index].error = nil
            do { try persist(purpose: "completion") }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                disk = previous
                throw error
            }
            finishPostAction(id)
            return disk.downloads![try taskIndex(id)]
        }
        guard resource.control?.fileState != .verified,
              ![.installed, .preparationRequired].contains(resource.record.state) else {
            throw ModelLibraryError.busy("模型文件已经完成；请到模型管理查看，不会重新开始旧下载记录。", presentationCode: "model.failure.completedDownloadNotRestarted")
        }
        // Capture the row label at render time. A later queue command must
        // never turn “enqueue only” into permission to transfer bytes.
        if let queueOnly, queueOnly != (disk.queueState != .running || queueError != nil) {
            throw ModelLibraryError.busy("Download intent changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        return try continuePartial(task.resourceID, postAction: task.postAction, resumeQueue: false)
    }
    public func restartDownload(_ id: UUID, expectedGeneration: UUID, expected: DownloadCommand? = nil,
                                credentialVersion: UUID? = nil) async throws {
        try checkCredentialVersion(credentialVersion)
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let task = disk.downloads![try taskIndex(id)]
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              task.state == .failed || task.state == .cancelled,
              !cleanupReservations.contains(task.resourceID.modelID) else {
            throw ModelLibraryError.busy("下载任务已改变；未停止或清理其他任务。", presentationCode: "model.failure.downloadCommandStale")
        }
        if expected != nil { try requireIdleWorker() }
        try await restart(task.resourceID.modelID, resumeQueue: false)
    }
    public func retryDownloadRegistration(_ id: UUID, expectedGeneration: UUID, expected: DownloadCommand? = nil,
                                          committed: (@Sendable (ModelDownloadTask) -> Void)? = nil) throws {
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let index = try taskIndex(id), task = disk.downloads![index]
        try requireOffered(task.catalogID)
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              task.state == .completed, task.postAction == .register,
              expected == nil || (task.postActionError != nil && task.preparationRunning != true),
              !cleanupReservations.contains(task.resourceID.modelID) else { throw ModelLibraryError.busy("下载记录已改变。", presentationCode: "model.failure.downloadRecordChanged") }
        if task.hasPreparationConsent {
            try requireIdleWorker()
            try requireAttachmentRecovery(for: task.resourceID.modelID)
            // Retain the transfer attempt and the registration intent, but give
            // the next preparation its own generation before accepting a stop.
            guard downloadPreparedValidator != nil else {
                throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
            }
            let previous = disk
            disk.downloads![index].generation = UUID()
            let owner = ModelDownloadOwnership(disk.downloads![index])
            mutate(task.resourceID.modelID) { $0.control?.downloadOwner = owner }
            disk.downloads![index].postActionError = nil
            do {
                if try preparedChild(of: stored(task.resourceID.modelID)) == nil { try requireQueueSpace() }
                try persist(purpose: "retryPreparation")
            }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    committed?(disk.downloads![index])
                    throw error
                }
                disk = previous; throw error
            }
            committed?(disk.downloads![index])
            do { try startDownloadPreparation(disk.downloads![index]) }
            catch { retainDownloadPreparationFailure(id, error: error); throw error }
        } else { try registerResource(task.resourceID, clearingTask: id) }
    }

    public func deleteDownload(_ id: UUID, expectedGeneration: UUID, cleanupPartial: Bool = false, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected, historyOnly: !cleanupPartial)
        try requireAdmission()
        let captured = disk.downloads![try taskIndex(id)]
        let resource = captured.resourceID
        guard captured.generation == expectedGeneration else { throw ModelLibraryError.busy("下载任务已改变，请重新查看。", presentationCode: "model.failure.downloadReviewRequired") }
        if cleanupPartial { try requireAttachmentRecovery(for: resource.modelID) }
        guard !cleanupReservations.contains(resource.modelID) else { throw ModelLibraryError.busy("这项任务正在处理文件。", presentationCode: "model.failure.downloadFilesBusy") }
        cleanupReservations.insert(resource.modelID)
        defer { cleanupReservations.remove(resource.modelID); scheduleDownloads() }
        func validatePartial() throws {
            let current = disk.downloads![try taskIndex(id)], value = try stored(resource.modelID)
            guard current.resourceID == resource, current.recipeIdentity == captured.recipeIdentity,
                  current.generation == captured.generation, current.attemptID == captured.attemptID,
                  downloadForResource(resource.modelID)?.id == captured.id, current.state != .completed, value.record.storage == .managed,
                  ([.partial, .invalid, .deleted].contains(value.control?.fileState) && value.deletion == nil ||
                   value.control?.fileState == .deleting && value.deletion?.path == "Staging/" + resource.modelID.description + "/Content"),
                  !leases.values.contains(where: { $0.modelID == resource.modelID }),
                  !(disk.downloads ?? []).contains(where: { $0.id != id && $0.resourceID == resource && !$0.state.isTerminal }),
                  let root = libraryRoot,
                  !(try Self.exists("Installations/" + resource.modelID.description, in: root)) else {
                throw ModelLibraryError.busy("文件已完成、正在使用或状态已改变。未删除文件或记录，请重新查看。", presentationCode: "model.failure.downloadDeletionRejected")
            }
        }
        if cleanupPartial { try validatePartial() }
        if !captured.state.isTerminal { try await stopDownload(id, state: .cancelled) }
        if cleanupPartial {
            try validatePartial()
            do { try await deleteOwnedCopy(resource) }
            catch { throw ModelLibraryError.storage("未完成文件清理尚未完成，下载记录已保留。\n" + error.localizedDescription, presentationCode: "model.failure.partialCleanupIncomplete") }
        }
        // clearDownloadHistory also rejects our reservation. Remove only our own
        // reservation after all writes and optional cleanup have ended.
        cleanupReservations.remove(resource.modelID)
        do { try clearDownloadHistory([id]) } catch {
            guard cleanupPartial else { throw error }
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                throw ModelLibraryError.storage("未完成文件已清理；记录删除后的同步未完成，请重新查看。\n" + error.localizedDescription, presentationCode: "model.failure.deletedHistorySyncIncomplete")
            }
            throw ModelLibraryError.storage("未完成文件已清理，下载记录尚未删除。请重试删除记录。\n" + error.localizedDescription, presentationCode: "model.failure.partialHistoryRemovalIncomplete")
        }
    }
    public func moveWaitingDownload(_ id: UUID, before next: UUID?, expected: DownloadCommand? = nil) throws {
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let index = try taskIndex(id), value = disk.downloads![index]
        guard value.state == .queued, value.attempts == 0 else { throw ModelLibraryError.busy("只有未开始的等待项可排序。", presentationCode: "model.failure.reorderWaitingOnly") }
        if let next {
            let other = disk.downloads![try taskIndex(next)]
            guard other.id != id, other.state == .queued, other.attempts == 0 else { throw ModelLibraryError.busy("目标不是未开始的等待项。", presentationCode: "model.failure.reorderTargetStarted") }
        }
        disk.downloads!.remove(at: index)
        let destination = next.flatMap { next in disk.downloads!.firstIndex { $0.id == next } } ?? disk.downloads!.endIndex
        disk.downloads!.insert(value, at: destination); try persist()
    }
    public func pauseDownload(_ id: UUID, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected)
        try await stopDownload(id, state: .paused)
    }
    public func cancelDownload(_ id: UUID, keepPartial: Bool = true, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected)
        if downloadPreparationID == id, let addition = localAddition {
            try requireAdmission()
            // The download is complete. Cancellation stops only preparation;
            // completed raw files and the original explicit intent are retained.
            addition.job.cancel()
            _ = await addition.job.result
            return
        }
        let resource = disk.downloads![try taskIndex(id)].resourceID
        func requireDisposablePartial() throws {
            let value = try stored(resource.modelID)
            guard value.record.storage == .managed, value.deletion == nil,
                  value.control?.fileState == .partial || value.control?.fileState == .invalid,
                  let root = libraryRoot, downloadForResource(resource.modelID)?.id == id,
                  !(try Self.exists("Installations/" + resource.modelID.description, in: root)) else {
                throw ModelLibraryError.busy("Published or changed files cannot be discarded.",
                                              presentationCode: "model.failure.downloadDeletionRejected")
            }
        }
        if !keepPartial {
            try requireAttachmentRecovery(for: resource.modelID)
            try requireDisposablePartial()
            guard cleanupReservations.insert(resource.modelID).inserted else {
                throw ModelLibraryError.busy("Busy.", presentationCode: "model.failure.downloadFilesBusy")
            }
        }
        defer { if !keepPartial { cleanupReservations.remove(resource.modelID); scheduleDownloads() } }
        try await stopDownload(id, state: .cancelled)
        if !keepPartial {
            let task = disk.downloads![try taskIndex(id)]
            guard task.state == .cancelled, downloadForResource(resource.modelID)?.id == id else {
                throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
            }
            try requireDisposablePartial()
            try await deleteOwnedCopy(task.resourceID)
        }
    }
    private func stopDownload(_ id: UUID, state: ModelDownloadState) async throws {
        try requireAdmission()
        let index = try taskIndex(id), task = disk.downloads![index]
        guard !task.state.isTerminal else { throw ModelLibraryError.busy("该任务已经结束。", presentationCode: "model.failure.taskAlreadyFinished") }
        disk.downloads![index].state = state
        let worker = workers[task.resourceID.modelID]
        worker?.cancel()
        retryWake?.cancel(); retryWake = nil
        var failure: (any Error)?
        do { try persist() } catch { failure = error }
        await worker?.value
        if let failure { throw failure }
        scheduleDownloads()
    }
    public func pauseQueue() async throws {
        try requireAdmission()
        disk.queueState = .paused; queuePausing = true
        retryWake?.cancel(); retryWake = nil
        let worker = activeDownload.flatMap { workers[$0.resource] }
        let preparation = downloadPreparationID == nil ? nil : localAddition?.job
        worker?.cancel(); preparation?.cancel()
        var failure: (any Error)?
        do { try persist() } catch { failure = error }
        await worker?.value
        _ = await preparation?.result
        queuePausing = false
        if let failure { throw failure }
    }
    public func resumeQueue(includePaused: Bool = false) throws {
        try requireAdmission()
        guard !queuePausing else { throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress") }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        try validateManagedRoot(root)
        let previous = disk
        do {
            if includePaused {
                let before = try reservedDownloadBytes()
                for index in (disk.downloads ?? []).indices where disk.downloads![index].state == .paused {
                    guard isCurrentDownload(disk.downloads![index]) else { continue }
                    guard activeDownload?.task != disk.downloads![index].id else {
                        throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress")
                    }
                    let id = disk.downloads![index].resourceID.modelID
                    guard installationRecoveryIssue(id) == nil else { continue }
                    let deadline = max(disk.downloads![index].earliestRetry ?? .distantPast, try stored(id).control?.retryNotBefore ?? .distantPast)
                    disk.downloads![index].generation = UUID()
                    let owner = ModelDownloadOwnership(disk.downloads![index])
                    mutate(id) { $0.control?.downloadOwner = owner }
                    disk.downloads![index].state = deadline > now() ? .waitingRetry : .queued
                    disk.downloads![index].earliestRetry = deadline > now() ? deadline : nil
                    setState(id, .queued)
                }
                // Roll back the entire reactivation rather than charging the
                // older jobs for space requested by a newly unpaused job.
                if try reservedDownloadBytes() > before { try requireQueueSpace() }
            }
            disk.queueState = .running
            try persist()
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
        queueError = nil; scheduleDownloads()
    }
    func scheduleDownloads() {
        retryWake?.cancel(); retryWake = nil
        guard accepting, localAddition == nil, queueError == nil, disk.queueState == .running, workers.isEmpty,
              preparationJobs.isEmpty, copyJob == nil, attachmentJob == nil, cleanupReservations.isEmpty else { return }
        while let task = disk.downloads?.first(where: {
            isCurrentDownload($0) && $0.state == .completed &&
                $0.hasPreparationConsent && $0.preparedResourceID == nil && $0.postActionError == nil
        }) {
            do { try startDownloadPreparation(task) }
            catch { retainDownloadPreparationFailure(task.id, error: error) }
            // A failed secondary phase must not redownload or block unrelated work.
            if localAddition != nil || queueError != nil { return }
        }
        let currentTime = now()
        if let index = disk.downloads?.firstIndex(where: {
            isCurrentDownload($0) && installationRecoveryIssue($0.resourceID.modelID) == nil &&
                ($0.state == .queued || ($0.state == .waitingRetry && ($0.earliestRetry ?? .distantFuture) <= currentTime))
        }) {
            let task = disk.downloads![index], id = task.resourceID.modelID
            let previous = disk
            do {
                guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用，队列等待重新定位。", presentationCode: "model.failure.queueDriveUnavailable") }
                try validateManagedRoot(root)
                let record = try stored(id)
                guard record.deletion == nil, record.control?.fileState != .deleted, record.recipeIdentity == task.recipeIdentity,
                      record.control?.downloadOwner?.matches(task) == true else {
                    throw ModelLibraryError.integrity("下载资源已改变。", presentationCode: "model.failure.downloadResourceChanged")
                }
                disk.downloads![index].state = .downloading
                disk.downloads![index].attemptID = UUID(); disk.downloads![index].generation = UUID()
                disk.downloads![index].attempts += 1
                disk.downloads![index].earliestRetry = nil
                let owner = ModelDownloadOwnership(disk.downloads![index])
                mutate(id) { $0.control?.downloadOwner = owner }
                try persist(purpose: "dispatch")
                let started = disk.downloads![index]
                activeDownload = (started.id, started.attemptID, started.generation, id)
                launchInstallation(id)
            } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    // No worker was started. Keep the published identity, but make
                    // explicit queue recovery able to persist and dispatch it again.
                    disk.downloads![index].state = .queued
                } else { disk = previous }
                queueError = "队列等待处理：" + error.localizedDescription; queueErrorCode = "model.failure.queueWaiting"; queueErrorArguments = DIssue.causeArguments(for: error); disk.revision &+= 1
            }
            return
        }
        if let next = disk.downloads?.filter({ isCurrentDownload($0) && $0.state == .waitingRetry && installationRecoveryIssue($0.resourceID.modelID) == nil }).compactMap(\.earliestRetry).min() {
            let sleepUntil = self.sleepUntil
            retryWake = Task { [weak self] in
                do { try await sleepUntil(next) }
                catch { return }
                await self?.scheduleDownloads()
            }
        }
    }
    func finishDownload(_ taskID: UUID, attempt: UUID, generation: UUID, error: (any Error)?) {
        guard let active = activeDownload, active.task == taskID, active.attempt == attempt, active.generation == generation,
              let index = disk.downloads?.firstIndex(where: { $0.id == taskID && $0.attemptID == attempt && $0.generation == generation && $0.resourceID.modelID == active.resource }) else { return }
        let id = active.resource
        if [.paused, .cancelled].contains(disk.downloads![index].state) {
            setState(id, .paused)
        } else if let error {
            if error is CancellationError {
                disk.downloads![index].state = queuePausing || !accepting ? .queued : .paused
                setState(id, .paused)
            } else {
                let message = error.localizedDescription
                disk.downloads![index].error = message
                let issue = DIssue.presentation(for: error)
                let system = error as NSError
                let outOfSpace = (system.domain == NSPOSIXErrorDomain && system.code == Int(ENOSPC)) ||
                    (system.domain == NSCocoaErrorDomain && system.code == CocoaError.fileWriteOutOfSpace.rawValue)
                disk.downloads![index].errorCode = outOfSpace ? "modelRecovery.space" : issue?.code ?? "modelManagement.operationFailed"
                disk.downloads![index].errorArguments = outOfSpace ? ["systemCode": String(system.code)] : issue?.arguments
                disk.downloads![index].spaceFailure = ModelSpaceFailure(error: error)
                if disk.downloads![index].firstError == nil {
                    disk.downloads![index].firstError = message
                    disk.downloads![index].firstErrorCode = disk.downloads![index].errorCode
                    disk.downloads![index].firstErrorArguments = disk.downloads![index].errorArguments
                    disk.downloads![index].firstSpaceFailure = ModelSpaceFailure(error: error)
                }
                disk.downloads![index].state = .failed
                if let deadline = (error as? ModelTransientDownloadError)?.retryAfter {
                    disk.downloads![index].earliestRetry = deadline
                    mutate(id) { value in
                        let previous = value.control?.retryNotBefore ?? .distantPast
                        value.control?.retryNotBefore = max(previous, deadline)
                    }
                }
                if let transient = error as? ModelTransientDownloadError, disk.downloads![index].automaticRetries < 3 {
                    let count = disk.downloads![index].automaticRetries
                    let deadline = max(now().addingTimeInterval([2.0, 5.0, 15.0][count]), transient.retryAfter ?? .distantPast)
                    disk.downloads![index].earliestRetry = deadline
                    if deadline.timeIntervalSince(now()) <= 3600 {
                        disk.downloads![index].automaticRetries += 1
                        disk.downloads![index].state = .waitingRetry
                    }
                }
                setState(id, .failed)
                mutate(id) { $0.record.retainFailure(error) }
            }
        } else {
            disk.downloads![index].state = .completed; disk.downloads![index].completedAt = now()
            disk.downloads![index].error = nil
            event(id, "downloadCompleted")
        }
        var saved = false
        do { try persist(purpose: "completion"); saved = true }
        catch {
            if disk.downloads![index].state == .completed {
                disk.downloads![index].state = .paused
                disk.downloads![index].completedAt = nil
                disk.downloads![index].error = "文件已保留；完成状态保存未获确认，请继续核验。"; disk.downloads![index].errorCode = "model.failure.completionSaveUnconfirmed"
            }
        }
        workers.removeValue(forKey: id); activeDownload = nil
        if saved, disk.downloads![index].state == .completed { finishPostAction(taskID) }
        scheduleDownloads()
    }
    private func finishPostAction(_ id: UUID) {
        guard let index = try? taskIndex(id), disk.downloads![index].state == .completed,
              disk.downloads![index].postAction == .register else { return }
        // A verified raw format awaiting preparation is a real library item,
        // not a failed registration and not an executable installation.
        let resource = disk.downloads![index].resourceID
        guard let owner = try? stored(resource.modelID), owner.control?.downloadOwner?.matches(disk.downloads![index]) == true,
              owner.control?.automaticRegistrationRevoked != true else { return }
        if let value = try? stored(resource.modelID), value.record.state == .preparationRequired {
            mutate(resource.modelID) { $0.record.registrationState = .pending }
            // Preserve a failed preparation until the user explicitly retries it.
            do { try persist() } catch { /* retained files; persistence admission stays closed */ }
            return
        }
        do { try registerResource(resource); disk.downloads![index].postActionError = nil }
        catch {
            disk.downloads![index].postActionError = error.localizedDescription
            disk.downloads![index].postActionErrorCode = DIssue.presentation(for: error)?.code ?? "modelManagement.operationFailed"
            disk.downloads![index].postActionErrorArguments = DIssue.presentation(for: error)?.arguments
            mutate(disk.downloads![index].resourceID.modelID) { $0.record.registrationState = .pending }
        }
        do { try persist() } catch { /* download remains completed; secondary persistence error gates queue */ }
    }
    /// App-owned engine validation. A view closing cannot cancel a download job.
    public func configureDownloadPreparation(validate: @escaping @Sendable (URL) async throws -> ModelReference) {
        guard indexFailure == nil else { return }
        downloadPreparedValidator = validate
        scheduleDownloads()
    }

    private func validateDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID) throws {
        try Task.checkCancellation()
        let task = disk.downloads![try taskIndex(captured.id)], source = try stored(captured.resourceID.modelID)
        guard localAddition?.id == owner, downloadPreparationID == captured.id,
              task.generation == captured.generation, task.attemptID == captured.attemptID,
              task.recipeIdentity == captured.recipeIdentity, task.hasPreparationConsent,
              task.state == .completed, source.control?.downloadOwner?.matches(task) == true,
              source.recipeIdentity == captured.recipeIdentity, source.deletion == nil,
              source.record.storage == .managed, source.control?.role != .execution,
              source.control?.fileState == .verified, source.control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.integrity("Download preparation ownership changed.", presentationCode: "model.failure.preparationOwnerChanged")
        }
        if disk.records.contains(where: { $0.control?.parentResourceID == captured.resourceID &&
            $0.control?.role == .execution && ($0.control?.automaticRegistrationRevoked == true ||
                $0.control?.fileState == .deleted || $0.deletion != nil) }) {
            throw ModelLibraryError.unavailable("Prepared model addition was revoked or changed.", presentationCode: "model.failure.preparedAdditionRevoked")
        }
    }

    private func startDownloadPreparation(_ captured: ModelDownloadTask) throws {
        try requireAdmission(); try requireIdleWorker()
        try requireAttachmentRecoveryCleared(for: captured.resourceID.modelID)
        guard captured.state == .completed, captured.hasPreparationConsent,
              let validate = downloadPreparedValidator else {
            throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        let index = try taskIndex(captured.id), previous = disk.downloads
        disk.downloads![index].preparationRunning = true
        do { try persist(purpose: "prepareDownload") }
        catch { disk.downloads = previous; throw error }
        let owner = UUID()
        downloadPreparationID = captured.id
        let job = Task<ModelID, any Error> {
            let result: Result<ModelID, any Error>
            do { result = .success(try await self.performDownloadPreparation(captured, owner: owner, validate: validate)) }
            catch { result = .failure(error) }
            self.finishDownloadPreparation(captured, owner: owner, result: result)
            return try result.get()
        }
        localAddition = (owner, job)
    }

    private func performDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        try validateDownloadPreparation(captured, owner: owner)
        let source = captured.resourceID.modelID
        // Also protects the raw parent while reusing a previously published child.
        let lease = try acquireForBackup(source)
        defer { release(lease) }
        if let child = try preparedAdditionResource(for: source),
           try stored(child.modelID).record.registrationState == .registered {
            // Registration was already committed; only the download receipt
            // was lost or failed. Verify the existing identity, then save it.
            _ = try resolve(child.modelID)
            try validateDownloadPreparation(captured, owner: owner)
            return child.modelID
        }
        let selection = try await inspectLocalFiles(at: lease.reference.directory,
            catalogID: captured.catalogID, validatePrepared: nil)
        try validateDownloadPreparation(captured, owner: owner)
        let checked: @Sendable (URL) async throws -> ModelReference = { url in
            try await self.validateDownloadPreparation(captured, owner: owner)
            let reference = try await validate(url)
            try await self.validateDownloadPreparation(captured, owner: owner)
            return reference
        }
        let child = try await performLocalAddition(selection, storage: .managed, validatePrepared: checked, owner: owner)
        try validateDownloadPreparation(captured, owner: owner)
        let value = try stored(child)
        guard value.control?.parentResourceID == captured.resourceID, value.control?.role == .execution,
              value.record.catalogID == captured.catalogID, value.recipeIdentity == captured.recipeIdentity,
              value.record.registrationState == .registered else {
            throw ModelLibraryError.integrity("Prepared model identity changed after addition.", presentationCode: "model.failure.preparedIdentityChangedAfterAddition")
        }
        return child
    }

    private func retainDownloadPreparationFailure(_ id: UUID, error: any Error) {
        guard let index = try? taskIndex(id) else { return }
        disk.downloads![index].preparationRunning = false
        disk.downloads![index].postActionError = error.localizedDescription
        let issue = DIssue.presentation(for: error)
        disk.downloads![index].postActionErrorCode = issue?.code ?? (error is CancellationError ? "model.failure.preparationRecoveryPending" : "modelManagement.operationFailed")
        disk.downloads![index].postActionErrorArguments = issue?.arguments
        do { try persist(purpose: "preparationReceipt") }
        catch { /* persistence admission remains closed; completed files are retained */ }
    }

    private func finishDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID, result: Result<ModelID, any Error>) {
        guard localAddition?.id == owner, downloadPreparationID == captured.id else { return }
        if let index = try? taskIndex(captured.id), disk.downloads![index].generation == captured.generation {
            switch result {
            case .success(let child):
                disk.downloads![index].preparationRunning = false
                disk.downloads![index].preparedResourceID = .init(rawValue: child.rawValue)
                disk.downloads![index].postActionError = nil
                do { try persist(purpose: "preparationReceipt") }
                catch { retainDownloadPreparationFailure(captured.id, error: error) }
            case .failure(let error): retainDownloadPreparationFailure(captured.id, error: error)
            }
        }
        downloadPreparationID = nil
        finishLocalAddition(owner)
    }

    public func deleteOwnedCopy(_ resource: ModelResourceID, expected: ModelResource? = nil) async throws {
        try requireAdmission(); try requireIdleWorker(allowingCleanup: resource.modelID)
        let id = resource.modelID
        try requireAttachmentRecovery(for: id); try recoverLocalPublication()
        try requireReviewedResource(resource, expected)
        let value = try stored(id)
        guard try attachmentIntent(for: id) == nil else {
            throw ModelLibraryError.busy("Model preparation is awaiting recovery.", presentationCode: "model.failure.preparationRecoveryPending")
        }
        guard value.record.storage == .managed, !leases.values.contains(where: { $0.modelID == id }),
              !(disk.downloads ?? []).contains(where: { $0.resourceID == resource && !$0.state.isTerminal && $0.state != .paused }),
              !disk.records.contains(where: { $0.control?.parentResourceID == resource && $0.control?.role != .execution && $0.control?.fileState != .deleted }) else {
            throw ModelLibraryError.busy("该副本不受 D 管理，或仍有任务、准备副本及使用引用。", presentationCode: "model.failure.copyDeletionNotOwned")
        }
        guard value.control?.fileState != .deleted else { return }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        try validateManagedRoot(root)
        let installation = "Installations/" + id.description
        let staging = "Staging/" + id.description + "/Content"
        func validateDeletion(_ receipt: DeletionIntent) throws {
            switch receipt.path {
            case installation:
                guard value.verifiedRoot?.sameNode(receipt.root) == true,
                      receipt.files.allSatisfy({ value.verifiedFiles[$0.key] == $0.value }) else {
                    throw ModelLibraryError.unsafePath("Installation changed.", presentationCode: "model.failure.deletionTargetChanged")
                }
            case staging:
                let recipe = try entry(for: id)
                let sizes = Dictionary(uniqueKeysWithValues: recipe.files.map { ($0.path, $0.size) })
                // A stopped transfer can leave up to one unacknowledged
                // range. A completed file must match the recorded version.
                guard receipt.files.allSatisfy({ path, actual in
                    guard let progress = value.files[path], let limit = sizes[path],
                          progress.identity.sameNode(actual), actual.size >= 0 else { return false }
                    if progress.completed == limit { return actual == progress.identity }
                    let length = UInt64(actual.size)
                    return length >= progress.completed && length <= limit &&
                        length - progress.completed <= Self.chunkBytes
                }) else {
                    throw ModelLibraryError.unsafePath("暂存中有未知文件；未删除。", presentationCode: "model.failure.unknownStagingNotDeleted")
                }
            default:
                throw ModelLibraryError.unsafePath("Deletion owner changed.", presentationCode: "model.failure.deletionTargetChanged")
            }
        }
        if value.deletion == nil {
            let published = try Self.exists(installation, in: root)
            let directory = published ? try resolved(value) : try stagingContent(id, create: true)
            let files = try directory.entries(expectedPaths: value.control?.role == .execution || ModelAttachment.ifDeclared(entry(for: id))?.matches(value.control?.preparationRecipe) == true ? Set(value.verifiedFiles.keys) : Set(try entry(for: id).files.map(\.path)))
            let receipt = DeletionIntent(path: published ? installation : staging, root: directory.identity, files: files)
            try validateDeletion(receipt)
            mutate(id) {
                $0.deletion = receipt
                $0.control?.fileState = .deleting; $0.record.availability = .unavailable
            }
            do { try persist(purpose: "deleteIntent") }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                mutate(id) { $0 = value }; throw error
            } // no unlink is permitted until the intent is durable
        }
        let intent = try stored(id).deletion!
        try validateDeletion(intent)
        try persist(purpose: "deleteIntent") // retries must also confirm durability before unlink
        // Actor does not yield through the destructive phase; no new lease/worker can enter.
        do {
            if try Self.exists(intent.path, in: root) {
                let directory = try root.child(intent.path)
                guard intent.root.sameNode(directory.identity) else { throw ModelLibraryError.unsafePath("删除目标身份已改变。", presentationCode: "model.failure.deletionTargetChanged") }
                try directory.removeRemainingKnownFiles(intent.files) {
                    try checkpoint("delete.unlink." + $0)
                    try validateManagedRoot(root)
                }
                try validateManagedRoot(root)
                let (parent, name) = try root.parent(intent.path); defer { Darwin.close(parent) }
                guard unlinkat(parent, name, AT_REMOVEDIR) == 0, fsync(parent) == 0 else { throw ModelDirectory.failure("删除空副本目录", presentationCode: "model.fileFailure.deleteEmptyCopy") }
            }
            mutate(id) { $0.control?.fileState = .deleted; $0.deletion = nil; $0.record.availability = .unavailable; $0.record.error = nil }
            event(id, "filesDeleted"); try persist(purpose: "deleteResult")
        } catch {
            mutate(id) { $0.record.error = "副本删除未完成：" + error.localizedDescription; $0.record.errorCode = "model.failure.copyDeletionIncomplete"; $0.record.errorArguments = DIssue.causeArguments(for: error) }
            try? persist(); throw error
        }
        scheduleDownloads()
    }
}
