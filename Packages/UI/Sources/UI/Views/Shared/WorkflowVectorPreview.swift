import AppKit
import DWorkbench

/// Native drawing only. Decode no bytes other than the canonical subset.
/// Each render owns its image and graphics context. No WebView or external URL.
enum WorkflowVectorPreview {
    static func decode(_ data: Data, pixels: Int) throws -> CGImage {
        try Task.checkCancellation()
        guard let drawing = try? VectorDrawing(sanitizing: data), drawing.data == data,
              let native = NSImage(data: drawing.data) else { throw DIssue(code: "viewer.imageUnreadable") }
        let limit = Double(min(max(1, pixels), 2048))
        let longest = max(drawing.width, drawing.height)
        let width = max(1, Int((drawing.width / longest * limit).rounded()))
        let height = max(1, Int((drawing.height / longest * limit).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw DIssue(code: "viewer.imageUnreadable") }
        try Task.checkCancellation()
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        native.draw(in: CGRect(x: 0, y: 0, width: width, height: height), from: .zero,
                    operation: .copy, fraction: 1, respectFlipped: false, hints: nil)
        guard let result = context.makeImage() else { throw DIssue(code: "viewer.imageUnreadable") }
        try Task.checkCancellation()
        return result
    }
}
