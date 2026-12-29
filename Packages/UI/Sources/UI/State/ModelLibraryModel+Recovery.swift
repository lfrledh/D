import AppKit
import DWorkbench
import DInference
import Foundation
import Observation
import Synchronization
import SwiftUI

extension ModelLibraryModel {
    public struct Recovery: Equatable, Sendable {
        public enum Action: String, Sendable {
            case chooseRoot, reuseLibrary, chooseCredential, viewDownload
            public var titleKey: String {
                switch self {
                case .chooseRoot: "start.picker.another"
                case .reuseLibrary: "modelRecovery.reuse"
                case .chooseCredential: "modelManagement.credentialChoose"
                case .viewDownload: "modelManagement.viewDownload"
                }
            }
        }
        public struct Option: Identifiable, Equatable, Sendable {
            public let id: Action
            public var titleKey: String { id.titleKey }
            public let recommended: Bool
        }
        public let id: UUID
        public let key: String
        public var summaryKey: String {
            switch key {
            case "model.failure.otherLibraryLocation": "modelRecovery.foreign"
            case "modelManagement.insufficientSpace": "modelRecovery.spaceDetails"
            case "model.failure.modelDigestMismatch", "model.failure.modelFileIdentityMismatch": "modelRecovery.digest"
            case "modelManagement.local.missingComponent":
                arguments["file"] == nil || arguments["file"] == "—" ? "modelRecovery.missing" : key
            case "model.failure.queueStateSaveFailed": "modelRecovery.queue"
            case "project.failure.alreadyExists": "modelRecovery.exists"
            default: key
            }
        }
        public let arguments: [String: String]
        public let diagnostic: String
        public fileprivate(set) var actions: [Option] = []
        public var action: Action? { actions.first?.id }
        public var actionTitleKey: String? { action?.titleKey }
        public var recommended: Bool { actions.first?.recommended == true }
    }

    // Persisted errors and nested causes may contain arbitrary paths, URLs,
    // tokens and server responses. Export only known keys and typed scalars.
    public enum FailureContext: String, Sendable {
        case model = "modelManagement.operationFailed"
        case collection = "modelRecovery.collect"
        case save = "modelRecovery.save"
        case other = "modelRecovery.unknown"
    }
    static func failure(code: String?, arguments: [String: String] = [:], space: ModelSpaceFailure? = nil,
                        context: FailureContext = .model) -> Recovery {
        let candidate = space != nil ? "modelManagement.insufficientSpace" : code ?? context.rawValue
        let template = workflowText(nil, candidate, fallback: "—")
        let key = template == "—" ? context.rawValue : candidate
        var safe: [String: String] = [:]
        for name in (try? LanguagePackCodec.placeholderNames(in: template, key: key)) ?? [] {
            if ["code", "systemCode", "status", "required", "available", "count"].contains(name),
               let raw = arguments[name], let number = Int64(raw) {
                safe[name] = String(number)
            } else {
                safe[name] = "—"
            }
        }
        // Only repeat a pair that belongs to the same bundled catalog entry.
        // Free-form filenames and values from external diagnostics stay private.
        if key == "modelManagement.local.missingComponent",
           let title = arguments["model"], let file = arguments["file"],
           let entries = try? ModelCatalog.entries(),
           entries.contains(where: { $0.title == title && $0.files.contains { $0.path == file } }) {
            safe["model"] = title
            safe["file"] = file
        }
        if let space {
            safe["required"] = formatBytes(space.required)
            safe["available"] = formatBytes(space.available)
        }
        var details = [key]
        for name in ["causeCode", "additionalCauseCode"] {
            guard let cause = arguments[name], workflowText(nil, cause, fallback: "—") != "—" else { continue }
            details.append(cause)
        }
        if let raw = arguments["systemCode"], let number = Int32(raw) { details.append(String(number)) }
        return Recovery(id: UUID(), key: key, arguments: safe, diagnostic: details.joined(separator: " · "))
    }

    public static func failure(_ error: any Error, context: FailureContext = .model) -> Recovery? {
        guard !(error is CancellationError) else { return nil }
        let system = error as NSError
        if system.domain == NSCocoaErrorDomain && system.code == CocoaError.userCancelled.rawValue ||
            system.domain == NSURLErrorDomain && system.code == NSURLErrorCancelled { return nil }
        let issue = DIssue.presentation(for: error)
        let value: Recovery
        if let credential = error as? ModelCredentialIssue {
            let key: String = switch credential {
            case .invalidFormat: "modelManagement.accessError.invalidFormat"
            case .keychainWrite: "modelManagement.accessError.keychainWrite"
            case .keychainRead: "modelManagement.accessError.keychainRead"
            case .keychainCleanup: "modelManagement.accessError.keychainCleanup"
            case .tokenRejected: "modelManagement.accessError.tokenRejected"
            case .tokenNetwork: "modelManagement.accessError.tokenNetwork"
            case .invalidSource: "modelManagement.accessError.invalidSource"
            case .sourceRejected: "modelManagement.accessError.sourceRejected"
            case .sourceNetwork: "modelManagement.accessError.sourceNetwork"
            }
            value = failure(code: key, arguments: credential.statusCode.map { ["code": String($0)] } ?? [:],
                            context: context)
        } else if let space = ModelSpaceFailure(error: error) {
            value = failure(code: nil, space: space)
        } else if system.domain == NSCocoaErrorDomain && system.code == CocoaError.fileWriteOutOfSpace.rawValue ||
                    system.domain == NSPOSIXErrorDomain && system.code == Int(ENOSPC) {
            value = failure(code: "modelRecovery.space")
        } else {
            value = failure(code: issue?.code, arguments: issue?.arguments ?? [:], context: context)
        }
        return Recovery(id: value.id, key: value.key, arguments: value.arguments,
                        diagnostic: value.diagnostic + " · " + String(describing: type(of: error)) + " (" + String(system.code) + ")")
    }

    func failedDownload(in state: ModelLibrarySnapshot?) -> ModelDownloadTask? {
        guard let issueDownload, let state,
              let task = state.downloads.first(where: { issueDownload.matches($0) }),
              task.state == .failed || task.postActionError != nil,
              state.resources.first(where: { $0.id == task.resourceID })?.control.downloadOwner == issueDownload,
              pendingActions[task.resourceID.modelID] == nil else { return nil }
        return task
    }

    public var recovery: Recovery? {
        guard errorMessage != nil else { return nil }
        let key = errorCode ?? FailureContext.model.rawValue
        var result = Recovery(id: issueVersion, key: key, arguments: errorArguments,
                              diagnostic: diagnostic.isEmpty ? key : diagnostic)
        guard issueRequest == acquisitionRequest?.id, issueRoot == snapshot?.connectedRootID,
              issueSelection == selectionGeneration, issueInspection == localInspectionID,
              acquisitionRequest?.target?.isCurrent() != false,
              acquisitionSubmissionID == nil, pendingCatalogIDs.isEmpty, !queueCommandPending else { return result }
        if issueDownload != nil {
            if isPresented, acquisitionRequest == nil, failedDownload(in: snapshot) != nil {
                result.actions.append(.init(id: .viewDownload, recommended: true))
            }
            return result
        }
        if canChooseRoot, ["model.failure.otherLibraryLocation", "model.failure.libraryDriveUnavailable",
                           "model.failure.librarySelectionRequired", "model.failure.unknownLibraryContent",
                           "model.failure.managedLibraryMoveOnly", "model.failure.libraryDriveRelocationRequired",
                           "model.failure.libraryVolumeUnavailable", "model.failure.libraryNotConfigured",
                           "modelManagement.local.libraryLocationRequired", "modelManagement.insufficientSpace",
                           "model.failure.insufficientSpaceBytes", "modelRecovery.space"].contains(key) {
            result.actions.append(.init(id: .chooseRoot, recommended: true))
            if conflictSource != nil, localFileChoices.isEmpty, localFileSelection == nil {
                result.actions.append(.init(id: .reuseLibrary, recommended: false))
            }
        } else if canChangeDownloadCredential, ["model.failure.sourceAccessDenied", "model.failure.credentialFileInvalid",
                                               "modelManagement.accessError.tokenRejected", "modelManagement.accessError.keychainRead",
                                               "modelManagement.accessError.sourceRejected"].contains(key) {
            result.actions.append(.init(id: .chooseCredential, recommended: true))
        }
        return result
    }
    public func recover(_ value: Recovery) async {
        guard let action = value.action else { return }
        await recover(value, action: action)
    }

    func revealAttachmentRecoveryRecord(_ record: ModelAttachmentRecoveryRecord) async {
        do {
            let url = try await library.recoveryRecordRevealURL(record)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { report(error, context: managementText("operationFailed")) }
    }
    func confirmableAttachmentSetAside(_ record: ModelAttachmentRecoveryRecord) async -> ModelAttachmentSetAsideConfirmation? {
        clearError()
        do { return try await library.confirmableAttachmentSetAside(record) }
        catch {
            report(error, context: managementText("operationFailed"))
            return nil
        }
    }
    func setAsideAttachmentRecoveryRecord(_ confirmation: ModelAttachmentSetAsideConfirmation) async {
        await command { try await self.library.setAsideAttachmentRecoveryRecord(confirmation) }
    }
}
