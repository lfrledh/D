import AppKit
import DWorkbench
import SwiftUI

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
    @State private var selected: Section = .appearance
    @State private var visited: Set<Section> = [.appearance]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lowMemoryDecisions) private var lowMemoryDecisions
    @Environment(\.workbenchTips) private var tips
    @WorkbenchDismiss private var dismiss

    public init(model: WorkbenchModel, library: ModelLibraryModel, language: UILanguageStore,
                projectPath: String?, searchTargetLabel: String?,
                onProjectFiles: (() -> Void)?, onSearchSettings: (() -> Void)?,
                chat: ChatController? = nil, initialSection: String = "appearance",
                isChatContextValid: @escaping @MainActor () -> Bool = { true }) {
        self.model = model; self.library = library; self.language = language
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
        case .defaults: text("chatDefaults")
        case .voice: text("voice")
        case .language: text("language")
        case .assistance: text("operation")
        }
    }
    private var unavailableChat: some View {
        Text(text("chatUnavailable2")).foregroundStyle(.secondary)
    }
    @ViewBuilder private func settingsPage(_ section: Section) -> some View {
        switch section {
                    case .about:
                        VStack(alignment: .leading, spacing: 16) {
                            Text("D").font(.title)
                            Button(workflowText(language, "tips.settings")) { tips?.presented = true }
                                .disabled(tips == nil).accessibilityIdentifier("settings-tips")
                        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    case .appearance:
                        ChatDisplayPreferencesPanel(state: model.chatDisplaySettings)
                            .accessibilityIdentifier("settings-appearance-scroll")
                    case .language: LanguageSettingsView(store: language).workbenchHelp("SETTINGS-LANGUAGE")
                    case .files:
                        WorkbenchSheetForm {
                            if let projectPath {
                                LabeledContent(text("targetProject"), value: projectPath)
                                Button(text("projectFiles"), action: { onProjectFiles?() })
                                    .accessibilityIdentifier("settings-project-files").disabled(onProjectFiles == nil)
                            } else {
                                Text(text("noProject"))
                                Button(text("openProject"), action: { onProjectFiles?() })
                                    .accessibilityIdentifier("settings-open-project").disabled(onProjectFiles == nil)
                            }
                            if onProjectFiles == nil {
                                Text(text("filesUnavailable")).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(text("cacheNote"))
                                .font(.caption).foregroundStyle(.secondary)
                            if let error = library.errorMessage { WorkbenchIssueText(raw: error, key: library.errorCode, arguments: library.errorArguments).foregroundStyle(.red) }
                        }
                    case .models:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                if let lowMemoryDecisions { LowMemoryPreferenceControl(owner: lowMemoryDecisions) }
                                ModelStorageDownloadSettings(model: library)
                            }.padding(20)
                        }
                    case .network:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                Text(text("proxyNote")).font(.caption).foregroundStyle(.secondary)
                                Divider()
                                if let chat { ChatSearchCredentialsPanel(chat: chat, isAvailable: isChatContextValid).disabled(!isChatContextValid()) } else { unavailableChat }
                            }.padding(20)
                        }
                    case .defaults:
                        ScrollView {
                            if let chat {
                                VStack(alignment: .leading, spacing: 12) {
                                    if let searchTargetLabel { Text(searchTargetLabel).font(.caption).foregroundStyle(.secondary) }
                                    ChatDefaultsSettingsPanel(chat: chat, isAvailable: isChatContextValid).disabled(!isChatContextValid())
                                }.padding(20)
                            } else { unavailableChat.padding(20) }
                        }
                    case .voice:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                Toggle(text("endSound"), isOn: Binding(
                                    get: { model.chatDisplaySettings.preferences.endSound == true },
                                    set: { value in var next = model.chatDisplaySettings.preferences; next.endSound = value; model.chatDisplaySettings.update(next) }))
                                    .disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                                    .accessibilityIdentifier("chat-display-end-sound")
                                if let chat { ChatSpeechSettingsPanel(chat: chat).disabled(!isChatContextValid()) } else { unavailableChat }
                            }.padding(20)
                        }
                    case .assistance:
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                Text(title(.assistance)).font(.headline)
                                WorkflowKeyboardSettings(state: model.chatDisplaySettings)
                                Divider()
                                WorkbenchPicker(text("sendShortcut"), selection: Binding(
                                    get: { model.chatDisplaySettings.preferences.sendShortcut },
                                    set: { value in var next = model.chatDisplaySettings.preferences; next.sendShortcut = value; model.chatDisplaySettings.update(next) })) {
                                        WorkbenchChoice("Command–Return", value:ChatDisplayPreferences.SendShortcut.commandReturn)
                                        WorkbenchChoice(text("return"), value:ChatDisplayPreferences.SendShortcut.return)
                                    }.accessibilityIdentifier("chat-display-send-shortcut")
                                    .disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                                Text(text("inputHelp2"))
                                Divider()
                                Text(text("canvas")).font(.headline)
                                HStack {
                                    Text(text("wheelSpeed")).workbenchHelp("WORKSPACE-ZOOM-SPEED")
                                    Spacer()
                                    Text(String(format: "%.2f×", model.chatDisplaySettings.preferences.canvasNavigation?.wheelSpeed ?? 1))
                                        .monospacedDigit()
                                }
                                HStack {
                                    Text(text("slow"))
                                    Slider(value: Binding(get: { model.chatDisplaySettings.preferences.canvasNavigation?.wheelSpeed ?? 1 },
                                        set: { value in
                                            var next = model.chatDisplaySettings.preferences
                                            next.canvasNavigation = .init(wheelSpeed: value)
                                            model.chatDisplaySettings.update(next)
                                        }), in: WorkflowCanvasNavigationPreferences.speedRange)
                                        .accessibilityIdentifier("canvas-wheel-speed")
                                        .accessibilityLabel(text("wheelSpeed"))
                                    Text(text("fast"))
                                    Button(text("resetWheelSpeed")) {
                                        var next = model.chatDisplaySettings.preferences; next.canvasNavigation = .init()
                                        model.chatDisplaySettings.update(next)
                                    }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                                }.disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                                Text(text("canvasHelp"))
                            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                        }
        }
    }
    private var navigation: some View {
        let ink = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor
        return VStack(alignment: .leading, spacing: 2) {
            Text(workflowText(language, "childPanel.name.settings"))
                .workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold)
                .padding(.top, 10).padding(.horizontal, 10).padding(.bottom, 8)
            ForEach(Section.allCases, id: \.self) { section in
                Button { visited.insert(section); selected = section } label: {
                    Text(title(section)).fontWeight(selected == section ? .semibold : .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SettingsNavigationButtonStyle(ink: ink, opacity: selected == section ? 0.18 : 0))
                .accessibilityIdentifier("settings-" + section.rawValue)
                .accessibilityAddTraits(selected == section ? .isSelected : [])
            }
            Spacer(minLength: 4)
            if let searchTargetLabel {
                Text(searchTargetLabel).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            Button(text("done"), action: dismiss)
                .buttonStyle(SettingsNavigationButtonStyle(ink: ink, opacity: 0.10))
                .accessibilityIdentifier("child-panel-close")
        }
        .padding(6).frame(width: 196)
        .background(ink.opacity(WorkbenchDesign.Ink.block), in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock))
        .accessibilityElement(children: .contain).accessibilityIdentifier("settings-navigation")
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            navigation
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title(selected)).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold)
                    Spacer()
                    WorkbenchFeatureGuideButton(store: featureHelp)
                }.padding(.horizontal, 6)
                if chat != nil && !isChatContextValid() {
                    Text(text("targetChanged2")).foregroundStyle(.red).padding(.horizontal, 6)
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
                            .tint(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).accentColor)
                            .disabled(selected != section),
                            visible: selected == section, identifier: "settings-page-" + section.rawValue)
                            .allowsHitTesting(selected == section).accessibilityHidden(selected != section)
                    }

                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(.top, 8).padding(.trailing, 4)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.workbenchHelpStore, featureHelp)
            .workbenchSheet(item: $featureHelp.presentation, title: workflowText(nil, "childPanel.name.help")) { WorkbenchFeatureGuide(presentation: $0, store: featureHelp).environment(\.dLanguageStore, language) }
            .workbenchTheme(paintsCanvas: false)
            .environment(\.dLanguageStore, language)
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(model.chatDisplaySettings.preferences.preferredColorScheme)

    }
}


private struct SettingsNavigationButtonStyle: ButtonStyle {
    let ink: Color
    let opacity: Double
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetRow, style: .continuous)
        configuration.label
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(ink.opacity(opacity), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: ink))
    }
}
