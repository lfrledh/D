import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

enum ProjectFiles {
    static func error() -> ProjectStoreError {
        let code = errno
        return .io(String(cString: strerror(code)), presentationCode: "project.failure.systemError", arguments: ["systemCode": String(code)])
    }

    static func projectURL(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), url.pathExtension.lowercased() == ProjectPackageFormat.filenameExtension,
              url.standardizedFileURL.path == url.path else { throw ProjectStoreError.unsafePath(url.path) }
        _ = try components(String(url.path.dropFirst()))
        return url.standardizedFileURL
    }

    static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
            throw ProjectStoreError.unsafePath(path)
        }
        return parts
    }

    /// Walk every component using directory descriptors; a renamed/symlinked ancestor cannot
    /// redirect a write outside the project between a path check and the actual operation.
    static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw ProjectStoreError.unsafePath(url.path) }
        // A security-scoped grant covers the selected project, not directory listings of
        // every ancestor. O_SEARCH permits anchored traversal without requesting
        // those unrelated listings, while O_NOFOLLOW still rejects every symlink.
        let descriptor = Darwin.open("/", O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw error() }
        if url.path == "/" { return descriptor }
        do {
            let result = try descend(try components(String(url.path.dropFirst())), from: descriptor, leafFlags: O_SEARCH)
            Darwin.close(descriptor)
            return result
        } catch { Darwin.close(descriptor); throw error }
    }

    static func descend(_ parts: [String], from parent: Int32, leafFlags: Int32 = O_RDONLY) throws -> Int32 {
        var current = dup(parent)
        guard current >= 0 else { throw error() }
        for (index, part) in parts.enumerated() {
            let access = index == parts.count - 1 ? leafFlags : O_SEARCH
            let next = openat(current, part, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(current)
            guard next >= 0 else {
                if failure == ELOOP || failure == ENOTDIR { throw ProjectStoreError.unsafePath(part) }
                throw ProjectStoreError.io("\(part)：\(String(cString: strerror(failure)))", presentationCode: "project.failure.projectPathOperationFailed", arguments: ["part": String(describing: part)].merging(DIssue.causeArguments(for: NSError(domain: NSPOSIXErrorDomain, code: Int(failure)), name: "cause")) { _, value in value })
            }
            current = next
        }
        return current
    }

    static func openRelativeDirectory(_ relative: String, in root: Int32) throws -> Int32 {
        try descend(components(relative), from: root)
    }

    static func openOrCreateDirectory(_ name: String, in root: Int32) throws -> Int32 {
        guard try components(name).count == 1 else { throw ProjectStoreError.unsafePath(name) }
        if mkdirat(root, name, 0o700) == 0 {
            guard fsync(root) == 0 else { throw error() }
        } else if errno != EEXIST {
            throw error()
        }
        return try openRelativeDirectory(name, in: root)
    }

    static func openRelativeFile(_ relative: String, in root: Int32) throws -> Int32 {
        var parts = try components(relative)
        let filename = parts.removeLast()
        let parent = try descend(parts, from: root)
        defer { Darwin.close(parent) }
        let descriptor = openat(parent, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw error() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.unsafePath(relative)
        }
        return descriptor
    }

    static func read(relative: String, in root: Int32, limit: Int, cancellable: Bool = false) throws -> Data {
        let descriptor = try openRelativeFile(relative, in: root)
        defer { Darwin.close(descriptor) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { return result }
            if count < 0 {
                if errno == EINTR { continue }
                throw error()
            }
            guard result.count <= limit - count else { throw ProjectStoreError.invalidProject("文件超过当前工作台的安全读取上限。", presentationCode: "project.failure.fileExceedsSafeReadLimit") }
            result.append(contentsOf: buffer[..<count])
        }
    }

    static func unlock(_ descriptor: Int32) throws {
        while flock(descriptor, LOCK_UN) != 0 {
            if errno != EINTR { throw error() }
        }
    }

    static func lock(in root: Int32) throws -> Int32 {
        let descriptor = openat(root, ".project.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.unsafePath(".project.lock")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.io("此项目已被另一窗口或应用实例打开", presentationCode: "project.failure.projectAlreadyOpen")
        }
        return descriptor
    }

    static func manifestData(_ manifest: ProjectManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let limit = ProjectStorageBudget.manifestLimit(version: manifest.schemaVersion, assets: manifest.assets.count)
        // Avoid encoding a large asset library twice. Keep the compact fallback
        // even for small legacy projects with a large editable document.
        if manifest.assets.count < 8_192 {
            let pretty = try encoder.encode(manifest)
            if pretty.count <= limit { return pretty }
        }
        encoder.outputFormatting.remove(.prettyPrinted)
        let data = try encoder.encode(manifest)
        guard data.count <= limit,
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes) else {
            throw ProjectStoreError.invalidProject("项目清单超过当前工作台的 32 MiB 上限，请新建项目；本次更改尚未写入。", presentationCode: "project.failure.projectManifestExceedsSizeLimit")
        }
        return data
    }

    static func writeManifest(_ manifest: ProjectManifest, in root: Int32, replacing: Bool) throws {
        let data = try manifestData(manifest)
        try publish(in: root, name: ProjectStore.manifestFilename, replacing: replacing) { descriptor in
            try data.withUnsafeBytes { try writeAll($0, to: descriptor) }
        }
    }

    static func optionalRegularFingerprint(_ name: String, in root: Int32) throws -> AssetFileFingerprint? {
        var info = stat()
        guard fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw error()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ProjectStoreError.unsafePath(name) }
        return AssetFileFingerprint(info)
    }

    /// Only inspect the directory entry. A link is never a source for a backup.
    struct ChatEntry: Equatable {
        let identity: AssetFileFingerprint
        let regular: Bool
        let links: nlink_t
    }

    static func chatEntry(in root: Int32) throws -> ChatEntry? {
        var info = stat()
        guard fstatat(root, "quick-chat.json", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw error()
        }
        let regular = info.st_mode & S_IFMT == S_IFREG
        guard regular || info.st_mode & S_IFMT == S_IFLNK else {
            throw ProjectStoreError.unsafePath("quick-chat.json")
        }
        return ChatEntry(identity: AssetFileFingerprint(info),
                         regular: regular && info.st_nlink == 1, links: info.st_nlink)
    }

    static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        try DFileIO.writeAll(bytes, to: descriptor) { _ in error() }
    }

    static func regularFingerprint(_ name: String, in parent: Int32) throws -> AssetFileFingerprint {
        guard let identity = try optionalRegularFingerprint(name, in: parent) else { throw error() }
        return identity
    }

    static func requireManifestBase(_ bytes: Data, identity: AssetFileFingerprint, in root: Int32,
                                                verifyDependencies: () throws -> Void = {}) throws {
        let name = ProjectStore.manifestFilename
        guard try regularFingerprint(name, in: root) == identity,
              try read(relative: name, in: root, limit: bytes.count) == bytes else {
            throw ProjectStoreError.externalModification
        }
        try verifyDependencies()
        guard try regularFingerprint(name, in: root) == identity else { throw ProjectStoreError.externalModification }
    }

    static func matchesDirectory(_ descriptor: Int32, named name: String, in parent: Int32) -> Bool {
        var held = stat(), named = stat()
        return fstat(descriptor, &held) == 0 && fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            named.st_mode & S_IFMT == S_IFDIR && held.st_dev == named.st_dev && held.st_ino == named.st_ino
    }

    static func publish(in parent: Int32, name: String, replacing: Bool,
                        beforeRename: () throws -> Void = {},
                        afterRename: (() throws -> Void)? = nil, write: (Int32) throws -> Void) throws {
        let temporary = ".d-\(UUID().uuidString).partial"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw error() }
        func ownsTemporary() -> Bool {
            DFileIO.matchesStagingFile(descriptor, in: parent, name: temporary)
        }
        var renamed = false
        defer {
            if !renamed && ownsTemporary() { _ = unlinkat(parent, temporary, 0) }
            Darwin.close(descriptor)
        }
        try write(descriptor)
        guard fsync(descriptor) == 0 else { throw error() }
        try beforeRename()
        guard ownsTemporary() else { throw ProjectStoreError.externalModification }
        if replacing {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ProjectStoreError.unsafePath(name) }
            guard DFileIO.publish(parent, temporary, parent, name, replacingVerifiedFile: true) else { throw error() }
        } else {
            guard DFileIO.publish(parent, temporary, parent, name) else {
                if errno == EEXIST { throw ProjectStoreError.alreadyExists(name) }
                throw error()
            }
        }
        renamed = true
        try afterRename?()
        guard fsync(parent) == 0 else { throw error() }
    }

    static func publishExport(to destination: URL, parent: Int32,
                              checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?,
                              validate: ((URL) throws -> Void)? = nil,
                              write: (Int32) throws -> Void) throws {
        _ = try components(destination.lastPathComponent)
        // Apple documents this API for atomic safe-save on the destination's volume:
        // https://developer.apple.com/documentation/foundation/filemanager/url(for:in:appropriatefor:create:)
        let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: destination, create: true)
        // Only the OS-created temporary directory is canonicalized. User-selected destination
        // components still go through the unchanged O_NOFOLLOW descriptor walk above.
        guard let resolved = realpath(temporary.path, nil) else { throw error() }
        defer { free(resolved) }
        let location = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let directory = try openDirectory(location)
        defer { Darwin.close(directory) }
        var temporaryInfo = stat(), destinationInfo = stat()
        guard fstat(directory, &temporaryInfo) == 0, fstat(parent, &destinationInfo) == 0 else { throw error() }
        defer {
            // Remove only this operation's empty directory, never recursively delete content
            // whose ownership is unknown. The temporary filename is handled by its own defer.
            if let owner = try? openDirectory(location.deletingLastPathComponent()) {
                var current = stat()
                if fstatat(owner, location.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   current.st_dev == temporaryInfo.st_dev, current.st_ino == temporaryInfo.st_ino {
                    _ = unlinkat(owner, location.lastPathComponent, AT_REMOVEDIR)
                }
                Darwin.close(owner)
            }
        }
        guard temporaryInfo.st_dev == destinationInfo.st_dev else {
            throw ProjectStoreError.io("系统未能提供与导出目标同卷的临时位置，无法安全完成原子导出", presentationCode: "project.failure.sameVolumeExportTemporaryLocationUnavailable")
        }
        let name = "export-\(UUID().uuidString).partial"
        let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error() }
        defer { Darwin.close(descriptor); _ = unlinkat(directory, name, 0) }
        try write(descriptor)
        guard fsync(descriptor) == 0 else { throw error() }
        let temporaryFile = location.appendingPathComponent(name)
        try validate?(temporaryFile)
        try checkpoint?(.contentDurable(temporaryFile))
        try validate?(temporaryFile)
        guard DFileIO.publish(directory, name, parent, destination.lastPathComponent) else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(destination.path) }
            throw error()
        }
        try checkpoint?(.published(destination))
        // After publication no failure path deletes the delivered file. In particular, a
        // disconnected volume during directory synchronization must not trigger a rollback.
        guard fsync(parent) == 0 else {
            throw ProjectStoreError.io("导出文件已发布并保留，但无法确认目标目录已同步：\(String(cString: strerror(errno)))", presentationCode: "project.failure.exportPublishedDirectorySyncUnconfirmed", arguments: DIssue.causeArguments(for: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), name: "cause"))
        }
    }

    static func directoryNames(_ descriptor: Int32) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw error() }
        guard let directory = fdopendir(duplicate) else { Darwin.close(duplicate); throw error() }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw error() }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { result.append(name) }
        }
        return result
    }
}
