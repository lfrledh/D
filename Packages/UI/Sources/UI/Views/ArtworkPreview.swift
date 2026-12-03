import AppKit
import ImageIO
import SwiftUI

/// Preview pixels are disposable. The project keeps the original file as its source of truth.
actor ArtworkPreviewDecoder {
    static let shared = ArtworkPreviewDecoder()
    private var thumbnails: [URL: CGImage] = [:]

    func decode(_ url: URL, thumbnail: Bool) -> CGImage? {
        if thumbnail, let cached = thumbnails[url] { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let image: CGImage?
        if thumbnail {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 144,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        if thumbnail, let image {
            // This cache never contains originals, and stays bounded as projects change.
            if thumbnails.count >= 80 { thumbnails.removeAll(keepingCapacity: true) }
            thumbnails[url] = image
        }
        return image
    }
}

struct ArtworkThumbnail: View {
    @Environment(\.dLanguageStore) private var consistencyLanguage
    let url: URL?
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            guard let url else { return }
            let loaded = await ArtworkPreviewDecoder.shared.decode(url, thumbnail: true)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

struct ArtworkCanvas: View {
    @Environment(\.dLanguageStore) private var consistencyLanguage
    let url: URL
    let label: String
    @State private var image: CGImage?
    @State private var loadFailed = false
    @State private var zoom: ArtworkZoom = .fit
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack(alignment: .bottom) {
            // A neutral, opaque surface keeps surrounding glass from changing artwork contrast.
            Color(nsColor: .underPageBackgroundColor)
            if let image {
                PixelCanvas(image: image, zoom: zoom)
                    .accessibilityLabel(label)
                    .accessibilityIdentifier("artwork-canvas")
                zoomControls.padding(.bottom, 20)
            } else if loadFailed {
                ContentUnavailableView(consistencyText(consistencyLanguage, "remaining.unableToReadThisArtwork"), systemImage: "photo.badge.exclamationmark",
                    description: Text(consistencyText(consistencyLanguage, "remaining.checkThatTheProjectSDiskIsConnectedThenTryReopening")))
            } else {
                ProgressView(consistencyText(consistencyLanguage, "remaining.loadingArtworkAction"))
            }
        }
        .task(id: url) {
            image = nil
            loadFailed = false
            let loaded = await ArtworkPreviewDecoder.shared.decode(url, thumbnail: false)
            guard !Task.isCancelled else { return }
            image = loaded
            loadFailed = loaded == nil
        }
    }

    private var zoomControls: some View {
        WorkbenchGlassSegments(title: consistencyText(consistencyLanguage, "remaining.zoom"), selection: $zoom,
            choices: ArtworkZoom.allCases.map { ($0, $0 == .fit ? consistencyText(consistencyLanguage, "remaining.fitToWindow") : $0.rawValue) },
            identifiers: ["zoom-fit", "zoom-actual", "zoom-double", "zoom-quadruple"], owner: AnyHashable(url))
            .frame(maxWidth: 360)
            .background {
                // Keep the two original shortcuts once each, without assigning
                // Cmd-1 to every magnification.
                Group {
                    Button("") { zoom = .fit }.keyboardShortcut("0", modifiers: .command)
                    Button("") { zoom = .actual }.keyboardShortcut("1", modifiers: .command)
                }.hidden().accessibilityHidden(true)
            }
    }

}
