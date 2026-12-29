import DInference
import Darwin
import Foundation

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
