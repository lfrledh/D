import Synchronization
import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import Foundation

struct ModelFileIdentity: Codable, Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
    init(_ value: stat) {
        device = Int64(value.st_dev); inode = UInt64(value.st_ino); size = value.st_size
        modifiedSeconds = Int64(value.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        changedSeconds = Int64(value.st_ctimespec.tv_sec); changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
    }
    func sameNode(_ other: Self) -> Bool { device == other.device && inode == other.inode }

    // Only used before an explicit full revalidation after the original volume
    // and root have been established. Not used by execution, deletion or resume.
    func sameVersionAfterRemount(_ other: Self, oldDevice: Int64) -> Bool {
        device == oldDevice && device != other.device && inode == other.inode && size == other.size &&
            modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds &&
            changedSeconds == other.changedSeconds && changedNanoseconds == other.changedNanoseconds
    }
}

/// Only explicitly named paths are inspected. Directory metadata may change when
/// unrelated files are added; the directory node itself must remain the same.
struct ModelRequiredTree: Sendable, Equatable {
    let files: [String: ModelFileIdentity]
    let directories: [String: ModelFileIdentity]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.files == rhs.files && Set(lhs.directories.keys) == Set(rhs.directories.keys) &&
            lhs.directories.allSatisfy { path, identity in
                rhs.directories[path].map { identity.sameNode($0) } == true
            }
    }
}

/// The replacement index may already be visible even when its directory sync fails.
enum ModelAtomicWriteError: Error, Sendable {
    case publishedButUnsynced(ModelLibraryError)
}

/// Immutable descriptor ownership; all operations remain anchored even during directory replacement.
final class ModelDirectory: Sendable {
    let url: URL
    let descriptor: Int32
    let identity: ModelFileIdentity
    private static let readFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    init(_ url: URL) throws {
        self.url = url
        descriptor = try Self.openAbsolute(self.url)
        do { identity = try Self.identity(descriptor, regular: false) }
        catch { Darwin.close(descriptor); throw error }
    }
    private init(url: URL, descriptor: Int32) throws {
        self.url = url; self.descriptor = descriptor
        do { identity = try Self.identity(descriptor, regular: false) }
        catch { Darwin.close(descriptor); throw error }
    }
    deinit { Darwin.close(descriptor) }

    static func parts(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              path.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ModelLibraryError.unsafePath("模型路径不安全：\(path)", presentationCode: "model.failure.unsafeModelPath", arguments: ["path": String(describing: path)])
        }
        return parts
    }

    /// Canonicalize only an explicitly selected/state root, never a child model path.
    /// Foundation standardization aliases /private/var back to symlink /var on macOS.
    static func canonicalURL(_ url: URL) throws -> URL {
        guard url.isFileURL, !url.path.contains("\0") else { throw ModelLibraryError.unsafePath("需要有效本地目录。", presentationCode: "model.failure.localDirectoryRequired") }
        guard let path = realpath(url.path, nil) else { throw accessFailure("解析已授权目录", presentationCode: "model.fileFailure.resolveAuthorizedDirectory") }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    static func openAbsolute(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else {
            throw ModelLibraryError.unsafePath("需要本地绝对目录。", presentationCode: "model.failure.absoluteDirectoryRequired")
        }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ $0 != "." && $0 != ".." }) else { throw ModelLibraryError.unsafePath("目录路径包含非规范分量。", presentationCode: "model.failure.noncanonicalDirectory") }
        var fd = Darwin.open("/", parts.isEmpty ? readFlags : O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw accessFailure("打开文件系统", presentationCode: "model.fileFailure.openFilesystem") }
        for (index, part) in parts.enumerated() {
            let next = Darwin.openat(fd, part, index == parts.count - 1 ? readFlags : O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            let code = errno; Darwin.close(fd)
            guard next >= 0 else { throw accessFailure("打开目录 \(part)", code: code, presentationCode: "model.fileFailure.openDirectory", arguments: ["path": part]) }
            fd = next
        }
        return fd
    }

    func validateLocation() throws {
        let current = try Self.openAbsolute(url)
        defer { Darwin.close(current) }
        guard try identity.sameNode(Self.identity(current, regular: false)) else {
            throw ModelLibraryError.unavailable("模型目录已移动、替换或断开，请重新定位。", presentationCode: "model.failure.modelDirectoryChanged")
        }
    }

    func child(_ path: String, create: Bool = false) throws -> ModelDirectory {
        try validateLocation()
        let fd = try openDirectory(path, create: create)
        return try ModelDirectory(url: url.appendingPathComponent(path, isDirectory: true), descriptor: fd)
    }

    func openDirectory(_ path: String, create: Bool = false) throws -> Int32 {
        var fd = Darwin.dup(descriptor)
        guard fd >= 0 else { throw Self.failure("复制目录引用", presentationCode: "model.fileFailure.duplicateDirectoryReference") }
        do {
            for part in try Self.parts(path) {
                if create, mkdirat(fd, part, 0o700) != 0, errno != EEXIST { throw Self.failure("创建模型目录", presentationCode: "model.fileFailure.createModelDirectory") }
                let next = Darwin.openat(fd, part, Self.readFlags)
                guard next >= 0 else { throw Self.accessFailure("打开模型子目录", presentationCode: "model.fileFailure.openModelSubdirectory") }
                Darwin.close(fd); fd = next
            }
            return fd
        } catch { Darwin.close(fd); throw error }
    }

    func parent(_ path: String, create: Bool = false) throws -> (Int32, String) {
        let parts = try Self.parts(path)
        let fd = parts.count == 1 ? Darwin.dup(descriptor) : try openDirectory(parts.dropLast().joined(separator: "/"), create: create)
        guard fd >= 0 else { throw Self.failure("打开文件父目录", presentationCode: "model.fileFailure.openFileParent") }
        return (fd, parts.last!)
    }

    func openFile(_ path: String, writing: Bool = false, create: Bool = false) throws -> Int32 {
        try validateLocation()
        let (parent, name) = try parent(path, create: create)
        defer { Darwin.close(parent) }
        let flags = (writing ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT | O_EXCL : 0)
        let fd = Darwin.openat(parent, name, flags, 0o600)
        guard fd >= 0 else { throw Self.accessFailure("打开模型文件 \(path)", presentationCode: "model.fileFailure.openModelFile", arguments: ["path": path]) }
        do { _ = try Self.identity(fd, regular: true); return fd }
        catch { Darwin.close(fd); throw error }
    }

    func fileIdentity(_ path: String) throws -> ModelFileIdentity {
        let fd = try openFile(path); defer { Darwin.close(fd) }
        return try Self.identity(fd, regular: true)
    }

    func read(_ path: String, maximum: Int = 16 * 1024 * 1024) throws -> Data {
        let fd = try openFile(path); defer { Darwin.close(fd) }
        let before = try Self.identity(fd, regular: true)
        guard before.size >= 0, before.size <= maximum else { throw ModelLibraryError.integrity("状态文件大小异常。", presentationCode: "model.failure.stateFileSizeInvalid") }
        var result = Data(), buffer = [UInt8](repeating: 0, count: min(max(Int(before.size), 1), 1024 * 1024))
        while result.count < before.size {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, Int(before.size) - result.count)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Self.failure("读取完整文件", presentationCode: "model.fileFailure.readCompleteFile") }
            result.append(contentsOf: buffer.prefix(n))
        }
        guard try Self.identity(fd, regular: true) == before else { throw ModelLibraryError.integrity("读取期间文件发生变化。", presentationCode: "model.failure.fileChangedWhileReading") }
        return result
    }

    func atomicWrite(_ data: Data, to path: String, replace: Bool = true,
                     beforeRename: () throws -> Void = {},
                     afterRename: (@Sendable () throws -> Void)? = nil) throws {
        try validateLocation()
        let (parent, name) = try parent(path, create: true)
        defer { Darwin.close(parent) }
        let temporary = ".write-" + UUID().uuidString
        let fd = Darwin.openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.failure("创建状态临时文件", presentationCode: "model.fileFailure.createTemporaryState") }
        var published = false
        defer {
            if !published && DFileIO.matchesStagingFile(fd, in: parent, name: temporary) {
                _ = unlinkat(parent, temporary, 0)
            }
            Darwin.close(fd)
        }
        try Self.write(data, to: fd)
        guard fsync(fd) == 0 else { throw Self.failure("保存状态文件", presentationCode: "model.fileFailure.saveState") }
        func destinationIdentity() throws -> ModelFileIdentity? {
            var existing = stat()
            if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard existing.st_mode & S_IFMT == S_IFREG, existing.st_nlink == 1 else { throw ModelLibraryError.unsafePath("拒绝替换异常状态文件。", presentationCode: "model.failure.stateReplacementRejected") }
                return ModelFileIdentity(existing)
            } else if errno != ENOENT { throw Self.failure("检查状态文件", presentationCode: "model.fileFailure.inspectState") }
            return nil
        }
        let previous = try replace ? destinationIdentity() : nil
        try validateLocation()
        try beforeRename()
        try validateLocation()
        if replace, try destinationIdentity() != previous {
            throw ModelLibraryError.unsafePath("State destination changed before publication.", presentationCode: "model.failure.stateReplacementRejected")
        }
        guard DFileIO.matchesStagingFile(fd, in: parent, name: temporary) else {
            throw ModelLibraryError.unsafePath("Staged state changed before publication.", presentationCode: "model.failure.stateReplacementRejected")
        }
        guard DFileIO.publish(parent, temporary, parent, name, replacingVerifiedFile: replace && previous != nil) else { throw Self.failure("提交状态文件", presentationCode: "model.fileFailure.commitState") }
        published = true
        do { try afterRename?() }
        catch { throw ModelAtomicWriteError.publishedButUnsynced(.storage("状态文件已替换，但目录同步未确认：\(error.localizedDescription)")) }
        guard fsync(parent) == 0 else {
            throw ModelAtomicWriteError.publishedButUnsynced(Self.failure("状态文件已替换，但目录同步失败", presentationCode: "model.fileFailure.syncPublishedState"))
        }
    }

    /// Inspect only this conversion's private staging tree, never the source or
    /// a library-wide prefix. Races and unexpected trees earn no space credit.
    func allocatedConversionBytes(using policy: any ConversionInspection.Type, stage: String?, on device: Int64) -> UInt64 {
        guard identity.device == device, (try? validateLocation()) != nil else { return 0 }
        guard policy.permitsRoot(stage) else { return 0 }
        var count = 0, total: UInt64 = 0
        var seen = Set<UInt64>()
        func walk(_ fd: Int32, path: [String]) -> Bool {
            guard path.count <= 32 else { return false }
            let cursor = Darwin.openat(fd, ".", Self.readFlags)
            guard cursor >= 0, let stream = fdopendir(cursor) else {
                if cursor >= 0 { Darwin.close(cursor) }
                return false
            }
            defer { closedir(stream) }
            var activeDirectory = false
            while true {
                errno = 0
                guard let entry = readdir(stream) else { return errno == 0 }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                count += 1
                var info = stat()
                guard count < 2048, fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      Int64(info.st_dev) == device else { return false }
                if info.st_mode & S_IFMT == S_IFDIR {
                    switch policy.branch(name, below: path) {
                    case .reject: return false
                    case .exclusive:
                        guard !activeDirectory else { return false }
                        activeDirectory = true
                    case .shared: break
                    }
                    let sub = Darwin.openat(fd, name, Self.readFlags)
                    guard sub >= 0 else { return false }
                    defer { Darwin.close(sub) }
                    var opened = stat()
                    guard fstat(sub, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                          walk(sub, path: path + [name]) else { return false }
                } else {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size >= 0,
                          info.st_blocks >= 0, seen.insert(info.st_ino).inserted else { return false }
                    guard policy.accountsFor(name, below: path) else { continue }
                    let (blocks, overflow) = UInt64(info.st_blocks).multipliedReportingOverflow(by: 512)
                    let (next, wrapped) = total.addingReportingOverflow(min(UInt64(info.st_size), blocks))
                    guard !overflow, !wrapped else { return false }
                    total = next
                }
            }
        }
        if let leaf = stage {
            guard (try? Self.parts(leaf).count) == 1,
                  let stage = try? child(leaf), stage.identity.device == device,
                  walk(stage.descriptor, path: []), (try? stage.validateLocation()) != nil else { return 0 }
        } else if !walk(descriptor, path: []) { return 0 }
        return (try? validateLocation()) != nil ? total : 0
    }

    /// Enumerate only real child directories on this volume. An unreadable
    /// sibling or an alias cannot grant access to a new tree.
    func discoveryChildren() throws -> [String] {
        try validateLocation()
        let cursor = Darwin.openat(descriptor, ".", Self.readFlags)
        guard cursor >= 0, let stream = fdopendir(cursor) else {
            if cursor >= 0 { Darwin.close(cursor) }
            throw Self.failure("枚举模型目录", presentationCode: "model.fileFailure.enumerateModelDirectory")
        }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw Self.failure("枚举模型目录", presentationCode: "model.fileFailure.enumerateModelDirectory") }
                break
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            guard !name.hasPrefix(".") else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFDIR, Int64(info.st_dev) == identity.device else { continue }
            names.append(name)
        }
        return names.sorted()
    }

    func entries(expectedPaths: Set<String>? = nil) throws -> [String: ModelFileIdentity] {
        try validateLocation()
        let allowedDirectories = expectedPaths.map { paths in Set(paths.flatMap { path -> [String] in
            let parts = path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        }) }
        var result: [String: ModelFileIdentity] = [:]
        func walk(_ fd: Int32, prefix: String) throws {
            let cursor = Darwin.openat(fd, ".", Self.readFlags)
            guard cursor >= 0, let stream = fdopendir(cursor) else {
                if cursor >= 0 { Darwin.close(cursor) }; throw Self.failure("枚举模型目录", presentationCode: "model.fileFailure.enumerateModelDirectory")
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else { if errno != 0 { throw Self.failure("枚举模型目录", presentationCode: "model.fileFailure.enumerateModelDirectory") }; break }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let path = prefix + name
                var value = stat()
                guard fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.failure("检查模型条目", presentationCode: "model.fileFailure.inspectModelEntry") }
                if value.st_mode & S_IFMT == S_IFDIR {
                    if let allowedDirectories, !allowedDirectories.contains(path) {
                        throw ModelLibraryError.integrity("模型目录包含清单外目录：\(path)", presentationCode: "model.failure.unlistedModelDirectory", arguments: ["path": String(describing: path)])
                    }
                    let child = Darwin.openat(fd, name, Self.readFlags)
                    guard child >= 0 else { throw Self.failure("打开模型子目录", presentationCode: "model.fileFailure.openModelSubdirectory") }
                    defer { Darwin.close(child) }
                    try walk(child, prefix: path + "/")
                } else if value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1 { result[path] = ModelFileIdentity(value) }
                else { throw ModelLibraryError.unsafePath("模型目录包含符号链接或特殊文件：\(path)", presentationCode: "model.failure.unsupportedModelFile", arguments: ["path": String(describing: path)]) }
            }
        }
        try walk(descriptor, prefix: "")
        return result
    }

    func requiredTree(paths: Set<String>) throws -> ModelRequiredTree {
        try validateLocation()
        var directories = Set<String>()
        for path in paths {
            let parts = try Self.parts(path)
            for count in 1..<parts.count { directories.insert(parts.prefix(count).joined(separator: "/")) }
        }
        var directoryIdentities: [String: ModelFileIdentity] = [:]
        for path in directories.sorted() {
            let fd = try openDirectory(path)
            do { directoryIdentities[path] = try Self.identity(fd, regular: false) }
            catch { Darwin.close(fd); throw error }
            Darwin.close(fd)
        }
        var fileIdentities: [String: ModelFileIdentity] = [:]
        for path in paths.sorted() { fileIdentities[path] = try fileIdentity(path) }
        try validateLocation()
        return ModelRequiredTree(files: fileIdentities, directories: directoryIdentities)
    }

    func verifyRequired(_ files: [ModelFile]) throws -> ModelRequiredTree {
        let paths = Set(files.map(\.path))
        guard paths.count == files.count else { throw ModelLibraryError.integrity("模型必要路径重复。", presentationCode: "model.failure.duplicateRequiredPath") }
        let before = try requiredTree(paths: paths)
        try verifyDigests(files, before: before.files)
        guard try requiredTree(paths: paths) == before else {
            throw ModelLibraryError.integrity("模型必要目录或文件在校验期间发生变化。", presentationCode: "model.failure.requiredFilesChangedDuringValidation")
        }
        return before
    }

    /// Copy only catalog paths into a fresh private stage. The callback records
    /// identities before and after writes so cancellation cleanup never guesses.
    func copyRequired(_ files: [ModelFile], from source: ModelDirectory, expected: ModelRequiredTree,
                      progress: @Sendable (String, UInt64, ModelFileIdentity) async throws -> Void) async throws {
        guard try source.requiredTree(paths: Set(files.map(\.path))) == expected else {
            throw ModelLibraryError.integrity("复制前原始模型必要文件已改变。", presentationCode: "model.failure.sourceChangedBeforeCopy")
        }
        var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var total: UInt64 = 0
        for file in files {
            try Task.checkCancellation()
            let input = try source.openFile(file.path)
            defer { Darwin.close(input) }
            guard try Self.identity(input, regular: true) == expected.files[file.path] else {
                throw ModelLibraryError.integrity("复制时原始文件已改变：\(file.path)", presentationCode: "model.failure.sourceFileChangedDuringCopy", arguments: ["path": String(describing: file.path)])
            }
            let output = try openFile(file.path, writing: true, create: true)
            defer { Darwin.close(output) }
            let created = try Self.identity(output, regular: true)
            try await progress(file.path, total, created)
            var remaining = file.size
            while remaining > 0 {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(input, $0.baseAddress, min($0.count, Int(remaining)))
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.failure("读取原始模型文件", presentationCode: "model.fileFailure.readSourceModelFile") }
                try Self.write(Data(buffer.prefix(count)), to: output)
                remaining -= UInt64(count); total += UInt64(count)
                let current = try Self.identity(output, regular: true)
                guard current.sameNode(created) else { throw ModelLibraryError.integrity("复制目标已被替换。", presentationCode: "model.failure.copyDestinationReplaced") }
                try await progress(file.path, total, current)
            }
            guard fsync(output) == 0, try Self.identity(input, regular: true) == expected.files[file.path] else {
                throw ModelLibraryError.integrity("复制期间原始文件改变或目标保存失败：\(file.path)", presentationCode: "model.failure.copySourceOrSaveFailed", arguments: ["path": String(describing: file.path)])
            }
        }
        guard try source.requiredTree(paths: Set(files.map(\.path))) == expected else {
            throw ModelLibraryError.integrity("复制期间原始模型必要文件已改变。", presentationCode: "model.failure.requiredSourceChangedDuringCopy")
        }
        // File fsync does not persist the directory entries naming those files.
        // Flush known children before their parents while this is still a private
        // stage, so an error cannot publish an installed index entry.
        let copied = try requiredTree(paths: Set(files.map(\.path)))
        for path in copied.directories.keys.sorted(by: {
            let left = $0.split(separator: "/").count, right = $1.split(separator: "/").count
            return left == right ? $0 < $1 : left > right
        }) {
            let directory = try openDirectory(path)
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else { throw Self.failure("同步复制模型子目录", presentationCode: "model.fileFailure.syncCopiedSubdirectory") }
        }
        guard fsync(descriptor) == 0 else { throw Self.failure("同步复制模型内容目录", presentationCode: "model.fileFailure.syncCopiedContents") }
    }

    func verify(_ files: [ModelFile]) throws -> [String: ModelFileIdentity] {
        let expected = Set(files.map(\.path))
        let before = try entries(expectedPaths: expected)
        guard Set(before.keys) == expected else { throw ModelLibraryError.integrity("模型目录包含清单外文件，或缺少必要文件。", presentationCode: "model.failure.modelClosureMismatch") }
        try verifyDigests(files, before: before)
        guard try entries(expectedPaths: expected) == before else { throw ModelLibraryError.integrity("模型目录在校验期间发生变化。", presentationCode: "model.failure.modelDirectoryChangedDuringValidation") }
        return before
    }

    private func verifyDigests(_ files: [ModelFile], before: [String: ModelFileIdentity]) throws {
        for file in files {
            try Task.checkCancellation()
            let fd = try openFile(file.path); defer { Darwin.close(fd) }
            let initial = try Self.identity(fd, regular: true)
            guard initial.size >= 0, UInt64(initial.size) == file.size, initial == before[file.path] else {
                throw ModelLibraryError.integrity("模型文件大小或身份不符：\(file.path)", presentationCode: "model.failure.modelFileIdentityMismatch", arguments: ["path": String(describing: file.path)])
            }
            var sha256 = SHA256(), gitBlob = Insecure.SHA1()
            if file.digestAlgorithm == .gitBlobSHA1 {
                gitBlob.update(data: Data("blob \(file.size)\0".utf8))
            }
            var remaining = file.size, buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while remaining > 0 {
                try Task.checkCancellation()
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, Int(min(remaining, 1024 * 1024)))) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Self.failure("读取模型进行校验", presentationCode: "model.fileFailure.readModelForVerification") }
                let block = Data(buffer.prefix(n))
                if file.digestAlgorithm == .sha256 { sha256.update(data: block) }
                else { gitBlob.update(data: block) }
                remaining -= UInt64(n)
            }
            let digest: String = file.digestAlgorithm == .sha256
                ? DChecksum.hex(sha256.finalize())
                : DChecksum.hex(gitBlob.finalize())
            guard digest == file.sha256.lowercased(),
                  try Self.identity(fd, regular: true) == initial else {
                throw ModelLibraryError.integrity("\(file.digestAlgorithm == .sha256 ? "SHA-256" : "Git blob SHA-1") 校验失败或文件发生变化：\(file.path)", presentationCode: "model.failure.modelDigestMismatch", arguments: ["algorithm": String(describing: file.digestAlgorithm == .sha256 ? "SHA-256" : "Git blob SHA-1"), "path": String(describing: file.path)])
            }
        }
    }

    func removeCreatedEmptyFile(_ path: String, expected: ModelFileIdentity) throws {
        guard expected.size == 0, try fileIdentity(path) == expected else {
            throw ModelLibraryError.unsafePath("新建断点文件已改变，未删除。", presentationCode: "model.failure.newPartialFileChanged")
        }
        let (parent, name) = try parent(path); defer { Darwin.close(parent) }
        guard unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else { throw Self.failure("回退未保存的空断点文件", presentationCode: "model.fileFailure.rollbackEmptyPartialFile") }
    }

    func removeKnownFiles(_ known: [String: ModelFileIdentity]) throws {
        let actual = try entries(expectedPaths: Set(known.keys))
        guard actual == known else { throw ModelLibraryError.unsafePath("目录含有未知或已改变的文件，未删除任何内容。", presentationCode: "model.failure.unknownFilesRetained") }
        for (path, identity) in known {
            let (parent, name) = try parent(path); defer { Darwin.close(parent) }
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  ModelFileIdentity(current) == identity, current.st_mode & S_IFMT == S_IFREG else {
                throw ModelLibraryError.unsafePath("删除前文件发生变化，已停止。", presentationCode: "model.failure.fileChangedBeforeDeletion")
            }
            guard unlinkat(parent, name, 0) == 0 else { throw Self.failure("移除已确认的模型文件", presentationCode: "model.fileFailure.removeVerifiedModelFile") }
        }
        let directories = Set(known.keys.flatMap { path -> [String] in
            let p = path.split(separator: "/"); return (1..<p.count).map { p.prefix($0).joined(separator: "/") }
        }).sorted { $0.count > $1.count }
        for path in directories {
            let (parent, name) = try parent(path); defer { Darwin.close(parent) }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Self.failure("移除空模型子目录", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory") }
        }
        guard fsync(descriptor) == 0 else { throw Self.failure("保存模型目录更改", presentationCode: "model.fileFailure.saveModelDirectoryChanges") }
    }

    /// Resume a previously persisted deletion intent. Missing owned leaves are
    /// expected; any new, substituted or linked entry still rejects the operation.
    func removeRemainingKnownFiles(_ known: [String: ModelFileIdentity], beforeUnlink: (String) throws -> Void = { _ in }) throws {
        let actual = try entries(expectedPaths: Set(known.keys))
        guard actual.allSatisfy({ known[$0.key] == $0.value }) else {
            throw ModelLibraryError.unsafePath("删除目录含有未知或已改变的文件。", presentationCode: "model.failure.deletionDirectoryChanged")
        }
        for path in actual.keys.sorted() {
            try beforeUnlink(path)
            let (parent, name) = try parent(path); defer { Darwin.close(parent) }
            guard try fileIdentity(path) == actual[path] else { throw ModelLibraryError.unsafePath("删除前文件身份改变。", presentationCode: "model.failure.deletionIdentityChanged") }
            guard unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else { throw Self.failure("移除已确认文件", presentationCode: "model.fileFailure.removeVerifiedFile") }
        }
        let directories = Set(known.keys.flatMap { path -> [String] in
            let parts = path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        }).sorted { $0.count > $1.count }
        for path in directories {
            // An earlier attempt may already have removed this empty parent.
            var value = stat()
            if fstatat(descriptor, path, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Self.failure("检查删除目录", presentationCode: "model.fileFailure.inspectDeletionDirectory") }; continue
            }
            let (parent, name) = try parent(path); defer { Darwin.close(parent) }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0, fsync(parent) == 0 else { throw Self.failure("移除空目录", presentationCode: "model.fileFailure.removeEmptyDirectory") }
        }
        try validateLocation()
        guard fsync(descriptor) == 0 else { throw Self.failure("保存删除结果", presentationCode: "model.fileFailure.saveDeletionResult") }
    }

    /// Check every reachable leaf before attachment retirement starts. The deletion
    /// loop also checks the current leaf again against changes during retirement.
    func requireAttachmentLeafRemoval(_ path: String, expected: ModelFileIdentity) throws {
        let fd = try openFile(path); defer { Darwin.close(fd) }
        guard try Self.identity(fd, regular: true) == expected else {
            throw ModelLibraryError.unsafePath("Prepared file identity changed.", presentationCode: "model.failure.deletionIdentityChanged")
        }
        try Self.requireAttachmentEntryChange(fd, permissions: [ACL_DELETE], code: "model.fileFailure.removeVerifiedFile")
    }

    static func requireAttachmentEntryChange(_ fd: Int32, permissions: [acl_perm_t], code: String) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure("Inspect attachment retirement permissions", presentationCode: code) }
        let restricted = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK)
        guard info.st_flags & restricted == 0 else {
            throw failure("attachment retirement entry is protected", code: EPERM, presentationCode: code)
        }
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT || errno == EOPNOTSUPP || errno == ENOTSUP else { throw failure("Inspect attachment retirement ACL", presentationCode: code) }
            return
        }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var cursor = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, cursor, &entry) == 0, let entry {
            cursor = Int32(ACL_NEXT_ENTRY.rawValue)
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else { throw failure("Inspect attachment retirement ACL entry", presentationCode: code) }
            guard tag == ACL_EXTENDED_DENY else { continue }
            var rights: acl_permset_t?
            guard acl_get_permset(entry, &rights) == 0, let rights else { throw failure("Inspect attachment retirement ACL permissions", presentationCode: code) }
            for permission in permissions {
                let denied = acl_get_perm_np(rights, permission)
                guard denied == 0 else {
                    throw failure("attachment retirement ACL does not establish deletion access", code: denied == 1 ? EACCES : errno, presentationCode: code)
                }
            }
        }
        guard errno == EINVAL else { throw failure("Read attachment retirement ACL", presentationCode: code) }
    }

    static func identity(_ fd: Int32, regular: Bool) throws -> ModelFileIdentity {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw accessFailure("检查文件类型", presentationCode: "model.fileFailure.inspectFileType") }
        guard value.st_mode & S_IFMT == (regular ? S_IFREG : S_IFDIR),
              !regular || value.st_nlink == 1 else {
            throw ModelLibraryError.unsafePath("模型文件类型或硬链接不符合要求。", presentationCode: "model.failure.modelFileTypeInvalid")
        }
        return ModelFileIdentity(value)
    }
    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            try DFileIO.writeAll(bytes, to: fd) { _ in failure("写入文件，请检查磁盘空间", presentationCode: "model.fileFailure.writeFileCheckSpace") }
        }
    }
    static func failure(_ action: String, code: Int32 = errno, presentationCode: String? = nil, arguments: [String: String] = [:]) -> ModelLibraryError {
        var values = arguments; values["systemCode"] = String(code)
        return .storage("\(action)：\(String(cString: strerror(code)))", presentationCode: presentationCode, arguments: values)
    }
    private static func accessFailure(_ action: String, code: Int32 = errno, presentationCode: String? = nil, arguments: [String: String] = [:]) -> ModelLibraryError {
        var values = arguments; values["systemCode"] = String(code)
        return .fileAccess(reason: "\(action)：\(String(cString: strerror(code)))", code: code, presentationCode: presentationCode, arguments: values)
    }
}

/// Budget and stage are sampled together. The directory walk runs without
/// holding the mutex. Stale samples cannot credit another converter.
final class ConversionReservation: Sendable {
    private struct Stage: Sendable {
        let identity = UUID()
        let owner: ModelDirectory
        let leaf: String?
        let accounting: any ConversionInspection.Type
    }
    private let state = Mutex<(remaining: UInt64, stage: Stage?)>((0, nil))
    var remaining: UInt64 {
        get { state.withLock { $0.remaining } }
        set { state.withLock { $0.remaining = newValue } }
    }

    func track(_ owner: ModelDirectory, leaf: String?, using accounting: any ConversionInspection.Type) {
        state.withLock { $0.stage = Stage(owner: owner, leaf: leaf, accounting: accounting) }
    }

    func stopTracking() { state.withLock { $0.stage = nil } }
    func didWrite(_ bytes: UInt64) { state.withLock { $0.remaining -= min($0.remaining, bytes) } }

    func pending(on device: Int64?) -> UInt64 {
        let snapshot = state.withLock { $0 }
        guard snapshot.remaining > 0, let device, let stage = snapshot.stage else { return snapshot.remaining }
        let allocated = stage.owner.allocatedConversionBytes(using: stage.accounting, stage: stage.leaf, on: device)
        return state.withLock { current in
            guard let active = current.stage, active.identity == stage.identity else { return current.remaining }
            return current.remaining - min(current.remaining, allocated)
        }
    }
}
