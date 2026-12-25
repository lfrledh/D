// D-RC-01 B11 · macOS 26, Swift 6. From the repository root:
// swiftc -swift-version 6 -target arm64-apple-macosx26.0 scripts/acceptance/rc01/DragSource.swift -o "$TMPDIR/DragSource"
// "$TMPDIR/DragSource" /absolute/fixture/directory MODE
// MODE      web    png      jpeg      webp       avif       heic       tiff       animated
// Input     —      png.png  jpeg.jpg  webp.webp  avif.avif  heic.heic  tiff.tiff  animated.gif (2+ frames)
// Drag the colored square once by hand. Use a fresh destination under the Darwin
// user temp directory or /private/tmp, or the signed RC QA container inbox.
// stdout is flushed JSON Lines. ready: mode, pid, windowNumber, title, x/y (center
// in points from primary screen top left), windowX/windowY (from window top left).
// ended: mode, operation, operationRaw (NSDragOperation mask), dragCount,
// promiseRequests, promiseWrites, failures. A copy can precede its promise by up
// to 10 s. "none" includes rejection (expected for web) and user cancellation.
// Exit 0 = source finished, 1 = source/promise failure, 2 = error before ready
// (event "error", failures). Receiver behavior must be observed separately.

import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

private func emit(_ fields: [String: Any]) {
    guard let json = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) else {
        print(#"{"event":"error","failures":["json"]}"#)
        fflush(nil)
        exit(2)
    }
    print(String(decoding: json, as: UTF8.self))
    fflush(nil)
}

private enum Failure: Error {
    case arguments, unsafePath, invalidFixture, invalidAnimation, unsupportedType
    case pasteboard, noScreen, duplicatePromise, invalidDestination, promiseTimeout
    case system(String, Int32)
}

private enum Mode: String {
    case web, png, jpeg, webp, avif, heic, tiff, animated

    var name: String {
        switch self {
        case .web: ""
        case .jpeg: "jpeg.jpg"
        case .animated: "animated.gif"
        default: "\(rawValue).\(rawValue)"
        }
    }

    var isPromise: Bool { self == .webp || self == .avif || self == .heic }

    var type: UTType? {
        switch self {
        case .web: .url
        case .png: .png
        case .jpeg: .jpeg
        case .webp: .webP
        case .avif: UTType(filenameExtension: "avif", conformingTo: .image)
        case .heic: .heic
        case .tiff: .tiff
        case .animated: .gif
        }
    }
}

// Handle the system aliases lexically. Never resolve links supplied in a path.
private func localPath(_ path: String) throws -> String {
    // POSIX splits bytes on '/', even next to a combining character.
    guard !path.isEmpty, !path.utf8.contains(0),
          !path.utf8.split(separator: 0x2F).contains(where: { $0.elementsEqual("..".utf8) }) else {
        throw Failure.unsafePath
    }
    if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { return "/private" + path }
    return path
}

private func readFixture(_ mode: Mode, directory: String) throws -> Data {
    guard mode != .web else { return Data() }
    let path = try localPath(directory)
    let root = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard root >= 0 else { throw Failure.system("directory", errno) }
    defer { Darwin.close(root) }
    let fd = Darwin.openat(root, mode.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.system("open", errno) }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          info.st_nlink == 1, info.st_size > 0,
          let data = try input.readToEnd(), data.count == info.st_size else {
        throw Failure.invalidFixture
    }
    if mode == .animated {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier,
              CGImageSourceGetCount(source) > 1 else { throw Failure.invalidAnimation }
    }
    return data
}

private func writeFixture(_ data: Data, name: String, to url: URL) throws {
    guard url.isFileURL, (url.host ?? "").isEmpty, !url.hasDirectoryPath,
          url.query == nil, url.fragment == nil, url.lastPathComponent == name else {
        throw Failure.invalidDestination
    }
    let path = try localPath(url.path(percentEncoded: false))
    // TMPDIR can be overridden by the caller. Ask Darwin for the actual root.
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    guard length > 1, length <= buffer.count else { throw Failure.invalidDestination }
    let temp = try localPath(String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) },
                                   as: UTF8.self))
    let prefix = NSHomeDirectory() + "/Library/Containers/first-test.D.preview.rc01qav"
    let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
    let inbox = path.hasPrefix(prefix) && parts.count == 6 &&
        parts[0].count == 8 && parts[0].allSatisfy(\.isHexDigit) &&
        parts[1] == "Data" && parts[2] == "tmp" && parts[3].hasPrefix("D-QuickDrop-") &&
        UUID(uuidString: String(parts[3].dropFirst(12))) != nil && parts[4] == "Incoming"
    let temporaryInbox = [temp.hasSuffix("/") ? temp : temp + "/", "/private/tmp/"].contains { prefix in
        guard path.hasPrefix(prefix) else { return false }
        let components = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        return components.count == 3 && components[0].hasPrefix("D-QuickDrop-") &&
            UUID(uuidString: String(components[0].dropFirst(12))) != nil && components[1] == "Incoming"
    }
    // SwiftUI may mediate a file promise itself, under the receiving QA
    // sandbox. Keep the exact receiver, generated directory and filename gates.
    let swiftUI = "com.apple.SwiftUI.filePromises-"
    let mediated = path.hasPrefix(prefix) && parts.count == 6 &&
        parts[0].count == 8 && parts[0].allSatisfy(\.isHexDigit) &&
        parts[1] == "Data" && parts[2] == "Library" && parts[3] == "Caches" &&
        parts[4].hasPrefix(swiftUI) && UUID(uuidString: String(parts[4].dropFirst(swiftUI.count))) != nil
    guard path.hasSuffix("/" + name), temporaryInbox || inbox || mediated else {
        throw Failure.invalidDestination
    }
    // Validate every component and create exclusively in one syscall. Never
    // truncate, replace or unlink anything, even on a short write or close error.
    let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.system("create", errno) }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try output.write(contentsOf: data)
    try output.close()
}

@MainActor
private final class DragSquare: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    let mode: Mode
    private let bytes: Data
    private let badge: NSImage
    private var writer: (any NSPasteboardWriting)?
    private var pressed = false
    private var dragCount = 0
    private var requests = 0
    private var writes = 0
    private var failures: [String] = []
    private var result: NSDragOperation?

    init(mode: Mode, bytes: Data) throws {
        self.mode = mode
        self.bytes = bytes
        let size = NSSize(width: 112, height: 112)
        badge = NSImage(size: size, flipped: false) { @Sendable rect in
            NSColor(srgbRed: 1, green: 0.72, blue: 0.12, alpha: 1).setFill()
            rect.fill()
            let label = mode.rawValue.uppercased() as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 16), .foregroundColor: NSColor.black
            ]
            let text = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: rect.midX - text.width / 2, y: rect.midY - text.height / 2),
                       withAttributes: attributes)
            return true
        }
        super.init(frame: NSRect(origin: .zero, size: size))
        guard let type = mode.type else { throw Failure.unsupportedType }
        if mode.isPromise {
            writer = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        } else {
            let item = NSPasteboardItem()
            if mode == .web || mode == .png || mode == .jpeg {
                guard item.setString("https://example.invalid/b11/", forType: .URL) else {
                    throw Failure.pasteboard
                }
            }
            if mode != .web {
                guard item.setData(bytes, forType: NSPasteboard.PasteboardType(type.identifier)) else {
                    throw Failure.pasteboard
                }
            }
            writer = item
        }
    }

    required init?(coder: NSCoder) { return nil }

    override func draw(_ dirtyRect: NSRect) { badge.draw(in: bounds) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) { pressed = false }

    override func mouseDragged(with event: NSEvent) {
        guard pressed, dragCount == 0, let writer else { return }
        pressed = false
        dragCount += 1
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(bounds, contents: badge)
        _ = beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint,
                         operation: NSDragOperation) {
        result = operation
        if mode.isPromise && operation.contains(.copy) && requests == 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                guard self.requests == 0 else { return }
                self.failures.append(String(describing: Failure.promiseTimeout))
                self.finish()
            }
        } else {
            finishAfterDelivery()
        }
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
        mode.name
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping @Sendable (Error?) -> Void) {
        // AppKit invokes this on the operation queue selected above.
        let failure: Error? = MainActor.assumeIsolated {
            requests += 1
            do {
                guard requests == 1, mode.isPromise else { throw Failure.duplicatePromise }
                try writeFixture(bytes, name: mode.name, to: url)
                writes += 1
                return nil
            } catch {
                failures.append(String(describing: error))
                return error
            }
        }
        completionHandler(failure)
        MainActor.assumeIsolated {
            if result != nil { finishAfterDelivery() }
        }
    }

    private func finishAfterDelivery() {
        // Let AppKit deliver the completion to the receiving process before exit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.finish() }
    }

    private func finish() {
        guard let result else { return }
        emit(["event": "ended", "mode": mode.rawValue, "dragCount": dragCount,
              "operation": result.isEmpty ? "none" : (result == .copy ? "copy" : "other"),
              "operationRaw": result.rawValue, "promiseRequests": requests,
              "promiseWrites": writes, "failures": failures])
        exit(failures.isEmpty ? 0 : 1)
    }
}

@MainActor
private func launch() throws {
    let args = CommandLine.arguments
    guard args.count == 3, let mode = Mode(rawValue: args[2]) else { throw Failure.arguments }
    let bytes = try readFixture(mode, directory: args[1])
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first else { throw Failure.noScreen }
    let square = try DragSquare(mode: mode, bytes: bytes)
    let panel = NSPanel(contentRect: square.frame,
                        styleMask: [.titled, .utilityWindow, .hudWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.title = "B11 · \(mode.rawValue)"
    panel.isMovable = false
    panel.hidesOnDeactivate = false
    panel.level = .floating
    panel.contentView = square
    panel.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 16, y: screen.visibleFrame.maxY - 16))
    panel.orderFrontRegardless()
    panel.displayIfNeeded()
    let center = panel.convertPoint(toScreen: square.convert(NSPoint(x: square.bounds.midX,
                                                                     y: square.bounds.midY), to: nil))
    emit(["event": "ready", "mode": mode.rawValue, "pid": getpid(),
          "windowNumber": panel.windowNumber, "title": panel.title,
          "x": center.x - screen.frame.minX, "y": screen.frame.maxY - center.y,
          "windowX": center.x - panel.frame.minX, "windowY": panel.frame.maxY - center.y])
    withExtendedLifetime(panel) { app.run() }
}

do {
    try launch()
} catch {
    emit(["event": "error", "failures": [String(describing: error)]])
    exit(2)
}
