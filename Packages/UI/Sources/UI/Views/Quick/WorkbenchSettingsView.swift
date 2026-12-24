import AppKit
import DWorkbench
import SwiftUI

public enum WorkbenchBuildInfo {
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
        workbenchSheet(isPresented: isPresented, title: workflowText(language, "notices.title")) {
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
    @State private var selected: Section = .appearance
    @State private var visited: Set<Section> = [.appearance]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lowMemoryDecisions) private var lowMemoryDecisions
    @Environment(\.workbenchTips) private var tips
    @Environment(\.workbenchContentClosesSheet) private var contentClosesSheet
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
        case .defaults: CommonText.chat.text(language)
        case .voice: text("voice")
        case .language: text("language")
        case .assistance: text("operation")
        }
    }
    private var unavailableChat: some View {
        Text(text("chatUnavailable2")).foregroundStyle(.workbenchDetail)
    }
    @ViewBuilder private func settingsPage(_ section: Section) -> some View {
        switch section {
                    case .about:
                        WorkbenchSheetForm {
                            Text("D").workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold)
                            Text(verbatim: WorkbenchBuildInfo.formatted(workflowText(language, "build.version")))
                                .textSelection(.enabled).accessibilityIdentifier("settings-about-version")
                            Button(workflowText(language, "notices.title")) { noticesVisible = true }
                                .accessibilityIdentifier("settings-third-party-notices")
                            Button(workflowText(language, "tips.settings")) { tips?.presented = true }
                                .disabled(tips == nil).accessibilityIdentifier("settings-tips")
                        }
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
                                Text(text("filesUnavailable")).font(.caption).foregroundStyle(.workbenchDetail)
                            }
                            Text(text("cacheNote"))
                                .font(.caption).foregroundStyle(.workbenchDetail)
                            if let error = library.errorMessage { WorkbenchIssueText(raw: error, key: library.errorCode, arguments: library.errorArguments).foregroundStyle(.red) }
                        }
                    case .models:
                        WorkbenchSheetForm {
                            if let lowMemoryDecisions {
                                LowMemoryPreferenceControl(owner: lowMemoryDecisions)
                                    .padding(.top, WorkbenchDesign.Sheet.sectionTopInset)
                                    .padding(.bottom, WorkbenchDesign.Space.groupInset)
                            }
                            // The row separator between these two groups gets the
                            // same clearance as the dividers inside the next one.
                            ModelStorageDownloadSettings(model: library)
                                .padding(.top, lowMemoryDecisions == nil ? 0 : WorkbenchDesign.Space.groupInset)
                        }
                    case .network:
                        WorkbenchSheetForm {
                            Text(text("proxyNote")).font(.caption).foregroundStyle(.workbenchDetail)
                            if let chat { ChatSearchCredentialsPanel(chat: chat, isAvailable: isChatContextValid).disabled(!isChatContextValid()) } else { unavailableChat }
                        }
                    case .defaults:
                        WorkbenchSheetForm {
                            if let chat {
                                if let searchTargetLabel { Text(searchTargetLabel).font(.caption).foregroundStyle(.workbenchDetail) }
                                ChatDefaultsSettingsPanel(chat: chat, isAvailable: isChatContextValid).disabled(!isChatContextValid())
                            } else { unavailableChat }
                        }
                    case .voice:
                        WorkbenchSheetForm {
                            Toggle(text("endSound"), isOn: Binding(
                                get: { model.chatDisplaySettings.preferences.endSound == true },
                                set: { value in var next = model.chatDisplaySettings.preferences; next.endSound = value; model.chatDisplaySettings.update(next) }))
                                .disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                                .accessibilityIdentifier("chat-display-end-sound")
                            if let chat { ChatSpeechSettingsPanel(chat: chat).disabled(!isChatContextValid()) } else { unavailableChat }
                        }
                    case .assistance:
                        WorkbenchSheetForm {
                            WorkflowKeyboardSettings(state: model.chatDisplaySettings)
                            WorkbenchPicker(text("sendShortcut"), selection: Binding(
                                get: { model.chatDisplaySettings.preferences.sendShortcut },
                                set: { value in var next = model.chatDisplaySettings.preferences; next.sendShortcut = value; model.chatDisplaySettings.update(next) })) {
                                    WorkbenchChoice("Command–Return", value:ChatDisplayPreferences.SendShortcut.commandReturn)
                                    WorkbenchChoice(text("return"), value:ChatDisplayPreferences.SendShortcut.return)
                                }.accessibilityIdentifier("chat-display-send-shortcut")
                                .disabled(model.chatDisplaySettings.hasInvalidStoredRecord)
                            Text(text("inputHelp2"))
                            SwiftUI.Section(text("canvas")) {
                                HStack {
                                    Text(text("wheelSpeed")).workbenchHelp("WORKSPACE-ZOOM-SPEED")
                                    Spacer()
                                    Text(workflowText(language, "common.format.multiplier", arguments: [
                                        "value": String(format: "%.2f", model.chatDisplaySettings.preferences.canvasNavigation?.wheelSpeed ?? 1.0)
                                    ]))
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
                            }
                        }
        }
    }
    private var navigation: some View {
        let ink = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Sheet.navRowGap) {
            Text(workflowText(language, "childPanel.name.settings"))
                .workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold)
                .padding(.top, WorkbenchDesign.Sheet.navLabelInset).padding(.horizontal, WorkbenchDesign.Sheet.navLabelInset).padding(.bottom, WorkbenchDesign.Sheet.titleBottomInset)
            ForEach(Section.allCases, id: \.self) { section in
                Button { visited.insert(section); selected = section } label: {
                    Text(title(section)).fontWeight(selected == section ? .semibold : .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SettingsNavigationButtonStyle(ink: ink, opacity: selected == section ? WorkbenchDesign.Ink.navigationSelection : 0))
                .accessibilityIdentifier("settings-" + section.rawValue)
                .accessibilityAddTraits(selected == section ? .isSelected : [])
            }
            Spacer(minLength: WorkbenchDesign.Space.compactInset)
            if let searchTargetLabel {
                Text(searchTargetLabel).font(.caption).foregroundStyle(.workbenchDetail).padding(.horizontal, WorkbenchDesign.Space.labelInset)
            }
            if Bundle.main.infoDictionary?["DBuildLabel"] != nil {
                Text(verbatim: WorkbenchBuildInfo.formatted(workflowText(language, "build.settings")))
                    .font(.caption).foregroundStyle(colorScheme == .light ? model.chatDisplaySettings.preferences.resolvedAppearance.light.secondaryColor : ink.opacity(0.45)).textSelection(.enabled)
                    .lineLimit(1).minimumScaleFactor(0.85).accessibilityIdentifier("settings-build-label")
            }
            if contentClosesSheet {
                Button(text("done"), action: dismiss)
                    .buttonStyle(SettingsNavigationButtonStyle(ink: ink, opacity: WorkbenchDesign.Ink.hover))
                    .accessibilityIdentifier("child-panel-close")
            }
        }
        .padding(WorkbenchDesign.Sheet.navInset).frame(width: WorkbenchDesign.Sheet.navWidth)
        .background(ink.opacity(WorkbenchDesign.Ink.block), in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock))
        .accessibilityElement(children: .contain).accessibilityIdentifier("settings-navigation")
    }

    public var body: some View {
        HStack(alignment: .top, spacing: WorkbenchDesign.Sheet.contentInset) {
            navigation
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                HStack {
                    Text(title(selected)).workbenchSheetFont(WorkbenchDesign.Font.sheetTitle, weight: .semibold)
                    Spacer()
                    WorkbenchFeatureGuideButton(store: featureHelp)
                        .background(WorkbenchPanelTitleControl())
                }.padding(.horizontal, WorkbenchDesign.Sheet.headingInset)
                if chat != nil && !isChatContextValid() {
                    Text(text("targetChanged2")).foregroundStyle(.red).padding(.horizontal, WorkbenchDesign.Sheet.headingInset)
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
            }.padding(.top, WorkbenchDesign.Sheet.bodyTopInset).padding(.trailing, WorkbenchDesign.Sheet.bodyTrailingInset)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .preference(key: WorkbenchSettingsSheetPreference.self, value: true)
            .environment(\.workbenchHelpStore, featureHelp)
            .workbenchNoticesSheet(isPresented: $noticesVisible, language: language)
            .workbenchSheet(item: $featureHelp.presentation, title: workflowText(nil, "childPanel.name.help")) { WorkbenchFeatureGuide(presentation: $0, store: featureHelp).environment(\.dLanguageStore, language) }
            .workbenchTheme(paintsCanvas: false)
            .environment(\.dLanguageStore, language)
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(model.chatDisplaySettings.resolvedColorScheme)

    }
}


private struct SettingsNavigationButtonStyle: ButtonStyle {
    let ink: Color
    let opacity: Double
    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(WorkbenchDesign.Radius.sheetRow)
        configuration.label
            .padding(.horizontal, WorkbenchDesign.Sheet.navLabelInset)
            .frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Sheet.navRowHeight)
            .background(ink.opacity(opacity), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: ink))
    }
}
