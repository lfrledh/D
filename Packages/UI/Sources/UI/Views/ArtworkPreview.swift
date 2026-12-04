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
