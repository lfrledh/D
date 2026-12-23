import DWorkbench
import SwiftUI

@MainActor struct QuickCanvasRequest {
    let reference: WorkflowAssetReference
    let source: ProjectStore
    let controller: WorkflowController
    let current: @MainActor () -> Bool
    let dismiss: @MainActor () -> Void
}

enum QuickCanvasResult: Equatable {
    case recipe(UUID), modelChanged, asset

    var message: String {
        switch self {
        case .recipe: "quick.continue.created"
        case .modelChanged: "quick.continue.modelChanged"
        case .asset: "quick.continue.fallback"
        }
    }

    // Never turn a write failure or a changed target into a second edit.
    @MainActor static func insert(create: () async throws -> UUID, insertAsset: (Self) async throws -> Void) async throws -> Self {
        do { return .recipe(try await create()) }
        catch let cause as QuickRecipeFailure {
            try Task.checkCancellation()
            switch cause {
            case .targetChanged: throw cause
            case .installationChanged: try await insertAsset(.modelChanged); return .modelChanged
            case .notCollected, .sourceUnavailable, .incompleteParameters, .missingInput, .unsupportedOutput:
                try await insertAsset(.asset); return .asset
            }
        }
    }
}

struct QuickCanvasNotice {
    let owner: ObjectIdentifier
    let graph: UUID
    let result: QuickCanvasResult
    let node: UUID?
    let failure: WorkflowIssue?
    let action: @MainActor () -> Void
    let close: @MainActor () -> Void

    /// "Created" only reports what happened. A note that still offers a next
    /// step or a save retry stays until the person acts on it or closes it.
    var isReceipt: Bool {
        guard failure == nil, case .recipe = result else { return false }
        return true
    }
    func retires(planOpen: Bool, running: Bool) -> Bool { isReceipt && (planOpen || running) }
    static func remains(_ note: Self?, graph: UUID?, onCanvas: Bool) -> Bool {
        guard let note else { return false }
        return !note.isReceipt || (onCanvas && note.graph == graph)
    }
}
extension EnvironmentValues {
    @Entry var quickCanvasNotice: QuickCanvasNotice? = nil
}
