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
    private var supportsReadability: Bool {
        WorkbenchResolvedAppearance(preferences: state.preferences, scheme: hostScheme,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency,
            increasedContrast: contrast == .increased).nativeGlass
    }
    @State private var previewGroup = UUID().uuidString
    @State private var glassStrength: Double?
    @State private var enhancement: Double?
    @State private var motionDraft: Double?
    @State private var blendDraft: Double?
    @State private var choosingWallpaper = false
    @State private var selectionTask: Task<Void, Never>?
    @State private var wallpaperThumbnail: CGImage?
    @State private var thumbnailURL: URL?
    @State private var wallpaperPanel: NSOpenPanel?
    @State private var selectionTicket = UUID()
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
        return VStack(alignment: .leading, spacing: 3) {
            ColorPicker(title, selection: Binding(get: { paletteColor(field.value(in: selectedPalette)) }, set: { value in
                guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                editHex(field, value: String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded())))
            }), supportsOpacity: false)
            TextField(title, text: Binding(
                get: { hexDrafts[key] ?? field.value(in: selectedPalette) },
                set: { editHex(field, value: $0) }))
                .textFieldStyle(WorkbenchGlassTextFieldStyle())
                .accessibilityLabel(title)
                .accessibilityIdentifier("workbench-\(key)")
            if let draft, !WorkbenchPalette.isValidHex(draft) {
                Text(label("palette.invalid"))
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func appearancePreview(for scheme: ColorScheme) -> some View {
        let palette = state.preferences.resolvedAppearance.palette(for: scheme)
        return VStack(alignment: .leading, spacing: 8) {
            Text(label("preview.title")).font(.caption.weight(.semibold))
            VStack(alignment: .leading, spacing: 5) {
                Text(label("preview.heading"))
                    .font(.headline).foregroundStyle(palette.foregroundColor)
                Text(label("preview.body"))
                    .font(.subheadline).foregroundStyle(palette.secondaryColor)
                Text(label("preview.link"))
                    .font(.subheadline).foregroundStyle(palette.accentColor)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .workbenchPanel(cornerRadius: 12)
            HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    Text(label("preview.node")).padding(12)
                        .frame(width: 140, height: 76).workbenchPanel(cornerRadius: 12)
                        .workbenchSurface(.node, group: previewGroup + ":back")
                    Text(label("preview.result")).padding(12)
                        .frame(width: 140, height: 76).workbenchPanel(cornerRadius: 12)
                        .workbenchSurface(.node, group: previewGroup + ":front").offset(x: 26, y: 26)
                }.frame(width: 170, height: 110)
                VStack(spacing: 0) {
                    HStack {
                        Text(label("preview.tools"))
                        Spacer()
                        WorkbenchMenu(label("preview.menu")) {
                            WorkbenchMenuAction(label("preview.fake")) { }
                            WorkbenchSubmenu(label("preview.submenu")) {
                                WorkbenchMenuAction(label("preview.fake")) { }
                            }
                        }
                    }.padding(8).workbenchPanel(cornerRadius: 0).workbenchSurface(.scrollEdge)
                    WorkbenchScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(1...12, id: \.self) { index in
                                Text(label("preview.row") + " " + String(index)).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding(8)
                    }.frame(height: 70)
                }.environment(\.workbenchSurfaceGroup, previewGroup + ":scroll")
            }
        }
        .environment(\.chatDisplayPreferences, previewPreferences(for: scheme))
        .environment(\.colorScheme, scheme)
        .padding(12)
        .background(palette.canvasColor, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-appearance-preview")
    }

    func previewPreferences(for scheme: ColorScheme) -> ChatDisplayPreferences {
        var candidate = state.preferences
        // The advanced palette is a local preview, never a persisted theme change.
        candidate.theme = scheme == .dark ? .dark : .light
        var appearance = candidate.resolvedAppearance
        if let glassStrength { var local = appearance.local ?? .init(); local.strength = glassStrength; appearance.local = local }
        if let enhancement { var settings = appearance.resolvedReadability; settings.amount = enhancement; appearance.readability = settings }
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
        return RoundedRectangle(cornerRadius: WorkbenchDesign.Sheet.swatchRadius).fill(palette.canvasColor)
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
            .frame(width: WorkbenchDesign.Sheet.swatchWidth, height: WorkbenchDesign.Sheet.swatchHeight)
            .clipShape(RoundedRectangle(cornerRadius: WorkbenchDesign.Sheet.swatchRadius, style: .continuous))
            .accessibilityHidden(true)
    }

    private var canvasSettings: some View {
        Section(workflowText(language, "chat.displayPreferencesPanel.canvasAndPanels")) {
            LabeledContent(workflowText(language, "refinement.appearance.palette.canvas"),
                value: state.preferences.appearance?.local?.wallpaper == nil
                    ? workflowText(language, "chat.displayPreferencesPanel.solidColor") : workflowText(language, "chat.displayPreferencesPanel.localImage"))
            Text(workflowText(language, "chat.displayPreferencesPanel.theCanvasDefaultsToASolidColorYouCanChoose"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                wallpaperPreview
                Button(workflowText(language, "chat.displayPreferencesPanel.chooseBackgroundImage"), action: chooseWallpaper).workbenchHelp("SETTINGS-WALLPAPER")
                    .disabled(choosingWallpaper || state.wallpaperPreparing || state.appearanceDirectory == nil)
                Button(workflowText(language, "chat.displayPreferencesPanel.restoreSolidColor")) { state.restoreSolidCanvas() }.workbenchHelp("SETTINGS-SOLID")
            }
            if state.wallpaperPreparing { ProgressView().controlSize(.small) }
            if state.wallpaperIssue {
                Text(workflowText(language, "chat.displayPreferencesPanel.theCanvasImageCouldNotBePreparedOrReadYour"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            WorkbenchPicker(workflowText(language, "chat.displayPreferencesPanel.panelMaterial"), selection: Binding(
                get: { state.preferences.appearance?.local?.material ?? .solid },
                set: { value in changeLocal { $0.material = value } })) {
                    WorkbenchChoice(workflowText(language, "chat.displayPreferencesPanel.appLocalGlass"), value:WorkbenchLocalAppearance.Material.glass)
                    WorkbenchChoice(workflowText(language, "chat.displayPreferencesPanel.solid"), value:WorkbenchLocalAppearance.Material.solid)
                }.workbenchHelp("SETTINGS-MATERIAL")
            if state.preferences.appearance?.local == nil {
                Text(workflowText(language, "chat.displayPreferencesPanel.yourPreviousCanvasColorBlendIsPreservedUntilYouChoose"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(workflowText(language, "chat.displayPreferencesPanel.glassTint"))
            WorkbenchValueSlider(value: state.preferences.resolvedAppearance.local?.strength ?? 0.55,
                label: workflowText(language, "chat.displayPreferencesPanel.glassClarityTint"), preview: { glassStrength = $0 },
                commit: { value in changeLocal { $0.strength = value } }).workbenchHelp("SETTINGS-TRANSPARENCY").frame(height: 24)
                .disabled(state.preferences.appearance?.local?.material != .glass)
            Button(workflowText(language, "chat.displayPreferencesPanel.resetGlassTint")) { glassStrength = nil; changeLocal { $0.strength = 0.55 } }
            Toggle(consistencyText(language, "SETTINGS-READABILITY"), isOn: Binding(
                get: { state.preferences.resolvedAppearance.resolvedReadability.enabled },
                set: { enabled in change { candidate in
                    var appearance = candidate.resolvedAppearance
                    var settings = appearance.resolvedReadability; settings.enabled = enabled
                    appearance.readability = settings; candidate.appearance = appearance
                } })).workbenchHelp("SETTINGS-READABILITY").disabled(!supportsReadability)
            Text(consistencyText(language, "copy.readabilityHelp")).font(.caption).foregroundStyle(.secondary)
            Text(consistencyText(language, "SETTINGS-AMOUNT"))
            WorkbenchValueSlider(value: state.preferences.resolvedAppearance.resolvedReadability.amount,
                label: consistencyText(language, "SETTINGS-AMOUNT"), preview: { enhancement = $0 },
                commit: { value in change { candidate in
                    var appearance = candidate.resolvedAppearance
                    var settings = appearance.resolvedReadability; settings.amount = value
                    appearance.readability = settings; candidate.appearance = appearance
                } }).workbenchHelp("SETTINGS-AMOUNT").frame(height: 24)
                .disabled(!state.preferences.resolvedAppearance.resolvedReadability.enabled || !supportsReadability)
            appearancePreview(for: state.preferences.preferredColorScheme ?? hostScheme)
        }.disabled(state.hasInvalidStoredRecord)
    }

    var body: some View {
        WorkbenchSheetForm {
            if state.hasInvalidStoredRecord {
                Text(label("invalidRecord"))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("chat-display-invalid-record")
                Button(label("resetSettings")) { state.reset() }
                    .accessibilityIdentifier("chat-display-reset")
            }

            Section {
            WorkbenchPicker(label("theme"), selection: Binding(
                get: { state.preferences.theme }, set: { value in change { $0.theme = value } })) {
                    WorkbenchChoice(label("system"), value:ChatDisplayPreferences.Theme.system)
                    WorkbenchChoice(label("light"), value:ChatDisplayPreferences.Theme.light)
                    WorkbenchChoice(label("dark"), value:ChatDisplayPreferences.Theme.dark)
                }
                .accessibilityIdentifier("chat-display-theme").workbenchHelp("SETTINGS-THEME")

            }.disabled(state.hasInvalidStoredRecord)

            canvasSettings

            Section(label("effects")) {
                if state.preferences.appearance?.local == nil {
                VStack(alignment: .leading) {
                    let value = WorkbenchDisplayFormat.percent(Int(state.preferences.resolvedAppearance.backgroundTransparency * 100), language: language)
                    Text(WorkbenchDisplayFormat.labelValue(label("backgroundTransparency"), value, language: language))
                    WorkbenchValueSlider(value: state.preferences.resolvedAppearance.backgroundTransparency,
                        label: label("backgroundTransparency"), preview: { blendDraft = $0 },
                        commit: { value in change { preferences in
                            var appearance = preferences.resolvedAppearance; appearance.backgroundTransparency = value; preferences.appearance = appearance
                        } }).frame(height: 24)
                        .accessibilityLabel(label("backgroundTransparency"))
                        .accessibilityValue(value)
                        .accessibilityIdentifier("workbench-background-transparency")
                        .help(label("backgroundBlendHint"))
                }
                }
                VStack(alignment: .leading) {
                    let value = WorkbenchDisplayFormat.percent(Int(state.preferences.resolvedAppearance.motion * 100), language: language)
                    Text(WorkbenchDisplayFormat.labelValue(label("motion"), value, language: language))
                    WorkbenchValueSlider(value: state.preferences.resolvedAppearance.motion,
                        label: label("motion"), preview: { motionDraft = $0 },
                        commit: { value in change { preferences in
                            var appearance = preferences.resolvedAppearance; appearance.motion = value; preferences.appearance = appearance
                        } }).frame(height: 24)
                        .accessibilityLabel(label("motion"))
                        .accessibilityValue(value)
                        .accessibilityIdentifier("workbench-motion").workbenchHelp("SETTINGS-MOTION")
                }
                Toggle(label("lightweight"), isOn: Binding(
                    get: { state.preferences.resolvedAppearance.lightweight },
                    set: { value in change { preferences in
                        var appearance = preferences.resolvedAppearance
                        appearance.lightweight = value
                        preferences.appearance = appearance
                    } }))
                    .accessibilityIdentifier("workbench-lightweight")
                Text(label("performanceNote"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(state.hasInvalidStoredRecord)
            Section(consistencyText(language, "copy.textDisplay")) {
            Stepper(value: Binding(get: { state.preferences.textPointSize },
                                   set: { value in change { $0.textPointSize = value } }), in: 12...28) {
                Text(WorkbenchDisplayFormat.labelValue(label("textSize"),
                    WorkbenchDisplayFormat.points(state.preferences.textPointSize, language: language), language: language))
            }
            .accessibilityIdentifier("chat-display-text-size")

            Stepper(value: Binding(get: { state.preferences.transcriptWidth },
                                   set: { value in change { $0.transcriptWidth = value } }), in: 480...1100, step: 20) {
                Text(WorkbenchDisplayFormat.labelValue(label("transcriptWidth"),
                    WorkbenchDisplayFormat.points(state.preferences.transcriptWidth, language: language), language: language))
            }
            .accessibilityIdentifier("chat-display-transcript-width")

            Toggle(label("wrapCode"), isOn: Binding(
                get: { state.preferences.wrapsCode }, set: { value in change { $0.wrapsCode = value } }))
                .accessibilityIdentifier("chat-display-code-wrap")

            }.disabled(state.hasInvalidStoredRecord)
            DisclosureGroup(consistencyText(language, "copy.advancedColors")) {
            Section(label("colors")) {
                WorkbenchPicker(label("editingPalette"), selection: $editingScheme) {
                    WorkbenchChoice(label("light"), value:ColorScheme.light)
                    WorkbenchChoice(label("dark"), value:ColorScheme.dark)
                }
                .accessibilityIdentifier("workbench-palette-selection")
                ForEach(PaletteField.allCases, id: \.self) { field in
                    paletteField(field)
                }
                let issues = selectedPalette.contrastIssues(
                    backgroundTransparency: state.preferences.resolvedAppearance.backgroundTransparency)
                if !issues.isEmpty {
                    Text(label("contrast.low") +
                         issues.map(issueLabel).joined(separator: label("contrast.separator")))
                        .font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("workbench-low-contrast")
                }
                appearancePreview(for: editingScheme)
                Button(label("resetPalette")) {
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
        .onAppear { if state.preferences.theme == .dark { editingScheme = .dark } }
        .onDisappear {
            selectionTicket = UUID(); selectionTask?.cancel(); selectionTask = nil
            wallpaperPanel?.cancel(nil); wallpaperPanel = nil; choosingWallpaper = false
            state.cancelWallpaperPreparation()
        }
    }
}
