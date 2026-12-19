import Darwin
import Foundation

struct QuickDraftArchive: Sendable {
    let destination: URL
    let plan: ProjectBackupPlan
    let reduced: QuickCreationState
}

extension ProjectStore {
    private func requireExternalDraftBackup(_ destination: URL) throws {
        let root = try ProjectFiles.openDirectory(rootURL)
        defer { Darwin.close(root) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try Self.requireExternalParent(parent, outside: root)
    }

    func draftArchive(_ draft: QuickDraft, from captured: QuickCreationState, at destination: URL,
                      token: QuickCreationWriteToken) throws -> QuickDraftArchive {
        try Task.checkCancellation()
        try requireExternalDraftBackup(destination)
        // Check both sides of the split off the UI executor before taking
        // consent. The live ledger can be too large even when each side fits.
        let reduced = try captured.removingDraft(draft)
        var portable = QuickCreationState()
        portable.drafts = [draft]
        portable.selectedDraftID = draft.id
        if let category = QuickCategory.category(for: draft.node.operationID) {
            portable.navigation = .init(selected: category, lastDrafts: [category.rawValue: draft.id])
            if category == .text { portable.textPresentation = .single }
        }
        let plan = try quickRunBackupPlan(portable, token: token)
        return QuickDraftArchive(destination: destination, plan: plan, reduced: reduced)
    }

    func commitDraftRemoval(_ archive: QuickDraftArchive, token: QuickCreationWriteToken,
                            seal: ProjectBackup.RecoverySeal) throws -> QuickCreationWriteToken {
        try Task.checkCancellation()
        try requireExternalDraftBackup(archive.destination)
        guard snapshot().revision == archive.plan.revision, try workflowState().archive != nil else {
            throw ProjectStoreError.externalModification
        }
        // Recheck the sealed package on the actual write path. The normal
        // sidecar writer also checks owner, revision and exact previous bytes.
        return try saveQuickCreationState(archive.reduced, expectedRevision: token.revision, token: token, beforeRename: {
            try Task.checkCancellation()
            try ProjectBackup.requireDraftArchive(archive.plan, at: archive.destination, seal: seal)
        })
    }
}
