import Foundation
import DInference
import Observation

/// Only explicit full-result operations create a record. A historical copy marker,
/// library membership or a body-only transfer is never evidence of an operation.
struct QuickCollectionRecord: Codable, Equatable, Sendable {
    let target: WorkflowCollection.CollectionTarget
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
}

/// Quick creation is a single existing operation, not a hidden workflow graph.
public struct QuickDraft: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var node: WorkflowNode
    public var inputs: [String: WorkflowValue]
    public var fieldText: [String: String] = [:]
    public var attempts = 1

    public var promptSummary: String {
        let p = node.parameters
        return p["promptText"]?.string ?? p["task"]?.string ?? p["prompt"]?.string ?? ""
    }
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
