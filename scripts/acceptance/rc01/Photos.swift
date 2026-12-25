// D-RC-01 · B11 and D4–D6. Standalone macOS Swift 6, -parse-as-library.
// No project lookup. The caller supplies the exact PNG bound to the request.
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private enum Failure: Error {
    case arguments, unsafePath, invalidFile, invalidImage, invalidFrame, wrongFormat
    case encode, bitmap, invalidFixture, invalidThumbnail, system(String, Int32)
    case unexpectedType(String), dimensions(Int, Int), frames(Int), orientation(Int?), missingP3
}

private func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func localPath(_ path: String) throws -> String {
    guard !path.isEmpty, !path.utf8.contains(0),
          !path.utf8.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) })
    else { throw Failure.unsafePath }
    if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { return "/private" + path }
    return path
}

private func readSnapshot(_ path: String) throws -> Data {
    let fd = Darwin.open(try localPath(path), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw Failure.system("read", errno) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size > 0, info.st_size <= 64 * 1_048_576,
          let data = try handle.read(upToCount: Int(info.st_size) + 1),
          data.count == info.st_size else { throw Failure.invalidFile }
    return data
}

// Only create an absent leaf. Pin its parent and use exclusive creates for
// every output. Never remove even an incomplete file after a write error.
private func newDirectory(_ path: String) throws -> Int32 {
    let clean = try localPath(path) as NSString
    let leaf = clean.lastPathComponent
    let parent = clean.deletingLastPathComponent
    guard !leaf.isEmpty, leaf != ".", leaf != "/" else { throw Failure.unsafePath }
    let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC
    let fd = Darwin.open(parent.isEmpty ? "." : parent, flags)
    guard fd >= 0 else { throw Failure.system("parent", errno) }
    defer { Darwin.close(fd) }
    guard mkdirat(fd, leaf, 0o700) == 0 else { throw Failure.system("mkdir", errno) }
    let directory = Darwin.openat(fd, leaf, flags)
    guard directory >= 0 else { throw Failure.system("directory", errno) }
    return directory
}

private func writeNew(_ data: Data, name: String, directory: Int32) throws {
    let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC
    let fd = Darwin.openat(directory, name, flags, 0o600)
    guard fd >= 0 else { throw Failure.system("create", errno) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.close()
}

private struct Source {
    let source: CGImageSource
    let type: String
    let count: Int
    let width: Int
    let height: Int
    let tag: Int?
    let profile: String?
    var orientation: Int { tag ?? 1 }

    init(_ data: Data) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
              let w = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let h = properties[kCGImagePropertyPixelHeight as String] as? Int,
              w > 0, h > 0, w <= 100_000_000 / h else { throw Failure.invalidImage }
        self.source = source
        self.type = type
        count = CGImageSourceGetCount(source)
        width = w
        height = h
        tag = properties[kCGImagePropertyOrientation as String] as? Int
        profile = properties[kCGImagePropertyProfileName as String] as? String
        guard (1...8).contains(orientation) else { throw Failure.invalidImage }
    }

    func decode(_ index: Int = 0) throws -> CGImage {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options),
              image.width == width, image.height == height,
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete
        else { throw Failure.invalidFrame }
        return image
    }

    // ImageIO interprets the original metadata itself. No workbench EXIF
    // parsing, transform matrix, pre-existing preview or candidate dimensions.
    func upright(limit: Int) throws -> CGImage {
        let edge = min(limit, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(image.width, image.height) == edge else { throw Failure.invalidThumbnail }
        let displayedWidth = orientation >= 5 ? height : width
        let displayedHeight = orientation >= 5 ? width : height
        guard abs(image.width * displayedHeight - image.height * displayedWidth) <= max(width, height)
        else { throw Failure.invalidThumbnail }
        return image
    }

    func describe(_ image: CGImage, bytes: Data) -> [String: Any] {
        ["type": type, "frames": count, "width": width, "height": height,
         "orientation": orientation, "orientationTagged": tag != nil,
         "profile": profile ?? "unknown", "colorSpace": image.colorSpace?.name as String? ?? "unknown",
         "bitsPerComponent": image.bitsPerComponent, "fileSHA256": digest(bytes)]
    }
}

private let rgbaInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

private func rgba(_ image: CGImage) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space, bitmapInfo: rgbaInfo)
        else { throw Failure.bitmap }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
}

private enum Fixture: String, CaseIterable {
    case jpeg = "jpeg.jpg", heic = "heic.heic", p3 = "p3.png", alpha = "alpha.png", large = "large.jpg"
    case png = "png.png", webp = "webp.webp", avif = "avif.avif", tiff = "tiff.tiff", animated = "animated.gif"

    var size: (Int, Int) {
        switch self {
        case .large: (8064, 6048)
        case .jpeg, .heic: (512, 320)
        default: (256, 256)
        }
    }

    var identifier: String {
        switch self {
        case .jpeg, .large: UTType.jpeg.identifier
        case .heic: UTType.heic.identifier
        case .png, .alpha, .p3: UTType.png.identifier
        case .tiff: UTType.tiff.identifier
        case .animated: UTType.gif.identifier
        case .webp: UTType.webP.identifier
        case .avif: "public.avif"
        }
    }

    // Asymmetric blocks make a flip, a crop or a channel swap observable.
    private func draw(frame: Int) throws -> CGImage {
        let (w, h) = size
        let name = self == .p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        let opaqueInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let space = CGColorSpace(name: name),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                  bytesPerRow: w * 4, space: space, bitmapInfo: self == .alpha ? rgbaInfo : opaqueInfo)
        else { throw Failure.bitmap }
        context.setBlendMode(.copy)
        func fill(_ rect: CGRect, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 255) throws {
            guard let color = CGColor(colorSpace: space, components: [r/255, g/255, b/255, a/255])
            else { throw Failure.bitmap }
            context.setFillColor(color)
            context.fill(rect)
        }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        if self == .alpha {
            context.clear(bounds)
            try fill(CGRect(x: w/2, y: 0, width: w/2, height: h), 255, 0, 0, 128)
        } else {
            try fill(bounds, 180, 80, 120)
            try fill(CGRect(x: w/2, y: 0, width: w/2, height: h), 20, 112, 209)
            try fill(CGRect(x: frame == 0 ? w/8 : 5*w/8, y: h/8, width: w/4, height: h/4), 243, 175, 46)
        }
        guard let result = context.makeImage() else { throw Failure.bitmap }
        return result
    }

    func make() throws -> Data {
        switch self {
        case .webp: return try embedded(Self.lossless)
        case .avif: return try embedded(Self.av1)
        case .heic: return try embedded(Self.rotated)
        default: break
        }
        let data = NSMutableData()
        let frames = self == .animated ? 2 : 1
        guard let destination = CGImageDestinationCreateWithData(data, identifier as CFString, frames, nil)
        else { throw Failure.encode }
        var options: [CFString: Any] = [:]
        if self == .jpeg || self == .large {
            options[kCGImagePropertyOrientation] = 1
            options[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFOrientation: 1]
            options[kCGImageDestinationLossyCompressionQuality] = 0.95
        }
        if self == .animated {
            let loop = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            CGImageDestinationSetProperties(destination, loop as CFDictionary)
            options[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: 0.4]
        }
        for index in 0..<frames {
            CGImageDestinationAddImage(destination, try draw(frame: index), options as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw Failure.encode }
        return data as Data
    }

    private func embedded(_ value: String) throws -> Data {
        guard let data = Data(base64Encoded: value) else { throw Failure.invalidFixture }
        return data
    }

    // Self-authored 256x256 VP8L. Single-symbol G/R/B/A/distance trees
    // (170, 64, 100, 255, 0), no transforms, cache or pixel payload.
    private static let lossless = "UklGRhgAAABXRUJQVlA4TAwAAAAv/8A/AKhqgUrW/wA="

    // Local synthetic color + rectangle, SVT-AV1 4.2.0, 8-bit 4:2:0.
    // One av01 item, av1C, ispe, pixi and nclx. No encoder needed on the host.
    private static let av1 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAADmbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAcGljdAAAAAAAAAAA" +
        "AAAAAAAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAAAEQAAAEAAQAAAAEAAAEOAAAArAAAACNpaW5mAAAAAAABAAAAFWluZmUC" +
        "AAAAAAEAAGF2MDEAAAAAamlwcnAAAABLaXBjbwAAABRpc3BlAAAAAAAAAQAAAAEAAAAAEHBpeGkAAAAAAwgICAAAAAxhdjFD" +
        "gQAMAAAAABNjb2xybmNseAABAA0ABgAAAAAXaXBtYQAAAAAAAAABAAEEAQKDBAAAALRtZGF0CgsCAAAFXf//xq+YBDKcARAA" +
        "hqCAggQQAAACACJ+2Y/EZrA/fhI4JaedokcgZDZr2eFSeOPjJle3xdOj1F73gIRgSxERDRpwUQtehkm1cN3gScsycjmvp5P0" +
        "XMSS6HlMm0FINQhClpYVMWLNyO8e6MyUjs+2OvejWcSLlag51SN2VQwKcSdp8BV/GdOaszStyM34Y+2APsXD8x7zF2NqCsdN" +
        "NWN9qRKSWNtNgA=="

    // Local x265 4.2 red/blue split and white corner. Single hvc1 item,
    // 512x320 stored, irot=3 (EXIF 6), 320x512 upright. No EXIF override.
    private static let rotated =
        "AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAABXm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAA" +
        "DnBpdG0AAAAAAAEAAAAeaWxvYwAAAABEAAABAAEAAAABAAABfgAAAd0AAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABo" +
        "dmMxAAAAAOJpcHJwAAAAwmlwY28AAAB6aHZjQwEBYAAAAJAAAAAAAD/wAPz9+PgAAA8DoAABABhAAQwB//8BYAAAAwCQAAAD" +
        "AAADAD+VmAmhAAEALUIBAQFgAAADAJAAAAMAAAMAP6AEAgFBZZWaSTK8BagIaDAgAAADACAAAAMAIaIAAQAHRAHBcrQiQAAA" +
        "ABRpc3BlAAAAAAAAAgAAAAFAAAAAEHBpeGkAAAAAAwgICAAAABNjb2xybmNseAABAA0ABgAAAAAJaXJvdAMAAAAYaXBtYQAA" +
        "AAAAAAABAAEFgQIDBIUAAAHlbWRhdAAAAdkoAa8O4DSCFf/4XXP/9t58h9rCEfAMMwruwdORQ7lMUcAAAC0e//j/ql/V5n//" +
        "p20GZhPpAAADAAADAAADAAAKuAN8AdIB991OZmzFiS4ca0yUYIFdRkRL+Y3Sl9IQV0UdSUzmj+2OI4GP+x3sRWAnIDFAZICY" +
        "AAADAMtdlEFQDympJiLVL5O4lgjsvvG5n9XJgxWHS2gvIzMgPzlUQAAAAwAAAwAAgRfkwX6Lo+/5WGP/QXX12RJQ2KzB3eil" +
        "m6pT8NuK90GWYRK43Rdqx5DB3WeI48GionikBGul/zoe63EMuVTb4TcAABbKjIvXvlMzxccb3D+lPPWEqNAhHceLDQAAAwAA" +
        "AwAkBZCWSBovXaJsP1GKb5u/XAXw91SLzEANQWawsqPz/5CdiRUSgTPgGU6kjOt0VwiRuVrKvWA4PPvj0lfd2idiyA0JKMkJ" +
        "whSGnh3yrEzfh6wMRhb8yRyiZs+ZX1/RJQvTlUnqU658Go7jiVqs6R4Xq27rtRdUAxUSvYN7XgzCpD/6GLZi4EVrSQ0qz6UA" +
        "ED9bE3mm6GW5OnAU9+siJg9raonHo6Rl2h1gN/UPyB10cs+TTGcaenwAHFdtBftqwAAAFhs6K7/u8AAAAwAAAwAPOA=="

    func validate(_ data: Data) throws -> [String: Any] {
        let input = try Source(data)
        let (w, h) = size
        let avifAlias = self == .avif && input.type == "org.aomedia.avif"
        guard input.type == identifier || avifAlias else { throw Failure.unexpectedType(input.type) }
        guard input.count == (self == .animated ? 2 : 1) else { throw Failure.frames(input.count) }
        guard input.width == w, input.height == h else { throw Failure.dimensions(input.width, input.height) }
        guard input.orientation == (self == .heic ? 6 : 1),
              self != .jpeg || input.tag == 1 else { throw Failure.orientation(input.tag) }
        // Do not retain a second full camera-sized bitmap just to check encoding.
        let image = try (self == .large ? input.upright(limit: 512) : input.decode())
        switch self {
        case .heic:
            let upright = try input.upright(limit: w)
            guard upright.width == h, upright.height == w else { throw Failure.invalidThumbnail }
            let pixels = try rgba(upright)
            let top = (w/4 * h + h/2) * 4
            let bottom = (3*w/4 * h + h/2) * 4
            guard pixels[top] > pixels[top+2], pixels[bottom] < pixels[bottom+2]
            else { throw Failure.invalidFixture }
        case .p3:
            guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
                  let actual = image.colorSpace,
                  CFEqual(actual, p3) || (actual.name as String?) == (CGColorSpace.displayP3 as String)
                    || input.profile == "Display P3" else { throw Failure.missingP3 }
        case .alpha:
            let pixels = try rgba(image)
            for i in 0..<(w*h) {
                let value: UInt8 = i % w < w/2 ? 0 : 128
                guard pixels[i*4+3] == value, pixels[i*4] == value,
                      pixels[i*4+1] == 0, pixels[i*4+2] == 0 else { throw Failure.invalidFixture }
            }
        case .animated:
            guard try rgba(image) != rgba(input.decode(1)) else { throw Failure.invalidFixture }
        case .avif, .webp:
            let magic = self == .avif ? "ftypavif" : "WEBPVP8L"
            let pixels = try rgba(image)
            guard data.dropFirst(self == .avif ? 4 : 8).starts(with: magic.utf8),
                  image.bitsPerComponent == 8, image.colorSpace?.model == .rgb,
                  pixels[3] == 255, pixels[1] > pixels[0] else { throw Failure.invalidFixture }
            if self == .avif {
                let center = (w * (h/2) + w/2) * 4
                guard pixels[center] > pixels[center+2] else { throw Failure.invalidFixture }
            } else {
                for offset in stride(from: 0, to: pixels.count, by: 4) {
                    guard pixels[offset+3] == 255, pixels[offset+1] > pixels[offset+2],
                          pixels[offset+2] > pixels[offset] else { throw Failure.invalidFixture }
                }
            }
        default: break
        }
        return input.describe(image, bytes: data)
    }
}

// The reference uses premultiplied sRGB. White contributes (255 - alpha)
// to each channel. Keep the candidate's alpha intact for a separate check.
private struct Raster {
    let width: Int
    let height: Int
    let pixels: [UInt8]
    let nonOpaque: Int
    let rgbSHA256: String

    init(_ image: CGImage, flatten: Bool) throws {
        let w = image.width, h = image.height
        var values = try rgba(image)
        var transparent = 0
        var rgb = Data(count: w*h*3)
        rgb.withUnsafeMutableBytes { storage in
            let output = storage.bindMemory(to: UInt8.self)
            for i in 0..<(w*h) {
                let offset = i*4
                let white = 255 - Int(values[offset+3])
                if white != 0 { transparent += 1 }
                for channel in 0..<3 {
                    if flatten {
                        values[offset+channel] = UInt8(clamping: Int(values[offset+channel]) + white)
                    }
                    output[i*3+channel] = values[offset+channel]
                }
            }
        }
        width = w
        height = h
        pixels = values
        nonOpaque = transparent
        rgbSHA256 = digest(rgb)
    }

    var description: [String: Any] {
        ["width": width, "height": height, "rgbSHA256": rgbSHA256,
         "nonOpaqueBeforeMatte": nonOpaque, "colorSpace": "sRGB", "orientation": 1]
    }
}

private func compare(original: Data, bound: Data, limit: Int) throws -> [String: Any] {
    let input = try Source(original)
    let actual = try Source(bound)
    guard input.count == 1, actual.count == 1, actual.type == UTType.png.identifier,
          Fixture.allCases.contains(where: { $0.identifier == input.type }) || input.type == "org.aomedia.avif"
    else { throw Failure.wrongFormat }
    let upright = try input.upright(limit: limit)
    let png = try actual.decode()  // raw, unscaled, no correction of the candidate
    let reference = try Raster(upright, flatten: true)
    let candidate = try Raster(png, flatten: false)
    let rows = min(reference.height, candidate.height)
    let columns = min(reference.width, candidate.width)
    let unmatched = reference.width * reference.height + candidate.width * candidate.height - 2*rows*columns
    var mismatch = unmatched
    var maxDelta = 0
    var maxAlphaDelta = 0
    for y in 0..<rows {
        for x in 0..<columns {
            let a = (y * reference.width + x) * 4
            let b = (y * candidate.width + x) * 4
            var delta = 0
            for c in 0..<3 {
                delta = max(delta, abs(Int(reference.pixels[a+c]) - Int(candidate.pixels[b+c])))
            }
            let alphaDelta = 255 - Int(candidate.pixels[b+3])
            if delta != 0 || alphaDelta != 0 { mismatch += 1 }
            maxDelta = max(maxDelta, delta)
            maxAlphaDelta = max(maxAlphaDelta, alphaDelta)
        }
    }
    let spaceName = png.colorSpace?.name as String?
    let srgb = ["srgb", "srgbiec6196621", "kcgcolorspacesrgb"]
    let namedSRGB = [spaceName, actual.profile].compactMap { $0 }.contains { name in
        srgb.contains(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }
    let isSRGB: Bool
    if let space = png.colorSpace, let standard = CGColorSpace(name: CGColorSpace.sRGB) {
        isSRGB = CFEqual(space, standard) || namedSRGB
    } else {
        isSRGB = false
    }
    let normalized = isSRGB && png.bitsPerComponent == 8 && actual.orientation == 1 && candidate.nonOpaque == 0
    var result = actual.describe(png, bytes: bound)
    result["rgbSHA256"] = candidate.rgbSHA256
    result["isSRGB"] = isSRGB
    result["nonOpaque"] = candidate.nonOpaque
    return [
        "command": "compare", "ok": normalized && mismatch == 0,
        "limit": limit, "original": input.describe(upright, bytes: original),
        "reference": reference.description, "actual": result,
        "compared": rows * columns, "unmatched": unmatched, "mismatch": mismatch,
        "maxDelta": maxDelta, "maxAlphaDelta": maxAlphaDelta
    ]
}

private func generate(_ path: String) throws -> [String: Any] {
    let directory = try newDirectory(path)
    defer { Darwin.close(directory) }
    var files = [String: [String: Any]]()
    var gaps = [String: String]()
    for fixture in Fixture.allCases {
        do {
            try autoreleasepool {
                let data = try fixture.make()
                let metadata = try fixture.validate(data)
                try writeNew(data, name: fixture.rawValue, directory: directory)
                files[fixture.rawValue] = metadata
            }
        } catch {
            gaps[fixture.rawValue] = String(describing: error)
        }
    }
    return ["command": "generate", "ok": gaps.isEmpty, "files": files, "gaps": gaps]
}

@main
private enum Photos {
    static func main() {
        do {
            let args = CommandLine.arguments
            let report: [String: Any]
            if args.count == 3, args[1] == "generate" {
                report = try generate(args[2])
            } else if args.count == 5, args[1] == "compare", let limit = Int(args[4]), limit > 0 {
                report = try compare(original: readSnapshot(args[2]), bound: readSnapshot(args[3]), limit: limit)
            } else {
                throw Failure.arguments
            }
            let json = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
            print(String(decoding: json, as: UTF8.self))
            exit(report["ok"] as? Bool == true ? 0 : 1)
        } catch {
            let report: [String: Any] = ["ok": false, "error": String(describing: error)]
            if let json = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
                print(String(decoding: json, as: UTF8.self))
            }
            exit(2)
        }
    }
}
