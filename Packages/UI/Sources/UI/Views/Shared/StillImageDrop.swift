import AppKit
import UniformTypeIdentifiers

/// Source selection only. The importer checks the actual bytes, including
/// animation, size and color, before deciding whether to keep or convert them.
@MainActor enum StillImageDrop {
    static let types: [UTType] = {
        var images: [UTType] = [.image, .png, .jpeg, .heic, .heif, .webP, .gif, .tiff, .bmp]
        // AVIF has no UTType static member on the deployment SDK.
        for type in [UTType(filenameExtension: "avif", conformingTo: .image),
                     UTType(mimeType: "image/avif", conformingTo: .image)].compactMap({ $0 }) {
            if !images.contains(type) { images.append(type) }
        }
        return images
    }()

    // A source may use an AVIF identifier unknown to the local type database.
    // Treat this as an offer of bytes only, never as proof of a supported file.
    static func isImage(_ identifier: String) -> Bool {
        identifier == "public.avif" || identifier == "org.aomedia.avif" ||
            UTType(identifier)?.conforms(to: .image) == true
    }

    /// Preserve source order among encoded representations. A rendered TIFF
    /// preview or abstract image must not hide the original GIF, HEIC, etc.
    static func imageOffers(_ identifiers: [String]) -> [String] {
        let images = identifiers.filter { isImage($0) }
        let fallback = [UTType.tiff.identifier, UTType.image.identifier]
        return images.filter { !fallback.contains($0) } + fallback.filter { images.contains($0) }
    }

    static func hasWebAddress(_ identifiers: [String]) -> Bool {
        identifiers.contains {
            $0 == "WebURLsWithTitlesPboardType" || $0 == "Apple URL pasteboard type" ||
                (UTType($0)?.conforms(to: .url) == true && $0 != UTType.fileURL.identifier)
        }
    }

    /// Hover must not ask for URL strings, image data or a promise receiver.
    static func isWebOnly(_ identifiers: [String]) -> Bool {
        hasWebAddress(identifiers) && !identifiers.contains { identifier in
            identifier == UTType.workflowCanvasItem.identifier ||
                UTType(identifier)?.conforms(to: .fileURL) == true ||
                isImage(identifier) || QuickFilePromiseAdmission.isPromiseType(identifier)
        }
    }

    static func webOnly(_ board: NSPasteboard) -> Bool {
        guard !WorkflowCanvasTransfer.isInternal(board) else { return false }
        return isWebOnly(board.pasteboardItems?.flatMap { $0.types.map(\.rawValue) } ?? [])
    }

    static func webOnly(_ providers: [NSItemProvider]) -> Bool {
        isWebOnly(providers.flatMap(\.registeredTypeIdentifiers))
    }

    /// Explicit paste only. Keep encoded bytes (including animated containers)
    /// intact. NSImage could flatten a frame or manufacture a preview of a URL.
    static func clipboard(_ board: NSPasteboard) -> Data? {
        guard !WorkflowCanvasTransfer.isInternal(board), let items = board.pasteboardItems,
              !items.contains(where: { $0.types.contains(.init(UTType.workflowCanvasItem.identifier)) })
        else { return nil }
        for item in items {
            for identifier in imageOffers(item.types.map(\.rawValue)) {
                if let bytes = item.data(forType: .init(identifier)), !bytes.isEmpty { return bytes }
            }
        }
        return nil
    }
}
