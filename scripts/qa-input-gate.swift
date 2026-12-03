import AppKit
import CoreGraphics
import Foundation

// Shared by native QA drivers. Codes distinguish the left and right modifier keys.
struct Modifier {
    let codes: [CGKeyCode]
    let flag: CGEventFlags
}
let modifiers = [Modifier(codes: [55,54], flag: .maskCommand), Modifier(codes: [56,60], flag: .maskShift),
                 Modifier(codes: [58,61], flag: .maskAlternate), Modifier(codes: [59,62], flag: .maskControl),
                 Modifier(codes: [63], flag: .maskSecondaryFn)]
let sources: [CGEventSourceStateID] = [.hidSystemState, .combinedSessionState]
struct Snapshot: Codable {
    let flags: UInt64
    let down: [CGKeyCode]
    let buttons: [UInt32]
    var clear: Bool {
        down.isEmpty && buttons.isEmpty && modifiers.allSatisfy { !CGEventFlags(rawValue: flags).contains($0.flag) }
    }
}
func snapshot(_ source: CGEventSourceStateID) -> Snapshot {
    Snapshot(flags: CGEventSource.flagsState(source).rawValue,
             down: modifiers.flatMap(\.codes).filter { CGEventSource.keyState(source, key: $0) },
             buttons: [CGMouseButton.left, .right, .center].filter { CGEventSource.buttonState(source, button: $0) }.map(\.rawValue))
}

struct Evidence: Codable {
    let time: Date
    let step: String
    let before: [Snapshot]
    let released: [CGKeyCode]
    let after: [Snapshot]
    let passed: Bool
}
func record(_ step: String, recover: Bool) -> Bool {
    let before = sources.map(snapshot)
    var released: [CGKeyCode] = []
    if recover, !before.allSatisfy(\.clear), before.allSatisfy({ $0.buttons.isEmpty }),
       CGPreflightPostEventAccess(), let src = CGEventSource(stateID: .combinedSessionState) {
        // Only release individually observed key codes. If only an aggregate flag is known, stop.
        var held = Set(before.flatMap(\.down))
        for code in held.sorted() {
            guard let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else { break }
            held.remove(code)
            var flags = CGEventSource.flagsState(.combinedSessionState)
            for m in modifiers where m.codes.contains(code) && held.isDisjoint(with: m.codes) { flags.remove(m.flag) }
            up.flags = flags
            up.post(tap: .cghidEventTap)
            released.append(code)
        }
        if !released.isEmpty { Thread.sleep(forTimeInterval: 0.12) }
    }
    let after = sources.map(snapshot)
    let ok = after.allSatisfy(\.clear)
    let evidence = Evidence(time: Date(), step: step, before: before, released: released, after: after, passed: ok)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(evidence) else { return false }
    FileHandle.standardOutput.write(data + Data([10]))
    return ok
}

// Post the ordinary key first with its modifiers held, then release each modifier in reverse order.
// The same postflight runs after early exit (for example if another application gets focus).
func chord(pid: pid_t, executable: String, key: CGKeyCode, names: [String]) -> Bool {
    let byName: [String: Modifier] = Dictionary(uniqueKeysWithValues: zip(["cmd", "shift", "option", "ctrl", "fn"], modifiers))
    let requested = names.compactMap { byName[$0] }
    guard requested.count == names.count, Set(names).count == names.count, key < 128,
          !modifiers.contains(where: { $0.codes.contains(key) }),
          let app = NSRunningApplication(processIdentifier: pid),
          app.executableURL?.standardizedFileURL.path == URL(fileURLWithPath: executable).standardizedFileURL.path,
          app.isActive, CGPreflightPostEventAccess(),
          let source = CGEventSource(stateID: .combinedSessionState) else { return false }
    var events: [CGEvent] = []
    var flags: CGEventFlags = []
    func append(_ code: CGKeyCode, down: Bool) -> Bool {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return false }
        event.flags = flags
        events.append(event)
        return true
    }
    // Allocate the entire sequence before posting any key-down. Releasing cannot fail halfway through allocation.
    for m in requested {
        flags.insert(m.flag)
        guard append(m.codes[0], down: true) else { return false }
    }
    guard append(key, down: true), append(key, down: false) else { return false }
    for m in requested.reversed() {
        flags.remove(m.flag)
        guard append(m.codes[0], down: false) else { return false }
    }
    guard app.isActive else { return false }
    // Register cleanup before the first down event. Recheck the destination before the actual shortcut.
    let downs = events.prefix(requested.count)
    let releases = events.suffix(requested.count)
    defer {
        for event in releases { event.post(tap: .cghidEventTap) }
        Thread.sleep(forTimeInterval: 0.15)
    }
    for event in downs { event.post(tap: .cghidEventTap) }
    guard app.isActive else { return false }
    events[requested.count].post(tap: .cghidEventTap)
    events[requested.count + 1].post(tap: .cghidEventTap)
    return true
}

let args = Array(CommandLine.arguments.dropFirst())
if args.count == 2, ["observe", "prepare"].contains(args[0]) {
    exit(record(args[1], recover: args[0] == "prepare") ? 0 : 2)
}
if args.count >= 5, args[0] == "chord", let pid = Int32(args[2]), let key = UInt16(args[4]) {
    guard record(args[1] + "-before", recover: false) else { exit(2) }
    let sent = chord(pid: pid, executable: args[3], key: key, names: Array(args.dropFirst(5)))
    let clean = record(args[1] + "-after", recover: false)
    exit(sent && clean ? 0 : 2)
}
FileHandle.standardError.write(Data("usage: qa-input-gate observe|prepare step OR chord step pid executable key [cmd shift option ctrl fn]\n".utf8))
exit(64)
