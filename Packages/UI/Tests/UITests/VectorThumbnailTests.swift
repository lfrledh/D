import AppKit
import DWorkbench
import Foundation
import Testing
@testable import UI

struct VectorThumbnailTests {
    @Test @MainActor func onlyCanonicalArtworkCanReachOfflineRasterizer() throws {
        let input = Data("""
        <svg viewBox="0 0 240 120"><rect width="240" height="120" fill="#FF6600"/>
        <script>never()</script></svg>
        """.utf8)
        #expect(throws: (any Error).self) { try WorkflowVectorPreview.decode(input, pixels: 80) }
        let clean = try VectorDrawing(sanitizing: input)
        let image = try WorkflowVectorPreview.decode(clean.data, pixels: 80)
        #expect(image.width == 80 && image.height == 40)
        // Sample into an explicitly tagged sRGB bitmap. NSBitmapImageRep.colorAt
        // reports calibrated RGB on this system and would convert our numbers twice.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let sample = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: space,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        sample.draw(image, in: CGRect(x: -40, y: -20, width: 80, height: 40))
        let rgba = try #require(sample.data).assumingMemoryBound(to: UInt8.self)
        #expect(rgba[0] >= 248 && abs(Int(rgba[1]) - 102) <= 6)
        #expect(rgba[2] <= 5 && rgba[3] >= 250)
    }
}
