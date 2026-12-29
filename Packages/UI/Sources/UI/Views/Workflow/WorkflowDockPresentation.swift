import SwiftUI
import DWorkbench

/// Secondary panels reserve their width independently of the content-sized run bar.
enum WorkflowDockLayout {
    static func panelWidth(available: CGFloat, settings: Bool = false) -> CGFloat {
        min(settings ? 360 : 440, max(1, available - 32))
    }
}

enum WorkflowReviewStatus {
    static func allReviewed(_ run: WorkflowRun) -> Bool {
        guard run.status == .waiting, run.planCheckpoint?.state == .waiting || run.planCheckpoint == nil else { return false }
        let records = WorkflowWorkspacePanels.records(in: run)
        return !records.contains { $0.step.status == .waiting } && records.contains {
            $0.step.status == .completed && ($0.step.humanTask?.decision != nil || $0.step.decision?.accepted == true)
        }
    }

    @MainActor static func title(_ run: WorkflowRun, language: UILanguageStore?) -> String {
        allReviewed(run) ? workflowText(language, "close04.run.allReviewed") : WorkflowHumanPresentation.runStatus(run, language: language)
    }
}

/// A batch can pause between attempts without leaving any paused run. Keep the
/// stage owner explicit; multiple paused queues require selection in Records.
@MainActor enum WorkflowDockRecovery {
    /// Scope the label only. Saving and stopping remain project-wide commands.
    static func lastRun(in runs: [WorkflowRun], root: UUID?, resolve: (UUID) -> UUID?) -> WorkflowRun? {
        guard let root else { return nil }
        return runs.last { run in
            run.graph.id == root || (run.scope?.originCall != nil && resolve(run.id) == root)
        }
    }

    static func summary(_ run: WorkflowRun?, language: UILanguageStore?) -> String {
        guard let run else { return workflowText(language, "workflow.dock.neverRun") }
        return WorkflowReviewStatus.title(run, language: language)
    }

    enum Target: Hashable { case stage(UUID), run(UUID) }
    struct Snapshot: Equatable {
        let context: WorkflowRunTarget.Context
        let targets: Set<Target>
        var soleTarget: Target? { targets.count == 1 ? targets.first : nil }
    }
    static func pausedQueues(_ controller: WorkflowController) -> [WorkflowBatchStage] {
        controller.batchStages.filter { $0.state == .paused && $0.attempts.contains { $0.state == .queued } }
    }
    static func targets(stageIDs: [UUID], runIDs: [UUID]) -> Set<Target> {
        Set(stageIDs.map(Target.stage) + runIDs.map(Target.run))
    }
    static func capture(_ controller: WorkflowController) -> Snapshot {
        let batchRuns = Set(controller.batchStages.flatMap { $0.attempts.compactMap(\.runID) })
        let runs = controller.runs.filter { !batchRuns.contains($0.id) && WorkflowCanvasPresentation.canResume($0.status) && $0.planCheckpoint?.state == .paused }
        return Snapshot(context: WorkflowRunTarget.Context(controller), targets: targets(stageIDs: pausedQueues(controller).map(\.id), runIDs: runs.map(\.id)))
    }
    static func perform(_ snapshot: Snapshot, stopping: Bool, controller: WorkflowController, showRecords: () -> Void) {
        guard !controller.isRunning, !controller.hasPendingSaves, !controller.isSaving, controller.readOnlyReason == nil else { return }
        guard snapshot == capture(controller), let target = snapshot.soleTarget else { showRecords(); return }
        Task {
            // The task may begin after another command changed the owner or queue.
            guard snapshot == capture(controller), !controller.isRunning, !controller.hasPendingSaves,
                  !controller.isSaving, controller.readOnlyReason == nil else { return }
            switch target {
            case .stage(let id): if stopping { await controller.stopBatchQueue(id) } else { await controller.runBatchStage(id) }
            case .run(let id): if stopping { await controller.stopPausedRun(runID: id) } else { await controller.resume(runID: id) }
            }
        }
    }
}

@MainActor struct WorkflowPausedBatchControls: View {
    let controller: WorkflowController
    let showRecords: () -> Void
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        let snapshot = WorkflowDockRecovery.capture(controller)
        Group {
            if snapshot.soleTarget != nil {
                HStack(spacing: WorkbenchDesign.Space.compactInset) {
                    Button(workflowText(language, snapshot.soleTarget.map { if case .stage = $0 { return "metadata.panel.workspace.resumeQueue" }; return "workflow.dock.resume" } ?? "workflow.dock.resume")) {
                        WorkflowDockRecovery.perform(snapshot, stopping: false, controller: controller, showRecords: showRecords)
                    }.accessibilityIdentifier("workflow-batch-resume")
                    .help(snapshot.soleTarget.map { if case .stage = $0 { return workflowText(language, "metadata.panel.workspace.resumeQueue.help") }; return workflowText(language, "workflow.action.resume") } ?? "")
                    Button(workflowText(language, snapshot.soleTarget.map { if case .stage = $0 { return "workflow.dock.stopRemaining" }; return "workflow.dock.stop" } ?? "workflow.dock.stop")) {
                        WorkflowDockRecovery.perform(snapshot, stopping: true, controller: controller, showRecords: showRecords)
                    }.foregroundStyle(.red).accessibilityIdentifier("workflow-batch-stop")
                }
            } else {
                Button(workflowText(language, "workflow.dock.records"), action: showRecords)
                    .accessibilityIdentifier("workflow-batch-choose")
            }
        }.buttonStyle(WorkflowDockButtonStyle())
            .disabled(controller.isRunning || controller.hasPendingSaves || controller.readOnlyReason != nil)
    }
}

struct WorkflowDockButtonStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let shape = WorkbenchControlShape.capsule
        configuration.label.workbenchSheetFont(WorkbenchDesign.Font.body)
            .padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(minHeight: WorkbenchDesign.Control.rowControl)
            .background(palette.ink(WorkbenchDesign.Ink.listSelected), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed,
                                             ink: palette.foregroundColor, hoverOpacity: WorkbenchDesign.Ink.hover))
    }
}

/// A camera leaf: opening secondary controls must not subscribe the canvas shell
/// or retained libraries to every zoom update.
struct WorkflowCanvasCornerZoom: View {
    @Binding var zoom: CGFloat
    let locked: Bool
    let canFit: Bool
    let fit: () -> Void
    @State private var precisionVisible = false
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String) -> String { workflowText(language, "workflow.dock." + key) }
    var body: some View {
        let currentZoom = WorkbenchDisplayFormat.percent(Int((zoom * 100).rounded()), language: language)
        WorkbenchMenu(text("fineZoom"), keyboardFocusable: true) { actions } label: {
            Text(currentZoom)
                .font(.system(size: WorkbenchDesign.Font.caption).monospacedDigit())
                .padding(.horizontal, WorkbenchDesign.Space.wideLabelInset).frame(minHeight: WorkbenchDesign.Height.bar)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover)).workbenchPanel(in: WorkbenchControlShape.capsule).disabled(locked)
            .accessibilityIdentifier("workflow-canvas-reset-zoom")
            .accessibilityLabel(text("fineZoom")).accessibilityValue(currentZoom)
            .help(text("fineZoom"))
            .workbenchContextMenu(shape: .capsule) { actions }
            .workbenchPopover(isPresented: $precisionVisible, title: workflowText(language, "childPanel.name.zoom")) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(text("fineZoom") + " · " + currentZoom)
                    Slider(value: $zoom, in: WorkflowCanvasLayoutPolicy.sliderZoomRange(current: zoom))
                        .accessibilityLabel(text("fineZoom")).disabled(locked)
                }.padding(14).frame(idealWidth: 240)
            }
    }
    @WorkbenchMenuBuilder private var actions: WorkbenchMenuRows {
        WorkbenchMenuAction(CommonText.zoomInCanvas.text(language)) { zoom = min(WorkflowCanvasLayoutPolicy.zoomRange.upperBound, zoom * 1.2) }.disabled(locked)
        WorkbenchMenuAction(CommonText.zoomOutCanvas.text(language)) { zoom = max(WorkflowCanvasLayoutPolicy.zoomRange.lowerBound, zoom / 1.2) }.disabled(locked)
        WorkbenchMenuAction(workflowText(language, "systemMenu.actualSize")) { zoom = 1 }.disabled(locked)
        WorkbenchMenuAction(workflowText(language, "systemMenu.fit"), action: fit).disabled(locked || !canFit)
        WorkbenchMenuDivider()
        WorkbenchMenuAction(text("fineZoom")) { precisionVisible = true }.disabled(locked)
    }

}

/// Secondary run surfaces already own a glass shell.
struct WorkflowDecisionPrimaryStyle: ViewModifier {
    let flat: Bool
    func body(content: Content) -> some View {
        // The shared primary role is now flat in both presentation contexts.
        content.buttonStyle(WorkbenchPrimaryButtonStyle())
    }
}
