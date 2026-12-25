import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ChatDisplayPreferencesPanel: View {
    let state: ChatDisplayPreferencesState
    @Environment(\.dLanguageStore) private var language
    @Environment(\.colorScheme) private var hostScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private var supportsNativeGlass: Bool {
        WorkbenchResolvedAppearance(preferences: state.preferences, scheme: hostScheme,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency,
            increasedContrast: contrast == .increased).nativeGlass
    }
    @State private var previewGroup = UUID().uuidString
    private var glassPreview: WorkbenchGlassPreview { .forOwner(state) }
    @State private var motionDraft: Double?
    @State private var blendDraft: Double?
    @State private var choosingWallpaper = false
    @State private var selectionTask: Task<Void, Never>?
    @State private var wallpaperThumbnail: CGImage?
    @State private var thumbnailURL: URL?
    @State private var wallpaperPanel: NSOpenPanel?
    @State private var selectionTicket = UUID()
    @State private var paletteExpanded = false
    @State private var editingScheme: ColorScheme = .light
    @State private var hexDrafts: [String: String] = [:]

    private enum PaletteField: String, CaseIterable {
        case foreground, secondary, canvas, panel, accent

        func value(in palette: WorkbenchPalette) -> String {
            switch self {
            case .foreground: palette.foreground
            case .secondary: palette.secondary
            case .canvas: palette.canvas
            case .panel: palette.panel
            case .accent: palette.accent
            }
        }

        func set(_ value: String, in palette: inout WorkbenchPalette) {
            switch self {
            case .foreground: palette.foreground = value
            case .secondary: palette.secondary = value
            case .canvas: palette.canvas = value
            case .panel: palette.panel = value
            case .accent: palette.accent = value
            }
        }
    }

    private func wording(_ en: String = "", _ zh: String = "") -> String {
        language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en
    }

    private func label(_ key: String, _ en: String = "", _ zh: String = "") -> String {
        workflowText(language, "refinement.appearance." + key, fallback: wording(en, zh))
    }

    private func issueLabel(_ issue: String) -> String {
        if issue == "invalid color or transparency" {
            return label("contrast.invalid")
        }
        let parts = issue.components(separatedBy: " on ")
        guard parts.count == 2 else { return issue }
        let ink: String
        switch parts[0] {
        case "foreground": ink = label("contrast.foreground")
        case "secondary": ink = label("contrast.secondary")
        case "accent": ink = label("contrast.accent")
        default: return issue
        }
        let background: String
        switch parts[1] {
        case "canvas": background = label("contrast.canvas")
        case "panel": background = label("contrast.panel")
        case "opaque panel": background = label("contrast.opaquePanel")
        default: return issue
        }
        return workflowText(language, "refinement.appearance.contrast.pair",
                            fallback: workflowText(language, "refinement.appearance.contrast.pair"),
                            arguments: ["ink": ink, "background": background])
    }

    @discardableResult
    private func change(_ edit: (inout ChatDisplayPreferences) -> Void) -> Bool {
        var candidate = state.preferences
        edit(&candidate)
        return state.update(candidate)
    }

    private var selectedPalette: WorkbenchPalette {
        state.preferences.resolvedAppearance.palette(for: editingScheme)
    }

    private func draftKey(_ field: PaletteField) -> String {
        "\(editingScheme == .dark ? "dark" : "light").\(field.rawValue)"
    }

    private func editHex(_ field: PaletteField, value: String) {
        let key = draftKey(field)
        hexDrafts[key] = value
        guard WorkbenchPalette.isValidHex(value) else { return }
        let normalized = value.uppercased()
        if change({ preferences in
            var appearance = preferences.resolvedAppearance
            if editingScheme == .dark {
                field.set(normalized, in: &appearance.dark)
            } else {
                field.set(normalized, in: &appearance.light)
            }
            preferences.appearance = appearance
        }) {
            hexDrafts.removeValue(forKey: key)
        }
    }

    private func paletteColor(_ hex: String) -> Color {
        guard let value = UInt32(hex.dropFirst(), radix: 16) else { return .clear }
        return Color(.sRGB, red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255, opacity: 1)
    }

    private func paletteField(_ field: PaletteField) -> some View {
        let key = draftKey(field)
        let draft = hexDrafts[key]
        let title = label("palette." + field.rawValue)
        return VStack(alignment: .leading) {
            WorkbenchSettingRow(title) {
                HStack {
                    ColorPicker(title, selection: Binding(get: { paletteColor(field.value(in: selectedPalette)) }, set: { value in
                        guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                        editHex(field, value: String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                            Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded())))
                    }), supportsOpacity: false).labelsHidden()
                    TextField(title, text: Binding(
                        get: { hexDrafts[key] ?? field.value(in: selectedPalette) },
                        set: { editHex(field, value: $0) }))
                        .textFieldStyle(WorkbenchGlassTextFieldStyle())
                        .frame(maxWidth: CGFloat(state.preferences.textPointSize) * 8)
                        .accessibilityLabel(title)
                        .accessibilityIdentifier("workbench-\(key)")
                }
            }
            if let draft, !WorkbenchPalette.isValidHex(draft) {
                Text(label("palette.invalid")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
            }
        }
    }

    private func appearancePreview(for scheme: ColorScheme) -> some View {
        let palette = state.preferences.resolvedAppearance.palette(for: scheme)
        let radius = WorkbenchDesign.Radius.sheetBlock
        let points = CGFloat(state.preferences.textPointSize)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text(label("preview.title")).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.dividerGap) {
                Text(label("preview.heading"))
                    .workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold).foregroundStyle(palette.foregroundColor)
                Text(label("preview.body")).foregroundStyle(palette.secondaryColor)
                Text(label("preview.link")).foregroundStyle(palette.accentColor)
            }
            .padding(WorkbenchDesign.Space.contentInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .workbenchPanel(cornerRadius: radius)
            // Keep text out of other samples' glass edges and backdrop sampling.
            HStack(spacing: WorkbenchDesign.Space.contentInset) {
                ForEach(["node", "result"], id: \.self) { sample in
                    Text(label("preview." + sample))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, WorkbenchDesign.Space.block)
                        .padding(.vertical, points * 2.5)
                        .frame(maxWidth: points * 12)
                        .workbenchPanel(cornerRadius: radius)
                        .workbenchSurface(.node, group: previewGroup + ":" + sample)
                }
            }.frame(maxWidth: .infinity)
            VStack(spacing: WorkbenchDesign.Space.compactInset) {
                HStack {
                    Text(label("preview.tools"))
                    Spacer()
                    WorkbenchMenu(label("preview.menu")) {
                        WorkbenchMenuAction(label("preview.fake")) { }
                        WorkbenchSubmenu(label("preview.submenu")) {
                            WorkbenchMenuAction(label("preview.fake")) { }
                        }
                    }
                }.padding(WorkbenchDesign.Space.block).workbenchPanel(cornerRadius: radius).workbenchSurface(.scrollEdge)
                WorkbenchScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        ForEach(1...12, id: \.self) { index in
                            Text(label("preview.row") + " " + String(index)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(WorkbenchDesign.Space.block)
                }.frame(height: points * 6)
            }.environment(\.workbenchSurfaceGroup, previewGroup + ":scroll")
        }
        .foregroundStyle(palette.foregroundColor)
        .environment(\.chatDisplayPreferences, previewPreferences(for: scheme))
        .environment(\.colorScheme, scheme)
        .padding(WorkbenchDesign.Space.contentInset)
        .background(palette.canvasColor, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-appearance-preview")
    }

    func previewPreferences(for scheme: ColorScheme) -> ChatDisplayPreferences {
        var candidate = glassPreview.applying(to: state.preferences)
        // The advanced palette is a local preview, never a persisted theme change.
        candidate.theme = scheme == .dark ? .dark : .light
        var appearance = candidate.resolvedAppearance
        if let motionDraft { appearance.motion = motionDraft }
        if let blendDraft { appearance.backgroundTransparency = blendDraft }
        candidate.appearance = appearance
        return candidate
    }

    private func changeLocal(_ edit: (inout WorkbenchLocalAppearance) -> Void) {
        change { candidate in
            var appearance = candidate.resolvedAppearance
            var local = appearance.local ?? WorkbenchLocalAppearance()
            edit(&local); appearance.local = local; candidate.appearance = appearance
        }
    }

    private func chooseWallpaper() {
        guard !choosingWallpaper else { return }
        choosingWallpaper = true
        let ticket = UUID(); selectionTicket = ticket
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]; panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = workflowText(language, "chat.displayPreferencesPanel.chooseAStaticImageForDSCanvasYourOriginal")
        wallpaperPanel = panel
        selectionTask = Task { @MainActor in
            defer { if selectionTicket == ticket { choosingWallpaper = false; wallpaperPanel = nil; selectionTask = nil } }
            guard await panel.begin() == .OK, let url = panel.url,
                  selectionTicket == ticket, !Task.isCancelled else { return }
            await state.importWallpaper(url)
        }
    }

    private var wallpaperPreview: some View {
        // This preview shares the bounded, owned wallpaper already prepared for the workbench.
        let palette = state.preferences.resolvedAppearance.palette(for: hostScheme)
        let url = state.wallpaperURL()
        let cached = state.backgroundTextures.entry
        let image = cached?.url == url ? cached?.image : (thumbnailURL == url ? wallpaperThumbnail : nil)
        return RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock).fill(palette.canvasColor)
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            }
            .task(id: url) {
                guard let url, cached?.url != url else { return }
                let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let source = CGImageSourceCreateWithURL(url as CFURL,
                              [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 192] as CFDictionary)
                }.value
                guard !Task.isCancelled, state.wallpaperURL() == url else { return }
                thumbnailURL = url
                wallpaperThumbnail = thumbnail
            }
            .aspectRatio(WorkbenchDesign.Sheet.swatchWidth / WorkbenchDesign.Sheet.swatchHeight, contentMode: .fit)
            .frame(maxWidth: WorkbenchDesign.Sheet.swatchWidth)
            .clipShape(RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.sheetBlock, style: .continuous))
            .accessibilityHidden(true)
    }

    private func glassSlider(_ title: String, value: Double, draft: ReferenceWritableKeyPath<WorkbenchGlassPreview, Double?>,
                             setting: WritableKeyPath<WorkbenchLocalAppearance, Double?>, help: String,
                             note: String? = nil) -> some View {
        let preview = glassPreview
        let percent = WorkbenchDisplayFormat.percent(Int(((preview[keyPath: draft] ?? value) * 100).rounded()), language: language)
        return WorkbenchSettingRow(WorkbenchDisplayFormat.labelValue(title, percent, language: language), note: note) {
            WorkbenchSettingSlider(title: title, value: value, preview: { preview[keyPath: draft] = $0 }) { next in
                guard supportsNativeGlass else { return }
                changeLocal { $0[keyPath: setting] = next }
            }
            .accessibilityValue(percent).workbenchHelp(help)
            .disabled(!supportsNativeGlass)
        }
    }

    private func panelText(_ key: String) -> String {
        workflowText(language, "chat.displayPreferencesPanel." + key)
    }

    private var canvasSettings: some View {
        let local = state.preferences.resolvedAppearance.local ?? .init()
        let canvas = workflowText(language, "refinement.appearance.palette.canvas")
        let material = panelText("panelMaterial")
        return Section(panelText("canvasAndPanels")) {
            VStack(alignment: .leading) {
                WorkbenchSettingRow(canvas, note: panelText("theCanvasDefaultsToASolidColorYouCanChoose")) {
                    HStack {
                        Text(panelText(state.preferences.appearance?.local?.wallpaper == nil ? "solidColor" : "localImage"))
                        wallpaperPreview
                    }
                }
                if state.wallpaperPreparing { ProgressView().controlSize(.small) }
                if state.wallpaperIssue {
                    Text(panelText("theCanvasImageCouldNotBePreparedOrReadYour")).workbenchSettingNote()
                }
            }
            WorkbenchActionRow(panelText("chooseBackgroundImage"), icon: "photo", action: chooseWallpaper)
                .workbenchHelp("SETTINGS-WALLPAPER")
                .disabled(choosingWallpaper || state.wallpaperPreparing || state.appearanceDirectory == nil)
            WorkbenchActionRow(panelText("restoreSolidColor"), icon: "arrow.counterclockwise", opens: false) {
                state.restoreSolidCanvas()
            }.workbenchHelp("SETTINGS-SOLID")
            WorkbenchSettingRow(material, note: state.preferences.appearance?.local == nil
                ? panelText("yourPreviousCanvasColorBlendIsPreservedUntilYouChoose") : nil) {
                WorkbenchSettingPicker(material, selection: Binding(
                    get: { state.preferences.appearance?.local?.material ?? .solid },
                    set: { value in changeLocal { $0.material = value } })) {
                        WorkbenchChoice(panelText("appLocalGlass"), value: WorkbenchLocalAppearance.Material.glass)
                        WorkbenchChoice(panelText("solid"), value: WorkbenchLocalAppearance.Material.solid)
                    }.workbenchHelp("SETTINGS-MATERIAL")
            }
            glassSlider(panelText("baseTint"), value: local.resolvedTint,
                        draft: \.tint, setting: \.tint, help: "SETTINGS-AMOUNT")
            glassSlider(consistencyText(language, "SETTINGS-TRANSPARENCY"), value: local.resolvedTransparency,
                        draft: \.transparency, setting: \.transparency, help: "SETTINGS-TRANSPARENCY",
                        note: panelText("glassHelp"))
            WorkbenchActionRow(panelText("restoreGlassDefaults"), icon: "arrow.counterclockwise", opens: false) {
                glassPreview.tint = nil
                glassPreview.transparency = nil
                changeLocal { $0.tint = nil; $0.transparency = nil }
            }.workbenchHelp("SETTINGS-READABILITY").disabled(!supportsNativeGlass)
            appearancePreview(for: state.preferences.preferredColorScheme ?? hostScheme)
        }.disabled(state.hasInvalidStoredRecord)
    }

    private var effectSettings: some View {
        let appearance = state.preferences.resolvedAppearance
        return Section(label("effects")) {
            if state.preferences.appearance?.local == nil {
                let value = WorkbenchDisplayFormat.percent(Int(((blendDraft ?? appearance.backgroundTransparency) * 100).rounded()), language: language)
                WorkbenchSettingRow(WorkbenchDisplayFormat.labelValue(label("backgroundTransparency"), value, language: language),
                                    note: label("backgroundBlendHint")) {
                    WorkbenchSettingSlider(title: label("backgroundTransparency"), value: appearance.backgroundTransparency,
                        preview: { blendDraft = $0 }) { value in
                            change { preferences in
                                var appearance = preferences.resolvedAppearance
                                appearance.backgroundTransparency = value
                                preferences.appearance = appearance
                            }
                        }
                        .accessibilityLabel(label("backgroundTransparency")).accessibilityValue(value)
                        .accessibilityIdentifier("workbench-background-transparency")
                        .help(label("backgroundBlendHint"))
                }
            }
            let value = WorkbenchDisplayFormat.percent(Int(((motionDraft ?? appearance.motion) * 100).rounded()), language: language)
            WorkbenchSettingRow(WorkbenchDisplayFormat.labelValue(label("motion"), value, language: language)) {
                WorkbenchSettingSlider(title: label("motion"), value: appearance.motion, preview: { motionDraft = $0 }) { value in
                    change { preferences in
                        var appearance = preferences.resolvedAppearance
                        appearance.motion = value
                        preferences.appearance = appearance
                    }
                }
                .accessibilityLabel(label("motion")).accessibilityValue(value)
                .accessibilityIdentifier("workbench-motion").workbenchHelp("SETTINGS-MOTION")
            }
            WorkbenchSettingRow(label("lightweight"), note: label("performanceNote")) {
                Toggle(label("lightweight"), isOn: Binding(
                    get: { state.preferences.resolvedAppearance.lightweight },
                    set: { value in change { preferences in
                        var appearance = preferences.resolvedAppearance
                        appearance.lightweight = value
                        preferences.appearance = appearance
                    } }))
                    .labelsHidden().accessibilityIdentifier("workbench-lightweight")
            }
        }.disabled(state.hasInvalidStoredRecord)
    }

    private var textSettings: some View {
        Section(consistencyText(language, "copy.textDisplay")) {
            WorkbenchSettingRow(label("textSize")) {
                HStack {
                    Text(WorkbenchDisplayFormat.points(state.preferences.textPointSize, language: language)).monospacedDigit()
                    Stepper(label("textSize"), value: Binding(get: { state.preferences.textPointSize },
                        set: { value in change { $0.textPointSize = value } }), in: 12...28)
                        .labelsHidden().accessibilityIdentifier("chat-display-text-size")
                }
            }
            WorkbenchSettingRow(label("transcriptWidth")) {
                HStack {
                    Text(WorkbenchDisplayFormat.points(state.preferences.transcriptWidth, language: language)).monospacedDigit()
                    Stepper(label("transcriptWidth"), value: Binding(get: { state.preferences.transcriptWidth },
                        set: { value in change { $0.transcriptWidth = value } }), in: 480...1100, step: 20)
                        .labelsHidden().accessibilityIdentifier("chat-display-transcript-width")
                }
            }
            WorkbenchSettingRow(label("wrapCode")) {
                Toggle(label("wrapCode"), isOn: Binding(
                    get: { state.preferences.wrapsCode }, set: { value in change { $0.wrapsCode = value } }))
                    .labelsHidden().accessibilityIdentifier("chat-display-code-wrap")
            }
        }.disabled(state.hasInvalidStoredRecord)
    }

    private var paletteSettings: some View {
        DisclosureGroup(consistencyText(language, "copy.advancedColors"), isExpanded: $paletteExpanded) {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                Text(label("colors")).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                WorkbenchSettingRow(label("editingPalette")) {
                    WorkbenchSettingPicker(label("editingPalette"), selection: $editingScheme) {
                        WorkbenchChoice(label("light"), value: ColorScheme.light)
                        WorkbenchChoice(label("dark"), value: ColorScheme.dark)
                    }.accessibilityIdentifier("workbench-palette-selection")
                }
                ForEach(PaletteField.allCases, id: \.self) { field in
                    WorkbenchDivider()
                    paletteField(field)
                }
                let issues = selectedPalette.contrastIssues(
                    backgroundTransparency: state.preferences.resolvedAppearance.backgroundTransparency)
                if !issues.isEmpty {
                    Text(label("contrast.low") +
                         issues.map(issueLabel).joined(separator: label("contrast.separator")))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("workbench-low-contrast")
                }
                if paletteExpanded { appearancePreview(for: editingScheme) }
                WorkbenchActionRow(label("resetPalette"), icon: "arrow.counterclockwise", opens: false) {
                    let scheme = editingScheme
                    if change({ preferences in
                        var appearance = preferences.resolvedAppearance
                        appearance.resetPalette(for: scheme)
                        preferences.appearance = appearance
                    }) {
                        hexDrafts = hexDrafts.filter { !$0.key.hasPrefix(scheme == .dark ? "dark." : "light.") }
                    }
                }
                .accessibilityIdentifier("workbench-palette-reset")
            }
            .disabled(state.hasInvalidStoredRecord)
        }
    }

    var body: some View {
        WorkbenchSheetForm {
            if state.hasInvalidStoredRecord {
                VStack(alignment: .leading) {
                    Text(label("invalidRecord"))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("chat-display-invalid-record")
                    WorkbenchActionRow(label("resetSettings"), icon: "arrow.counterclockwise", opens: false) {
                        state.reset()
                    }.accessibilityIdentifier("chat-display-reset")
                }
            }
            Section {
                WorkbenchSettingRow(label("theme")) {
                    WorkbenchSettingPicker(label("theme"), selection: Binding(
                        get: { state.preferences.theme }, set: { value in change { $0.theme = value } })) {
                            WorkbenchChoice(label("system"), value: ChatDisplayPreferences.Theme.system)
                            WorkbenchChoice(label("light"), value: ChatDisplayPreferences.Theme.light)
                            WorkbenchChoice(label("dark"), value: ChatDisplayPreferences.Theme.dark)
                        }
                        .accessibilityIdentifier("chat-display-theme").workbenchHelp("SETTINGS-THEME")
                }
            }.disabled(state.hasInvalidStoredRecord)
            canvasSettings
            effectSettings
            textSettings
            paletteSettings
        }
        .onAppear { if state.preferences.theme == .dark { editingScheme = .dark } }
        .onDisappear {
            selectionTicket = UUID(); selectionTask?.cancel(); selectionTask = nil
            wallpaperPanel?.cancel(nil); wallpaperPanel = nil; choosingWallpaper = false
            state.cancelWallpaperPreparation()
        }
    }
}
