import Foundation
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
        return DChecksum.sha256(Data(key.joined(separator: ":").utf8))
    }
}
