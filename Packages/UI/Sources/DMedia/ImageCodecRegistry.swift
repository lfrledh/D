import DCore
import DDocuments
import Foundation
import UniformTypeIdentifiers

public enum ImageCodecRegistryError: Error, Sendable, Equatable {
    case invalidFormatID
    case invalidTypeIdentifier
    case duplicateFormatID(String)
    case duplicateTypeIdentifier(String)
    case ambiguousSignature([String])
    case unsupportedFormat
}

public struct ImageCodecRegistry: Sendable {
    public static let standard = ImageCodecRegistry(validatedCodecs: [
        PNGImageCodec(),
        JPEGImageCodec(),
    ])

    private let codecs: [any ImageCodec]
    private let acceptsHEIC: Bool

    public init(codecs: [any ImageCodec]) throws {
        var formatIDs = Set<String>()
        var typeIdentifiers = Set<String>()
        for codec in codecs {
            guard !codec.formatID.isEmpty else {
                throw ImageCodecRegistryError.invalidFormatID
            }
            guard !codec.typeIdentifier.isEmpty else {
                throw ImageCodecRegistryError.invalidTypeIdentifier
            }
            guard formatIDs.insert(codec.formatID).inserted else {
                throw ImageCodecRegistryError.duplicateFormatID(codec.formatID)
            }
            let normalizedTypeIdentifier = codec.typeIdentifier.lowercased()
            guard typeIdentifiers.insert(normalizedTypeIdentifier).inserted else {
                throw ImageCodecRegistryError.duplicateTypeIdentifier(codec.typeIdentifier)
            }
        }
        self.codecs = codecs
        self.acceptsHEIC = false
    }

    public var formatIDs: [String] {
        codecs.map(\.formatID)
    }

    public func codec(formatID: String) -> (any ImageCodec)? {
        codecs.first { $0.formatID == formatID }
    }

    public func codec(detecting data: Data) throws -> any ImageCodec {
        let matches = codecs.filter { $0.matchesSignature(data) }
        guard !matches.isEmpty else {
            throw ImageCodecRegistryError.unsupportedFormat
        }
        guard matches.count == 1 else {
            throw ImageCodecRegistryError.ambiguousSignature(
                matches.map(\.formatID).sorted())
        }
        return matches[0]
    }

    // HEIC is an original asset, not an encoding choice. Explicitly injected
    // registries still control the entire set of input and output formats.
    package func inputFormat(for data: Data) throws -> (formatID: String, typeIdentifier: String) {
        if acceptsHEIC, ImageReferencePixels.mediaType(of: data) == "image/heic" {
            return ("heic", UTType.heic.identifier)
        }
        let codec = try codec(detecting: data)
        return (codec.formatID, codec.typeIdentifier)
    }

    private init(validatedCodecs: [any ImageCodec]) {
        codecs = validatedCodecs
        acceptsHEIC = true
    }
}
