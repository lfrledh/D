import Foundation

extension QuickDraft {
    func archiveReferences() throws -> [WorkflowAssetReference] {
        // A model draft cannot independently resolve a run-bound library
        // source or an embedded control graph. Never package a dangling link.
        guard node.control == nil, !(node.librarySources ?? []).contains(where: {
            if case .runtime = $0 { return true }
            return false
        }) else { throw ProjectStoreError.missingAsset }
        var refs = try WorkflowCheckpointValidation.assetReferences(in: node)
        for value in inputs.values {
            refs += WorkflowAssetContainer.references(in: value)
        }
        return refs
    }

    func matchesArchiveSelection(_ other: QuickDraft) throws -> Bool {
        guard self == other else { return false }
        // String equality alone accepts different UTF-8 spellings.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self) == encoder.encode(other)
    }
}

public enum QuickDraftArchiveResult: Sendable, Equatable {
    case kept
    case removed
    case needsMoreSpace
    case filesOnly(URL)
}

extension QuickCreationState {
    /// Intermediate splits are private proposals. All of them target the
    /// same next disk revision, including when its decimal length grows.
    func proposingRemoval(of chosen: QuickDraft, after base: UInt64) throws -> QuickCreationState {
        guard base < UInt64.max, revision == base || revision == base + 1,
              let index = drafts.firstIndex(where: { $0.id == chosen.id }),
              try drafts[index].matchesArchiveSelection(chosen) else {
            throw ProjectStoreError.externalModification
        }
        var reduced = self
        reduced.revision = base + 1
        reduced.drafts.remove(at: index)
        let family = QuickCategory.category(for: chosen.node.operationID)
        let replacement = reduced.drafts.last {
            QuickCategory.category(for: $0.node.operationID) == family
        }?.id
        if let family, navigation?.lastDrafts[family.rawValue] == chosen.id {
            reduced.navigation?.lastDrafts[family.rawValue] = replacement
        }
        if selectedDraftID == chosen.id { reduced.selectedDraftID = replacement }
        try reduced.validate()
        return reduced
    }

    func fitsDraftArchive() throws -> Bool {
        do {
            _ = try checkedPublication()
            return true
        } catch let issue as WorkflowIssue where issue.code == "project.failure.quickRecordSizeLimit" {
            return false
        }
    }
}
