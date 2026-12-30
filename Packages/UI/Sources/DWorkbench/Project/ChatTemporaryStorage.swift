import CryptoKit
import DCore
import Darwin
import OSLog
import Foundation

/// A single owned cache directory, never a scan of user projects. Imported originals
/// are copies. Ordinary backup/history owners never receive this Store.
@MainActor public final class ChatTemporaryStorage {
    public let store: ProjectStore
    public let root: URL
    nonisolated private static let sessionFilename = "Session." + ProjectPackageFormat.filenameExtension
    private let owner: URL
    private let device: dev_t
    private let inode: ino_t
    private var discarded = false
    private let lease: FileHandle

    private init(store: ProjectStore, root: URL, owner: URL, info: stat, lease: FileHandle) {
        self.lease = lease
        self.store = store; self.root = root; self.owner = owner
        device = info.st_dev; inode = info.st_ino
    }
    public static func create(in parent: URL, name workspaceName: String = "Temporary chat", creationNames: ProjectCreationNames = .init()) async throws -> ChatTemporaryStorage {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try await recoverAbandoned(in: parent)
        let fd = try ProjectFiles.openDirectory(parent); defer { Darwin.close(fd) }
        let name = "TemporaryChat-" + UUID().uuidString
        guard mkdirat(fd, name, 0o700) == 0 else { throw ProjectFiles.error() }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw ProjectStoreError.externalModification }
        let held = try ProjectFiles.openRelativeDirectory(name, in: fd)
        let lease = FileHandle(fileDescriptor: held, closeOnDealloc: true)
        guard flock(held, LOCK_EX | LOCK_NB) == 0 else { throw ProjectFiles.error() }
        let root = parent.appendingPathComponent(name, isDirectory: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent(sessionFilename), name: workspaceName, creationNames: creationNames)
        try await store.excludeFromBackupsForTemporaryChat()
        let project = try ProjectFiles.openRelativeDirectory(sessionFilename, in: held)
        defer { Darwin.close(project) }
        // A project-directory flag survives manifest replacement. It grants no
        // cleanup authority. Refuse admission if privacy cannot be persisted.
        var flag: UInt8 = 1
        guard fsetxattr(project, receiptName, &flag, 1, 0, XATTR_CREATE) == 0,
              fsync(project) == 0 else { throw ProjectFiles.error() }
        let tasks = try ProjectFiles.openRelativeDirectory("Tasks", in: project)
        defer { Darwin.close(tasks) }
        try DPrivateOutput.prepare(tasks)
        let manifest = try ProjectFiles.openRelativeFile("project.json", in: project)
        defer { Darwin.close(manifest) }
        let bytes = try ProjectFiles.read(relative: "project.json", in: project, limit: 1024 * 1024)
        // Failure to record ownership can only leave a cache behind.
        markTemporaryFile(manifest, in: project, bytes: bytes)
        return ChatTemporaryStorage(store: store, root: root, owner: parent, info: info, lease: lease)
    }
    nonisolated private static let receiptName = "com.d.temporary-chat.v1"
    nonisolated static func requireOrdinaryProject(in root: Int32) throws {
        func check(_ fd: Int32) throws {
            if fgetxattr(fd, receiptName, nil, 0, 0, 0) >= 0 {
                throw DIssue("Temporary chat cache.", code: "project.failure.temporarySessionExcludedFromBackup")
            }
            guard errno == ENOATTR || errno == ENOTSUP else { throw ProjectFiles.error() }
        }
        try check(root)
        // Older caches marked payloads only. Never follow links to look for a tag.
        for name in [ProjectStore.manifestFilename, "quick-chat.json"] {
            // A linked index is never an input to chat decoding or backup. Avoid
            // opening the link even to inspect its attributes during migration.
            if name == "quick-chat.json", try ProjectFiles.chatEntry(in: root)?.regular == false { continue }
            let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0, errno == ENOENT { continue }
            guard fd >= 0 else { throw ProjectStoreError.unsafePath(name) }
            defer { Darwin.close(fd) }
            try check(fd)
        }
    }
    nonisolated private static let log = Logger(subsystem: "D", category: "TemporaryChat")
    nonisolated private static func proof(_ file: Int32, _ root: Int32, _ count: Int64, _ digest: SHA256.Digest) -> Data? {
        var f = stat(), d = stat()
        guard fstat(file, &f) == 0, fstat(root, &d) == 0, f.st_nlink == 1,
              f.st_mode & S_IFMT == S_IFREG, f.st_size == count else { return nil }
        var data = Data("\(d.st_dev):\(d.st_ino):\(f.st_dev):\(f.st_ino):".utf8)
        data.append(contentsOf: digest)
        return data
    }
    nonisolated static func markTemporaryFile(_ file: Int32, in root: Int32, bytes: Data) {
        guard let tag = proof(file, root, Int64(bytes.count), DChecksum.digest(bytes)), tag.withUnsafeBytes({
            fsetxattr(file, receiptName, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }) == 0 else {
            log.error("Temporary cache ownership unavailable. Keep files on interrupted close.")
            return
        }
    }

    /// Only this app's dedicated cache. No lookup of projects or stored user paths.
    /// Preserve legacy caches, attachments, unrelated files and partially published trees.
    @discardableResult public nonisolated static func recoverAbandoned(in parent: URL) async throws -> Bool {
        var info = stat()
        if lstat(parent.path, &info) != 0 {
            if errno == ENOENT { return true }
            throw ProjectFiles.error()
        }
        return try await Task.detached(priority: .utility) {
            var cleared = true
            let root = try ProjectFiles.openDirectory(parent)
            defer { Darwin.close(root) }
            let listing = openat(root, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard listing >= 0 else { throw ProjectFiles.error() }
            defer { Darwin.close(listing) }
            for name in try ProjectFiles.directoryNames(listing) where name.hasPrefix("TemporaryChat-") {
                guard let id = UUID(uuidString: String(name.dropFirst("TemporaryChat-".count))),
                      name == "TemporaryChat-" + id.uuidString else { continue }
                do { if try !recoverOne(name, root) { cleared = false } }
                catch { cleared = false }
            }
            return cleared
        }.value
    }

    private struct CheckedEntry: Sendable {
        let name: String
        let identity: AssetFileFingerprint
        let children: [CheckedEntry]?
    }

    // Preflight the whole tree before any removal. Never follow a link or adopt an
    // unmarked file just because its name happens to look like an app output.
    nonisolated private static func checked(_ directory: Int32, scope: String, resuming: Bool = false) throws -> [CheckedEntry]? {
        let names = Set(try ProjectFiles.directoryNames(directory))
        switch scope {
        case sessionFilename:
            let required: Set<String> = ["project.json", ".project.lock", "Audio", "Tasks"]
            guard resuming || required.isSubset(of: names),
                  names.isSubset(of: required.union(["quick-chat.json", "Workflows", "WorkflowAssets"])) else { return nil }
        case "Audio": guard names.isEmpty else { return nil }
        case "Tasks":
            guard names.allSatisfy({ ProjectFiles.taskOwner($0) != nil }) else { return nil }
        case let task where ProjectFiles.taskOwner(task) != nil:
            guard (resuming && names.isEmpty) || names == ["image.png"] || names == [".image.partial"] ||
                  names == ["output.mp4"] || names == ["job"] else { return nil }
        case "job":
            guard (resuming && names.isEmpty) || names == ["output.wav"] else { return nil }
        case "Workflows":
            guard names.allSatisfy({ name in
                UUID(uuidString: String(name.dropLast(5))).map { $0.uuidString + ".json" == name } == true
            }) else { return nil }
        case "WorkflowAssets":
            guard names.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) else { return nil }
        default:
            if resuming && names.isEmpty { break }
            guard names.count == 1, names.first?.hasPrefix("content.") == true else { return nil }
        }
        var children = [CheckedEntry]()
        // Keep the project lock reachable until every authenticated payload is gone.
        let order = names.subtracting([".project.lock"]).sorted() + (names.contains(".project.lock") ? [".project.lock"] : [])
        for name in order {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ProjectFiles.error() }
            let identity = AssetFileFingerprint(info)
            let isFolder = scope == "WorkflowAssets" || scope == "Tasks" ||
                (ProjectFiles.taskOwner(scope) != nil && name == "job") ||
                (scope == sessionFilename && ["Audio", "Tasks", "Workflows", "WorkflowAssets"].contains(name))
            let fd = try isFolder ? ProjectFiles.openRelativeDirectory(name, in: directory) :
                ProjectFiles.openRelativeFile(name, in: directory)
            defer { Darwin.close(fd) }
            var attrs = [CChar](repeating: 0, count: 512)
            let length = attrs.withUnsafeMutableBufferPointer { flistxattr(fd, $0.baseAddress, $0.count, 0) }
            guard length >= 0, attrs.prefix(length).split(separator: 0).allSatisfy({
                let key = String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                // Sandbox-created files and directories may carry both system tags.
                // Neither establishes ownership. Keep checking the lease, tree, inode
                // and recorded digest below, and retain any unknown metadata.
                return key == "com.apple.provenance" || key == "com.apple.quarantine" || key == receiptName
            }) else { return nil }
            var descendants: [CheckedEntry]?
            if isFolder {
                guard let inner = try checked(fd, scope: name, resuming: resuming) else { return nil }
                descendants = inner
            } else if name == ".project.lock" {
                guard identity.byteCount == 0 else { return nil }
            } else {
                var buf = [UInt8](repeating: 0, count: 160)
                let length = buf.withUnsafeMutableBytes { fgetxattr(fd, receiptName, $0.baseAddress, $0.count, 0, 0) }
                guard length > 0 else { return nil }
                let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                var hash = SHA256(), read: Int64 = 0
                while let chunk = try stream.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    hash.update(data: chunk)
                    read += Int64(chunk.count)
                    guard read <= info.st_size else { return nil }
                }
                guard proof(fd, directory, read, hash.finalize()) == Data(buf.prefix(length)) else { return nil }
            }
            guard fstat(fd, &info) == 0, AssetFileFingerprint(info) == identity else { return nil }
            children.append(.init(name: name, identity: identity, children: descendants))
        }
        return children
    }

    nonisolated private static func removeChecked(_ entries: [CheckedEntry], from directory: Int32, afterRemoval: () throws -> Void) throws {
        for entry in entries {
            var info = stat()
            guard fstatat(directory, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  AssetFileFingerprint(info) == entry.identity else { throw ProjectStoreError.externalModification }
            if let children = entry.children {
                let fd = try ProjectFiles.openRelativeDirectory(entry.name, in: directory)
                defer { Darwin.close(fd) }
                guard fstat(fd, &info) == 0, AssetFileFingerprint(info) == entry.identity else { throw ProjectStoreError.externalModification }
                try removeChecked(children, from: fd, afterRemoval: afterRemoval)
                guard fstatat(directory, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == entry.identity.device, info.st_ino == entry.identity.inode else { throw ProjectStoreError.externalModification }
            }
            guard unlinkat(directory, entry.name, entry.children == nil ? 0 : AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
            try afterRemoval()
        }
    }

    nonisolated private static func recoverOne(_ name: String, _ parent: Int32, closingLease: Int32? = nil, afterRemoval: () throws -> Void = {}) throws -> Bool {
        let root = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(root) }
        if let closingLease {
            var held = stat(), current = stat()
            guard fstat(closingLease, &held) == 0, fstat(root, &current) == 0,
                  held.st_dev == current.st_dev, held.st_ino == current.st_ino else { throw ProjectStoreError.externalModification }
        } else if flock(root, LOCK_EX | LOCK_NB) != 0 { return false }
        func stillHere(_ fd: Int32, in parent: Int32, _ item: String) -> Bool {
            var a = stat(), b = stat()
            return fstat(fd, &a) == 0 && fstatat(parent, item, &b, AT_SYMLINK_NOFOLLOW) == 0 &&
                a.st_ino == b.st_ino && a.st_dev == b.st_dev
        }
        // A receipt is written only after full preflight, under both leases.
        // It cannot authorize a path on its own. Re-verify every remaining file
        // and require the exact suffix of the original post-order removal list.
        let key = "com.d.temporary-cleanup.v1"
        func identity(_ fd: Int32) throws -> String {
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw ProjectFiles.error() }
            return "\(st.st_dev):\(st.st_ino)"
        }
        let base = try "\(name):\(identity(parent)):\(identity(root))"
        let n = fgetxattr(root, key, nil, 0, 0, 0)
        var prior: [String]?
        if n >= 0 {
            guard n > 0, n <= 1_048_576 else { return false }
            var bytes = Data(count: n)
            guard bytes.withUnsafeMutableBytes({
                fgetxattr(root, key, $0.baseAddress, n, 0, 0)
            }) == n else { return false }
            prior = try JSONDecoder().decode([String].self, from: bytes)
            guard prior?.first == base, (prior?.count ?? 0) >= 3 else { return false }
        } else if errno != ENOATTR { throw ProjectFiles.error() }
        let names = try ProjectFiles.directoryNames(root)
        guard stillHere(root, in: parent, name) else { return false }
        if names.isEmpty, prior != nil {
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
            return true
        }
        guard names == [sessionFilename] else { return false }
        let project = try ProjectFiles.openRelativeDirectory(sessionFilename, in: root)
        defer { Darwin.close(project) }
        let projectID = try identity(project)
        if let prior, prior[1] != projectID { return false }
        let lock = try? ProjectFiles.openRelativeFile(".project.lock", in: project)
        defer { if let lock { Darwin.close(lock) } }
        if let lock {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return false }
        } else if prior == nil { return false }
        guard let files = try checked(project, scope: sessionFilename, resuming: prior != nil),
              stillHere(root, in: parent, name), stillHere(project, in: root, sessionFilename),
              lock.map({ stillHere($0, in: project, ".project.lock") }) ?? files.isEmpty else { return false }
        var order = [String]()
        func collect(_ entries: [CheckedEntry], _ prefix: String) {
            for e in entries {
                let path = prefix + "/" + e.name
                if let children = e.children { collect(children, path) }
                let f = e.identity
                order.append("\(path):\(f.device):\(f.inode)")
            }
        }
        collect(files, "")
        if let prior {
            guard prior.count >= order.count + 2, prior.suffix(order.count).elementsEqual(order) else { return false }
        } else {
            let bytes = try JSONEncoder().encode([base, projectID] + order)
            guard bytes.count <= 1_048_576, bytes.withUnsafeBytes({
                fsetxattr(root, key, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }) == 0, fsync(root) == 0 else { throw ProjectFiles.error() }
        }
        try removeChecked(files, from: project, afterRemoval: afterRemoval)
        guard stillHere(project, in: root, sessionFilename), unlinkat(root, sessionFilename, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
        try afterRemoval()
        guard stillHere(root, in: parent, name), unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
        return true
    }

    #if DEBUG
    func interruptDiscard(after remaining: Int) throws {
        let parent = try ProjectFiles.openDirectory(owner); defer { Darwin.close(parent) }
        var count = remaining
        _ = try Self.recoverOne(root.lastPathComponent, parent, closingLease: lease.fileDescriptor) {
            count -= 1
            if count == 0 { throw CancellationError() }
        }
    }
    #endif

    /// Caller must stop admissions and drain all activities before closing this Store.
    @discardableResult public func discardClosedStore() throws -> Bool {
        guard !discarded else { return true }
        let parent = try ProjectFiles.openDirectory(owner); defer { Darwin.close(parent) }
        var info = stat()
        guard fstatat(parent, root.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == device, info.st_ino == inode, info.st_mode & S_IFMT == S_IFDIR else { throw ProjectStoreError.externalModification }
        discarded = try Self.recoverOne(root.lastPathComponent, parent, closingLease: lease.fileDescriptor)
        return discarded
    }
}
