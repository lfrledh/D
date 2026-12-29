import Foundation
import DInference
import Observation

/// Only explicit full-result operations create a record. A historical copy marker,
/// library membership or a body-only transfer is never evidence of an operation.
struct QuickCollectionRecord: Codable, Equatable, Sendable {
    let target: WorkflowController.CollectionTarget
    let destination: WorkflowAssetReference
    var saved: Bool

    func matches(_ record: WorkflowAssetRecord) -> Bool {
        let source = target.source
        guard record.reference == destination, source.assetID == destination.assetID,
              source.kind == destination.kind, PitchSourceIdentity.isDigest(source.sha256) else { return false }
        if target.sourceInstanceID == target.instanceID { return source == destination }
        if source == destination { return true } // independently restored exact version
        return record.operationID == "d.asset.explicit-copy" &&
            record.metadata["copiedFromProject"] == source.projectID.uuidString &&
            record.metadata["copiedFromVersion"] == source.version.uuidString &&
            record.metadata["copiedFromSHA256"] == source.sha256 &&
            (source.kind == .notes || source.kind == .chords || source.sha256 == destination.sha256)
    }

    func receipt(in manifest: ProjectManifest, collection: WorkflowAssetCollection) -> WorkflowController.CollectionReceipt? {
        guard target.instanceID == manifest.effectiveInstanceID, destination.projectID == manifest.id,
              target.name == manifest.name else { return nil }
        if collection.contains(.asset(destination)) {
            return .saved(target, destination: destination, reused: true)
        }
        // A removed or undone saved item must never reappear as a retry.
        guard !saved else { return nil }
        return .failed(target, .init("Retained copy", code: "workflow.issue.collectionCopyRetained"), copyRetained: true)
    }
}

public extension WorkflowController.CollectionReceipt {
    var target: WorkflowController.CollectionTarget {
        switch self {
        case .saved(let target, _, _), .failed(let target, _, _), .cancelled(let target): return target
        }
    }

    /// A retry continues the selected operation. Choosing another project is a new action.
    func retryTarget(source: ProjectManifest, reference: WorkflowAssetReference,
                     destination: ProjectManifest) -> WorkflowController.CollectionTarget? {
        guard case .failed(let target, _, _) = self,
              target.source == reference, source.id == reference.projectID,
              source.effectiveInstanceID == target.sourceInstanceID,
              destination.effectiveInstanceID == target.instanceID, destination.name == target.name else { return nil }
        return target
    }

    @MainActor func retryCollection(in controller: WorkflowController, from source: ProjectStore,
                                    isCurrent: () -> Bool) async -> Self {
        guard case .failed(let request, let issue, let retained) = self, !Task.isCancelled, isCurrent(),
              controller.assetLibraryOwner?.instanceID == request.instanceID else { return .cancelled(target) }
        if issue.code == "project.failure.assetLibraryChangedBeforeSave" {
            // Refresh a stale baseline only when Undo/Redo cannot replay older library state.
            guard controller.canEditLibraryMetadata, !controller.canUndoCollection, !controller.canRedoCollection else {
                return .failed(request, DIssue(issue.reason, code: "quick.collect.reopen"), copyRetained: retained)
            }
            await controller.initializeAssetCollection()
        }
        if retained {
            return await controller.retryRetainedCollection(request, isCurrent: isCurrent)
        }
        return await controller.collectResult(request, from: source, isCurrent: isCurrent)
    }

    /// The viewer reads and verifies this exact version from the destination store.
    /// Neither the source project nor the current library filter participates in lookup.
    func viewDestination(in manifest: ProjectManifest) -> WorkflowAssetReference? {
        guard case .saved(let target, let destination, _) = self,
              manifest.effectiveInstanceID == target.instanceID, manifest.id == destination.projectID,
              target.name == manifest.name, target.source.assetID == destination.assetID,
              target.source.kind == destination.kind,
              manifest.assets.contains(where: { $0.id == destination.assetID }) else { return nil }
        return destination
    }
}

/// One prompt stem for presentation names and Quick export suggestions.
public enum GeneratedAssetName {
    public static func stem(_ prompt: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:"))
        let clean = prompt.components(separatedBy: forbidden).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = String(clean.prefix(24).prefix { !"，。,.；;".contains($0) }).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return stem
    }

    static func title(prompt: String, project: String, existing: [ProjectAsset]) -> String {
        // Respect the tightest media name limit without splitting graphemes.
        func prefix(_ text: String, bytes: Int) -> String {
            var result = ""
            for ch in text {
                guard result.utf8.count + ch.utf8.count <= bytes else { break }
                result.append(ch)
            }
            return result
        }
        let name = prefix(stem(prompt), bytes: 256)
        if !name.isEmpty { return name }
        let taken = Set(existing.map(\.name))
        var ordinal = 1
        while true {
            let suffix = " " + String(ordinal)
            let candidate = prefix(project, bytes: 256 - suffix.utf8.count) + suffix
            if !taken.contains(candidate) { return candidate }
            ordinal += 1
        }
    }
}

/// Quick creation is a single existing operation, not a hidden workflow graph.
public struct QuickDraft: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var node: WorkflowNode
    public var inputs: [String: WorkflowValue]
    public var fieldText: [String: String] = [:]
    public var attempts = 1
    public init(id: String, node: WorkflowNode, inputs: [String: WorkflowValue] = [:]) {
        self.id = id; self.node = node; self.inputs = inputs
    }
}
public struct QuickRunRecord: Codable, Sendable, Equatable, Identifiable {
    public var languageEnd: WorkflowLanguageEnd? = nil
    public var executionRecords: [InferenceExecutionRecord]? = nil
    public enum Status: String, Codable, Sendable { case running, completed, partial, cancelled, failed, interrupted }
    public let id: UUID
    public let draft: QuickDraft
    public let createdAt: Date
    public var batchID: UUID? = nil
    public var attemptIndex: Int? = nil
    public var retryOf: UUID? = nil
    public var installationID: UUID? = nil
    public var status: Status
    public var outputs: [String: WorkflowValue]
    public var candidates: [WorkflowCandidate]
    public var issue: String? { didSet { issueCode = nil; issueArguments = nil } }
    public var issueCode: String? = nil
    public var issueArguments: [String: String]? = nil
    mutating func retainFailure(_ error: any Error) {
        issue = error.localizedDescription
        let presentation = DIssue.presentation(for: error)
        issueCode = presentation?.code; issueArguments = presentation?.arguments
    }
}
/// Output-family navigation does not restrict the selected model's input ports.
public enum QuickCategory: String, Codable, Sendable, CaseIterable {
    case text, image, video, audio
    public static func category(for operationID: String) -> QuickCategory? {
        WorkflowRegistry.standard.operation(operationID)?.definition.quickCategory
    }
}
public enum QuickTextPresentation: String, Codable, Sendable { case chat, single }
public struct QuickNavigationState: Codable, Sendable, Equatable {
    public var selected: QuickCategory
    public var lastDrafts: [String: String]
    public init(selected: QuickCategory, lastDrafts: [String: String] = [:]) {
        self.selected = selected; self.lastDrafts = lastDrafts
    }
}
public struct QuickCreationState: Codable, Sendable, Equatable {
    public var version = 1
    public var revision: UInt64 = 0
    public var selectedDraftID: String?
    public var navigation: QuickNavigationState?
    public var textPresentation: QuickTextPresentation?
    public var drafts: [QuickDraft] = []
    public var runs: [QuickRunRecord] = []
    public init() {}
    func checkedPublication() throws -> Data {
        guard drafts.count <= 512, runs.count <= ProjectStorageBudget.quickRuns else {
            throw DIssue(code: "project.failure.quickRecordSizeLimit")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= ProjectStorageBudget.quickLimit(runs: runs.count),
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalQuickBytes) else {
            throw DIssue(code: "project.failure.quickRecordSizeLimit")
        }
        return data
    }

    public func validate() throws {
        guard version == 1, drafts.count <= 512, runs.count <= ProjectStorageBudget.quickRuns,
              Set(drafts.map(\.id)).count == drafts.count, Set(runs.map(\.id)).count == runs.count,
              selectedDraftID == nil || drafts.contains(where: { $0.id == selectedDraftID }) else {
            throw DIssue(code: "quick.failure.recordVersionOrContentInvalid")
        }
        if let navigation {
            for (category, draftID) in navigation.lastDrafts {
                guard let family = QuickCategory(rawValue: category),
                      let draft = drafts.first(where: { $0.id == draftID }),
                      QuickCategory.category(for: draft.node.operationID) == family else {
                    throw DIssue(code: "quick.failure.categoryRecordInvalid")
                }
            }
            guard selectedDraftID == navigation.lastDrafts[navigation.selected.rawValue] else {
                throw DIssue(code: "quick.failure.categoryDraftMismatch")
            }
        }
        func validateDraft(_ draft: QuickDraft) throws {
            guard !draft.id.isEmpty, draft.id.utf8.count <= 2048,
                  (1...8).contains(draft.attempts),
                  WorkflowRegistry.standard.operation(draft.node.operationID)?.definition.modelKind != nil else {
                throw DIssue(code: "quick.failure.recordUnknownModelOperation")
            }
        }
        for draft in drafts { try validateDraft(draft) }
        for run in runs { try validateDraft(run.draft) }
    }
}
