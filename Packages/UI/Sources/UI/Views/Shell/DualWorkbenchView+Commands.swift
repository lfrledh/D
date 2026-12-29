import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

extension DualWorkbenchView {
    func textWorkspaceMenu(importConversation: WorkbenchGenerationCommand? = nil) -> some View {
        let owner = quick
        let destination = automaticQuickModel.temporaryChatModel ?? quickModel
        let target = destination.projectSession.chat
        let presentation = owner.textPresentation
        let temporary = automaticQuickModel.temporaryChatModel
        let sessionID = target?.state.selectedSessionID
        let current = {
            entry == .quick && quick === owner && owner.category == .text && owner.textPresentation == presentation
                && (automaticQuickModel.temporaryChatModel ?? quickModel) === destination
                && destination.projectSession.chat === target && target?.state.selectedSessionID == sessionID
                && !quickOwnerIsChanging && !temporaryChatChanging && !destination.projectSession.isChangingProject
                && target?.isDiscarding != true
        }
        let unavailable = temporaryChatChanging || quickOwnerIsChanging || destination.projectSession.isChangingProject || target?.isDiscarding == true
        return WorkbenchMenu {
            quickTextWorkspaceRows(presentation: presentation, temporary: temporary != nil,
                language: language, enabled: !unavailable, current: current, importConversation: importConversation,
                temporaryAction: changeTemporaryChat, switchAction: {
                    captureChatReading(); owner.selectTextPresentation(presentation == .chat ? .single : .chat)
                })
        } label: {
            Image(systemName: "ellipsis").frame(width: 28, height: 28)
        }.buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Height.control, panel: false))
            .accessibilityLabel(workflowText(language, "quick.textWorkspace.more"))
            .accessibilityIdentifier("quick-text-internal-menu")
            .help(unavailable ? workflowText(language, "quick.textWorkspace.unavailable") : workflowText(language, "quick.textWorkspace.more"))
            .environment(\.workbenchMenuContext, "text:\(ObjectIdentifier(owner)):\(ObjectIdentifier(destination)):\(presentation):\(sessionID)")
    }
    var singleTextActions: some View {
        let owner = quick
        // A temporary owner survives a visit to single generation. New conversation
        // must be created in the owner that will actually be visible on return.
        let destination = automaticQuickModel.temporaryChatModel ?? quickModel
        let target = destination.projectSession.chat
        return HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            Button(CommonText.newConversation.text(language), systemImage: "square.and.pencil") {
                guard entry == .quick, quick === owner, owner.category == .text, owner.textPresentation == .single,
                      (automaticQuickModel.temporaryChatModel ?? quickModel) === destination,
                      destination.projectSession.chat === target, let target,
                      !quickOwnerIsChanging, !temporaryChatChanging, !destination.projectSession.isChangingProject,
                      target.isLoaded, !target.isDiscarding, target.saveIssue == nil else { return }
                do {
                    try ChatNewConversation.create(in: target, title: workflowText(language, "quick.textWorkspace.newConversation"), language: language)
                    owner.selectTextPresentation(.chat)
                } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }.labelStyle(.iconOnly)
                .buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Height.control, panel: false))
                .disabled(target == nil || target?.saveIssue != nil || target?.isLoaded != true || target?.isDiscarding == true || destination.projectSession.isChangingProject || temporaryChatChanging || quickOwnerIsChanging)
                .help(target?.saveIssue.map { ChatErrorText.display($0, code: target?.saveIssueCode, arguments: target?.saveIssueArguments ?? [:], language: language) } ?? (target?.isLoaded != true ? (target?.error.map { ChatErrorText.display($0, code: target?.errorCode, arguments: target?.errorArguments ?? [:], language: language) } ?? workflowText(language, "chat.loading")) : (quickOwnerIsChanging || temporaryChatChanging || destination.projectSession.isChangingProject || target?.isDiscarding == true) ? workflowText(language, "quick.textWorkspace.unavailable") : CommonText.newConversation.text(language)))
                .accessibilityIdentifier("single-text-new-conversation")
            textWorkspaceMenu()
        }
    }

    var saveCommand: WorkbenchGenerationCommand {
        let source = entry
        let destination = source == .workflow ? canvasModel : model
        let session = destination.projectSession
        let title = consistencyText(language, "FLOW-SAVE")
        guard let instance = destination.manifest?.effectiveInstanceID, let store = session.currentStore else {
            return .init(title: title, isEnabled: false) {}
        }
        let opening = session.workflowOpeningID, intent = navigationIntent
        let controller = session.workflow
        let enabled = canPresentSettings && controller?.readOnlyReason == nil &&
            controller?.isSaving != true && session.canEditLibraryMetadata
        return .init(title: title, isEnabled: enabled) {
            @MainActor func current() -> Bool {
                entry == source && (entry == .workflow ? canvasModel : model) === destination &&
                    destination.manifest?.effectiveInstanceID == instance && session.currentStore === store &&
                    session.workflowOpeningID == opening && navigationIntent == intent &&
                    session.canEditLibraryMetadata
            }
            guard enabled, commandScope.permitsCommands, current(), canPresentSettings,
                  session.workflow === controller else { return }
            savedTicket = nil
            Task { @MainActor in
                guard current(), session.workflow === controller else { return }
                // Only explicitly project-owned drafts belong to this save.
                if entry == .quick, displayedOwner === model {
                    do {
                        if quick.category == .text, quick.textPresentation == .chat, let chat {
                            try await chat.flush()
                            guard chat.saveIssue == nil, chat.pendingSaveAttemptID == nil,
                                  chat.pendingAssistanceSaveID == nil, chat.pendingKnowledgeRerankSaveID == nil else { return }
                        } else {
                            let owner = quick
                            try await owner.flush()
                            guard owner.saveIssue == nil, owner.pendingSaveRunID == nil else { return }
                        }
                    } catch {
                        if current() { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
                        return
                    }
                }
                guard current(), session.workflow === controller else { return }
                if controller == nil { await session.openWorkflow() }
                guard current() else { return }
                guard let workflow = session.workflow else { issueValue = session.workflowOpenIssue; return }
                guard (controller == nil || controller === workflow), workflow.services.store === store,
                      workflow.readOnlyReason == nil, !workflow.isSaving else { return }
                await workflow.save()
                guard current(), session.workflow === workflow else { return }
                if workflow.savePresentation == "saved", workflow.progressPresentation?.code == "workflowSaved" {
                    if recipeNotice?.owner == ObjectIdentifier(workflow), recipeNotice?.failure != nil {
                        recipeNotice = nil
                    }
                    savedTicket = UUID()
                } else if let message = workflow.errorMessage {
                    issueValue = DIssue(message, code: workflow.errorCode ?? "workflow.stepStatus.failed",
                                               arguments: workflow.errorArguments ?? [:])
                }
            }
        }
    }
    func projectMenu(width: CGFloat) -> some View {
        let commands = workspaceCommands
        let instance = model.manifest?.effectiveInstanceID
        let url = model.projectURL
        let name = displayedTitle
        let session = model.projectSession
        return WorkbenchMenu(name, keyboardFocusable: true) {
            WorkbenchMenuAction(commands.newProject.title, action: commands.newProject.action).disabled(!commands.newProject.isEnabled)
            WorkbenchMenuAction(commands.openProject.title, action: commands.openProject.action).disabled(!commands.openProject.isEnabled)
            WorkbenchSubmenu(systemMenuText(language, "recent")) {
                WorkbenchMenuForEach(commands.recent.indices, id: \.self) { i in
                    WorkbenchMenuAction(commands.recent[i].title, action: commands.recent[i].action)
                        .disabled(!commands.recent[i].isEnabled)
                }
            }.disabled(commands.recent.isEmpty)
            if let url, let instance {
                WorkbenchMenuDivider()
                WorkbenchMenuAction(workflowText(language, "common.action.showInFinder")) {
                    guard model.manifest?.effectiveInstanceID == instance, model.projectURL == url else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                if width >= 96 {
                    Text(savedTicket == nil || usesTemporaryChat ? name : workflowText(language, "workflow.management.saved"))
                        .lineLimit(1).truncationMode(.middle)
                }
            }.font(.system(size: 13)).foregroundStyle(shellPalette.secondaryColor)
                .padding(.horizontal, 10).frame(maxWidth: width, minHeight: WorkbenchDesign.Height.bar)
                .contentShape(Capsule())
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule)).workbenchPanel(in: Capsule())
            .accessibilityLabel(name).accessibilityIdentifier("workbench-project-menu")
            .help(entry == .quick && instance != nil && !usesTemporaryChat ?
                  workflowText(language, "layout.chip.projectHelp", arguments: ["name": name]) :
                  [name, url?.path].compactMap { $0 }.joined(separator: "\n"))
            .onChange(of: session.lastProject, initial: true) { _, last in
                guard model.manifest == nil, !model.didOfferLastProjectRecovery else { return }
                switch last.state {
                case .offline, .needsAuthorization, .inUse, .replaced, .unreadable:
                    model.didOfferLastProjectRecovery = true
                    let matches = session.recentProjects.filter { $0.name == last.name }
                    recoveryInstance = matches.count == 1 ? matches.first?.effectiveInstanceID : nil
                    showingRecovery = true
                default: break
                }
            }
            .onChange(of: instance) { _, _ in showingRecovery = false; savedTicket = nil }
            .task(id: savedTicket) {
                guard let ticket = savedTicket else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if savedTicket == ticket { savedTicket = nil }
            }
            .popover(isPresented: $showingRecovery, arrowEdge: .top) {
                recoveryHint(session.lastProject, commands: commands)
            }
    }

    private func recoveryHint(_ last: ProjectSession.LastProject, commands: WorkbenchWorkspaceCommands) -> some View {
        let retry = last.state == .inUse || last.state == .offline
        let choose = last.state == .needsAuthorization
        let canRetry = retry && recoveryInstance != nil
        return VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(language, "start.restore.title",
                arguments: ["name": last.name ?? workflowText(language, "workbench.native.recent.last")]))
            if let failure = recoveryFailure {
                Text(workbenchIssueSummary(failure, language: language))
            } else {
                Text(workflowText(language, "start.restore." + String(describing: last.state)))
            }
            Button(workflowText(language, canRetry ? "start.restore.retry" :
                                  (choose ? "start.restore.choose" : "start.restore.open"))) {
                guard model.manifest == nil, model.projectSession.lastProject == last else { showingRecovery = false; return }
                guard canRetry, let id = recoveryInstance,
                      model.projectSession.recentProjects.contains(where: { $0.effectiveInstanceID == id && $0.name == last.name }) else {
                    showingRecovery = false
                    performProjectNavigation { await model.openProject(onFailure: $0) }
                    return
                }
                recoveryTicket = UUID()
                performProjectNavigation { _ in
                    let opened = await model.openRecentProject(id: id.uuidString) { recoveryFailure = $0 }
                    if !opened { recoveryTicket = UUID() }
                    return opened
                }
            }.disabled(!commands.openProject.isEnabled || model.isChangingProject)
                .accessibilityIdentifier("project-recovery-action")
        }.frame(width: 300, alignment: .leading).padding()
            .task(id: recoveryTicket) {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if !model.isChangingProject { showingRecovery = false }
            }
    }

    var workspaceCommands: WorkbenchWorkspaceCommands {
        let owner = displayedOwner, instance = displayedOwner.manifest?.effectiveInstanceID
        let store = owner.projectSession.currentStore, epoch = owner.projectSession.navigationEpoch
        let capturedEntry = entry, intent = navigationIntent, originalQuick = quick
        let stopID = originalQuick.activeRunID
        let projectQuick = model.projectSession.projectQuick, targetInstance = model.manifest?.effectiveInstanceID
        let targetName = model.manifest?.name
        func action(_ title: String, enabled: Bool = true, _ perform: @escaping () -> Void) -> WorkbenchGenerationCommand {
            let admitted = enabled && controlsEnabled && !owner.isChangingProject
            return .init(title: title, isEnabled: admitted) {
                guard admitted, commandScope.permitsNavigation else { return }
                WorkbenchChildPanels.navigate(on: commandScope.window) {
                guard canPresentSettings, controlsEnabled,
                      entry == capturedEntry, navigationIntent == intent, displayedOwner === owner,
                      owner.manifest?.effectiveInstanceID == instance, owner.projectSession.currentStore === store,
                      owner.projectSession.navigationEpoch == epoch, !owner.isChangingProject else {
                    issueValue = DIssue(systemMenuText(language, "stale"), code: "systemMenu.stale"); return
                }
                perform()
                }
            }
        }
        var destinations: [WorkbenchChoiceCommand] = []
        if entry == .quick {
            if let targetName, let projectQuick {
                destinations.append(.init(action(layoutText(language, "currentProject", arguments: ["name": targetName]), enabled: !usesTemporaryChat) {
                    guard model.manifest?.effectiveInstanceID == targetInstance, model.projectSession.projectQuick === projectQuick, quick === originalQuick else { return }
                    captureChatReading(); useProjectQuick = true
                }, selected: quick === projectQuick))
            }
            if automaticWorkspace { destinations.append(.init(action(layoutText(language, "independent"), enabled: !usesTemporaryChat) {
                guard quick === originalQuick else { return }; captureChatReading(); useProjectQuick = false
            }, selected: quick === automaticQuick)) }
            if projectQuick == nil, targetName != nil {
                destinations.append(.init(action(layoutText(language, "enableQuick"), enabled: !usesTemporaryChat) {
                    guard model.manifest?.effectiveInstanceID == targetInstance else { return }
                    captureChatReading()
                    Task { await model.projectSession.enableProjectQuick()
                        if model.manifest?.effectiveInstanceID == targetInstance { useProjectQuick = true; navigate(to: .quick) }
                    }
                }, selected: false))
            }
        }
        return .init(workflow: entry == .workflow, chat: entry == .quick && quick.category == .text && quick.textPresentation == .chat, scope: commandScope,
            save: saveCommand,
            newProject: action(consistencyText(language, "menu.file.new")) { performProjectNavigation { await model.newProject(onFailure: $0) } },
            openProject: action(consistencyText(language, "menu.file.open")) { performProjectNavigation { await model.openProject(onFailure: $0) } },
            recent: model.recentProjects.map { project in action(project.name) { performProjectNavigation { await model.openRecentProject(id: project.id, onFailure: $0) } } },
            files: action(layoutText(language, "projectFiles"), enabled: !usesTemporaryChat && store != nil && instance != nil) {
                if let store, let instance { filesRoute = .init(store: store, instanceID: instance, assetID: nil) }
            }, quickDestination: destinations,
            importAsset: action(systemMenuText(language, "import"), enabled: quickModel.projectSession.currentStore != nil && (entry != .workflow || canvasModel.projectSession.workflow?.canEditCanvas == true)) { beginLibraryImport(forCanvas: capturedEntry == .workflow) },
            library: action(CommonText.library.text(language), enabled: canPresentSettings) {
                expandedContainerNavigation = nil
                openLibrary(nil, forCanvas: capturedEntry == .workflow)
            },
            modes: Entry.allCases.map { mode in .init(action((mode == .quick ? CommonText.quickGeneration : .nodeWorkflow).text(language)) { navigate(to: mode) }, selected: entry == mode) },
            sidebars: [action(systemMenuText(language, sidebarState.leading ? "hideLeft" : "showLeft")) { sidebarState.leading.toggle() },
                       action(systemMenuText(language, sidebarState.trailing ? "hideRight" : "showRight")) { sidebarState.trailing.toggle() }],
            help: action(systemMenuText(language, "guide")) { featureHelp.presentation = .workspace(workflow: entry == .workflow, chat: quick.category == .text && quick.textPresentation == .chat) },
            thirdPartyNotices: action(workflowText(language, "notices.title")) { noticesVisible = true },
            stop: entry == .quick && (quick.category != .text || quick.textPresentation == .single) ? action(CommonText.stopGeneration.text(language), enabled: originalQuick.isRunning && stopID != nil && !originalQuick.isCancelling) {
                if let stopID { originalQuick.requestStop(for: stopID) }
            } : nil,
            retrySave: entry == .quick && (originalQuick.pendingSaveRunID != nil || originalQuick.saveIssue != nil) ? action(CommonText.retrySaving.text(language), enabled: !originalQuick.isRunning) { Task { await originalQuick.retrySave() } } : nil)
    }
    private func performProjectNavigation(_ operation: @escaping @MainActor (@escaping (DIssue) -> Void) async -> Bool) {
        guard let window = commandScope.window, let sourceView = commandScope.sourceView else { return }
        let owner = model, sourceEntry = entry
        let intent = model.beginNavigationIntent()
        Task {
            var failure: DIssue?
            let opened = await operation { failure = $0 }
            // A user navigation supersedes this UI response. Merely switching
            // applications does not: retain the owned error without activating D.
            guard model === owner,
                  navigationIntent == intent, entry == sourceEntry,
                  commandScope.window === window, commandScope.sourceView === sourceView,
                  !sourceView.isHiddenOrHasHiddenAncestor else { return }
            if opened { navigate(to: .workflow) }
            else if let failure { issueValue = failure }
        }
    }
}
