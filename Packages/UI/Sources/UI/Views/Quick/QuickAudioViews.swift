import DWorkbench
import SwiftUI

@MainActor private func audioText(_ language: UILanguageStore?, _ key: String) -> String {
    workflowText(language, "quick.audio." + key)
}

private func audioFont(_ size: CGFloat, preferences: ChatDisplayPreferences) -> Font {
    .system(size: size * CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body)
}

struct QuickAudioSettings: View {
    @Bindable var quick: QuickGenerationController
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @State private var advanced = false
    @State private var phrase: MelodyPhraseSheet.NoteTarget?

    private var palette: WorkbenchPalette { preferences.resolvedAppearance.palette(for: scheme) }

    var body: some View {
        if let draft = quick.draft, let def = quick.definition,
           QuickAudioPresentation.isDeclaredMusic(draft.node.operationID), !quick.audioRequiresWorkflow {
            let node = draft.node
            let fields = def.fields.filter {
                !["modelID", "prompt"].contains($0.id) && WorkflowParameterPresentation.isVisible($0, node: node)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(fields) { f in
                    if DeclaredFieldRules.editsMelody(f.id, operation: node.operationID) ||
                        DeclaredFieldRules.sampleRate(f.id, operation: node.operationID) != nil {
                        WorkflowFieldEditor(field: f, operationID: node.operationID, nodeID: node.id,
                            pendingTextFocus: .constant(nil), timingText: nil,
                            modelIdentity: node.parameters["modelID"]?.string,
                            value: WorkflowParameterPresentation.value(f, node: node), readOnly: false,
                            modelName: nil, onChange: {
                                guard quick.draft?.id == draft.id, quick.draft?.node.id == node.id else { return }
                                quick.setParameter(f.id, value: $0, draftID: draft.id)
                            })
                            .padding(WorkbenchDesign.Space.contentInset)
                    } else { parameter(f.id, draft: draft) }
                    separator
                }
                QuickCountRow(title: workflowText(language, "quick.field.count"), count: draft.attempts, paintsBlock: false) {
                    quick.setAttempts($0, draftID: draft.id)
                }
            }.id(draft.id)
        } else if let draft = quick.draft, let form = QuickAudioPresentation.form(for: draft), !quick.audioRequiresWorkflow {
            VStack(alignment: .leading, spacing: 0) {
                if form == .timedPrompt {
                    let title = audioText(language, "duration")
                    row(title) {
                        QuickAudioParameterInput(title: title, id: "quick-audio-duration", width: WorkbenchDesign.Control.numberFieldWidth,
                            value: Binding(get: {
                                draft.fieldText["quickDurationSeconds"] ?? QuickAudioPresentation.seconds(
                                    frames: draft.node.parameters["durationFrames"]?.integer ?? 250)
                            }, set: { quick.setAudioDurationSeconds($0, draftID: draft.id) }))
                            .help(audioText(language, "durationGrid"))
                    }
                    if let edit = QuickAudioPresentation.noteEditor(draft) {
                        Button(workflowText(language, "melody.edit"), systemImage: "music.note.list") {
                            phrase = .init(quick: quick, source: draft, edit: edit,
                                           seconds: draft.fieldText["quickDurationSeconds"] ??
                                            QuickAudioPresentation.seconds(frames: draft.node.parameters["durationFrames"]?.integer ?? 250),
                                           generation: quick.modelSelectionGeneration)
                        }
                        .disabled(quick.isRunning)
                        .accessibilityIdentifier("quick-audio-phrase")
                        .workbenchSheet(isPresented: Binding(get: { phrase != nil }, set: { if !$0 { phrase = nil } }),
                                        title: workflowText(language, "melody.edit"), size: .browse) {
                            if let phrase {
                                MelodyPhraseSheet(source: .constant(""), language: language, target: phrase) { self.phrase = nil }
                            }
                        }
                    }
                } else {
                    parameter("duration", draft: draft, title: "duration")
                }
                separator
                QuickCountRow(title: workflowText(language, "quick.field.count"), count: draft.attempts, paintsBlock: false) {
                    quick.setAttempts($0, draftID: draft.id)
                }
                if form == .vocalTrack {
                    separator
                    vocalRow(draft)
                }
                separator
                Button {
                    advanced.toggle()
                } label: {
                    HStack {
                        Text(audioText(language, "advanced"))
                        Spacer(minLength: WorkbenchDesign.Space.compactInset)
                        Image(systemName: "chevron.right").font(.system(size: WorkbenchDesign.Icon.small))
                            .rotationEffect(.degrees(advanced ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.contentInset)
                    .frame(minHeight: WorkbenchDesign.Height.row)
                }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                if advanced {
                    ForEach(QuickAudioPresentation.advancedFields(draft), id: \.self) { key in
                        separator
                        parameter(key, draft: draft, title: key == "seed" ? "seed" : nil)
                    }
                }
            }
            .font(audioFont(WorkbenchDesign.Font.body, preferences: preferences))
            .background(palette.ink(WorkbenchDesign.Ink.block),
                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
        }
    }

    private var separator: some View { WorkbenchDivider() }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 0) {
            Text(title).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(title)
            Spacer(minLength: WorkbenchDesign.Space.compactInset)
            control()
        }
        .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
        .frame(minHeight: WorkbenchDesign.Height.row)
    }

    @ViewBuilder private func vocalRow(_ draft: QuickDraft) -> some View {
        if let spec = QuickAudioPresentation.choice("vocal", in: draft) {
            let title = audioText(language, "vocal")
            let vocal = Binding(get: { draft.node.parameters["vocal"]?.string ?? spec.initial },
                                set: { quick.setParameter("vocal", value: .text($0), draftID: draft.id) })
            row(title) {
                WorkbenchGlassSegments(title: title, selection: vocal,
                    choices: spec.options.map { value in
                        (value, WorkflowCanvasPresentation.choiceTitle(operationID: draft.node.operationID,
                            fieldID: "vocal", value: value, language: language))
                    },
                    owner: AnyHashable(draft.id))
            }
        }
    }

    @ViewBuilder private func parameter(_ id: String, draft: QuickDraft, title: String? = nil) -> some View {
        if let field = quick.definition?.fields.first(where: { $0.id == id }) {
            let operation = draft.node.operationID
            let model = draft.node.parameters["modelID"]?.string
            let label = title.map { audioText(language, $0) }
                ?? WorkflowCanvasPresentation.fieldTitle(operationID: operation, field: field, language: language)
            let value = WorkflowParameterPresentation.value(field, node: draft.node)
            let string = Binding(get: { value.string ?? "" }, set: { quick.setParameter(id, value: .text($0), draftID: draft.id) })
            switch field.kind {
            case .integer, .decimal:
                let number = value.integer.map { String($0) } ?? value.decimal.map { String($0) } ?? ""
                row(label) {
                    QuickAudioParameterInput(title: label, id: "quick-field-" + id, width: WorkbenchDesign.Control.numberFieldWidth,
                        value: Binding(get: { draft.fieldText[id] ?? number },
                            set: { quick.setFieldText(id, text: $0, draftID: draft.id) }))
                        .help(label)
                }
            case .text(multiline: false):
                row(label) {
                    QuickAudioParameterInput(title: label, id: "quick-field-" + id, width: WorkbenchDesign.Control.audioTextFieldWidth, value: string)
                        .help(label)
                }
            case .choice(let options):
                let selected = options.contains(string.wrappedValue)
                    ? WorkflowCanvasPresentation.choiceTitle(operationID: operation, fieldID: id, value: string.wrappedValue, language: language)
                    : label
                row(label) {
                    WorkbenchMenu(label, keyboardFocusable: true) {
                        WorkbenchPickerOptions(label, selection: string) {
                            WorkbenchChoiceForEach(options, id: \.self) { option in
                                WorkbenchChoice(WorkflowCanvasPresentation.choiceTitle(operationID: operation, fieldID: id, value: option, language: language), value: option)
                                    .disabled(id == "loadingStrategy" && WorkflowModelRoutes.rejectsTextLoading(modelIdentity: model, strategy: option))
                            }
                        }
                    } label: {
                        HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                            Text(selected).lineLimit(1).help(selected)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: WorkbenchDesign.Icon.chevron))
                                .accessibilityHidden(true)
                        }
                        .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.trailing, WorkbenchDesign.Space.block)
                        .frame(minHeight: WorkbenchDesign.Height.control)
                    }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                    .accessibilityLabel(label)
                    .accessibilityValue(WorkflowCanvasPresentation.choiceTitle(operationID: operation, fieldID: id, value: string.wrappedValue, language: language))
                    .help(selected == label ? label : label + " · " + selected)
                }
                if id == "loadingStrategy" {
                    settingNote(workflowText(language, value.string == "automatic" ? "memory.automaticHelp" : "memory.fixedHelp"))
                    if WorkflowModelRoutes.rejectsTextLoading(modelIdentity: model, strategy: "ssdLayered") {
                        settingNote(workflowText(language, "workflow.loading.quantizedRestriction"), warning: value.string == "ssdLayered")
                    }
                }
            case .flag, .text(multiline: true):
                QuickParameterField(ownerID: draft.id, operationID: operation, modelIdentity: model, field: field, value: value,
                    onChange: { quick.setParameter(id, value: $0, draftID: draft.id) }, raw: draft.fieldText[id],
                    onRaw: { quick.setFieldText(id, text: $0, draftID: draft.id) }, titleOverride: label)
                    .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.iconLabelGap)
            }
        }
    }

    private func settingNote(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences))
            .foregroundStyle(warning ? Color.orange : palette.secondaryColor)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, WorkbenchDesign.Space.labelInset).padding(.bottom, WorkbenchDesign.Space.block)
    }
}

private struct QuickAudioParameterInput: View {
    let title: String
    let id: String
    let width: CGFloat
    @Binding var value: String
    @FocusState private var focused: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        TextField(title, text: $value)
            .textFieldStyle(.plain).focused($focused).focusEffectDisabled()
            .multilineTextAlignment(.trailing).monospacedDigit()
            .padding(.horizontal, WorkbenchDesign.Space.labelInset).frame(width: width).frame(minHeight: WorkbenchDesign.Height.control)
            .background(palette.ink(focused ? WorkbenchDesign.Ink.fieldFocused : WorkbenchDesign.Ink.field), in: Capsule())
            .accessibilityIdentifier(id)
    }
}

struct QuickAudioPromptFields: View {
    @Bindable var quick: QuickGenerationController
    let onSubmit: () -> Void
    var editedPrompt: () -> Void = {}
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let draft = quick.draft, !quick.audioRequiresWorkflow {
            let palette = preferences.resolvedAppearance.palette(for: scheme)
            VStack(alignment: .leading, spacing: 0) {
                let key = QuickAudioPresentation.isDeclaredMusic(draft.node.operationID) ? "prompt" : "promptText"
                if quick.definition?.fields.contains(where: { $0.id == key }) == true,
                   !DeclaredFieldRules.hides(key, on: draft.node) {
                    editor(key, label: CommonText.prompt.text(language),
                        placeholder: audioText(language, "placeholder"), draft: draft)
                }
                if QuickAudioPresentation.form(for: draft) == .vocalTrack {
                    if draft.node.parameters["vocal"]?.string == "lyrics" {
                        WorkbenchDivider()
                        let lyrics = audioText(language, "lyrics")
                        editor("lyricsText", label: lyrics, placeholder: lyrics, draft: draft)
                    } else if !(draft.node.parameters["lyricsText"]?.string ?? "").isEmpty {
                        let title = audioText(language, "lyricsMode")
                        Button {
                            quick.setParameter("vocal", value: .text("lyrics"), draftID: draft.id)
                        } label: {
                            Text(title).padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(minHeight: WorkbenchDesign.Height.composerControl)
                                .background(palette.ink(WorkbenchDesign.Ink.listSelected), in: WorkbenchControlShape.capsule)
                        }
                        .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                        .help(title)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func editor(_ key: String, label: String, placeholder: String, draft: QuickDraft) -> some View {
        QuickPromptEditor(value: draft.node.parameters[key]?.string ?? "", id: "quick-audio-" + key,
            label: label, placeholder: placeholder, maxLines: WorkbenchDesign.Audio.promptMaximumLines,
            onEdit: {
                if ["promptText", "prompt"].contains(key), $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { editedPrompt() }
                quick.setParameter(key, value: .text($0), draftID: draft.id)
            }, onSubmit: onSubmit,
            editorCount: QuickAudioPresentation.form(for: draft) == .vocalTrack && draft.node.parameters["vocal"]?.string == "lyrics" ? 2 : 1)
            .id([draft.id, key])
    }
}

struct QuickAudioLanguageField: View {
    @Bindable var quick: QuickGenerationController
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let draft = quick.draft, !quick.audioRequiresWorkflow,
           QuickAudioPresentation.form(for: draft) == .vocalTrack,
           draft.node.parameters["vocal"]?.string == "lyrics" {
            let title = audioText(language, "language")
            let palette = preferences.resolvedAppearance.palette(for: scheme)
            HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                Text(title)
                    .font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences))
                    .foregroundStyle(palette.secondaryColor)
                    .lineLimit(1).help(title).accessibilityHidden(true)
                TextField(title, text: Binding(get: { draft.node.parameters["language"]?.string ?? "en" },
                    set: { quick.setParameter("language", value: .text($0), draftID: draft.id) }))
                    .textFieldStyle(.plain)
                    .font(audioFont(WorkbenchDesign.Font.body, preferences: preferences))
                    .frame(width: WorkbenchDesign.Control.languageFieldWidth)
                    .accessibilityLabel(title).accessibilityIdentifier("quick-audio-language")
                    .help(draft.node.parameters["language"]?.string ?? "en")
                    .id(draft.id)
            }
            .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
            .frame(minHeight: WorkbenchDesign.Height.composerControl)
            .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
            .accessibilityElement(children: .contain).accessibilityIdentifier("glass-audio-language")
            .workbenchMeasureLayout("glass-audio-language")
        }
    }
}

struct QuickAudioWorkflowRecovery: View {
    @Bindable var quick: QuickGenerationController
    let continueInWorkflow: (QuickDraft) -> Void
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let draft = quick.draft, quick.audioRequiresWorkflow {
            let message = audioText(language, "complex")
            let action = CommonText.useSettingsInWorkflow.text(language)
            let palette = preferences.resolvedAppearance.palette(for: scheme)
            HStack(spacing: WorkbenchDesign.Space.block) {
                Text(message)
                    .font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences))
                    .foregroundStyle(palette.secondaryColor)
                    .lineLimit(1).help(message)
                Button { continueInWorkflow(draft) } label: {
                    Text(action)
                        .font(audioFont(WorkbenchDesign.Font.body, preferences: preferences))
                        .lineLimit(1)
                        .padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(minHeight: WorkbenchDesign.Height.control)
                        .background(palette.ink(WorkbenchDesign.Ink.listSelected), in: WorkbenchControlShape.capsule)
                }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .help(action)
                .layoutPriority(1)
            }
            .padding(.leading, WorkbenchDesign.Space.wideLabelInset).padding(.trailing, WorkbenchDesign.Space.compactInset)
            .frame(minHeight: WorkbenchDesign.Height.bar)
            .workbenchPanel(in: Capsule())
        }
    }
}

/// Keeps the native composition fixture on the same prompt fields as the split composer.
struct QuickAudioInput: View {
    let quick: QuickGenerationController
    let continueInWorkflow: (QuickDraft) -> Void

    init(quick: QuickGenerationController, continueInWorkflow: @escaping (QuickDraft) -> Void, compact _: Bool = false) {
        self.quick = quick
        self.continueInWorkflow = continueInWorkflow
    }

    var body: some View {
        if quick.audioRequiresWorkflow {
            QuickAudioWorkflowRecovery(quick: quick, continueInWorkflow: continueInWorkflow)
        } else {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                QuickAudioPromptFields(quick: quick, onSubmit: {})
                QuickAudioLanguageField(quick: quick)
            }
        }
    }
}

/// The ordinal is presentation only; the parent retains the exact asset reference as identity.
struct QuickAudioCandidateAccessibility: ViewModifier {
    let enabled: Bool
    let index: Int
    let count: Int
    let selected: Bool
    @Environment(\.dLanguageStore) private var language
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityValue(workflowText(language, "quick.audio.candidatePosition",
                arguments: ["index": String(index + 1), "count": String(count)]))
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else { content }
    }
}

/// Metadata only. No playback resource or waveform is prepared in a candidate row.
struct QuickAudioCandidate: View {
    private struct Identity: Hashable {
        let store: ObjectIdentifier
        let reference: WorkflowAssetReference
    }

    let store: ProjectStore
    let reference: WorkflowAssetReference
    let attempt: Int?
    var selected = false
    @State private var metadata: (identity: Identity, name: String, seconds: Double?)?
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    private var identity: Identity { .init(store: ObjectIdentifier(store), reference: reference) }

    var body: some View {
        let identity = self.identity
        let current = metadata.flatMap { $0.identity == identity ? $0 : nil }
        let name = current?.name ?? ""
        let title = name.isEmpty ? CommonText.results.text(language) : name
        let duration = current?.seconds.map {
            consistencyText(language, "audio.seconds", arguments: ["seconds": String(format: "%.2f", $0)])
        }
        let ordinal = attempt.map {
            workflowText(language, "refinement.quick.attempt", arguments: ["index": String($0)])
        }
        let subtitle = [duration, ordinal].compactMap { $0 }.joined(separator: " · ")
        let palette = preferences.resolvedAppearance.palette(for: scheme)

        HStack(spacing: WorkbenchDesign.Space.labelInset) {
            Image(systemName: "music.note").font(.system(size: WorkbenchDesign.Icon.chevron))
                .frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
                .background(palette.ink(WorkbenchDesign.Ink.menuSeparator), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
                Text(title)
                    .font(audioFont(WorkbenchDesign.Font.body, preferences: preferences))
                    .lineLimit(1).help(title)
                if !subtitle.isEmpty {
                    Text(subtitle).font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences).monospacedDigit())
                        .foregroundStyle(palette.secondaryColor)
                        .lineLimit(1).help(subtitle)
                }
            }
        }
        .padding(.leading, WorkbenchDesign.Space.block).padding(.trailing, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fontWeight(selected ? .semibold : .regular)
        .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block),
            in: WorkbenchControlShape.block)
        .task(id: identity) {
            let manifest = await store.snapshot()
            guard !Task.isCancelled, manifest.id == reference.projectID,
                  let asset = manifest.assets.first(where: { $0.id == reference.assetID }) else { return }
            let format = asset.metadata.audio?.format
            let seconds: Double? = format.flatMap { $0.sampleRate > 0 ? Double($0.frameCount) / $0.sampleRate : nil }
            metadata = (identity, asset.name, seconds)
        }
    }
}

/// The transport's progress ticks are observed only here, never by the page or rows.
struct QuickAudioPlayer: View {
    @Bindable var playback: QuickAudioPlayback
    let beforePlay: () -> Void
    @Environment(\.dLanguageStore) private var language
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @State private var issue: DIssue?

    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        VStack(spacing: 8) {
            if let format = playback.format {
                let transport = playback.transport
                let playing = transport.state == .playing
                let action = audioText(language, playing ? "pause" : "play")
                let position = audioText(language, "position")
                let volume = audioText(language, "volume")
                VStack(spacing: WorkbenchDesign.Audio.playerSectionGap) {
                    VStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                        Slider(value: Binding(get: { Double(transport.positionFrame) }, set: { frame in
                            perform { try transport.seek(toFrame: min(format.frameCount - 1, Int64(frame))) }
                        }), in: 0...Double(max(1, format.frameCount)))
                            .controlSize(.small).tint(palette.accentColor)
                            .help(position).accessibilityLabel(position).accessibilityIdentifier("quick-audio-position")
                        HStack {
                            Text(time(Double(transport.positionFrame) / format.sampleRate))
                            Spacer()
                            Text(time(Double(format.frameCount) / format.sampleRate))
                        }
                        .font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences).monospacedDigit())
                        .foregroundStyle(palette.secondaryColor)
                    }
                    HStack {
                        Button {
                            if transport.state == .playing {
                                transport.pause()
                            } else {
                                beforePlay()
                                perform { try transport.play() }
                            }
                        } label: {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.system(size: WorkbenchDesign.Icon.largeAction)).foregroundStyle(palette.canvasColor)
                                .frame(width: WorkbenchDesign.Audio.playControl, height: WorkbenchDesign.Audio.playControl)
                                .background(palette.foregroundColor, in: WorkbenchControlShape.circle)
                        }
                        .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
                        .help(action).accessibilityLabel(action).accessibilityIdentifier("quick-audio-play")
                        .workbenchMeasureLayout("quick-audio-play")
                        Spacer()
                        HStack(spacing: WorkbenchDesign.Space.block) {
                            Image(systemName: "speaker.wave.2").font(.system(size: WorkbenchDesign.Icon.largeAction)).accessibilityHidden(true)
                            Slider(value: Binding(get: { Double(transport.volume) }, set: { transport.setVolume(Float($0)) }), in: 0...1)
                                .controlSize(.small).tint(palette.accentColor).frame(width: WorkbenchDesign.Audio.volumeWidth)
                                .help(volume).accessibilityLabel(volume).accessibilityIdentifier("quick-audio-volume")
                        }
                    }
                }
            } else if playback.issue == nil {
                ProgressView()
            }
            Group {
                if let issue {
                    WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:])
                } else if let error = playback.issue {
                    WorkbenchIssueText(raw: error, key: playback.issueCode, arguments: playback.issueArguments)
                } else if let error = playback.transport.errorMessage {
                    WorkbenchIssueText(raw: error, key: playback.transport.errorCode, arguments: playback.transport.errorArguments)
                }
            }
            .font(audioFont(WorkbenchDesign.Font.caption, preferences: preferences))
            .foregroundStyle(.red).textSelection(.enabled)
        }
        .padding(.top, WorkbenchDesign.Audio.playerTopInset).padding(.horizontal, WorkbenchDesign.Audio.playerSideInset).padding(.bottom, WorkbenchDesign.Audio.playerBottomInset)
        .frame(minWidth: 0, maxWidth: WorkbenchDesign.Audio.playerMaxWidth)
        .background {
            Color.clear.workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.player, style: .continuous))
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("glass-audio-player")
                .allowsHitTesting(false)
        }
        .workbenchMeasureLayout("glass-audio-player")
        .onChange(of: playback.reference) { _, _ in issue = nil }
    }

    private func time(_ seconds: Double) -> String {
        String(format: "%d:%05.2f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            issue = nil
        } catch {
            issue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
}
