import DWorkbench
import SwiftUI

@MainActor struct WorkflowBatchPanel: View {
    let controller: WorkflowController
    var revealLibrary: ((WorkflowLibraryContext) -> Void)? = nil
    let inspect: (WorkflowRun, WorkflowPlanCallRecord) -> Void
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @State private var selected: Set<UUID> = []
    @State private var repetitions = 1
    @State private var seedStrategy: WorkflowBatchSeedStrategy = .fixed
    @State private var showPlan = false
    private func text(_ key: String, _ zh: String = "", _ en: String = "") -> String { workspaceText(language, key, zh, en) }
    var body: some View {
        let runsByID = Dictionary(uniqueKeysWithValues: controller.runs.map { ($0.id, $0) })
        VStack(alignment: .leading, spacing: 8) {
            if controller.isRunning, controller.activeBatchID != nil {
                HStack {
                    Button(text("batchPauseReview")) { controller.pause() }.disabled(!controller.canPausePresentation).help(text("batchPauseReview.help"))
                    Button(text("batchCancel")) { Task { await controller.cancel() } }.disabled(controller.activePresentationRun?.status == .cancelling).help(text("batchCancel.help"))
                }
            }
            HStack {
                Text(text("batchReview")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                Spacer()
                Button(text("continueSelected")) { showPlan = true }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(selected.isEmpty || controller.isRunning || controller.hasPendingSaves)
            }
            WorkbenchScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(controller.batchStages.reversed()) { stage in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(WorkflowHumanPresentation.stage(stage, language: language)).font(.headline)
                                Text(workflowText(language, "workflow.batch.state." + stage.state.rawValue)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                Text(stage.createdAt, style: .time).workbenchSheetFont(WorkbenchDesign.Font.caption)
                            }
                            let waiting = Self.pendingReviewCount(stage, runsByID: runsByID)
                            let complete = stage.attempts.filter { $0.state == .completed }.count
                            Text("\(complete)/\(stage.attempts.count) " + text("batchCompleted") +
                                 " · \(waiting) " + text("batchWaiting")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                            HStack {
                                if stage.state == .savingBlocked || stage.attempts.contains(where: { $0.state == .savingBlocked }) || (stage.state == .cancelled && controller.hasPendingSaves) {
                                    Button(text("saveOnly")) { Task { await controller.retryBatchSaving(stage.id) } }.disabled(controller.isRunning).help(text("saveOnly.help"))
                                } else if stage.attempts.contains(where: { $0.state == .queued }), stage.state != .cancelled {
                                    Button(text("resumeQueue")) { Task { await controller.runBatchStage(stage.id) } }.help(text("resumeQueue.help"))
                                        .disabled(controller.isRunning || controller.hasPendingSaves)
                                    Button(workflowText(language, "workflow.dock.stopRemaining")) { Task { await controller.stopBatchQueue(stage.id) } }
                                        .disabled(controller.isRunning || controller.hasPendingSaves)
                                }
                            }
                            ForEach(stage.attempts) { attempt in
                                if let run = runsByID[attempt.runID] { row(attempt, stageID: stage.id, run: run) }
                            }
                        }.padding(8).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                    }
                    if controller.batchStages.isEmpty {
                        Text(text("batchEmpty")).foregroundStyle(.workbenchDetail)
                    }
                }.padding(8)
            }
        }.padding(10)
            .workbenchSheet(isPresented: $showPlan, title: text("nextStage"), size: .read) {
                VStack(alignment: .leading, spacing: 14) {
                    WorkbenchScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Stepper(workflowText(language, "container.perInput", arguments: ["count": String(repetitions)]), value: $repetitions, in: 1...64)
                                .help(workflowText(language, "container.perInput.help"))
                            Text(workflowText(language, "container.runCount", arguments: ["inputs": String(selected.count), "repetitions": String(repetitions), "total": String(selected.count * repetitions)]))
                            Text(text("fixedPrefix")).font(.callout)
                            WorkbenchPicker(text("seedStrategy"), selection: $seedStrategy) {
                                WorkbenchChoice(text("seedFixed"), value: WorkflowBatchSeedStrategy.fixed)
                                WorkbenchChoice(text("seedAutomatic"), value: WorkflowBatchSeedStrategy.automatic)
                            }
                            Text(text("seedEffect")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Spacer()
                        Button(text("confirmNextStage")) {
                            let ids = controller.runs.filter { selected.contains($0.id) }.map(\.id), count = repetitions
                            Task {
                                do {
                                    let stage = try await controller.createNextBatchStage(parentRunIDs: ids, repetitions: count, seedStrategy: seedStrategy)
                                    showPlan = false; selected = []
                                    await controller.runBatchStage(stage)
                                } catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                            }
                        }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                            .disabled(selected.isEmpty || selected.count > 256 / repetitions || controller.isRunning || controller.hasPendingSaves)
                    }
                }.padding(WorkbenchDesign.Space.contentInset)
            }
    }

    // The dispatch ledger records where an attempt first stopped. Human decisions
    // can settle that run later; current work must use its exact live run record.
    static func pendingReviews(in run: WorkflowRun, attempt: WorkflowBatchAttempt) -> [WorkflowPlanCallRecord] {
        guard attempt.runID == run.id, attempt.state != .savingBlocked, run.status == .waiting, run.planCheckpoint?.state != .paused else { return [] }
        return WorkflowWorkspacePanels.records(in: run).filter { $0.step.status == .waiting }
    }
    static func pendingReviewCount(_ stage: WorkflowBatchStage, runsByID: [UUID: WorkflowRun]) -> Int {
        stage.attempts.filter { attempt in
            guard let run = runsByID[attempt.runID] else { return false }
            return !pendingReviews(in: run, attempt: attempt).isEmpty
        }.count
    }

    // Only the candidate-review surface selects assets. Generic human forms and
    // text review keep their own label without changing the inspected call.
    static func reviewActionKey(for step: WorkflowStepRun, registry: WorkflowRegistry) -> String {
        step.humanTask == nil && registry.operation(step.node.operationID)?.definition.interaction == .candidateReview || step.node.operationID == WorkflowAssetContainer.filterID
            ? "reviewGate" : "reviewHumanGate"
    }

    private func row(_ attempt: WorkflowBatchAttempt, stageID: UUID, run: WorkflowRun) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let checked = selected.contains(run.id)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            HStack(alignment: .top) {
                let reason = controller.batchContinuationIssue(run.id)
                Toggle(isOn: Binding(get: { selected.contains(run.id) }, set: { if $0 { selected.insert(run.id) } else { selected.remove(run.id) } })) {
                    Text(workflowText(language, "workflow.batch.attemptOrdinal", arguments: ["ordinal": String(attempt.ordinal)])).monospacedDigit()
                }.toggleStyle(WorkbenchCheckboxStyle()).disabled(reason != nil || controller.isRunning).help(reason.map { workflowText(language, $0.code ?? "workflow.batch.issue.unsettled", fallback: $0.reason) } ?? "")
                VStack(alignment: .leading) {
                    Text(WorkflowReviewStatus.title(run, language: language))
                    if let parent = run.batchParent, let parentRun = controller.runs.first(where: { $0.id == parent.runID }) {
                        Text(text("fixedParent") + " " + WorkflowHumanPresentation.run(parentRun, in: controller.runs, stages: controller.batchStages, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    }
                    if let schedule = run.planCheckpoint?.batchSeeds {
                        DisclosureGroup(text("actualSeeds")) {
                            ForEach(Array(schedule.assignments.enumerated()), id: \.offset) { index, item in
                                Text("\(index + 1) · \(item.value)").workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            }
                            Text(text("seedInherited")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        }
                    }
                    if let seconds = attempt.activeSeconds {
                        Text(text("activeTime") + String(format: " %.2f s", seconds)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    } else { Text(text("timeUnrecorded")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                }
            }
            if let revealLibrary {
                WorkbenchActionRow(CommonText.showInProjectAssetLibrary.text(language), icon: "tray.full") {
                    revealLibrary(.init(controller: controller, source: .attempt(stage: stageID, attempt: attempt.id, run: run.id), name: WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: language)))
                }.accessibilityIdentifier("attempt-locate-results")
            }
            ForEach(Self.pendingReviews(in: run, attempt: attempt)) { record in
                WorkbenchActionRow(text(Self.reviewActionKey(for: record.step, registry: controller.registry)), icon: "checklist") {
                    inspect(run, record)
                }
            }
            if let intent = controller.containerSubmission(forParent: run.id), intent.choices.first(where: { !$0.selectedIDs.isEmpty })?.call.address.runID == run.id {
                WorkbenchActionRow(workflowText(language, controller.hasPendingSaves ? "metadata.panel.workspace.saveOnly" : "container.continueSaved"),
                                   icon: controller.hasPendingSaves ? "tray.and.arrow.down" : "play", opens: false) {
                    Task {
                        do {
                            if controller.hasPendingSaves { _ = try await controller.retryContainerSaving(intent.scope); return }
                            if let next = try await controller.continueContainerSubmission(intent) { await controller.runBatchStage(next) }
                        } catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                    }
                }.disabled(controller.isRunning || (!controller.hasPendingSaves && WorkflowContainerPresentation.continuationEnded(intent, stages: controller.batchStages)))
                    .help(workflowText(language, controller.hasPendingSaves ? "metadata.panel.workspace.saveOnly.help" : "container.continueSaved.help"))
            }
            if [.failed, .interrupted].contains(attempt.state) {
                WorkbenchActionRow(text("newAttempt"), icon: "arrow.clockwise", opens: false) {
                    Task {
                        do { let id = try await controller.retryBatchAttempt(run.id); await controller.runBatchStage(id) }
                        catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                    }
                }.disabled(controller.isRunning || controller.hasPendingSaves).help(text("newAttempt.help"))
            }
        }.font(.callout).fontWeight(checked ? .semibold : nil)
            .padding(WorkbenchDesign.Space.compactInset)
            .background(checked ? palette.ink(WorkbenchDesign.Ink.listSelected) : Color.clear, in: WorkbenchControlShape.block)
    }
}
