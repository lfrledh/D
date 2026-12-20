import Foundation
import CryptoKit
import Darwin

/// Opaque local directory identity. A display label or a saved path cannot
/// authorize a write. Compare against the actual opened descriptor as well.
enum WorkflowDirectoryIdentity {
    static func read(_ directory: URL, descriptor: Int32? = nil) throws -> String {
        let values = try directory.resourceValues(forKeys: [.volumeUUIDStringKey, .isDirectoryKey, .isSymbolicLinkKey])
        var info = stat()
        guard let uuid = values.volumeUUIDString, values.isSymbolicLink == false, values.isDirectory == true,
              lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw ProjectStoreError.externalModification
        }
        if let descriptor {
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                throw ProjectStoreError.externalModification
            }
        }
        let key = [uuid, String(info.st_ino), String(info.st_birthtimespec.tv_sec), String(info.st_birthtimespec.tv_nsec)]
        return SHA256.hash(data: Data(key.joined(separator: ":").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Balanced security-scoped access retained for an entire project/model session.
/// Bookmark resolution and filesystem checks run away from the UI actor.
actor LocationAccess {
    private var scopes: [UUID: URL] = [:]

    struct Lease: Sendable {
        let id: UUID
        let url: URL
        let bookmark: Data
    }

    func acquire(selected url: URL) throws -> Lease {
        let active = url.startAccessingSecurityScopedResource()
        do {
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            let values = try canonical.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey])
            guard values.isDirectory == true, values.volumeIsLocal != false else {
                throw AccessError.unavailable
            }
            // Keep the selected URL's grant, even if its canonical path differs.
            let bookmark = try url.bookmarkData(options: [.withSecurityScope],
                                                includingResourceValuesForKeys: [.volumeUUIDStringKey], relativeTo: nil)
            let id = UUID()
            if active { scopes[id] = url }
            return Lease(id: id, url: canonical, bookmark: bookmark)
        } catch {
            if active { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func restore(_ bookmark: Data, requireCurrent: Bool = false, withoutMounting: Bool = false) throws -> Lease {
        var stale = false
        var options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        if withoutMounting { options.insert(.withoutMounting) }
        let url = try URL(resolvingBookmarkData: bookmark, options: options,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if requireCurrent && stale { throw AccessError.unavailable }
        // Recreating the bookmark refreshes stale grants while holding access.
        return try acquire(selected: url)
    }

    /// Only inspect names within a remembered, still-identical directory. Never
    /// follow a child link or create a reservation in the user's directory.
    func suggestExport(_ filename: String, bookmark: Data, identity: String) -> ProjectSession.ExportSuggestion {
        typealias Result = ProjectSession.ExportSuggestion
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.utf8.contains(0) else { return .init(.invalidName) }
        do {
            let lease = try restore(bookmark, requireCurrent: true, withoutMounting: true)
            defer { release(lease) }
            let fd = open(lease.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return .init(.unreadable) }
            defer { Darwin.close(fd) }
            guard try WorkflowDirectoryIdentity.read(lease.url, descriptor: fd) == identity else {
                return .init(.differentDirectory)
            }
            guard WorkflowServices.canPublishExport(to: lease.url) else { return .init(.notWritable) }
            var info = stat()
            for n in 1...256 {
                guard !Task.isCancelled else { return .init(.stale) }
                let candidate = n == 1 ? filename : Result.numberedCopy(filename, number: n)
                if fstatat(fd, candidate, &info, AT_SYMLINK_NOFOLLOW) == 0 { continue }
                guard errno == ENOENT else { return .init(.unreadable) }
                guard try WorkflowDirectoryIdentity.read(lease.url, descriptor: fd) == identity else {
                    return .init(.differentDirectory)
                }
                return .init(.available, directory: lease.url, filename: candidate, originalExists: n > 1, ordinal: n)
            }
            return .init(.exhausted, originalExists: true)
        } catch { return .init(.unreadable) }
    }

    func matches(_ bookmark: Data, canonicalURL: URL) -> Bool {
        var stale = false
        guard let old = try? URL(resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil,
            bookmarkDataIsStale: &stale) else { return false }
        return old.standardizedFileURL.resolvingSymlinksInPath().path == canonicalURL.path
    }

    func volumeMissing(for bookmark: Data) -> Bool {
        guard let uuid = NSURL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: bookmark)?[.volumeUUIDStringKey] as? String,
              let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey]) else { return false }
        let known = volumes.compactMap { try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
        return known.count == volumes.count && !known.contains(uuid)
    }

    func release(_ lease: Lease?) {
        guard let lease, let url = scopes.removeValue(forKey: lease.id) else { return }
        url.stopAccessingSecurityScopedResource()
    }

    enum AccessError: LocalizedError {
        case unavailable
        var errorDescription: String? { "此位置无法访问。请连接原来的外置磁盘，或重新选择本地文件夹以授予访问权。" }
    }
}
