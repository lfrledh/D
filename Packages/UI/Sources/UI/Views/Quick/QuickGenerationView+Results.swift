import AppKit
import AVKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension QuickGenerationView {
    @ViewBuilder var results: some View {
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

    @WorkbenchMenuBuilder func resultMenu(_ reference: WorkflowAssetReference, run: QuickRunRecord) -> WorkbenchMenuRows {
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

    @ViewBuilder var historyRows: some View {
        ForEach(quick.visibleRuns) { run in historyRow(run) }
        let removed = quick.removedDraftRuns
        if !removed.isEmpty {
            Text(workflowText(language, "quick.draftArchive.history"))
            ForEach(removed) { run in historyRow(run) }
        }
    }

    func historyRun(_ id: QuickRunRecord.ID) -> QuickRunRecord? {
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
            inputIssueCode = DIssue.presentation(for: error)?.code
            inputIssueArguments = DIssue.presentation(for: error)?.arguments ?? [:]
        }
    }

    var mediaReferences: [WorkflowAssetReference] {
        var result: [WorkflowAssetReference] = []
        for run in quick.visibleRuns {
            for reference in references(run) where !result.contains(reference) { result.append(reference) }
        }
        return quick.category == .audio ? result.filter { $0.kind == .audio } : result
    }
    var selectedMedia: WorkflowAssetReference? { selectedMedia(in: mediaReferences) }
    func selectedMedia(in references: [WorkflowAssetReference]) -> WorkflowAssetReference? {
        if let selected = selectedResults[quick.category], references.contains(selected) { return selected }
        return references.first
    }
    func run(containing reference: WorkflowAssetReference) -> QuickRunRecord? {
        quick.visibleRuns.first { references($0).contains(reference) }
    }
    func stepCandidate(_ delta: Int) {
        guard let selectedMedia, let index = mediaReferences.firstIndex(of: selectedMedia) else { return }
        let next = index + delta
        if mediaReferences.indices.contains(next) { selectedResults[quick.category] = mediaReferences[next] }
    }
    var audioIdentity: String {
        guard quick.category == .audio, contentVisible else { return "inactive" }
        return "\(ObjectIdentifier(quick.store)):\(quick.category.rawValue):\(selectedMedia?.assetID.uuidString ?? "none"):\(selectedMedia?.version.uuidString ?? "none"):\(contentVisible):\(detailRun?.id.uuidString ?? "none"):\(preview?.assetID.uuidString ?? "none")"
    }
    enum ResultActionOrigin: Equatable {
        case toolbar
        case card(QuickRunRecord.ID, detail: Bool)
        case collectionHistory(UUID)
    }

    struct CollectionFeedback {
        let receipt: WorkflowController.CollectionReceipt
        let origin: ResultActionOrigin
        var viewIssue: DIssue? = nil
        var reference: WorkflowAssetReference { receipt.target.source }
    }

    func isShowingResult(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin) -> Bool {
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

    struct CollectionReadKey: Equatable {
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

    var collectionReadKey: [CollectionReadKey] {
        guard contentVisible, !savingResult else { return [] }
        return collectionOwners.compactMap { owner in
            guard let store = owner.currentStore, let manifest = owner.manifest else { return nil }
            return CollectionReadKey(store: ObjectIdentifier(store), instance: manifest.effectiveInstanceID,
                                     name: manifest.name, collection: owner.workflow?.assetCollection, context: collectionContext)
        }
    }

    func restoreCollections() async {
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

    func collectedResult(_ reference: WorkflowAssetReference) -> CollectionFeedback? {
        guard let feedback = feedbackFor(reference, .toolbar), case .saved = feedback.receipt else { return nil }
        let target = independentQuick ? collectionProject?.manifest ?? model.manifest : model.manifest
        return feedback.receipt.target.instanceID == target?.effectiveInstanceID ? feedback : nil
    }

    func collectedHere(_ reference: WorkflowAssetReference) -> Bool {
        guard !independentQuick || collectionProject?.manifest == nil,
              model.projectSession.currentStore === quick.store else { return false }
        return model.projectSession.workflow?.isCollected(.asset(reference)) == true
    }

    func openOrSave(_ reference: WorkflowAssetReference) {
        guard !savingResult, isShowingResult(reference, from: .toolbar) else { return }
        if let saved = collectedResult(reference), let onViewCollected {
            collectionFeedback = saved
            do { try onViewCollected(saved.receipt); collectionFeedback?.viewIssue = nil }
            catch { collectionFeedback?.viewIssue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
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
                let issue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
                inputIssue = issue.reason; inputIssueCode = issue.code; inputIssueArguments = issue.arguments ?? [:]
            }
        } else if let feedback = toolbarCollection, case .failed = feedback.receipt {
            Task { await saveResult(reference, from: .toolbar, retry: feedback.receipt) }
        } else {
            Task { await saveResult(reference, from: .toolbar) }
        }
    }

    var toolbarCollection: CollectionFeedback? {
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
    @ViewBuilder var collectionHistory: some View {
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
            collectionFeedback?.viewIssue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }

    @ViewBuilder func collectionStatus(_ feedback: CollectionFeedback, inlineActions: Bool = true) -> some View {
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

    func continueResult(_ reference: WorkflowAssetReference, from origin: ResultActionOrigin) {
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
        let changed = DIssue(workflowText(language, "quick.collect.reopen"), code: "quick.collect.reopen")
        func fail(_ issue: DIssue) {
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
    var currentRuns: [QuickRunRecord] {
        guard let latest = quick.visibleRuns.first else { return [] }
        return quick.visibleRuns.filter { ($0.batchID ?? $0.id) == (latest.batchID ?? latest.id) }
    }
    var pastRuns: [QuickRunRecord] {
        let current = Set(currentRuns.map(\.id)); return quick.visibleRuns.filter { !current.contains($0.id) }
    }
    func runCard(_ run: QuickRunRecord, single: Bool = false) -> some View {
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

    @ViewBuilder func exportStatus(_ feedback: ExportFeedback) -> some View {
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
    func statusTitle(_ run: QuickRunRecord) -> String {
        if isStopped(run) {
            if quick.isRunning && quick.activeRunID == run.id { return runningStatus }
            return workflowText(language, "workflow.stepStatus.cancelled")
        }
        return workflowText(language, "baseline02.quick.status." + run.status.rawValue)
    }
    func readinessTitle(_ id: String) -> String {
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
}
