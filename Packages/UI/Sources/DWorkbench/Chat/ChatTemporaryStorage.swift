import CryptoKit
import Darwin
import OSLog
import Foundation

/// A single owned cache directory, never a scan of user projects. Imported originals
/// are copies. Ordinary backup/history owners never receive this Store.
@MainActor public final class ChatTemporaryStorage {
    public let store: ProjectStore
    public let root: URL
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
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Session.dproject"), name: workspaceName, creationNames: creationNames)
        try await store.excludeFromBackupsForTemporaryChat()
        let project = try ProjectFiles.openRelativeDirectory("Session.dproject", in: held)
        defer { Darwin.close(project) }
        let manifest = try ProjectFiles.openRelativeFile("project.json", in: project)
        defer { Darwin.close(manifest) }
        let bytes = try ProjectFiles.read(relative: "project.json", in: project, limit: 1024 * 1024)
        // Failure to record ownership can only leave a cache behind.
        markTemporaryFile(manifest, in: project, bytes: bytes)
        return ChatTemporaryStorage(store: store, root: root, owner: parent, info: info, lease: lease)
    }
    nonisolated private static let receiptName = "com.d.temporary-chat.v1"
    nonisolated private static let log = Logger(subsystem: "D", category: "TemporaryChat")
    nonisolated private static func proof(_ file: Int32, _ root: Int32, _ bytes: Data) -> Data? {
        var f = stat(), d = stat()
        guard fstat(file, &f) == 0, fstat(root, &d) == 0, f.st_nlink == 1,
              f.st_mode & S_IFMT == S_IFREG, f.st_size == bytes.count else { return nil }
        var data = Data("\(d.st_dev):\(d.st_ino):\(f.st_dev):\(f.st_ino):".utf8)
        data.append(contentsOf: SHA256.hash(data: bytes))
        return data
    }
    nonisolated static func markTemporaryFile(_ file: Int32, in root: Int32, bytes: Data) {
        guard let tag = proof(file, root, bytes), tag.withUnsafeBytes({
            fsetxattr(file, receiptName, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }) == 0 else {
            log.error("Temporary cache ownership unavailable. Keep files on interrupted close.")
            return
        }
    }

    /// Only this app's dedicated cache. No lookup of projects or stored user paths.
    /// Preserve legacy caches, attachments, unrelated files and partially published trees.
    public nonisolated static func recoverAbandoned(in parent: URL) async throws {
        if !FileManager.default.fileExists(atPath: parent.path) { return }
        try await Task.detached(priority: .utility) {
            let root = try ProjectFiles.openDirectory(parent)
            defer { Darwin.close(root) }
            let listing = openat(root, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard listing >= 0 else { throw ProjectFiles.error() }
            defer { Darwin.close(listing) }
            for name in try ProjectFiles.directoryNames(listing) where name.hasPrefix("TemporaryChat-") {
                guard let id = UUID(uuidString: String(name.dropFirst("TemporaryChat-".count))),
                      name == "TemporaryChat-" + id.uuidString else { continue }
                do { try recoverOne(name, root) }
                catch { log.error("Temporary cache retained. Check interrupted cleanup. Code \((error as NSError).code)") }
            }
        }.value
    }

    nonisolated private static func recoverOne(_ name: String, _ parent: Int32) throws {
        let root = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(root) }
        guard flock(root, LOCK_EX | LOCK_NB) == 0,
              try ProjectFiles.directoryNames(root) == ["Session.dproject"] else { return }
        let project = try ProjectFiles.openRelativeDirectory("Session.dproject", in: root)
        defer { Darwin.close(project) }
        let names = Set(try ProjectFiles.directoryNames(project))
        let required: Set<String> = ["project.json", ".project.lock", "Audio", "Tasks"]
        guard required.isSubset(of: names), names.isSubset(of: required.union(["quick-chat.json"])) else { return }
        let lock = try ProjectFiles.openRelativeFile(".project.lock", in: project)
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
        func identity(_ parent: Int32, _ name: String) throws -> AssetFileFingerprint {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ProjectFiles.error() }
            return AssetFileFingerprint(info)
        }
        var files = [String: AssetFileFingerprint]()
        for item in names {
            let identity = try identity(project, item)
            files[item] = identity
            if item == "Tasks" || item == "Audio" {
                let d = try ProjectFiles.openRelativeDirectory(item, in: project)
                defer { Darwin.close(d) }
                guard try ProjectFiles.directoryNames(d).isEmpty else { return }
            } else if item == ".project.lock" {
                guard identity.byteCount == 0 else { return }
            } else {
                let file = try ProjectFiles.openRelativeFile(item, in: project)
                defer { Darwin.close(file) }
                var buf = [UInt8](repeating: 0, count: 160)
                let n = buf.withUnsafeMutableBytes { fgetxattr(file, receiptName, $0.baseAddress, $0.count, 0, 0) }
                guard n > 0 else { return }
                let data = try ProjectFiles.read(relative: item, in: project, limit: ProjectStore.maximumChatStateBytes)
                guard proof(file, project, data) == Data(buf.prefix(n)) else { return }
            }
        }
        func stillHere(_ fd: Int32, in parent: Int32, _ item: String) -> Bool {
            var a = stat(), b = stat()
            return fstat(fd, &a) == 0 && fstatat(parent, item, &b, AT_SYMLINK_NOFOLLOW) == 0 &&
                a.st_ino == b.st_ino && a.st_dev == b.st_dev
        }
        guard stillHere(root, in: parent, name), stillHere(project, in: root, "Session.dproject"),
              stillHere(lock, in: project, ".project.lock") else { throw ProjectStoreError.externalModification }
        for item in ["quick-chat.json", "Audio", "Tasks", "project.json", ".project.lock"] where names.contains(item) {
            guard try identity(project, item) == files[item] else { throw ProjectStoreError.externalModification }
            guard unlinkat(project, item, item == "Audio" || item == "Tasks" ? AT_REMOVEDIR : 0) == 0 else {
                throw ProjectFiles.error()
            }
        }
        guard stillHere(project, in: root, "Session.dproject"), unlinkat(root, "Session.dproject", AT_REMOVEDIR) == 0,
              stillHere(root, in: parent, name), unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
    }

    /// Caller must stop admissions and drain all activities before closing this Store.
    public func discardClosedStore() throws {
        guard !discarded else { return }
        let parent = try ProjectFiles.openDirectory(owner); defer { Darwin.close(parent) }
        var info = stat()
        guard fstatat(parent, root.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == device, info.st_ino == inode, info.st_mode & S_IFMT == S_IFDIR else { throw ProjectStoreError.externalModification }
        let fd = openat(parent, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(fd) }
        var opened = stat(); guard fstat(fd, &opened) == 0, opened.st_dev == device, opened.st_ino == inode else { throw ProjectStoreError.externalModification }
        try Self.removeOwnedContents(fd, depth: 0)
        guard fstatat(parent, root.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == device, info.st_ino == inode else { throw ProjectStoreError.externalModification }
        guard unlinkat(parent, root.lastPathComponent, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
        discarded = true
    }
    private static func removeOwnedContents(_ fd: Int32, depth: Int) throws {
        guard depth < 32 else { throw ProjectStoreError.unsafePath("Temporary directory nesting") }
        let copy = dup(fd); guard copy >= 0 else { throw ProjectFiles.error() }
        guard let directory = fdopendir(copy) else { Darwin.close(copy); throw ProjectFiles.error() }
        defer { closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else { if errno != 0 { throw ProjectFiles.error() }; break }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ProjectFiles.error() }
            if info.st_mode & S_IFMT == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw ProjectFiles.error() }
                defer { Darwin.close(child) }
                var current = stat()
                guard fstat(child, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else { throw ProjectStoreError.externalModification }
                try removeOwnedContents(child, depth: depth + 1)
                guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else { throw ProjectStoreError.externalModification }
                guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw ProjectFiles.error() }
            } else {
                // Symlinks are unlinked, never followed. No shared original is removed.
                guard unlinkat(fd, name, 0) == 0 else { throw ProjectFiles.error() }
            }
        }
    }
}
