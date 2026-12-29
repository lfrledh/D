import DWorkbench
import Foundation

extension WorkflowCanvasTransfer {
    func matchesOutputScope(_ scope: WorkflowCanvasScope) -> Bool {
        guard case .output(
            let rootGraphID,
            let bodyPath,
            let graphID,
            let revision,
            _, _, let projectID, let instanceID
        ) = self else { return false }
        return projectID == scope.projectID && instanceID == scope.instanceID
            && rootGraphID == scope.rootGraphID
            && bodyPath == scope.bodyPath.map(WorkflowCanvasBodyLocation.init)
            && graphID == scope.graphID
            && revision == scope.rootRevision
    }
}
