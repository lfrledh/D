import Darwin
import Foundation

extension LocationAccess {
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
}
