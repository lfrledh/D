import DCore
import Darwin
import DInference
import Foundation

package enum AudioFileSystem {
    package static func directoryIdentity(_ url: URL, label: String) throws -> Identity {
        let descriptor = try openDirectory(url, label: label)
        defer { Darwin.close(descriptor) }
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0 else {
            throw InferenceFailure.invalidRequest("Cannot inspect \(label).")
        }
        return Identity(value)
    }

    package struct Identity: Sendable, Equatable {
        package let device: Int64
        package let inode: UInt64
        package let mode: UInt32
        package let size: Int64
        package let modifiedSeconds: Int64
        package let modifiedNanoseconds: Int64
        package let changedSeconds: Int64
        package let changedNanoseconds: Int64

        package init(_ value: stat) {
            device = Int64(value.st_dev)
            inode = UInt64(value.st_ino)
            mode = UInt32(value.st_mode)
            size = Int64(value.st_size)
            modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
            changedSeconds = Int64(value.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
        }
    }

    package static func absoluteLocal(_ url: URL, label: String) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0"),
              !url.pathComponents.contains(".."),
              url.host == nil || url.host == "" || url.host == "localhost" else {
            throw InferenceFailure.invalidRequest("\(label) must be an absolute local path.")
        }
        return url.standardizedFileURL
    }

    package static func validateDirectory(_ url: URL, label: String) throws {
        let descriptor = try openDirectory(url, label: label)
        Darwin.close(descriptor)
    }

    package static func openDirectory(_ url: URL, label: String) throws -> Int32 {
        let path = try absoluteLocal(url, label: label).path
        let components = path.split(separator: "/").map(String.init)
        let traversalFlags = O_SEARCH | O_NOFOLLOW | O_CLOEXEC
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        var descriptor = Darwin.open("/", components.isEmpty ? directoryFlags : traversalFlags)
        guard descriptor >= 0 else { throw invalidFile("Cannot open filesystem root for \(label)") }
        for (index, component) in components.enumerated() {
            let next = Darwin.openat(descriptor, component,
                                     index == components.count - 1 ? directoryFlags : traversalFlags)
            Darwin.close(descriptor)
            guard next >= 0 else {
                throw invalidFile("Cannot open \(label) component \(component); symbolic links are not allowed")
            }
            descriptor = next
        }
        return descriptor
    }

    package static func regularFile(_ url: URL, label: String, maximumBytes: UInt64?) throws -> Identity {
        let (descriptor, identity) = try openRegularFile(url, label: label)
        defer { Darwin.close(descriptor) }
        if let maximumBytes {
            guard identity.size >= 0, UInt64(identity.size) <= maximumBytes else {
                throw InferenceFailure.invalidRequest("\(label) exceeds its bounded size.")
            }
        }
        return identity
    }

    package static func readRegularFile(_ url: URL, label: String, maximumBytes: UInt64) throws -> (Data, Identity) {
        let (descriptor, before) = try openRegularFile(url, label: label)
        defer { Darwin.close(descriptor) }
        guard before.size >= 0, UInt64(before.size) <= maximumBytes else {
            throw InferenceFailure.invalidRequest("\(label) exceeds its bounded size.")
        }
        var data = Data()
        data.reserveCapacity(Int(before.size))
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while data.count < Int(before.size) {
            try Task.checkCancellation()
            let requested = min(buffer.count, Int(before.size) - data.count)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, requested) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw invalidFile("Cannot read complete \(label)") }
            data.append(contentsOf: buffer.prefix(count))
        }
        var extra: UInt8 = 0
        var trailing: Int
        repeat { trailing = Darwin.read(descriptor, &extra, 1) } while trailing < 0 && errno == EINTR
        guard trailing == 0 else { throw InferenceFailure.invalidRequest("\(label) grew while being read.") }
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0, Identity(value) == before else {
            throw InferenceFailure.invalidRequest("\(label) changed while being read.")
        }
        return (data, before)
    }

    package static func writeExclusive(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else { throw backendFile("Cannot create \(url.lastPathComponent)") }
        defer { Darwin.close(descriptor) }
        try data.withUnsafeBytes { bytes in
            try DFileIO.writeAll(bytes, to: descriptor) { _ in backendFile("Cannot write \(url.lastPathComponent)") }
        }
        guard Darwin.fsync(descriptor) == 0 else { throw backendFile("Cannot flush \(url.lastPathComponent)") }
    }

    package static func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
        let a = lhs.standardizedFileURL.path
        let b = rhs.standardizedFileURL.path
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    package static func contains(_ directory: URL, _ item: URL) -> Bool {
        let parent = directory.standardizedFileURL.path
        let child = item.standardizedFileURL.path
        return child == parent || child.hasPrefix(parent + "/")
    }

    package static func openRegularFile(_ url: URL, label: String) throws -> (Int32, Identity) {
        let path = try absoluteLocal(url, label: label).path
        let components = path.split(separator: "/").map(String.init)
        guard let filename = components.last else {
            throw InferenceFailure.invalidRequest("\(label) must name a regular file.")
        }
        let parentURL = URL(fileURLWithPath: "/" + components.dropLast().joined(separator: "/"), isDirectory: true)
        let parent = try openDirectory(parentURL, label: "parent of \(label)")
        defer { Darwin.close(parent) }
        let descriptor = Darwin.openat(parent, filename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw invalidFile("Cannot open \(label)") }
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0, value.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw InferenceFailure.invalidRequest("\(label) must be a regular nonsymlink file.")
        }
        return (descriptor, Identity(value))
    }

    package static func invalidFile(_ action: String) -> InferenceFailure {
        .invalidRequest("\(action): \(String(cString: strerror(errno)))")
    }

    private static func backendFile(_ action: String) -> InferenceFailure {
        .backendFailed("\(action): \(String(cString: strerror(errno)))")
    }
}
