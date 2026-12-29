import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

extension ModelLibrary {
    func launchInstallation(_ id: ModelID) {
        cancelledOperations.remove(id)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do { try await self.performInstallation(id); await self.workerEnded(id, error: nil) }
            catch { await self.workerEnded(id, error: error) }
        }
    }
    func launchVerification(_ id: ModelID, scope: ModelScopedLocation, selection: ModelLocalFileSelection? = nil) {
        cancelledOperations.remove(id)
        setState(id, .verifying)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let entry = try await self.entry(for: id)
                let directory = try ModelDirectory(scope.url)
                let job = Task.detached { try Self.verifyExternal(directory, entry: entry) }
                let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                try selection?.validateOriginal(in: directory)
                try await self.verified(id, directory: directory, files: verified.files, directories: verified.directories)
                await self.workerEnded(id, error: nil)
            } catch { await self.workerEnded(id, error: error) }
        }
    }
    static func verifyExternal(_ directory: ModelDirectory, entry: ModelCatalogEntry) throws -> ModelRequiredTree {
        if let attachment = try ModelAttachment.ifDeclared(entry), try Self.exists(attachment.directory, in: directory) {
            return try directory.verifyRequired(attachment.requiredFiles(in: directory))
        }
        return try directory.verifyRequiredInstallation(entry)
    }

    func verified(_ id: ModelID, directory: ModelDirectory, files: [String: ModelFileIdentity],
                          directories: [String: ModelFileIdentity]? = nil) throws {
        let needsPreparation = (try? entry(for: id).preparation) == .required
        let attachment = try ModelAttachment.ifDeclared(entry(for: id))
        mutate(id) {
            $0.needsTokenizerUpgrade = nil
            $0.control?.requiresTokenizerUpgrade = nil
            $0.verifiedRoot = directory.identity; $0.verifiedFiles = files; $0.verifiedDirectories = directories
            $0.record.directory = directory.url; $0.record.downloadedBytes = $0.record.totalBytes
            $0.record.state = needsPreparation && $0.control?.role != .execution ? .preparationRequired : .installed
            $0.record.error = nil; $0.record.availability = .available; $0.record.locationIssue = nil
            if $0.control == nil { $0.control = .init(fileState: .verified, origin: .local) }
            $0.control?.fileState = .verified; $0.control?.lastVerified = Date()
            if let attachment, attachment.paths.allSatisfy({ files[attachment.directory + "/" + $0] != nil }) {
                $0.control?.preparationRecipe = attachment.recipe
                $0.control?.requiredPaths = files.keys.sorted()
                $0.record = $0.record.replacingTotalBytes(files.values.reduce(0) { $0 + UInt64($1.size) })
                $0.record.downloadedBytes = $0.record.totalBytes
            }

        }
    }
    func workerEnded(_ id: ModelID, error: (any Error)?) {
        if let active = activeDownload, active.resource == id {
            finishDownload(active.task, attempt: active.attempt, generation: active.generation, error: error)
            return
        }
        if let error {
            if error is CancellationError { cancelledOperations.insert(id) }
            setState(id, error is CancellationError ? .paused : .failed)
            mutate(id) { if error is CancellationError { $0.record.error = nil } else { $0.record.retainFailure(error) } }
        }
        do { try persist() }
        catch { mutate(id) {
            // persist already exposes the independent save failure on queueError.
            // Keep the primary operation cause when updating its raw history.
            let primaryCode = $0.record.errorCode, primaryArguments = $0.record.errorArguments
            $0.record.error = [$0.record.error, "状态保存失败：" + error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
            $0.record.errorCode = primaryCode ?? "model.failure.stateSaveFailed"
            $0.record.errorArguments = primaryCode == nil ? DIssue.causeArguments(for: error) : primaryArguments
        } }
        workers.removeValue(forKey: id)
        scheduleDownloads()
    }

    private func performInstallation(_ id: ModelID) async throws {
        let entry = try entry(for: id)
        _ = try ModelAttachment.ifDeclared(entry)
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        let installations = try root.child("Installations", create: true)
        if try Self.exists(id.description, in: installations) {
            let candidate = try installations.child(id.description)
            guard let expected = try stored(id).publicationRoot, expected.sameNode(candidate.identity) else {
                throw ModelLibraryError.unsafePath("安装位置已有未知内容，未覆盖或删除。", presentationCode: "model.failure.installationUnknownContent")
            }
            try await resumeTokenizerMigration(id, entry: entry, candidate: candidate)
            setState(id, .verifying)
            let job = Task.detached { try candidate.verifyInstallation(entry, files: entry.files) }
            let files = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            try verified(id, directory: candidate, files: files)
            return
        }
        // Check the remaining queue before writing, but not when verifying
        // an already published installation to recover its missing receipt.
        try validateResumedInventory(entry, id: id)
        if activeDownload?.resource == id { try requireQueueSpace() }
        let content = try stagingContent(id, create: true)
        let existing = try content.entries(expectedPaths: Set(entry.files.map(\.path)))
        for (path, identity) in existing {
            guard try stored(id).files[path]?.identity.sameNode(identity) == true else {
                throw ModelLibraryError.unsafePath("暂存文件身份未知，未覆盖；请检查安装目录。", presentationCode: "model.failure.unknownStagingIdentity")
            }
        }
        let remaining = entry.totalBytes - min(entry.totalBytes, try stored(id).record.downloadedBytes)
        try requireSpace(remaining)
        for file in entry.files where try stored(id).files[file.path] == nil {
            try createDownloadLeaf(file.path, model: id, content: content)
        }
        setState(id, .downloading); try persist()
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(2, entry.files.count) {
                let file = entry.files[next]; next += 1
                group.addTask { try await self.download(file, model: id, content: content, entry: entry) }
            }
            while try await group.next() != nil {
                if next < entry.files.count {
                    let file = entry.files[next]; next += 1
                    group.addTask { try await self.download(file, model: id, content: content, entry: entry) }
                }
            }
        }
        setState(id, .verifying); try persist()
        let job = Task.detached { try content.verifyInstallation(entry, files: entry.files) }
        let verifiedFiles = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        setState(id, .publishing)
        mutate(id) { $0.publicationRoot = content.identity }
        try persist()
        let stage = try root.child("Staging/" + id.description)
        try validateManagedRoot(root); try content.validateLocation()
        guard DFileIO.publish(stage.descriptor, "Content", installations.descriptor, id.description),
              fsync(installations.descriptor) == 0, fsync(stage.descriptor) == 0 else {
            throw ModelDirectory.failure("原子发布模型（不会覆盖已有内容）", presentationCode: "model.fileFailure.publishModelWithoutOverwrite")
        }
        let installed = try installations.child(id.description)
        guard installed.identity.sameNode(content.identity), try installed.entries(expectedPaths: Set(entry.files.map(\.path))) == verifiedFiles else {
            throw ModelLibraryError.integrity("发布后模型身份发生变化，已保留文件。", presentationCode: "model.failure.publishedModelIdentityChanged")
        }
        try verified(id, directory: installed, files: verifiedFiles)
    }

    func createDownloadLeaf(_ path: String, model id: ModelID, content: ModelDirectory) throws {
        let descriptor = try content.openFile(path, writing: true, create: true)
        let identity = try ModelDirectory.identity(descriptor, regular: true)
        Darwin.close(descriptor)
        mutate(id) { $0.files[path] = .init(completed: 0, identity: identity) }
        do {
            try checkpoint("download.createdLeaf")
            try persist()
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            // This ledger was not published. Remove it even when unlink succeeded
            // but directory synchronization fails; never persist a ghost offset.
            mutate(id) { $0.files[path] = nil }
            do { try content.removeCreatedEmptyFile(path, expected: identity) }
            catch let cleanup { throw ModelLibraryError.storage(error.localizedDescription + "\n" + cleanup.localizedDescription) }
            throw error
        }
    }

    func transfer(_ range: ModelByteRange, to fd: Int32,
                          checkpoints: AsyncStream<ModelFileIdentity>.Continuation) async throws {
        defer { checkpoints.finish() }
        var request = range
        request.checkpoints = checkpoints
        try await transport.download(request, to: fd)
    }

    private func saveDownloadProgress(_ file: ModelFile, model id: ModelID, identity: ModelFileIdentity,
                                      validator: ModelRangeValidator) throws {
        let offset = UInt64(identity.size)
        progressMutation = true
        defer { progressMutation = false }
        mutate(id) {
            $0.files[file.path] = .init(completed: offset, identity: identity,
                                       entityTagDigest: offset < file.size ? validator.current : nil)
            $0.record.downloadedBytes = $0.files.values.reduce(0) { $0 + $1.completed }
        }
        try persist()
    }

    func download(_ file: ModelFile, model id: ModelID, content: ModelDirectory, entry: ModelCatalogEntry) async throws {
        var offset = try stored(id).files[file.path]!.completed
        if offset == file.size {
            let fd = try content.openFile(file.path, writing: false); defer { Darwin.close(fd) }
            guard try ModelDirectory.identity(fd, regular: true) == stored(id).files[file.path]?.identity else {
                throw ModelLibraryError.integrity("完整模型文件身份已改变，未重新写入：\(file.path)", presentationCode: "model.failure.completeFileChanged", arguments: ["path": String(describing: file.path)])
            }
            return
        }
        let fd = try content.openFile(file.path, writing: true)
        defer { Darwin.close(fd) }
        let actual = try ModelDirectory.identity(fd, regular: true)
        guard let expected = try stored(id).files[file.path], expected.identity.sameNode(actual),
              actual.size >= 0, UInt64(actual.size) >= offset, UInt64(actual.size) <= min(file.size, offset + Self.chunkBytes) else {
            throw ModelLibraryError.integrity("断点文件已被替换或大小异常：\(file.path)", presentationCode: "model.failure.partialFileChanged", arguments: ["path": String(describing: file.path)])
        }
        // A crash or a rejected transfer can leave an uncommitted tail. Only
        // resume from the synced ledger, never credit arbitrary file growth.
        guard (actual.size == offset || ftruncate(fd, off_t(offset)) == 0),
              lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else {
            throw ModelDirectory.failure("恢复下载断点", presentationCode: "model.fileFailure.recoverDownloadPartial")
        }
        let validator = ModelRangeValidator(expected: expected.entityTagDigest)
        while offset < file.size {
            try Task.checkCancellation(); try content.validateLocation()
            let remainingInChunk = Self.chunkBytes - offset % Self.chunkBytes
            let end = offset + min(remainingInChunk, file.size - offset) - 1
            let url = sourceURL(entry: entry, file: file, start: offset)
            var range = ModelByteRange(url: url, start: offset, end: end, total: file.size)
            range.validator = validator
            if sourceBaseURL == nil, file.source != .githubRaw, let credential = downloadCredential {
                range.credential = credential
                range.authorizedPath = url.path
            }
            let interruption: (any Error)?
            do {
                // The child is drained before closing the descriptor, even when
                // persisting a checkpoint fails or the parent is cancelled.
                let (progress, checkpoints) = AsyncStream<ModelFileIdentity>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let request = range
                async let result: Void = transfer(request, to: fd, checkpoints: checkpoints)
                for await saved in progress {
                    let live = try content.fileIdentity(file.path)
                    guard saved.sameNode(expected.identity), saved.sameNode(live),
                          saved.size > offset, saved.size <= end, live.size >= saved.size, live.size <= end + 1 else {
                        throw ModelByteRange.fileChanged
                    }
                    try saveDownloadProgress(file, model: id, identity: saved, validator: validator)
                    offset = UInt64(saved.size)
                }
                try await result
                interruption = nil
            } catch {
                let body = error as? InterruptedModelBody
                guard body != nil || error is ModelTransientDownloadError || error is CancellationError else { throw error }
                let cause: any Error = body?.failure ?? error
                // The delegate has drained. Its dup shares this descriptor's
                // position, unlike a separate writer appending to the path.
                guard lseek(fd, 0, SEEK_CUR) > offset else { throw cause }
                try range.synchronize(fd)
                interruption = cause
            }
            let current = try ModelDirectory.identity(fd, regular: true)
            guard current.sameNode(expected.identity), current.size == lseek(fd, 0, SEEK_CUR),
                  current.size > offset, current.size <= end + 1,
                  interruption != nil || current.size == end + 1,
                  try content.fileIdentity(file.path) == current else {
                throw ModelByteRange.fileChanged
            }
            offset = UInt64(current.size)
            try saveDownloadProgress(file, model: id, identity: current, validator: validator)
            if let interruption { throw interruption }
            try Task.checkCancellation()
        }
    }

    func stagingContent(_ id: ModelID, create: Bool) throws -> ModelDirectory {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        let stage = try root.child("Staging/" + id.description, create: create)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + (try stored(id).record.revision)).utf8)
        if try Self.exists("owner", in: stage) {
            guard try stage.read("owner") == marker else { throw ModelLibraryError.unsafePath("暂存目录所有权不符。", presentationCode: "model.failure.stagingOwnerMismatch") }
        } else {
            guard create else { throw ModelLibraryError.unsafePath("Missing stage owner.", presentationCode: "model.failure.stagingOwnerMismatch") }
            try stage.atomicWrite(marker, to: "owner", replace: false)
        }
        return try stage.child("Content", create: create)
    }

    func attachRoot(_ scope: ModelScopedLocation, create: Bool, allowRemountRecovery: Bool = false,
                            expectedIdentity: ModelFileIdentity? = nil) throws {
        let selected = try ModelDirectory(scope.url)
        if let expectedIdentity, !selected.identity.sameNode(expectedIdentity) { throw ModelLibraryError.libraryLocationRequired }
        try requireOutsideLibraryStorage(selected)
        let root = try selected.child(".d-model-library", create: create)
        let marker = Data(disk.libraryID.uuidString.utf8)
        if try Self.exists("owner.json", in: root) {
            guard try root.read("owner.json") == marker else { throw ModelLibraryError.unsafePath("所选位置属于另一个模型库，未接管或覆盖。", presentationCode: "model.failure.otherLibraryLocation") }
        } else {
            guard create, try root.entries(expectedPaths: []).isEmpty else { throw ModelLibraryError.unsafePath("模型库目录含未知内容。", presentationCode: "model.failure.unknownLibraryContent") }
            try root.atomicWrite(marker, to: "owner.json", replace: false)
        }
        let volume = try scope.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let originalVolume = disk.rootVolumeUUID ?? disk.rootBookmark.flatMap {
            NSURL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: $0)?[.volumeUUIDStringKey] as? String
        }
        let previousIdentity = disk.rootIdentity
        let remounted = allowRemountRecovery && previousIdentity.map {
            $0.device != root.identity.device && $0.inode == root.identity.inode &&
                originalVolume != nil && originalVolume == volume
        } == true
        if !remounted { try validateRootIdentity(root) }
        let lock: ModelFileHandle
        if let previous = libraryRoot, previous.identity.sameNode(root.identity), let currentLock = libraryLock {
            try validateManagedRoot(root)
            lock = currentLock
        } else { lock = try Self.lock(in: root, path: "library.lock").handle }
        _ = try root.child("Installations", create: true); _ = try root.child("Staging", create: true)
        libraryRoot = root; libraryLock = lock; rootScope = scope; connectionID = UUID()
        disk.rootBookmark = scope.bookmark; disk.rootURL = scope.url; disk.rootIdentity = root.identity
        disk.rootVolumeUUID = volume
        if remounted { disk.rootDeviceBeforeRemount = previousIdentity?.device }
        for index in disk.records.indices where disk.records[index].record.storage == .managed {
            let next = root.url.appendingPathComponent("Installations/" + disk.records[index].record.id.description)
            if let old = disk.records[index].record.directory, old.standardizedFileURL.path != next.standardizedFileURL.path {
                let prior = RetiredLocation(url: old, root: disk.records[index].verifiedRoot)
                disk.records[index].retiredLocations = (disk.records[index].retiredLocations ?? []) + [prior]
            }
            disk.records[index].record.directory = next
        }
    }

    /// Relocation preserves the actual directory, not merely a copied owner marker.
    /// Older v1 indexes are upgraded after checking their existing installation/file identities.
    // A directory descriptor survives atomic replacement of its owner marker
    // or lock. Revalidate both before accepting work and again at publication.
    func validateManagedRoot(_ root: ModelDirectory) throws {
        try root.validateLocation()
        guard let current = libraryRoot, current.identity.sameNode(root.identity),
              let lock = libraryLock, try root.read("owner.json", maximum: 64) == Data(disk.libraryID.uuidString.utf8)
        else { throw ModelLibraryError.unsafePath("Library identity changed.", presentationCode: "model.failure.otherLibraryLocation") }
        let named = try root.fileIdentity("library.lock")
        guard try named.sameNode(ModelDirectory.identity(lock.descriptor, regular: true))
        else { throw ModelLibraryError.busy("Library lock changed.", presentationCode: "model.failure.downloadSelectionChanged") }
    }

    private func validateRootIdentity(_ root: ModelDirectory) throws {
        let managed = disk.records.filter { $0.record.storage == .managed && $0.control?.fileState != .deleted && $0.deletion == nil }
        guard !managed.isEmpty else { return }
        let rejected = ModelLibraryError.unavailable("所选位置是模型库的副本或已替换的目录。当前仅支持原模型库在同一磁盘卷内移动；原位置和模型记录已保留。", presentationCode: "model.failure.libraryCopyRelocationRejected")
        if let expected = disk.rootIdentity ?? libraryRoot?.identity {
            guard expected.sameNode(root.identity) else { throw rejected }
            return
        }
        // Compatibility with an index written before rootIdentity existed. Copied bytes
        // cannot satisfy any persisted node identity, even on the same filesystem.
        for value in managed {
            if let expected = value.verifiedRoot {
                let directory = try root.child("Installations/" + value.record.id.description)
                guard expected.sameNode(directory.identity) else { throw rejected }
            } else if let expected = value.publicationRoot {
                let installed = "Installations/" + value.record.id.description
                let path = try Self.exists(installed, in: root) ? installed : "Staging/" + value.record.id.description + "/Content"
                guard try expected.sameNode(root.child(path).identity) else { throw rejected }
            } else if !value.files.isEmpty {
                let content = try root.child("Staging/" + value.record.id.description + "/Content")
                for (path, progress) in value.files {
                    guard try progress.identity.sameNode(content.fileIdentity(path)) else { throw rejected }
                }
            }
        }
    }

    func resolved(_ stored: StoredRecord) throws -> ModelDirectory {
        try requireAttachmentRecoveryCleared(for: stored.record.id)
        // A bare directory cannot carry the foreign library's shared lock.
        guard stored.record.storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let directory: ModelDirectory
        if stored.record.storage == .managed {
            guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库所在磁盘不可用。", presentationCode: "model.failure.libraryVolumeUnavailable") }
            try validateManagedRoot(root)
            directory = try root.child("Installations/" + stored.record.id.description)
        } else {
            guard let scope = externalScopes[stored.record.id] else { throw ModelLibraryError.unavailable("模型目录需要重新授权。", presentationCode: "model.failure.modelDirectoryAuthorizationRequired") }
            directory = try ModelDirectory(scope.url)
            try requireExternalLocation(directory)
        }
        guard let identity = stored.verifiedRoot, identity.sameNode(directory.identity) else {
            throw ModelLibraryError.integrity("模型文件已改变或位置不符，请重新校验。", presentationCode: "model.failure.modelFileReverificationRequired")
        }
        let entry = try entry(for: stored.record.id)
        if stored.record.storage == .external {
            let current = try directory.requiredTree(paths: stored.control?.role == .execution || ModelAttachment.ifDeclared(entry)?.matches(stored.control?.preparationRecipe) == true ? Set(stored.verifiedFiles.keys) : Set(entry.files.map(\.path)))
            // Earlier external records tracked the exact root and leaves but no
            // parent map. Rehash those fixed leaves once before adopting parents.
            if stored.control?.role != .execution && (stored.verifiedDirectories?.isEmpty ?? true) && !current.directories.isEmpty {
                let verified = try directory.verifyRequiredInstallation(entry)
                guard verified.files == stored.verifiedFiles,
                      verified == current else {
                    throw ModelLibraryError.integrity("旧模型记录的必要文件已改变，请重新校验。", presentationCode: "model.failure.legacyRecordFilesChanged")
                }
                guard let index = disk.records.firstIndex(where: { $0.record.id == stored.record.id }) else {
                    throw ModelLibraryError.unavailable("模型记录不存在。", presentationCode: "model.failure.modelRecordMissing")
                }
                let previous = disk.records[index].verifiedDirectories
                disk.records[index].verifiedDirectories = verified.directories
                do { try persist() }
                catch {
                    if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                    disk.records[index].verifiedDirectories = previous
                    throw error
                }
            }
            let directories = disk.records.first(where: { $0.record.id == stored.record.id })?.verifiedDirectories ?? [:]
            guard current == ModelRequiredTree(files: stored.verifiedFiles, directories: directories) else {
                throw ModelLibraryError.integrity("模型必要文件或目录已改变，请重新校验。", presentationCode: "model.failure.requiredFileReverificationRequired")
            }
        } else {
            guard try directory.entries(expectedPaths: Set(stored.verifiedFiles.keys)) == stored.verifiedFiles else {
                throw ModelLibraryError.integrity("模型文件已改变或位置不符，请重新校验。", presentationCode: "model.failure.modelFileReverificationRequired")
            }
        }
        return directory
    }
    func sourceURL(entry: ModelCatalogEntry, file: ModelFile, start: UInt64) -> URL {
        if sourceBaseURL == nil, file.source == .githubRaw {
            return URL(string: "https://raw.githubusercontent.com")!
                .appendingPathComponent(file.sourceRepository ?? entry.repository)
                .appendingPathComponent(file.sourceRevision ?? entry.revision)
                .appendingPathComponent(file.remotePath ?? file.path)
        }
        let base = sourceBaseURL ?? URL(string: "https://huggingface.co")!
        var url = base.appendingPathComponent(file.sourceRepository ?? entry.repository).appendingPathComponent("resolve")
            .appendingPathComponent(file.sourceRevision ?? entry.revision).appendingPathComponent(file.remotePath ?? file.path)
        if sourceBaseURL == nil { url.append(queryItems: [.init(name: "download", value: "true"), .init(name: "d_range", value: String(start))]) }
        return url
    }
    func setExecutionCopy(_ copy: ModelID?, for id: ModelID) throws {
        let previous = try stored(id)
        mutate(id) { $0.control?.executionCopyID = copy }
        do { try persist(purpose: "executionCopy") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = previous }; throw error
        }
    }

    func addingBytes(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw ModelLibraryError.invalidCatalog("Model size overflow.", presentationCode: "model.failure.modelSizeOverflow") }
        return total
    }

    /// Only credit progress belonging to this installation. A digest shared
    /// by two independent targets does not make those writes share storage.
    func remainingDownload(_ value: StoredRecord, entry: ModelCatalogEntry) -> UInt64 {
        let id = value.record.id
        let directory: ModelDirectory
        if let published = value.publicationRoot,
           let installation = try? libraryRoot?.child("Installations/" + id.description),
           published.sameNode(installation.identity) {
            directory = installation
        } else if let stage = try? stagingContent(id, create: false) {
            directory = stage
        } else { return entry.totalBytes }
        guard let actual = try? directory.entries(expectedPaths: Set(entry.files.map(\.path))) else { return entry.totalBytes }
        var remaining = entry.totalBytes
        for file in entry.files {
            guard let identity = actual[file.path], identity.size >= 0 else { continue }
            let bytes = UInt64(identity.size)
            if value.verifiedFiles[file.path] == identity, bytes == file.size {
                remaining -= bytes
            } else if let saved = value.files[file.path], saved.completed <= bytes, bytes <= file.size,
                      saved.identity.sameNode(identity), bytes - saved.completed <= Self.chunkBytes,
                      saved.completed < file.size || saved.identity == identity {
                remaining -= saved.completed
            }
        }
        return remaining
    }

    /// Reconstruct from the durable queue, not a second reservation ledger.
    /// A paused, removed or superseded task releases its future writes. Its
    /// actual files have already been charged by fstatvfs. An active transfer
    /// keeps its claim through cancellation drain.
    func reservedDownloadBytes(excluding: UUID? = nil) throws -> UInt64 {
        var total: UInt64 = 0
        var seen = Set<ModelID>()
        for task in disk.downloads ?? [] where task.id != excluding {
            let transfer = task.state == .queued || task.state == .waitingRetry || task.state.isActive ||
                activeDownload?.task == task.id
            let prepare = task.state == .completed && task.hasPreparationConsent &&
                task.preparedResourceID == nil && task.postActionError == nil
            guard transfer || prepare, isCurrentDownload(task) else { continue }
            let id = task.resourceID.modelID
            guard seen.insert(id).inserted, installationRecoveryIssue(id) == nil else { continue }
            let value = try stored(id), entry = try entry(for: id)
            // The worker rechecks its inspector before writing. An obsolete
            // queued task must not reserve space against other installations.
            if (ModelConvertedPackage.applies(entry) || ModelAttachment.requiresInspection(entry)) {
                do { _ = try ModelAttachment.ifDeclared(entry) } catch { continue }
            }
            if transfer { total = try addingBytes(total, remainingDownload(value, entry: entry)) }
            guard value.control?.automaticRegistrationRevoked != true, task.postAction == .register,
                  task.hasPreparationConsent || ModelAttachment.requiresInspection(entry) else { continue }
            if prepare, let child = try preparedChild(of: value), (try? resolved(child)) != nil { continue }
            guard let extra = entry.additionalPreparationBytes else {
                throw ModelLibraryError.unavailable("Preparation accounting is unavailable for this recipe.", presentationCode: "model.failure.preparationUnavailable")
            }
            total = try addingBytes(total, extra)
        }
        return total
    }

    func requireQueueSpace() throws {
        // The active conversion is already represented by its download when
        // it belongs to this queue. Local writes share the same free space.
        let pendingConversion = conversionReservation.pending(on: libraryRoot?.identity.device)
        let admitted = max(additionBytes, pendingConversion, currentCopy?.totalBytes ?? 0)
        let pending = admitted - min(admitted, currentCopy?.copiedBytes ?? 0)
        let queued = try reservedDownloadBytes(excluding: admitted > 0 || !preparationJobs.isEmpty || attachmentJob != nil ? downloadPreparationID : nil)
        let total = try addingBytes(pending, queued)
        if total > 0 { try requireSpace(total) }
    }

    private func pendingLocalWrites(_ bytes: UInt64) throws -> UInt64 {
        try addingBytes(bytes, reservedDownloadBytes(excluding: downloadPreparationID))
    }

    func localRequiredFreeBytes(_ bytes: UInt64) throws -> UInt64 {
        // No new stage for an already published copy. For a new write the
        // queue and local stage share a single metadata allowance.
        guard bytes > 0 else { return 0 }
        return try addingBytes(pendingLocalWrites(bytes), Self.spaceHeadroom)
    }

    private static let spaceHeadroom: UInt64 = 64 * 1024 * 1024

    func requireLocalSpace(_ bytes: UInt64) throws {
        guard bytes > 0 else { return }
        try requireSpace(pendingLocalWrites(bytes))
    }

    func requireSpace(_ remaining: UInt64) throws {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库未配置。", presentationCode: "model.failure.libraryNotConfigured") }
        var status = statvfs()
        guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("检查磁盘空间", presentationCode: "model.fileFailure.checkDiskSpace") }
        let available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        let (required, overflow) = remaining.addingReportingOverflow(Self.spaceHeadroom)
        guard !overflow else { throw ModelLibraryError.invalidCatalog("模型总大小溢出。", presentationCode: "model.failure.modelSizeOverflow") }
        guard available >= required else { throw ModelLibraryError.insufficientSpace(required: required, available: available) }
    }
    func persist(purpose: String = "state", afterRename: (@Sendable () throws -> Void)? = nil) throws {
        if let indexFailure { throw indexFailure }
        disk.revision &+= 1
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        do {
            try checkpoint(purpose + ".beforeWrite")
            let checkpoint = self.checkpoint
            try stateDirectory.atomicWrite(encoder.encode(disk), to: "index.json", afterRename: {
                try checkpoint(purpose + ".afterRename"); try afterRename?()
            })
        }
        catch { queueError = "状态保存失败；队列已停止：" + error.localizedDescription; queueErrorCode = "model.failure.queueStateSaveFailed"; queueErrorArguments = DIssue.causeArguments(for: error); retryWake?.cancel(); throw error }
    }
    func requireAdmission() throws {
        if let indexFailure { throw indexFailure }
        if !accepting { throw ModelLibraryError.busy("模型库正在关闭，请等待应用退出。", presentationCode: "model.failure.libraryShuttingDown") }
    }
    func requireIdleWorker(allowingCleanup: ModelID? = nil, additionOwner: UUID? = nil) throws {
        if (localAddition != nil && localAddition?.id != additionOwner) || !workers.isEmpty || !preparationJobs.isEmpty || copyJob != nil || attachmentJob != nil || cleanupReservations.contains(where: { $0 != allowingCleanup }) {
            throw ModelLibraryError.busy("请先等待或暂停当前模型操作。", presentationCode: "model.failure.modelOperationBusy")
        }
    }
    func stored(_ id: ModelID) throws -> StoredRecord {
        if let indexFailure { throw indexFailure }
        guard let result = disk.records.first(where: { $0.record.id == id }) else { throw Self.missingRecord }
        return result
    }
    func mutate(_ id: ModelID, _ body: (inout StoredRecord) -> Void) {
        if let index = disk.records.firstIndex(where: { $0.record.id == id }) { body(&disk.records[index]); disk.revision &+= 1 }
    }
    func setState(_ id: ModelID, _ state: ModelInstallationState) {
        mutate(id) { $0.record.state = state; $0.record.error = nil }
        if let active = activeDownload, active.resource == id,
           let index = disk.downloads?.firstIndex(where: { $0.id == active.task }),
           let phase = ModelDownloadState(rawValue: state.rawValue), disk.downloads![index].state.isActive {
            disk.downloads![index].state = phase
        }
    }
    func requireOffered(_ catalogID: String) throws {
        guard WorkbenchModelAvailability.offers(catalogID: catalogID) else {
            throw ModelLibraryError.unavailable("Model unavailable in this version.", presentationCode: "model.availability.notInThisVersion")
        }
        _ = try ModelAttachment.ifDeclared(catalogEntry(catalogID))
    }

    func catalogEntry(_ id: String) throws -> ModelCatalogEntry {
        if let indexFailure { throw indexFailure }
        guard let value = catalog.first(where: { $0.id == id }) else { throw ModelLibraryError.invalidCatalog("不支持的模型目录条目。", presentationCode: "model.failure.catalogEntryUnsupported") }; return value
    }
    func entry(for id: ModelID) throws -> ModelCatalogEntry {
        let value = try stored(id), current = try catalogEntry(value.record.catalogID)
        if Self.ownsRetiredScripts(value), let legacy = try Self.previousInventory(value, current: current) {
            return legacy
        }
        return current
    }

    // The verified tree owns *all* historical files. Only the current
    // application catalog can authorize a new conversion, even on an old tree.
    func conversionSource(for id: ModelID) throws -> ModelCatalogEntry {
        let value = try stored(id), current = try catalogEntry(value.record.catalogID)
        guard current.revision == value.record.revision,
              try !Self.ownsRetiredScripts(value) || Self.previousInventory(value, current: current) != nil else {
            throw ModelLibraryError.integrity("Preparation source changed.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        return current
    }

    static func exists(_ path: String, in directory: ModelDirectory) throws -> Bool {
        let (parent, name) = try directory.parent(path); defer { Darwin.close(parent) }
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw ModelDirectory.failure("检查模型库路径", presentationCode: "model.fileFailure.checkLibraryPath")
    }
    static func lock(in directory: ModelDirectory, path: String) throws -> (handle: ModelFileHandle, created: Bool) {
        let create = try !exists(path, in: directory)
        let descriptor = try directory.openFile(path, writing: true, create: create)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); throw ModelLibraryError.busy("模型库正由另一个应用实例使用。", presentationCode: "model.failure.libraryUsedByAnotherApp")
        }
        return (ModelFileHandle(descriptor), create)
    }
    static func validateCatalog(_ entries: [ModelCatalogEntry]) throws {
        guard !entries.isEmpty, Set(entries.map(\.id)).count == entries.count else { throw ModelLibraryError.invalidCatalog("模型目录为空或重复。", presentationCode: "model.failure.catalogEmptyOrDuplicate") }
        for entry in entries {
            // Source archives are strictly local. Only the application's signed
            // inventory may confer this exception to the Git revision check.
            let archive = entry.installationDeclaration?.localArchive == true
                && entry.installationDeclaration?.revision == entry.revision && !entry.transferable
            guard validRepository(entry.repository), validRevision(entry.revision) || archive,
                  !entry.id.isEmpty, !entry.title.isEmpty,
                  !entry.files.isEmpty, entry.files.count <= 16_384,
                  Set(entry.files.map(\.path)).count == entry.files.count else { throw ModelLibraryError.invalidCatalog("模型版本或文件清单无效。", presentationCode: "model.failure.modelVersionOrManifestInvalid") }
            let paths = Set(entry.files.map(\.path))
            var total: UInt64 = 0
            for file in entry.files {
                let parts = try ModelDirectory.parts(file.path)
                let (next, overflow) = total.addingReportingOverflow(file.size)
                total = next
                let digestLength = file.digestAlgorithm == .sha256 ? 64 : 40
                guard file.size > 0, file.size <= UInt64(Int64.max), !overflow, total <= UInt64(Int64.max),
                      file.sha256.count == digestLength, file.sha256.allSatisfy({ $0.isHexDigit }),
                      (file.sourceRepository == nil || validRepository(file.sourceRepository!)),
                      (file.sourceRevision == nil || validRevision(file.sourceRevision!)),
                      validRemotePath(file.remotePath ?? file.path),
                      !(1..<parts.count).contains(where: { paths.contains(parts.prefix($0).joined(separator: "/")) }) else {
                    throw ModelLibraryError.invalidCatalog("模型文件大小、摘要或路径冲突。", presentationCode: "model.failure.modelFileMetadataConflict")
                }
            }
        }
    }
    private static func validRepository(_ repository: String) -> Bool {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." &&
            part.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 95 }
        }
    }
    private static func validRevision(_ revision: String) -> Bool {
        revision.count == 40 && revision.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    private static func validRemotePath(_ path: String) -> Bool {
        guard (try? ModelDirectory.parts(path)) != nil else { return false }
        return path.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
            ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 47 || $0 == 95 }
    }
}

final class ModelFileHandle: Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { Darwin.close(descriptor) }
}

final class ModelScopedLocation: Sendable {
    let url: URL
    let bookmark: Data
    private let selected: URL
    private let active: Bool
    convenience init(_ selected: URL) throws { try self.init(selected, readOnly: false) }
    init(_ selected: URL, readOnly: Bool) throws {
        self.selected = selected
        active = selected.startAccessingSecurityScopedResource()
        do {
            url = try ModelDirectory.canonicalURL(selected)
            _ = try ModelDirectory(url)
            let options: URL.BookmarkCreationOptions = readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope]
            bookmark = try selected.bookmarkData(options: options, includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey], relativeTo: nil)
        } catch { if active { selected.stopAccessingSecurityScopedResource() }; throw error }
    }
    deinit { if active { selected.stopAccessingSecurityScopedResource() } }
    static func restore(_ bookmark: Data, readOnly: Bool = false) throws -> ModelScopedLocation {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        return try ModelScopedLocation(url, readOnly: readOnly)
    }
}
