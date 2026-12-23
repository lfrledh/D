import AppKit

/// Test-process events, not OS input injection or proof of foreground usability.
/// AX press is unsupported by some hosted SwiftUI virtual controls. Deliver the
/// same down/up pair at their real geometry; callers must assert the action result.
@MainActor enum HostingControlClick {
    /// SwiftUI builds its accessibility tree only while an assistive client is
    /// attached, and a test process has none. Set the attribute such a client sets
    /// on this process, so identifier lookups see the same tree XCUITest does.
    private static var attached = false
    static func attachAccessibilityClient() {
        guard !attached else { return }
        attached = true
        NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }

    /// A SwiftPM test runner has no NSApplication.run() loop. Dispatch its AppKit system
    /// notifications while it acquires the key window, before synthesizing any user input.
    static func presentKeyWindow(_ window: NSWindow) {
        let app = NSApplication.shared
        window.animationBehavior = .none
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let deadline = Date(timeIntervalSinceNow: 2)
        var dispatchedActivation = false
        while !window.isKeyWindow && Date() < deadline {
            if let event = app.nextEvent(matching: .appKitDefined, until: .distantPast,
                                         inMode: .default, dequeue: true) {
                app.sendEvent(event)
                dispatchedActivation = true
            }
            if app.isActive && !window.isKeyWindow { window.makeKey() }
            if !window.isKeyWindow { CFRunLoopRunInMode(.defaultMode, 0.01, false) }
        }
        if dispatchedActivation {
            // AppKit posts run-loop stops during foreground activation. Let its own
            // transitions settle here; Swift Testing exits if its outer executor gets one.
            let settle = Date(timeIntervalSinceNow: 0.4)
            while Date() < settle { CFRunLoopRunInMode(.defaultMode, 0.02, false) }
        }
        if !attached {
            attachAccessibilityClient()
            // The hosting view publishes its tree on a following run-loop pass.
            let publish = Date(timeIntervalSinceNow: 0.2)
            while Date() < publish { CFRunLoopRunInMode(.defaultMode, 0.02, false) }
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// Suspending a test only drains the main queue. SwiftUI publishes accessibility
    /// changes, and AppKit runs its own transitions, on real run-loop passes.
    static func pumpRunLoop(for seconds: TimeInterval) {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat { CFRunLoopRunInMode(.defaultMode, 0.01, false) } while Date() < end
    }

    static func diagnoseTree(in root: NSView) {
        var pending: [NSObject] = [root], visited = Set<ObjectIdentifier>(), rows = 0
        var completeProtocol = 0, roleProtocol = 0, identifiers = 0
        func objectValue(_ object: NSObject, _ name: String) -> AnyObject? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        while let object = pending.popLast(), visited.count < 2_000 {
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            let complete = object is any NSAccessibilityProtocol
            let role = object is any NSAccessibilityElementProtocol
            if complete { completeProtocol += 1 }
            if role { roleProtocol += 1 }
            let identifier = objectValue(object, "accessibilityIdentifier") as? String
            if identifier != nil { identifiers += 1 }
            if rows < 64 {
                print("D_HOSTING_TREE", String(describing: type(of: object)),
                    "complete", complete, "role", role, "id", identifier ?? "none",
                    "label", objectValue(object, "accessibilityLabel") as? String ?? "none")
                rows += 1
            }
            pending.append(contentsOf: (objectValue(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
            if let view = object as? NSView { pending.append(contentsOf: view.subviews) }
        }
        print("D_HOSTING_TREE_SUMMARY", visited.count, "remaining", pending.count,
            "complete", completeProtocol, "role", roleProtocol, "identifiers", identifiers)
    }

    // SwiftUI virtual controls expose AppKit's role protocols. They need not implement
    // every member of NSAccessibilityProtocol, unlike an NSView.
    @MainActor struct Element {
        let native: any NSAccessibilityElementProtocol
        let object: NSObject
        var id: String? { native.accessibilityIdentifier?() }
        var frame: CGRect { native.accessibilityFrame() }
        var label: String? { value("accessibilityLabel", of: object) as? String }
        var role: NSAccessibility.Role? {
            (value("accessibilityRole", of: object) as? String).map { NSAccessibility.Role(rawValue: $0) }
        }
        /// Invoke the standard accessibility action on this exact rendered button.
        func performPress() -> Bool {
            guard role == .button || role == .disclosureTriangle,
                  object.responds(to: NSSelectorFromString("accessibilityPerformPress")) else { return false }
            return (object as AnyObject).accessibilityPerformPress?() == true
        }
        var selected: Bool? {
            guard object.responds(to: NSSelectorFromString("isAccessibilitySelected")) else { return nil }
            return (object.value(forKey: "accessibilitySelected") as? NSNumber)?.boolValue
        }
    }

    private static func value(_ name: String, of object: NSObject) -> Any? {
        guard object.responds(to: NSSelectorFromString(name)) else { return nil }
        return object.value(forKey: name)
    }

    private static func objects(in root: NSObject) -> [NSObject] {
        var pending: [NSObject] = [root], visited = Set<ObjectIdentifier>(), result: [NSObject] = []
        while let object = pending.popLast(), visited.count < 2_000 {
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            result.append(object)
            pending += (value("accessibilityChildren", of: object) as? [NSObject]) ?? []
            if let view = object as? NSView { pending += view.subviews }
        }
        return result
    }

    static func button(label: String, inside parent: Element) -> Element? {
        for object in objects(in: parent.object) {
            guard let native = object as? any NSAccessibilityElementProtocol else { continue }
            let button = Element(native: native, object: object)
            if button.role == .button && button.label == label { return button }
        }
        return nil
    }

    static func control(_ identifier: String, in root: NSView) -> Element? {
        for object in objects(in: root) {
            if let native = object as? any NSAccessibilityElementProtocol, native.accessibilityIdentifier?() == identifier {
                return Element(native: native, object: object)
            }
        }
        return nil
    }

    static func disclosure(label: String, in root: NSView, role: NSAccessibility.Role = .disclosureTriangle) -> Element? {
        let matches = objects(in: root).compactMap { object -> Element? in
            guard let native = object as? any NSAccessibilityElementProtocol else { return nil }
            let element = Element(native: native, object: object)
            return element.role == role && element.label == label ? element : nil
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Screen frames of everything that handles its own click.
    static func controlFrames(in root: NSView) -> [CGRect] {
        let roles: Set<NSAccessibility.Role> = [.button, .menuButton, .popUpButton, .checkBox, .radioButton, .slider, .link]
        return objects(in: root).compactMap { object -> CGRect? in
            guard let native = object as? any NSAccessibilityElementProtocol else { return nil }
            let element = Element(native: native, object: object)
            return element.role.map(roles.contains) == true ? element.frame : nil
        }
    }

    static func contains(_ identifier: String, in root: NSView) -> Bool { control(identifier, in: root) != nil }

    static func displayedStrings(in root: NSView) -> Set<String> {
        var found: Set<String> = []
        for object in objects(in: root) {
            let candidates = [value("accessibilityLabel", of: object) as? String,
                              value("accessibilityTitle", of: object) as? String,
                              value("accessibilityValue", of: object) as? String,
                              (object as? NSButton)?.title, (object as? NSTextField)?.stringValue]
            for case let text? in candidates where !text.isEmpty { found.insert(text) }
        }
        return found
    }

    static func press(_ identifier: String, in root: NSView) -> Bool {
        guard let element = control(identifier, in: root) else { return false }
        return send(to: element, in: root)
    }

    static func send(to element: any NSAccessibilityProtocol, in root: NSView,
                     unitPoint: CGPoint = CGPoint(x: 0.5, y: 0.5), releaseAt: CGPoint? = nil) -> Bool {
        send(frame: element.accessibilityFrame(), id: element.accessibilityIdentifier(),
             in: root, unitPoint: unitPoint, releaseAt: releaseAt)
    }

    static func send(to element: Element, in root: NSView,
                     unitPoint: CGPoint = CGPoint(x: 0.5, y: 0.5), releaseAt: CGPoint? = nil) -> Bool {
        send(frame: element.frame, id: element.id, in: root, unitPoint: unitPoint, releaseAt: releaseAt)
    }

    private static func send(frame: CGRect, id: String?, in root: NSView,
                             unitPoint: CGPoint, releaseAt: CGPoint?) -> Bool {
        func reject(_ stage: String) -> Bool {
            let point = root.window.map { root.convert($0.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY)), from: nil) }
            print("D_HOSTING_CONTROL", id ?? "no-id", stage,
                "frame", frame, "rootPoint", String(describing: point), "bounds", root.bounds,
                "window", root.window?.windowNumber ?? -1, "visible", root.window?.isVisible ?? false)
            return false
        }
        guard let window = root.window else { return reject("no-window") }
        guard frame.width > 0, frame.height > 0,
              frame.minX.isFinite, frame.minY.isFinite else { return reject("invalid-frame") }
        func location(_ unit: CGPoint) -> CGPoint {
            window.convertPoint(fromScreen: CGPoint(x: frame.minX + frame.width * unit.x,
                y: frame.minY + frame.height * unit.y))
        }
        let point = location(unitPoint)
        let releasePoint = releaseAt.map(location) ?? point
        guard root.bounds.contains(root.convert(point, from: nil)) else { return reject("outside-root") }
        return send(from: point, to: releaseAt == nil ? nil : releasePoint, in: window)
    }

    /// Coordinates are in the event window. Queue release before down as a native
    /// AppKit control may synchronously track drag/up when it receives mouse-down.
    static func send(from point: CGPoint, to destination: CGPoint?, in window: NSWindow) -> Bool {
        let releasePoint = destination ?? point
        func reject(_ reason: String) -> Bool {
            print("D_HOSTING_GESTURE", reason, "window", window.windowNumber,
                  "from", point, "to", releasePoint)
            return false
        }
        // AppKit's queued mouse event number round-trips as a signed 16-bit value.
        // Keep the exact identity check; generate an identity representable by that queue.
        let identity = Int.random(in: 1...Int(Int16.max))
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: type == .leftMouseDown ? point : releasePoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: identity, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return reject("event-nil") }
        // Queue the complete pair before dispatch: a native control may consume
        // mouse-up synchronously in its mouse-down tracking loop.
        let drag = destination == nil ? nil : event(.leftMouseDragged)
        guard destination == nil || drag != nil else { return reject("drag-event-nil") }
        NSApp.postEvent(up, atStart: true)
        if let drag { NSApp.postEvent(drag, atStart: true) }
        NSApp.postEvent(down, atStart: true)
        guard let queued = NSApp.nextEvent(matching: .leftMouseDown,
            until: Date(timeIntervalSinceNow: 0.1), inMode: .default, dequeue: true) else { return reject("dequeue-empty") }
        guard queued.windowNumber == window.windowNumber, queued.eventNumber == identity else {
            // Preserve the identity guard; record the actual factory/queue boundary once it fails.
            for (name, value) in [("down", down), ("up", up), ("queued", queued)] {
                print("D_HOSTING_EVENT", name, "requested", identity, "targetWindow", window.windowNumber,
                      "type", value.type.rawValue, "window", value.windowNumber, "number", value.eventNumber,
                      "timestamp", value.timestamp, "location", value.locationInWindow, "sameDown", value === down)
            }
            NSApp.postEvent(queued, atStart: true)
            return reject("identity-mismatch")
        }
        NSApp.sendEvent(queued)
        for _ in 0..<(destination == nil ? 1 : 2) {
            guard let remaining = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                until: Date(timeIntervalSinceNow: 0.1), inMode: .default, dequeue: true) else { break }
            guard remaining.windowNumber == window.windowNumber, remaining.eventNumber == identity else {
                NSApp.postEvent(remaining, atStart: true)
                // Do not claim a negative hit assertion passed when delivery is
                // ambiguous. The unrelated event remains queued for its owner.
                return false
            }
            NSApp.sendEvent(remaining)
        }
        return true
    }
}
