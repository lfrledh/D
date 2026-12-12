import AppKit
import DWorkbench
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The lease travels with the import items, past the synchronous applyItems call.
/// Producers also retain it until their callbacks finish, including after owner loss.
final class QuickDropStagingDirectory: Sendable {
    let root: URL
    let incoming: URL

    init(parent: URL = FileManager.default.temporaryDirectory) throws {
        root = parent.appendingPathComponent("D-QuickDrop-" + UUID().uuidString, isDirectory: true)
        incoming = root.appendingPathComponent("Incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do { try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false) }
        catch { try? FileManager.default.removeItem(at: root); throw error }
    }

    func stage(_ source: URL, copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) throws -> QuickStagedDropFile {
        guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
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
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }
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
        guard !providers.isEmpty, providers.allSatisfy({
            !$0.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier)
            && (!$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.registeredTypeIdentifiers.contains(UTType.url.identifier))
            && $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }) else { return nil }
        let directory = try QuickDropStagingDirectory()
        return try providers.map { provider in
            let types = provider.registeredTypeIdentifiers
            guard let type = types.first(where: { $0 == UTType.png.identifier || $0 == UTType.jpeg.identifier }) else {
                guard let image = imageType(types) else {
                    throw WorkflowIssue("Missing image data", code: "viewer.imageUnreadable")
                }
                return begin(provider, type: image, directory: directory)
            }
            // Browser items can also offer a web address. Copy the actual image before
            // the provider goes away. Never fetch the URL or rename a different format.
            if !types.contains(UTType.url.identifier) { return begin(provider, type: type, directory: directory) }
            let stream = AsyncThrowingStream<QuickStagedDropFile, Error> { sink in
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                    do {
                        if let error { throw error }
                        guard let data, !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
                        let file = directory.root.appendingPathComponent(UUID().uuidString)
                            .appendingPathExtension(type == UTType.png.identifier ? "png" : "jpg")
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
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.deletingLastPathComponent() == directory.incoming.resolvingSymlinksInPath().standardizedFileURL else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            // AppKit coordinates this callback. Copy before relinquishing
            // its read; the existing importer consumes the private copy later.
            continuation.yield(try directory.stage(url))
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

    static func accepts(_ pasteboard: NSPasteboard, external: Bool) -> Bool {
        guard external, !WorkflowCanvasTransfer.isInternal(pasteboard),
              let items = pasteboard.pasteboardItems, !items.isEmpty else { return false }
        // Check the entire gesture before constructing even one receiver. An
        // internal/mixed D transfer must never reach NSFilePromiseReceiver.
        return items.allSatisfy { item in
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
                let type = UTType($0) ?? (legacy ? UTType(filenameExtension: $0) : nil)
                return type?.conforms(to: .image) == true
            }
        }
    }

    static func begin(_ pasteboard: NSPasteboard, external: Bool) throws -> [QuickDropFileRead] {
        guard accepts(pasteboard, external: external),
              let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty,
              receivers.allSatisfy({ !$0.fileTypes.isEmpty && $0.fileTypes.allSatisfy { UTType($0)?.conforms(to: .image) == true } }) else {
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
