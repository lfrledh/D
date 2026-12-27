import DWorkbench

/// Reads the same existing gates; it never changes command admission.
@MainActor func canvasHelpReason(_ controller: WorkflowController, readOnly: Bool = false, language: UILanguageStore?) -> String? {
    if let reason = controller.readOnlyReason { return reason }
    if !controller.canReadLibraryMetadata { return consistencyText(language, "help.reason.closed") }
    if controller.externalOperationBusy() { return consistencyText(language, "help.reason.busy") }
    if readOnly || (controller.isRunning && !controller.canEditCanvas) { return consistencyText(language, "help.reason.running") }
    if !controller.graphs.isEmpty && controller.graph == nil { return consistencyText(language, "help.reason.graph") }
    return nil
}
