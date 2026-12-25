import AppKit
import Foundation
import DWorkbench
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import UI

@Suite("D-FIX-05 drop reads and promised images", .serialized) @MainActor
struct QuickFilePromiseDropTests {
    @Test func allDataReadsStartBeforeReturningAndCompleteInSourceOrder() async throws {
        let providers = [DeferredDropProvider(), DeferredDropProvider()]
        let reads = providers.map { WorkflowCanvasTransfer.beginDataRead($0, type: .fileURL) }
        // Override records API entry, not the later provider registration callback.
        #expect(providers.allSatisfy { $0.requested == [UTType.fileURL.identifier] })
        providers[1].finishData(Data("second".utf8))
        providers[0].finishData(Data("first".utf8))
        var received: [Data] = []
        for read in reads { received.append(try await WorkflowCanvasTransfer.consumeDataRead(read)) }
        #expect(received == [Data("first".utf8), Data("second".utf8)])
    }

    @Test func concreteImageFileIsCopiedInsideCallbackAndLeaseSurvivesImportHandoff() async throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let source = parent.appendingPathComponent("original.png")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: source)
        let provider = DeferredDropProvider()
        let items = try await stagedItems(provider: provider, source: source, parent: parent)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(items.count == 1)
        let url = try #require(items.first?.fileURL)
        #expect(try Data(contentsOf: url) == bytes)
        // The producer/read have returned, but the async import action owns items.
        await Task.yield()
        #expect(FileManager.default.fileExists(atPath: url.path))
        withExtendedLifetime(items) {}
    }

    private func stagedItems(provider: DeferredDropProvider, source: URL, parent: URL) async throws -> [QuickInputImport.Item] {
        let directory = try QuickDropStagingDirectory(parent: parent)
        let read = QuickDropFileRead.begin(provider, type: UTType.png.identifier, directory: directory)
        #expect(provider.requested == [UTType.png.identifier])
        provider.finishFile(source)
        // Model Foundation deleting its URL as soon as our callback returns.
        try FileManager.default.removeItem(at: source)
        return try await QuickDropFileRead.consume([read], isCurrent: { true }).map(QuickInputImport.Item.stagedFile)
    }

    @Test func ownerLossBetweenCallbacksDiscardsWholeBatchAndCleansPartialStaging() async throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let source = parent.appendingPathComponent("source.png")
        try Data([7]).write(to: source)
        let root = try await abandonAfterFirstCallback(source: source, parent: parent)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(try Data(contentsOf: source) == Data([7]))
    }

    private func abandonAfterFirstCallback(source: URL, parent: URL) async throws -> URL {
        let directory = try QuickDropStagingDirectory(parent: parent)
        let providers = [DeferredDropProvider(), DeferredDropProvider()]
        let reads = providers.map { QuickDropFileRead.begin($0, type: UTType.png.identifier, directory: directory) }
        providers[0].finishFile(source)
        let gate = DropOwnerGate()
        let task = Task {
            try await QuickDropFileRead.consume(reads) {
                gate.checked()
                return gate.current
            }
        }
        await gate.waitForFirstCheck()
        gate.current = false
        providers[1].finishFile(source)
        do { _ = try await task.value; Issue.record("A stale owner received files") }
        catch is CancellationError { }
        return directory.root
    }

    @Test func failedProviderAfterOneStagedFileCleansBatchAndPreservesOriginal() async throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let source = parent.appendingPathComponent("source.png")
        try Data([9]).write(to: source)
        let root = try await failedBatch(source: source, parent: parent)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(try Data(contentsOf: source) == Data([9]))
    }

    private func failedBatch(source: URL, parent: URL) async throws -> URL {
        let directory = try QuickDropStagingDirectory(parent: parent)
        let providers = [DeferredDropProvider(), DeferredDropProvider()]
        let reads = providers.map { QuickDropFileRead.begin($0, type: UTType.png.identifier, directory: directory) }
        providers[0].finishFile(source)
        providers[1].finishFile(nil, error: CocoaError(.fileReadCorruptFile))
        do { _ = try await QuickDropFileRead.consume(reads, isCurrent: { true }); Issue.record("Provider error was lost") }
        catch { #expect((error as NSError).code == CocoaError.fileReadCorruptFile.rawValue) }
        return directory.root
    }

    @Test func cancellationKeepsProducerDirectoryUntilLateCallbackThenCleansIt() async throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let source = parent.appendingPathComponent("late.png")
        try Data([8]).write(to: source)
        let provider = DeferredDropProvider()
        let root = try await cancelBeforeCompletion(provider, parent: parent)
        // An in-flight producer must never write into a directory we removed.
        #expect(FileManager.default.fileExists(atPath: root.path))
        provider.finishFile(source)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(try Data(contentsOf: source) == Data([8]))
    }

    private func cancelBeforeCompletion(_ provider: DeferredDropProvider, parent: URL) async throws -> URL {
        let directory = try QuickDropStagingDirectory(parent: parent)
        let read = QuickDropFileRead.begin(provider, type: UTType.png.identifier, directory: directory)
        let task = Task { try await QuickDropFileRead.consume([read], isCurrent: { true }) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled drop completed") }
        catch is CancellationError { }
        return directory.root
    }

    @Test func oversizeSourceRejectedBeforeStaging() throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = try QuickDropStagingDirectory(parent: parent)
        let file = parent.appendingPathComponent("large.png")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ImportedStillImage.maximumBytes + 1))
        try handle.close()
        do {
            _ = try directory.stage(file)
            Issue.record("Oversize source was copied")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "rc.image.bytes" && issue.arguments?["limit"] == "64 MiB")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.root.path) == ["Incoming"])
    }

    @Test func failedCopyRemovesPartiallyWrittenDestinationAndRejectsSymlinks() throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = try QuickDropStagingDirectory(parent: parent)
        let source = parent.appendingPathComponent("source.png")
        try Data([1, 2]).write(to: source)
        do {
            _ = try directory.stage(source) { _, destination in
                try Data([1]).write(to: destination)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            Issue.record("Copy failure was lost")
        } catch { #expect((error as NSError).code == CocoaError.fileWriteOutOfSpace.rawValue) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.root.path) == ["Incoming"])
        let link = parent.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(throws: (any Error).self) { try directory.stage(link) }
        #expect(try Data(contentsOf: source) == Data([1, 2]))
    }

    @Test func promiseOnlyAdmissionRejectsInternalMixedOrdinaryURLAndNonImageData() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func imagePromise() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setString("", forType: QuickFilePromiseAdmission.promisedURL)
            item.setString(UTType.png.identifier, forType: QuickFilePromiseAdmission.promisedContent)
            return item
        }
        let promise = imagePromise()
        board.writeObjects([promise])
        #expect(QuickFilePromiseAdmission.accepts(board, external: true))
        #expect(!promise.types.contains(.fileURL) && !promise.types.contains(.png))
        #expect(!QuickFilePromiseAdmission.accepts(board, external: false))
        #expect(throws: (any Error).self) { try QuickFilePromiseAdmission.begin(board, external: false) }
        let dual = imagePromise()
        dual.setString("", forType: .fileURL)
        board.clearContents(); board.writeObjects([dual])
        #expect(QuickFilePromiseAdmission.accepts(board, external: true))
        let internalItem = NSPasteboardItem()
        internalItem.setData(Data("malformed".utf8), forType: .init(UTType.workflowCanvasItem.identifier))
        board.clearContents(); board.writeObjects([imagePromise(), internalItem])
        #expect(!QuickFilePromiseAdmission.accepts(board, external: true))
        #expect(throws: (any Error).self) { try QuickFilePromiseAdmission.begin(board, external: true) }
        board.clearContents()
        let mixed = imagePromise()
        mixed.setData(Data("internal".utf8), forType: .init(UTType.workflowCanvasItem.identifier))
        board.writeObjects([mixed])
        #expect(!QuickFilePromiseAdmission.accepts(board, external: true))
        board.clearContents(); board.writeObjects([URL(fileURLWithPath: "/fixture/image.png") as NSURL])
        #expect(!QuickFilePromiseAdmission.accepts(board, external: true))
        board.clearContents()
        let invalid = NSPasteboardItem()
        invalid.setString("", forType: QuickFilePromiseAdmission.promisedURL)
        invalid.setString(UTType.pdf.identifier, forType: QuickFilePromiseAdmission.promisedContent)
        board.writeObjects([invalid])
        #expect(!QuickFilePromiseAdmission.accepts(board, external: true))
    }

    @Test func legacyPromiseExtensionsAreCheckedWithoutResolvingThePromise() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (types, accepted) in [(["png", "jpg"], true), (["png", "pdf"], false), ([String](), false)] {
            board.clearContents()
            let item = NSPasteboardItem()
            item.setPropertyList(types, forType: QuickFilePromiseAdmission.legacyFiles)
            board.writeObjects([item])
            #expect(QuickFilePromiseAdmission.accepts(board, external: true) == accepted)
        }
    }

    @Test func standardAppKitPromiseProviderAdvertisesAcceptedImageWithoutMaterialization() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let delegate = DropPromiseDelegate()
        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        board.writeObjects([provider])
        #expect(QuickFilePromiseAdmission.accepts(board, external: true))
        #expect(delegate.writes.withLock { $0 } == 0)
        withExtendedLifetime(delegate) {}
    }

    @Test func concreteRepresentationSelectionDoesNotTreatURLOrAbstractImageAsAFile() {
        #expect(QuickDropFileRead.imageType([UTType.url.identifier, UTType.fileURL.identifier, UTType.image.identifier]) == nil)
        #expect(QuickDropFileRead.imageType([UTType.image.identifier, UTType.jpeg.identifier]) == UTType.jpeg.identifier)
        #expect(QuickDropFileRead.imageType([UTType.png.identifier]) == UTType.png.identifier)
        let view = QuickFilePromiseDropView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        #expect(view.hitTest(NSPoint(x: 50, y: 50)) == nil)
        // Ordinary click hit testing only; actual AppKit drag routing remains J11.
    }

    @Test func imageBeatsWebAddress() async throws {
        let source = DeferredDropProvider()
        for type in [UTType.url, .png] {
            source.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { _ in nil }
        }
        let reads = try #require(try QuickDropFileRead.beginImages([source]))
        #expect(source.requested == [UTType.png.identifier])
        let bytes = Data([1, 2, 3])
        source.finishData(bytes)
        let files = try await QuickDropFileRead.consume(reads, isCurrent: { true })
        let file = try #require(files.first)
        #expect(try Data(contentsOf: file.url) == bytes)
    }

    private func offering(_ identifiers: [String]) -> DeferredDropProvider {
        let source = DeferredDropProvider()
        for identifier in identifiers {
            source.registerDataRepresentation(forTypeIdentifier: identifier, visibility: .all) { _ in nil }
        }
        return source
    }

    @Test func hoverAndRejectionNeverLoadURLsFilesOrInternalTransfers() throws {
        let link = offering([UTType.url.identifier, UTType.html.identifier, UTType.plainText.identifier])
        let file = offering([UTType.fileURL.identifier, UTType.png.identifier])
        let image = offering([UTType.tiff.identifier])
        let local = offering([UTType.workflowCanvasItem.identifier, UTType.jpeg.identifier, UTType.url.identifier])
        #expect(!StillImageDrop.types.contains(.url))
        #expect(!StillImageDrop.types.contains(.fileURL))
        #expect(!StillImageDrop.webOnly([]))
        #expect(StillImageDrop.webOnly([link]))
        #expect(!StillImageDrop.webOnly([link, file]))
        #expect(!StillImageDrop.webOnly([link, image]))
        #expect(!StillImageDrop.webOnly([link, local]))
        #expect(try QuickDropFileRead.beginImages([link]) == nil)
        #expect(try QuickDropFileRead.beginImages([file]) == nil)
        #expect(try QuickDropFileRead.beginImages([image, link, local]) == nil)
        #expect([link, image, file, local].allSatisfy { $0.requested.isEmpty })
    }

    @Test func browserFormatsKeepEncodedBytesAndIgnoreCompanionLinks() async throws {
        let identifiers = [UTType.jpeg.identifier, UTType.heic.identifier, UTType.webP.identifier,
                           "public.avif", UTType.gif.identifier, UTType.tiff.identifier, UTType.bmp.identifier]
        let link = offering([UTType.url.identifier])
        let images = identifiers.map { offering([UTType.url.identifier, $0]) }
        let providers = [link] + images
        #expect(!StillImageDrop.webOnly(providers))
        #expect(providers.allSatisfy { $0.requested.isEmpty })
        let reads = try #require(try QuickDropFileRead.beginImages(providers))
        #expect(link.requested.isEmpty)
        #expect(images.map(\.requested) == identifiers.map { [$0] })
        let payloads = identifiers.map { Data($0.utf8) }
        for index in images.indices.reversed() { images[index].finishData(payloads[index]) }
        let files = try await QuickDropFileRead.consume(reads, isCurrent: { true })
        #expect(try files.map { try Data(contentsOf: $0.url) } == payloads)
    }

    @Test func directTIFFDataNextToLinkSurvivesProviderCallback() async throws {
        let bytes = Data([0x49, 0x49, 42, 0])
        let link = offering([UTType.url.identifier])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.tiff.identifier, visibility: .all) { finish in
            finish(bytes, nil)
            return nil
        }
        let reads = try #require(try QuickDropFileRead.beginImages([link, provider]))
        let files = try await QuickDropFileRead.consume(reads, isCurrent: { true })
        let file = try #require(files.first)
        #expect(try Data(contentsOf: file.url) == bytes)
        #expect(link.requested.isEmpty)
    }

    @Test func renderedPreviewDoesNotHideEncodedGIFOrMaskReadFailure() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        let gif = Data("GIF89a".utf8)
        item.setData(Data([1]), forType: .tiff)
        item.setData(gif, forType: .init(UTType.gif.identifier))
        board.writeObjects([item])
        #expect(StillImageDrop.clipboard(board) == gif)

        let source = offering([UTType.url.identifier, UTType.tiff.identifier, UTType.gif.identifier])
        let reads = try #require(try QuickDropFileRead.beginImages([source]))
        #expect(source.requested == [UTType.gif.identifier])
        source.finishData(Data())
        do {
            _ = try await QuickDropFileRead.consume(reads, isCurrent: { true })
            Issue.record("Empty image silently accepted")
        } catch { #expect((error as NSError).code == CocoaError.fileReadUnknown.rawValue) }
        #expect(source.requested == [UTType.gif.identifier])
    }

    @Test func clipboardOnlyReadsAdvertisedImageBytes() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func link() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setString("https://example.invalid/photo.png", forType: .URL)
            return item
        }
        board.writeObjects([link()])
        #expect(StillImageDrop.webOnly(board))
        #expect(StillImageDrop.clipboard(board) == nil)
        for type in [UTType.png, .jpeg, .tiff, .heic, .gif, .webP, .bmp] {
            let item = NSPasteboardItem()
            let data = Data(type.identifier.utf8)
            item.setData(data, forType: .init(type.identifier))
            board.clearContents()
            board.writeObjects([link(), item])
            #expect(!StillImageDrop.webOnly(board))
            #expect(StillImageDrop.clipboard(board) == data)
        }
        let mixed = link()
        mixed.setData(Data([1]), forType: .png)
        mixed.setData(Data([2]), forType: .init(UTType.workflowCanvasItem.identifier))
        board.clearContents()
        board.writeObjects([mixed])
        #expect(!StillImageDrop.webOnly(board))
        #expect(StillImageDrop.clipboard(board) == nil)
    }

    @Test func promisedBrowserFormatsAreNotWebOnlyAndHoverNeverRequestsFiles() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let delegate = DropPromiseDelegate()
        for identifier in [UTType.webP.identifier, "public.avif", UTType.heic.identifier] {
            let link = NSPasteboardItem()
            link.setString("https://example.invalid/", forType: .URL)
            let provider = NSFilePromiseProvider(fileType: identifier, delegate: delegate)
            board.clearContents()
            board.writeObjects([link, provider])
            #expect(!StillImageDrop.webOnly(board))
            #expect(QuickFilePromiseAdmission.accepts(board, external: true))
            #expect(!QuickFilePromiseAdmission.accepts(board, external: false))
            #expect(delegate.writes.withLock { $0 } == 0)
        }
    }

    @Test func promisedFilesMustBeDirectUnlinkedChildrenOfOriginalInbox() throws {
        let parent = try folder()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: parent) }
        let directory = try QuickDropStagingDirectory(parent: parent)
        let outside = parent.appendingPathComponent("outside.heic")
        try Data([42]).write(to: outside)
        let link = directory.incoming.appendingPathComponent("link.heic")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)
        let hardLink = directory.incoming.appendingPathComponent("alias.heic")
        try manager.linkItem(at: outside, to: hardLink)
        for url in [outside, link, hardLink] {
            #expect(throws: (any Error).self) { try directory.stagePromise(url) }
        }
        try manager.removeItem(at: hardLink)
        try manager.moveItem(at: directory.incoming, to: directory.root.appendingPathComponent("old"))
        try manager.createSymbolicLink(at: directory.incoming, withDestinationURL: parent)
        let redirected = directory.incoming.appendingPathComponent(outside.lastPathComponent)
        #expect(throws: (any Error).self) { try directory.stagePromise(redirected) }
        #expect(try Data(contentsOf: outside) == Data([42]))
    }

    @Test func promisedFilesSurviveHandoffButNotCancellationOrFailure() async throws {
        let parent = try folder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = try QuickDropStagingDirectory(parent: parent)
        let file = directory.incoming.appendingPathComponent("fixture.png")
        let bytes = Data([3, 5, 8])
        try bytes.write(to: file)
        func read(_ error: Error? = nil) -> QuickDropFileRead {
            let (stream, continuation) = AsyncThrowingStream<QuickStagedDropFile, Error>.makeStream()
            QuickDropFileRead.receivePromised(file, error: error, directory: directory, continuation: continuation)
            return QuickDropFileRead(count: 1, results: stream)
        }
        let success = read(), abandoned = read(), failed = read(CocoaError(.fileReadCorruptFile))
        try FileManager.default.removeItem(at: file)
        let files = try await QuickDropFileRead.consume([success], isCurrent: { true })
        let copy = try #require(files.first)
        #expect(try Data(contentsOf: copy.url) == bytes)
        do { _ = try await QuickDropFileRead.consume([abandoned], isCurrent: { false }); Issue.record("Stale owner accepted") }
        catch { #expect(error is CancellationError) }
        do { _ = try await QuickDropFileRead.consume([failed], isCurrent: { true }); Issue.record("Missing provider failure") }
        catch { #expect((error as NSError).code == CocoaError.fileReadCorruptFile.rawValue) }
    }

    @Test func bannerAvoidsSelectedNode() {
        let area = CGRect(x: 32, y: 0, width: 600, height: 550), size = CGSize(width: 420, height: 48)
        let toolbar = CGRect(x: 150, y: 440, width: 240, height: 36)
        let initial = WorkflowDropOverlayLayout.issueOrigin(in: area, size: size, avoiding: nil)
        #expect(initial.y == 430)
        let moved = WorkflowDropOverlayLayout.issueOrigin(in: area, size: size, avoiding: toolbar)
        #expect(!CGRect(origin: moved, size: size).intersects(toolbar))
        #expect(area.contains(CGRect(origin: moved, size: size)))
    }

    private func folder() throws -> URL {
        let base = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let parent = URL(fileURLWithPath: base).appendingPathComponent("drop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return parent
    }
}

/// All mutable provider state is locked; test completions may run on either queue.
private final class DeferredDropProvider: NSItemProvider, @unchecked Sendable {
    private struct State {
        var requested: [String] = []
        var data: (@Sendable (Data?, (any Error)?) -> Void)?
        var file: (@Sendable (URL?, (any Error)?) -> Void)?
    }
    private let state = Mutex(State())
    var requested: [String] { state.withLock { $0.requested } }
    override func loadDataRepresentation(forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void) -> Progress {
        state.withLock { $0.requested.append(typeIdentifier); $0.data = completionHandler }
        return Progress(totalUnitCount: 1)
    }
    override func loadFileRepresentation(forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void) -> Progress {
        state.withLock { $0.requested.append(typeIdentifier); $0.file = completionHandler }
        return Progress(totalUnitCount: 1)
    }
    func finishData(_ data: Data) {
        let callback = state.withLock { state in defer { state.data = nil }; return state.data }
        callback?(data, nil)
    }
    func finishFile(_ url: URL?, error: (any Error)? = nil) {
        let callback = state.withLock { state in defer { state.file = nil }; return state.file }
        callback?(url, error)
    }
}

@MainActor private final class DropOwnerGate {
    var current = true
    private var didCheck = false
    private var waiter: CheckedContinuation<Void, Never>?
    func checked() { didCheck = true; waiter?.resume(); waiter = nil }
    func waitForFirstCheck() async {
        if didCheck { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

private final class DropPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let writes = Mutex(0)
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "fixture.png" }
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping ((any Error)?) -> Void) {
        writes.withLock { $0 += 1 }
        completionHandler(CocoaError(.userCancelled))
    }
}
