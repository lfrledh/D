import AppKit
import AVKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

@MainActor func baselineText(_ language: UILanguageStore?, _ key: String, fallback: String = "") -> String {
    workflowText(language, "baseline02.ui." + key, fallback: fallback)
}

@MainActor enum QuickExportPresentation {
    // Release modal ownership on every exit, before feedback or a collision retry.
    static func choose<T>(dismiss: () -> Void, present: () async throws -> T?) async rethrows -> T? {
        defer { dismiss() }
        return try await present()
    }

    static func run(_ panel: NSSavePanel, owner: NSWindow?) async -> NSApplication.ModalResponse {
        guard let owner, owner.isVisible, owner.attachedSheet == nil else { return .cancel }
        let response = await choose(dismiss: {
            guard owner.isVisible, NSApp.isActive, owner.attachedSheet == nil,
                  NSApp.keyWindow == nil || NSApp.keyWindow === panel else { return }
            owner.makeKey()
        }, present: { await panel.beginSheetModal(for: owner) })
        return response ?? .cancel
    }
}

enum QuickRunStatus {
    @MainActor private static func otherCategory(_ category: QuickCategory, detail: WorkflowProgressMessage?,
                                                 language: UILanguageStore?) -> String {
        let steps = detail?.steps != nil
        let key = switch category {
        case .video: steps ? "workflow.progress.quick.videoSteps" : "workflow.progress.quick.video"
        case .image: steps ? "workflow.progress.quick.imageSteps" : "workflow.progress.quick.image"
        case .audio: steps ? "workflow.progress.quick.audioSteps" : "workflow.progress.quick.audio"
        case .text: "workflow.progress.quick.text"
        }
        return workflowText(language, key, arguments: detail?.arguments ?? [:])
    }

    @MainActor static func chatText(_ chat: ChatController, language: UILanguageStore?) -> String {
        switch chat.displayPhase {
        case .stopping, .saving, .awaitingLowMemoryDecision, .completed, .length, .stopped, .failed:
            return workflowText(language, "chat.phase." + chat.displayPhase.rawValue)
        default:
            if let activity = chat.executionSnapshot, ["queued", "waitingForRelease", "releasing", "cancelling"].contains(activity.stage) {
                return workspaceText(language, "phase." + activity.stage)
            }
            return otherCategory(.text, detail: nil, language: language)
        }
    }

    @MainActor static func text(_ quick: QuickGenerationController, language: UILanguageStore?) -> String {
        guard quick.activeRunID != nil else { return workflowProgressText(.init("savingResult"), language: language) }
        return text(active: quick.activeCategory, visible: quick.category, activity: quick.executionSnapshot,
                    message: quick.progressPresentation, raw: quick.phase, cancelling: quick.isCancelling, language: language)
    }

    @MainActor static func text(active: QuickCategory?, visible: QuickCategory, activity: WorkflowCallActivity?,
                                message: WorkflowProgressMessage?, raw: String, cancelling: Bool,
                                language: UILanguageStore?) -> String {
        if let message, ["savingResult", "quick.ended", "phase.releasing", "phase.saving"].contains(message.code) {
            return workflowProgressText(message, language: language)
        }
        if activity?.stage == "releasing" { return workspaceText(language, "phase.releasing") }
        if cancelling { return workflowProgressText(.init("quick.cancelling"), language: language) }
        if let message, ["quick.savingInputs", "quick.cancelling", "phase.cancelling"].contains(message.code) {
            return workflowProgressText(message, language: language)
        }
        if let activity, ["queued", "waitingForRelease", "awaitingLowMemoryDecision", "cancelling", "saving"].contains(activity.stage) {
            return workspaceText(language, "phase." + activity.stage)
        }
        // The activity has the outer Quick batch numbering. Only completed/total
        // from a step event may follow the name on a different category's page.
        let detail = activity?.message ?? message
        if let active, active != visible {
            return otherCategory(active, detail: detail, language: language)
        }
        if let detail, detail.steps != nil || detail.isVideoPhase {
            return workflowProgressText(detail, language: language)
        }
        if let status = executionStageText(activity, language: language) { return status }
        if let detail, detail.code == "generatingCandidate" { return workflowProgressText(detail, language: language) }
        if activity?.phase == "lowMemoryExecution" { return workspaceText(language, "phase.lowMemoryExecution") }
        return message.map { workflowProgressText($0, language: language) } ?? raw
    }

    static func lowMemory(_ label: String, progress: String) -> String {
        let parts = progress.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]),
              total > 0, (0...total).contains(done) else { return label }
        return label + " · " + progress
    }
}

/// Conversation mode has a separate composer and owns its own stop button.
struct QuickBackgroundStatus: View {
    let quick: QuickGenerationController
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if quick.isRunning, quick.activeCategory != .text {
            Text(QuickRunStatus.text(quick, language: language))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).monospacedDigit()
        }
    }
}

enum QuickStartPresentation {
    static func hideMissingPrompt(_ code: String?, attempted: Bool) -> Bool {
        code == "workflow.input.promptRequired" && !attempted
    }

    static func numberedCopy(_ first: String, number: Int) -> String {
        ProjectSession.ExportSuggestion.numberedCopy(first, number: number)
    }

    static func filename(prompt: String, fallback: String, suffix: String) -> String {
        let stem = GeneratedAssetName.stem(prompt)
        return (stem.isEmpty ? fallback : stem) + "." + suffix
    }
}

struct QuickCollectionStatus {
    enum Action: Equatable { case view, retry }
    let action: Action
    let message: String
    let issue: WorkflowIssue?

    @MainActor init?(_ receipt: WorkflowController.CollectionReceipt, viewIssue: WorkflowIssue? = nil,
                     language: UILanguageStore?) {
        let key: String
        let cause: WorkflowIssue?
        switch receipt {
        case .saved:
            action = .view
            cause = viewIssue
            key = viewIssue == nil ? "quick.collect.saved" : "quick.collect.viewFailed"
        case .failed(_, let failure, _):
            action = .retry
            cause = failure
            key = "quick.collect.failed"
        case .cancelled: return nil
        }
        var arguments = ["project": receipt.target.name]
        issue = cause
        if let cause { arguments["cause"] = workbenchIssueSummary(cause, language: language) }
        let summary = workflowText(language, key, arguments: arguments)
        if case .failed(_, let original, true) = receipt, original.code != "workflow.issue.collectionCopyRetained" {
            message = summary + " " + workflowText(language, "workflow.issue.collectionCopyRetained")
        } else { message = summary }
    }
}

struct QuickGenerationView: View {
    private struct InputAction {
        let ticket: UUID
        var feedbackValid = true
    }

    @State private var triedEmpty = false
    private struct ExportFeedback {
        let reference: WorkflowAssetReference
        let origin: ResultActionOrigin
        let result: Result<URL, WorkflowIssue>
    }
    @State private var exportFeedback: ExportFeedback?
    @State private var exportTicket: UUID?
    @State private var runningSince = Date()
    @State private var samplingFocus = QwenSamplingFocus()
    @State private var draftArchiveTicket: UUID?
    @Bindable var quick: QuickGenerationController
    let model: WorkbenchModel
    @Binding var selectedResults: [QuickCategory: WorkflowAssetReference]
    let onChooseModel: () -> Void
    let onSettingsToCanvas: (QuickDraft) -> Void
    let onResultToCanvas: (QuickCanvasRequest) async -> Void
    let onValueToCanvas: (WorkflowDatum) -> Void
    var onRecoverModel: (() -> Void)? = nil
    var onOpenLibrary: () -> Void = {}
    var onImportAsset: () -> Void = {}
    var importTargetTitle: String = ""
    var onAssetsChanged: () -> Void = {}
    var showTransferNotice = false
    var canvasIntent: UUID? = nil
    var collectionProject: ProjectSession? = nil
    var independentQuick: Bool = false
    var onViewCollected: ((WorkflowController.CollectionReceipt) throws -> Void)? = nil
    var onResolveSharedAsset: QuickInputImport.SharedAssetResolver? = nil
    var textWorkspaceActions: AnyView = AnyView(EmptyView())
    @Environment(\.workbenchSidebars) private var sharedSidebars
    @State private var localSidebars = WorkbenchSidebarState()
    private var sidebars: WorkbenchSidebarState { sharedSidebars ?? localSidebars }
    private enum RightTab: String, CaseIterable { case results, history }
    @State private var zoom: CGFloat = 1
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }
    private var captionSize: CGFloat { CGFloat(preferences.textPointSize) * WorkbenchDesign.Font.caption / WorkbenchDesign.Font.body }
    @State private var rightTab: RightTab = .results
    @State private var selectedHistoryRunID: QuickRunRecord.ID?
    @State private var detailRun: QuickRunRecord?
    @State private var detailPreview: WorkflowAssetReference?
    @State private var advanced = false
    @State private var audioPlayback = QuickAudioPlayback()
    @State private var savingResult = false
    @State private var collectionContext = UUID()
    @State private var continuationTask: Task<Void, Never>?

    @State private var collectionFeedback: CollectionFeedback?
    @State private var restoredCollections: [WorkflowController.CollectionReceipt] = []
    @State private var history = false
    @State private var commandScope = WorkbenchCommandScope()
    @Environment(\.workbenchContentVisible) private var contentVisible
    @State private var inputIssueRaw: String?
    @State private var inputImportResult: QuickInputImport.Result?
    private var inputIssue: String? {
        get { inputImportResult?.message ?? inputIssueRaw }
        nonmutating set { inputImportResult = nil; inputIssueRaw = newValue; inputIssueCode = nil; inputIssueArguments = [:] }
    }
    @State private var inputIssueCode: String?
    @State private var inputIssueArguments: [String: String] = [:]
    private func isStopped(_ run: QuickRunRecord) -> Bool {
        guard run.status == .cancelled else { return false }
        // A denied memory budget or a pressure failure still needs its own explanation.
        let reason = LowMemoryExecutionPresentation.nonExecutionCode(run.executionRecords)
        return reason == nil || reason == "memory.stopped"
    }

    // Both the menu and the composer stop the same request. Wait for the controller's
    // terminal record, and never substitute a stop for a later error or a pending save.
    private var cancelledAttempt: QuickRunRecord? {
        guard let error = quick.error, let last = quick.state.runs.last,
              isStopped(last), last.issue == error, quick.pendingSaveRunID == nil else { return nil }
        return last
    }

    private func visibleIssue(suppressComplexAudio: Bool = false) -> WorkflowIssue? {
        if let raw = inputIssue { return WorkflowIssue(raw, code: inputIssueCode, arguments: inputIssueArguments) }
        if let raw = quick.inputIssue,
           !QuickStartPresentation.hideMissingPrompt(quick.inputIssueCode, attempted: triedEmpty), !(suppressComplexAudio && quick.category == .audio && quick.inputIssueCode == "quick.audio.complex") {
            var arguments = quick.inputIssueArguments
            if let definition {
                if let id = arguments["field"], let field = definition.fields.first(where: { $0.id == id }) {
                    arguments["field"] = WorkflowCanvasPresentation.fieldTitle(operationID: definition.id, field: field, language: language)
                }
                if let id = arguments["port"], let port = definition.inputs.first(where: { $0.id == id }) {
                    arguments["port"] = WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: port, input: true, language: language)
                }
            }
            return WorkflowIssue(raw, code: quick.inputIssueCode, arguments: arguments)
        }
        if let raw = quick.saveIssue { return WorkflowIssue(raw, code: quick.saveIssueCode, arguments: quick.saveIssueArguments) }
        if cancelledAttempt != nil { return nil }
        return quick.error.map { WorkflowIssue($0, code: quick.errorCode, arguments: quick.errorArguments) }
    }
    @State private var inputNotice: String?
    @State private var inputAction: InputAction?
    @State private var preview: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language
    private func inputLabel(_ key: String, english: String = "", chinese: String = "") -> String {
        workflowText(language, "quick.input." + key,
                     fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private func refinementText(_ key: String, fallback: String = "") -> String {
        workflowText(language, "refinement.quick." + key, fallback: fallback)
    }
    private var definition: WorkflowOperationDefinition? { quick.definition }
    private var title: String {
        let id = quick.draft?.node.parameters["modelID"]?.string ?? ""
        return definition.flatMap { WorkbenchModelCard.selectedName(definition: $0, modelID: id,
            choices: model.projectSession.explicitModelChoices, language: language) }
            ?? (id.isEmpty ? refinementText("chooseModel", fallback: "选择一个模型") : refinementText("modelNotReady", fallback: "指定模型未准备"))
    }
    @Environment(\.workbenchNavigationTop) private var navigationTop
    private var runningStatus: String {
        QuickRunStatus.text(quick, language: language)
    }

    var body: some View {
        GeometryReader { geometry in
            let leftShown = sidebars.leading
            let rightShown = sidebars.trailing
            let shell = WorkbenchShellLayout(viewport: geometry.size, navigationTop: navigationTop,
                requested: sidebars.requestedWidths(at: geometry.size.width), leading: leftShown, trailing: rightShown)
            ZStack(alignment: .topLeading) {
                center
                    .environment(\.quickPromptHeightBudget, shell.center.height / 2)
                    .frame(width: shell.center.width, height: shell.center.height)
                    .workbenchMeasureLayout("quick-center")
                    .position(x: shell.center.midX, y: shell.center.midY)
                    .modifier(WorkbenchSidebarMotion(expanded: leftShown))
                    .modifier(WorkbenchSidebarMotion(expanded: rightShown))
                WorkbenchSidebar(leading: true, expanded: leftShown,
                    title: consistencyText(language, "tabs.settings"),
                    identifier: "quick-settings-toggle", hostIdentifier: "quick-settings-host",
                    toggle: { sidebars.leading.toggle() }) {
                    WorkbenchScrollView {
                        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                            modelHeader
                            if quick.category == .audio, definition != nil { QuickAudioSettings(quick: quick) }
                            else { settings }
                            if let result = inputImportResult, result.display(language) != nil {
                                QuickInputImportIssueText(result: result).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                            }
                        }
                    }
                }.frame(width: shell.widths.leading, height: shell.panelHeight)
                    .position(x: shell.panel(leading: true).midX, y: shell.panel(leading: true).midY)
                WorkbenchSidebar(leading: false, expanded: rightShown,
                    title: consistencyText(language, "tabs." + rightTab.rawValue),
                    identifier: "quick-assets-toggle", hostIdentifier: "quick-assets-host",
                    toggle: { sidebars.trailing.toggle() }, header: { AnyView(WorkbenchSidebarTabs(title: consistencyText(language, "tabs.output"), selection: $rightTab, choices: [
                                (.results, CommonText.results.text(language)), (.history, consistencyText(language, "tabs.history"))], helpPrefix: "TAB-QUICK-RIGHT-", measurementScope: "quick-right")) }) {
                    WorkbenchSidebarPages(selection: rightTab, choices: RightTab.allCases, identifier: "quick-right") { tab in
                        WorkbenchScrollView {
                            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                                if tab == .results { results }
                                else {
                                    collectionHistory
                                    historyRows
                                }
                            }
                        }
                    }
                }.frame(width: shell.widths.trailing, height: shell.panelHeight)
                    .position(x: shell.panel(leading: false).midX, y: shell.panel(leading: false).midY)
            }.frame(width: geometry.size.width, height: geometry.size.height)
                .environment(\.workbenchMaximumSidebarWidth, WorkbenchShellLayout.maximumWidth(at: geometry.size.width))
            .environment(\.workbenchPanelWidths, shell.widths)
        }
        .background(WorkbenchCommandWindow(scope: commandScope))
        .focusedSceneValue(\.workbenchAssetExport, exportMenuCommand)
        .environment(\.workbenchMenuContext, "quick:\(ObjectIdentifier(quick)):\(quick.draft?.id ?? "none")")
        .workbenchSheet(item: $detailRun, title: workflowText(language, "childPanel.name.tasks"), size: .read,
                        onDismiss: { detailPreview = nil }) { run in
            let record = historyRun(run.id) ?? run
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    runCard(record)
                    if WorkflowModelRoutes.isImage(record.draft.node.operationID) {
                        QuickReferenceAdjustmentDetails(store: quick.store, references: references(record))
                    }
                }
            }
            .modifier(QuickPreviewSheet(store: quick.store, reference: $detailPreview))
        }
        .modifier(QuickPreviewSheet(store: quick.store, reference: $preview))
        .onChange(of: quick.isRunning) { _, running in
            if running {
                runningSince = Date()
                exportFeedback = nil
                if let feedback = collectionFeedback, feedback.origin == .toolbar,
                   case .saved = feedback.receipt, feedback.viewIssue == nil { collectionFeedback = nil }
            }
        }
        .onChange(of: quick.inputIssueCode) { _, code in
            if code != "workflow.input.promptRequired" { triedEmpty = false }
        }
        .onChange(of: quick.state.selectedDraftID) { _, _ in
            draftArchiveTicket = nil
            inputAction?.feedbackValid = false
            exportFeedback = nil; triedEmpty = false
            collectionContext = UUID(); collectionFeedback = nil
            inputIssue = nil; inputIssueCode = nil; inputNotice = nil; history = false
        }
        .onChange(of: ObjectIdentifier(quick)) { _, _ in
            draftArchiveTicket = nil
            inputAction?.feedbackValid = false
            exportFeedback = nil; triedEmpty = false
            collectionContext = UUID(); collectionFeedback = nil
            inputIssue = nil; inputIssueCode = nil; inputNotice = nil
        }
        .onChange(of: collectionContext) { _, _ in continuationTask?.cancel() }
        .onChange(of: canvasIntent) { _, _ in continuationTask?.cancel() }
        .onDisappear { continuationTask?.cancel() }
        .task(id: collectionReadKey) { await restoreCollections() }
        .task(id: audioIdentity) {
            audioPlayback.stop()
            guard contentVisible, quick.category == .audio, detailRun == nil, preview == nil, let reference = selectedMedia else { return }
            // Pin before loading so a new batch cannot replace an existing selection.
            selectedResults[.audio] = reference
            await audioPlayback.select(reference, store: quick.store)
        }
        .onChange(of: selectedMedia) { _, _ in
            exportFeedback = nil; exportTicket = nil
            collectionContext = UUID(); collectionFeedback = nil
            if quick.category == .audio {
                inputIssue = nil; inputNotice = nil
            }
        }
        .onChange(of: detailRun?.id) { _, _ in collectionContext = UUID(); collectionFeedback = nil }
        .onChange(of: contentVisible) { _, visible in if !visible { draftArchiveTicket = nil; collectionContext = UUID(); audioPlayback.stop() } }
        .onDisappear { draftArchiveTicket = nil; collectionContext = UUID(); inputAction?.feedbackValid = false; audioPlayback.stop() }
    }
    private var modelHeader: some View {
            VStack(alignment: .leading, spacing: 10) {
                if let definition {
                    WorkbenchModelCard(definition: definition, modelID: quick.draft?.node.parameters["modelID"]?.string,
                        choices: model.projectSession.explicitModelChoices,
                        status: readinessTitle(quick.draft?.node.parameters["modelID"]?.string ?? ""), statusProject: model.projectSession, change: onChooseModel, compact: quick.category == .audio, blockSymbol: modelBlockSymbol, extraRows: modelActions)
                    WorkbenchModelRecoveryView(identity: quick.draft?.node.parameters["modelID"]?.string ?? "",
                        project: model.projectSession, onRecover: onRecoverModel ?? onChooseModel)
                } else {
                    Button(action: onChooseModel) {
                        WorkbenchModelBlockLabel(symbol: modelBlockSymbol, title: title) {
                            Text(workflowText(language, "quick.action.chooseModel"))
                        }
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover)).accessibilityIdentifier("quick-model-block")
                        .workbenchContextMenu(shape: .block) { draftArchiveMenu }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.workbenchMenuContext, "quick-model:\(ObjectIdentifier(quick)):\(ObjectIdentifier(quick.store)):\(quick.draft?.id ?? "")")
            .accessibilityElement(children: .contain).accessibilityIdentifier("quick-first-content")
    }
    @WorkbenchMenuBuilder private var modelActions: WorkbenchMenuRows {
        if let draft = quick.draft {
            WorkbenchMenuAction(CommonText.useSettingsInWorkflow.text(language)) { onSettingsToCanvas(draft) }
            let owner = model.projectSession, generation = quick.modelSelectionGeneration
            let operation = draft.node.operationID
            let identity = draft.node.parameters["modelID"]?.string ?? ""
            workflowModelPreferenceRows(owner: owner, operation: operation, quick: true,
                selection: identity.isEmpty ? nil : owner.workflowSelection(operation: operation, manual: identity),
                language: language, isCurrent: {
                    contentVisible && commandScope.sourceView?.isHiddenOrHasHiddenAncestor == false &&
                        owner.currentStore === quick.store && quick.draft == draft &&
                        quick.modelSelectionGeneration == generation && quick.isLoaded && !quick.isRunning &&
                        !quick.isImporting && quick.pendingSaveRunID == nil && draftArchiveTicket == nil &&
                        (quick.category != .text || quick.textPresentation == .single)
                }, report: { issue in inputIssue = issue.reason; inputIssueCode = issue.code })
            WorkbenchMenuDivider()
            draftArchiveMenu
            let previous = quick.state.drafts.filter { $0.id != draft.id && QuickCategory.category(for: $0.node.operationID) == quick.category }
            if !previous.isEmpty {
                WorkbenchMenuDivider()
                WorkbenchSubmenu(refinementText("pastCreations")) {
                    WorkbenchMenuForEach(previous) { saved in
                        let prompt = saved.node.parameters["promptText"]?.string ?? saved.node.parameters["task"]?.string ?? ""
                        WorkbenchMenuAction(!prompt.isEmpty ? String(prompt.prefix(48)) : saved.node.title) {
                            editInput { try quick.resumeMediaDraft(saved) }
                        }
                    }
                }
            }
        }
    }
    @WorkbenchMenuBuilder private var draftArchiveMenu: WorkbenchMenuRows {
        let drafts = quick.state.drafts
        if !drafts.isEmpty {
            if quick.saveIssueCode == "project.failure.quickRecordSizeLimit" {
                WorkbenchSubmenu(workflowText(language, "quick.draftArchive.edit")) {
                    WorkbenchMenuForEach(drafts.indices, id: \.self) { index in
                        let draft = drafts[index]
                        WorkbenchMenuAction(draftArchiveLabel(draft, number: index + 1),
                                            checked: draft.id == quick.state.selectedDraftID, id: "edit-" + draft.id) {
                            editInput { try quick.editDraftAfterSizeFailure(draft) }
                        }
                    }
                }.disabled(quick.isRunning || quick.isImporting || quick.pendingSaveRunID != nil || draftArchiveTicket != nil)
            }
            WorkbenchSubmenu(workflowText(language, "quick.draftArchive.choose")) {
                WorkbenchMenuForEach(drafts.indices, id: \.self) { index in
                    let draft = drafts[index]
                    let label = draftArchiveLabel(draft, number: index + 1)
                    WorkbenchMenuAction(label, checked: draft.id == quick.state.selectedDraftID, id: draft.id) {
                        Task { await archiveDraft(draft, label: label) }
                    }
                }
            }.disabled(quick.isRunning || quick.isImporting || quick.pendingSaveRunID != nil || draftArchiveTicket != nil)
        }
    }

    private func draftArchiveLabel(_ draft: QuickDraft, number: Int) -> String {
        let prompt = draft.node.parameters["promptText"]?.string ?? draft.node.parameters["task"]?.string ?? ""
        let summary = prompt.isEmpty ? draft.inputs["content"]?.datum?.text ?? "" : prompt
        let preview = String(summary.prefix(48)).replacingOccurrences(of: "\n", with: " ")
        return "\(number) · \(draft.node.title)" + (preview.isEmpty ? "" : " · " + preview)
    }

    private func archiveDraft(_ draft: QuickDraft, label: String) async {
        guard draftArchiveTicket == nil, contentVisible else { return }
        let controller = quick, ticket = UUID()
        let owner = model.projectSession
        draftArchiveTicket = ticket
        defer { if draftArchiveTicket == ticket { draftArchiveTicket = nil } }
        let current: @MainActor () -> Bool = {
            draftArchiveTicket == ticket && controller === quick && contentVisible && owner.currentStore === controller.store
        }
        var scoped = [URL]()
        var selections = [String]()
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
        @MainActor func destination(for title: String) async -> URL? {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = workflowText(language, "files.backup.defaultName") + "-\(UUID().uuidString).dbackup"
            panel.message = title + "\n" + workflowText(language, "quick.draftArchive.scope")
            guard await panel.begin() == .OK, let target = panel.url, current() else { return nil }
            if target.startAccessingSecurityScopedResource() { scoped.append(target) }
            selections.append(title + "\n" + target.lastPathComponent)
            return target
        }
        guard let target = await destination(for: label) else { return }
        do {
            let result = try await controller.archiveDraft(draft, to: target, isCurrent: current, nextDraft: { remaining in
                guard current() else { return nil }
                let alert = NSAlert()
                alert.messageText = workflowText(language, "quick.draftArchive.more")
                alert.informativeText = workflowText(language, "quick.draftArchive.moreDetail")
                let choices = NSPopUpButton(frame: .zero, pullsDown: false)
                choices.focusRingType = .none
                for item in remaining {
                    guard let index = controller.state.drafts.firstIndex(where: { $0.id == item.id }) else { return nil }
                    choices.addItem(withTitle: draftArchiveLabel(item, number: index + 1))
                }
                choices.sizeToFit()
                alert.accessoryView = choices
                alert.addButton(withTitle: workflowText(language, "quick.draftArchive.keep"))
                alert.addButton(withTitle: workflowText(language, "quick.draftArchive.continue"))
                guard alert.runModal() == .alertSecondButtonReturn, current() else { return nil }
                let index = choices.indexOfSelectedItem
                guard remaining.indices.contains(index), let title = choices.titleOfSelectedItem,
                      let url = await destination(for: title) else { return nil }
                return (remaining[index], url)
            }) {
                guard current() else { return false }
                let batch = selections.count > 1
                let alert = NSAlert()
                alert.messageText = workflowText(language, batch ? "quick.draftArchive.confirmBatch" : "quick.draftArchive.confirm")
                alert.informativeText = selections.joined(separator: "\n\n") + "\n\n" +
                    workflowText(language, batch ? "quick.draftArchive.effectBatch" : "quick.draftArchive.effect")
                alert.addButton(withTitle: workflowText(language, "quick.draftArchive.keep"))
                alert.addButton(withTitle: workflowText(language, batch ? "quick.draftArchive.removeBatch" : "quick.draftArchive.remove"))
                return alert.runModal() == .alertSecondButtonReturn && current()
            }
            if current(), case .filesOnly(let url) = result {
                let alert = NSAlert()
                alert.messageText = workflowText(language, "quick.draftArchive.filesOnly")
                alert.informativeText = url.lastPathComponent + "\n" + workflowText(language, "quick.draftArchive.filesDetail")
                alert.runModal()
            }
            if current() { inputIssue = nil }
        } catch {
            guard current() else { return }
            if controller.saveIssue == error.localizedDescription {
                inputIssue = nil
                return
            }
            inputIssue = error.localizedDescription
            inputIssueCode = WorkflowIssue.presentation(for: error)?.code
            inputIssueArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]
        }
    }
    private var modelBlockSymbol: String {
        switch quick.category {
        case .text: "text.alignleft"
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        }
    }
    @ViewBuilder private var settings: some View {
        if let definition, let draft = quick.draft {
            QuickCountRow(title: workflowText(language, "quick.field.count"), count: draft.attempts) {
                quick.setAttempts($0, draftID: draft.id)
            }
            if let field = definition.fields.first(where: { $0.id == "referenceAutoFit" }),
               let input = draft.inputs["ref"], let port = definition.inputs.first(where: { $0.id == "ref" }),
               WorkflowParameterPresentation.isVisible(field, node: draft.node,
                    hasReferenceImages: (try? port.resolveAssets(input).isEmpty) == false) {
                parameterField(field, draft: draft)
            }
            DisclosureGroup(baselineText(language, "label.advancedSettings"), isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
                    Text(baselineText(language, "label.eachAttemptIsQueuedAndSavedSeparatelySupportedSeedsIncrementAttempts"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    ForEach(definition.fields.filter {
                        WorkflowParameterPresentation.isVisible($0, node: draft.node) && !["modelID", "task", "promptText", "count"].contains($0.id)
                    }) { field in
                        parameterField(field, draft: draft)
                    }
                    QwenSamplingControls(node: draft.node, raw: draft.fieldText, owner: draft.id, focus: samplingFocus) { row, undo in
                        applySampling(row, draft: draft, undo: undo)
                    }
                    if WorkflowModelRoutes.isLanguage(draft.node.operationID),
                       definition.fields.contains(where: { $0.id == "outputMode" }), draft.node.parameters["outputMode"]?.string == "json" {
                        WorkflowNodeDataEditor(node: Binding(get: { draft.node }, set: {
                            quick.setDataConfiguration($0.dataConfiguration, draftID: draft.id)
                        }))
                    }
                }
            }
        } else {
            ContentUnavailableView(baselineText(language, "label.startWithAModel"), systemImage: "square.stack.3d.up",
                description: Text(baselineText(language, "label.chooseAModelToSeeItsSupportedInputsAndSettings")))
        }
    }

    private func applySampling(_ row: [String: WorkflowScalar], draft: QuickDraft, undo: UndoManager) {
        let keys = Set(row.keys)
        func current(_ owner: QuickGenerationController) -> QuickDraft? {
            guard let value = owner.draft, value.id == draft.id, value.node.id == draft.node.id,
                  value.node.operationID == draft.node.operationID,
                  value.node.parameters["modelID"] == draft.node.parameters["modelID"] else { return nil }
            return value
        }
        func read(_ owner: QuickGenerationController) -> QwenSamplingEdit.Snapshot? {
            guard let value = current(owner) else { return nil }
            return .init(values: value.node.parameters.filter { keys.contains($0.key) },
                         raw: value.fieldText.filter { keys.contains($0.key) })
        }
        guard current(quick) == draft, let before = read(quick) else { return }
        QwenSamplingEdit.apply(to: quick, undo: undo, name: workflowText(language, "chat.sampling.useRecommended"),
            before: before, after: .init(values: row), read: read,
            write: { owner, snapshot in
                guard current(owner) != nil,
                      owner.replaceSampling(snapshot.values, fieldText: snapshot.raw,
                                            draftID: draft.id, nodeID: draft.node.id) else { return false }
                samplingFocus.replacedSamplingValues()
                return true
            })
    }

    @ViewBuilder private func parameterField(_ field: WorkflowFieldDefinition, draft: QuickDraft) -> some View {
        QuickParameterField(ownerID: draft.id, operationID: draft.node.operationID,
            modelIdentity: draft.node.parameters["modelID"]?.string, field: field,
            value: WorkflowParameterPresentation.value(field, node: draft.node),
            onChange: { quick.setParameter(field.id, value: $0, draftID: draft.id) },
            raw: draft.fieldText[field.id], onRaw: samplingFocus.guardingNumericEdit(field.id) {
                quick.setFieldText(field.id, text: $0, draftID: draft.id)
            },
            samplingFocus: samplingFocus, sidebarField: true)
            .qwenSamplingField(field, operationID: draft.node.operationID, owner: draft.id, focus: samplingFocus)
        QwenBudgetDescription(node: draft.node, field: field, raw: draft.fieldText)
        if field.id == "frameCount" {
            VideoDurationDescription(node: draft.node, raw: draft.fieldText)
                .padding(.leading, WorkbenchDesign.Space.contentInset)
        }
    }

    private var center: some View {
        VStack(spacing: 0) {
            if quick.category == .text {
                ChatTitleCapsule(title: CommonText.singleGeneration.text(language),
                    status: { EmptyView() }, actions: { textWorkspaceActions })
                WorkbenchScrollView {
                    LazyVStack(spacing: WorkbenchDesign.Space.wideLabelInset) {
                        ForEach(currentRuns) { run in runCard(run, single: true) }
                        if !pastRuns.isEmpty {
                            Button { history.toggle() } label: {
                                Label(refinementText("pastCreations"), systemImage: history ? "chevron.up" : "chevron.down")
                                    .padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(minHeight: WorkbenchDesign.Control.rowControl).background(palette.ink(WorkbenchDesign.Ink.track), in: WorkbenchControlShape.capsule)
                            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                            if history { ForEach(pastRuns) { run in runCard(run, single: true) } }
                        }
                        if quick.visibleRuns.isEmpty {
                            ContentUnavailableView(refinementText("startCreation"), systemImage: "sparkles",
                                description: Text(refinementText("startCreationHelp")))
                        }
                    }.frame(maxWidth: WorkbenchDesign.Chat.singleResultWidth).padding(WorkbenchDesign.Space.contentInset).frame(maxWidth: .infinity)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    artwork.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .focusable(quick.category == .image || quick.category == .video)
                        .overlay { if quick.isRunning && selectedMedia != nil { ProgressView(runningStatus) } }
                        .accessibilityElement(children: .contain).accessibilityIdentifier("quick-fixed-preview")
                    if let reference = selectedMedia, let run = run(containing: reference),
                       let index = mediaReferences.firstIndex(of: reference) {
                        QuickResultToolbar(index: index, count: mediaReferences.count, zoom: reference.kind == .image ? $zoom : nil,
                            isAudio: quick.category == .audio, menu: resultMenu(reference, run: run),
                            step: stepCandidate, details: { detailRun = run }, export: { Task { await export(reference, from: .toolbar) } },
                            collected: collectedResult(reference) != nil || collectedHere(reference), saving: savingResult,
                            save: { openOrSave(reference) },
                            continueInWorkflow: { continueResult(reference, from: .toolbar) })
                            .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.contentInset)
                    }
                }
                .onKeyPress(phases: .down, action: handleArtworkKey)
                if quick.category == .audio && quick.audioRequiresWorkflow {
                    QuickAudioWorkflowRecovery(quick: quick, continueInWorkflow: onSettingsToCanvas)
                        .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.bottom, WorkbenchDesign.Space.block)
                }
            }
            composer.padding(.horizontal, WorkbenchDesign.Space.contentInset)
        }
    }

    private func handleArtworkKey(_ press: KeyPress) -> KeyPress.Result {
        guard contentVisible, let selectedMedia, let index = mediaReferences.firstIndex(of: selectedMedia), commandScope.permitsVisibleCommands, NSApp.modalWindow == nil,
              !(commandScope.window?.firstResponder is NSTextView) else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty {
            if press.key == .leftArrow, index > 0 { stepCandidate(-1); return .handled }
            if press.key == .rightArrow, index + 1 < mediaReferences.count { stepCandidate(1); return .handled }
            return .ignored
        }
        guard quick.category == .image, selectedMedia.kind == .image, modifiers.subtracting(.shift) == .command else { return .ignored }
        if press.key == "-", modifiers == .command {
            zoom = QuickMediaZoom.clamped(zoom / QuickMediaZoom.step)
            return .handled
        }
        if press.key == "+" || press.key == "=" {
            zoom = QuickMediaZoom.clamped(zoom * QuickMediaZoom.step)
            return .handled
        }
        return .ignored
    }

    @ViewBuilder private var artwork: some View {
        if quick.isRunning && selectedMedia == nil {
            ProgressView(runningStatus)
        } else if let reference = selectedMedia {
            if quick.category == .audio {
                VStack(spacing: WorkbenchDesign.Space.block) {
                    QuickAudioPlayer(playback: audioPlayback) {
                        model.projectSession.audio?.transport.stopPlayback()
                        model.projectSession.audioCreationTransport.stopPlayback()
                    }.frame(maxWidth: WorkbenchDesign.Audio.playerMaxWidth)
                    audioOutputWarning
                }.padding(.horizontal, WorkbenchDesign.Space.previewInset)
            } else {
                QuickMediaViewport(store: quick.store, reference: reference, zoom: $zoom)
                    .id(reference).padding(WorkbenchDesign.Space.previewInset)
            }
        } else {
            VStack(spacing: WorkbenchDesign.Space.block) {
                Image(systemName: quick.category == .audio ? "waveform" : quick.category == .image ? "photo" : "video").font(.system(size: WorkbenchDesign.Icon.emptyPreview))
                if definition == nil || (quick.draft?.node.parameters["modelID"]?.string ?? "").isEmpty {
                    Button(workflowText(language, "chat.start.choose"), action: onChooseModel)
                        .buttonStyle(WorkbenchPrimaryButtonStyle())
                        .accessibilityIdentifier("quick-empty-choose")
                }
                if quick.category == .audio { Text(audioText("empty")); audioOutputWarning }
                else { Text(refinementText("preview")); Text(refinementText("previewHelp")) }
            }.foregroundStyle(.workbenchDetail)
        }
    }

    @ViewBuilder private var audioOutputWarning: some View {
        if quick.visibleRuns.contains(where: QuickAudioPresentation.hasUnexpectedOutput) {
            Text(audioText("outputMismatch")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
        }
    }

    @State private var promptFocusRequest: UUID?
    private var composer: some View {
        QuickMaterialComposer(quick: quick, busy: inputAction != nil, importFiles: { port, draft in
            _ = startInputAction { await importInput(port: port, draft: draft, ticket: $0) }
        }, pasteFiles: { port, draft in
            _ = startInputAction { await pasteInput(port: port, draft: draft, ticket: $0) }
        }, openLibrary: onOpenLibrary, applyItems: { items, port, draft in
            startInputAction { await applyInput(items, port: port, draft: draft, ticket: $0) }
        }, showPreview: { preview = $0 }, edit: editInput,
           focusPrompt: quick.category == .audio ? nil : { promptFocusRequest = UUID() }) {
            promptFields
        } controls: { add in
            generationBar(add: add)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("glass-quick-composer")
        .workbenchMeasureLayout("quick-input")
    }

    @ViewBuilder private var promptFields: some View {
        if quick.category == .audio {
            QuickAudioPromptFields(quick: quick, onSubmit: submitDraft)
        } else if let draft = quick.draft, let definition {
            let fields = definition.fields.filter { ["task", "promptText"].contains($0.id) }
            let hasReferenceText = definition.inputs.contains { $0.id == "content" && $0.assetListKind == nil && $0.kinds.contains(.text) }
            let editorCount = fields.count + (hasReferenceText ? 1 : 0)
            ForEach(fields) { field in
                QuickPromptEditor(value: WorkflowParameterPresentation.value(field, node: draft.node).string ?? "",
                    id: "quick-field-" + field.id, label: CommonText.prompt.text(language),
                    placeholder: quick.category == .image || quick.category == .video
                        ? workflowText(language, "quick.start." + quick.category.rawValue) : nil, maxLines: WorkbenchDesign.Material.promptMaximumLines, onEdit: { quick.setParameter(field.id, value: .text($0), draftID: draft.id) },
                    onSubmit: submitDraft, focusRequest: promptFocusRequest, editorCount: editorCount).id([draft.id, field.id])
            }
            if hasReferenceText {
                WorkbenchDivider()
                let label = baselineText(language, "label.referenceTextOptional")
                QuickPromptEditor(value: draft.inputs["content"]?.datum?.text ?? "", id: "quick-reference-text",
                    label: label, placeholder: label, maxLines: WorkbenchDesign.Material.promptMaximumLines, onEdit: {
                        quick.setInput("content", value: $0.isEmpty ? nil : .data(.text($0)), draftID: draft.id)
                    }, onSubmit: submitDraft, editorCount: editorCount).id([draft.id, "content"])
            }
        }
    }

    private func submitDraft() {
        guard contentVisible else { return }
        if quick.inputIssueCode == "workflow.input.promptRequired" { triedEmpty = true; return }
        guard quick.canStart, !quick.isRunning, quick.saveIssue == nil, quick.pendingSaveRunID == nil else { return }
        quick.start()
    }

    private func generationBar(add: AnyView) -> some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            add
            if quick.category == .audio { QuickAudioLanguageField(quick: quick) }
            Group {
                if quick.isRunning && quick.saveIssue == nil && (quick.error == nil || cancelledAttempt != nil) {
                    WorkbenchElapsedLabel(start: runningSince) { runningStatus + " · " + $0 }
                        .foregroundStyle(.workbenchDetail)
                        .help(quick.executionPhase == "lowMemoryExecution" ? workflowText(language, "memory.runningHelp") : runningStatus)
                } else if let result = inputImportResult, result.display(language) != nil {
                    Text(result.display(language) ?? "").foregroundStyle(.red).help(result.display(language) ?? "")
                } else if let feedback = exportFeedback, feedback.origin == .toolbar,
                          !quick.isRunning, quick.saveIssue == nil,
                          isShowingResult(feedback.reference, from: .toolbar) {
                    exportStatus(feedback)
                } else if let issue = visibleIssue(suppressComplexAudio: true) {
                    HStack {
                        if quick.saveIssue == issue.reason, let failure = ModelLibraryModel.failure(issue, context: .save) {
                            ModelFailureText(failure: failure).foregroundStyle(.red)
                                .help(workbenchIssueSummary(issue, language: language))
                        } else {
                            WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:])
                                .foregroundStyle(.red).help(workbenchIssueSummary(issue, language: language))
                                .accessibilityElement(children: .contain).accessibilityIdentifier("quick-input-issue")
                        }
                        if !quick.isRunning, let feedback = toolbarCollection,
                           isShowingResult(feedback.reference, from: .toolbar) {
                            collectionStatus(feedback)
                        }
                    }
                } else if !quick.isRunning, let stopped = cancelledAttempt,
                          stopped.draft.id == quick.state.selectedDraftID, toolbarCollection == nil {
                    Text(statusTitle(stopped)).foregroundStyle(palette.foregroundColor).help(statusTitle(stopped))
                } else if !quick.isRunning, let feedback = toolbarCollection,
                          isShowingResult(feedback.reference, from: .toolbar) {
                    collectionStatus(feedback)
                } else if showTransferNotice, inputNotice == nil, quick.category == .image,
                          let receipt = quick.lastImageTransfer, !receipt.savePending,
                          receipt.draftID == quick.draft?.id, !quick.isRunning, quick.saveIssue == nil {
                    let message = workflowText(language, receipt.created ? "chat.transfer.created" : "chat.transfer.filled")
                    Text(message).foregroundStyle(.workbenchDetail).help(message)
                } else if inputNotice == nil, !quick.isRunning, quick.category != .text,
                          let chat = model.projectSession.chat, chat.isRunning, chat.activeAttemptID != nil {
                    let message = QuickRunStatus.chatText(chat, language: language)
                    Text(message).foregroundStyle(.workbenchDetail).help(message)
                } else {
                    if let inputNotice {
                        Text(inputNotice).foregroundStyle(.workbenchDetail).help(inputNotice)
                    } else { Spacer(minLength: 0) }
                }
            }.font(.system(size: captionSize)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            let requestID = quick.activeRunID
            let stopping = requestID != nil
            let retry = !stopping && (quick.pendingSaveRunID != nil || quick.saveIssue != nil)
            let name = stopping ? CommonText.stopGeneration.text(language) : retry ? CommonText.retrySaving.text(language) : workflowText(language, "quick.action.generate")
            let actionName = quick.isCancelling ? workflowText(language, "chat.stopping") : name
            let canPerform = stopping ? !quick.isCancelling : !quick.isRunning && (retry || quick.canStart)
            let symbol = stopping ? "stop.fill" : retry ? "arrow.clockwise" : "sparkles"
            let iconSize = stopping ? WorkbenchDesign.Icon.small : retry ? WorkbenchDesign.Icon.compactAction : WorkbenchDesign.Icon.tool
            let plate =
                ViewThatFits(in: .horizontal) {
                    ZStack {
                        actionLabel(workflowText(language, "quick.action.generate"), symbol: "sparkles", size: WorkbenchDesign.Icon.tool, shortcut: true).hidden()
                        actionLabel(actionName, symbol: symbol, size: iconSize, shortcut: !stopping && !retry)
                    }.fixedSize()
                    Image(systemName: symbol).font(.system(size: iconSize))
                }.padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.wideLabelInset).frame(minHeight: WorkbenchDesign.Control.rowControl)
                    .foregroundStyle(stopping ? palette.foregroundColor : palette.canvasColor)
                    .background(stopping ? palette.ink(WorkbenchDesign.Ink.iconHover) : palette.accentColor, in: WorkbenchControlShape.capsule)
            // Keep the unavailable action out of the retained host's live button tree.
            // The disabled accessibility representation still describes it to VoiceOver.
            Group {
                if canPerform {
                    Button {
                        if let requestID { quick.requestStop(for: requestID) }
                        else if retry { Task { await quick.retrySave() } }
                        else if quick.canStart { submitDraft() }
                    } label: { plate }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                } else {
                    plate.opacity(WorkbenchDesign.Ink.disabled)
                        .contentShape(Rectangle())
                        .onTapGesture { if !quick.isRunning && quick.inputIssueCode == "workflow.input.promptRequired" { triedEmpty = true } }
                        .accessibilityRepresentation { Button(actionName) {}.disabled(true) }
                }
            }
                .accessibilityLabel(actionName).accessibilityIdentifier(stopping ? "quick-stop" : retry ? "quick-retry-save" : "quick-generate")
                .help(stopping ? actionName : QuickStartPresentation.hideMissingPrompt(quick.inputIssueCode, attempted: triedEmpty)
                      ? workflowText(language, "quick.start.first") : visibleIssue().map { workbenchIssueSummary($0, language: language) } ?? (quick.draft == nil ? refinementText("chooseModel") : name))
        }.frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Control.rowControl, alignment: .trailing)
    }

    private func actionLabel(_ text: String, symbol: String, size: CGFloat, shortcut: Bool) -> some View {
        HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Image(systemName: symbol).font(.system(size: size))
            Text(text).fontWeight(.semibold)
            if shortcut { Text(verbatim: preferences.sendShortcut == .return ? "↩" : "⌘↩").fontWeight(.medium).opacity(WorkbenchDesign.Ink.shortcut).accessibilityHidden(true) }
        }.fixedSize()
    }

    @ViewBuilder private var results: some View {
        let refs = mediaReferences
        let selected = selectedMedia(in: refs)
        Text(refinementText("resultsAndCandidates")).font(.system(size: captionSize, weight: .semibold)).foregroundStyle(palette.secondaryColor).padding(.leading, WorkbenchDesign.Space.iconLabelGap)
        if refs.isEmpty {
            ForEach(quick.visibleRuns) { run in runCard(run) }
            if quick.visibleRuns.isEmpty {
                Text(refinementText("noResults")).foregroundStyle(.workbenchDetail)
                    .padding(.leading, WorkbenchDesign.Space.iconLabelGap)
            }
        } else if quick.category == .image || quick.category == .video {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: WorkbenchDesign.Space.block), count: WorkbenchDesign.Quick.resultColumns), spacing: WorkbenchDesign.Space.block) {
                ForEach(refs, id: \.self) { reference in
                    Button { selectedResults[quick.category] = reference } label: {
                        QuickResultThumbnail(store: quick.store, reference: reference, selected: reference == selected)
                            .clipShape(WorkbenchControlShape.block)
                            .overlay { if reference == selected { selectionRing } }
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                        .accessibilityAddTraits(reference == selected ? .isSelected : [])
                        .accessibilityIdentifier("quick-result-\(reference.assetID.uuidString)-\(reference.version.uuidString)")
                        .workbenchContextMenu(shape: .block, beforeOpen: { selectedResults[quick.category] = reference }) {
                            if let run = run(containing: reference) { resultMenu(reference, run: run) }
                        }
                        .environment(\.workbenchMenuContext, "quick-result:\(ObjectIdentifier(quick.store)):\(quick.category):\(reference.assetID):\(reference.version)")
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
                ForEach(Array(refs.enumerated()), id: \.element) { index, reference in
                    Button { selectedResults[quick.category] = reference } label: {
                        if quick.category == .audio {
                            QuickAudioCandidate(store: quick.store, reference: reference, attempt: run(containing: reference)?.attemptIndex,
                                                selected: reference == selected)
                        } else {
                            QuickInputAssetName(store: quick.store, reference: reference)
                                .fontWeight(reference == selected ? .semibold : .regular)
                                .padding(.horizontal, WorkbenchDesign.Space.labelInset)
                                .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.control, alignment: .leading)
                                .background(palette.ink(reference == selected ? WorkbenchDesign.Ink.listSelected : 0), in: Capsule())
                        }
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: quick.category == .audio ? .block : .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                        .accessibilityAddTraits(reference == selected ? .isSelected : [])
                        .accessibilityIdentifier("quick-result-\(reference.assetID.uuidString)-\(reference.version.uuidString)")
                        .workbenchContextMenu(shape: quick.category == .audio ? .block : .capsule,
                                              beforeOpen: { selectedResults[quick.category] = reference }) {
                            if let run = run(containing: reference) { resultMenu(reference, run: run) }
                        }
                        .environment(\.workbenchMenuContext, "quick-result:\(ObjectIdentifier(quick.store)):\(quick.category):\(reference.assetID):\(reference.version)")
                        .modifier(QuickAudioCandidateAccessibility(enabled: quick.category == .audio, index: index,
                            count: refs.count, selected: reference == selected))
                }
            }
        }
    }

    @WorkbenchMenuBuilder private func resultMenu(_ reference: WorkflowAssetReference, run: QuickRunRecord) -> WorkbenchMenuRows {
        let owner = quick.store
        let current = {
            quick.store === owner && isShowingResult(reference, from: .toolbar)
                && self.run(containing: reference)?.id == run.id
        }
        WorkbenchMenuAction(CommonText.generationDetails.text(language) + "…", systemImage: "info.circle") { detailRun = run }
            .validation(current)
        WorkbenchMenuDivider()
        retryMenuAction(run).validation(current)
        WorkbenchMenuDivider()
        WorkbenchMenuAction(workflowText(language, "quick.result.saveProject"), systemImage: "square.and.arrow.down") {
            Task { guard current() else { return }; await saveResult(reference, from: .toolbar) }
        }.disabled(savingResult).validation(current)
        WorkbenchMenuAction(workflowText(language, "quick.result.continueWorkflow"), systemImage: "square.stack.3d.up") { guard current() else { return }; continueResult(reference, from: .toolbar) }
            .validation(current)
        WorkbenchMenuAction(CommonText.export.text(language), systemImage: "square.and.arrow.up") {
            Task { guard current() else { return }; await export(reference, from: .toolbar, selectionIsCurrent: current) }
        }.validation(current)
        reportMenuAction(run).validation(current)
    }

    static func canReport(_ run: QuickRunRecord, contacts: ReleaseContacts = .current) -> Bool {
        guard contacts.email != nil else { return false }
        return run.candidates.contains { $0.asset != nil } || run.outputs.values.contains { value in
            value.datum != nil || value.candidates.contains { $0.asset != nil }
        }
    }

    @WorkbenchMenuBuilder private func reportMenuAction(_ run: QuickRunRecord) -> WorkbenchMenuRows {
        if Self.canReport(run) {
            WorkbenchMenuAction(workflowText(language, "release.report"), systemImage: "flag", id: "report-result") {
                guard let current = historyRun(run.id), current.draft.node == run.draft.node,
                      Self.canReport(current) else { return }
                ReleaseContacts.current.composeReport(for: current.draft.node, language: language)
            }
        }
    }

    private func retryMenuAction(_ run: QuickRunRecord) -> WorkbenchMenuRows {
        let reason = quick.retryUnavailableReason(run)
        guard reason != .completed else { return .init(items: []) }
        let command = WorkbenchMenuAction(CommonText.regenerateWithOriginalSettings.text(language), systemImage: "arrow.clockwise") {
            guard let actual = historyRun(run.id), quick.canRetry(actual) else { return }
            quick.retryAttempt(actual.id)
        }.disabled(reason != nil)
        guard let reason else { return command }
        return command.help(workflowText(language, "quick.retry." + String(describing: reason)))
    }

    private var selectionRing: some View {
        RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.media)
            .strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.selection)
            .padding(-WorkbenchDesign.Space.segmentGap).allowsHitTesting(false)
    }

    @ViewBuilder private var historyRows: some View {
        ForEach(quick.visibleRuns) { run in historyRow(run) }
        let removed = quick.removedDraftRuns
        if !removed.isEmpty {
            Text(workflowText(language, "quick.draftArchive.history"))
            ForEach(removed) { run in historyRow(run) }
        }
    }

    private func historyRun(_ id: QuickRunRecord.ID) -> QuickRunRecord? {
        quick.visibleRuns.first { $0.id == id } ?? quick.removedDraftRuns.first { $0.id == id }
    }

    private func historyRow(_ run: QuickRunRecord) -> some View {
        let owner = quick.store
        let current = { contentVisible && quick.store === owner && historyRun(run.id) != nil }
        let selected = selectedHistoryRunID == run.id
        let more = consistencyText(language, "copy.more")
        let actions = historyActions(run).validation(current)
        return HStack(spacing: WorkbenchDesign.Space.compactInset) {
            Button { selectedHistoryRunID = run.id; detailRun = run } label: {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    Text(run.createdAt, style: .time)
                    Text(statusTitle(run)).font(.system(size: captionSize)).foregroundStyle(palette.secondaryColor)
                }
                .fontWeight(selected ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block))
            .accessibilityIdentifier("quick-history-row-\(run.id.uuidString)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            WorkbenchMenu(more, keyboardFocusable: true, onPresentationChange: { open in
                if open && current() { selectedHistoryRunID = run.id }
            }) { actions } label: { Image(systemName: "ellipsis") }
                .buttonStyle(WorkbenchIconButtonStyle())
                .accessibilityLabel(more).help(more)
        }
        .padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
        .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block), in: WorkbenchControlShape.block)
        .workbenchContextMenu(shape: .block, beforeOpen: { if current() { selectedHistoryRunID = run.id } }) { actions }
        .environment(\.workbenchMenuContext, "quick-history:\(ObjectIdentifier(owner)):\(run.id)")
    }

    @WorkbenchMenuBuilder private func historyActions(_ run: QuickRunRecord) -> WorkbenchMenuRows {
        WorkbenchMenuAction(CommonText.details.text(language) + "…") { detailRun = run }
        WorkbenchMenuDivider()
        retryMenuAction(run)
        WorkbenchMenuAction(workflowText(language, "quick.archive.selected"), systemImage: "archivebox") {
            Task { await archive(run) }
        }
        reportMenuAction(run)
    }

    private func archive(_ run: QuickRunRecord) async {
        let controller = quick
        let panel = NSSavePanel()
        panel.nameFieldStringValue = workflowText(language, "files.backup.defaultName") + "-\(run.id).dbackup"
        panel.message = workflowText(language, "quick.archive.scope")
        guard await panel.begin() == .OK, let target = panel.url, controller === quick else { return }
        let access = target.startAccessingSecurityScopedResource()
        defer { if access { target.stopAccessingSecurityScopedResource() } }
        do {
            try await controller.archiveRun(run.id, to: target) {
                guard controller === quick, contentVisible else { return false }
                let alert = NSAlert()
                alert.messageText = workflowText(language, "quick.archive.confirm")
                alert.addButton(withTitle: workflowText(language, "quick.archive.keep"))
                alert.addButton(withTitle: workflowText(language, "quick.archive.remove"))
                return alert.runModal() == .alertSecondButtonReturn
            }
        } catch {
            guard controller === quick else { return }
            inputIssue = error.localizedDescription
            inputIssueCode = WorkflowIssue.presentation(for: error)?.code
            inputIssueArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]
        }
    }

    private var mediaReferences: [WorkflowAssetReference] {
        var result: [WorkflowAssetReference] = []
        for run in quick.visibleRuns {
            for reference in references(run) where !result.contains(reference) { result.append(reference) }
        }
        return quick.category == .audio ? result.filter { $0.kind == .audio } : result
    }
    private var selectedMedia: WorkflowAssetReference? { selectedMedia(in: mediaReferences) }
    private func selectedMedia(in references: [WorkflowAssetReference]) -> WorkflowAssetReference? {
        if let selected = selectedResults[quick.category], references.contains(selected) { return selected }
        return references.first
    }
    private func run(containing reference: WorkflowAssetReference) -> QuickRunRecord? {
        quick.visibleRuns.first { references($0).contains(reference) }
    }
    private func stepCandidate(_ delta: Int) {
        guard let selectedMedia, let index = mediaReferences.firstIndex(of: selectedMedia) else { return }
        let next = index + delta
        if mediaReferences.indices.contains(next) { selectedResults[quick.category] = mediaReferences[next] }
    }
    private func audioText(_ key: String) -> String { workflowText(language, "quick.audio." + key) }
    private var audioIdentity: String {
        guard quick.category == .audio, contentVisible else { return "inactive" }
        return "\(ObjectIdentifier(quick.store)):\(quick.category.rawValue):\(selectedMedia?.assetID.uuidString ?? "none"):\(selectedMedia?.version.uuidString ?? "none"):\(contentVisible):\(detailRun?.id.uuidString ?? "none"):\(preview?.assetID.uuidString ?? "none")"
    }
    private enum ResultActionOrigin: Equatable {
        case toolbar
        case card(QuickRunRecord.ID, detail: Bool)
        case collectionHistory(UUID)
    }

    private struct CollectionFeedback {
        let receipt: WorkflowController.CollectionReceipt
        let origin: ResultActionOrigin
        var viewIssue: WorkflowIssue? = nil
        var reference: WorkflowAssetReference { receipt.target.source }
    }

    private func isShowingResult(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin) -> Bool {
        guard contentVisible, preview == nil, detailPreview == nil else { return false }
        switch origin {
        case .collectionHistory(let id):
            return detailRun == nil && rightTab == .history &&
                restoredCollections.contains { $0.target.operationID == id && $0.target.source == reference }
        case .toolbar: return detailRun == nil && selectedMedia == reference
        case .card(let id, let detail):
            if detail { return detailRun?.id == id && historyRun(id).map { references($0).contains(reference) } == true }
            return detailRun == nil && (currentRuns.contains { $0.id == id && references($0).contains(reference) } ||
                (history && pastRuns.contains { $0.id == id && references($0).contains(reference) }))
        }
    }

    private struct CollectionReadKey: Equatable {
        let store: ObjectIdentifier
        let instance: UUID
        let name: String
        let collection: WorkflowAssetCollection?
        let context: UUID
    }

    private var collectionOwners: [ProjectSession] {
        let owner = model.projectSession
        if let other = collectionProject, other !== owner,
           other.manifest?.effectiveInstanceID != owner.manifest?.effectiveInstanceID { return [other, owner] }
        return [owner]
    }

    private var collectionReadKey: [CollectionReadKey] {
        guard contentVisible, !savingResult else { return [] }
        return collectionOwners.compactMap { owner in
            guard let store = owner.currentStore, let manifest = owner.manifest else { return nil }
            return CollectionReadKey(store: ObjectIdentifier(store), instance: manifest.effectiveInstanceID,
                                     name: manifest.name, collection: owner.workflow?.assetCollection, context: collectionContext)
        }
    }

    private func restoreCollections() async {
        let key = collectionReadKey
        guard !key.isEmpty else { return }
        var receipts: [WorkflowController.CollectionReceipt] = []
        for owner in collectionOwners {
            guard let store = owner.currentStore else { continue }
            if let items = try? await store.quickCollectionReceipts() { receipts += items }
        }
        guard !Task.isCancelled, key == collectionReadKey else { return }
        restoredCollections = receipts
        // A retry or manual registration from the library may have superseded
        // the failed card. Only reconcile this precise source and operation.
        if let previous = collectionFeedback,
           case .failed(let target, _, true) = previous.receipt,
           let latest = receipts.first(where: { $0.target == target }),
           case .saved = latest {
            collectionFeedback = .init(receipt: latest, origin: previous.origin)
        }
    }

    private func destinationOwner(_ target: WorkflowController.CollectionTarget) -> ProjectSession? {
        collectionOwners.first { $0.currentStore != nil && $0.manifest?.effectiveInstanceID == target.instanceID &&
            $0.manifest?.name == target.name }
    }

    private func feedbackFor(_ reference: WorkflowAssetReference, _ origin: ResultActionOrigin) -> CollectionFeedback? {
        let runID: UUID?
        switch origin {
        case .card(let id, _): runID = id
        case .toolbar: runID = run(containing: reference)?.id
        case .collectionHistory: return nil
        }
        guard let instance = model.projectSession.manifest?.effectiveInstanceID else { return nil }
        func matches(_ receipt: WorkflowController.CollectionReceipt) -> Bool {
            let target = receipt.target
            guard target.source == reference, target.sourceInstanceID == instance, target.sourceRunID == runID,
                  let owner = destinationOwner(target) else { return false }
            if case .saved(_, let copy, _) = receipt, let controller = owner.workflow, controller.assetCollection != nil {
                return controller.isCollected(.asset(copy))
            }
            return true
        }
        if let feedback = collectionFeedback, feedback.origin == origin, matches(feedback.receipt) { return feedback }
        guard let receipt = restoredCollections.first(where: matches) else { return nil }
        return .init(receipt: receipt, origin: origin)
    }

    private func collectedResult(_ reference: WorkflowAssetReference) -> CollectionFeedback? {
        guard let feedback = feedbackFor(reference, .toolbar), case .saved = feedback.receipt else { return nil }
        let target = independentQuick ? collectionProject?.manifest ?? model.manifest : model.manifest
        return feedback.receipt.target.instanceID == target?.effectiveInstanceID ? feedback : nil
    }

    private func collectedHere(_ reference: WorkflowAssetReference) -> Bool {
        guard !independentQuick || collectionProject?.manifest == nil,
              model.projectSession.currentStore === quick.store else { return false }
        return model.projectSession.workflow?.isCollected(.asset(reference)) == true
    }

    private func openOrSave(_ reference: WorkflowAssetReference) {
        guard !savingResult, isShowingResult(reference, from: .toolbar) else { return }
        if let saved = collectedResult(reference), let onViewCollected {
            collectionFeedback = saved
            do { try onViewCollected(saved.receipt); collectionFeedback?.viewIssue = nil }
            catch { collectionFeedback?.viewIssue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        } else if collectedHere(reference) {
            guard let manifest = model.manifest, let asset = manifest.assets.first(where: { $0.id == reference.assetID }),
                  model.projectSession.canEditLibraryMetadata, let window = commandScope.window, window.isVisible else {
                inputIssue = workflowText(language, "quick.collect.reopen")
                inputIssueCode = "quick.collect.reopen"
                return
            }
            do {
                try model.viewers.open(.init(title: asset.name, subtitle: manifest.name, value: .asset(reference)),
                    model: model, language: language, ownerWindow: window)
            } catch {
                let issue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
                inputIssue = issue.reason; inputIssueCode = issue.code; inputIssueArguments = issue.arguments ?? [:]
            }
        } else if let feedback = toolbarCollection, case .failed = feedback.receipt {
            Task { await saveResult(reference, from: .toolbar, retry: feedback.receipt) }
        } else {
            Task { await saveResult(reference, from: .toolbar) }
        }
    }

    private var toolbarCollection: CollectionFeedback? {
        guard let reference = selectedMedia, let feedback = feedbackFor(reference, .toolbar) else { return nil }
        // Restored receipts still drive history and "In Project", not a new attempt's notice.
        if case .saved = feedback.receipt, feedback.viewIssue == nil {
            let source = feedback.receipt.target.sourceRunID
            if let stopped = cancelledAttempt, stopped.draft.id == quick.state.selectedDraftID,
               source != stopped.id { return nil }
            if collectionFeedback?.origin != .toolbar, source != quick.visibleRuns.first?.id { return nil }
        }
        return feedback
    }

    // A destination may have no Quick runs of its own. Keep its receipts separate
    // from result cards so an offline source is never needed to view or retry.
    @ViewBuilder private var collectionHistory: some View {
        ForEach(restoredCollections, id: \.target.operationID) { receipt in
            let target = receipt.target
            if let owner = destinationOwner(target) {
                let asset = owner.manifest?.assets.first(where: { $0.id == target.source.assetID })
                let origin = ResultActionOrigin.collectionHistory(target.operationID)
                let feedback = collectionFeedback?.origin == origin ? collectionFeedback : nil
                Text(workflowText(language, "quick.collect.history", arguments: [
                    "name": asset?.name ?? target.name
                ])).workbenchSheetFont(WorkbenchDesign.Font.caption)
                collectionStatus(feedback ?? .init(receipt: receipt, origin: origin)).workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
        }
    }

    private func viewCollected(_ feedback: CollectionFeedback) {
        let target = feedback.receipt.target
        guard let onViewCollected, let owner = destinationOwner(target),
              isShowingResult(target.source, from: feedback.origin),
              case .saved(_, let copy, _) = feedback.receipt,
              owner.workflow?.assetCollection == nil || owner.workflow?.isCollected(.asset(copy)) == true else { return }
        collectionFeedback = feedback
        do {
            try onViewCollected(feedback.receipt)
            collectionFeedback?.viewIssue = nil
        } catch {
            collectionFeedback?.viewIssue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }

    @ViewBuilder private func collectionStatus(_ feedback: CollectionFeedback, inlineActions: Bool = true) -> some View {
        let receipt = feedback.receipt
        let target = receipt.target
        if let status = QuickCollectionStatus(receipt, viewIssue: feedback.viewIssue, language: language) {
            HStack {
                if let issue = status.issue, let failure = ModelLibraryModel.failure(issue, context: .collection) {
                    Text(verbatim: target.name)
                    ModelFailureText(failure: failure).foregroundStyle(.red)
                    if case .failed(_, let cause, true) = receipt, cause.code != "workflow.issue.collectionCopyRetained" {
                        Text(workflowText(language, "workflow.issue.collectionCopyRetained")).foregroundStyle(.workbenchDetail)
                    }
                } else {
                    Text(status.message).foregroundStyle(.workbenchDetail).help(status.message)
                }
                if inlineActions {
                    switch status.action {
                    case .view:
                        if onViewCollected != nil {
                            Button(workflowText(language, "canvas.assets.preview") + "…") { viewCollected(feedback) }
                                .fixedSize().accessibilityIdentifier("quick-collection-view")
                        }
                    case .retry:
                        Button(workflowText(language, "workflow.host.retry")) {
                            Task { await saveResult(target.source, from: feedback.origin, retry: receipt) }
                        }.fixedSize().accessibilityIdentifier("quick-collection-retry")
                    }
                }
            }.buttonStyle(.link).disabled(savingResult)
        }
    }

    private func continueResult(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin) {
        guard continuationTask == nil, !savingResult else { return }
        let context = collectionContext
        continuationTask = Task {
            defer { continuationTask = nil }
            guard !Task.isCancelled, context == collectionContext else { return }
            let previous = feedbackFor(reference, origin)?.receipt
            let destination = independentQuick ? collectionProject?.manifest ?? model.manifest : model.manifest
            if case .failed(let target, _, true)? = previous, target.instanceID == destination?.effectiveInstanceID {
                await saveResult(reference, from: origin, retry: previous, continuing: true)
            } else {
                await saveResult(reference, from: origin, continuing: true)
            }
        }
    }

    private func saveResult(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin,
                            retry: WorkflowController.CollectionReceipt? = nil, continuing: Bool = false) async {
        let retained: Bool
        if let retry {
            guard case .failed(let pending, _, let kept) = retry, pending.source == reference,
                  destinationOwner(pending) != nil else { return }
            if case .collectionHistory(let id) = origin {
                guard kept, pending.operationID == id else { return }
            } else {
                guard feedbackFor(reference, origin)?.receipt.target == pending else { return }
            }
            retained = kept
        } else { retained = false }
        let source = quick.store
        let owner = model.projectSession
        let runID: UUID?
        if case .card(let id, _) = origin { runID = id } else { runID = run(containing: reference)?.id }
        let category = quick.category
        let draftID = quick.draft?.id
        let context = collectionContext
        func stillVisible() -> Bool {
            collectionContext == context && quick.store === source && quick.category == category &&
                quick.draft?.id == draftID && owner.currentStore === source && isShowingResult(reference, from: origin)
        }
        guard !savingResult, stillVisible(), let original = owner.manifest else { return }
        let existing = continuing ? feedbackFor(reference, origin)?.receipt : nil
        savingResult = true
        exportFeedback = nil
        if retry == nil { collectionFeedback = nil }
        inputIssue = nil
        inputNotice = nil
        defer { savingResult = false }
        let other = collectionProject, otherStore = other?.currentStore, otherManifest = other?.manifest
        let sourceOpening = owner.workflowOpeningID, otherOpening = other?.workflowOpeningID
        let hasOther = other !== owner && otherStore != nil && otherManifest != nil &&
            otherManifest?.effectiveInstanceID != original.effectiveInstanceID
        var chosen = owner
        if let retry {
            if retry.target.instanceID != original.effectiveInstanceID, hasOther, let other { chosen = other }
        } else if continuing, case .saved(let target, _, _)? = existing,
                  target.instanceID == (otherManifest?.effectiveInstanceID ?? original.effectiveInstanceID),
                  let destination = destinationOwner(target) {
            chosen = destination
        } else if independentQuick, hasOther, let other, continuing || origin == .toolbar || [.image, .video, .audio].contains(reference.kind) {
            chosen = other
        } else if independentQuick {
            guard let window = commandScope.window else { return }
            let panel = NSAlert()
            panel.messageText = workflowText(language, "quick.collect.title")
            let media = [.image, .video, .audio].contains(reference.kind)
            let scope = media ? workflowText(language, "quick.collect.mediaScope",
                arguments: ["project": hasOther ? otherManifest?.name ?? original.name : original.name])
                : workflowText(language, "quick.collect.scope")
            let quickName = workflowText(language, "common.term.quickGeneration")
            let sourceName = original.name == quickName ? quickName :
                workflowText(language, "quick.collect.quick", arguments: ["project": original.name])
            if hasOther, let otherManifest {
                panel.informativeText = workflowText(language, "quick.collect.choose") + "\n\n" + scope
                panel.addButton(withTitle: workflowText(language, "quick.collect.project", arguments: ["project": otherManifest.name]))
                panel.addButton(withTitle: sourceName)
            } else {
                panel.informativeText = media ? scope : sourceName
                panel.addButton(withTitle: workflowText(language, "quick.collect.add"))
            }
            panel.addButton(withTitle: workflowText(language, "common.action.cancelPanel"))
            let response = await WorkbenchConfirmation.present(panel, owner: window,
                cancelResponse: hasOther ? .alertThirdButtonReturn : .alertSecondButtonReturn)
            if hasOther, response == .alertFirstButtonReturn, let other { chosen = other }
            else if response != (hasOther ? .alertSecondButtonReturn : .alertFirstButtonReturn) { return }
        }
        guard let destination = chosen === owner ? source : otherStore,
              let manifest = chosen === owner ? original : otherManifest else { return }
        let target = retry?.target ?? WorkflowController.CollectionTarget(instanceID: manifest.effectiveInstanceID,
            name: manifest.name, sourceInstanceID: original.effectiveInstanceID, source: reference, sourceRunID: runID)
        let changed = WorkflowIssue(workflowText(language, "quick.collect.reopen"), code: "quick.collect.reopen")
        func fail(_ issue: WorkflowIssue) {
            guard stillVisible() else { return }
            collectionFeedback = .init(receipt: .failed(target, issue, copyRetained: retained), origin: origin)
        }
        if let retry, !retained, retry.retryTarget(source: original, reference: reference, destination: manifest) == nil {
            fail(changed); return
        }
        func current() -> Bool {
            stillVisible() && (retained || (owner.canEditLibraryMetadata && owner.workflowOpeningID == sourceOpening &&
                owner.manifest?.effectiveInstanceID == target.sourceInstanceID && original.id == reference.projectID)) &&
                chosen.canEditLibraryMetadata && chosen.currentStore === destination &&
                chosen.workflowOpeningID == (chosen === owner ? sourceOpening : otherOpening) &&
                chosen.manifest?.effectiveInstanceID == target.instanceID && chosen.manifest?.name == target.name
        }
        guard current() else { fail(changed); return }
        if chosen.workflow == nil {
            if retry != nil, chosen.workflowOpenIssue != nil { await chosen.retryWorkflowOpen(for: chosen.workflowOpeningID) }
            else { await chosen.openWorkflow() }
        }
        guard current() else { fail(changed); return }
        guard let controller = chosen.workflow, controller.services.store === destination else {
            fail(chosen.workflowOpenIssue ?? changed); return
        }
        func ready() -> Bool {
            current() && chosen.workflow === controller && (!continuing || (!Task.isCancelled && !controller.isRunning))
        }
        if controller.assetCollection == nil, !retained, ready() { await controller.initializeAssetCollection() }
        guard ready() else { return }
        if case .saved(let target, let saved, _)? = existing,
           target.instanceID == manifest.effectiveInstanceID, controller.isCollected(.asset(saved)) {
            await onResultToCanvas(.init(reference: saved, source: source, controller: controller,
                                         current: ready, dismiss: { detailRun = nil }))
            return
        }
        let result: WorkflowController.CollectionReceipt
        if let retry {
            result = await retry.retryCollection(in: controller, from: source, isCurrent: ready)
        } else {
            result = await controller.collectResult(target, from: source, isCurrent: ready)
        }
        guard result.target == target, chosen.currentStore === destination,
              chosen.manifest?.effectiveInstanceID == target.instanceID else { return }
        switch result {
        case .saved(_, let saved, _):
            onAssetsChanged()
            if continuing, ready() {
                collectionFeedback = .init(receipt: result, origin: origin)
                await onResultToCanvas(.init(reference: saved, source: source, controller: controller,
                                             current: ready, dismiss: { detailRun = nil }))
                return
            }
        case .failed(_, _, let retained):
            if retained { onAssetsChanged() }
        case .cancelled:
            if !ready() { fail(changed) }
            return
        }
        guard stillVisible() else { return }
        collectionFeedback = .init(receipt: result, origin: origin)
    }
    private var currentRuns: [QuickRunRecord] {
        guard let latest = quick.visibleRuns.first else { return [] }
        return quick.visibleRuns.filter { ($0.batchID ?? $0.id) == (latest.batchID ?? latest.id) }
    }
    private var pastRuns: [QuickRunRecord] {
        let current = Set(currentRuns.map(\.id)); return quick.visibleRuns.filter { !current.contains($0.id) }
    }
    private func runCard(_ run: QuickRunRecord, single: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
            resultBody(run, single: single)
            if single {
                ForEach(references(run), id: \.self) { reference in
                    actionCapsule { referenceButtons(reference, from: .card(run.id, detail: false)) }
                    cardCollectionStatus(reference, runID: run.id, detail: false)
                }
                ForEach(run.outputs.keys.sorted(), id: \.self) { key in
                    if let value = run.outputs[key]?.datum, run.outputs[key]?.asset == nil, value.text == nil {
                        actionCapsule {
                            resultButton(workflowText(language, "quick.result.continueWorkflow"), symbol: "square.stack.3d.up") { onValueToCanvas(value) }
                        }
                    }
                }
                if [.failed, .cancelled, .interrupted, .partial].contains(run.status) {
                    actionCapsule {
                        resultButton(CommonText.regenerateWithOriginalSettings.text(language), symbol: "arrow.clockwise") { quick.retryAttempt(run.id) }
                            .disabled(!quick.canRetry(run))
                    }
                }
            }
        }
    }

    private func actionCapsule<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: WorkbenchDesign.Space.segmentGap, content: content).padding(WorkbenchDesign.Space.messageActionsInset).frame(height: WorkbenchDesign.Height.messageActions).workbenchPanel(in: Capsule())
    }

    private func resultButton(_ name: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: WorkbenchDesign.Icon.compactAction)) }
            .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Control.compactSide)).accessibilityLabel(name).help(name)
    }

    @ViewBuilder private func exportStatus(_ feedback: ExportFeedback) -> some View {
        switch feedback.result {
        case .success(let url):
            Button(workflowText(language, "quick.export.success")) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }.buttonStyle(.link).help(workflowText(language, "quick.export.success"))
                .accessibilityIdentifier("quick-export-reveal")
        case .failure(let issue):
            WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:])
                .foregroundStyle(.red).textSelection(.enabled).help(workbenchIssueSummary(issue, language: language))
        }
    }

    @ViewBuilder private func cardCollectionStatus(_ reference: WorkflowAssetReference, runID: QuickRunRecord.ID, detail: Bool) -> some View {
        if let feedback = exportFeedback, feedback.reference == reference, feedback.origin == .card(runID, detail: detail) {
            if detail, case .success(let url) = feedback.result {
                Label(url.lastPathComponent, systemImage: "checkmark.circle")
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).help(url.lastPathComponent)
                    .accessibilityLabel(workflowText(language, "quick.export.success"))
            } else {
                exportStatus(feedback).workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
        }
        if let feedback = feedbackFor(reference, .card(runID, detail: detail)) {
            collectionStatus(feedback, inlineActions: !detail).workbenchSheetFont(WorkbenchDesign.Font.caption)
        }
    }

    @ViewBuilder private func referenceButtons(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin) -> some View {
        resultButton(baselineText(language, "label.view") + "…", symbol: "eye") { preview = reference }
        resultButton(workflowText(language, "quick.result.saveProject"), symbol: "square.and.arrow.down") {
            Task { await saveResult(reference, from: origin) }
        }
        .disabled(savingResult)
        .accessibilityIdentifier("quick-save-result-" + reference.assetID.uuidString)
        resultButton(workflowText(language, "quick.result.continueWorkflow"), symbol: "square.stack.3d.up") {
            continueResult(reference, from: origin)
        }
        resultButton(CommonText.export.text(language), symbol: "square.and.arrow.up") {
            Task { await export(reference, from: origin) }
        }
    }

    private func recordMenu(_ run: QuickRunRecord, @WorkbenchMenuBuilder rows: () -> WorkbenchMenuRows) -> some View {
        let title = consistencyText(language, "copy.more")
        let store = quick.store
        let detail = detailRun?.id
        let actions = rows().validation {
            contentVisible && quick.store === store && detailRun?.id == detail && detailPreview == nil &&
                preview == nil && historyRun(run.id) != nil
        }
        return WorkbenchMenu(title, keyboardFocusable: true) { actions } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Height.composerControl))
        .accessibilityLabel(title).help(title)
        .environment(\.workbenchMenuContext, "quick-record:\(ObjectIdentifier(store)):\(run.id)")
    }

    @WorkbenchMenuBuilder private func runActions(_ run: QuickRunRecord) -> WorkbenchMenuRows {
        if [.failed, .cancelled, .interrupted, .partial].contains(run.status) {
            retryMenuAction(run)
        }
        if QuickAudioPresentation.requiresWorkflow(run.draft) {
            WorkbenchMenuAction(CommonText.useSettingsInWorkflow.text(language), systemImage: "slider.horizontal.3") {
                onSettingsToCanvas(run.draft)
            }
        }
    }

    private func recordActions(_ run: QuickRunRecord, reference: WorkflowAssetReference, primary: Bool) -> some View {
        let origin = ResultActionOrigin.card(run.id, detail: true)
        let save = workflowText(language, "quick.result.saveProject")
        let identifier = "quick-save-result-" + reference.assetID.uuidString
        let feedback = feedbackFor(reference, origin)
        return HStack(spacing: WorkbenchDesign.Space.block) {
            if primary {
                Button(save) { Task { await saveResult(reference, from: origin) } }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(savingResult).accessibilityIdentifier(identifier)
            }
            recordMenu(run) {
                WorkbenchMenuAction(workflowText(language, "chat.preview") + "…", systemImage: "eye") {
                    guard isShowingResult(reference, from: origin) else { return }
                    detailPreview = reference
                }
                if !primary {
                    WorkbenchMenuAction(save, systemImage: "square.and.arrow.down") {
                        Task { await saveResult(reference, from: origin) }
                    }.disabled(savingResult).accessibilityIdentifier(identifier)
                }
                WorkbenchMenuAction(workflowText(language, "quick.result.continueWorkflow"), systemImage: "square.stack.3d.up") {
                    continueResult(reference, from: origin)
                }.disabled(savingResult)
                WorkbenchMenuAction(CommonText.export.text(language), systemImage: "square.and.arrow.up") {
                    Task { await export(reference, from: origin) }
                }
                if let exported = exportFeedback, exported.origin == origin, exported.reference == reference,
                   case .success(let url) = exported.result {
                    WorkbenchMenuAction(workflowText(language, "quick.export.success"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }.accessibilityIdentifier("quick-export-reveal")
                }
                if let feedback, let status = QuickCollectionStatus(feedback.receipt, viewIssue: feedback.viewIssue, language: language) {
                    if status.action == .view, onViewCollected != nil {
                        WorkbenchMenuAction(workflowText(language, "canvas.assets.preview") + "…", systemImage: "folder") {
                            viewCollected(feedback)
                        }.disabled(savingResult).accessibilityIdentifier("quick-collection-view")
                    } else if status.action == .retry {
                        WorkbenchMenuAction(workflowText(language, "workflow.host.retry"), systemImage: "arrow.clockwise") {
                            Task { await saveResult(reference, from: origin, retry: feedback.receipt) }
                        }.disabled(savingResult).accessibilityIdentifier("quick-collection-retry")
                    }
                }
                if primary { runActions(run) }
                reportMenuAction(run)
            }
        }
    }

    private func resultBody(_ run: QuickRunRecord, single: Bool) -> some View {
        let assets = references(run)
        let primary = selectedResults[quick.category].flatMap { assets.contains($0) ? $0 : nil } ?? assets.first
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.labelInset) {
            HStack {
                Text(run.createdAt, style: .time)
                Spacer()
                Text(statusTitle(run)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                if single && Self.canReport(run) { recordMenu(run) { reportMenuAction(run) } }
            }
            if let index = run.attemptIndex { Text(workflowText(language, "refinement.quick.attempt", arguments: ["index": String(index)])).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            if WorkflowModelRoutes.isLanguage(run.draft.node.operationID) {
                WorkflowLanguageResultView(store: quick.store, reference: assets.first { $0.kind == .text },
                    transient: quick.presentedLanguageRunID == run.id ? quick.presentedLanguageResult : nil,
                    streaming: quick.activeRunID == run.id ? quick.visibleStreamingText : "",
                    end: run.languageEnd, outputLimit: run.draft.node.parameters["maximumOutputTokens"]?.integer, pendingSave: quick.pendingSaveRunID == run.id || quick.saveIssue != nil)
            }
            ForEach(Array(run.outputs.keys.sorted()), id: \.self) { key in
                if let text = run.outputs[key]?.datum?.text, !WorkflowModelRoutes.isLanguage(run.draft.node.operationID) {
                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else if let value = run.outputs[key]?.datum, run.outputs[key]?.asset == nil,
                    !(WorkflowModelRoutes.isLanguage(run.draft.node.operationID) && value.text != nil) {
                    WorkflowDatumSnapshotView(value: value)
                    if !single {
                        recordMenu(run) {
                            WorkbenchMenuAction(workflowText(language, "quick.result.continueWorkflow"), systemImage: "square.stack.3d.up") {
                                onValueToCanvas(value)
                            }
                            reportMenuAction(run)
                        }
                    }
                }
            }
            ForEach(assets, id: \.self) { reference in
                VStack(alignment: .leading) {
                    if quick.category == .audio { QuickAudioCandidate(store: quick.store, reference: reference, attempt: run.attemptIndex) }
                    else if !WorkflowModelRoutes.isLanguage(run.draft.node.operationID) { QuickAssetPreview(store: quick.store, reference: reference, compact: true, covered: detailPreview != nil) }
                    if !single {
                        recordActions(run, reference: reference, primary: reference == primary)
                        cardCollectionStatus(reference, runID: run.id, detail: true)
                    }
                }
            }
            LowMemoryExecutionDetails(records: run.executionRecords ?? [])
            if run.languageEnd == nil {
                let stopped = isStopped(run)
                let nonExecution = LowMemoryExecutionPresentation.nonExecutionCode(run.executionRecords)
                if !stopped, let code = nonExecution {
                    WorkbenchIssueText(raw: run.issue ?? "", key: code)
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                let failedCandidates = run.candidates.filter { candidate in
                    candidate.error != nil && !(stopped && candidate.errorCode == "workflow.stepStatus.cancelled")
                }
                if !failedCandidates.isEmpty {
                    ForEach(failedCandidates) { candidate in
                        WorkbenchIssueText(raw: candidate.error ?? "", key: candidate.errorCode,
                            arguments: (candidate.errorArguments ?? [:]).merging(["candidateID": candidate.id.uuidString, "seed": candidate.seed]) { current, _ in current })
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                } else if !stopped, let issue = run.issue, nonExecution == nil {
                    WorkbenchIssueText(raw: issue, key: run.issueCode, arguments: run.issueArguments ?? [:])
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            if !single, assets.isEmpty {
                let textOnly = run.outputs.values.contains { $0.datum?.text != nil }
                if !runActions(run).items.isEmpty || (textOnly && Self.canReport(run)) {
                    recordMenu(run) {
                        runActions(run)
                        if textOnly { reportMenuAction(run) }
                    }
                }
            }
            if single, QuickAudioPresentation.requiresWorkflow(run.draft) {
                Button(CommonText.useSettingsInWorkflow.text(language)) { onSettingsToCanvas(run.draft) }
            }
            if run.retryOf != nil { Text(baselineText(language, "retry.record", fallback: "这是一次重新生成，原记录仍保留。")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            DisclosureGroup(baselineText(language, "label.inputsAndSettingsForThisGeneration")) {
                Text(String(data: (try? JSONEncoder().encode(run.draft)) ?? Data(), encoding: .utf8) ?? "")
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
            }
        }.padding(.vertical, single ? WorkbenchDesign.Space.contentInset : WorkbenchDesign.Space.groupInset).padding(.horizontal, single ? WorkbenchDesign.Space.wideLabelInset : WorkbenchDesign.Space.groupInset).workbenchPanel(cornerRadius: single ? WorkbenchDesign.Radius.panel : WorkbenchDesign.Radius.sheetBlock)
    }
    private func statusTitle(_ run: QuickRunRecord) -> String {
        if isStopped(run) {
            if quick.isRunning && quick.activeRunID == run.id { return runningStatus }
            return workflowText(language, "workflow.stepStatus.cancelled")
        }
        return workflowText(language, "baseline02.quick.status." + run.status.rawValue)
    }
    private func readinessTitle(_ id: String) -> String {
        if model.projectSession.explicitModelChecking.contains(id) {
            return workflowText(language, "state.model.checkingFiles")
        }
        return switch model.projectSession.explicitModelReadiness[id] ?? .unknown {
        case .available: workflowText(language, "workflow.preparation.ready")
        case .unprepared: baselineText(language, "readiness.unprepared")
        case .unavailable: baselineText(language, "readiness.unavailable")
        case .unsupported: baselineText(language, "readiness.unsupported")
        case .unknown: baselineText(language, "readiness.unknown")
        }
    }
    private func references(_ run: QuickRunRecord) -> [WorkflowAssetReference] {
        var refs: [WorkflowAssetReference] = []
        for key in run.outputs.keys.sorted() {
            guard let value = run.outputs[key] else { continue }
            if let ref = value.asset, !refs.contains(ref) { refs.append(ref) }
            for ref in value.candidates.compactMap(\.asset) where !refs.contains(ref) { refs.append(ref) }
        }
        for ref in run.candidates.compactMap(\.asset) where !refs.contains(ref) { refs.append(ref) }
        return refs
    }
    private func startInputAction(_ action: @escaping (UUID) async -> Void) -> Bool {
        guard inputAction == nil else { return false }
        collectionFeedback = nil
        let ticket = UUID()
        inputAction = InputAction(ticket: ticket)
        Task {
            await action(ticket)
            if inputAction?.ticket == ticket { inputAction = nil }
        }
        return true
    }
    private func canShowInputFeedback(_ ticket: UUID, draft: QuickDraft,
                                      controller: QuickGenerationController, store: ProjectStore) -> Bool {
        inputAction?.ticket == ticket && inputAction?.feedbackValid == true &&
            quick === controller && quick.store === store && quick.draft?.id == draft.id
    }
    private func importInput(port: WorkflowPortDefinition, draft: QuickDraft, ticket: UUID) async {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard await panel.begin() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }
        await applyInput(urls.map(QuickInputImport.Item.file), port: port, draft: draft, ticket: ticket)
    }
    private func pasteInput(port: WorkflowPortDefinition, draft: QuickDraft, ticket: UUID) async {
        let controller = quick, store = quick.store
        do {
            await applyInput(try QuickInputImport.clipboardItems(), port: port, draft: draft, ticket: ticket)
        } catch {
            if canShowInputFeedback(ticket, draft: draft, controller: controller, store: store) {
                inputIssue = error.localizedDescription; inputIssueCode = WorkflowIssue.presentation(for: error)?.code; inputIssueArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]
            }
        }
    }
    private func applyInput(_ items: [QuickInputImport.Item], port: WorkflowPortDefinition,
                            draft: QuickDraft, ticket: UUID) async {
        let controller = quick, store = quick.store
        let result = await QuickInputImport.run(items, quick: controller, draft: draft, port: port,
                                                resolveSharedAsset: onResolveSharedAsset, language: language)
        if result.published > 0 { onAssetsChanged() }
        guard canShowInputFeedback(ticket, draft: draft, controller: controller, store: store) else { return }
        inputIssueCode = nil
        inputIssue = result.cancelled
            ? inputLabel("cancelled")
            : result.message
        inputImportResult = result
        inputNotice = result.copied > 0
            ? inputLabel("copied")
            : nil
    }
    private func editInput(_ action: () throws -> Void) {
        do { try action(); inputIssue = nil; inputIssueCode = nil }
        catch { inputIssue = error.localizedDescription; inputIssueCode = WorkflowIssue.presentation(for: error)?.code; inputIssueArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:] }
    }
    private var exportMenuCommand: WorkbenchGenerationCommand? {
        guard contentVisible, [.image, .video, .audio].contains(quick.category), let reference = selectedMedia else { return nil }
        return .init(title: systemMenuText(language, "export"), isEnabled: detailRun == nil && preview == nil) {
            guard commandScope.permitsVisibleCommands, contentVisible, selectedMedia == reference else { return }
            Task { await export(reference, from: .toolbar) }
        }
    }
    private func export(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin,
                        selectionIsCurrent: @escaping () -> Bool = { true }) async {
        guard isShowingResult(reference, from: origin), selectionIsCurrent() else { return }
        let ticket = UUID()
        exportTicket = ticket
        exportFeedback = nil
        let owner = quick, source = quick.store, category = quick.category, draftID = quick.draft?.id
        func sourceRun() -> QuickRunRecord? {
            if case .card(let id, true) = origin {
                guard let run = historyRun(id), references(run).contains(reference) else { return nil }
                return run
            }
            return run(containing: reference)
        }
        let command = WorkbenchAssetExportCommand(store: source, reference: reference,
            staleMessage: systemMenuText(language, "stale"), isCurrent: {
                exportTicket == ticket && selectionIsCurrent() && isShowingResult(reference, from: origin) && quick === owner && quick.store === source && quick.category == category && quick.draft?.id == draftID
                    && sourceRun() != nil
            })
        do {
            let metadata = try await source.assetMetadataSnapshot(id: reference.assetID, reference: reference)
            let mime = metadata.isLanguageOutput ? "text/plain" : metadata.asset.mediaType
            let draft = sourceRun()?.draft
            let prompt = draft?.node.parameters["promptText"]?.string ?? draft?.node.parameters["task"]?.string ?? ""
            let name = workflowText(language, "quick.category." + category.rawValue)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm"
            let fallback = name + " " + formatter.string(from: Date())
            var saved: URL?
            let type = UTType(mimeType: mime)
            let suggested = QuickStartPresentation.filename(prompt: prompt, fallback: fallback,
                suffix: type?.preferredFilenameExtension ?? "bin")
            guard command.isCurrent() else { return }
            let session = model.projectSession
            let suggestion = await session.suggestExport(filename: suggested, from: source)
            guard command.isCurrent(), !Task.isCancelled, session === model.projectSession,
                  suggestion.status != .stale else { return }
            var attempt = 1
            var collision: URL?
            var first = suggested
            var didExport = false
            while command.isCurrent() {
                do {
                    didExport = try await command.perform {
                        let panel = NSSavePanel()
                        panel.identifier = NSUserInterfaceItemIdentifier("D.Quick.ExportResult")
                        panel.title = workflowText(language, "quick.export.title")
                        panel.prompt = workflowText(language, "quick.export.save")
                        let next = attempt == 1 ? (suggestion.filename ?? first) : QuickStartPresentation.numberedCopy(first, number: attempt)
                        if let collision {
                            panel.directoryURL = collision.deletingLastPathComponent()
                            panel.message = workflowText(language, "quick.export.conflict",
                                arguments: ["name": collision.lastPathComponent, "next": next])
                        } else { panel.message = workflowText(language, "quick.export.onlyNew") }
                        if let type { panel.allowedContentTypes = [type] }
                        if attempt == 1, let directory = suggestion.directory { panel.directoryURL = directory }
                        panel.nameFieldStringValue = next
                        let response: NSApplication.ModalResponse
                        if origin == .toolbar {
                            response = await QuickExportPresentation.run(panel, owner: commandScope.window)
                        } else { response = await panel.begin() }
                        guard response == .OK, let url = panel.url else { return nil }
                        saved = url
                        if FileManager.default.fileExists(atPath: url.path) {
                            throw ProjectStoreError.alreadyExists(url.lastPathComponent)
                        }
                        return url
                    }
                    break
                } catch {
                    guard command.isCurrent(), let saved,
                          WorkflowIssue.presentation(for: error)?.code == "project.failure.alreadyExists" else { throw error }
                    collision = saved
                    if attempt == 1 {
                        if saved.lastPathComponent == suggestion.filename { attempt = suggestion.ordinal ?? 1 }
                        else { first = saved.lastPathComponent }
                    }
                    attempt += 1
                }
            }
            if didExport, command.isCurrent(), let saved {
                session.noteSuccessfulPanelExport(saved, suggested: suggested,
                    ordinal: attempt == 1 ? suggestion.ordinal ?? 1 : attempt,
                    suggestion: suggestion, from: source)
                exportFeedback = ExportFeedback(reference: reference, origin: origin, result: .success(saved))
                try? await Task.sleep(for: .seconds(8))
                if exportTicket == ticket { exportFeedback = nil }
            }
        } catch {
            guard command.isCurrent() else { return }
            let issue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            exportFeedback = ExportFeedback(reference: reference, origin: origin, result: .failure(issue))
        }
    }

}

private struct QuickInputAssetName: View {
    let store: ProjectStore
    let reference: WorkflowAssetReference
    @State private var name: String?
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        let title = name ?? WorkflowCanvasPresentation.kind(reference.kind, language: language)
        Text(verbatim: title)
            .lineLimit(1).help(title)
            .task(id: QuickResultMediaIdentity(store: store, reference: reference)) {
                name = nil
                let manifest = await store.snapshot()
                guard !Task.isCancelled else { return }
                name = manifest.id == reference.projectID
                    ? manifest.assets.first(where: { $0.id == reference.assetID })?.name
                    : nil
            }
    }
}

private struct QuickReferenceAdjustmentDetails: View {
    private struct Source: Equatable {
        let store: ObjectIdentifier
        let references: [WorkflowAssetReference]
    }

    let store: ProjectStore
    let references: [WorkflowAssetReference]
    @Environment(\.dLanguageStore) private var language
    @State private var rows: [[String: String]] = []

    var body: some View {
        VStack(alignment: .leading) {
            if !rows.isEmpty {
                DisclosureGroup(CommonText.technicalInformation.text(language)) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, arguments in
                        Text(workflowText(language, "image.reference.adjustedDetail", arguments: arguments))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                    }
                }
            }
        }
        .task(id: Source(store: ObjectIdentifier(store), references: references)) {
            rows = []
            // Quick owns one image candidate per attempt. Read its published
            // result provenance using the exact version displayed by the sheet.
            guard let reference = references.first,
                  let snapshot = try? await store.assetMetadataSnapshot(id: reference.assetID, reference: reference),
                  !Task.isCancelled else { return }
            rows = ImageReferenceFit.adjustments(in: snapshot.record?.metadata ?? [:])
        }
    }
}

struct QuickParameterField: View {
    let ownerID: String
    let operationID: String
    var modelIdentity: String? = nil
    let field: WorkflowFieldDefinition
    let value: WorkflowScalar
    let onChange: (WorkflowScalar) -> Void
    let raw: String?
    let onRaw: (String) -> Void
    var samplingFocus: QwenSamplingFocus? = nil
    var titleOverride: String? = nil
    var hidesTitle = false
    var sidebarField = false
    var focusRequest: UUID? = nil
    var focusHandled: ((UUID) -> Void)? = nil
    @FocusState private var numberFocused: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dLanguageStore) private var language
    private var title: String { titleOverride ?? (["task", "promptText"].contains(field.id) ? CommonText.prompt.text(language) : WorkflowCanvasPresentation.fieldTitle(operationID: operationID, field: field, language: language)) }
    var body: some View {
        if sidebarField {
            let palette = preferences.resolvedAppearance.palette(for: scheme)
            HStack {
                Text(title).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: WorkbenchDesign.Space.compactInset)
                switch field.kind {
                case .integer, .decimal:
                    TextField(title, text: numericBinding)
                        .textFieldStyle(.plain).focused($numberFocused)
                        .multilineTextAlignment(.trailing).monospacedDigit().padding(.horizontal, WorkbenchDesign.Space.labelInset)
                        .frame(width: WorkbenchDesign.Control.numberFieldWidth).frame(minHeight: WorkbenchDesign.Height.control)
                        .background(palette.ink(numberFocused ? WorkbenchDesign.Ink.fieldFocused : WorkbenchDesign.Ink.field), in: Capsule())
                        .accessibilityIdentifier("quick-field-" + field.id)
                case .choice(let options):
                    WorkbenchPicker(title, selection: stringBinding) {
                        WorkbenchChoiceForEach(options, id: \.self) { option in
                            WorkbenchChoice(WorkflowCanvasPresentation.choiceTitle(fieldID: field.id, value: option, language: language), value: option)
                                .disabled(field.id == "loadingStrategy" && WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: option))
                        }
                    }.labelsHidden().accessibilityLabel(title)
                case .flag:
                    Toggle(title, isOn: Binding(get: { value.flag ?? false }, set: { onChange(.flag($0)) }))
                        .labelsHidden().toggleStyle(.switch).tint(palette.accentColor)
                case .text(let multiline):
                    if multiline { regularField }
                    else {
                        TextField(title, text: stringBinding).textFieldStyle(.plain)
                            .multilineTextAlignment(.trailing).padding(.horizontal, WorkbenchDesign.Space.labelInset)
                            .frame(maxWidth: WorkbenchDesign.Control.textFieldMaxWidth, minHeight: WorkbenchDesign.Height.control)
                            .background(palette.ink(WorkbenchDesign.Ink.field), in: Capsule())
                    }
                }
            }.padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap).frame(minHeight: WorkbenchDesign.Height.row)
                .background(palette.ink(WorkbenchDesign.Ink.block), in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block))
                .accessibilityElement(children: .contain).accessibilityIdentifier("quick-row-" + field.id)
                .help(fieldHelp)
        } else { regularField }
    }
    private var fieldHelp: String {
        if let help = WorkflowCanvasPresentation.fieldHelp(operationID: operationID, field: field, language: language) {
            return help
        }
        if field.id == "loadingStrategy", WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: "ssdLayered") {
            return workflowText(language, "workflow.loading.quantizedRestriction")
        }
        if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) {
            return workflowText(language, value.string == "automatic" ? "memory.automaticHelp" : "memory.fixedHelp")
        }
        return title
    }
    private var regularField: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !hidesTitle && !sidebarField { Text(title).font(.subheadline) }
            switch field.kind {
            case .text(let multiline):
                if multiline {
                    // Reuse the existing composition-safe editor: a save revision
                    // must not write the last committed value over marked text.
                    NativeTextEditor(value: value.string ?? "", editEpoch: 0, isEditable: true,
                        accessibilityIdentifier: "quick-field-" + field.id,
                        onEdit: { onChange(.text($0)) })
                        .id([ownerID, field.id])
                        .accessibilityLabel(title)
                        .frame(minHeight: 130).padding(6).workbenchInputSurface()
                }
                else { TextField(title, text: stringBinding).textFieldStyle(WorkbenchGlassTextFieldStyle()) }
            case .choice(let options):
                WorkbenchPicker(title, selection: stringBinding) {
                    WorkbenchChoiceForEach(options, id: \.self) { option in
                        WorkbenchChoice(WorkflowCanvasPresentation.choiceTitle(fieldID: field.id, value: option, language: language), value: option)
                            .disabled(field.id == "loadingStrategy" && WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: option))
                    }
                }.labelsHidden()
                if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) {
                    Text(workflowText(language, value.string == "automatic" ? "memory.automaticHelp" : "memory.fixedHelp"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if field.id == "loadingStrategy", WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: "ssdLayered") {
                    Text(workflowText(language, "workflow.loading.quantizedRestriction"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(value.string == "ssdLayered" ? .orange : .secondary)
                }
            case .flag: Toggle(title, isOn: Binding(get: { if case .flag(let b) = value { b } else { false } }, set: { onChange(.flag($0)) }))
                    .labelsHidden().toggleStyle(WorkbenchCheckboxStyle())
            case .integer, .decimal:
                TextField(title, text: numericBinding)
                    .textFieldStyle(WorkbenchGlassTextFieldStyle())
                    .focused($numberFocused)
                    .accessibilityIdentifier("quick-field-" + field.id)
                    .task(id: focusRequest) {
                        guard let request = focusRequest else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        numberFocused = true
                        focusHandled?(request)
                    }
            }
        }
    }
    private var stringBinding: Binding<String> { .init(get: { value.string ?? "" }, set: { onChange(.text($0)) }) }
    private var numericBinding: Binding<String> {
        Binding(get: { raw ?? numberString }, set: { text in
            if let samplingFocus,
               operationID == WorkflowModelRoutes.qwen35 || operationID == WorkflowModelRoutes.qwen38,
               samplingFocus.ignoresDisplayEcho(fieldID: field.id, raw: raw, new: text,
                                                 displayed: numberString, editing: numberFocused) {
                return
            }
            onRaw(text)
        })
    }

    private var numberString: String { switch value { case .integer(let n): String(n); case .decimal(let n): String(n); default: "" } }
}

private struct QuickPreviewSheet: ViewModifier {
    let store: ProjectStore
    @Binding var reference: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language

    func body(content: Content) -> some View {
        content.workbenchSheet(item: $reference, title: workflowText(language, "childPanel.name.preview"), size: .media) { asset in
            QuickAssetPreview(store: store, reference: asset, compact: false)
        }
    }
}

struct QuickAssetPreview: View {
    private struct Identity: Hashable {
        let store: ObjectIdentifier
        let reference: WorkflowAssetReference
    }
    private var identity: Identity { .init(store: ObjectIdentifier(store), reference: reference) }
    @State private var requestGeneration: UUID?
    @Environment(\.dLanguageStore) private var language
    let store: ProjectStore
    let reference: WorkflowAssetReference
    let compact: Bool
    var covered = false
    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @State private var videoAspect: CGFloat?
    private var previewAspect: CGFloat? {
        guard let image, image.size.height > 0 else { return videoAspect }
        return image.size.width / image.size.height
    }
    @State private var text: String?
    @State private var noticeKey: String?
    @State private var issue: WorkflowIssue?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if let player {
                if let videoAspect { VideoPlayer(player: player).aspectRatio(videoAspect, contentMode: .fit) }
                else { VideoPlayer(player: player) }
            } else if let text {
                if compact { Text(text).textSelection(.enabled).lineLimit(8) }
                else {
                    WorkbenchScrollView {
                        Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            else if let noticeKey { Text(workflowText(language, noticeKey)).foregroundStyle(.workbenchDetail) }
            else if let issue { WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:]).foregroundStyle(.red) }
            else { ProgressView(baselineText(language, "label.readingAssetAction")) }
        }
        .workbenchMediaAspectRatio(compact ? nil : previewAspect)
        .task(id: identity) {
            let generation = UUID(); requestGeneration = generation
            player?.pause(); player = nil; videoAspect = nil; image = nil; text = nil; noticeKey = nil; issue = nil
            @MainActor func current() -> Bool { !Task.isCancelled && requestGeneration == generation }
            do {
                if [.audio, .video].contains(reference.kind) {
                    let (url, asset) = try await store.workflowMedia(reference)
                    guard current() else { return }
                    if let video = asset.metadata.video, video.width > 0, video.height > 0 {
                        videoAspect = CGFloat(video.width) / CGFloat(video.height)
                    }
                    player = AVPlayer(url: url)
                } else if reference.kind == .text {
                    let value = try await store.workflowText(reference)
                    guard current() else { return }; text = value
                } else {
                    let data = try await store.workflowData(reference)
                    guard current() else { return }
                    if reference.kind == .image { image = NSImage(data: data) }
                    else if reference.kind == .document { noticeKey = "quick.preview.document" }
                    else { text = String(data: data, encoding: .utf8); if text == nil { noticeKey = "quick.preview.unsupportedText" } }
                }
            } catch { if current() { issue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed") } }
        }
        .onChange(of: covered) { _, hidden in if hidden { player?.pause() } }
        .onDisappear { requestGeneration = nil; player?.pause(); player = nil }
    }
}

/// Keeps captured import diagnostics separate from the language-dependent summary.
private struct QuickInputImportIssueText: View {
    let result: QuickInputImport.Result
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if result.cancelled { Text(workflowText(language, "quick.input.cancelled")) }
            else {
                ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                    Text(failure.display(language)).textSelection(.enabled)
                    if let video = VideoImportDiagnostic(failure.key, failure.arguments) {
                        video.technicalInformation(language)
                    } else if failure.key != nil {
                        DisclosureGroup(consistencyText(language, "error.original")) {
                            Text(failure.key ?? "workflow.stepStatus.failed").textSelection(.enabled)
                            ForEach(failure.arguments.keys.sorted(), id: \.self) { name in
                                Text(name + ": " + (failure.arguments[name] ?? "")).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct QuickCountRow: View {
    let title: String
    let count: Int
    var paintsBlock = true
    let setCount: (Int) -> Void
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        HStack {
            Text(title)
            Spacer(minLength: WorkbenchDesign.Space.compactInset)
            HStack(spacing: 0) {
                countButton("minus", offset: -1)
                Text(String(count)).monospacedDigit().frame(minWidth: WorkbenchDesign.Control.countWidth)
                countButton("plus", offset: 1)
            }.frame(minHeight: WorkbenchDesign.Height.control).background(palette.ink(WorkbenchDesign.Ink.field), in: Capsule())
                .accessibilityElement(children: .contain).accessibilityLabel(title)
                .accessibilityValue(String(count)).accessibilityIdentifier("quick-stepper-count")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: if count < 8 { setCount(count + 1) }
                    case .decrement: if count > 1 { setCount(count - 1) }
                    @unknown default: break
                    }
                }
        }.padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap).frame(minHeight: WorkbenchDesign.Height.row)
            .background(paintsBlock ? palette.ink(WorkbenchDesign.Ink.block) : .clear, in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block))
    }
    @Environment(\.dLanguageStore) private var countLanguage
    private func countButton(_ symbol: String, offset: Int) -> some View {
        let next = count + offset
        let enabled = (1...8).contains(next)
        return Button { if enabled { setCount(next) } } label: {
            Image(systemName: symbol).frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).disabled(!enabled)
            .opacity(enabled ? 1 : WorkbenchDesign.Ink.disabled)
            .accessibilityLabel(workflowText(countLanguage, offset > 0 ? "quick.count.more" : "quick.count.less"))
            .help(title + " " + (offset > 0 ? "+" : "−") + "1 (1–8)")
    }
}
