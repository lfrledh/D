import DWorkbench
import Foundation
import Darwin

/// Presentation for the existing project-file commands, never a persisted identity.
enum ProjectFileOperation { case general, verify, relink, collect, move, backup, restore }
@MainActor
struct ProjectFilesMessage {
    let key: String
    var arguments: [String: String] = [:]
    var diagnostic: String? = nil
    static func key(_ key: String) -> Self { .init(key: key) }
    func text(_ language: UILanguageStore?) -> String { workflowText(language, key, arguments: arguments) }

    static func failure(_ error: Error, operation: ProjectFileOperation = .general) -> Self {
        let diagnostic = details(error)
        if let error = error as? AssetFileOperationFailure {
            let key: String
            switch error.stage {
            case .writtenVerification: key = "files.error.writtenVerification"
            case .writtenCommit: key = "files.error.copyCommit"
            case .writtenSync: key = "files.error.writtenSync"
            case .notPublished: key = error.issue == .contentMismatch && operation == .relink ? "files.error.relinkMismatch" : "files.issue." + error.issue.rawValue
            }
            return .init(key: key, diagnostic: diagnostic + (error.destination.map { "\n" + $0.path } ?? ""))
        }
        if let error = error as? ProjectBackupError {
            let key: String
            switch error {
            case .incompleteRequiresConfirmation: key = operation == .restore ? "files.restoreIncomplete" : "files.incomplete"
            case .unsafePath: key = "files.issue.unsafeFile"
            case .alreadyExists: key = "files.exists"
            case .invalidPackage: key = operation == .backup ? "files.error.invalidBackupInput" : "files.error.invalidBackup"
            case .integrity: key = "files.error.backupIntegrity"
            case .publishedIntegrity: key = "files.error.writtenVerification"
            case .insufficientSpace: key = operation == .restore ? "files.error.restoreSpace" : "files.error.backupSpace"
            case .posix(let failure):
                if failure.existingBackup { key = "files.error.existingBackup" }
                else if failure.published { key = "files.error.writtenSync" }
                else if failure.code == ENOSPC { key = operation == .restore ? "files.error.restoreSpace" : "files.error.backupSpace" }
                else if failure.code == EPERM || failure.code == EACCES { key = "files.issue.authorization" }
                else { key = operation == .restore ? "files.error.restore" : "files.error.backup" }
            case .foundation(let failure):
                if (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError) ||
                    (failure.underlyingDomain == NSPOSIXErrorDomain && failure.underlyingCode == Int(ENOSPC)) {
                    key = operation == .restore ? "files.error.restoreSpace" : "files.error.backupSpace"
                } else { key = operation == .restore ? "files.error.restore" : "files.error.backup" }
            case .io: key = operation == .restore ? "files.error.restore" : "files.error.backup"
            }
            return .init(key: key, diagnostic: diagnostic)
        }
        if let error = error as? ProjectFilesViewError {
            return .init(key: error.key, diagnostic: diagnostic)
        }
        if let error = error as? ProjectStoreError {
            switch error {
            case .externalModification: return .init(key: "files.error.projectChanged", diagnostic: diagnostic)
            case .alreadyExists: return .init(key: "files.exists", diagnostic: diagnostic)
            default:
                if let presentation = WorkflowIssue.presentation(for: error), let code = presentation.code {
                    return .init(key: code, arguments: presentation.arguments ?? [:], diagnostic: diagnostic)
                }
            }
        }
        if let issue = WorkflowIssue.presentation(for: error), let code = issue.code {
            return .init(key: code, arguments: issue.arguments ?? [:], diagnostic: diagnostic)
        }
        let issue = AssetFileOperationFailure.classify(error)
        return .init(key: "files.issue." + issue.rawValue, diagnostic: diagnostic)
    }

    // Diagnostic values describe identity and failure facts, never a translated sentence.
    private static func details(_ error: any Error) -> String {
        var fields: [String: String] = [:]
        if let issue = WorkflowIssue.presentation(for: error) {
            fields = issue.arguments ?? [:]; fields["code"] = issue.code
        } else if let failure = error as? AssetFileOperationFailure {
            fields = failure.presentationArguments
            fields["code"] = "files.issue." + failure.issue.rawValue
            fields["stage"] = String(describing: failure.stage)
            fields["destination"] = failure.destination?.path
        } else if let failure = error as? ProjectBackupError {
            switch failure {
            case .posix(let value):
                fields = ["code": "project.backup.posix", "operation": value.operation, "systemCode": String(value.code),
                          "published": String(value.published), "existingBackup": String(value.existingBackup)]
            case .foundation(let value):
                fields = ["code": "project.backup.foundation", "operation": value.operation, "domain": value.domain, "systemCode": String(value.code)]
                fields["underlyingDomain"] = value.underlyingDomain
                fields["underlyingCode"] = value.underlyingCode.map(String.init)
            case .unsafePath(let value): fields = ["code": "files.issue.unsafeFile", "reference": value]
            case .alreadyExists(let value): fields = ["code": "files.exists", "reference": value]
            case .invalidPackage: fields = ["code": "files.error.invalidBackup"]
            case .integrity: fields = ["code": "files.error.backupIntegrity"]
            case .publishedIntegrity: fields = ["code": "files.error.writtenVerification", "published": "true"]
            case .incompleteRequiresConfirmation(let missing):
                fields = ["code": "files.restoreIncomplete", "missing": missing.joined(separator: "\n")]
            case .insufficientSpace: fields = ["code": "files.error.backupSpace"]
            case .io: fields = ["code": "files.error.backup"]
            }
        } else if let value = error as? ProjectFilesViewError {
            fields["code"] = value.key
        } else {
            let value = error as NSError
            fields = ["domain": value.domain, "systemCode": String(value.code)]
        }
        return fields.keys.sorted().map { $0 + ": " + (fields[$0] ?? "") }.joined(separator: "\n")
    }

    static func result(_ value: AssetRelocationResult) -> Self {
        switch value.outcome {
        case .relocated: return .key("files.result.relinked")
        case .collected: return .key("files.collected")
        case .noMatch: return .key("files.result.noMatch")
        case .ambiguous: return .key("files.result.ambiguous")
        case .cancelled: return .key("files.result.cancelled")
        case .notProcessed: return .key("files.result.notProcessed")
        case .failed:
            if let failure = value.failure { return .failure(failure) }
            return .init(key: "files.issue.checkFailed", diagnostic: "assetID: " + value.id.uuidString)
        }
    }

    func resultDetails(_ value: AssetRelocationResult, language: UILanguageStore?) -> String {
        [value.id.uuidString, diagnostic ?? value.failure?.diagnostic ?? text(language), value.sourcePath]
            .compactMap { $0 }.joined(separator: "\n")
    }

    static func useTitle(_ value: AssetKnownUse, language: UILanguageStore?) -> String {
        value.displayName ?? (value.kind == .graph ? value.title : workflowText(language, useKindKey(value)))
    }
    static func useSummary(_ value: AssetKnownUse, language: UILanguageStore?) -> String {
        var parts = [workflowText(language, useKindKey(value))]
        if let date = value.createdAt { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if let name = value.path.reversed().compactMap({ part -> String? in
            if case .node(let name, _) = part { return name }; return nil
        }).first { parts.append(name) }
        if value.additionalNodeCount > 0 {
            parts.append(workflowText(language, "files.use.additional", arguments: ["count": String(value.additionalNodeCount)]))
        }
        return parts.joined(separator: " / ")
    }
    private static func useKindKey(_ value: AssetKnownUse) -> String {
        switch value.kind {
        case .graph: value.toolVersion == nil ? "files.use.graph" : "files.use.tool"
        case .run: "files.use.run"
        case .derivedAsset: "files.use.derived"
        }
    }

    static func usePath(_ value: AssetKnownUse, language: UILanguageStore?) -> String {
        value.path.map { part in
            switch part {
            case .graph(let name, let id):
                return workflowText(language, "files.use.workflowReference", arguments: ["name": name, "id": id.uuidString])
            case .node(let name, let id):
                return workflowText(language, "files.use.nodeReference", arguments: ["name": name, "id": id.uuidString])
            case .branchTrue: return workflowText(language, "files.use.branchTrue")
            case .branchFalse: return workflowText(language, "files.use.branchFalse")
            case .mapBody: return workflowText(language, "files.use.mapBody")
            case .loopBody: return workflowText(language, "files.use.loopBody")
            }
        }.joined(separator: " / ")
    }

    static func useDetails(_ value: AssetKnownUse, language: UILanguageStore?) -> String {
        var parts = [value.referenceID ?? value.id]
        if let title = value.displayName ?? (value.kind == .graph ? value.title : nil) { parts.append(title) }
        parts.append(workflowText(language, useKindKey(value)))
        let path = usePath(value, language: language)
        if !path.isEmpty { parts.append(path) }
        if value.kind == .run, !value.path.contains(where: { part in
            if case .node = part { return true }
            return false
        }) {
            parts.append(workflowText(language, "files.use.stepOrRecoveryRecord"))
        }
        if value.additionalNodeCount > 0 {
            parts.append(workflowText(language, "files.use.additional", arguments: ["count": String(value.additionalNodeCount)]))
        }
        if let date = value.createdAt { parts.append(date.formatted()) }
        if let operationID = value.operationID { parts.append(operationID) }
        return parts.joined(separator: "\n")
    }
}

enum ProjectFilesViewError: Error {
    case staleProject, authorization, reveal
    var key: String {
        switch self {
        case .staleProject: "files.error.staleProject"
        case .authorization: "files.issue.authorization"
        case .reveal: "files.error.reveal"
        }
    }
}
