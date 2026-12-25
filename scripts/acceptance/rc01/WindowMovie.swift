// D-RC-01 D14. swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx26.2
// WindowMovie BUNDLE_ID EXECUTABLE NEW_RUN_DIRECTORY FPS MAX_SECONDS standby|PID
// Wait for standby.json before launching QA, started.json before interacting.
// SIGINT/SIGTERM to the recorder or create STOP. Require exit 0 and completed.json.

import AppKit
import AVFoundation
import Darwin
import ImageIO
import ScreenCaptureKit
import Synchronization

private enum Failure: Error {
    case arguments, unsafePath, output, permission, alreadyRunning, targetMismatch
    case stoppedBeforeFirstFrame, standbyTimeout, windowLost, durationLimit
    case frame, encoder, noFrames
}

private func now() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC)) }
private let second: Int64 = 1_000_000_000

private func checkPermission() throws {
    guard CGPreflightScreenCaptureAccess() else { throw Failure.permission }
}

private func components(_ path: String) throws -> [String] {
    let parts = path.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false)
        .map { String(decoding: $0, as: UTF8.self) }
    guard path.hasPrefix("/Volumes/") || path.hasPrefix("/private/tmp/"),
          parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" })
    else { throw Failure.unsafePath }
    return parts
}

private struct Options {
    let id: String
    let executable: String
    let output: String
    let fps: Int
    let limit: Int64
    let pid: pid_t?

    init(_ args: [String]) throws {
        let prefix = "first-test.D.preview.rc01qav"
        guard args.count == 7, args[1].hasPrefix(prefix),
              args[1].utf8.count == prefix.utf8.count + 8,
              args[1].utf8.suffix(8).allSatisfy({ (48...57).contains($0) ||
                  (65...70).contains($0) || (97...102).contains($0) }),
              let rate = Int(args[4]), (1...8).contains(rate),
              let seconds = Int64(args[5]), (1...3600).contains(seconds),
              args[6] == "standby" || (pid_t(args[6]) ?? 0) > 1 else { throw Failure.arguments }
        id = args[1]
        executable = args[2]
        output = args[3]
        fps = rate
        limit = seconds * second
        pid = pid_t(args[6])

        let path = try components(executable)
        guard path.count >= 4, path[path.count - 4].hasSuffix(".app"),
              path.suffix(3).prefix(2).elementsEqual(["Contents", "MacOS"])
        else { throw Failure.unsafePath }
        let fd = open(executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unsafePath }
        defer { close(fd) }
        var file = stat(), volume = statfs()
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              access(executable, X_OK) == 0 else { throw Failure.unsafePath }
    }
}

// Pin the kernel process incarnation and LaunchServices identity. Never retarget.
private struct Target {
    let app: NSRunningApplication
    let pid: pid_t
    let options: Options
    let birth: UInt64

    private static func startTime(_ pid: pid_t) throws -> UInt64 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid() else { throw Failure.targetMismatch }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    init(_ app: NSRunningApplication, options: Options) throws {
        self.app = app
        self.options = options
        pid = app.processIdentifier
        birth = try Self.startTime(pid)
        try validate()
    }

    func validate() throws {
        var path = [UInt8](repeating: 0, count: 4096)
        guard !app.isTerminated, app.processIdentifier == pid,
              app.bundleIdentifier == options.id,
              app.executableURL?.path == options.executable,
              let current = NSRunningApplication(processIdentifier: pid), current.isEqual(app),
              path.withUnsafeMutableBytes({ proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }) > 0,
              path.prefix(while: { $0 != 0 }).elementsEqual(options.executable.utf8),
              try Self.startTime(pid) == birth else { throw Failure.targetMismatch }
    }

    // Only use Quartz metadata for stacking order and ownership. Never capture
    // a display rectangle. Recheck the window after the asynchronous shot.
    func frontWindow() throws -> CGWindowID? {
        try validate()
        try checkPermission()
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { throw Failure.windowLost }
        for row in list where row[kCGWindowOwnerPID as String] as? pid_t == pid &&
            row[kCGWindowLayer as String] as? Int == 0 {
            if let alpha = row[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            if let id = row[kCGWindowNumber as String] as? CGWindowID, id != 0 { return id }
        }
        return nil
    }

    func sample() async throws -> (CGWindowID, CGImage)? {
        guard let id = try frontWindow() else { return nil }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id }),
              window.isOnScreen, window.windowLayer == 0,
              window.owningApplication?.processID == pid,
              window.owningApplication?.bundleIdentifier == options.id,
              window.frame.width > 1, window.frame.height > 1 else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), 1920 / window.frame.width, 1200 / window.frame.height)
        guard scale.isFinite, scale > 0 else { throw Failure.frame }
        config.width = max(2, Int((window.frame.width * scale).rounded()))
        config.height = max(2, Int((window.frame.height * scale).rounded()))
        config.showsCursor = false
        config.showMouseClicks = false
        config.capturesAudio = false
        config.captureMicrophone = false
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        guard try frontWindow() == id else { return nil }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard try frontWindow() == id else { return nil }
        return (id, image)
    }
}

private let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY

// Only a new, private directory. Check every ancestor (.git can be a file).
// Keep all partial evidence on error.
private func newDirectory(_ path: String) throws -> Int32 {
    let parts = try components(path)
    guard let name = parts.last, parts.count >= 3,
          !parts.contains(where: { $0.lowercased().hasSuffix(".app") ||
              $0.lowercased().hasSuffix(".dproject") }) else { throw Failure.unsafePath }
    var parent = open("/", directoryFlags)
    guard parent >= 0 else { throw Failure.output }
    defer { close(parent) }
    for part in parts.dropLast() {
        let next = openat(parent, part, directoryFlags)
        guard next >= 0 else { throw Failure.unsafePath }
        close(parent)
        parent = next
        var volume = statfs(), git = stat()
        guard fstatfs(parent, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              fstatat(parent, ".git", &git, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
        else { throw Failure.unsafePath }
    }
    guard mkdirat(parent, name, 0o700) == 0 else { throw Failure.output }
    let directory = openat(parent, name, directoryFlags)
    guard directory >= 0 else { throw Failure.output }
    return directory
}

private func createFile(_ fd: Int32, _ name: String) throws -> FileHandle {
    let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw Failure.output }
    return FileHandle(fileDescriptor: file, closeOnDealloc: true)
}

private func json(_ fields: [String: Any]) throws -> Data {
    var data = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    data.append(10)
    return data
}

private final class Evidence {
    let fd: Int32
    let movieURL: URL
    let log: FileHandle
    let epoch = now()
    var frames = 0

    init(_ path: String) throws {
        let directory = try newDirectory(path)
        do {
            // AVAssetWriter accepts only URLs. Use the held directory's identity,
            // just as VideoArtifactWriter does, with no pathname fallback.
            var info = stat(), check = stat()
            guard fstat(directory, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & 0o077 == 0 else { throw Failure.unsafePath }
            let address = "/.vol/\(UInt32(bitPattern: info.st_dev))/\(info.st_ino)"
            let reopened = open(address, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard reopened >= 0 else { throw Failure.unsafePath }
            defer { close(reopened) }
            guard fstat(reopened, &check) == 0, check.st_dev == info.st_dev,
                  check.st_ino == info.st_ino else { throw Failure.unsafePath }
            movieURL = URL(fileURLWithPath: address, isDirectory: true).appendingPathComponent("partial.mov")
            log = try createFile(directory, "timeline.jsonl")
            fd = directory
        } catch {
            close(directory)
            throw error
        }
    }

    deinit { close(fd) }

    func publish(_ source: String, as name: String) throws {
        var file = stat()
        guard fstatat(fd, source, &file, AT_SYMLINK_NOFOLLOW) == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1, file.st_size > 0,
              renameatx_np(fd, source, fd, name, UInt32(RENAME_EXCL)) == 0
        else { throw Failure.output }
    }

    func save(_ data: Data, as name: String) throws {
        let file = try createFile(fd, name + ".tmp")
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        try publish(name + ".tmp", as: name)
    }

    func png(_ image: CGImage, as name: String) throws {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil)
        else { throw Failure.frame }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.frame }
        try save(buffer as Data, as: name)
    }

    func event(_ name: String, _ fields: [String: Any] = [:], marker: Bool = false) throws {
        var record = fields
        record["event"] = name
        record["frames"] = frames
        record["elapsedNS"] = now() - epoch
        record["unixSeconds"] = Date().timeIntervalSince1970
        record["recorderPID"] = getpid()
        let data = try json(record)
        try log.write(contentsOf: data)
        if marker {
            try log.synchronize()
            try save(data, as: name + ".json")
            try FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    func stopRequested() throws -> Bool {
        var info = stat()
        if fstatat(fd, "STOP", &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw Failure.output }
        return false
    }
}

private final class Movie {
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let attributes = CVPixelBufferCreationAttributes(
        pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
        size: .init(width: 1920, height: 1200)
    )

    init(url: URL, fps: Int) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: attributes.size.width, AVVideoHeightKey: attributes.size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: false
            ] as [String: Any]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = 60_000
        guard writer.canAdd(input) else { throw Failure.encoder }
        self.writer = writer
        receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
    }

    // A fixed, fully painted canvas prevents stale pixels on window changes.
    private func render(_ image: CGImage) throws -> CVReadOnlyPixelBuffer {
        var buffer = try CVMutablePixelBuffer(attributes)
        let width = attributes.size.width, height = attributes.size.height
        let scale = min(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        try buffer.accessUnsafeMutableRawPlaneBytes { planes -> Void in
            guard let plane = planes.first, let address = plane.bytes.baseAddress,
                  let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: plane.properties.bytesPerRow, space: color,
                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw Failure.frame }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(image, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2,
                                       width: w, height: h))
        }
        return CVReadOnlyPixelBuffer(buffer)
    }

    func append(_ image: CGImage, at ns: Int64) async throws {
        let frame = try autoreleasepool { try render(image) }
        try await receiver.append(frame, with: CMTime(value: ns, timescale: 1_000_000_000))
    }

    func finish(at ns: Int64) async throws {
        guard writer.status == .writing else { throw writer.error ?? Failure.encoder }
        writer.endSession(atSourceTime: CMTime(value: ns, timescale: 1_000_000_000))
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.encoder }
    }
}

private final class Stop: Sendable {
    private let requested = Mutex(false)

    func listen() -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { self.requested.withLock { $0 = true } }
            source.resume()
            return source
        }
    }

    func pending(_ evidence: Evidence) throws -> Bool {
        if requested.withLock({ $0 }) { return true }
        return try evidence.stopRequested()
    }
}

private func acquire(_ options: Options, _ evidence: Evidence, _ stop: Stop) async throws -> Target {
    if let pid = options.pid {
        guard let app = NSRunningApplication(processIdentifier: pid) else { throw Failure.targetMismatch }
        return try Target(app, options: options)
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: options.id).isEmpty
    else { throw Failure.alreadyRunning }
    try evidence.event("standby", ["bundleID": options.id, "fps": options.fps], marker: true)
    while now() - evidence.epoch < 120 * second {
        alarm(30)
        if try stop.pending(evidence) { throw Failure.stoppedBeforeFirstFrame }
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: options.id)
        if let app = matches.first {
            guard matches.count == 1 else { throw Failure.targetMismatch }
            return try Target(app, options: options)
        }
        try await Task.sleep(for: .milliseconds(30))
    }
    throw Failure.standbyTimeout
}

private func record(_ options: Options, _ evidence: Evidence, _ stop: Stop) async throws {
    let target = try await acquire(options, evidence, stop)
    try evidence.event("locked", ["pid": target.pid, "birthUS": target.birth, "bundleID": options.id,
                                  "fps": options.fps, "limitNS": options.limit], marker: true)
    let interval = (second + Int64(options.fps) - 1) / Int64(options.fps)
    let locked = now()
    var first: Int64 = 0, last: Int64 = 0, next: Int64 = 0, maxGap: Int64 = 0
    var movie: Movie?
    var lastImage: CGImage?
    var failure: (any Error)?

    do {
        while true {
            // A hung framework call must not keep an unattended recorder alive.
            // SIGALRM is a hard failure. The timeline and fragments stay in place.
            alarm(30)
            let tick = now()
            if first != 0 {
                guard tick - first < options.limit else { throw Failure.durationLimit }
                guard tick - last < 3 * second else { throw Failure.windowLost }
            } else if tick - locked >= 30 * second { throw Failure.standbyTimeout }

            if try stop.pending(evidence) {
                guard first != 0 else { throw Failure.stoppedBeforeFirstFrame }
                try target.validate()
                try checkPermission()
                break
            }
            if tick < next {
                try await Task.sleep(nanoseconds: UInt64(min(next - tick, 50_000_000)))
                continue
            }
            guard let (window, image) = try await target.sample() else {
                if first != 0 { try evidence.event("gap") }
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            if try stop.pending(evidence) {
                guard first != 0 else { throw Failure.stoppedBeforeFirstFrame }
                break
            }
            let timestamp = now()
            if first == 0 {
                guard timestamp - locked < 30 * second else { throw Failure.standbyTimeout }
                first = timestamp
                last = timestamp
                movie = try Movie(url: evidence.movieURL, fps: options.fps)
            }
            let pts = timestamp - first
            guard pts < options.limit else { throw Failure.durationLimit }
            guard timestamp - last < 3 * second else { throw Failure.windowLost }
            guard let movie else { throw Failure.encoder }
            try await movie.append(image, at: pts)
            lastImage = image
            maxGap = max(maxGap, timestamp - last)
            last = timestamp
            next = tick + interval
            evidence.frames += 1
            try evidence.event("frame", ["window": window, "ptsNS": pts, "sampleNS": timestamp - evidence.epoch,
                                         "width": image.width, "height": image.height])
            if evidence.frames == 1 {
                try evidence.png(image, as: "first.png")
                try evidence.event("started", ["pid": target.pid, "window": window], marker: true)
            }
        }
    } catch {
        failure = error
        try? evidence.event("interrupted", diagnostic(error))
    }

    // Drain even on a target/permission failure. Only a requested stop can publish.
    alarm(30)
    guard let movie, let lastImage else { throw failure ?? Failure.noFrames }
    let end = min(options.limit, max(last - first + 1_000_000, now() - first))
    do { try evidence.png(lastImage, as: "last.png") }
    catch { failure = failure ?? error }
    try await movie.finish(at: end)
    let summary: [String: Any] = ["pid": target.pid, "durationNS": end, "maxGapNS": maxGap,
                                  "firstNS": first - evidence.epoch, "lastNS": last - evidence.epoch]
    try evidence.event("finalized", summary)
    if let failure { throw failure }
    try evidence.publish("partial.mov", as: "window.mov")
    try evidence.event("completed", summary, marker: true)
}

private func diagnostic(_ error: any Error) -> [String: Any] {
    if let failure = error as? Failure { return ["reason": String(describing: failure)] }
    let system = error as NSError
    return ["reason": "system", "domain": system.domain, "code": system.code]
}

private func run() async -> Int32 {
    var evidence: Evidence?
    do {
        let options = try Options(CommandLine.arguments)
        try checkPermission()
        let stop = Stop()
        let signals = stop.listen()
        defer { signals.forEach { $0.cancel() } }
        let output = try Evidence(options.output)
        evidence = output
        try await record(options, output, stop)
        return 0
    } catch {
        var fields = diagnostic(error)
        let system = error as NSError
        let denied = (error as? Failure) == .permission ||
            (system.domain == SCStreamErrorDomain && [-3801, -3803].contains(system.code))
        let status: Int32 = denied ? 77 : 1
        fields["exit"] = status
        fields["event"] = "failed"
        fields["frames"] = evidence?.frames ?? 0
        try? evidence?.event("failed", fields, marker: true)
        if let data = try? json(fields) { try? FileHandle.standardError.write(contentsOf: data) }
        return status
    }
}

@main
private enum WindowMovie {
    static func main() async {
        _ = umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        signal(SIGALRM, SIG_DFL)
        alarm(30)
        exit(await run())
    }
}
