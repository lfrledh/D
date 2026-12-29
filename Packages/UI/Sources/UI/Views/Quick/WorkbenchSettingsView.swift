import AppKit
import DWorkbench
import SwiftUI

public enum WorkbenchBuildInfo {
    public static var displayName: String {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = Bundle.main.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
        }
        return ProcessInfo.processInfo.processName
    }

    public static func formatted(_ pattern: String) -> String {
        let info = Bundle.main.infoDictionary
        return pattern.replacingOccurrences(of: "{version}", with: info?["CFBundleShortVersionString"] as? String ?? "—")
            .replacingOccurrences(of: "{build}", with: info?["DBuildLabel"] as? String ?? "—")
    }

    @MainActor public static func showAbout(_ pattern: String) {
        guard let revision = Bundle.main.infoDictionary?["DSourceCommit"] as? String else {
            NSApp.orderFrontStandardAboutPanel(nil)
            return
        }
        let credits = NSMutableAttributedString(string: formatted(pattern) + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor
        ])
        credits.append(NSAttributedString(string: String(revision.prefix(8)), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.45)
        ]))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        credits.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: "", .version: "", .credits: credits])
    }
}

extension View {
    @MainActor func workbenchNoticesSheet(isPresented: Binding<Bool>, language: UILanguageStore?) -> some View {
        workbenchSheet(isPresented: isPresented, title: workflowText(language, "notices.title"), size: .browse) {
            WorkbenchThirdPartyNotices().environment(\.dLanguageStore, language)
        }
    }
}

/// Application preferences have one owner; project actions use the captured
/// destination shown here and are dispatched only after this sheet dismisses.
public struct WorkbenchSettingsView: View {
    private enum Section: String, CaseIterable { case appearance, language, assistance, defaults, voice, files, models, network, about }
    let model: WorkbenchModel
    let library: ModelLibraryModel
    let language: UILanguageStore
    let projectPath: String?
    let searchTargetLabel: String?
    let onProjectFiles: (() -> Void)?
    let onSearchSettings: (() -> Void)?
    let chat: ChatController?
    let isChatContextValid: @MainActor () -> Bool
    @State private var featureHelp = WorkbenchHelpStore()
    @State private var noticesVisible = false
    @State private var privacyVisible = false
    @State private var selected: Section = .appearance
    @State private var visited: Set<Section> = [.appearance]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lowMemoryDecisions) private var lowMemoryDecisions
    @Environment(\.workbenchTips) private var tips
    @WorkbenchDismiss private var closeSettings
    @State private var storageOwner: ChatController?
    @State private var fileStore: ProjectStore?
    @State private var fileInstance: UUID?
    @State private var wheelPreview: Double?

    public init(model: WorkbenchModel, library: ModelLibraryModel, language: UILanguageStore,
                projectPath: String?, searchTargetLabel: String?,
                onProjectFiles: (() -> Void)?, onSearchSettings: (() -> Void)?,
                chat: ChatController? = nil, initialSection: String = "appearance",
                isChatContextValid: @escaping @MainActor () -> Bool = { true }) {
        self.model = model; self.library = library; self.language = language
        _storageOwner = State(initialValue: model.projectSession.chat)
        _fileStore = State(initialValue: model.projectSession.currentStore)
        _fileInstance = State(initialValue: model.manifest?.effectiveInstanceID)
        self.projectPath = projectPath; self.searchTargetLabel = searchTargetLabel
        self.onProjectFiles = onProjectFiles; self.onSearchSettings = onSearchSettings
        self.chat = chat; self.isChatContextValid = isChatContextValid
        let first = Section(rawValue: initialSection) ?? .appearance
        _selected = State(initialValue: first); _visited = State(initialValue: [first])
    }
    private func text(_ key: String, _ en: String = "", _ zh: String = "") -> String {
        language.text("refinement.settings." + key,
            fallback: language.effectiveLanguageIdentifier.hasPrefix("zh") ? zh : en)
    }
    private func title(_ section: Section) -> String {
        switch section {
        case .about: workflowText(language, "tips.about")
        case .appearance: text("appearance")
        case .files: text("files")
        case .models: workflowText(language, "modelManagement.storageTitle")
        case .network: text("networkCredentials")
        case .defaults: CommonText.chat.text(language)
        case .voice: text("voice")
        case .language: text("language")
        case .assistance: text("operation")
        }
    }
    private var unavailableChat: some View {
        Text(text("chatUnavailable2")).workbenchSettingNote()
    }
    @ViewBuilder private func settingsPage(_ section: Section) -> some View {
        switch section {
        case .about:
            WorkbenchSheetForm {
                SwiftUI.Section {
                    WorkbenchSettingRow(WorkbenchBuildInfo.displayName) {
                        Text(verbatim: WorkbenchBuildInfo.formatted(workflowText(language, "build.version")))
                            .textSelection(.enabled).accessibilityIdentifier("settings-about-version")
                    }
                }
                SwiftUI.Section {
                    Text(workflowText(language, "modelAcquisition.about")).font(.headline)
                    Text(workflowText(language, "modelAcquisition.responsibility")).workbenchSettingNote()
                }
                SwiftUI.Section {
                    WorkbenchActionRow(workflowText(language, "release.privacy"), icon: "shield") {
                        privacyVisible = true
                    }.accessibilityIdentifier("settings-privacy")
                    WorkbenchActionRow(workflowText(language, "notices.title"), icon: "doc.text") {
                        noticesVisible = true
                    }.accessibilityIdentifier("settings-third-party-notices")
                }
                SwiftUI.Section {
                    if let destination = ReleaseContacts.current.supportDestination {
                        Button { NSWorkspace.shared.open(destination) } label: {
                            HStack {
                                Image(systemName: "envelope").accessibilityHidden(true)
                                Text(workflowText(language, "release.support"))
                                Spacer()
                                Image(systemName: "arrow.up.right.square").accessibilityHidden(true)
                            }
                            .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.sheetRow)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkbenchRowButtonStyle())
                        .accessibilityIdentifier("settings-feedback-support")
                    }
                    WorkbenchActionRow(workflowText(language, "tips.settings"), icon: "heart") {
                        tips?.presented = true
                    }.disabled(tips == nil).accessibilityIdentifier("settings-tips")
                }
            }
        case .appearance:
            ChatDisplayPreferencesPanel(state: model.chatDisplaySettings)
                .accessibilityIdentifier("settings-appearance-scroll")
        case .language:
            LanguageSettingsView(store: language).workbenchHelp("SETTINGS-LANGUAGE")
        case .files:
            fileSettings
        case .models:
            ModelStorageDownloadSettings(model: library, lowMemoryDecisions: lowMemoryDecisions)
        case .network:
            WorkbenchSheetForm {
                if let chat {
                    ChatSearchCredentialsPanel(chat: chat, isAvailable: isChatContextValid, networkNote: text("proxyNote"))
                        .disabled(!isChatContextValid())
                } else {
                    VStack(alignment: .leading) {
                        unavailableChat
                        Text(text("proxyNote")).workbenchSettingNote()
                    }
                }
            }
        case .defaults:
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.groupInset) {
                    if let storageOwner {
                        WorkbenchChatStorageSection(chat: storageOwner, isAvailable: isStorageContextValid)
                            .disabled(!isStorageContextValid())
                    }
                    if let chat {
                        ChatDefaultsSettingsPanel(chat: chat, isAvailable: isChatContextValid)
                            .disabled(!isChatContextValid())
                    } else {
                        unavailableChat.padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .voice:
            WorkbenchSheetForm {
                SwiftUI.Section {
                    WorkbenchSettingRow(text("endSound")) {
                        Toggle(text("endSound"), isOn: Binding(
                            get: { model.chatDisplaySettings.preferences.endSound == true },
                            set: { value in
                                var next = model.chatDisplaySettings.preferences
                                next.endSound = value
                                model.chatDisplaySettings.update(next)
                            }))
                            .labelsHidden()
                            .disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                            .accessibilityIdentifier("chat-display-end-sound")
                    }
                }
                SwiftUI.Section {
                    if let chat { ChatSpeechSettingsPanel(chat: chat).disabled(!isChatContextValid()) }
                    else { unavailableChat }
                }
            }
        case .assistance:
            operationSettings
        }
    }

    private var activeProjectURL: URL? {
        guard let projectPath, let fileStore, let instance = fileInstance,
              !model.projectSession.isChangingProject, model.projectSession.currentStore === fileStore,
              model.manifest?.effectiveInstanceID == instance, fileStore.rootURL.path == projectPath else { return nil }
        return fileStore.rootURL
    }

    private func isStorageContextValid() -> Bool {
        guard let target = storageOwner, let fileStore, !target.isTemporary else { return false }
        return model.projectSession.chat === target && target.store === fileStore
            && model.projectSession.currentStore === fileStore && !model.projectSession.isChangingProject
            && model.manifest?.effectiveInstanceID == fileInstance
    }

    private var fileSettings: some View {
        WorkbenchSheetForm {
            if let projectPath {
                let components = URL(fileURLWithPath: projectPath).pathComponents
                let path = components.count > 2 ? components.suffix(2).joined(separator: "/") : projectPath
                WorkbenchSettingRow(text("targetProject"), note: text("cacheNote")) {
                    HStack {
                        Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                            .help(projectPath).accessibilityLabel(projectPath)
                        Button {
                            guard let url = activeProjectURL else { return }
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.plain).disabled(activeProjectURL == nil)
                        .help(CommonText.showInFinder.text(language))
                        .accessibilityLabel(CommonText.showInFinder.text(language))
                        .accessibilityIdentifier("settings-show-project-in-finder")
                    }
                }
            } else {
                WorkbenchSettingRow(text("noProject"), note: text("cacheNote")) { EmptyView() }
            }
            VStack(alignment: .leading) {
                WorkbenchActionRow(text(projectPath == nil ? "openProject" : "projectFiles"), icon: "folder") {
                    onProjectFiles?()
                }
                .accessibilityIdentifier(projectPath == nil ? "settings-open-project" : "settings-project-files")
                .disabled(onProjectFiles == nil)
                if onProjectFiles == nil { Text(text("filesUnavailable")).workbenchSettingNote() }
            }
            if let error = library.errorMessage {
                WorkbenchIssueText(raw: error, key: library.errorCode, arguments: library.errorArguments).foregroundStyle(.red)
            }
        }
    }

    private var operationSettings: some View {
        let state = model.chatDisplaySettings
        let speed = state.preferences.canvasNavigation?.wheelSpeed ?? 1
        let wheelTitle = workflowText(language, "consistency.help.WORKSPACE-ZOOM-SPEED.name")
        let multiplier = workflowText(language, "common.format.multiplier", arguments: [
            "value": String(format: "%.2f", wheelPreview ?? speed)
        ])
        return WorkbenchSheetForm {
            SwiftUI.Section {
                WorkbenchSettingRow(text("sendShortcut"), note: text("inputHelp2")) {
                    WorkbenchSettingPicker(text("sendShortcut"), selection: Binding(
                        get: { state.preferences.sendShortcut },
                        set: { value in
                            var next = state.preferences
                            next.sendShortcut = value
                            state.update(next)
                        })) {
                            WorkbenchChoice(workflowText(language, "refinement.appearance.commandReturn"), value: ChatDisplayPreferences.SendShortcut.commandReturn)
                            WorkbenchChoice(text("return"), value: ChatDisplayPreferences.SendShortcut.return)
                        }
                        .accessibilityIdentifier("chat-display-send-shortcut")
                        .disabled(state.hasInvalidStoredRecord)
                }
            }
            SwiftUI.Section(workflowText(language, "consistency.help.WORKSPACE-ZOOM-SPEED.object")) {
                WorkbenchSettingRow(WorkbenchDisplayFormat.labelValue(wheelTitle, multiplier, language: language),
                                    note: text("canvasHelp")) {
                    HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                        Image(systemName: "tortoise").accessibilityHidden(true)
                        WorkbenchSettingSlider(title: wheelTitle, value: speed,
                            range: WorkflowCanvasNavigationPreferences.speedRange,
                            preview: { wheelPreview = $0 }) { value in
                                var next = state.preferences
                                next.canvasNavigation = .init(wheelSpeed: value)
                                state.update(next)
                            }
                            .accessibilityIdentifier("canvas-wheel-speed")
                            .accessibilityLabel(wheelTitle).accessibilityValue(multiplier)
                            .help(multiplier)
                        Image(systemName: "hare").accessibilityHidden(true)
                    }
                }.workbenchHelp("WORKSPACE-ZOOM-SPEED")
                WorkbenchActionRow(workflowText(language, "chat.displayPreferencesPanel.restoreGlassDefaults"),
                                   icon: "arrow.counterclockwise", opens: false) {
                    var next = state.preferences
                    next.canvasNavigation = .init()
                    state.update(next)
                }
            }.disabled(state.hasInvalidStoredRecord)
            SwiftUI.Section { WorkflowKeyboardSettings(state: state) }
        }
    }

    private var navigation: some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let ink = palette.foregroundColor
        let build = WorkbenchBuildInfo.formatted(workflowText(language, "build.settings"))
        return GeometryReader { proxy in
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Sheet.navRowGap) {
                    ForEach(Section.allCases, id: \.self) { section in
                        Button { visited.insert(section); selected = section } label: {
                            Text(title(section)).fontWeight(selected == section ? .semibold : .regular)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(SettingsNavigationButtonStyle(ink: ink,
                            opacity: selected == section ? WorkbenchDesign.Ink.listSelected : 0))
                        .help(title(section))
                        .accessibilityIdentifier("settings-" + section.rawValue)
                        .accessibilityAddTraits(selected == section ? .isSelected : [])
                    }
                    Spacer(minLength: WorkbenchDesign.Space.block)
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                        if let searchTargetLabel {
                            Text(verbatim: searchTargetLabel).lineLimit(2).help(searchTargetLabel)
                        }
                        if Bundle.main.infoDictionary?["DBuildLabel"] != nil {
                            Text(verbatim: build).textSelection(.enabled)
                                .lineLimit(2).help(build).accessibilityIdentifier("settings-build-label")
                        }
                    }
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    .foregroundStyle(palette.secondaryColor)
                    .padding(.horizontal, WorkbenchDesign.Sheet.navLabelInset)
                    .padding(.bottom, WorkbenchDesign.Space.compactInset)
                }
                .padding(WorkbenchDesign.Sheet.navInset)
                .frame(minHeight: proxy.size.height, alignment: .topLeading)
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.body)
        .frame(maxWidth: WorkbenchDesign.Sheet.navWidth)
        .background(ink.opacity(WorkbenchDesign.Ink.block), in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock))
        .accessibilityElement(children: .contain).accessibilityIdentifier("settings-navigation")
    }

    public var body: some View {
        HStack(alignment: .top, spacing: WorkbenchDesign.Sheet.contentInset) {
            navigation
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                HStack {
                    Text(title(selected)).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold)
                        .accessibilityIdentifier("settings-page-title")
                    Spacer()
                    WorkbenchFeatureGuideButton(store: featureHelp)
                        .background(WorkbenchPanelTitleControl())
                    Button(action: closeSettings) { Image(systemName: "xmark") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .help(CommonText.closePanel.text(language))
                        .accessibilityLabel(CommonText.closePanel.text(language))
                        .accessibilityIdentifier("child-panel-close")
                        .background(WorkbenchPanelTitleControl())
                }.padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
                .background(WorkbenchPanelTitleControl(titleRegion: true))
                if chat != nil && !isChatContextValid() {
                    Text(text("targetChanged2")).foregroundStyle(.red).padding(.horizontal, WorkbenchDesign.Sheet.blockLeading)
                }
                ZStack {
                    ForEach(Section.allCases.filter { visited.contains($0) }, id: \.self) { section in
                        RetainedContentHost(content: settingsPage(section)
                            .workbenchSheetFont(WorkbenchDesign.Font.body)
                            .groupBoxStyle(WorkbenchSheetGroupStyle())
                            .toggleStyle(.switch)
                            .environment(\.dLanguageStore, language)
                            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
                            .preferredColorScheme(colorScheme)
                            .foregroundStyle(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor,
                                model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).secondaryColor)
                            .tint(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).accentColor),
                            visible: selected == section, identifier: "settings-page-" + section.rawValue,
                            acceptsInput: selected == section)
                            .allowsHitTesting(selected == section).accessibilityHidden(selected != section)
                    }

                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.workbenchHelpStore, featureHelp)
            .workbenchNoticesSheet(isPresented: $noticesVisible, language: language)
            .workbenchSheet(isPresented: $privacyVisible,
                            title: workflowText(ReleaseContacts.bundledLanguage(language), "release.privacy.title"), size: .read) {
                WorkbenchPrivacyView(language: ReleaseContacts.bundledLanguage(language))
            }
            .workbenchSheet(item: $featureHelp.presentation, title: workflowText(language, "childPanel.name.help"), size: .read) {
                WorkbenchFeatureGuide(presentation: $0, store: featureHelp).environment(\.dLanguageStore, language)
            }
            .workbenchTheme(paintsCanvas: false)
            .environment(\.dLanguageStore, language)
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(model.chatDisplaySettings.resolvedColorScheme)

    }
}

private struct WorkbenchPrivacyView: View {
    let language: UILanguageStore

    var body: some View {
        let contacts = ReleaseContacts.current
        let policy = workflowText(language, "release.privacy.body")
        let paragraphs = policy.components(separatedBy: "\n\n")
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    let paragraph = paragraphs[index]
                    let formatted = try? AttributedString(markdown: paragraph,
                        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(formatted ?? AttributedString(paragraph))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let email = contacts.email {
                    Text(verbatim: workflowText(language, "release.privacy.contact", arguments: ["support_email": email]))
                        .textSelection(.enabled)
                }
                if let destination = contacts.privacyURL {
                    Button(workflowText(language, "release.viewInBrowser")) { NSWorkspace.shared.open(destination) }
                        .buttonStyle(WorkbenchGlassButtonStyle())
                        .accessibilityIdentifier("privacy-view-in-browser")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workbenchSheetFont(WorkbenchDesign.Font.body)
        }
        .accessibilityIdentifier("settings-privacy-policy")
    }
}


private struct SettingsNavigationButtonStyle: ButtonStyle {
    let ink: Color
    let opacity: Double
    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(WorkbenchDesign.Radius.sheetRow)
        configuration.label
            .padding(.horizontal, WorkbenchDesign.Sheet.navLabelInset)
            .padding(.vertical, WorkbenchDesign.Space.compactInset)
            .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Sheet.navRowHeight)
            .background(ink.opacity(opacity), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: ink))
    }
}
