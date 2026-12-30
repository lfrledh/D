import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension DualWorkbenchView {
    private func presentLibraryDestination(_ value: LibraryDestination) {
        if libraryVisible {
            returnToLibrary = true; pendingLibraryDestination = value; libraryVisible = false
        } else { openLibraryDestination(value) }
    }
    func finishLibraryDismissal() {
        if let pendingFilesRoute {
            self.pendingFilesRoute = nil; returnToLibrary = false; filesRoute = pendingFilesRoute
            return
        }
        guard let pending = pendingLibraryDestination else { return }
        pendingLibraryDestination = nil; openLibraryDestination(pending)
    }
    private func openLibraryDestination(_ value: LibraryDestination) {
        switch value {
        case .asset(let preview): previewAsset = preview
        case .info(let item): libraryInfo = item
        case .models: library.presentManagement()
        case .modelSelection(let open): open()
        }
    }
    func restoreLibraryIfNeeded() {
        guard returnToLibrary else { return }
        returnToLibrary = false; libraryVisible = true
    }
    var quickCommandEnabled: Bool {
        entry == .quick && (quick.category != .text || quick.textPresentation == .single) && !quickOwnerIsChanging && quick.canStart && !libraryVisible && !projectsVisible &&
        !languageVisible && !settingsVisible && !library.isPresented && previewAsset == nil && libraryInfo == nil &&
        filesRoute == nil && pendingFilesRoute == nil
    }
    func canvasLibraryContent(_ mode: WorkflowCanvasLibraryMode,
                                      _ point: @escaping () -> CGPoint?,
                                      _ close: @escaping () -> Void) -> AnyView {
        AnyView(libraryBrowser(compact: true, at: point, onBack: close, canvasMode: mode, forCanvas: true))
    }

    @ViewBuilder func libraryBrowser(compact: Bool, at point: @escaping () -> CGPoint?, onBack: (() -> Void)? = nil, canvasMode: WorkflowCanvasLibraryMode? = nil, forCanvas: Bool = false, headerOnly: Bool = false) -> some View {
        if let metadata {
            let sourceEntries: () -> [SharedLibraryBrowserEntry] = {
                if forCanvas, let category = canvasMode?.resourceCategory {
                    return workspaceAssetEntries.filter { $0.item.kind == .asset && category.contains($0.item.contentKind) }
                }
                _ = libraryEntries(forCanvas: forCanvas) // Refresh this consumer's exact owner before selecting.
                let candidates = libraryProjection(forCanvas: forCanvas).selection(canvasMode: canvasMode, family: nil)
                guard !forCanvas, let family = modelPickerCategory else { return candidates }
                return candidates.filter { value in
                    guard case .operation(_, let identity?) = value.selection else { return false }
                    let functions = SharedModelLibraryCard.functions(value)
                    if functions.contains(where: { $0.quickCategory == family }),
                       value.item.readiness == .available || library.snapshot?.runnableResources(identity: identity).isEmpty == false {
                        return true
                    }
                    return functions.contains { definition in
                        (pendingSettingsOperation == nil || pendingSettingsOperation == definition.id) &&
                        selectionModel.projectSession.supportsQuick(operationID: definition.id, identity: identity,
                            category: family, conversation: family == .text && quick.textPresentation == .chat)
                    }
                }
            }
            let collectAction: (([SharedLibraryBrowserEntry], Bool) -> Void)? = !forCanvas || canvasMode?.resourceCategory == nil ? nil : { values, collect in collectLibraryEntries(values, collect) }
            SharedLibraryBrowser(entries: headerOnly ? [] : sourceEntries(), store: metadata, compact: compact, allowsImport: canvasMode?.resourceCategory != nil || (canvasMode == nil && modelPickerCategory == nil), canvasMode:canvasMode,
                scopeDescription: ([!forCanvas ? modelPickerCategory.map { workflowText(language, "quick.requiredTask." + $0.rawValue) } : nil, model.manifest?.name ?? layoutText(language, "independent")].compactMap { $0 }).joined(separator: " · "),
                importTargetDescription: forCanvas ? canvasModel.manifest?.name ?? "—" : quickImportTitle,
                state: !forCanvas && modelPickerCategory != nil ? pickerState : (canvasMode.flatMap { canvasLibraryStates[$0] } ?? (compact ? compactLibraryState : fullLibraryState)),
                onCollect: collectAction,
                onUse: { useLibraryEntry($0, category: forCanvas ? nil : modelPickerCategory) }, onAdd: { value in
                    guard let insertionPoint = point() else { return }
                    beginAddingLibraryEntry(value, at: insertionPoint)
                },
                onPreview: { value in Task { await previewLibraryEntry(value) } },
                onExternalCopy: { value in Task { await openExternalLibraryCopy(value) } },
                onExport: { value, current in Task { await exportLibraryAsset(value, isCurrent: current) } }, readPreview: readLibraryPreview,
                onLocation: { value in Task { await showAssetLocation(value) } },
                onPrepare: prepareModel,
                onImport: { beginLibraryImport(forCanvas: forCanvas) }, onClose: { if let onBack { onBack() } else { libraryVisible = false } }, tagValidation: libraryTagValidation,
                queryContext: libraryQueryContext(forCanvas: forCanvas),
                annotationSave: libraryAnnotationSave)
                .importingFiles { canvasMode?.resourceCategory != nil || (canvasMode == nil && modelPickerCategory == nil) ? captureLibraryImport(forCanvas: forCanvas) : nil }
                .quickModelSelection(!forCanvas && modelPickerCategory != nil, current: quickModelIdentity,
                    inventory: canvasMode == .nodes || modelPickerCategory != nil ? library.snapshot : nil,
                    owner: libraryOwner(forCanvas: forCanvas).projectSession, reason: pickerReason,
                    preferred: quick.category == .text && quick.textPresentation == .chat
                        ? chat?.selectedSession?.configuration?.operationID : quick.draft?.node.operationID,
                    download: { op, identity in
                        guard let snapshot = library.snapshot,
                              let catalog = ModelLibraryModel.nodeDownloadEntry(operationID: op, identity: identity,
                                  catalog: snapshot.catalog) else { return false }
                        return ModelLibraryModel.acquisitionResources(catalog, snapshot: snapshot).isEmpty
                            && snapshot.runnableResources(identity: identity).isEmpty
                            && selectionModel.projectSession.explicitModelReadiness[identity] != .available
                    },
                    accepts: { op, identity in
                        guard !forCanvas, let family = modelPickerCategory else { return true }
                        return (pendingSettingsOperation == nil || pendingSettingsOperation == op) &&
                            selectionModel.projectSession.supportsQuick(operationID: op, identity: identity,
                            category: family, conversation: family == .text && quick.textPresentation == .chat)
                    }, needsFiles: { identity in
                        (library.snapshot?.runnableResources(identity: identity).count ?? 0) > 1
                    })
                .headerActionsOnly(headerOnly, entries: sourceEntries)
                .environment(\.workflowLibraryInsertionController, canvasModel.projectSession.workflow)
                .environment(\.workflowAssetDragNavigation, { marker in
                    assetDragNavigation(from: marker, expanded: !compact && !headerOnly)
                })
        } else {
            VStack(alignment: .leading) {
                Button(baselineText(language, "label.back"), systemImage: "chevron.left") {
                    if let onBack { onBack() } else { libraryVisible = false }
                }
                WorkbenchIssueText(raw: metadataIssue?.reason ?? "", key: metadataIssue?.code ?? "consistency.error.organization", arguments: metadataIssue?.arguments ?? [:]).textSelection(.enabled)
                Button(baselineText(language, "label.modelsAndDownloadsAction")) { libraryVisible = false; library.presentManagement() }
            }.padding()
        }
    }
    private func assetDragNavigation(from marker: NSView, expanded: Bool) -> WorkflowAssetDragMove? {
        guard let window = marker.window, window === commandScope.window, (!libraryVisible || modelPickerCategory == nil),
              !quickOwnerIsChanging, !canvasModel.projectSession.isChangingProject else { return nil }
        let releasePanel = expanded ? WorkbenchChildPanels.libraryDragExit(from: marker) : nil
        guard !expanded || (libraryVisible && releasePanel != nil) else { return nil }
        let originStore = canvasModel.projectSession.currentStore
        let destination = quick, targetStore = quickModel.projectSession.currentStore
        let targetCategory = destination.category, targetTextMode = destination.textPresentation
        let targetDraft = destination.draft?.id, targetChat = chat, sessionID = chat?.state.selectedSessionID
        let intent = navigationIntent
        return { [weak window] screen, activate in
            guard let window, window.isKeyWindow, window === commandScope.window, window.attachedSheet == nil,
                  NSApp.modalWindow == nil, !WorkbenchPopupOverlay.isPresented(on: window),
                  NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber,
                  !quickOwnerIsChanging, !canvasModel.projectSession.isChangingProject, navigationIntent == intent,
                  originStore === canvasModel.projectSession.currentStore, targetStore === quickModel.projectSession.currentStore,
                  destination === quick, destination.category == targetCategory, destination.textPresentation == targetTextMode,
                  destination.draft?.id == targetDraft, chat === targetChat, chat?.state.selectedSessionID == sessionID,
                  let content = window.contentView,
                  content.bounds.contains(content.convert(window.convertPoint(fromScreen: screen), from: nil)) else { return false }
            if let releasePanel {
                guard releasePanel(screen) else { return false }
            } else if WorkbenchChildPanels.isPresented(on: window) { return false }

            guard entry == .workflow, assetNavigationTarget.contains(screen, in: window) else { return false }
            if activate {
                guard !WorkbenchChildPanels.isPresented(on: window), !libraryVisible, controlsEnabled else { return false }
                navigate(to: .quick)
            }
            return true
        }
    }

    private var workspaceAssetEntries:[SharedLibraryBrowserEntry] {
        guard let controller = canvasModel.projectSession.workflow else { return [] }
        let saved = libraryEntries(forCanvas: true).filter { $0.item.kind == .asset && $0.metadataSnapshot?.projectID == controller.projectID && $0.metadataSnapshot?.instanceID == controller.projectInstanceID }
        let references=Set(saved.compactMap { $0.metadataSnapshot?.record?.reference })
        let projected=WorkflowLibraryValue.entries(controller,language:language,excludingSaved:references,library:metadata,indexedSaved:saved.compactMap(\.metadataSnapshot))
        let regular = (saved + projected).map { entry in
            var result = entry
            if let snapshot = entry.metadataSnapshot {
                result.collected = controller.assetCollection?.contains(asset: snapshot.asset) ?? true
                result.collectionSource = snapshot.record.map { .asset($0.reference) }
            } else if let runtime = entry.runtimeValue, let record = controller.runs.first(where: { $0.id == runtime.call.address.runID })?.planCheckpoint?.records.first(where: { $0.id == runtime.call.stepID }),
                      let source = try? WorkflowRuntimeAssetSource.capture(record, port: runtime.port) {
                result.collectionSource = runtime.reference.map(WorkflowLibrarySource.asset) ?? .runtime(source)
                result.collected = result.collectionSource.map(controller.isCollected) ?? false
            }
            return result
        }
        let visibleSources = Set(regular.compactMap { $0.collectionSource?.key })
        return regular + WorkflowLibraryValue.collectedEntries(controller, language: language, library: metadata).filter { !visibleSources.contains($0.collectionSource?.key ?? "") }
    }
    private func collectLibraryEntries(_ values: [SharedLibraryBrowserEntry], _ collect: Bool) {
        guard let controller = canvasModel.projectSession.workflow, let owner = controller.assetLibraryOwner else { return }
        let validations = values.map(libraryTagValidation)
        Task {
            do {
                var sources: [WorkflowLibrarySource] = []
                for (value, validate) in zip(values, validations) {
                    try validate()
                    if let source = value.collectionSource { sources.append(source) }
                    else if let asset = value.metadataSnapshot {
                        sources.append(.asset(try await controller.services.store.pinWorkflowAsset(asset.asset.id)))
                    } else { throw DIssue(workflowText(language, "container.stale"), code: "container.stale") }
                }
                for validate in validations { try validate() }
                try await controller.setCollected(sources, collected: collect, owner: owner)
                await refreshLibrary(checkModels: false)
            } catch { controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
        }
    }
    private func libraryTagValidation(_ value: SharedLibraryBrowserEntry) -> () throws -> Void {
        let intent = navigationIntent
        if let runtime = value.runtimeValue {
            let owner = canvasModel.projectSession, controller = canvasModel.projectSession.workflow
            let store = owner.currentStore, epoch = owner.navigationEpoch
            return {
                guard navigationIntent == intent, owner.canEditLibraryMetadata, owner.currentStore === store,
                      owner.navigationEpoch == epoch, let controller, owner.workflow === controller,
                      runtime.isCurrent(in: controller) else { throw SharedLibraryError.staleAnnotation }
            }
        }
        if let identity = assetIdentity(value.selection) {
            let sessions = projectOwners
            let matches = sessions.filter { session in
                session.manifest?.id == identity.0 && (identity.1 == nil || session.manifest?.effectiveInstanceID == identity.1)
            }
            guard let owner = matches.first, let store = owner.currentStore,
                  Set(matches.compactMap { $0.manifest?.effectiveInstanceID }).count == 1 else {
                return { throw DIssue("Metadata target unavailable", code: "consistency.ownedIssue.e4") }
            }
            let instance = owner.manifest?.effectiveInstanceID, epoch = owner.navigationEpoch
            return {
                guard navigationIntent == intent, owner.canEditLibraryMetadata,
                      owner.currentStore === store, owner.navigationEpoch == epoch,
                      owner.manifest?.effectiveInstanceID == instance,
                      owner.manifest?.assets.contains(where: { $0.id == identity.2 }) == true else {
                    throw DIssue("Metadata target changed", code: "consistency.ownedIssue.e5")
                }
            }
        }
        return { guard navigationIntent == intent else { throw DIssue("Library page changed", code: "consistency.ownedIssue.e6") } }
    }
    private func libraryQueryContext(forCanvas: Bool) -> SharedLibraryQueryContext {
        let owner = forCanvas || entry == .workflow ? canvasModel : quickModel
        return .init(projectID: owner.manifest?.id, instanceID: owner.manifest?.effectiveInstanceID)
    }
    private func libraryAnnotationSave(_ value: SharedLibraryBrowserEntry) -> SharedLibraryAnnotationSave? {
        guard let identity = assetIdentity(value.selection), let snapshot = value.metadataSnapshot else { return nil }
        let sessions = projectOwners
        guard let session = sessions.first(where: { $0.manifest?.effectiveInstanceID == snapshot.instanceID && $0.manifest?.id == identity.0 }),
              let owner = session.currentStore else { return nil }
        let validation = libraryTagValidation(value)
        return { expected, name, note, favorite in
            try validation()
            try await session.saveAssetAnnotations(owner: owner, expected: expected, name: name, note: note, isFavorite: favorite)
            await refreshLibrary(checkModels: false)
        }
    }
    func refreshLibrary(checkModels: Bool) async {
        let generation = UUID(); libraryRefreshGeneration = generation
        quickModel.projectSession.refreshWorkflowModels()
        if model.projectSession !== quickModel.projectSession { model.projectSession.refreshWorkflowModels() }
        let installationSnapshot = await library.library.snapshot()
        let quickDemand = Set([quickModelIdentity].compactMap { $0 }.filter { !$0.isEmpty })
        quickModel.projectSession.observeModelAvailability(installationSnapshot,
            demanded: quickDemand.union(quickModel.projectSession.openGraphModelIdentities))
        if model.projectSession !== quickModel.projectSession {
            model.projectSession.observeModelAvailability(installationSnapshot, demanded: model.projectSession.openGraphModelIdentities)
        }
        guard !Task.isCancelled else { return }
        if checkModels {
            await checkDemandReadiness(picker: pickerDemand(in: installationSnapshot))
        } else if modelPickerCategory != nil, libraryVisible {
            let pending = pickerDemand(in: installationSnapshot)
            if !pending.isEmpty { await selectionModel.projectSession.checkExplicitModelReadiness(for: pending) }
        }

        let otherStore = model.projectSession.currentStore
        var snapshots = [await automaticQuick.store.snapshot()]
        if let otherStore, otherStore !== automaticQuick.store {
            let snapshot = await otherStore.snapshot()
            guard model.projectSession.currentStore === otherStore,
                  model.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID else { return }
            snapshots.append(snapshot)
        }
        guard model.projectSession.currentStore === otherStore else { return }
        guard snapshots.allSatisfy({ incoming in
            projects.first(where: { $0.effectiveInstanceID == incoming.effectiveInstanceID })
                .map { incoming.revision >= $0.revision } ?? true
        }) else { return }
        var projected: [String: ProjectAssetMetadataSnapshot] = [:]
        var owners = [automaticQuick.store]
        if let otherStore, otherStore !== automaticQuick.store { owners.append(otherStore) }
        for owner in owners {
            if let values = try? await owner.libraryMetadataSnapshots() {
                let current = await owner.snapshot()
                guard snapshots.contains(where: { $0.effectiveInstanceID == current.effectiveInstanceID && $0.revision == current.revision }) else { return }
                for value in values { projected["asset-instance:" + value.instanceID.uuidString + ":" + value.asset.id.uuidString] = value }
            }
        }
        guard !Task.isCancelled, libraryRefreshGeneration == generation, model.projectSession.currentStore === otherStore else { return }
        // This projection owns at most the currently open project and automatic quick project.
        // A newer refresh, project switch, or closing instance replaces the entire map.
        cachedProjects = snapshots; libraryMetadata = projected

    }
    private func viewCollectedResult(_ receipt: WorkflowController.CollectionReceipt) throws {
        let owners = projectOwners.filter { $0.manifest?.effectiveInstanceID == receipt.target.instanceID }
        guard owners.count == 1, let owner = owners.first, owner.canEditLibraryMetadata,
              let manifest = owner.manifest, let destination = receipt.viewDestination(in: manifest),
              let asset = manifest.assets.first(where: { $0.id == destination.assetID }),
              let destinationModel = [model, automaticQuickModel].first(where: { $0.projectSession === owner }) else {
            throw DIssue(workflowText(language, "quick.collect.reopen"), code: "quick.collect.reopen")
        }
        guard entry == .quick, let window = commandScope.window, window.isVisible else {
            throw DIssue(workflowText(language, "workflow.viewer.ownerUnavailable"), code: "workflow.viewer.ownerUnavailable")
        }
        destinationModel.viewers.library = metadata
        try destinationModel.viewers.open(.init(title: asset.name, subtitle: receipt.target.name, value: .asset(destination)),
            model: destinationModel, language: language, ownerWindow: window)
    }

    var quickSurface: some View {
        let owner = quick.store.rootURL.standardizedFileURL.path
        let installations: [String: ModelID] = quickModelIdentity.flatMap { identity in
            quickModel.projectSession.workflowInstallationID(for: identity).map { [identity: $0] }
        } ?? [:]
        return QuickGenerationView(quick: quick, model: quickModel,
                    selectedResults: Binding(get: { quickPreviewSelections[owner] ?? [:] },
                        set: { quickPreviewSelections[owner] = $0 }), onChooseModel: { openModelChoices(quick.category) },
                    onSettingsToCanvas: { draft in sendToCanvas { source in await settingsToCanvas(draft, from: source) } },
                    onResultToCanvas: continueOnCanvas,
                    onValueToCanvas: { value in sendToCanvas { source in await valueToCanvas(value, from: source) } },
                    onRecoverModel: { presentQuickModelSelection(expectedIdentity: quickModelIdentity, preservingConfiguration: true) },
                    onOpenLibrary: { openLibrary(.assets, forCanvas: false) },
                    onImportAsset: { beginLibraryImport(forCanvas: false) },
                    importTargetTitle: quickImportTitle,
            onAssetsChanged: { Task { await refreshLibrary(checkModels: false) } },
                    showTransferNotice: pictureVisit == ObjectIdentifier(quick) && !pictureSubmitted && pendingPicture == nil,
                    canvasIntent: navigationIntent, collectionProject: model.projectSession, independentQuick: quickModel === automaticQuickModel,
                    onViewCollected: viewCollectedResult,
                    onResolveSharedAsset: { projectID, instanceID in
                        try await store(for: projectID, instanceID: instanceID)
                    }, textWorkspaceActions: AnyView(singleTextActions))
                    .environment(\.workflowModelPreparation, library.nodePreparationPresentation)
                    .environment(\.workflowModelInstallations, installations)
                    .id(quick.store.rootURL.standardizedFileURL.path)
                    .disabled(quickOwnerIsChanging)
    }

    private func checkDemandReadiness(picker: Set<String>) async {
        let quickIDs = Set([quickModelIdentity].compactMap { $0 }.filter { !$0.isEmpty }).union(picker)
        let quickOwner = selectionModel.projectSession
        let canvasOwner = canvasModel.projectSession
        if quickOwner === canvasOwner {
            await quickOwner.checkExplicitModelReadiness(for: quickIDs.union(graphModelIdentities))
        } else {
            let canvasIDs = graphModelIdentities
            async let quickCheck: Void = quickOwner.checkExplicitModelReadiness(for: quickIDs)
            async let canvasCheck: Void = canvasOwner.checkExplicitModelReadiness(for: canvasIDs)
            _ = await (quickCheck, canvasCheck)
        }
    }
    /// Only an explicit model/settings selection changes the future chat configuration.
    private func applySelectedModelToChat() {
        guard quick.category == .text, let node = quick.draft?.node else { return }
        guard selectionModel.projectSession.supportsQuick(operationID: node.operationID, identity: node.parameters["modelID"]?.string ?? "", category: .text, conversation: true) else {
            // The selected legacy model has single-turn semantics. Show its real
            // surface rather than silently retaining a different chat model.
            captureChatReading()
            quick.selectTextPresentation(.single)
            return
        }
        guard quick.textPresentation == .chat, let chat else { return }
        do {
            let sessionID = try chat.state.selectedSessionID ?? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"))
            try chat.selectModelConfiguration(node, sessionID: sessionID)
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }

    func prepareQuickSelection(_ controller: QuickGenerationController, operation: String,
                                       identity: String, installation: ModelID?) throws -> @MainActor () -> Bool {
        if let pendingPicture, !matchesSource(pendingPicture) || pendingPicture.originals != controller.state.drafts {
            throw DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
        }
        if let pendingPicture, controller.category == .image {
            return try controller.prepareImageTransfer(pendingPicture.text, operationID: operation, modelID: identity, installation: installation)
        }
        return try controller.prepareModelSelection(operationID: operation, modelID: identity)
    }

    /// Temporary selection never writes the ordinary Quick draft or its navigation.
    func selectModel(operation: String, identity: String, chatOnly: Bool = false,
                             prepared: (@MainActor () -> Bool)? = nil) throws {
        try Task.checkCancellation()
        if usesTemporaryChat || chatOnly, let chat {
            guard selectionModel.projectSession.supportsQuick(operationID: operation, identity: identity, category: .text, conversation: true),
                  let node = ChatNewConversation.configuration(operation: operation, identity: identity, language: language) else {
                throw DIssue(code: "consistency.ownedIssue.e7")
            }
            try chat.selectModelConfiguration(node, sessionID: try chat.state.selectedSessionID ?? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation")))
            return
        }
        captureChatReading()
        if let pendingPicture, !matchesSource(pendingPicture) || pendingPicture.originals != quick.state.drafts {
            self.pendingPicture = nil
            throw DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
        }
        if let pendingPicture, quick.category == .image {
            let commit = try prepared ?? prepareQuickSelection(quick, operation: operation, identity: identity, installation: quickModel.projectSession.workflowSelection(operation: operation, manual: identity).installation)
            self.pendingPicture = nil
            let owner = quickModel.projectSession
            let installation = owner.workflowInstallationID(for: identity)
            let before = owner.workflowSelection(operation: operation, manual: identity).installation
            let token = UUID()
            pictureCheck = token
            Task { @MainActor in
                let ok = await owner.verifyPictureTarget(identity)
                guard pictureCheck == token else { return }
                pictureCheck = nil
                guard matchesSource(pendingPicture), !Task.isCancelled, quick.category == .image,
                      quickModel.projectSession === owner, owner.currentStore === quick.store,
                      owner.workflowInstallationID(for: identity) == installation else { return }
                let current = owner.workflowSelection(operation: operation, manual: identity)
                guard current.installation == before else { return }
                guard ok, current.blocker == nil, owner.supportsQuick(operationID: operation,
                      identity: identity, category: .image, conversation: false) else {
                    self.pendingPicture = pendingPicture
                    if !libraryVisible && !library.isPresented { openModelChoices(.image) }
                    return
                }
                guard commit() else {
                    issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
                    return
                }
            }
            return
        }
        guard prepared?() ?? quick.select(operationID: operation, modelID: identity) else {
            pendingPicture = nil
            throw DIssue(quick.error ?? t("targetChanged"), code: quick.errorCode ?? "refinement.shell.targetChanged",
                                arguments: quick.errorArguments)
        }
        if quick.category != .image { applySelectedModelToChat() }
    }
    private func useLibraryEntry(_ value: SharedLibraryBrowserEntry, category: QuickCategory?) {
        guard !quickOwnerIsChanging else { issueValue = DIssue(code: "refinement.shell.quickProjectChanging"); return }
        guard case .operation(let operation, let id) = value.selection,
              let id, WorkflowRegistry.standard.operation(operation)?.definition.modelKind != nil else { presentLibraryDestination(.info(value)); return }
        if let pending = pendingSettingsOperation, pending != operation {
            issueValue = DIssue("Incompatible task", code: "quick.incompatibleTask"); return
        }
        if let family = category,
           !selectionModel.projectSession.supportsQuick(operationID: operation, identity: id, category: family,
                conversation: family == .text && quick.textPresentation == .chat) { issueValue = DIssue("Incompatible task", code: "quick.incompatibleTask"); return }
        let owner = selectionModel.projectSession
        let readiness = owner.explicitModelReadiness[id] ?? .unknown
        let files = library.snapshot?.runnableResources(identity: id) ?? []
        // A click can precede the picker's first validation. If one exact video
        // installation is already bound, verify that one in place like a preset.
        let checkFirstSelection = category == .video && quick.category == .video && libraryVisible &&
            readiness == .unknown && files.count == 1 &&
            owner.workflowSelection(operation: operation, manual: id).installation == files.first?.record.id &&
            owner.workflowSelection(operation: operation, manual: id).blocker == nil
        if (readiness != .available && !checkFirstSelection) || files.count > 1 {
            // The catalog is an intent, not a committed selection. Keep the old
            // configuration/input intact until the exact installation is accepted.
            let store = owner.currentStore, controller = quick, draft = quick.draft
            let generation = controller.modelSelectionGeneration
            let sessionID = chat?.state.selectedSessionID, temporary = usesTemporaryChat, intent = navigationIntent
            let identity = quickModelIdentity, configuration = chat?.selectedSession?.configuration
            let transfer = pendingPicture
            presentLibraryDestination(.modelSelection {
                guard pendingPicture?.intent == transfer?.intent, transfer.map(matchesSource) ?? true,
                      !quickOwnerIsChanging, navigationIntent == intent,
                      selectionModel.projectSession === owner, owner.currentStore === store,
                      quick === controller, quick.draft == draft, controller.modelSelectionGeneration == generation,
                      chat?.state.selectedSessionID == sessionID, usesTemporaryChat == temporary,
                      quickModelIdentity == identity, chat?.selectedSession?.configuration == configuration else { issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return }
                presentQuickModelSelection(expectedIdentity: id, operation: operation)
            })
            returnToLibrary = false
        } else if pendingSettingsOperation != nil || checkFirstSelection {
            // A cached card can outlive its file or bookmark while the picker is open.
            let target = quick, draft = quick.draft, generation = quick.modelSelectionGeneration
            let intent = navigationIntent, token = UUID(), wasVisible = libraryVisible
            quickSelectionToken = token
            let before = owner.workflowSelection(operation: operation, manual: id)
            let selected = owner.workflowInstallationID(for: id)
            Task { @MainActor in
                let verified = await owner.verifyPictureTarget(id)
                guard !Task.isCancelled, quickSelectionToken == token, navigationIntent == intent,
                      libraryVisible == wasVisible, !quickOwnerIsChanging, quick === target, quickModel.projectSession === owner,
                      owner.currentStore === target.store, target.draft == draft,
                      target.modelSelectionGeneration == generation else { return }
                guard verified, before.blocker == nil, owner.workflowInstallationID(for: id) == selected,
                      owner.workflowSelection(operation: operation, manual: id) == before else {
                    issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
                }
                do { try selectModel(operation: operation, identity: id); navigate(to: .quick); libraryVisible = false }
                catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }
        } else {
            do { try selectModel(operation: operation, identity: id) }
            catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed"); return }
            navigate(to: .quick); libraryVisible = false
        }
    }
    func useNode(_ node: WorkflowNode) {
        let token = UUID()
        canvasTransferToken = token
        guard !quickOwnerIsChanging else { issueValue = DIssue(code: "refinement.shell.quickProjectChanging"); return }
        guard entry == .workflow, !canvasModel.projectSession.isChangingProject,
              quickModel.projectSession.currentStore === quick.store,
              let controller = canvasModel.projectSession.workflow,
              controller.graph?.nodes.contains(node) == true else {
            issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
            return
        }
        // Connected values are not silently guessed from stale history; the graph is untouched.
        guard controller.graph?.connections.contains(where: { $0.targetNode == node.id }) != true else {
            issueValue = DIssue(code: "refinement.shell.connectedInput"); return
        }
        if let id = node.parameters["modelID"]?.string, !id.isEmpty {
            guard WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id) else {
                issueValue = DIssue("Model does not match operation.", code: "workflow.node.prepare.identityMismatch")
                return
            }
            applyNodeSettings(node, verified: [:])
            return
        }
        guard node.parameters["modelID"] == nil || node.parameters["modelID"] == .text(""),
              QuickCategory.category(for: node.operationID) != nil else {
            issueValue = DIssue("Model does not match operation.", code: "workflow.node.prepare.identityMismatch")
            return
        }
        guard let scope = controller.canvasInsertionTarget() else {
            issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
            return
        }
        let target = quick, owner = quickModel.projectSession, intent = navigationIntent
        let generation = target.modelSelectionGeneration, draft = target.draft
        func current() -> Bool {
            !Task.isCancelled && canvasTransferToken == token && entry == .workflow && navigationIntent == intent &&
                !canvasModel.projectSession.isChangingProject && canvasModel.projectSession.workflow === controller &&
                controller.isCurrent(scope) && controller.graph?.nodes.contains(node) == true &&
                controller.graph?.connections.contains(where: { $0.targetNode == node.id }) == false &&
                !quickOwnerIsChanging && quick === target && quickModel.projectSession === owner &&
                owner.currentStore === target.store && target.modelSelectionGeneration == generation && target.draft == draft
        }
        Task { @MainActor in
            guard let verified = await owner.verifiedQuickInstallations(for: node, isCurrent: current),
                  current() else { return }
            applyNodeSettings(node, verified: verified)
        }
    }
    private func applyNodeSettings(_ node: WorkflowNode, verified: [String: ModelID]) {
        guard quick.useSettings(node, verifiedInstallations: verified) else {
            issueValue = DIssue(quick.error ?? t("targetChanged"), code: quick.errorCode ?? "refinement.shell.targetChanged",
                                       arguments: quick.errorArguments)
            return
        }
        navigate(to: .quick)
    }
    func store(for projectID: UUID, instanceID: UUID? = nil) async throws -> ProjectStore {
        var candidates: [(ProjectStore, ProjectManifest)] = [(automaticQuick.store, await automaticQuick.store.snapshot())]
        if let current = model.projectSession.currentStore, current !== automaticQuick.store {
            candidates.append((current, await current.snapshot()))
        }
        guard let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: projectID,
            instanceID: instanceID, projects: candidates.map { $0.1 }),
            let found = candidates.first(where: { $0.1.effectiveInstanceID == resolved }) else {
            throw DIssue(instanceID == nil ? "Legacy drop has no instance identity." : "The owning project instance has closed.", code: instanceID == nil ? "library.failure.legacyDropInstance" : "library.failure.instanceClosed")
        }
        return found.0
    }
    private func assetIdentity(_ selection: SharedLibraryBrowserSelection) -> (UUID, UUID?, UUID)? {
        switch selection {
        case .asset(let projectID, let assetID): return (projectID, nil, assetID)
        case .assetInstance(let projectID, let instanceID, let assetID): return (projectID, instanceID, assetID)
        default: return nil
        }
    }
    func previewLibraryEntry(_ value: SharedLibraryBrowserEntry, allowPin:Bool=false) async {
        guard let previewWindow = commandScope.window, previewWindow.isKeyWindow else { return }
        if let runtime=value.runtimeValue {
            guard let controller=canvasModel.projectSession.workflow,runtime.isCurrent(in:controller) else { issueValue = DIssue(t("runtimeUnavailable"), code: "refinement.shell.runtimeUnavailable");return }
            do { canvasModel.viewers.library=metadata;try canvasModel.viewers.open(.init(title:value.item.title,subtitle:value.item.detail,value:runtime.value,call:runtime.call,port:runtime.port,usesCallTitle: true,runtimeSource:runtime.source),model:canvasModel,language:language,ownerWindow:previewWindow) }
            catch { issueValue = error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            return
        }
        let request = UUID(); previewNavigationRequest = request
        let intent = navigationIntent
        failedAssetRoute = nil
        guard let identity = assetIdentity(value.selection) else { presentLibraryDestination(.info(value)); return }
        let owners = projectOwners.filter {
            $0.manifest?.id == identity.0 && (identity.1 == nil || $0.manifest?.effectiveInstanceID == identity.1)
        }
        guard Set(owners.compactMap { $0.manifest?.effectiveInstanceID }).count == 1,
              let owner = owners.first, let source = owner.currentStore else {
            issueValue = DIssue("Source instance unavailable or ambiguous.", code: "library.failure.instanceAmbiguous"); return
        }
        let epoch = owner.navigationEpoch
        @MainActor func current() -> Bool {
            !Task.isCancelled && navigationIntent == intent && previewNavigationRequest == request &&
                owner.currentStore === source && owner.navigationEpoch == epoch && owner.canEditLibraryMetadata
        }
        do {
            guard current() else { return }
            let content = try await source.readOnlyAsset(id: identity.2, reference: value.metadataSnapshot?.record?.reference)
            guard current(), content.token.projectID == identity.0,
                  identity.1 == nil || content.token.instanceID == identity.1 else { return }
            guard let owningModel = [model,automaticQuickModel].first(where: { $0.projectSession === owner }) else { return }
            owningModel.viewers.library = metadata
            try owningModel.viewers.open(.init(title:value.item.title, subtitle:value.item.detail, resource:content.token), model:owningModel, language:language, ownerWindow:previewWindow)
        } catch {
            guard current() else { return }
            let snapshot = await source.snapshot()
            guard current() else { return }
            if snapshot.assets.contains(where: { $0.id == identity.2 }) {
                failedAssetRoute = .init(store: source, instanceID: snapshot.effectiveInstanceID, assetID: identity.2)
            }
            issueValue = error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
    private func readLibraryPreview(_ value: SharedLibraryBrowserEntry) async throws -> ProjectReadOnlyContent {
        if let runtime = value.runtimeValue {
            guard let controller = canvasModel.projectSession.workflow, runtime.isCurrent(in: controller),
                  let reference = runtime.reference else { throw DIssue(t("noRuntimeFile"), code: "refinement.shell.noRuntimeFile") }
            let source = try await store(for: runtime.projectID, instanceID: runtime.instanceID)
            let result = try await source.readOnlyAsset(id: reference.assetID, reference: reference)
            guard runtime.isCurrent(in: controller), canvasModel.projectSession.workflow === controller else { throw DIssue(t("resultChanged"), code: "refinement.shell.resultChanged") }
            try Task.checkCancellation(); return result
        }
        guard let identity = assetIdentity(value.selection) else { throw DIssue(t("noFilePreview"), code: "refinement.shell.noFilePreview") }
        let source = try await store(for: identity.0, instanceID: identity.1)
        let result = try await source.readOnlyAsset(id: identity.2, reference: value.metadataSnapshot?.record?.reference)
        _ = try await store(for: result.token.projectID, instanceID: result.token.instanceID)
        try Task.checkCancellation()
        return result
    }
    private func exportLibraryAsset(_ value: SharedLibraryBrowserEntry, isCurrent: @escaping () -> Bool) async {
        let intent = navigationIntent, owner = displayedOwner, epoch = displayedOwner.projectSession.navigationEpoch
        do {
            guard isCurrent() else { throw DIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            let content = try await readLibraryPreview(value)
            let source = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            guard isCurrent(), navigationIntent == intent, displayedOwner === owner, owner.projectSession.navigationEpoch == epoch else { throw DIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            let panel = NSSavePanel(); panel.title = systemMenuText(language, "export")
            panel.nameFieldStringValue = content.metadata.asset.name
            if let type = UTType(mimeType: content.token.mediaType), let suffix = type.preferredFilenameExtension {
                panel.allowedContentTypes = [type]; panel.nameFieldStringValue = suggestedExternalCopyName(content.metadata.asset.name, suffix: suffix)
            }
            guard await panel.begin() == .OK, let destination = panel.url else { return }
            guard isCurrent(), navigationIntent == intent, displayedOwner === owner, owner.projectSession.navigationEpoch == epoch else { throw DIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            _ = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            try await source.exportReadOnlyCopy(content.token, to: destination)
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func openExternalLibraryCopy(_ value: SharedLibraryBrowserEntry) async {
        do {
            let content = try await readLibraryPreview(value)
            let source = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            let extensions = ["text/plain":"txt", "text/markdown":"md", "image/png":"png", "image/jpeg":"jpg",
                "video/mp4":"mp4", "audio/wav":"wav", "audio/x-caf":"caf", "application/pdf":"pdf",
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document":"docx"]
            guard let suffix = extensions[content.token.mediaType] else {
                throw DIssue(t("externalUnsupported"), code: "refinement.shell.externalUnsupported")
            }
            let panel = NSSavePanel(); panel.title = workspaceText(language, "externalCopy")
            panel.nameFieldStringValue = suggestedExternalCopyName(content.metadata.asset.name, suffix: suffix)
            if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
            guard await panel.begin() == .OK, let destination = panel.url else { return }
            _ = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            try await source.exportReadOnlyCopy(content.token, to: destination)
            guard NSWorkspace.shared.open(destination) else {
                issueValue = DIssue("The independent copy was saved, but NSWorkspace could not open it: " + destination.path,
                    code: "refinement.shell.externalCopyOpenFailed")
                issueArguments = ["path": destination.path]
                return
            }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func showAssetLocation(_ value: SharedLibraryBrowserEntry) async {
        guard let identity = assetIdentity(value.selection) else { return }
        do {
            var active = [(ProjectStore, ProjectManifest)]()
            if let current = automaticQuickModel.projectSession.currentStore {
                active.append((current, await current.snapshot()))
            }
            if let current = model.projectSession.currentStore,
               !active.contains(where: { $0.0 === current }) {
                active.append((current, await current.snapshot()))
            }
            guard let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: identity.0,
                    instanceID: identity.1, projects: active.map { $0.1 }),
                  let source = active.first(where: { $0.1.effectiveInstanceID == resolved })?.0 else {
                throw DIssue(code: "consistency.ownedIssue.e8")
            }
            let snapshot = await source.snapshot()
            guard snapshot.id == identity.0,
                  snapshot.assets.contains(where: { $0.id == identity.2 }),
                  (automaticQuickModel.projectSession.currentStore === source &&
                   automaticQuickModel.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID) ||
                  (model.projectSession.currentStore === source &&
                   model.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID) else {
                throw DIssue(code: "consistency.ownedIssue.e8")
            }
            let route = FilesRoute(store: source, instanceID: snapshot.effectiveInstanceID, assetID: identity.2)
            if libraryVisible {
                returnToLibrary = true; pendingFilesRoute = route; libraryVisible = false
            } else { filesRoute = route }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func prepareModel(_ value: SharedLibraryBrowserEntry) {
        guard case .operation(let id, let modelID) = value.selection, let kind = WorkflowRegistry.standard.operation(id)?.definition.modelKind else { presentLibraryDestination(.info(value)); return }
        if let modelID, let catalog = ModelLibraryModel.nodeDownloadEntry(operationID: id, identity: modelID, catalog: library.catalog) {
            let owner = selectionModel.projectSession, controller = quick, store = selectionModel.projectSession.currentStore
            let draft = controller.draft, temporary = usesTemporaryChat, selectedChatID = chat?.state.selectedSessionID
            let generation = controller.modelSelectionGeneration
            let currentMessage = chat?.selectedSession?.draft
            let configuration = chat?.selectedSession?.configuration, intent = navigationIntent, sourceEntry = entry
            let identity = quickModelIdentity, presentation = controller.textPresentation, category = controller.category
            let selectedOperation = category == .text && presentation == .chat ? configuration?.operationID ?? draft?.node.operationID : draft?.node.operationID
            let conversation = category == .text && presentation == .chat
            let picture = category == .image ? pendingPicture : nil
            let matchesDraft = selectedOperation == id && identity == modelID
            let canReturn = sourceEntry == .quick && !temporary && !controller.isRunning &&
                (pendingSettingsOperation == nil || pendingSettingsOperation == id) &&
                owner.supportsQuick(operationID: id, identity: modelID, category: category, conversation: conversation)
            let attachments = chat?.selectedSession?.attachments
            let pendingSpeech = chat?.selectedSession?.pendingSpeechDraft
            let title = workspaceDisplayName(selectionModel) + " · " +
                (conversation ? chat?.selectedSession?.title ?? CommonText.chat.text(language)
                              : workflowText(language, "quick.category.\(category.rawValue)"))
            let isCurrent: @MainActor () -> Bool = {
                !quickOwnerIsChanging && !temporaryChatChanging && selectionModel.projectSession === owner && owner.currentStore === store && quick === controller
                    && controller.modelSelectionGeneration == generation
                    && (picture.map(matchesSource) ?? true)
                    && temporary == usesTemporaryChat && controller.draft == draft && quickModelIdentity == identity
                    && chat?.selectedSession?.draft == currentMessage
                    && chat?.selectedSession?.attachments == attachments && chat?.selectedSession?.pendingSpeechDraft == pendingSpeech
                    && !controller.isRunning && (!conversation || chat?.isBusy != true)
                    && chat?.state.selectedSessionID == selectedChatID && chat?.selectedSession?.configuration == configuration
                    && navigationIntent == intent && entry == sourceEntry && controller.textPresentation == presentation && controller.category == category
            }
            presentLibraryDestination(.modelSelection {
                if canReturn {
                    Task {
                        guard !Task.isCancelled, isCurrent() else { return }
                        await library.requestNodeAcquisition(operationID: id, identity: modelID, title: title, isCurrent: isCurrent) { installation, authorized in
                            guard authorized(), isCurrent() else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                            var commit: (@MainActor () -> Bool)?
                            _ = try await owner.selectWorkflowInstallation(id: installation) { choice in
                                guard authorized(), isCurrent(), choice.id == modelID, choice.kind == kind else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                                if let picture {
                                    commit = try controller.prepareImageTransfer(picture.text, operationID: id, modelID: modelID, installation: installation)
                                } else if !matchesDraft, !conversation {
                                    commit = try prepareQuickSelection(controller, operation: id, identity: modelID, installation: installation)
                                }
                            }
                            guard !Task.isCancelled, authorized(), isCurrent(), owner.workflowInstallationID(for: modelID) == installation else {
                                throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                            }
                            // Explicit return is allowed to choose a new model, never to submit.
                            // Reconnecting the same variant must preserve the current parameters.
                            if picture != nil {
                                guard commit?() == true else { throw DIssue(t("targetChanged"), code: "refinement.shell.targetChanged") }
                                pendingPicture = nil
                            } else if !matchesDraft { try selectModel(operation: id, identity: modelID, chatOnly: conversation, prepared: commit) }
                            else if category == .image, pendingPicture != nil { applyPicturePrompt() }
                            returnToLibrary = false
                        }
                    }
                } else { library.requestAcquisition(catalogIDs: [catalog.id]) }
            })
            return
        }
        // Compatibility configurations use the same owner-checked picker as
        // ordinary model selection. A file panel must not bind into a later chat.
        let owner = selectionModel.projectSession, store = selectionModel.projectSession.currentStore, controller = quick
        let draft = controller.draft, session = chat?.state.selectedSessionID, configuration = chat?.selectedSession?.configuration
        let generation = controller.modelSelectionGeneration
        let identity = quickModelIdentity, temporary = usesTemporaryChat, intent = navigationIntent, sourceEntry = entry
        let category = controller.category, presentation = controller.textPresentation
        let recoverCurrent = modelID != nil && modelID == identity
        presentLibraryDestination(.modelSelection {
            guard !quickOwnerIsChanging, !temporaryChatChanging, selectionModel.projectSession === owner,
                  owner.currentStore === store, quick === controller, controller.draft == draft,
                  controller.modelSelectionGeneration == generation,
                  chat?.state.selectedSessionID == session, chat?.selectedSession?.configuration == configuration,
                  quickModelIdentity == identity, usesTemporaryChat == temporary, navigationIntent == intent,
                  entry == sourceEntry, controller.category == category, controller.textPresentation == presentation else {
                issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
            }
            presentQuickModelSelection(expectedIdentity: modelID, preservingConfiguration: recoverCurrent)
        })
    }

    /// Capture at the command boundary, before any file-panel suspension.
    func beginLibraryImport(forCanvas: Bool) {
        guard let command = captureLibraryImport(forCanvas: forCanvas) else { return }
        Task { @MainActor in
            do { _ = try await command.perform(choose: { await NativeAssetImportPanel.choose(language: language) }) }
            catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }
    private func captureLibraryImport(forCanvas: Bool) -> WorkbenchAssetImportCommand? {
        let owner = forCanvas ? canvasModel : quickModel
        let session = owner.projectSession, epoch = owner.projectSession.navigationEpoch
        let store = session.currentStore, instance = owner.manifest?.effectiveInstanceID
        let controller = forCanvas ? session.workflow : nil
        let originalQuick = quick
        guard let store, instance != nil, !owner.isChangingProject,
              !forCanvas || controller?.canEditCanvas == true else { return nil }
        let current: @MainActor () -> Bool = {
            let displayed = forCanvas ? canvasModel : quickModel
            return (entry == .workflow) == forCanvas && displayed === owner && session.currentStore === store
                && owner.manifest?.effectiveInstanceID == instance && session.navigationEpoch == epoch && !owner.isChangingProject
                && (forCanvas ? session.workflow === controller && controller?.canEditCanvas == true : quick === originalQuick)
        }
        let edit = originalQuick.modelSelectionGeneration, intent = navigationIntent, shown = libraryVisible
        return WorkbenchAssetImportCommand(store: store, controller: controller,
            staleMessage: layoutText(language, "staleImport"), staleCode: "layoutInteraction.staleImport", isCurrent: current,
            didImport: { await refreshLibrary(checkModels: false) }, inspectRecipe: { recipe in
                let usable = {
                    current() && libraryVisible == shown && !quickOwnerIsChanging && quick === originalQuick && quick.store === store &&
                    quick.modelSelectionGeneration == edit && navigationIntent == intent
                }
                guard usable() else { return }
                PNGRecipeOffer.confirm(recipe, language: language) {
                    guard usable(), try originalQuick.importRecipe(recipe) else { return false }
                    libraryVisible = false
                    navigate(to: .quick)
                    return true
                }
            })
    }

    private func beginAddingLibraryEntry(_ value: SharedLibraryBrowserEntry, at point: CGPoint) {
        let owner = canvasModel.projectSession
        let intent = navigationIntent, wasLibraryVisible = libraryVisible
        guard let controller = owner.workflow else {
            // Opening is presentation only. A second explicit Add captures the now visible target.
            Task { await owner.openWorkflow(); if canvasModel.projectSession === owner, navigationIntent == intent, libraryVisible == wasLibraryVisible { navigate(to: .workflow) } }
            issueValue = DIssue(t("openWorkflowBeforeAdd"), code: "refinement.shell.openWorkflowBeforeAdd")
            return
        }
        guard let scope = controller.canvasInsertionTarget() else { return }
        Task { await addLibraryEntry(value, at: point, owner: owner, controller: controller, scope: scope, navigationIntent: intent, wasLibraryVisible: wasLibraryVisible) }
    }
    private func addLibraryEntry(_ value: SharedLibraryBrowserEntry, at point: CGPoint,
                                 owner: ProjectSession, controller: WorkflowController, scope: WorkflowCanvasInsertionTarget, navigationIntent intent: UUID, wasLibraryVisible: Bool) async {
        guard canvasModel.projectSession === owner, owner.workflow === controller, controller.isCurrent(scope) else { return }
        do {
            if let source = value.collectionSource, let libraryOwner = controller.assetLibraryOwner {
                try libraryTagValidation(value)()
                try await controller.insertLibrarySources([source], owner: libraryOwner, target: scope, x: point.x, y: point.y)
                if canvasModel.projectSession === owner, owner.workflow === controller, navigationIntent == intent, libraryVisible == wasLibraryVisible { libraryVisible = false; navigate(to: .workflow) }
                return
            }
            switch value.selection {
            case .operation(let id, let modelID): controller.addNode(operationID: id, modelID: modelID, x: point.x, y: point.y)
            case .tool(let reference):
                guard let tool = controller.tools.first(where: { $0.id == reference.id && $0.version == reference.version && (try? WorkflowPlanCompiler.digest($0)) == reference.digest }) else { throw DIssue(code: "consistency.ownedIssue.e12") }
                controller.addTool(tool, x: point.x, y: point.y)
            case .asset, .assetInstance:
                guard let identity = assetIdentity(value.selection) else { throw DIssue(code: "consistency.ownedIssue.e13") }
                let source = try await store(for: identity.0, instanceID: identity.1)
                let ref = try await source.pinWorkflowAsset(identity.2)
                let copied = try await copiedReference(ref, from: source, to: controller.services.store)
                guard canvasModel.projectSession === owner, owner.workflow === controller else { throw DIssue(code: "consistency.ownedIssue.e14") }
                try await controller.insertQuickResult(copied, target: scope, x: point.x, y: point.y)
            case .unavailable(let reason): throw DIssue(reason, code: "baseline02.library.ready.unavailable")
            }
            try await controller.saveExplicitEdits()
            if canvasModel.projectSession === owner, owner.workflow === controller, navigationIntent == intent, libraryVisible == wasLibraryVisible { libraryVisible = false; navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
    }
    private func copiedReference(_ reference: WorkflowAssetReference, from source: ProjectStore, to destination: ProjectStore) async throws -> WorkflowAssetReference {
        if destination === source { return reference }
        return try await destination.copyWorkflowAsset(reference, from: source)
    }
    private func copiedDatum(_ value: WorkflowDatum, from source: ProjectStore, to destination: ProjectStore) async throws -> WorkflowDatum {
        try value.validate()
        var copies: [WorkflowAssetReference: WorkflowAssetReference] = [:]
        for ref in value.assetReferences where copies[ref] == nil {
            copies[ref] = try await copiedReference(ref, from: source, to: destination)
        }
        func replace(_ datum: WorkflowDatum) throws -> WorkflowDatum {
            switch datum {
            case .asset(let ref):
                guard let copy = copies[ref] else { throw DIssue(code: "consistency.ownedIssue.e15") }
                return .asset(copy)
            case .record(let schema, let fields): return .record(schema: schema, fields: try fields.mapValues(replace))
            case .list(let element, let items): return .list(element: element, items: try items.map { .init(id: $0.id, value: try replace($0.value)) })
            case .result(var result): result.value = try result.value.map(replace); return .result(result)
            default: return datum
            }
        }
        return try replace(value)
    }
    func acceptSharedAssetDrop(_ projectID: UUID, _ instanceID: UUID?, _ assetID: UUID,
                                       _ point: CGPoint, _ target: WorkflowCanvasInsertionTarget) -> Bool {
        guard let controller = canvasModel.projectSession.workflow, controller.isCurrent(target),
              let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: projectID,
                  instanceID: instanceID, projects: projects),
              projects.contains(where: { $0.effectiveInstanceID == resolved && $0.assets.contains(where: { $0.id == assetID }) }) else { return false }
        let owner = canvasModel.projectSession
        Task {
            do {
                let source = try await store(for: projectID, instanceID: resolved)
                let ref = try await source.pinWorkflowAsset(assetID)
                let copied = try await copiedReference(ref, from: source, to: controller.services.store)
                guard owner.workflow === controller, controller.isCurrent(target) else { throw DIssue(code: "consistency.ownedIssue.e16") }
                try await controller.insertQuickResult(copied, target: target, x: point.x, y: point.y)
            } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
        return true
    }
    private func sendToCanvas(_ perform: @escaping @MainActor (ProjectStore) async -> Void) {
        let target = canvasModel, intent = navigationIntent, source = quick.store
        guard let destination = target.projectSession.currentStore else { return }
        Task { @MainActor in
            guard !Task.isCancelled, canvasModel === target, navigationIntent == intent,
                  quick.store === source, target.projectSession.currentStore === destination else { return }
            await perform(source)
        }
    }
    private func settingsToCanvas(_ draft: QuickDraft, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent
        guard let destination = target.projectSession.currentStore, quick.store === source else { return }
        await target.projectSession.openWorkflow()
        guard canvasModel === target, navigationIntent == intent, target.projectSession.currentStore === destination,
              quick.store === source, let controller = target.projectSession.workflow, controller.services.store === destination else { return }
        guard let scope = controller.canvasInsertionTarget() else { issueValue = DIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return }
        do {
            var copy = draft
            for (port, value) in copy.inputs {
                guard let datum = value.datum else { throw DIssue(code: "consistency.ownedIssue.e17") }
                copy.inputs[port] = .data(try await copiedDatum(datum, from: source, to: controller.services.store))
            }
            guard canvasModel === target, navigationIntent == intent, quick.store === source, target.projectSession.workflow === controller else { throw DIssue(code: "consistency.ownedIssue.e18") }
            try await controller.insertQuickSettings(copy, target: scope)
            if navigationIntent == intent, canvasModel === target, target.projectSession.workflow === controller { navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    // Chat excerpts have no Quick run. Collect them before using the common
    // handoff, including temporary excerpts already retained by explicit action.
    func resultToCanvas(_ ref: WorkflowAssetReference, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent, original = chat, session = chat?.selectedSession?.id
        let owner = target.projectSession
        guard let destination = owner.currentStore, let manifest = owner.manifest,
              quick.store === source || (usesTemporaryChat && automaticQuickModel.projectSession.currentStore === source) else { return }
        func current() -> Bool {
            !Task.isCancelled && entry == .quick && quick.category == .text && quick.textPresentation == .chat &&
                canvasModel === target && navigationIntent == intent &&
                chat === original && chat?.selectedSession?.id == session &&
                owner.currentStore === destination && owner.canEditLibraryMetadata &&
                (quick.store === source || (usesTemporaryChat && automaticQuickModel.projectSession.currentStore === source))
        }
        guard current() else { return }
        // Start owning the transfer before the first suspension. Switching
        // away and back during collection must also invalidate this action.
        chatCanvasTransfer?.cancel()
        let transfer = Task { @MainActor in
            guard current() else { return }
            let origin = await source.snapshot()
            guard current() else { return }
            await owner.openWorkflow()
            guard current() else { return }
            guard let controller = owner.workflow else { issueValue = owner.workflowOpenIssue; return }
            if controller.assetCollection == nil { await controller.initializeAssetCollection() }
            guard current(), controller === owner.workflow, !controller.isRunning else { return }
            let receipt = await controller.collectResult(.init(instanceID: manifest.effectiveInstanceID, name: manifest.name,
                sourceInstanceID: origin.effectiveInstanceID, source: ref), from: source, isCurrent: current)
            guard current() else { return }
            switch receipt {
            case .saved(_, let saved, _):
                await continueOnCanvas(.init(reference: saved, source: source, controller: controller,
                                             current: current, dismiss: {}))
            case .failed(_, let issue, _): issueValue = issue
            case .cancelled: break
            }
        }
        chatCanvasTransfer = transfer
        await withTaskCancellationHandler { await transfer.value } onCancel: { transfer.cancel() }
        if chatCanvasTransfer == transfer { chatCanvasTransfer = nil }
    }

    private func continueOnCanvas(_ request: QuickCanvasRequest) async {
        let c = request.controller, intent = navigationIntent
        func current() -> Bool {
            request.current() && entry == .quick && navigationIntent == intent && !Task.isCancelled &&
                canvasModel.projectSession.workflow === c && !c.isRunning
        }
        guard current() else { return }
        guard let scope = c.canvasInsertionTarget() else {
            issueValue = DIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return
        }
        let old = Set(c.graphs.map(\.id))
        var fallback: QuickCanvasResult?
        do {
            let result = try await QuickCanvasResult.insert(create: {
                try await c.addCollectedQuickWorkflow(for: request.reference, from: request.source,
                                                       target: scope, isCurrent: current)
            }, insertAsset: { reason in
                guard current(), c.isCurrent(scope) else { throw QuickRecipeFailure.targetChanged }
                fallback = reason
                try await c.insertQuickResult(request.reference, target: scope)
            })
            guard current(), let graph = c.graph else { return }
            if case .recipe(let id) = result, id != graph.id { return }
            if fallback != nil && c.selectedNode?.assetReference != request.reference { return }
            request.dismiss()
            navigate(to: .workflow)
            showContinuation(c, graph: graph.id, result: result, node: fallback == nil ? nil : c.selectedNodeID)
        } catch is CancellationError { return }
        catch QuickRecipeFailure.targetChanged { return }
        catch {
            guard current() else { return }
            let failure = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            guard c.hasSaveFailure, let graph = c.graph,
                  fallback == nil ? !old.contains(graph.id) : c.selectedNode?.assetReference == request.reference else {
                issueValue = failure; return
            }
            request.dismiss()
            navigate(to: .workflow)
            showContinuation(c, graph: graph.id, result: fallback ?? .recipe(graph.id),
                             node: fallback == nil ? nil : c.selectedNodeID, failure: failure)
        }
    }

    private func showContinuation(_ c: WorkflowController, graph: UUID, result: QuickCanvasResult,
                                  node: UUID?, failure: DIssue? = nil) {
        recipeNotice = .init(owner: ObjectIdentifier(c), graph: graph, result: result, node: node, failure: failure, action: {
            guard entry == .workflow, canvasModel.projectSession.workflow === c,
                  let value = c.graph, value.id == graph, !c.isRunning, !c.isSaving else { return }
            if failure != nil {
                Task { @MainActor in
                    guard canvasModel.projectSession.workflow === c, c.graph?.id == graph, !c.isSaving, !c.isRunning else { return }
                    let nextError: DIssue?
                    do { try await c.saveExplicitEdits(); nextError = nil }
                    catch { nextError = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
                    guard entry == .workflow, canvasModel.projectSession.workflow === c, c.graph?.id == graph else { return }
                    showContinuation(c, graph: graph, result: result, node: node, failure: nextError)
                }
            } else if let node, value.nodes.contains(where: { $0.id == node }), let scope = c.canvasInsertionTarget() {
                let center = WorkflowGraphGeometry(graph: value).rawPosition(node)
                nextInsertion = (scope, CGPoint(x: center.x + WorkflowCanvasLayoutPolicy.nodeWidth + 40, y: center.y))
                recipeNotice = nil
                openLibrary(.nodes, forCanvas: true)
            }
        }, close: { recipeNotice = nil })
    }
    func valueToCanvas(_ value: WorkflowDatum, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent
        guard let destination = target.projectSession.currentStore, quick.store === source else { return }
        await target.projectSession.openWorkflow()
        guard !Task.isCancelled else { return }
        guard canvasModel === target, navigationIntent == intent, target.projectSession.currentStore === destination,
              quick.store === source, let controller = target.projectSession.workflow, controller.services.store === destination else { return }
        guard let scope = controller.canvasInsertionTarget() else { issueValue = DIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return }
        do {
            try Task.checkCancellation()
            let copy = try await copiedDatum(value, from: source, to: controller.services.store)
            try Task.checkCancellation()
            guard canvasModel === target, navigationIntent == intent, quick.store === source, target.projectSession.workflow === controller else { throw DIssue(code: "consistency.ownedIssue.e14") }
            try await controller.insertQuickValue(copy, target: scope)
            try Task.checkCancellation()
            if navigationIntent == intent, canvasModel === target, target.projectSession.workflow === controller { navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
}
