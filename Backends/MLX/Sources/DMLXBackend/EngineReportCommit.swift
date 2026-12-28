import DCore
import Darwin
import DInference
import Foundation

/// Commits an already validated private-access report without granting the child any
/// additional path. All operations are anchored to the existing, no-follow job descriptor.
package enum EngineReportCommit {
    package static let pendingName = "pending-result.json"
    package static let finalName = "result.json"

    package static func observedURL(job: URL, accessConfigured: Bool) -> URL {
        job.appendingPathComponent(accessConfigured ? pendingName : finalName)
    }

    package static func captureJobIdentity(_ job: URL) throws -> AudioFileSystem.Identity {
        let descriptor = try AudioFileSystem.openDirectory(
            job, label: "engine job directory")
        defer { Darwin.close(descriptor) }
        return try directoryIdentity(descriptor, context: "Capture engine job directory")
    }

    package static func promotePending(
        in job: URL,
        expectedJobIdentity: AudioFileSystem.Identity,
        expectedData: Data,
        expectedIdentity: AudioFileSystem.Identity
    ) throws -> URL {
        let jobDescriptor = try AudioFileSystem.openDirectory(
            job, label: "engine job directory")
        defer { Darwin.close(jobDescriptor) }
        try validateJobPath(
            job, anchoredDescriptor: jobDescriptor, expected: expectedJobIdentity)

        try validateFile(
            named: pendingName, in: jobDescriptor, expectedData: expectedData,
            expectedIdentity: expectedIdentity, requireFullIdentity: true,
            checkCancellation: true)

        var destination = stat()
        guard Darwin.fstatat(
            jobDescriptor, finalName, &destination, AT_SYMLINK_NOFOLLOW) != 0 else {
            throw InferenceFailure.backendFailed(
                "engine result promotion refuses to overwrite an existing result.json.")
        }
        guard errno == ENOENT else {
            throw ioFailure("Inspect engine result promotion destination")
        }

        var currentPending = stat()
        guard Darwin.fstatat(
            jobDescriptor, pendingName, &currentPending, AT_SYMLINK_NOFOLLOW) == 0,
              currentPending.st_mode & S_IFMT == S_IFREG,
              AudioFileSystem.Identity(currentPending) == expectedIdentity else {
            throw InferenceFailure.backendFailed(
                "engine pending result changed immediately before promotion.")
        }

        try validateJobPath(
            job, anchoredDescriptor: jobDescriptor, expected: expectedJobIdentity)
        try Task.checkCancellation()
        guard DFileIO.publish(jobDescriptor, pendingName, jobDescriptor, finalName) else {
            throw ioFailure("Promote engine pending result without overwriting")
        }
        do {
            guard Darwin.fsync(jobDescriptor) == 0 else {
                throw ioFailure("Flush engine result promotion")
            }
            try validateFile(
                named: finalName, in: jobDescriptor, expectedData: expectedData,
                expectedIdentity: expectedIdentity, requireFullIdentity: false,
                checkCancellation: false)
            try validateJobPath(
                job, anchoredDescriptor: jobDescriptor, expected: expectedJobIdentity)
        } catch {
            // The rename is the commit point. Never delete or replace a committed result
            // merely because durability/readback verification subsequently failed.
            throw InferenceFailure.backendFailed(
                "engine result was promoted but final verification failed; the file was preserved: "
                + error.localizedDescription)
        }
        return job.appendingPathComponent(finalName)
    }

    private static func validateJobPath(
        _ job: URL,
        anchoredDescriptor: Int32,
        expected: AudioFileSystem.Identity
    ) throws {
        let anchored = try directoryIdentity(
            anchoredDescriptor, context: "Inspect anchored engine job directory")
        guard sameStableDirectory(anchored, expected) else {
            throw InferenceFailure.backendFailed(
                "Anchored engine job directory does not match its admitted identity.")
        }
        let freshDescriptor = try AudioFileSystem.openDirectory(
            job, label: "engine job directory identity recheck")
        defer { Darwin.close(freshDescriptor) }
        let fresh = try directoryIdentity(
            freshDescriptor, context: "Recheck engine job directory path")
        guard sameStableDirectory(fresh, expected),
              sameStableDirectory(fresh, anchored) else {
            throw InferenceFailure.backendFailed(
                "engine job path no longer names the admitted directory.")
        }
    }

    private static func directoryIdentity(
        _ descriptor: Int32,
        context: String
    ) throws -> AudioFileSystem.Identity {
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0,
              value.st_mode & S_IFMT == S_IFDIR else {
            throw ioFailure(context)
        }
        return AudioFileSystem.Identity(value)
    }

    private static func sameStableDirectory(
        _ lhs: AudioFileSystem.Identity,
        _ rhs: AudioFileSystem.Identity
    ) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode
            && lhs.mode == rhs.mode && lhs.mode & UInt32(S_IFMT) == UInt32(S_IFDIR)
            && rhs.mode & UInt32(S_IFMT) == UInt32(S_IFDIR)
    }

    private static func validateFile(
        named name: String,
        in directory: Int32,
        expectedData: Data,
        expectedIdentity: AudioFileSystem.Identity,
        requireFullIdentity: Bool,
        checkCancellation: Bool
    ) throws {
        let descriptor = Darwin.openat(
            directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioFailure("Open engine \(name)") }
        defer { Darwin.close(descriptor) }

        var beforeValue = stat()
        guard Darwin.fstat(descriptor, &beforeValue) == 0,
              beforeValue.st_mode & S_IFMT == S_IFREG,
              beforeValue.st_size >= 0,
              UInt64(beforeValue.st_size) == UInt64(expectedData.count) else {
            throw InferenceFailure.backendFailed(
                "engine \(name) is not the expected bounded regular file.")
        }
        let before = AudioFileSystem.Identity(beforeValue)
        if requireFullIdentity {
            guard before == expectedIdentity else {
                throw InferenceFailure.backendFailed(
                    "engine pending result changed before promotion.")
            }
        } else {
            guard before.device == expectedIdentity.device,
                  before.inode == expectedIdentity.inode else {
                throw InferenceFailure.backendFailed(
                    "engine promoted result does not retain the pending file identity.")
            }
        }

        var data = Data()
        data.reserveCapacity(expectedData.count)
        var buffer = [UInt8](repeating: 0, count: min(max(expectedData.count, 1), 64 * 1024))
        while data.count < expectedData.count {
            if checkCancellation { try Task.checkCancellation() }
            let requested = min(buffer.count, expectedData.count - data.count)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, requested)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw ioFailure("Read complete engine \(name)") }
            data.append(contentsOf: buffer.prefix(count))
        }
        var extra: UInt8 = 0
        var trailing: Int
        repeat { trailing = Darwin.read(descriptor, &extra, 1) }
        while trailing < 0 && errno == EINTR
        guard trailing == 0 else {
            throw InferenceFailure.backendFailed("engine \(name) grew while being verified.")
        }
        var afterValue = stat()
        guard Darwin.fstat(descriptor, &afterValue) == 0,
              AudioFileSystem.Identity(afterValue) == before,
              data == expectedData else {
            throw InferenceFailure.backendFailed(
                "engine \(name) identity or content changed during verification.")
        }
    }

    private static func ioFailure(_ action: String) -> InferenceFailure {
        .backendFailed("\(action): \(String(cString: strerror(errno)))")
    }
}
