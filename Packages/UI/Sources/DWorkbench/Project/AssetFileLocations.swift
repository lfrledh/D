import DInference
import Darwin
import Foundation

/// Placement is separate from the immutable workflow content/version and from tags.
public enum AssetImportMode: String, Sendable, CaseIterable { case reference, copy }
public enum AssetLocationRole: String, Codable, Sendable { case externalOriginal, independentCopy, projectCopy }
public enum AssetLocationStatus: String, Codable, Sendable {
    case verified, pendingVerification, offline, needsAuthorization, missing, changed, corrupt, previewOnly
}
public struct AssetFileLocation: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var libraryID: UUID
    public var libraryName: String
    public var role: AssetLocationRole
    /// Private local location data; backup projects strip it, portable manifests never encode it.
    public var url: URL?
    public var bookmark: Data?
    public var fingerprint: AssetFileFingerprint?
    public var registeredAt: Date
    public var lastVerifiedAt: Date?
    public var contentCreatedAt: Date?
    public init(id: UUID = UUID(), libraryID: UUID = UUID(), libraryName: String, role: AssetLocationRole,
                url: URL? = nil, bookmark: Data? = nil, fingerprint: AssetFileFingerprint? = nil,
                registeredAt: Date = Date(), lastVerifiedAt: Date? = nil, contentCreatedAt: Date? = nil) {
        self.id = id; self.libraryID = libraryID; self.libraryName = libraryName; self.role = role
        self.url = url; self.bookmark = bookmark; self.fingerprint = fingerprint
        self.registeredAt = registeredAt; self.lastVerifiedAt = lastVerifiedAt; self.contentCreatedAt = contentCreatedAt
    }
}
public struct AssetFileLocations: Codable, Sendable, Equatable {
    public var sha256: String
    public var byteCount: UInt64
    public var preferredLocationID: UUID
    public var locations: [AssetFileLocation]
    public init(sha256: String, byteCount: UInt64, preferredLocationID: UUID, locations: [AssetFileLocation]) {
        self.sha256 = sha256; self.byteCount = byteCount; self.preferredLocationID = preferredLocationID; self.locations = locations
    }
    func validate() throws {
        guard PitchSourceIdentity.isDigest(sha256), byteCount <= UInt64(Int.max), !locations.isEmpty, locations.count <= 64,
              Set(locations.map(\.id)).count == locations.count,
              locations.contains(where: { $0.id == preferredLocationID }),
              locations.allSatisfy({ !$0.libraryName.isEmpty && ($0.role == .projectCopy || ($0.url?.isFileURL == true && $0.bookmark != nil)) }) else {
            throw ProjectStoreError.invalidProject("素材位置记录损坏，未覆盖。", presentationCode: "project.failure.assetLocationRecordCorrupt")
        }
    }
}
/// Display reasons are values; diagnostics remain available to CLI and technical details.
public enum AssetFileIssue: String, Sendable {
    case metadataChanged, contentMismatch, unsafeFile, authorization, offline, missing
    case unverified, missingDigest, checkFailed, insufficientSpace
}
public struct AssetFileOperationFailure: Error, LocalizedError, Sendable {
    public enum Stage: Sendable { case notPublished, writtenVerification, writtenCommit, writtenSync }
    public let issue: AssetFileIssue
    public let stage: Stage
    public let destination: URL?
    public let diagnostic: String
    public let presentationArguments: [String: String]
    public var errorDescription: String? { diagnostic }
    public init(_ issue: AssetFileIssue, stage: Stage = .notPublished, destination: URL? = nil, diagnostic: String, cause: (any Error)? = nil) {
        self.issue = issue; self.stage = stage; self.destination = destination; self.diagnostic = diagnostic
        self.presentationArguments = cause.map { DIssue.causeArguments(for: $0) } ?? [:]
    }
    public static func classify(_ error: Error) -> AssetFileIssue {
        if let failure = error as? Self { return failure.issue }
        if let error = error as? ProjectStoreError {
            switch error {
            case .unsafePath: return .unsafeFile
            case .missingAsset: return .missing
            default: break // externalModification can mean the project changed, not file content.
            }
        }
        let e = error as NSError
        if e.domain == NSPOSIXErrorDomain {
            switch Int32(e.code) {
            case EACCES, EPERM: return .authorization
            case ENOENT: return .missing
            case ENOSPC: return .insufficientSpace
            default: break
            }
        }
        if e.domain == NSCocoaErrorDomain {
            switch e.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return .missing
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return .authorization
            case NSFileWriteOutOfSpaceError: return .insufficientSpace
            default: break
            }
        }
        return .checkFailed
    }
}

enum AssetCopyCheckpoint: Sendable { case published(URL), verified(URL), beforeCommit(URL) }

public struct AssetLocationInspection: Sendable, Identifiable {
    public var id: UUID { location.id }
    public let location: AssetFileLocation
    public let status: AssetLocationStatus
    public let reason: String?
    public let resolvedURL: URL?
    public var issue: AssetFileIssue? = nil
    public var diagnosticCode: String? = nil
    public var diagnosticArguments: [String: String] = [:]
}
public struct AssetLocationOverview: Sendable {
    public let asset: ProjectAsset
    public let contentSHA256: String?
    public let byteCount: UInt64?
    public let locations: [AssetLocationInspection]
    public let selectedLocationID: UUID?
    public let knownUseCount: Int
    public let knownUses: [AssetKnownUse]
}
public struct AssetKnownUse: Sendable, Identifiable {
    public enum Kind: Sendable, Equatable { case graph, derivedAsset, run }
    public let id: String
    public let kind: Kind
    public let title: String
    public let detail: String
    public let graphID: UUID?
    public let nodeID: UUID?
    public let assetID: UUID?
    public enum PathPart: Sendable, Equatable {
        case graph(String, UUID), node(String, UUID), branchTrue, branchFalse, mapBody, loopBody
    }
    public var displayName: String? = nil
    public var path: [PathPart] = []
    public var createdAt: Date? = nil
    public var additionalNodeCount: Int = 0
    public var toolVersion: Int? = nil
    /// Owner identity without the legacy display labels embedded in `id`.
    public var referenceID: String? = nil
    public var operationID: String? = nil
}
public struct AssetLibraryAvailability: Sendable, Identifiable {
    public var id: UUID { libraryID }
    public let libraryID: UUID
    public let name: String
    public let offline: Int
    public let needsAuthorization: Int
    public let missing: Int
}
public struct ProjectFileOverview: Sendable {
    public let projectID: UUID
    public let revision: UInt64
    public let assets: [AssetLocationOverview]
    public let bytesToCollect: UInt64
    public let externalCount: Int
    public let libraryAvailability: [AssetLibraryAvailability]
}
public struct AssetRelocationResult: Sendable, Identifiable {
    public let id: UUID
    public let matched: Bool
    public let message: String
    public enum Outcome: Sendable { case relocated, collected, noMatch, ambiguous, failed, cancelled, notProcessed }
    public var outcome: Outcome = .failed
    public var assetName: String? = nil
    public var sourcePath: String? = nil
    public var failure: AssetFileOperationFailure? = nil
}

extension AssetLocationFiles {
    static func register(_ url: URL, read: Read, role: AssetLocationRole) throws -> AssetFileLocation {
        // A generation in another project's private snapshot store can be
        // retired while that project is open. It is safe to copy, not to link.
        if role == .externalOriginal {
            let path = url.standardizedFileURL
            let parent = path.deletingLastPathComponent()
            if parent.lastPathComponent.lowercased() == "workflows",
               parent.deletingLastPathComponent().pathExtension.lowercased() == ProjectPackageFormat.filenameExtension,
               path.pathExtension.lowercased() == "json",
               UUID(uuidString: path.deletingPathExtension().lastPathComponent) != nil {
                throw ProjectStoreError.unsafePath(path.lastPathComponent)
            }
        }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
        let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        // The explicitly selected parent is this registered location's root. Aliases of the
        // same directory group together, without scanning or creating a second index.
        let fd = try ProjectFiles.openDirectory(url.deletingLastPathComponent()); defer { Darwin.close(fd) }
        var s = stat(); guard fstat(fd, &s) == 0 else { throw ProjectFiles.error() }
        let key = hash(Data("d.asset-library.v1:\(s.st_dev):\(s.st_ino)".utf8))
        let hex = String(key.prefix(32)); let pieces = [8, 4, 4, 4, 12]
        var cursor = hex.startIndex
        let uuidText = pieces.map { count -> String in let end = hex.index(cursor, offsetBy: count); defer { cursor = end }; return String(hex[cursor..<end]) }.joined(separator: "-")
        guard let libraryID = UUID(uuidString: uuidText) else { throw ProjectStoreError.invalidProject("位置身份无效。", presentationCode: "project.failure.invalidLocationIdentity") }
        return .init(libraryID: libraryID, libraryName: url.deletingLastPathComponent().lastPathComponent,
                     role: role, url: url, bookmark: bookmark, fingerprint: read.fingerprint,
                     lastVerifiedAt: Date(), contentCreatedAt: created)
    }
    static func withResolved<T>(_ location: AssetFileLocation, _ body: (URL) throws -> T) throws -> T {
        guard let bookmark = location.bookmark else { throw AssetFileOperationFailure(.authorization, diagnostic: "Missing location bookmark") }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw AssetFileOperationFailure(.authorization, diagnostic: "Stale location bookmark") }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
    static func inspect(_ location: AssetFileLocation, expected: AssetFileLocations, deep: Bool, maximum: Int) -> AssetLocationInspection {
        do {
            return try withResolved(location) { url in
                var s = stat()
                if lstat(url.path, &s) != 0 {
                    let code = errno
                    let status: AssetLocationStatus
                    if code == EACCES || code == EPERM { status = .needsAuthorization }
                    else if let original = location.url, original.path.hasPrefix("/Volumes/"), original.pathComponents.count > 2,
                            !FileManager.default.fileExists(atPath: "/Volumes/" + original.pathComponents[2]) { status = .offline }
                    else { status = .missing }
                    return .init(location: location, status: status, reason: String(cString: strerror(code)), resolvedURL: url, issue: status == .offline ? .offline : (status == .needsAuthorization ? .authorization : .missing), diagnosticArguments: ["domain": NSPOSIXErrorDomain, "systemCode": String(code)])
                }
                guard s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1 else { return .init(location: location, status: .corrupt, reason: "Location is not an independent regular file", resolvedURL: url, issue: .unsafeFile) }
                if !deep {
                    let status: AssetLocationStatus = location.lastVerifiedAt != nil && location.fingerprint == AssetFileFingerprint(s) ? .verified : .pendingVerification
                    return .init(location: location, status: status, reason: status == .verified ? nil : "文件身份变化，使用前需核对内容。", resolvedURL: url, issue: status == .verified ? nil : .metadataChanged)
                }
                let current = try read(url, maximum: maximum)
                let valid = current.data.count == expected.byteCount && hash(current.data) == expected.sha256
                return .init(location: location, status: valid ? .verified : .changed,
                             reason: valid ? nil : "Content digest does not match recorded version", resolvedURL: url, issue: valid ? nil : .contentMismatch)
            }
        } catch {
            var status: AssetLocationStatus = AssetFileOperationFailure.classify(error) == .authorization ? .needsAuthorization : .pendingVerification
            if let original = location.url {
                var s = stat()
                let result = lstat(original.path, &s)
                if result != 0, errno == ENOENT {
                    status = .missing
                    if original.path.hasPrefix("/Volumes/"), original.pathComponents.count > 2,
                       !FileManager.default.fileExists(atPath: "/Volumes/" + original.pathComponents[2]) { status = .offline }
                } else if result == 0, s.st_mode & S_IFMT != S_IFREG { status = .corrupt }
            }
            if error as? ProjectStoreError == .externalModification { status = .changed }
            let issue: AssetFileIssue = switch status {
            case .offline: .offline
            case .missing: .missing
            case .corrupt: .unsafeFile
            case .needsAuthorization: .authorization
            case .changed: .contentMismatch
            default: .checkFailed
            }
            return .init(location: location, status: status, reason: error.localizedDescription, resolvedURL: location.url, issue: issue, diagnosticCode: DIssue.presentation(for: error)?.code, diagnosticArguments: DIssue.causeArguments(for: error))
        }
    }
}
