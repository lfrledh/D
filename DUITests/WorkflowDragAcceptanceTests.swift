import AppKit
import CoreGraphics
import XCTest

/// D-FIX-05 r1 L1 / J11. Opt-in, ordinary Release only; no DEBUG launch hooks.
/// Lead builds this test runner, then runs only:
///   DUITests/WorkflowDragAcceptanceTests/testJ11PreparedRouteAndNextTenClicks
/// Pass D_J11_PLAN=/absolute/path/to/QA/J11-route.json in the test runner's
/// environment (e.g. its .xctestrun EnvironmentVariables). No variable = skip.
/// Start the exact candidate with a disposable named QA project, arrange the
/// source/destination visibly, and provide a plan matching the actual AX tree.
/// This test neither launches/terminates D nor creates/overwrites project data.
///
/// Plan schema (all paths absolute; sourceCommit is the full candidate SHA):
/// {
///   "appPath":".../D.app", "sourceCommit":"...", "qaRoot":".../QA",
///   "projectPath":".../QA/J11-en.dproject", "instanceID":"UUID",
///   "language":"en", "route":"program-canvas", "evidenceRoot":".../evidence",
///   "source":{"query":{"id":"shared-library-entry-operation:d.value.list"},"x":0.3,"y":0.5},
///   "initial":{"query":{"prefix":"workflow-node-"},"count":0},
///   "drags":[{"destination":{"query":{"id":"workflow-graph-surface"},"x":0.3,"y":0.3},
///             "after":{"query":{"prefix":"workflow-node-"},"count":1}}, ...],
///   "clicks":[{"target":{"query":{"id":"ACTUAL-BUTTON-ID"},"x":0.5,"y":0.5},
///              "before":{"query":{"id":"VISIBLE-STATE-ID"},"count":1},
///              "after":{"query":{"id":"VISIBLE-STATE-ID"},"count":0}}, ...]
/// }
/// Exactly ten click steps must each assert a changed visible count/label/value,
/// using at least four distinct controls (left/right sidebar, settings, toolbar).
/// Use a non-executing toolbar control (e.g. pointer/hand), never Run or Delete.
/// The sequence must restore the prepared layout for the next drag. program-canvas
/// requires three drags with explicit, different empty-canvas destinations.
/// The app's automatic project stays open beside the named one. Say why it is
/// disposable: "isolationReceipt" for an exchanged support directory, or
/// "dedicatedContainer":"first-test.D.preview.…qa…" for a candidate built with a
/// sandbox identity of its own, whose container must be newer than the candidate.
/// Queries use EXACT id, id prefix, or EXACT label; optional elementType is an
/// XCUIElement.ElementType rawValue (use it to exclude duplicate AX wrappers).
///
/// Run every L1 matrix row separately in en and zh-Hans. Finder/Safari routes add:
///   "sourceBundle":"com.apple.finder" (or "com.apple.Safari"),
///   "sourceWindow":"J11-dedicated-fixture-window-title",
///   "requiresFilePromise":true (Safari image route only).
/// Use a disposable local image page in Safari; drag its IMAGE, not its link.
/// A visible import and a metadata request cannot distinguish a promise from
/// an accompanying file URL. The ordinary J11 receiver observation covers that distinction.
/// For R022/failure recovery use the invalid QA asset as source and an exact named
/// error as the post-drop observation; the same ten real clicks follow it.
/// This cannot inject an Objective-C exception into an ordinary Release. That
/// additional L1 recovery requirement remains unverified; no global catcher or
/// fake pasteboard end-to-end path is provided.
final class WorkflowDragAcceptanceTests: XCTestCase {
    @MainActor func testJ11PreparedRouteAndNextTenClicks() throws {
        continueAfterFailure = false
        guard let path = ProcessInfo.processInfo.environment["D_J11_PLAN"] else {
            throw XCTSkip("Set D_J11_PLAN for a prepared ordinary QA drag route.")
        }
        let plan = try JSONDecoder().decode(J11Plan.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let fixture = try J11Fixture(plan)
        let app = XCUIApplication(url: fixture.appURL)
        try fixture.requireOwner()
        let window = try fixture.window(app)
        try observe(plan.initial, in: window)
        let folder = URL(fileURLWithPath: plan.evidenceRoot).appendingPathComponent("J11-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let logURL = folder.appendingPathComponent("system.log")
        guard FileManager.default.createFile(atPath: logURL.path, contents: nil) else { throw J11Failure("Cannot create fresh evidence") }
        let output = try FileHandle(forWritingTo: logURL)
        let logger = Process()
        logger.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        logger.arguments = ["stream", "--style", "compact", "--level", "debug", "--predicate", "processID == \(fixture.pid)"]
        logger.standardOutput = output; logger.standardError = output
        try logger.run()
        defer { if logger.isRunning { logger.terminate(); logger.waitUntilExit() }; try? output.close() }
        // Bounded logger startup, not UI readiness evidence.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        guard logger.isRunning else { throw J11Failure("System log capture did not start") }
        var records = ["J11\t\(plan.route)\t\(plan.language)\t\(plan.sourceCommit)\t\(plan.instanceID)"]
        defer {
            let note = XCTAttachment(string: records.joined(separator: "\n") + "\nRaw log: " + logURL.path)
            note.name = "J11 route and per-click results"; note.lifetime = .keepAlways; add(note)
        }
        for (index, drag) in plan.drags.enumerated() {
            try fixture.requireOwner()
            let destination = try point(drag.destination, in: window)
            let sourceRoot: XCUIElement
            if let bundle = plan.sourceBundle {
                let external = XCUIApplication(bundleIdentifier: bundle)
                let windows = external.windows.matching(NSPredicate(format: "title == %@", plan.sourceWindow!))
                guard windows.count == 1 else { throw J11Failure("Dedicated external source window missing/ambiguous") }
                external.activate()
                sourceRoot = windows.element(boundBy: 0)
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle else { throw J11Failure("External source lost foreground") }
            } else {
                try fixture.requireForeground()
                sourceRoot = window
            }
            let source = try point(plan.source, in: sourceRoot)
            attachScreen("\(index + 1)-before-drag", in: sourceRoot)
            try fixture.requireNeutralInput()
            // macOS's mouse equivalent of press(forDuration:thenDragTo:).
            source.click(forDuration: 0.25, thenDragTo: destination)
            records.append("drag-\(index + 1)\tmouse-released")
            try fixture.requireOwner()
            try observe(drag.after, in: window)
            for kept in plan.unchanged ?? [] { try observe(kept, in: window) }
            attachScreen("\(index + 1)-drop-result", in: window)
            records.append("drag-\(index + 1)\tvisible-result-confirmed")
            // No activate(), resize, menu command, or keyboard recovery before
            // these clicks: those actions could conceal the reported failure.
            if let bundle = plan.sourceBundle, let first = plan.clicks.first {
                // macOS leaves the source app in front after a drop, and a person's next click on D
                // brings it forward. Record whether that click also worked; the ten still follow.
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle else { throw J11Failure("Unexpected app in front after the drop") }
                try observe(first.before, in: window)
                let target = try point(first.target, in: window)
                try fixture.requireNeutralInput()
                target.click()
                // A first click may only raise D. Preserve the observation period for
                // the negative case, but never accept a different frontmost app.
                let deadline = ContinuousClock.now + .milliseconds(1500)
                while ContinuousClock.now < deadline {
                    let front = NSWorkspace.shared.frontmostApplication
                    if front?.processIdentifier == fixture.pid, first.after.matches(in: window) { break }
                    guard front?.bundleIdentifier == bundle || front?.processIdentifier == fixture.pid else {
                        throw J11Failure("Another app took the foreground")
                    }
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                }
                try fixture.requireForeground()
                let acted = first.after.matches(in: window)
                records.append("drag-\(index + 1)\tforward-click\t\(acted ? "also changed the visible state" : "only brought D forward")")
                if acted, let restore = plan.clicks.first(where: { $0.before == first.after && $0.after == first.before }) {
                    try point(restore.target, in: window).click()
                }
                try observe(first.before, in: window)
            }
            for (clickIndex, click) in plan.clicks.enumerated() {
                try fixture.requireOwner(); try fixture.requireForeground()
                try observe(click.before, in: window)
                let target = try point(click.target, in: window)
                try fixture.requireNeutralInput()
                target.click()
                try observe(click.after, in: window)
                records.append("drag-\(index + 1)\tclick-\(clickIndex + 1)\tchanged-visible-state")
            }
            attachScreen("\(index + 1)-after-ten-clicks", in: window)
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        guard logger.isRunning else { throw J11Failure("Log capture stopped during the route") }
        logger.terminate(); logger.waitUntilExit(); try output.synchronize()
        let log = try String(contentsOf: logURL, encoding: .utf8)
        guard !log.isEmpty else { throw J11Failure("Empty log is not zero-error evidence") }
        XCTAssertFalse(log.contains("Canceling drag because exception"), "System canceled drag; see \(logURL.path)")
        XCTAssertFalse(log.split(separator: "\n").contains { $0.contains("NSFilePromiseReceiver") && $0.contains("Assertion failure") })
        if plan.requiresFilePromise == true {
            records.append("visible import and subsequent clicks verified; receiver write requires independent observation")
            throw XCTSkip("Promise transport requires the matching received file in this drag's staging directory")
        } else if plan.sourceBundle == nil {
            XCTAssertFalse(log.contains("com.apple.NSFilePromiseItemMetaData"), "Internal drag still advertised/read a synthetic promise")
        }
        records.append("completed\t\(plan.drags.count) drags; ten observed clicks after each; log inspected")
    }

    @MainActor private func observe(_ expected: J11Observation, in root: XCUIElement) throws {
        let deadline = Date().addingTimeInterval(8)
        repeat {
            if expected.matches(in: root) { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while Date() < deadline
        attachScreen("failed-observation", in: root)
        throw J11Failure("Expected visible result was not observed: \(expected)")
    }

    @MainActor private func point(_ target: J11Target, in root: XCUIElement) throws -> XCUICoordinate {
        let query = target.query.elements(in: root)
        guard query.count == 1 else { throw J11Failure("Ambiguous or missing input target: \(target.query)") }
        let item = query.element(boundBy: 0)
        // Scroll areas and groups publish no enabled state, which XCUITest reads as disabled.
        let hasEnabledState = ![.scrollView, .group, .textView].contains(item.elementType)
        guard item.isEnabled || !hasEnabledState, item.isHittable else { throw J11Failure("Target is not interactable") }
        let coordinate = item.coordinate(withNormalizedOffset: CGVector(dx: target.x, dy: target.y))
        guard root.frame.contains(coordinate.screenPoint) else { throw J11Failure("Input point outside the prepared window") }
        return coordinate
    }

    @MainActor private func attachScreen(_ name: String, in window: XCUIElement) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}

private struct J11Failure: Error { let message: String; init(_ message: String) { self.message = message } }
private struct J11Plan: Decodable {
    let appPath, sourceCommit, qaRoot, projectPath, instanceID, language, route, evidenceRoot: String
    let sourceBundle, sourceWindow, isolationReceipt, dedicatedContainer: String?
    let requiresFilePromise: Bool?
    let source: J11Target
    let initial: J11Observation
    /// What the drop must leave alone, e.g. the canvas behind a sidebar.
    let unchanged: [J11Observation]?
    let drags: [J11Drag]
    let clicks: [J11Click]
}
private struct J11Drag: Decodable { let destination: J11Target; let after: J11Observation }
private struct J11Click: Decodable { let target: J11Target; let before, after: J11Observation }
private struct J11Target: Decodable { let query: J11Query; let x, y: Double }
private struct J11Query: Decodable, Equatable {
    let id, prefix, label: String?
    let elementType: UInt?
    @MainActor func elements(in root: XCUIElement) -> XCUIElementQuery {
        let type = elementType.flatMap { XCUIElement.ElementType(rawValue: $0) } ?? .any
        let all = root.descendants(matching: type)
        if let id { return all.matching(identifier: id) }
        if prefix == "workflow-node-" {
            return all.matching(NSPredicate(format: "identifier MATCHES %@", "workflow-node-[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}"))
        }
        if let prefix { return all.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)) }
        return all.matching(NSPredicate(format: "label == %@", label ?? ""))
    }
    var valid: Bool { [id, prefix, label].compactMap { $0 }.filter { !$0.isEmpty }.count == 1 }
}
private struct J11Observation: Decodable, Equatable {
    let query: J11Query
    let count: Int
    let label, value: String?
    @MainActor func matches(in root: XCUIElement) -> Bool {
        let items = query.elements(in: root)
        guard items.count == count else { return false }
        if let label { guard count == 1, items.element(boundBy: 0).label == label else { return false } }
        if let value { guard count == 1, String(describing: items.element(boundBy: 0).value ?? "") == value else { return false } }
        return items.allElementsBoundByIndex.allSatisfy { !$0.frame.isEmpty && root.frame.intersects($0.frame) }
    }
}

@MainActor private struct J11Fixture {
    let appURL, projectURL, qaURL: URL
    let isolationReceipt: URL?
    let dedicatedContainer: String?
    let pid: pid_t
    init(_ plan: J11Plan) throws {
        func canonical(_ path: String) throws -> URL {
            guard path.hasPrefix("/") else { throw J11Failure("Paths must be absolute") }
            return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        }
        appURL = try canonical(plan.appPath); projectURL = try canonical(plan.projectPath); qaURL = try canonical(plan.qaRoot)
        isolationReceipt = try plan.isolationReceipt.map(canonical)
        dedicatedContainer = plan.dedicatedContainer
        guard qaURL.lastPathComponent == "QA", projectURL.path.hasPrefix(qaURL.path + "/"),
              projectURL.pathExtension == "dproject", ["en", "zh-Hans"].contains(plan.language),
              plan.drags.count >= 1, plan.drags.count <= 3, plan.clicks.count == 10,
              plan.route != "program-canvas" || plan.drags.count == 3,
              Set(plan.clicks.compactMap { $0.target.query.id }).count >= 4,
              plan.clicks.allSatisfy({ $0.before != $0.after }) else { throw J11Failure("Invalid J11 QA/route/click prerequisites") }
        let targets = [plan.source] + plan.drags.map(\.destination) + plan.clicks.map(\.target)
        let observations = [plan.initial] + plan.drags.map(\.after) + plan.clicks.flatMap { [$0.before, $0.after] }
        guard targets.allSatisfy({ $0.query.valid && (0...1).contains($0.x) && (0...1).contains($0.y) }),
              observations.allSatisfy({ $0.query.valid && $0.count >= 0 }),
              plan.sourceBundle == nil || (["com.apple.finder", "com.apple.Safari"].contains(plan.sourceBundle!) && plan.sourceWindow?.hasPrefix("J11-") == true),
              plan.requiresFilePromise != true || plan.sourceBundle == "com.apple.Safari" else { throw J11Failure("Invalid targets or unqualified external source") }
        let info = Bundle(url: appURL)?.infoDictionary
        guard info?["DSourceCommit"] as? String == plan.sourceCommit,
              info?["DBuildConfiguration"] as? String == "Release" else { throw J11Failure("Not the specified ordinary Release") }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: projectURL.appendingPathComponent("project.json"))) as? [String: Any]
        guard (manifest?["instanceID"] as? String)?.lowercased() == plan.instanceID.lowercased(), UUID(uuidString: plan.instanceID) != nil else { throw J11Failure("QA project instance mismatch") }
        let expectedPath = appURL.path
        let candidates = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.resolvingSymlinksInPath().path == expectedPath }
        guard candidates.count == 1, let candidate = candidates.first else { throw J11Failure("Start exactly one specified QA candidate first") }
        pid = candidate.processIdentifier
    }
    func requireNeutralInput() throws {
        for source in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
            guard CGEventSource.flagsState(source).intersection(modifiers).isEmpty,
                  !(0..<128).contains(where: { CGEventSource.keyState(source, key: CGKeyCode($0)) }),
                  ![CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(source, button: $0) }) else {
                throw J11Failure("User input is active; no synthetic input sent")
            }
        }
    }
    func requireForeground() throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw J11Failure("D lost foreground; no further input") }
    }
    func requireOwner() throws {
        guard NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path == appURL.path else { throw J11Failure("Candidate process changed") }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-a", "-p", String(pid), "-Fn"]
        process.standardOutput = pipe
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        let locks = String(decoding: bytes, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasPrefix("n/") && $0.hasSuffix("/.project.lock") }.map { String($0.dropFirst()) }
        let namedLock = projectURL.appendingPathComponent(".project.lock").path
        let allowed = try [namedLock, isolatedQuickLock()].compactMap { $0 }
        guard process.terminationStatus == 0, locks.contains(namedLock), Set(locks).isSubset(of: Set(allowed)) else {
            throw J11Failure("Wrong project or non-QA project open; no input")
        }
    }

    /// Both the named QA project and the ordinary app's automatic project can be open.
    /// The latter is admissible only while the exchange still owns that exact directory.
    private func isolatedQuickLock() throws -> String? {
        if let dedicatedContainer { return try dedicatedQuickLock(dedicatedContainer) }
        guard let file = isolationReceipt else { return nil }
        let native = qaURL.deletingLastPathComponent().appendingPathComponent("native")
        struct Exchange: Decodable {
            let app, sha, phase, token: String
            let qaSupport: [UInt64]
            let restored: String?
            struct Protected: Decodable { let id: [UInt64] }
            let support: Protected
        }
        guard file.lastPathComponent == "state.json",
              file.deletingLastPathComponent().deletingLastPathComponent().path == native.path else {
            throw J11Failure("Unexpected QA receipt location")
        }
        let exchange = try JSONDecoder().decode(Exchange.self, from: Data(contentsOf: file))
        guard UUID(uuidString: exchange.token) != nil,
              file.deletingLastPathComponent().lastPathComponent == "support-run-" + exchange.token,
              exchange.phase == "both-swapped", exchange.restored == nil,
              exchange.app == appURL.path, let bundle = Bundle(url: appURL),
              exchange.sha == bundle.object(forInfoDictionaryKey: "DSourceCommit") as? String,
              let identifier = bundle.bundleIdentifier,
              let home = FileManager.default.homeDirectory(forUser: NSUserName()) else {
            throw J11Failure("QA support exchange no longer matches the candidate")
        }
        let support = home.appendingPathComponent("Library/Containers/").appendingPathComponent(identifier)
            .appendingPathComponent("Data/Library/Application Support/D")
        let automatic = support.appendingPathComponent("Quick Creations.dproject/.project.lock")
        let attr = try FileManager.default.attributesOfItem(atPath: support.path)
        guard automatic.resolvingSymlinksInPath().path == automatic.path,
              let dev = attr[.systemNumber] as? NSNumber, let inode = attr[.systemFileNumber] as? NSNumber,
              exchange.qaSupport == [dev.uint64Value, inode.uint64Value], exchange.qaSupport != exchange.support.id else {
            throw J11Failure("The automatic project is outside the exchanged QA directory")
        }
        return automatic.path
    }

    /// A sandboxed candidate with its own QA identity cannot reach another copy's data.
    private func dedicatedQuickLock(_ identifier: String) throws -> String {
        guard isolationReceipt == nil, identifier.hasPrefix("first-test.D.preview."), identifier.contains("qa"),
              let bundle = Bundle(url: appURL), bundle.bundleIdentifier == identifier,
              let executable = bundle.executableURL,
              // The runner is sandboxed too, so Foundation's home is its own container.
              let account = getpwuid(getuid())?.pointee.pw_dir.map({ String(cString: $0) }) else {
            throw J11Failure("Not a candidate with a QA identity of its own")
        }
        let container = URL(fileURLWithPath: account).appendingPathComponent("Library/Containers/").appendingPathComponent(identifier)
        let built = try FileManager.default.attributesOfItem(atPath: executable.path)[.creationDate] as? Date
        let made = try FileManager.default.attributesOfItem(atPath: container.path)[.creationDate] as? Date
        let automatic = container.appendingPathComponent("Data/Library/Application Support/D/Quick Creations.dproject/.project.lock")
        guard let built, let made, made > built, automatic.resolvingSymlinksInPath().path == automatic.path else {
            throw J11Failure("The QA container is older than the candidate or leaves its own directory")
        }
        return automatic.path
    }
    func window(_ app: XCUIApplication) throws -> XCUIElement {
        let windows = app.windows.matching(identifier: "workbench")
        guard windows.count == 1, app.sheets.count == 0 else { throw J11Failure("Expected one ordinary workbench without native sheets") }
        return windows.element(boundBy: 0)
    }
}
