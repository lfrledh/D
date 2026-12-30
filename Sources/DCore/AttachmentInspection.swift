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

public enum ConversionBranch: Sendable {
    case reject, exclusive, shared
}

/// A staging policy is descriptive only. The owner's open descriptor and
/// filesystem identities, never an engine path, determine what can be read.
public protocol ConversionInspection: Sendable {
    static var engine: String { get }
    static var converter: String { get }
    static var version: Int { get }
    static func permitsRoot(_ stage: String?) -> Bool
    static func branch(_ component: String, below path: [String]) -> ConversionBranch
    static func accountsFor(_ leaf: String, below path: [String]) -> Bool
}

/// A converter without an accounting rule can never obtain space credit.
public extension ConversionInspection {
    static func permitsRoot(_ stage: String?) -> Bool { false }
    static func branch(_ component: String, below path: [String]) -> ConversionBranch { .reject }
    static func accountsFor(_ leaf: String, below path: [String]) -> Bool { false }
}

public struct InventoryFailure: Error {
    public let diagnostic, code: String
    public init(_ diagnostic: String, presentationCode: String) {
        self.diagnostic = diagnostic
        self.code = presentationCode
    }
}

public protocol ExecutionPackInspection: ConversionInspection {
    static var marker: String { get }
    static var stagePrefix: String { get }
    static func permitsExternalSubset(repository: String, revision: String) -> Bool
    static func inspect(manifest: Data, files: [AttachmentFile], repository: String,
                        revision: String) throws -> [AttachmentFile]
}

/// The converter implementation owns the format. Its inventory, never a
/// journal, limits which leaves the application can publish or reclaim.
public protocol AttachmentInspection: ConversionInspection {
    /// Optional localized detail describing the actual files retained by this recipe.
    static var retainedFilesDescriptionKey: String? { get }
    static var directory: String { get }
    static var recipe: String { get }
    static var completionLeaf: String { get }
    static var leaves: Set<String> { get }
    static func estimate(in source: any InstallationReader) throws -> UInt64
    static func inspect(_ prepared: any InstallationReader, source: any InstallationReader,
                        files: [AttachmentFile], previous: [AttachmentFile]) throws -> [AttachmentFile]
}

public extension AttachmentInspection {
    static var retainedFilesDescriptionKey: String? { nil }
}
