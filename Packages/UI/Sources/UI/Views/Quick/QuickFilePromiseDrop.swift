import AppKit
import Darwin
import DWorkbench
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The lease travels with the import items, past the synchronous applyItems call.
/// Producers also retain it until their callbacks finish, including after owner loss.
final class QuickDropStagingDirectory: Sendable {
    let root: URL
    let incoming: URL
    private let rootFD: Int32
    private let incomingFD: Int32
    private let resolvedInbox: String

    init(parent: URL = FileManager.default.temporaryDirectory) throws {
        root = parent.appendingPathComponent("D-QuickDrop-" + UUID().uuidString, isDirectory: true)
        incoming = root.appendingPathComponent("Incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let owner = Darwin.open(root.path, flags)
        guard owner >= 0 else {
            let error = Self.fileError()
            _ = rmdir(root.path)
            throw error
        }
        do {
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false)
            let inbox = openat(owner, "Incoming", flags)
            guard inbox >= 0 else { throw Self.fileError() }
            rootFD = owner
            incomingFD = inbox
            resolvedInbox = incoming.resolvingSymlinksInPath().path
        } catch {
            if Self.matches(root, owner) { try? FileManager.default.removeItem(at: root) }
            Darwin.close(owner)
            throw error
        }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func matches(_ directory: URL, _ descriptor: Int32) -> Bool {
        var named = stat(), pinned = stat()
        return lstat(directory.path, &named) == 0 && fstat(descriptor, &pinned) == 0 &&
            named.st_dev == pinned.st_dev && named.st_ino == pinned.st_ino
    }

    private static func localFile(_ url: URL) -> Bool {
        url.isFileURL && ((url.host ?? "").isEmpty || url.host == "localhost") &&
            !["", ".", ".."].contains(url.lastPathComponent) && !url.lastPathComponent.contains("/") &&
            !url.path.utf8.contains(0)
    }

    func checkRoot() throws {
        guard Self.matches(root, rootFD) else { throw CocoaError(.fileReadUnsupportedScheme) }
    }

    private static func boundedCopy(_ source: URL, _ destination: URL) throws {
        let file = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw fileError() }
        defer { Darwin.close(file) }
        try boundedCopy(file, destination)
    }

    private static func boundedCopy(_ file: Int32, _ destination: URL) throws {
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard info.st_size <= ImportedStillImage.maximumBytes else { throw ImportedStillImage.byteLimit }
        let output = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw fileError() }
        defer { Darwin.close(output) }
        var remaining = Int(info.st_size)
        var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
        while remaining > 0 {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, min(remaining, $0.count)) }
            guard n > 0 else { throw n < 0 ? fileError() as Error : CocoaError(.fileReadCorruptFile) }
            try buffer.withUnsafeBytes {
                var offset = 0
                while offset < n {
                    let count = Darwin.write(output, $0.baseAddress?.advanced(by: offset), n - offset)
                    guard count > 0 else { throw fileError() }
                    offset += count
                }
            }
            remaining -= n
        }
        var after = stat()
        guard fstat(file, &after) == 0, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw CocoaError(.fileReadCorruptFile) }
    }

    func stage(_ source: URL, copy: (URL, URL) throws -> Void = QuickDropStagingDirectory.boundedCopy) throws -> QuickStagedDropFile {
        try checkRoot()
        guard Self.localFile(source) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            try copy(source, destination)
            return QuickStagedDropFile(url: destination, directory: self)
        } catch {
            // copyItem can leave a partial destination. Only remove our own folder.
            if Self.matches(root, rootFD) { try? FileManager.default.removeItem(at: folder) }
            throw error
        }
    }

    /// The sender controls the promised name and can change the entry during
    /// the callback. Only copy a direct child opened in the original inbox.
    func stagePromise(_ url: URL) throws -> QuickStagedDropFile {
        guard Self.localFile(url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let parent = url.deletingLastPathComponent().path
        guard parent == incoming.path || parent == resolvedInbox,
              Self.matches(incoming, incomingFD) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let file = openat(incomingFD, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Self.fileError() }
        defer { Darwin.close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try stage(incoming.appendingPathComponent(url.lastPathComponent)) { _, destination in
            try Self.boundedCopy(file, destination)
        }
    }

    deinit {
        if Self.matches(root, rootFD) { try? FileManager.default.removeItem(at: root) }
        Darwin.close(incomingFD)
        Darwin.close(rootFD)
    }
}

struct QuickStagedDropFile: Sendable {
    let url: URL
    let directory: QuickDropStagingDirectory
}

struct QuickDropFileRead {
    let count: Int
    let results: AsyncThrowingStream<QuickStagedDropFile, Error>
    var receiver: NSFilePromiseReceiver? = nil

    /// The provider's temporary URL expires when its completion returns.
    @MainActor static func begin(_ provider: NSItemProvider, type: String,
                                 directory: QuickDropStagingDirectory) -> Self {
        let results = AsyncThrowingStream<QuickStagedDropFile, Error> { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    if let error { throw error }
                    guard let url else { throw CocoaError(.fileReadUnknown) }
                    continuation.yield(try directory.stage(url))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
        return Self(count: 1, results: results)
    }

    @MainActor static func consume(_ reads: [Self], isCurrent: () -> Bool) async throws -> [QuickStagedDropFile] {
        defer { withExtendedLifetime(reads) {} }
        var files: [QuickStagedDropFile] = []
        for read in reads {
            var iterator = read.results.makeAsyncIterator()
            for _ in 0..<read.count {
                guard let file = try await iterator.next() else { throw CancellationError() }
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                files.append(file)
            }
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return files
    }

    @MainActor static func beginImages(_ providers: [NSItemProvider]) throws -> [Self]? {
        // Inspect the entire gesture before starting the first asynchronous read.
        // A browser may supply the address on the image or as a separate item.
        var offers: [(provider: NSItemProvider, type: String, asData: Bool)] = []
        var hasCompanionLink = false
        for provider in providers {
            let identifiers = provider.registeredTypeIdentifiers
            guard !provider.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier) else { return nil }
            if StillImageDrop.isWebOnly(identifiers) {
                hasCompanionLink = true
                continue
            }
            let web = StillImageDrop.hasWebAddress(identifiers)
            guard web || !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
            guard let type = StillImageDrop.imageOffers(identifiers).first else { return nil }
            // Abstract or unregistered types have no trustworthy file suffix.
            offers.append((provider, type, web || imageType([type]) == nil))
        }
        guard !offers.isEmpty else { return nil }
        let directory = try QuickDropStagingDirectory()
        return offers.map { provider, type, asData in
            if !asData && !hasCompanionLink { return begin(provider, type: type, directory: directory) }
            let suffix = UTType(type)?.preferredFilenameExtension
            let stream = AsyncThrowingStream<QuickStagedDropFile, Error> { sink in
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                    do {
                        if let error { throw error }
                        guard let data, !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
                        guard data.count <= ImportedStillImage.maximumBytes else { throw ImportedStillImage.byteLimit }
                        try directory.checkRoot()
                        var file = directory.root.appendingPathComponent(UUID().uuidString)
                        if let suffix, suffix.allSatisfy({ $0.isLetter || $0.isNumber }) {
                            file.appendPathExtension(suffix)
                        }
                        let space = try directory.root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                        if let available = space.volumeAvailableCapacity, data.count >= available {
                            throw CocoaError(.fileWriteOutOfSpace)
                        }
                        try data.write(to: file, options: .withoutOverwriting)
                        sink.yield(QuickStagedDropFile(url: file, directory: directory))
                        sink.finish()
                    } catch { sink.finish(throwing: error) }
                }
            }
            return Self(count: 1, results: stream)
        }
    }

    static func receivePromised(_ url: URL, error: Error?, directory: QuickDropStagingDirectory,
                                continuation: AsyncThrowingStream<QuickStagedDropFile, Error>.Continuation) {
        do {
            if let error { throw error }
            // AppKit coordinates this callback. Copy before relinquishing
            // its read; the existing importer consumes the private copy later.
            continuation.yield(try directory.stagePromise(url))
        } catch { continuation.finish(throwing: error) }
    }

    static func imageType(_ identifiers: [String]) -> String? {
        identifiers.first {
            guard let type = UTType($0) else { return false }
            return type != .image && !type.isDynamic && type.conforms(to: .image) && type.preferredFilenameExtension != nil
        }
    }
}

@MainActor enum QuickFilePromiseAdmission {
    // Public pasteboard types from the installed HIServices Pasteboard.h.
    static let promisedURL = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")
    static let promisedContent = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type")
    // NSPasteboardItem accepts UTI names. Older providers declare the legacy
    // pasteboard tag; AppKit exposes its data-conforming UTI when reading items.
    static let legacyFiles = UTType(tag: NSPasteboard.PasteboardType.filePromise.rawValue,
        tagClass: UTTagClass(rawValue: "com.apple.nspboard-type"), conformingTo: .data)
        .map { NSPasteboard.PasteboardType($0.identifier) } ?? .filePromise
    private static let receiverTypes = Set(NSFilePromiseReceiver.readableDraggedTypes)
        .subtracting([promisedContent.rawValue, legacyFiles.rawValue])

    static func isPromiseType(_ identifier: String) -> Bool {
        identifier == promisedURL.rawValue || identifier == promisedContent.rawValue ||
            identifier == legacyFiles.rawValue || identifier == NSPasteboard.PasteboardType.filePromise.rawValue ||
            receiverTypes.contains(identifier)
    }

    static func accepts(_ pasteboard: NSPasteboard, external: Bool) -> Bool {
        guard external, !WorkflowCanvasTransfer.isInternal(pasteboard),
              let items = pasteboard.pasteboardItems, !items.isEmpty else { return false }
        // Check the entire gesture before constructing even one receiver. An
        // internal/mixed D transfer must never reach NSFilePromiseReceiver.
        let promises = items.filter { !StillImageDrop.isWebOnly($0.types.map(\.rawValue)) }
        return !promises.isEmpty && promises.allSatisfy { item in
            guard !item.types.contains(.init(UTType.workflowCanvasItem.identifier)),
                  !item.types.contains(.fileURL) || item.types.contains(promisedURL) else { return false }
            let types: [String]
            let legacy: Bool
            let hasPromise = item.types.contains(promisedURL) || item.types.contains { receiverTypes.contains($0.rawValue) }
            if hasPromise, item.types.contains(promisedContent),
               let type = item.string(forType: promisedContent) {
                types = [type]; legacy = false
            } else if item.types.contains(legacyFiles), let promised = item.propertyList(forType: legacyFiles) as? [String] {
                types = promised; legacy = true
            } else { return false }
            return !types.isEmpty && types.allSatisfy {
                StillImageDrop.isImage($0) || (legacy && UTType(filenameExtension: $0)?.conforms(to: .image) == true)
            }
        }
    }

    static func begin(_ pasteboard: NSPasteboard, external: Bool) throws -> [QuickDropFileRead] {
        guard accepts(pasteboard, external: external),
              let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty,
              receivers.allSatisfy({ !$0.fileTypes.isEmpty && $0.fileTypes.allSatisfy { StillImageDrop.isImage($0) } }) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let directory = try QuickDropStagingDirectory()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return receivers.map { receiver in
            let (results, continuation) = AsyncThrowingStream<QuickStagedDropFile, Error>.makeStream()
            // Must run on performDragOperation's stack, before returning to AppKit.
            // All receivers share this destination (NSFilePromiseReceiver.h).
            receiver.receivePromisedFiles(atDestination: directory.incoming, options: [:], operationQueue: queue) { @Sendable url, error in
                QuickDropFileRead.receivePromised(url, error: error, directory: directory, continuation: continuation)
            }
            // fileTypes is NOT a file count for legacy promises. The SDK documents
            // fileNames as populated after receivePromisedFiles calls in the promise.
            let count = receiver.fileNames.count
            if count == 0 { continuation.finish(throwing: CocoaError(.fileReadUnknown)) }
            return QuickDropFileRead(count: max(1, count), results: results, receiver: receiver)
        }
    }
}

/// A local background destination, registered only for promised-file types.
/// SwiftUI keeps ordinary URL/internal drops and all normal mouse hit testing.
struct QuickFilePromiseDrop: NSViewRepresentable {
    let enabled: Bool
    let hover: @MainActor (CGPoint) -> Bool
    let leave: @MainActor () -> Void
    let receive: @MainActor ([QuickDropFileRead], CGPoint) -> Bool
    let failure: @MainActor (Error) -> Void

    func makeNSView(context: Context) -> QuickFilePromiseDropView { QuickFilePromiseDropView() }
    func updateNSView(_ view: QuickFilePromiseDropView, context: Context) {
        view.hover = hover; view.leave = leave; view.receive = receive; view.failure = failure
        if enabled { view.registerForDraggedTypes(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }) }
        else { view.unregisterDraggedTypes() }
    }
    static func dismantleNSView(_ view: QuickFilePromiseDropView, coordinator: ()) {
        view.unregisterDraggedTypes()
        view.hover = nil; view.leave = nil; view.receive = nil; view.failure = nil
    }
}

@MainActor final class QuickFilePromiseDropView: NSView {
    var hover: (@MainActor (CGPoint) -> Bool)?
    var leave: (@MainActor () -> Void)?
    var receive: (@MainActor ([QuickDropFileRead], CGPoint) -> Bool)?
    var failure: (@MainActor (Error) -> Void)?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func accepts(_ sender: NSDraggingInfo) -> Bool {
        !registeredDraggedTypes.isEmpty && !isHiddenOrHasHiddenAncestor && window != nil &&
            sender.draggingSourceOperationMask.contains(.copy) &&
            QuickFilePromiseAdmission.accepts(sender.draggingPasteboard, external: sender.draggingSource == nil)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender), hover?(convert(sender.draggingLocation, from: nil)) == true else { return [] }
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { leave?() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { draggingUpdated(sender) == .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { leave?() }
        guard prepareForDragOperation(sender), let receive else { return false }
        do {
            let reads = try QuickFilePromiseAdmission.begin(sender.draggingPasteboard, external: sender.draggingSource == nil)
            return receive(reads, convert(sender.draggingLocation, from: nil))
        } catch { failure?(error); return false }
    }
}
