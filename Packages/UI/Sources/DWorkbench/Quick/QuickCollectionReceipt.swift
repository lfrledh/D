import Foundation
import DInference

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
