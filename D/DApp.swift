import Combine
import AppKit
import DWorkbench
import SwiftUI
import UI

@main
struct DApp: App {
    @NSApplicationDelegateAdaptor(WorkbenchApplicationDelegate.self) private var applicationDelegate
    @State private var bootstrap = WorkbenchBootstrap.application
    @State private var settingsRequest: UUID?
    @State private var fallbackSettingsVisible = false
    @Environment(\.openWindow) private var openWindow

    private var fallbackSettingsReady: Bool {
        bootstrap.quick == nil && bootstrap.model != nil && bootstrap.libraryModel != nil
            && bootstrap.startupError != nil && !applicationDelegate.hasPresentedSheet
    }
    private func consumeFallbackSettings() {
        guard settingsRequest != nil, fallbackSettingsReady else { return }
        settingsRequest = nil; fallbackSettingsVisible = true
    }

    fileprivate static var deploymentProbeEnabled: Bool {
        #if DEBUG
        guard (try? WorkbenchLaunchContext.current.get().permitsDeploymentProbe) == true else { return false }
        let env = ProcessInfo.processInfo.environment
        return UUID(uuidString: env["D_UI_TEST_SESSION"] ?? "") != nil
            && env["D_AUDIO_DEPLOYMENT_CHECK"] == "1"
            && env["D_AUDIO_PROBE_PYTHON"]?.hasPrefix("/") == true
            && env["D_AUDIO_PROBE_SHA256"]?.count == 64
        #else
        return false
        #endif
    }

    /// Ready before the first open event, and kept while the only window is closed.
    private func installFinderPresentation() {
        guard bootstrap.showWindowForFinder == nil else { return }
        let show = openWindow
        bootstrap.showWindowForFinder = { [weak applicationDelegate] in
            if applicationDelegate?.bringWorkbenchForward() != true { show(id: "workbench") }
        }
    }

    var body: some Scene {
        let _ = installFinderPresentation()
        let projectTitle = bootstrap.model?.projectURL?.deletingPathExtension().lastPathComponent ?? WorkbenchBuildInfo.displayName
        Window(Text(verbatim: projectTitle), id: "workbench") {
            Group {
                if Self.deploymentProbeEnabled {
                    #if DEBUG
                    AudioDeploymentCheck(language: bootstrap.languageStore, expectedExecutable: ProcessInfo.processInfo.environment["D_AUDIO_PROBE_PYTHON"]!,
                        expectedDigest: ProcessInfo.processInfo.environment["D_AUDIO_PROBE_SHA256"]!)
                    #endif
                } else if let model = bootstrap.model, let library = bootstrap.libraryModel,
                          let quickModel = bootstrap.quickModel, let quick = bootstrap.quick, let nodeTags = bootstrap.nodeTags {
                    DualWorkbenchView(model: model, quickModel: quickModel, quick: quick, library: library, nodeTags: nodeTags, metadata: bootstrap.sharedLibrary, metadataIssue: bootstrap.sharedLibraryIssue, settingsRequest: $settingsRequest, windowHasSheet: applicationDelegate.hasPresentedSheet)
                        .background(WorkbenchWindowConnection(delegate: applicationDelegate, model: model, projectURL: model.projectURL,
                            prepareLibraryForTermination: bootstrap.prepareLibraryForTermination,
                            prepareQuickForTermination: bootstrap.prepareQuickForTermination, cancelTermination: bootstrap.cancelTermination))
                } else if let model = bootstrap.model, let library = bootstrap.libraryModel, let tags = bootstrap.nodeTags {
                    VStack(spacing: 0) {
                        if let issue = bootstrap.startupError { WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:]).textSelection(.enabled).padding().modifier(DOpaqueNoticePlate()) }
                        if let quick = model.projectSession.projectQuick, model.manifest != nil {
                            DualWorkbenchView(model: model, quickModel: model, quick: quick, library: library,
                                nodeTags: tags, metadata: bootstrap.sharedLibrary, metadataIssue: bootstrap.sharedLibraryIssue,
                                settingsRequest: $settingsRequest, windowHasSheet: applicationDelegate.hasPresentedSheet,
                                automaticWorkspace: false)
                                .id(model.manifest?.effectiveInstanceID)
                        } else {
                            ProjectChooserView.recovering(model: model, library: library, language: bootstrap.languageStore)
                                .focusedSceneValue(\.recoveringProject, model)
                        }
                    }.task(id: model.manifest?.effectiveInstanceID) {
                        // Recover only the explicitly opened named project. Never
                        // rewrite the unavailable automatic Quick store.
                        if model.manifest != nil { await model.projectSession.enableProjectQuick() }
                    }.background(WorkbenchWindowConnection(delegate: applicationDelegate, model: model, projectURL: model.projectURL,
                        prepareLibraryForTermination: bootstrap.prepareLibraryForTermination,
                        prepareQuickForTermination: bootstrap.prepareQuickForTermination, cancelTermination: bootstrap.cancelTermination))
                } else if let error = bootstrap.startupError {
                    VStack(spacing: 18) {
                        Label(bootstrap.languageStore.text("workbench.startup.failed", fallback: "—"), systemImage: "externaldrive.badge.exclamationmark")
                            .font(.title2)
                        WorkbenchIssueText(raw: error.reason, key: error.code, arguments: error.arguments ?? [:]).textSelection(.enabled).multilineTextAlignment(.center)
                        Button(bootstrap.languageStore.text("workbench.startup.retry", fallback: "—")) { bootstrap.requestStart() }
                            .workbenchStartupPrimaryButton()
                        if bootstrap.canCopyProjectAfterLibraryFailure {
                            Button(bootstrap.languageStore.text("refinement.shell.project", fallback: "—") + " · " +
                                   bootstrap.languageStore.text("common.action.duplicate", fallback: "—")) {
                                Task { await bootstrap.copyProjectAfterLibraryFailure() }
                            }
                            if let message = bootstrap.startupCopyMessage {
                                Text(verbatim: message).textSelection(.enabled)
                            }
                        }
                    }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .disabled(bootstrap.copyingStartupProject)
                } else {
                    ProgressView(bootstrap.languageStore.text("workbench.startup.preparing", fallback: "—"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !bootstrap.audioEngineIssues.isEmpty || !bootstrap.videoEngineIssues.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array((bootstrap.audioEngineIssues + bootstrap.videoEngineIssues).enumerated()), id: \.offset) { _, issue in
                            WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:])
                        }
                    }.workbenchEngineNoticeFont(model: bootstrap.quickModel ?? bootstrap.model).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .modifier(DOpaqueNoticePlate())
                }
            }
            .navigationTitle(Text(verbatim: projectTitle))
            .disabled(bootstrap.isTerminating)
            .onAppear { consumeFallbackSettings() }
            .onChange(of: settingsRequest) { _, _ in consumeFallbackSettings() }
            .onChange(of: fallbackSettingsReady) { _, ready in if ready { consumeFallbackSettings() } }
            .workbenchSheet(isPresented: $fallbackSettingsVisible, title: bootstrap.languageStore.text("refinement.settings.title", fallback: "设置"), size: .settings) {
                if let model = bootstrap.model, let library = bootstrap.libraryModel {
                    VStack(spacing: 0) {
                        if let issue = bootstrap.startupError { WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:]).textSelection(.enabled).padding() }
                        WorkbenchSettingsView(model: model, library: library, language: bootstrap.languageStore,
                            projectPath: model.projectSession.currentStore?.rootURL.path, searchTargetLabel: nil,
                            onProjectFiles: nil, onSearchSettings: nil)
                    }
                }
            }
            .modifier(LowMemoryDecisionPresenter(owner: bootstrap.lowMemoryDecisions))
            .modifier(TipPresenter(owner: bootstrap.tips))
            .environment(\.dLanguageStore, bootstrap.languageStore)
            .environment(\.lowMemoryDecisions, bootstrap.lowMemoryDecisions)
            .onAppear { if !Self.deploymentProbeEnabled { bootstrap.requestStart() } }
            .onReceive(WorkflowSubmenuPlaceholders.changes) { notification in
                WorkflowSubmenuPlaceholders.install(for: notification.object as? NSMenu, language: bootstrap.languageStore)
            }
            .workbenchPanelLayer()
        }
        .defaultLaunchBehavior(.presented)
        // The app delegate opens projects. If the scene also handled them, SwiftUI would hide the
        // window and present it again, and Stage Manager would leave it in the side strip. A
        // launch by file then has no window of its own, so the delegate's request presents it.
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .commands { WorkbenchCommands(bootstrap: bootstrap, settingsBlocked: applicationDelegate.hasPresentedSheet, requestSettings: { settingsRequest = UUID() }) }
    }
}

extension WorkbenchApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !DApp.deploymentProbeEnabled else {
            print("D_AUDIO_DEPLOYMENT_IGNORED_OPEN_REQUEST")
            return
        }
        WorkbenchBootstrap.application.receiveFinderProjects(urls)
    }
}

/// A Commands Menu with no children ignores disabled(true) on macOS.
/// SwiftUI owns validation of the disabled buttons. Giving just these two rows a
/// native empty submenu preserves both their disabled state and their disclosure arrow.
@MainActor private enum WorkflowSubmenuPlaceholders {
    static let changes = Publishers.MergeMany([
        NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didBeginTrackingNotification
    ].map { NotificationCenter.default.publisher(for: $0) })

    static func install(for changed: NSMenu?, language: UILanguageStore) {
        guard let changed, let mainMenu = NSApp.mainMenu,
              let workflow = mainMenu.item(withTitle: CommonText.workflow.text(language))?.submenu,
              changed === mainMenu || changed === workflow else { return }
        let titles = [language.text("workflow.management.switch", fallback: "—"), language.text("systemMenu.templates", fallback: "—")]
        for title in titles {
            guard let row = workflow.item(withTitle: title), row.submenu == nil,
                  row.action == nil, !row.isEnabled else { continue }
            row.submenu = NSMenu(title: title)
        }
    }
}

private struct RecoveryProjectKey: FocusedValueKey {
    typealias Value = WorkbenchModel
}

private extension FocusedValues {
    var recoveringProject: WorkbenchModel? {
        get { self[RecoveryProjectKey.self] }
        set { self[RecoveryProjectKey.self] = newValue }
    }
}

private struct WorkbenchCommands: Commands {
    let bootstrap: WorkbenchBootstrap
    let settingsBlocked: Bool
    let requestSettings: () -> Void
    @FocusedValue(\.workbenchGeneration) private var generationCommand
    @FocusedValue(\.workbenchCanvas) private var canvasCommands
    @FocusedValue(\.workbenchWorkspace) private var workspace
    @FocusedValue(\.recoveringProject) private var recoveringProject
    @FocusedValue(\.workbenchAssetExport) private var exportCommand
    @FocusedValue(\.workbenchChat) private var chatCommands
    @Environment(\.openWindow) private var openWindow
    private var modalResourceOperation: Bool {
        settingsBlocked || bootstrap.libraryModel?.isPresented == true || bootstrap.libraryModel?.isChoosingLocation == true
            || bootstrap.model?.hasPendingEditor == true
    }
    private var blocked: Bool { bootstrap.isTerminating || modalResourceOperation }
    private var navigationBlocked: Bool { bootstrap.isTerminating || bootstrap.libraryModel?.isChoosingLocation == true || NSApp.modalWindow != nil || NSApp.keyWindow?.attachedSheet != nil }
    private var current: Bool { workspace?.scope.permitsNavigation == true && !navigationBlocked }
    private var availableRecoveryProject: WorkbenchModel? {
        guard !blocked, !navigationBlocked, NSApp.keyWindow != nil,
              let recoveringProject, recoveringProject === bootstrap.model,
              !recoveringProject.isChangingProject else { return nil }
        return recoveringProject
    }
    private var canvas: WorkbenchCanvasCommands? {
        guard workspace?.workflow == true, current, canvasCommands?.scope?.permitsCommands == true else { return nil }
        return canvasCommands
    }
    private var visibleSave: WorkbenchGenerationCommand? {
        // Save belongs to the displayed project owner, not the canvas selection
        // or its SwiftUI focus. The shared owner command revalidates that owner;
        // the native scope still blocks hidden pages, child panels and sheets.
        guard current, let workspace, workspace.scope.permitsVisibleCommands,
              workspace.save.isEnabled else { return nil }
        return workspace.save
    }
    private var generation: WorkbenchGenerationCommand? { workspace?.workflow == true ? canvas?.run : workspace?.chat == true ? chatCommands?.run : generationCommand }
    private func label(_ key: String, _ fallback: String = "—") -> String { bootstrap.languageStore.text(key, fallback: fallback) }
    private func text(_ key: String) -> String { label("systemMenu." + key) }
    @ViewBuilder private func button(_ command: WorkbenchGenerationCommand?, title: String) -> some View {
        Button(command?.title ?? title) { if !blocked { command?.action() } }
            .disabled(blocked || command?.isEnabled != true)
    }
    @ViewBuilder private func choices(_ items: [WorkbenchChoiceCommand]) -> some View {
        ForEach(items.indices, id: \.self) { i in
            let item = items[i]
            Toggle(item.command.title, isOn: Binding(get: { item.selected }, set: { selected in if selected { item.command.action() } }))
                .disabled(!current || !item.command.isEnabled)
        }
    }
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(label("tips.about")) { WorkbenchBuildInfo.showAbout(label("build.version")) }
        }
        CommandGroup(replacing: .appSettings) {
            Button(label("refinement.settings.title", "设置") + "…") { WorkbenchChildPanels.navigate(on: NSApp.keyWindow) { requestSettings(); openWindow(id: "workbench") } }
                .keyboardShortcut(",", modifiers: .command).disabled(navigationBlocked)
        }
        CommandGroup(replacing: .newItem) {
            Button(label("command.project.new")) {
                if let workspace, current { workspace.newProject.action() }
                else if let model = availableRecoveryProject { Task { await model.newProject() } }
                else if !blocked && NSApp.keyWindow == nil { openWindow(id: "workbench"); Task { await bootstrap.model?.newProject() } }
            }.keyboardShortcut("n").disabled(navigationBlocked || bootstrap.model == nil || (NSApp.keyWindow != nil && availableRecoveryProject == nil && (!current || workspace?.newProject.isEnabled != true)))
            Button(label("command.project.open")) {
                if let workspace, current { workspace.openProject.action() }
                else if let model = availableRecoveryProject { Task { await model.openProject() } }
                else if !blocked && NSApp.keyWindow == nil { openWindow(id: "workbench"); Task { await bootstrap.model?.openProject() } }
            }.keyboardShortcut("o").disabled(navigationBlocked || bootstrap.model == nil || (NSApp.keyWindow != nil && availableRecoveryProject == nil && (!current || workspace?.openProject.isEnabled != true)))
            Menu(text("recent")) {
                if let workspace, !workspace.recent.isEmpty {
                    ForEach(workspace.recent.indices, id: \.self) { i in button(workspace.recent[i], title: "") }
                } else if let model = bootstrap.model, !model.recentProjects.isEmpty {
                    ForEach(model.recentProjects) { project in
                        Button(project.name) {
                            if availableRecoveryProject === model {
                                Task { await model.openRecentProject(id: project.id) }
                            } else if !blocked, NSApp.keyWindow == nil {
                                openWindow(id: "workbench"); Task { await model.openRecentProject(id: project.id) }
                            }
                        }.disabled(NSApp.keyWindow != nil && availableRecoveryProject == nil)
                    }
                } else { Button(text("recentEmpty")) {}.disabled(true) }
            }.disabled(blocked || (NSApp.keyWindow != nil && !current && availableRecoveryProject == nil))
        }
        CommandGroup(replacing: .saveItem) {
            Button(label("layoutInteraction.save", "保存更改")) { visibleSave?.action() }
                .keyboardShortcut("s").disabled(visibleSave?.isEnabled != true)
            button(current ? workspace?.files : nil, title: label("layoutInteraction.projectFiles"))
            if let workspace, !workspace.quickDestination.isEmpty {
                Menu(label("layoutInteraction.quickDestination")) { choices(workspace.quickDestination) }
            }
        }
        CommandGroup(replacing: .importExport) {
            button(current ? workspace?.importAsset : nil, title: text("import"))
            button(current && workspace?.chat == true ? chatCommands?.importConversation : nil, title: label("chat.importConversation"))
                .help(workspace?.chat == true ? label("chat.importConversation") : label("chat.import.unavailableOutsideChat"))
            Button(CommonText.exportSelectedAssets.text(bootstrap.languageStore)) { if !bootstrap.isTerminating { exportCommand?.action() } }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(bootstrap.isTerminating || exportCommand?.isEnabled != true)
            Divider()
            Button(label("command.window.close")) { WorkbenchWindowCloseCommand.perform(on: NSApp.keyWindow) }
                .keyboardShortcut("w").disabled(bootstrap.isTerminating || NSApp.keyWindow == nil || NSApp.keyWindow?.attachedSheet != nil)
        }
        CommandGroup(after: .undoRedo) {
            Menu(label("workflow.dock.nodeEditing")) {
                ForEach(Array((canvas?.edit ?? []).enumerated()), id: \.offset) { _, command in
                    Button(command.title, action: command.action).disabled(!command.isEnabled || NSApp.keyWindow?.firstResponder is NSTextView)
                }
            }.disabled(canvas == nil || NSApp.keyWindow?.firstResponder is NSTextView)
        }
        CommandGroup(replacing: .sidebar) {
            choices(workspace?.modes ?? [])
            Divider()
            let sidebars = workspace?.workflow == true ? (canvas?.sidebars ?? []) : (current ? workspace?.sidebars ?? [] : [])
            ForEach(sidebars.indices, id: \.self) { i in button(sidebars[i], title: "") }
            Divider()
            if let canvas {
                ForEach(canvas.zoom.indices, id: \.self) { i in button(canvas.zoom[i], title: "") }
            } else {
                button(nil, title: CommonText.zoomInCanvas.text(bootstrap.languageStore))
                button(nil, title: CommonText.zoomOutCanvas.text(bootstrap.languageStore))
                button(nil, title: text("actualSize"))
                button(nil, title: text("fit"))
            }
            Divider()
            button(canvas?.legend, title: label("refinement.workflow.typeLegend"))
        }
        CommandMenu(label("command.creation", "创作")) {
            if workspace?.chat == true {
                // The native composer exclusively owns its send shortcut.
                button(current ? generation : nil, title: text("generate"))
            } else {
                Button(generation?.title ?? text("generate")) { if current { generation?.action() } }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(!current || generation?.isEnabled != true || NSApp.keyWindow?.firstResponder is NSTextView)
            }
            button(canvas?.settings, title: text("runSettings"))
            Divider()
            button(canvas?.pause, title: text("pause"))
            button(canvas?.resume, title: text("resume"))
            button(workspace?.workflow == true ? canvas?.stop : (current ? (workspace?.chat == true ? chatCommands?.stop : workspace?.stop) : nil), title: text("stop"))
            Divider()
            button(workspace?.workflow == true ? canvas?.retrySave : (current ? (workspace?.chat == true ? chatCommands?.retrySave : workspace?.retrySave) : nil),
                   title: CommonText.retrySaving.text(bootstrap.languageStore))
        }
        CommandMenu(CommonText.workflow.text(bootstrap.languageStore)) {
            if let canvas, !canvas.workflowChoices.isEmpty {
                Menu(label("workflow.management.switch")) { choices(canvas.workflowChoices) }
            } else {
                button(nil, title: label("workflow.management.switch"))
            }
            Divider()
            button(canvas?.workflow.first, title: text("blankFlow"))
            if let canvas, !canvas.templates.isEmpty {
                Menu(text("templates")) {
                    Text(label("workflow.start.common"))
                    ForEach(Array(canvas.templates.enumerated()), id: \.offset) { i, command in
                        if i == 4 {
                            Divider()
                            Text(label("workflow.start.advanced"))
                        }
                        if i == canvas.combinationStart {
                            Divider()
                            Text(label("workflow.combination.group"))
                        }
                        button(command, title: "")
                    }
                }
            } else {
                button(nil, title: text("templates"))
            }
            Divider()
            if let canvas {
                ForEach(Array(canvas.workflow.dropFirst().enumerated()), id: \.offset) { _, command in
                    button(command, title: "")
                }
            } else {
                button(nil, title: label("workflow.language.interface"))
                button(nil, title: label("layoutInteraction.exportLocation"))
                button(nil, title: label("layoutInteraction.addDocument"))
            }
            Divider()
            button(canvas?.createCustomNode, title: label("refinement.workflow.extractSelection"))
            button(canvas?.manageNodes, title: label("layoutInteraction.manageNodes"))
        }
        CommandGroup(before: .windowList) {
            Button(text("showWorkbench")) { openWindow(id: "workbench") }.disabled(bootstrap.isTerminating)
            Divider()
            button(current ? workspace?.library : nil, title: CommonText.library.text(bootstrap.languageStore))
            Button(CommonText.modelLibrary.text(bootstrap.languageStore)) { WorkbenchChildPanels.navigate(on: NSApp.keyWindow) { openWindow(id: "workbench"); bootstrap.libraryModel?.presentManagement() } }
                .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(navigationBlocked || bootstrap.libraryModel == nil)
            Button(CommonText.downloads.text(bootstrap.languageStore)) { WorkbenchChildPanels.navigate(on: NSApp.keyWindow) { openWindow(id: "workbench"); bootstrap.libraryModel?.presentDownloads() } }
                .disabled(navigationBlocked || bootstrap.libraryModel == nil)
            Divider()
        }
        CommandGroup(replacing: .help) {
            button(current ? workspace?.help : nil, title: text("guide"))
            Divider()
            button(current ? workspace?.thirdPartyNotices : nil, title: label("notices.title"))
            Divider()
            if let destination = ReleaseContacts.current.supportDestination {
                Button(label("release.support")) { NSWorkspace.shared.open(destination) }
                    .disabled(navigationBlocked)
                    .accessibilityIdentifier("help-feedback-support")
            }
            Button(label("tips.menu")) {
                WorkbenchChildPanels.navigate(on: NSApp.keyWindow) { openWindow(id: "workbench"); bootstrap.tips?.presented = true }
            }.disabled(navigationBlocked || bootstrap.tips == nil)
        }
    }
}

/// Startup/service notices outside the canvas use an explicit opaque fallback.
/// System window chrome and standard buttons retain their normal OS appearance.
private struct DOpaqueNoticePlate: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.foregroundStyle(scheme == .dark ? Color(red: 0.91, green: 0.95, blue: 0.93) : Color(red: 0.09, green: 0.18, blue: 0.16))
            .background(scheme == .dark ? Color(red: 0.11, green: 0.17, blue: 0.15) : Color(red: 0.98, green: 0.99, blue: 0.98))
    }
}
