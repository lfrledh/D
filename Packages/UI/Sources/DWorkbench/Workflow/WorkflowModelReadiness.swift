import Darwin
import Foundation

/// One process-wide observation per installed copy. Execution still uses the
/// ordinary resolver, which reacquires and validates the model for each run.
@MainActor enum WorkflowModelReadiness {
    struct Key: Hashable {
        let library: ObjectIdentifier?
        let installation: ModelID?
        let bookmark: Data?
        let identity: String
        init(library: ObjectIdentifier, installation: ModelID, identity: String) {
            self.library = library; self.installation = installation; bookmark = nil; self.identity = identity
        }
        init(bookmark: Data, identity: String) {
            library = nil; installation = nil; self.bookmark = bookmark; self.identity = identity
        }
    }

    struct FileStamp: Equatable {
        let path: String
        let size: Int
        let modified: Date?
        let fileID: String
        let changedSeconds: Int64?
        let changedNanoseconds: Int64?
        var root: UUID?
        var copy: ModelID?
    }

    private struct Pending {
        let token: UUID
        let stamps: [FileStamp]
        let task: Task<Void, Error>
    }
    private struct Verification {
        let token: UUID
        let stamps: [FileStamp]
    }
    private static var successful: [Key: Verification] = [:]
    private static var pending: [Key: Pending] = [:]
    // Latest-key cache entries may be invalidated while their validator still owns
    // a model lease. Termination drains actual work, including those older jobs.
    private static var activeChecks: [UUID: Task<Void, Error>] = [:]
    private static var terminationAdmissionClosed = false

    static func suspendAndDrain() async {
        terminationAdmissionClosed = true
        let captured = Array(activeChecks.values)
        for task in captured { _ = await task.result }
    }
    static func resumeAdmission() { terminationAdmissionClosed = false }

    static func checkUncached(validate: @escaping @MainActor () async throws -> Void) async throws {
        guard !terminationAdmissionClosed else { throw CancellationError() }
        let token = UUID(), task = Task { try await validate() }
        activeChecks[token] = task
        defer { activeChecks[token] = nil }
        try await task.value
    }

    /// Metadata is deliberately cheap; ModelLibrary owns the strict file and
    /// installation checks. A missing file cannot match a cached success.
    static func stamps(for record: ModelRecord, in snapshot: ModelLibrarySnapshot) throws -> [FileStamp] {
        guard record.registrationState == .registered, record.state == .installed, record.availability == .available,
              let directory = record.directory,
              let entry = snapshot.catalog.first(where: { $0.id == record.catalogID }) else {
            throw DIssue(record.state == .preparationRequired
                ? "模型原始文件已校验，仍需准备执行引擎。" : "模型安装或位置当前不可用。", code: record.state == .preparationRequired ? "modelManagement.recordStatus.preparationRequired" : "workflow.model.installationUnavailable")
        }
        let resource = snapshot.resources.first { $0.record.id == record.id }
        // A registered source can refer to an independently prepared execution copy.
        // The source stamps alone do not identify what the runtime is about to read.
        if let id = resource?.control.executionCopyID {
            guard resource?.control.automaticRegistrationRevoked != true,
                  let target = snapshot.resources.first(where: { $0.record.id == id }),
                  target.record.catalogID == record.catalogID, target.record.revision == record.revision,
                  target.control.executionCopyID == nil else {
                throw DIssue(code: "workflow.issue.missingExecutionFileRecords")
            }
            return try stamps(for: target.record, in: snapshot).map { file in
                var stamp = file
                stamp.copy = id
                return stamp
            }
        }
        let paths: [String]
        if resource?.control.role == .execution {
            guard let required = resource?.control.requiredPaths, !required.isEmpty else { throw DIssue(code: "workflow.issue.missingExecutionFileRecords") }
            paths = required
        } else { paths = entry.files.map(\.path) }
        return try paths.map { path in
            _ = try ModelDirectory.parts(path)
            let url = directory.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey,
                                                          .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize else {
                throw DIssue(code: "workflow.issue.missingModelFiles")
            }
            return FileStamp(path: path, size: size, modified: values.contentModificationDate,
                             fileID: values.fileResourceIdentifier.map { String(describing: $0) } ?? "",
                             changedSeconds: nil, changedNanoseconds: nil, root: snapshot.connectedRootID)
        }
    }

    static func stamps(in directory: URL) throws -> [FileStamp] {
        func stamp(_ url: URL) throws -> FileStamp {
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR) else {
                throw DIssue(code: "workflow.issue.uninspectableModelFiles")
            }
            return FileStamp(path: String(url.path.dropFirst(directory.path.count)), size: Int(info.st_size),
                             modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) +
                                 Double(info.st_mtimespec.tv_nsec) / 1_000_000_000),
                             fileID: "\(info.st_dev):\(info.st_ino):\(info.st_mode & S_IFMT)",
                             changedSeconds: Int64(info.st_ctimespec.tv_sec),
                             changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
        }
        var result = [try stamp(directory)]
        var traversalError: Error?
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                         errorHandler: { _, error in traversalError = error; return false }) else {
            throw DIssue(code: "workflow.issue.modelDirectoryUnavailable")
        }
        while let url = files.nextObject() as? URL { result.append(try stamp(url)) }
        if let traversalError { throw traversalError }
        return result.sorted { $0.path < $1.path }
    }

    static func hasSuccess(_ key: Key, stamps: [FileStamp]) -> Bool { successful[key]?.stamps == stamps }

    static func isCurrent(_ key: Key, token: UUID) -> Bool {
        !terminationAdmissionClosed && successful[key]?.token == token
    }

    static func rememberSuccess(_ key: Key, stamps: [FileStamp]) {
        pending[key] = nil
        successful[key] = .init(token: UUID(), stamps: stamps)
    }

    static func invalidate(_ key: Key) {
        successful[key] = nil
        pending[key] = nil // An old waiter may finish, but cannot publish into the cache.
    }

    static func invalidate(_ key: Key, token: UUID) {
        if successful[key]?.token == token { successful[key] = nil }
        if pending[key]?.token == token { pending[key] = nil }
    }

    /// A check can outlive its UI observer. Revalidate the same proof after the
    /// caller's last snapshot, including the effective copy and its current files.
    struct Receipt {
        let key: Key
        let token: UUID

        @MainActor func matches(_ id: ModelID, in snapshot: ModelLibrarySnapshot) -> Bool {
            guard key.installation == id, isCurrent(key, token: token),
                  let record = snapshot.records.first(where: { $0.id == id }),
                  let files = try? stamps(for: record, in: snapshot) else { return false }
            return hasSuccess(key, stamps: files)
        }
    }

    @discardableResult
    static func check(_ key: Key, stamps: [FileStamp], force: Bool,
                      validate: @escaping @MainActor () async throws -> Void) async throws -> UUID {
        guard !terminationAdmissionClosed else { throw CancellationError() }
        if !force, let hit = successful[key], hit.stamps == stamps { return hit.token }
        let work: Pending
        let started: Bool
        if let current = pending[key], current.stamps == stamps {
            work = current
            started = false
        } else {
            successful[key] = nil
            work = Pending(token: UUID(), stamps: stamps, task: Task { try await validate() })
            activeChecks[work.token] = work.task
            pending[key] = work
            started = true
        }
        let token = work.token
        defer { if started { activeChecks[token] = nil } }
        do {
            try await work.task.value
            // Either waiter may resume first. An invalidated task must still drain,
            // but cannot restore a result or authorize a different check.
            if pending[key]?.token == token {
                pending[key] = nil
                successful[key] = .init(token: token, stamps: stamps)
            }
            return token
        } catch {
            if pending[key]?.token == token { pending[key] = nil }
            throw error
        }
    }
}
