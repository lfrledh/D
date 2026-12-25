// D-RC-01 D16 / I012. swiftc -swift-version 6 -parse-as-library FindHistory.swift
// FindHistory PID /absolute/QA.app/Contents/MacOS/executable
// Start at the bottom of RC01-I012-300 with the history search empty.
// Follow the type and open events in the app. This process never sends input.
import AppKit
import ApplicationServices
import Darwin
import Synchronization

private struct Failure: Error {
    let code: String
    init(_ code: String) { self.code = code }
}

private func now() -> Double { ProcessInfo.processInfo.systemUptime }

private func emit(_ event: String, _ fields: [String: Any] = [:]) {
    var row = fields
    row["event"] = event
    row["uptime"] = now()
    guard var bytes = try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys) else {
        _exit(2)
    }
    bytes.append(10)
    FileHandle.standardOutput.write(bytes)
}

private struct Target: Sendable {
    let pid: pid_t
    let path: String
    let bundleID: String
    let launch: Date

    init() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let pid = pid_t(args[1]), pid > 1 else { throw Failure("arguments") }
        guard !NSWorkspace.shared.isVoiceOverEnabled else { throw Failure("voiceOverActive") }
        let path = args[2]
        let prefix = "first-test.D.preview.rc01qav"
        guard path.hasPrefix("/Volumes/CodexProjects/"),
              let app = NSRunningApplication(processIdentifier: pid),
              let url = app.bundleURL, url.pathExtension == "app",
              (url.path + "/Contents/MacOS/" + (path as NSString).lastPathComponent).utf8.elementsEqual(path.utf8),
              let id = app.bundleIdentifier, id.hasPrefix(prefix),
              id.utf8.count == prefix.utf8.count + 8, id.suffix(8).allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let launch = app.launchDate else { throw Failure("qaIdentity") }
        self.pid = pid
        self.path = path
        self.bundleID = id
        self.launch = launch
        try check()
    }

    func check() throws {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress!, UInt32($0.count)) }
        guard length > 0, buffer.prefix(while: { $0 != 0 }).elementsEqual(path.utf8),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid,
              app.isActive, !app.isTerminated, app.launchDate == launch, app.bundleIdentifier == bundleID,
              app.executableURL?.path.utf8.elementsEqual(path.utf8) == true else { throw Failure("lostTarget") }
    }

    func check(_ node: AXUIElement) throws {
        try check()
        var owner: pid_t = 0
        guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { throw Failure("foreignNode") }
    }
}

private func read(_ node: AXUIElement, _ name: String) throws -> CFTypeRef? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(node, name as CFString, &value)
    switch error {
    case .success: return value
    case .noValue, .attributeUnsupported: return nil
    default: throw Failure("\(name).\(error.rawValue)")
    }
}

private func window(_ app: AXUIElement, target: Target) throws -> AXUIElement {
    try target.check(app)
    guard try read(app, "AXFrontmost") as? Bool == true,
          let value = try read(app, "AXFocusedWindow"), CFGetTypeID(value) == AXUIElementGetTypeID()
    else { throw Failure("noForegroundWindow") }
    let result = value as! AXUIElement
    try target.check(result)
    return result
}

private func frame(_ node: AXUIElement) throws -> CGRect? {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let p = try read(node, "AXPosition"), let s = try read(node, "AXSize"),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &origin),
          AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

private func uuid(_ id: String, after prefix: String) -> String? {
    guard id.hasPrefix(prefix) else { return nil }
    let suffix = String(id.dropFirst(prefix.count))
    return UUID(uuidString: suffix)?.uuidString == suffix ? suffix : nil
}

private struct Snapshot {
    var nodes = 0
    var fields: [AXUIElement] = []
    var sessions: [String] = []
    var hits: [(id: String, labels: [String])] = []
    var messages: [String: Set<String>] = [:]

    func search() throws -> AXUIElement {
        guard fields.count == 1 else { throw Failure("searchField") }
        return fields[0]
    }

    func find(_ text: String) -> [String] {
        messages.compactMap { $0.value.contains(text) ? $0.key : nil }
    }

    // Only inspect text on the session/result buttons and inside message bubbles.
    // Don't match search excerpts, placeholders or editable drafts as transcript text.
    mutating func visit(_ node: AXUIElement, target: Target, clip: CGRect, bubble: String? = nil,
                        depth: Int = 0, deadline: Double) throws {
        nodes += 1
        guard now() < deadline, nodes <= 4096, depth <= 72 else { throw Failure("treeLimit") }
        try target.check(node)
        guard let role = try read(node, "AXRole") as? String else { throw Failure("missingRole") }
        if role == "AXSheet" || role == "AXDialog" { throw Failure("modal") }
        let id = try read(node, "AXIdentifier") as? String ?? ""
        let bounds = try frame(node)
        var viewport = clip
        if let bounds, !bounds.isEmpty {
            viewport = clip.intersection(bounds)
            if viewport.isEmpty { return }
        }
        let visible = bounds?.isEmpty == false
        var message = bubble
        if let key = uuid(id, after: "glass-chat-message-") ?? uuid(id, after: "chat-message-content-") {
            if let bubble, bubble != key { throw Failure("nestedMessage") }
            message = key
        }
        if visible && role == "AXTextField" && id == "chat-history-search" {
            guard try read(node, "AXEnabled") as? Bool == true else { throw Failure("disabledSearch") }
            fields.append(node)
        }
        if visible && role == "AXButton" {
            let session = uuid(id, after: "chat-session-select-")
            if session != nil || id.hasPrefix("chat-search-hit-") {
                let labels = try ["AXTitle", "AXDescription", "AXValue"].compactMap { try read(node, $0) as? String }
                if let session {
                    let words = labels.joined(separator: " ").split { $0.isWhitespace || ",，".contains($0) }
                    let row = words.joined(separator: " ")
                    if words.contains("RC01-I012-300"), words.contains("600"),
                       row.contains("600 messages") || row.contains("600 条消息"),
                       try read(node, "AXSelected") as? Bool != false {
                        sessions.append(session)
                    }
                } else {
                    hits.append((id, labels))
                }
            }
        }
        if visible, let message, role == "AXTextArea" || role == "AXStaticText",
           let value = try read(node, "AXValue") as? String {
            messages[message, default: []].insert(value)
        }
        if ["AXButton", "AXTextField", "AXTextArea", "AXStaticText", "AXSecureTextField"].contains(role) { return }
        let children: CFTypeRef?
        do {
            children = try read(node, "AXVisibleChildren") ?? read(node, "AXChildren")
        } catch {
            // AppKit's four segmented switches can advertise AXChildren but
            // return kAXErrorFailure. They do not host any transcript content.
            guard role == "AXTabGroup", ["workbench-entry", "quick-category",
                                         "chat-left-tab-track", "chat-right-tab-track"].contains(id),
                  (error as? Failure)?.code == "AXChildren.-25200" else { throw error }
            return
        }
        guard let children else { return }
        guard let elements = children as? [AXUIElement], elements.count <= 4096 - nodes else {
            throw Failure("childrenLimit")
        }
        for child in elements {
            try visit(child, target: target, clip: viewport, bubble: message, depth: depth + 1, deadline: deadline)
        }
    }
}

// Independent periodic requests can still time a stall while traversal is blocked.
// Only the probe's AX round trip is timed, excluding target checks and operator delay.
private struct Samples: Sendable {
    var round = 0
    var count = 0
    var longest = 0.0
    var roundCount = 0
    var roundMax = 0.0
    var inFlight: Double?
    var lastResponse = now()
    var maxGap = 0.0
    var completed = false

    mutating func record(_ elapsed: Double) {
        count += 1
        roundCount += 1
        longest = max(longest, elapsed)
        roundMax = max(roundMax, elapsed)
        if count > 1 { maxGap = max(maxGap, now() - lastResponse) }
        lastResponse = now()
        inFlight = nil
    }

    var fields: [String: Any] {
        ["round": round, "probes": count, "maxProbeMs": longest * 1000,
         "roundProbes": roundCount, "roundMaxProbeMs": roundMax * 1000,
         "maxResponseGapMs": maxGap * 1000,
         "pendingProbeMs": inFlight.map { (now() - $0) * 1000 } ?? 0]
    }
}

private let samples = Mutex(Samples())

private func stop(_ error: Error) -> Never {
    var fields = samples.withLock { $0 }.fields
    fields["reason"] = (error as? Failure)?.code ?? "unknown"
    emit("failed", fields)
    _exit(1)
}

private func monitor(_ target: Target) throws {
    let app = AXUIElementCreateApplication(target.pid)
    let focused = try window(app, target: target)
    while true {
        guard AXIsProcessTrusted() else { throw Failure("axNotTrusted") }
        guard !NSWorkspace.shared.isVoiceOverEnabled else { throw Failure("voiceOverActive") }
        try target.check(app)
        let start = now()
        samples.withLock { $0.inFlight = start }
        let response = try read(app, "AXFocusedWindow")
        let elapsed = now() - start
        guard let response, CFEqual(response, focused) else { throw Failure("windowChanged") }
        let finished = samples.withLock { state in
            state.record(elapsed)
            return state.completed
        }
        try target.check()
        if finished {
            emit("complete", samples.withLock { $0 }.fields)
            _exit(0)
        }
        // Pump workspace changes between samples. Never queue a backlog of probes.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: max(0.001, 0.1 - elapsed)))
        if start + 0.1 > now() { Thread.sleep(forTimeInterval: max(0, start + 0.1 - now())) }
    }
}

private func exercise(_ target: Target) throws {
    let app = AXUIElementCreateApplication(target.pid)
    let focused = try window(app, target: target)
    func scan() throws -> Snapshot {
        guard CFEqual(try window(app, target: target), focused),
              let bounds = try frame(focused), !bounds.isEmpty else { throw Failure("windowChanged") }
        var snapshot = Snapshot()
        try snapshot.visit(focused, target: target, clip: bounds, deadline: now() + 8)
        guard CFEqual(try window(app, target: target), focused) else { throw Failure("windowChanged") }
        return snapshot
    }

    let baseline = try scan()
    var field = try baseline.search()
    var anchor = "RC01A300 Tile 300 is blue."
    guard baseline.sessions.count == 1, baseline.hits.isEmpty,
          try read(field, "AXValue") as? String == "",
          baseline.find(anchor).count == 1 else {
        throw Failure("need600AtBottom")
    }
    let session = baseline.sessions[0]
    emit("baseline", ["messages": 600, "nodes": baseline.nodes, "pid": target.pid, "bundleID": target.bundleID])

    var found = Set<String>()
    for (index, number) in ["030", "150", "001"].enumerated() {
        samples.withLock {
            $0.round = index + 1
            $0.roundCount = 0
            $0.roundMax = 0
        }
        let query = "RC01Q" + number
        let text = "\(query) What color is tile \(number)?"
        emit("type", ["round": index + 1, "query": query])
        let inputDeadline = now() + 30
        while true {
            try target.check(field)
            if try read(field, "AXValue") as? String == query { break }
            guard now() < inputDeadline else { throw Failure("queryTimeout") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        Thread.sleep(forTimeInterval: 0.35)
        let before = try scan()
        guard try read(before.search(), "AXValue") as? String == query,
              before.find(anchor).count == 1, before.find(text).isEmpty,
              before.hits.count == 1, let hit = before.hits.first,
              hit.id.hasSuffix("-0"),
              let key = uuid(String(hit.id.dropLast(2)), after: "chat-search-hit-\(session)-"),
              before.messages[key] == nil,
              found.insert(key).inserted,
              hit.labels.contains(where: { $0 == "打开搜索结果：" + text || $0 == "Open search result: " + text })
        else { throw Failure("expectedUniqueOffscreenHit") }

        emit("open", ["round": index + 1, "query": query, "nodes": before.nodes])
        let jumpDeadline = now() + 30
        Thread.sleep(forTimeInterval: 1.5)
        while true {
            let after = try scan()
            field = try after.search()
            guard try read(field, "AXValue") as? String == query,
                  after.hits.count == 1, after.hits.first?.id == hit.id else { throw Failure("changedHit") }
            if after.find(text) == [key] {
                let stats = samples.withLock { $0 }
                guard stats.roundCount > 0 else { throw Failure("noRoundProbe") }
                var fields = stats.fields
                fields["nodes"] = after.nodes
                fields["visibleMessages"] = after.messages.count
                fields["query"] = query
                emit("found", fields)
                anchor = text
                break
            }
            guard now() < jumpDeadline else { throw Failure("jumpTimeout") }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
    samples.withLock { $0.completed = true }
}

@main
private enum FindHistory {
    static func main() {
        // Independent upper bound even if the AX server ignores its IPC timeout.
        Thread.detachNewThread {
            let deadline = now() + 240
            while now() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                if now() - samples.withLock({ $0.lastResponse }) > 5 {
                    stop(Failure("probeWatchdog"))
                }
            }
            stop(Failure("totalDeadline"))
        }
        do {
            guard AXIsProcessTrusted() else { throw Failure("axNotTrusted") }
            let target = try Target()
            // Only sets the client-wide IPC timeout. No system-wide tree reads.
            guard AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 2) == .success else {
                throw Failure("timeoutSetup")
            }
            Thread.detachNewThread {
                do { try exercise(target) } catch { stop(error) }
            }
            try monitor(target)
        } catch { stop(error) }
    }
}
