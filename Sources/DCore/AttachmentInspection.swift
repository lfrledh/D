import Foundation

/// Installation inspectors are read-only. They never receive a filesystem path
/// to the library, a raw descriptor, or authority to publish or remove a file.
public protocol InstallationReader {
    func read(_ relative: String, maximum: Int) throws -> Data
    func tensorHeader(_ relative: String) throws -> (size: UInt64, data: Data)
}

public struct AttachmentFile: Sendable, Equatable {
    public let path: String
    public let size: UInt64
    public let sha256: String

    public init(path: String, size: UInt64, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

public struct AttachmentMismatch: Error {
    public init() {}
}

/// The converter implementation owns the format. Its inventory, never a
/// journal, limits which leaves the application can publish or reclaim.
public protocol AttachmentInspection: Sendable {
    static var engine: String { get }
    static var converter: String { get }
    static var version: Int { get }
    static var directory: String { get }
    static var recipe: String { get }
    static var completionLeaf: String { get }
    static var leaves: Set<String> { get }
    static func estimate(in source: any InstallationReader) throws -> UInt64
    static func inspect(_ prepared: any InstallationReader, source: any InstallationReader,
                        files: [AttachmentFile], previous: [AttachmentFile]) throws -> [AttachmentFile]
}
