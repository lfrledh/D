// D-RC-01 B11. Standalone, single gesture. No activation, permission requests or retries.
import AppKit
import ApplicationServices
import Darwin

private let run: String = {
    let root = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        .deletingLastPathComponent().deletingLastPathComponent().path
    guard root.range(of: #"^/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-[0-9]{8}-[a-zA-Z0-9-]+$"#,
                     options: .regularExpression) != nil else { exit(2) }
    return root
}()

private enum Stop: String, Error {
    case arguments, identity, marker, permission, foreground, window, popup, input, cursor, event, release, interrupted
}

private func regular(_ path: String) throws -> Int32 {
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else { throw Stop.identity }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1 else {
        Darwin.close(fd)
        throw Stop.identity
    }
    return fd
}

private func product() throws -> String {
    let fd = try regular(run + "/SHA-product")
    defer { Darwin.close(fd) }
    var bytes = [UInt8](repeating: 0, count: 42)
    guard Darwin.read(fd, &bytes, 42) == 41, bytes[40] == 10,
          bytes.prefix(40).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw Stop.identity
    }
    return String(decoding: bytes.prefix(40), as: UTF8.self)
}

private struct Marker {
    let path: String

    init(_ path: String) throws {
        let prefix = run + "/"
        guard path.allSatisfy(\.isASCII), path.hasPrefix(prefix) else { throw Stop.marker }
        let components = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, ["evidence", "tests", "review", "test-temp"].contains(String(components[0])),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let slash = path.lastIndex(of: "/") else { throw Stop.marker }
        let parent = Darwin.open(String(path[..<slash]), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Stop.marker }
        defer { Darwin.close(parent) }
        var info = stat()
        guard fstatat(parent, String(components.last!), &info, AT_SYMLINK_NOFOLLOW) == -1,
              errno == ENOENT else { throw Stop.marker }
        self.path = path
    }

    func publish() throws {
        // Existence alone is the signal. Never overwrite or remove a previous observation.
        let fd = Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0, Darwin.close(fd) == 0 else { throw Stop.marker }
    }
}

@MainActor
private struct Endpoint {
    let pid: pid_t
    let path: String
    let app: NSRunningApplication
    let point: CGPoint

    init(_ args: [String], index: Int, expected: String) throws {
        guard let pid = pid_t(args[index]), pid > 1, pid != getpid(),
              let x = Double(args[index + 2]), let y = Double(args[index + 3]),
              x.isFinite, y.isFinite, CGDisplayBounds(CGMainDisplayID()).contains(CGPoint(x: x, y: y))
        else { throw Stop.arguments }
        guard args[index + 1].utf8.elementsEqual(expected.utf8),
              let app = NSRunningApplication(processIdentifier: pid) else { throw Stop.identity }
        self.pid = pid
        self.path = expected
        self.app = app
        self.point = CGPoint(x: x, y: y)
        Darwin.close(try regular(expected))
        guard valid else { throw Stop.identity }
    }

    var valid: Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, 4096) > 0 &&
            buffer.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) } == path &&
            app.executableURL?.path == path && !app.isTerminated &&
            NSRunningApplication(processIdentifier: pid) == app
    }
}

private struct Window: Equatable {
    let number: Int
    let pid: pid_t
    let layer: Int
    let bounds: CGRect

    static func visible() throws -> [Window] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { throw Stop.window }
        return try rows.compactMap { row in
            guard let number = row[kCGWindowNumber as String] as? Int,
                  let pid = row[kCGWindowOwnerPID as String] as? Int32,
                  let layer = row[kCGWindowLayer as String] as? Int,
                  let alpha = row[kCGWindowAlpha as String] as? Double,
                  let rect = row[kCGWindowBounds as String] as? [String: Double],
                  let x = rect["X"], let y = rect["Y"], let w = rect["Width"], let h = rect["Height"]
            else { throw Stop.window }
            guard alpha > 0, w > 0, h > 0 else { return nil }
            return Window(number: number, pid: pid, layer: layer, bounds: CGRect(x: x, y: y, width: w, height: h))
        }
    }
}

@MainActor
private struct Scene {
    let source: Endpoint
    let qa: Endpoint
    let panel: Window
    let target: Window
    let baseline: [Window]
    let ax = AXUIElementCreateSystemWide()

    init(_ args: [String]) throws {
        let commit = try product()
        let source = try Endpoint(args, index: 1, expected: run + "/tools/DragSource")
        let bundle = run + "/candidates/qa/" + commit + "/D.app"
        let qa = try Endpoint(args, index: 5, expected: bundle + "/Contents/MacOS/D")
        guard source.pid != qa.pid, qa.app.bundleURL?.path == bundle,
              qa.app.bundleIdentifier == "first-test.D.preview.rc01qav" + String(commit.prefix(8)),
              Bundle(path: bundle)?.object(forInfoDictionaryKey: "DSourceCommit") as? String == commit
        else { throw Stop.identity }
        let windows = try Window.visible()
        guard let panel = windows.first(where: { $0.bounds.contains(source.point) }),
              panel.pid == source.pid, panel.layer == NSWindow.Level.floating.rawValue,
              abs(panel.bounds.midX - source.point.x) <= 1,
              abs(panel.bounds.maxY - 56 - source.point.y) <= 1,
              let target = windows.first(where: { $0.bounds.contains(qa.point) }),
              target.pid == qa.pid, target.layer == NSWindow.Level.normal.rawValue,
              windows.filter({ $0.pid == source.pid || $0.pid == qa.pid }).count == 2
        else { throw Stop.window }
        self.source = source
        self.qa = qa
        self.panel = panel
        self.target = target
        self.baseline = windows
        guard AXUIElementSetMessagingTimeout(ax, 0.25) == .success else { throw Stop.permission }
    }

    func hit(_ p: CGPoint, _ window: Window) -> Bool {
        let cocoa = CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
        var element: AXUIElement?
        var owner: pid_t = 0
        guard NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0) == window.number,
              AXUIElementCopyElementAtPosition(ax, Float(p.x), Float(p.y), &element) == .success,
              let element, AXUIElementGetPid(element, &owner) == .success, owner == window.pid
        else { return false }
        if window == panel { return true }

        func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success else { return nil }
            return value
        }
        // A same-PID sheet can also pass the owner check.
        let top: AXUIElement
        if attribute(element, kAXRoleAttribute) as? String == kAXWindowRole {
            top = element
        } else {
            guard let value = attribute(element, kAXTopLevelUIElementAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
            top = value as! AXUIElement
        }
        return attribute(top, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole &&
            attribute(top, kAXModalAttribute) as? Bool == false
    }

    var foreground: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        return qa.app.isActive && NSWorkspace.shared.frontmostApplication == qa.app
    }

    func check(dragging: Bool, extra: CGPoint? = nil) throws {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Stop.permission }
        guard source.valid, qa.valid else { throw Stop.identity }
        guard foreground else { throw Stop.foreground }
        guard hit(source.point, panel), hit(qa.point, target) else { throw Stop.window }
        if let extra, !hit(extra, panel) { throw Stop.window }
        let windows = try Window.visible().filter { window in
            // AppKit draws a non-interactive image above the drag. Both native hit
            // tests must still identify the underlying windows, even at this level.
            !(dragging && window.pid == source.pid && window.layer == Int(CGWindowLevelForKey(.draggingWindow)) &&
              ((window.bounds.width <= 160 && window.bounds.height <= 160) ||
                window.bounds == CGDisplayBounds(CGMainDisplayID())))
        }
        guard windows.first(where: { $0.bounds.contains(source.point) }) == panel,
              windows.first(where: { $0.bounds.contains(qa.point) }) == target else { throw Stop.window }
        if let extra, windows.first(where: { $0.bounds.contains(extra) }) != panel { throw Stop.window }
        // WindowServer can add cursor badges mid-drag. These are not dialogs.
        // Check them only after both endpoints have independently passed hit tests.
        guard windows.allSatisfy({ window in
            if baseline.contains(window) { return true }
            guard dragging, window.layer == Int(CGWindowLevelForKey(.cursorWindow)),
                  window.bounds.width <= 64, window.bounds.height <= 64 else { return false }
            var path = [CChar](repeating: 0, count: 4096)
            return proc_pidpath(window.pid, &path, 4096) > 0 &&
                path.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) } ==
                "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"
        }) else { throw Stop.popup }
    }
}

@MainActor
private final class Input {
    // Inject at the session tap, downstream of HID. Check recent events as well
    // as current state so even a brief press/release between polls stops us.
    let since = ProcessInfo.processInfo.systemUptime - 0.5
    private var interrupted = false
    private var signals: [any DispatchSourceSignal] = []

    init() {
        // Handle ordinary supervisor/terminal stops on the same run loop as the
        // gesture so they take the paired-release path. No CG calls in a signal handler.
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated { self.interrupted = true }
            }
            source.resume()
            signals.append(source)
        }
    }

    func finish() { for source in signals { source.cancel() } }

    func check(at point: CGPoint?, pressed: Bool, cleanup: Bool = false) throws {
        guard cleanup || !interrupted else { throw Stop.interrupted }
        let elapsed = ProcessInfo.processInfo.systemUptime - since
        let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
        for state: CGEventSourceStateID in [.hidSystemState, .combinedSessionState] {
            var events: [CGEventType] = [
                .keyDown, .keyUp, .flagsChanged, .scrollWheel, .tabletPointer, .tabletProximity,
                .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged
            ]
            if state == .hidSystemState || point == nil {
                events += [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
            }
            guard events.allSatisfy({ CGEventSource.secondsSinceLastEventType(state, eventType: $0) >= elapsed }),
                  CGEventSource.flagsState(state).intersection(modifiers).isEmpty,
                  !(0..<128).contains(where: { CGEventSource.keyState(state, key: CGKeyCode($0)) }),
                  !CGEventSource.buttonState(state, button: .right),
                  !CGEventSource.buttonState(state, button: .center),
                  CGEventSource.buttonState(state, button: .left) == (pressed && state == .combinedSessionState)
            else { throw Stop.input }
        }
        guard NSEvent.pressedMouseButtons == (pressed ? 1 : 0) else { throw Stop.input }
        if let point {
            guard let actual = CGEvent(source: nil)?.location,
                  abs(actual.x - point.x) <= 1, abs(actual.y - point.y) <= 1 else { throw Stop.cursor }
        }
    }
}

@MainActor
private func pauseForEvents() {
    // NSRunningApplication caches foreground/termination until the run loop turns.
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
}

@MainActor
private func gesture(_ args: [String]) throws {
    guard args.count == 10 else { throw Stop.arguments }
    let marker = try Marker(args[9])
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Stop.permission }
    let input = Input()
    defer { input.finish() }
    try input.check(at: nil, pressed: false)
    let scene = try Scene(args)
    let from = scene.source.point
    let start = CGPoint(x: from.x + 10, y: from.y)
    let to = scene.qa.point
    guard let driver = CGEventSource(stateID: .combinedSessionState) else { throw Stop.event }
    driver.localEventsSuppressionInterval = 0
    func mouse(_ type: CGEventType, _ p: CGPoint) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: driver, mouseType: type,
                                  mouseCursorPosition: p, mouseButton: .left) else { throw Stop.event }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }
    func post(_ event: CGEvent) {
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.post(tap: .cgSessionEventTap)
    }
    // Preallocate both releases. Never interpolate through another application's windows.
    let move = try mouse(.mouseMoved, from)
    let down = try mouse(.leftMouseDown, from)
    let begin = try mouse(.leftMouseDragged, start)
    let arrive = try mouse(.leftMouseDragged, to)
    let drop = try mouse(.leftMouseUp, to)
    let cancel = try mouse(.leftMouseUp, from)
    try scene.check(dragging: false, extra: start)
    try input.check(at: nil, pressed: false)
    post(move)
    pauseForEvents()
    try scene.check(dragging: false, extra: start)
    try input.check(at: from, pressed: false)
    var downSent = false
    var last = from
    defer {
        if downSent {
            // Returning to the source cancels a cross-app drop. On takeover or
            // occlusion never send a global up to the new owner of the pointer.
            if scene.source.valid && scene.foreground && scene.hit(from, scene.panel),
               (try? input.check(at: last, pressed: true, cleanup: true)) != nil {
                post(cancel)
            } else if scene.source.valid {
                cancel.timestamp = DispatchTime.now().uptimeNanoseconds
                cancel.postToPid(scene.source.pid)
            } else {
                print("release-source-lost")
            }
            pauseForEvents()
            if CGEventSource.buttonState(.combinedSessionState, button: .left) {
                print("release-unconfirmed")
            }
        }
    }
    post(down)
    downSent = true
    pauseForEvents()
    try scene.check(dragging: false, extra: start)
    try input.check(at: from, pressed: true)
    post(begin)
    last = start
    pauseForEvents()
    try scene.check(dragging: true, extra: start)
    try input.check(at: start, pressed: true)
    post(arrive)
    last = to
    pauseForEvents()
    try scene.check(dragging: true)
    try input.check(at: to, pressed: true)
    // Exercise updates inside the target as well as a single entry and drop.
    // No pointer motion through other apps. Validate every location.
    for dx in [-2.0, -1, 0] {
        let point = CGPoint(x: to.x + dx, y: to.y)
        try scene.check(dragging: true)
        guard scene.hit(point, scene.target) else { throw Stop.window }
        try input.check(at: last, pressed: true)
        post(try mouse(.leftMouseDragged, point))
        last = point
        pauseForEvents()
    }
    try input.check(at: to, pressed: true)
    try marker.publish()
    let deadline = ContinuousClock.now + .seconds(3)
    repeat {
        pauseForEvents()
        try scene.check(dragging: true)
        try input.check(at: to, pressed: true)
    } while ContinuousClock.now < deadline
    post(drop)
    downSent = false
    pauseForEvents()
    guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else { throw Stop.release }
}

@main
private struct DragGesture {
    @MainActor
    static func main() {
        do {
            // AppKit must be initialized for cross-process NSWindow.windowNumber hit checks.
            guard NSApplication.shared.activationPolicy() == .prohibited || NSApplication.shared.setActivationPolicy(.prohibited) else { throw Stop.window }
            try gesture(CommandLine.arguments)
            print("released")
        } catch {
            print("stopped", error)
            exit(2)
        }
    }
}
