import DCore
import Darwin
import Dispatch
import DInference
import Foundation

/// An owned, trusted bundled tool and the processes it starts in its inherited process group.
/// The caller must keep its execution lease when `fullyDrained` is false.
struct OwnedEngineProcess: Sendable {
    struct Channel: Sendable {
        let input: Data
        let accept: @Sendable (Data) -> Bool
    }
    let channel: Channel?
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let currentDirectory: URL
    let timeoutSeconds: Double
    let cancellationGraceSeconds: Double

    init(executable: URL, arguments: [String], environment: [String: String],
         currentDirectory: URL, timeoutSeconds: Double, cancellationGraceSeconds: Double, channel: Channel? = nil) {
        self.channel = channel
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.timeoutSeconds = timeoutSeconds
        self.cancellationGraceSeconds = cancellationGraceSeconds
    }

    /// Only the monitor owns the file descriptor. A slow UI must never stop
    /// pipe draining, waitpid or cancellation of the process group.
    func reporting(directory: Int32, steps: Int,
                   emit: @escaping @Sendable (InferenceOutput) async throws -> Void
    ) async throws -> (OwnedEngineProcessResult, (any Error)?) {
        let (events, sink) = AsyncStream<InferenceOutput>.makeStream(bufferingPolicy: .bufferingNewest(1024))
        let transport = Task {
            defer { sink.finish() }
            return try await run(progress: .init(directory: directory, total: steps, sink: sink))
        }
        return try await withTaskCancellationHandler {
            var emissionFailure: (any Error)?
            do {
                for await event in events {
                    try Task.checkCancellation()
                    try await emit(event)
                }
            } catch {
                emissionFailure = error
                transport.cancel()
            }
            // Even when emit throws, the owner must receive the terminal drain
            // status and perform input rechecks before propagating the error.
            return (try await transport.value, emissionFailure)
        } onCancel: { transport.cancel() }
    }

    func run(progress: ExternalVideoProgress? = nil) async throws -> OwnedEngineProcessResult {
        if Task.isCancelled { return Self.preCancelled }
        let cancellation = ExternalVideoCancellation()
        // This queue owns spawn, both pipe reads, waitpid, signals and the final group probe.
        // No blocking operation runs on a Swift cooperative executor; no detached timer can
        // signal a PID after this invocation has finished.
        let queue = DispatchQueue(label: "com.d.engine.owned-process.\(UUID().uuidString)", qos: .userInitiated)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do { continuation.resume(returning: try self.execute(cancellation: cancellation, progress: progress)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static var preCancelled: OwnedEngineProcessResult {
        .init(reason: .cancelled, exitCode: nil, processID: nil, fullyDrained: true,
              stdoutTail: "", stderrTail: "")
    }

    private func execute(cancellation: ExternalVideoCancellation, progress: ExternalVideoProgress?) throws -> OwnedEngineProcessResult {
        if cancellation.isCancelled { return Self.preCancelled }
        try validate()
        if cancellation.isCancelled { return Self.preCancelled }

        var stdout = try Self.makePipe()
        defer { stdout.close() }
        if cancellation.isCancelled { return Self.preCancelled }
        var stderr = try Self.makePipe()
        defer { stderr.close() }
        if cancellation.isCancelled { return Self.preCancelled }

        var actions: posix_spawn_file_actions_t?
        try Self.check(posix_spawn_file_actions_init(&actions), "initialize spawn file actions")
        defer { _ = posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes), "initialize spawn attributes")
        defer { _ = posix_spawnattr_destroy(&attributes) }

        try currentDirectory.path.withCString { path in
            try Self.check(posix_spawn_file_actions_addchdir_np(&actions, path), "set child directory")
        }
        // A regular, unlinked request file avoids argv exposure and stdin pipe deadlocks.
        let requestFile = channel == nil ? nil : tmpfile()
        defer { if let requestFile { fclose(requestFile) } }
        if let channel {
            guard let requestFile else { throw Self.error(errno, "create request") }
            let descriptor = fileno(requestFile)
            guard descriptor > STDERR_FILENO, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw Self.error(errno, "prepare descriptor")
            }
            try channel.input.withUnsafeBytes { buffer in
                try DFileIO.writeAll(buffer, to: descriptor, chunkSize: 65536, checkpoint: {
                    if cancellation.isCancelled { throw CancellationError() }
                }, failure: { _ in Self.error(errno, "write request") })
            }
            guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw Self.error(errno, "rewind request") }
            try Self.check(posix_spawn_file_actions_adddup2(&actions, descriptor, STDIN_FILENO), "connect request")
            try Self.check(posix_spawn_file_actions_addclose(&actions, descriptor), "close child request")
        } else {
            try "/dev/null".withCString { path in
                try Self.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, path, O_RDONLY, 0),
                               "open child null stdin")
            }
        }
        try Self.check(posix_spawn_file_actions_adddup2(&actions, stdout.writeFD, STDOUT_FILENO),
                       "connect child stdout")
        try Self.check(posix_spawn_file_actions_adddup2(&actions, stderr.writeFD, STDERR_FILENO),
                       "connect child stderr")
        for descriptor in [stdout.readFD, stdout.writeFD, stderr.readFD, stderr.writeFD] {
            try Self.check(posix_spawn_file_actions_addclose(&actions, descriptor), "close child pipe descriptor")
        }
        try Self.check(posix_spawnattr_setflags(&attributes,
                        Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)),
                       "set child process group flags")
        try Self.check(posix_spawnattr_setpgroup(&attributes, 0), "create child process group")

        // strdup is safe here because validate() rejects embedded NUL. These arrays live
        // only through the synchronous posix_spawn call on this queue.
        var argv = try Self.cStrings([executable.path] + arguments)
        defer { Self.freeCStrings(argv) }
        // Match the other bundled providers: preserve only the parent's already
        // validated container context. Fresh implicit bookmarks otherwise resolve
        // as stale in the child. This grants no additional file access.
        let childEnvironment = LocalProviderProcess.childEnvironment(environment)
        var env = try Self.cStrings(childEnvironment.keys.sorted().map { "\($0)=\(childEnvironment[$0]!)" })
        defer { Self.freeCStrings(env) }
        if cancellation.isCancelled { return Self.preCancelled }

        var pid: pid_t = 0
        let spawnCode = executable.path.withCString { path in
            argv.withUnsafeMutableBufferPointer { args in
                env.withUnsafeMutableBufferPointer { variables in
                    posix_spawn(&pid, path, &actions, &attributes,
                                args.baseAddress, variables.baseAddress)
                }
            }
        }
        try Self.check(spawnCode, "launch \(executable.path)")
        // A successful spawn always has one owned >0 PID; cancellation races from here
        // onward are handled by the loop, including a request made during posix_spawn.
        guard pid > 0 else {
            return .init(reason: .cleanupUnconfirmed, exitCode: nil, processID: nil,
                         fullyDrained: false, stdoutTail: "",
                         stderrTail: "[transport] successful spawn returned no owned PID")
        }
        stdout.closeWriter()
        stderr.closeWriter()
        return Self.monitor(pid: pid, stdout: stdout.readFD, stderr: stderr.readFD,
                            timeout: timeoutSeconds, grace: cancellationGraceSeconds,
                            cancellation: cancellation, progress: progress, channel: channel)
    }

    private func validate() throws {
        guard timeoutSeconds.isFinite && timeoutSeconds > 0,
              cancellationGraceSeconds.isFinite && cancellationGraceSeconds > 0 else {
            throw Self.error(EINVAL, "timeouts must be finite positive seconds")
        }
        guard executable.isFileURL, executable.path.hasPrefix("/"),
              currentDirectory.isFileURL, currentDirectory.path.hasPrefix("/") else {
            throw Self.error(EINVAL, "executable and child directory must be absolute file URLs")
        }
        let strings = [executable.path, currentDirectory.path] + arguments
        guard strings.allSatisfy({ !$0.utf8.contains(0) }),
              environment.allSatisfy({ key, value in
                  !key.isEmpty && !key.contains("=") && !key.utf8.contains(0) && !value.utf8.contains(0)
              }) else {
            throw Self.error(EINVAL, "argv or environment contains an invalid NUL or key")
        }
    }

    private static func makePipe() throws -> ExternalVideoPipe {
        var original: [Int32] = [-1, -1]
        // pipe2 is unavailable at the macOS 14 deployment target. pipe leaves a
        // brief inheritance window before F_DUPFD_CLOEXEC creates the final ends;
        // this invocation's spawn uses CLOEXEC_DEFAULT and closes originals first.
        guard Darwin.pipe(&original) == 0 else { throw error(errno, "create output pipe") }
        // Moving both ends above stdio makes addopen/adddup2/addclose unambiguous
        // even when the host launched with a closed standard descriptor.
        let readFD = fcntl(original[0], F_DUPFD_CLOEXEC, 3)
        let readError = errno
        let writeFD = fcntl(original[1], F_DUPFD_CLOEXEC, 3)
        let writeError = errno
        _ = Darwin.close(original[0]); _ = Darwin.close(original[1])
        guard readFD >= 0, writeFD >= 0 else {
            if readFD >= 0 { _ = Darwin.close(readFD) }
            if writeFD >= 0 { _ = Darwin.close(writeFD) }
            throw error(readFD < 0 ? readError : writeError, "set pipe close-on-exec")
        }
        let flags = fcntl(readFD, F_GETFL)
        guard flags >= 0, fcntl(readFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let code = errno
            _ = Darwin.close(readFD); _ = Darwin.close(writeFD)
            throw error(code, "set nonblocking pipe read")
        }
        return ExternalVideoPipe(readFD: readFD, writeFD: writeFD)
    }

    private static func cStrings(_ strings: [String]) throws -> [UnsafeMutablePointer<CChar>?] {
        var result: [UnsafeMutablePointer<CChar>?] = []
        for string in strings {
            guard let pointer = strdup(string) else {
                freeCStrings(result)
                throw error(ENOMEM, "allocate spawn arguments")
            }
            result.append(pointer)
        }
        result.append(nil)
        return result
    }

    private static func freeCStrings(_ strings: [UnsafeMutablePointer<CChar>?]) {
        for pointer in strings { free(pointer) }
    }

    private static func check(_ code: Int32, _ operation: String) throws {
        if code != 0 { throw error(code, operation) }
    }

    private static func error(_ code: Int32, _ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "External video process: \(operation) (errno \(code): \(String(cString: strerror(code))))"])
    }

    private static func monitor(pid: pid_t, stdout: Int32, stderr: Int32,
                                timeout: Double, grace: Double,
                                cancellation: ExternalVideoCancellation, progress: ExternalVideoProgress?, channel wire: Channel?) -> OwnedEngineProcessResult {
        var channel = progress
        defer { channel?.close() }
        let started = ProcessInfo.processInfo.systemUptime
        var out = ExternalVideoTail(), err = ExternalVideoTail()
        var outEOF = false, errEOF = false
        var readFailure = false
        var parentStatus: Int32?
        var waitUnknown = false
        var originalReason: OwnedEngineProcessResult.StopReason?
        var termAt: Double?
        var killAt: Double?
        var diagnostics: [String] = []
        var nextProgressRead = started

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            drain(stdout, into: &out, eof: &outEOF, failed: &readFailure, diagnostics: &diagnostics, channel: wire, cancellation: cancellation)
            drain(stderr, into: &err, eof: &errEOF, failed: &readFailure, diagnostics: &diagnostics)

            if parentStatus == nil && !waitUnknown {
                var status: Int32 = 0
                let waited = Darwin.waitpid(pid, &status, WNOHANG)
                if waited == pid { parentStatus = status }
                else if waited == -1 && errno != EINTR {
                    waitUnknown = true
                    diagnostics.append("waitpid failed with errno \(errno); parent exit status is unknown")
                }
            }
            // Only ESRCH is proof that this process group has gone. EPERM is
            // unknown, including the Darwin zombie/reap race: waitpid above runs
            // before every probe and the loop probes again after any reap.
            let group = groupState(pid)

            if originalReason == nil && cancellation.isCancelled { originalReason = .cancelled }
            if parentStatus != nil && !waitUnknown && !readFailure && outEOF && errEOF && group == .absent {
                if originalReason == nil { channel?.readAvailable() }
                let reason = originalReason ?? .exited
                return result(reason: reason, status: parentStatus, pid: pid, drained: true,
                              out: out, err: err, diagnostics: diagnostics)
            }

            if originalReason == nil && now >= nextProgressRead {
                channel?.readAvailable()
                nextProgressRead = now + 0.08
            }
            if originalReason == nil {
                if now - started >= timeout { originalReason = .timedOut }
                else if readFailure || waitUnknown || (parentStatus != nil && group != .absent) {
                    originalReason = .cleanupUnconfirmed
                    if parentStatus != nil && group != .absent {
                        diagnostics.append("root exited while its owned process group remained")
                    }
                }
            }

            if originalReason != nil && termAt == nil {
                termAt = now
                if group != .absent {
                    if Darwin.kill(-pid, SIGTERM) != 0 && errno != ESRCH {
                        diagnostics.append("process-group SIGTERM failed with errno \(errno)")
                    }
                }
            }
            if let termAt, killAt == nil, now - termAt >= grace {
                killAt = now
                if group != .absent {
                    if Darwin.kill(-pid, SIGKILL) != 0 && errno != ESRCH {
                        diagnostics.append("process-group SIGKILL failed with errno \(errno)")
                    }
                }
            }
            if let killAt, now - killAt >= 5 {
                if case .unknown(let code) = group {
                    diagnostics.append("process-group existence probe remained unknown (errno \(code))")
                }
                diagnostics.append("owned group, parent status, or both pipe EOFs unconfirmed 5 seconds after SIGKILL")
                return result(reason: .cleanupUnconfirmed, status: parentStatus, pid: pid,
                              drained: false, out: out, err: err,
                              diagnostics: ["original stop reason: \((originalReason ?? .cleanupUnconfirmed).rawValue)"] + diagnostics)
            }

            var descriptors = [pollfd(fd: outEOF ? -1 : stdout,
                                      events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0),
                               pollfd(fd: errEOF ? -1 : stderr,
                                      events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)]
            _ = descriptors.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), 20)
            }
        }
    }

    private enum GroupState: Equatable { case present, absent, unknown(Int32) }

    private static func groupState(_ pid: pid_t) -> GroupState {
        if Darwin.kill(-pid, 0) == 0 { return .present }
        let code = errno
        return code == ESRCH ? .absent : .unknown(code)
    }

    private static func drain(_ descriptor: Int32, into tail: inout ExternalVideoTail,
                              eof: inout Bool, failed: inout Bool,
                              diagnostics: inout [String], channel: Channel? = nil, cancellation: ExternalVideoCancellation? = nil) {
        if eof { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        // Bound work on each pipe per pass so a chatty writer cannot starve the
        // other pipe, cancellation, timeout, waitpid or escalation.
        for _ in 0..<4 {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                if let channel {
                    // A closed consumer cancels the job. The pipe read succeeded:
                    // keep draining until both EOFs and process-group exit are proven.
                    if !channel.accept(Data(bytes.prefix(count))) { cancellation?.cancel() }
                } else { tail.append(bytes.prefix(count)) }
                continue
            }
            if count == 0 { eof = true; return }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            failed = true
            eof = true // The handle will close, but this is never a confirmed EOF.
            diagnostics.append("pipe read failed with errno \(errno)")
            return
        }
    }

    private static func result(reason: OwnedEngineProcessResult.StopReason, status: Int32?,
                               pid: pid_t, drained: Bool, out: ExternalVideoTail,
                               err: ExternalVideoTail, diagnostics: [String]) -> OwnedEngineProcessResult {
        let code: Int32? = status.map { raw in
            // Darwin wait status: 0...255 for normal exit, negative signal number
            // for signal termination. An unknown/unstopped parent stays nil.
            let signal = raw & 0x7f
            return signal == 0 ? (raw >> 8) & 0xff : -signal
        }
        let suffix = diagnostics.isEmpty ? "" : "\n[transport] " + diagnostics.joined(separator: "; ")
        var stderrBytes = err.data
        stderrBytes.append(contentsOf: suffix.utf8)
        return .init(reason: reason, exitCode: code, processID: pid, fullyDrained: drained,
                     stdoutTail: boundedString(out.data), stderrTail: boundedString(stderrBytes))
    }

    private static func boundedString(_ data: Data) -> String {
        let decoded = String(decoding: data.suffix(65_536), as: UTF8.self)
        var selected: [Character] = []
        var size = 0
        for character in decoded.reversed() {
            let count = String(character).utf8.count
            if size + count > 65_536 { break }
            selected.append(character)
            size += count
        }
        return String(selected.reversed())
    }
}

struct OwnedEngineProcessResult: Sendable {
    /// `cleanupUnconfirmed` also marks a root/descendant contract failure; in that
    /// case `fullyDrained` can be true after the owned group is terminated.
    enum StopReason: String, Sendable, Equatable { case exited, cancelled, timedOut, cleanupUnconfirmed }
    let reason: StopReason
    /// 0...255 for normal exit, negative signal number for signal death, nil if unknown.
    let exitCode: Int32?
    let processID: Int32?
    let fullyDrained: Bool
    let stdoutTail: String
    let stderrTail: String
}

// The only cross-thread mutable state is a boolean protected by this lock.
// onCancel only sets it; the single monitor queue owns every PID, fd and signal.
private final class ExternalVideoCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

private struct ExternalVideoPipe {
    var readFD: Int32
    var writeFD: Int32
    mutating func closeWriter() {
        if writeFD >= 0 { _ = Darwin.close(writeFD); writeFD = -1 }
    }
    mutating func close() {
        if readFD >= 0 { _ = Darwin.close(readFD); readFD = -1 }
        closeWriter()
    }
}

private struct ExternalVideoTail {
    private var bytes = Data()
    mutating func append(_ newBytes: ArraySlice<UInt8>) {
        bytes.append(contentsOf: newBytes)
        if bytes.count > 65_536 { bytes.removeFirst(bytes.count - 65_536) }
    }
    var data: Data { bytes }
}

/// A private, append-only channel. Invalid or partial lines never advance
/// progress. The request directory stays open until the monitor has returned.
struct ExternalVideoProgress: Sendable {
    let directory: Int32
    let total: Int
    let sink: AsyncStream<InferenceOutput>.Continuation
    private var fd: Int32 = -1
    private var offset = 0
    private var pending = Data()
    private var completed = 0
    private var ended = false

    init(directory: Int32, total: Int, sink: AsyncStream<InferenceOutput>.Continuation) {
        self.directory = directory
        self.total = total
        self.sink = sink
    }

    mutating func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        ended = true
    }

    mutating func readAvailable() {
        guard !ended, total > 0 else { return }
        if fd < 0 {
            fd = openat(directory, "progress.v1", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size >= offset, (info.st_size - 1) / 49 <= total else { close(); return }
        guard info.st_size > offset else { return }
        var chunk = [UInt8](repeating: 0, count: min(65536, Int(info.st_size) - offset))
        let size = chunk.count
        let n = Darwin.read(fd, &chunk, size)
        guard n > 0 else { return }
        offset += n
        pending.append(contentsOf: chunk.prefix(n))
        while let end = pending.firstIndex(of: 10) {
            let line = pending[..<end]
            guard line.count <= 48 else { close(); return }
            if completed < total, line.elementsEqual("step \(completed + 1) \(total)".utf8) {
                completed += 1
                sink.yield(.progress(completed: completed, total: total))
            } else if completed == total, line.elementsEqual("decoding".utf8) {
                sink.yield(.videoPhase(.decoding))
                close()
                return
            } else {
                close()
                return
            }
            pending.removeSubrange(...end)
        }
        if pending.count > 48 { close() }
    }
}
