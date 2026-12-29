import Foundation

/// Static composition root; adding an operation does not change the scheduler.
enum WorkflowBuiltins {
    static let operations: [WorkflowOperation] = [
        WorkflowTextOperations.textInput,
        WorkflowAssetOperations.assetReference,
        WorkflowTextOperations.textTemplate,
        WorkflowTextOperations.textRewrite,
        WorkflowImageOperations.imageGenerate, WorkflowImageOperations.devGenerate,
        WorkflowTextOperations.textConfirm,
        WorkflowAssetOperations.assetChoose,
        WorkflowImageOperations.imageResize,
        WorkflowImageOperations.imageConvert,
        WorkflowAssetOperations.assetExport, WorkflowAssetOperations.dataExport,
        WorkflowRemoveBlankLines.operation, WorkflowCandidateList.operation, WorkflowACEOperation.operation,
    ] + WorkflowContainerOperations.operations + WorkflowControlOperations.operations + WorkflowDataOperations.operations + WorkflowLanguageOperations.operations + WorkflowMusicOperations.operations + WorkflowExternalVideoOperations.operations + CreativeOperations.all
}
