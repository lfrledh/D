import AppKit
import SwiftUI
import CoreTransferable
import DWorkbench
import Foundation
import UniformTypeIdentifiers

struct WorkflowCanvasBodyLocation: Codable, Hashable, Sendable {
    let nodeID: UUID
    let slot: String

    init(nodeID: UUID, slot: String) {
        self.nodeID = nodeID
        self.slot = slot
    }

    init(_ location: WorkflowBodyLocation) {
        self.init(nodeID: location.nodeID, slot: location.slot)
    }
}

enum WorkflowCanvasTransfer: Codable, Transferable, Equatable, Sendable {
    case operation(id: String, modelID: String?)
    case asset(projectID: UUID, assetID: UUID)
    case assetInstance(projectID: UUID, instanceID: UUID, assetID: UUID)
    case libraryItems(owner: WorkflowAssetLibraryOwner, items: [WorkflowLibraryDropItem])
    case library(owner: WorkflowAssetLibraryOwner, sources: [WorkflowLibrarySource])
    case tool(WorkflowToolReference)
    case output(
        rootGraphID: UUID,
        bodyPath: [WorkflowCanvasBodyLocation],
        graphID: UUID,
        revision: UUID,
        nodeID: UUID,
        port: String,
        projectID: UUID? = nil,
        instanceID: UUID? = nil
    )

    var libraryPayload: (owner: WorkflowAssetLibraryOwner, items: [WorkflowLibraryDropItem])? {
        switch self {
        case .library(let owner, let sources): return (owner, sources.map(WorkflowLibraryDropItem.source))
        case .libraryItems(let owner, let items): return (owner, items)
        default: return nil
        }
    }
    /// An input can name an asset by its legacy ID or carry the exact identity
    /// captured by the project asset library. Runtime values belong to the canvas.
    struct ManagedSelection {
        enum Member {
            case current(UUID)
            case pinned(WorkflowAssetReference)
            case original(ProjectReadOnlyAsset)

            var id: UUID {
                switch self {
                case .current(let id): return id
                case .pinned(let ref): return ref.assetID
                case .original(let token): return token.assetID
                }
            }

            var kind: WorkflowDataKind? {
                switch self {
                case .current: return nil
                case .pinned(let ref): return ref.kind
                case .original(let token): return token.kind
                }
            }

            func resolve(in store: ProjectStore) async throws -> WorkflowAssetReference {
                switch self {
                case .current(let id):
                    return try await store.pinWorkflowAsset(id)
                case .pinned(let reference):
                    _ = try await store.workflowData(reference)
                    return reference
                case .original(let token):
                    return try await store.pinWorkflowAsset(token.assetID, expected: token)
                }
            }
        }

        let project: UUID
        let instance: UUID?
        let members: [Member]

        init(_ transfer: WorkflowCanvasTransfer) throws {
            switch try transfer.validated() {
            case .asset(let project, let asset):
                self.project = project; instance = nil; members = [.current(asset)]
            case .assetInstance(let project, let instance, let asset):
                self.project = project; self.instance = instance; members = [.current(asset)]
            default:
                guard let payload = transfer.libraryPayload else {
                    throw WorkflowIssue("只能拖入项目素材。", code: "quick.input.issue.projectAssetOnly")
                }
                project = payload.owner.projectID
                instance = payload.owner.instanceID
                var seen = Set<UUID>()
                members = try payload.items.map { item in
                    let member: Member
                    switch item {
                    case .source(.asset(let ref)):
                        guard ref.projectID == payload.owner.projectID, ref.sha256.allSatisfy({ $0.isHexDigit }) else {
                            throw WorkflowIssue("来源项目或素材身份已改变。", code: "quick.input.issue.sourceChanged")
                        }
                        member = .pinned(ref)
                    case .original(let token): member = .original(token)
                    case .source(.runtime):
                        throw WorkflowIssue("只能拖入项目素材。", code: "quick.input.issue.projectAssetOnly")
                    }
                    guard seen.insert(member.id).inserted else {
                        throw WorkflowIssue("来源项目或素材身份已改变。", code: "quick.input.issue.sourceChanged")
                    }
                    return member
                }
            }
        }
    }

    private static let maximumEncodedBytes = 64 * 1_024
    private static let maximumIdentifierCharacters = 256
    private static let maximumModelIdentifierCharacters = 2_048

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .workflowCanvasItem) { value in
            try value.encoded()
        } importing: { data in
            return try decode(data)
        }
        // These are live references for this D process, not an external file export.
        .visibility(.ownProcess)
    }

    func validated() throws -> Self {
        switch self {
        case .operation(let id, let modelID):
            try Self.validate(id, maximum: Self.maximumIdentifierCharacters)
            if let modelID { try Self.validate(modelID, maximum: Self.maximumModelIdentifierCharacters) }
        case .asset, .assetInstance:
            break
        case .libraryItems(let owner, let items):
            guard !items.isEmpty, items.count <= 64 else { throw WorkflowCanvasTransferError.invalidIdentifier }
            for item in items {
                switch item {
                case .source(let source): _ = try WorkflowCanvasTransfer.library(owner: owner, sources: [source]).validated()
                case .original(let token):
                    guard token.projectID == owner.projectID, token.instanceID == owner.instanceID,
                          token.sha256.count == 64, token.sha256.allSatisfy({ $0.isHexDigit }), token.relativePath.utf8.count <= 4096 else { throw WorkflowCanvasTransferError.invalidIdentifier }
                }
            }
        case .library(_, let sources):
            guard !sources.isEmpty, sources.count <= 64, Set(sources.map(\.key)).count == sources.count else { throw WorkflowCanvasTransferError.invalidIdentifier }
            for source in sources {
                switch source {
                case .asset(let reference): guard reference.sha256.count == 64 else { throw WorkflowCanvasTransferError.invalidIdentifier }
                case .runtime(let reference):
                    guard reference.call.address.path.count <= 64, reference.outputDigest.count == 64, (reference.itemID?.utf8.count ?? 0) <= 256 else { throw WorkflowCanvasTransferError.invalidIdentifier }
                }
            }
        case .tool(let reference):
            guard reference.version > 0, reference.digest.count == 64,
                  reference.digest.allSatisfy({ $0.isHexDigit }) else { throw WorkflowCanvasTransferError.invalidIdentifier }
        case .output(_, let bodyPath, _, _, _, let port, _, _):
            guard bodyPath.count <= 16 else { throw WorkflowCanvasTransferError.invalidIdentifier }
            for location in bodyPath {
                try Self.validate(location.slot, maximum: Self.maximumIdentifierCharacters)
            }
            try Self.validate(port, maximum: Self.maximumIdentifierCharacters)
        }
        return self
    }

    func matchesOutputScope(_ scope: WorkflowCanvasScope) -> Bool {
        guard case .output(
            let rootGraphID,
            let bodyPath,
            let graphID,
            let revision,
            _, _, let projectID, let instanceID
        ) = self else { return false }
        return projectID == scope.projectID && instanceID == scope.instanceID
            && rootGraphID == scope.rootGraphID
            && bodyPath == scope.bodyPath.map(WorkflowCanvasBodyLocation.init)
            && graphID == scope.graphID
            && revision == scope.rootRevision
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(validated())
        guard data.count <= Self.maximumEncodedBytes else { throw WorkflowCanvasTransferError.payloadTooLarge }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumEncodedBytes else {
            throw WorkflowCanvasTransferError.payloadTooLarge
        }
        return try JSONDecoder().decode(Self.self, from: data).validated()
    }

    private static func validate(_ value: String, maximum: Int) throws {
        guard !value.isEmpty, value.count <= maximum,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkflowCanvasTransferError.invalidIdentifier
        }
    }
}

extension UTType {
    static let workflowCanvasItem = UTType(
        exportedAs: "org.d-workbench.canvas-item",
        conformingTo: .data
    )
}

private enum WorkflowCanvasTransferError: Error {
    case payloadTooLarge
    case invalidIdentifier
}

// D-FIX-05 L1: do not ask NSString/Transferable to infer alternate representations.
// In particular, "operation:d.value.list" is a URI to NSString's item-provider
// bridge. Internal references are neither URLs nor promised files.
extension WorkflowCanvasTransfer {
    func itemProvider(libraryKey: String? = nil) -> NSItemProvider {
        let provider = Self.keyProvider(libraryKey)
        if let bytes = try? encoded() {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.workflowCanvasItem.identifier,
                                                visibility: .ownProcess) { completion in
                completion(bytes, nil)
                return nil
            }
        }
        return provider
    }

    static func keyProvider(_ key: String?) -> NSItemProvider {
        let provider = NSItemProvider()
        if let key {
            let bytes = Data(key.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier,
                                                visibility: .ownProcess) { completion in
                completion(bytes, nil)
                return nil
            }
        }
        // No suggestedName: the existing SwiftUI preview supplies the visible name.
        return provider
    }

    static func isInternal(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(NSPasteboard.PasteboardType(UTType.workflowCanvasItem.identifier)) == true
    }

    /// Select before asking SwiftUI to materialize URL/file representations.
    /// A malformed internal payload must fail locally, never fall back to a URL.
    static func dropProviders(_ info: DropInfo, external: UTType = .fileURL) -> [NSItemProvider] {
        info.itemProviders(for: [info.hasItemsConforming(to: [.workflowCanvasItem]) ? .workflowCanvasItem : external])
    }

    /// Start on the native drop stack; a Task must only consume the result.
    @MainActor static func beginDataRead(_ provider: NSItemProvider, type: UTType) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { bytes, error in
                if let error { continuation.finish(throwing: error) }
                else if let bytes { continuation.yield(bytes); continuation.finish() }
                else { continuation.finish(throwing: CocoaError(.fileReadUnknown)) }
            }
        }
    }

    @MainActor static func consumeDataRead(_ read: AsyncThrowingStream<Data, Error>) async throws -> Data {
        var iterator = read.makeAsyncIterator()
        guard let bytes = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return bytes
    }

    @MainActor static func loadData(_ provider: NSItemProvider, type: UTType) async throws -> Data {
        try await consumeDataRead(beginDataRead(provider, type: type))
    }
}

// SwiftUI's onDrag bridge advertises file promises even for a process-local
// data-only NSItemProvider. Give AppKit the actual bytes for just our formats.
@MainActor private final class WorkflowDragSource: NSObject, NSDraggingSource {
    weak var marker: NSView?
    private var capture: Task<Void, Never>?
    private var tracking = false

    func start(provider: () -> NSItemProvider, image: @escaping @MainActor () -> NSImage?) {
        guard !tracking, let marker, let window = marker.window,
              let event = NSApp.currentEvent, event.window === window,
              event.type == .leftMouseDragged, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        tracking = true
        let source = provider()
        let types = [UTType.workflowCanvasItem, .utf8PlainText].filter {
            source.hasItemConformingToTypeIdentifier($0.identifier)
        }
        capture = Task { @MainActor [weak self, weak marker, weak window] in
            guard let self, let marker, let window, !types.isEmpty else { return }
            let item = NSPasteboardItem()
            do {
                for type in types {
                    let bytes = try await WorkflowCanvasTransfer.loadData(source, type: type)
                    try Task.checkCancellation()
                    guard item.setData(bytes, forType: .init(type.identifier)) else { return }
                }
            } catch { return }
            guard marker.window === window, window.isKeyWindow, NSEvent.pressedMouseButtons & 1 != 0,
                  let preview = image(), preview.size.width > 0, preview.size.height > 0 else { return }
            let dragging = NSDraggingItem(pasteboardWriter: item)
            let cursor = marker.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let size = preview.size
            dragging.setDraggingFrame(NSRect(x: cursor.x - size.width / 2, y: cursor.y - size.height / 2,
                                              width: size.width, height: size.height), contents: preview)
            marker.beginDraggingSession(with: [dragging], event: event, source: self)
        }
    }

    func finish() {
        capture?.cancel()
        capture = nil
        tracking = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        finish()
    }
}

private struct WorkflowDragMarker: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let source: WorkflowDragSource
    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        source.marker = marker
        return marker
    }
    func updateNSView(_ view: Marker, context: Context) { source.marker = view }
}

private struct WorkflowDragGesture<Preview: View>: ViewModifier {
    let provider: () -> NSItemProvider
    let preview: () -> Preview
    @State private var source = WorkflowDragSource()
    @Environment(\.self) private var environment

    func body(content: Content) -> some View {
        content
            .background(WorkflowDragMarker(source: source).accessibilityHidden(true))
            .simultaneousGesture(DragGesture(minimumDistance: 5).onChanged { _ in
                source.start(provider: provider) {
                    let renderer = ImageRenderer(content: preview().environment(\.self, environment).fixedSize())
                    renderer.scale = source.marker?.window?.backingScaleFactor ?? 1
                    return renderer.nsImage
                }
            }.onEnded { _ in source.finish() })
            .onDisappear { source.finish() }
    }
}

extension View {
    func workflowLocalDrag(_ provider: @escaping () -> NSItemProvider) -> some View {
        modifier(WorkflowDragGesture(provider: provider, preview: { self }))
    }
    func workflowLocalDrag<Preview: View>(_ provider: @escaping () -> NSItemProvider,
                                         @ViewBuilder preview: @escaping () -> Preview) -> some View {
        modifier(WorkflowDragGesture(provider: provider, preview: preview))
    }
}
