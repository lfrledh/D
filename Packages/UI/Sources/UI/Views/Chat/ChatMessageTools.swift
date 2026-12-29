import AppKit
import DInference
import DWorkbench
import SwiftUI

/// An ephemeral UI request, scoped to one editor and its exact displayed path.
struct ChatMessageFocusReturn: Equatable {
    let owner: ObjectIdentifier
    let sessionID: UUID
    let editID: UUID
    var messageID: UUID
    var leafID: UUID?
    let token = UUID()

    func matches(owner: ObjectIdentifier, session: ChatSession?, visible: Bool) -> Bool {
        guard visible, self.owner == owner, let session, session.id == sessionID,
              session.selectedLeafID == leafID else { return false }
        return ((try? session.path(to: session.selectedLeafID)) ?? []).contains { $0.id == messageID }
    }
}

/// A command is valid for the captured displayed value, not a later selection.
/// Equality is checked only on invocation, never by hashing/encoding every row.
struct ChatMessageCommandTarget {
    let sessionID: UUID
    let leafID: UUID?
    let message: ChatMessage
    let attempt: ChatAttempt?
    let answer: ChatSelectedAnswer?
    init(session: ChatSession, message: ChatMessage, attempt: ChatAttempt?) {
        sessionID = session.id; leafID = session.selectedLeafID
        self.message = message; self.attempt = attempt
        answer = session.selectedAnswer(messageID: message.id)
    }
    func isCurrent(selectedSession: UUID?, session: ChatSession?, displayedAttempt: ChatAttempt? = nil, requiresUnchangedValue: Bool = false) -> Bool {
        guard selectedSession == sessionID, let session, session.id == sessionID,
              session.selectedLeafID == leafID,
              session.messages.first(where: { $0.id == message.id }) == message else { return false }
        let selected = session.selectedAnswer(messageID: message.id)
        guard selected?.revisionID == answer?.revisionID,
              answer?.revisionID == nil || selected?.text == answer?.text else { return false }
        let live = displayedAttempt ?? message.attemptID.flatMap { id in session.attempts.first { $0.id == id } }
        if requiresUnchangedValue { return live == attempt && selected == answer }
        // Stream bytes and terminal parsing advance within one frozen attempt.
        return live?.id == attempt?.id && live?.sessionID == attempt?.sessionID &&
            live?.node == attempt?.node && live?.messagesJSON == attempt?.messagesJSON && live?.inputs == attempt?.inputs
    }
}

extension ChatActionMenuItem {
    @MainActor func validated(_ valid: @escaping () -> Bool) -> Self {
        let guarded: (@MainActor () -> Void)?
        if let action { guarded = { if valid() { action() } } } else { guarded = nil }
        var value = Self(id: id, title: title, enabled: enabled, selected: selected,
            children: children?.map { $0.validated(valid) }, isSeparator: isSeparator, destructive: destructive, help: help, action: guarded)
        value.isCurrent = { isCurrent() && valid() }
        return value
    }
}

enum ChatResultReport {
    static func isAnswer(_ attempt: ChatAttempt, to message: ChatMessage, in session: ChatSession) -> Bool {
        !session.isUnreadable && message.role == .assistant && message.attemptID == attempt.id &&
            attempt.sessionID == session.id && attempt.assistantMessageID == message.id &&
            (attempt.status == .completed || attempt.status == .partial)
    }

    /// The conversation menu targets only its selected answer, never a sibling
    /// candidate, an earlier turn or the model currently selected for new work.
    static func selectedAttempt(in session: ChatSession) -> ChatAttempt? {
        guard let leaf = session.selectedLeafID,
              let message = session.messages.last(where: { $0.id == leaf }),
              let id = message.attemptID,
              let attempt = session.attempts.last(where: { $0.id == id }),
              isAnswer(attempt, to: message, in: session) else { return nil }
        return attempt
    }
}

enum ChatMessageMenuOrganization {
    static func organize(_ commands: [ChatActionMenuItem], user: Bool) -> [ChatActionMenuItem] {
        let speech = commands.contains { $0.id == "stop-reading" }
            ? ["pause-reading", "resume-reading", "stop-reading"] : ["speak"]
        let groups = user
            ? [["details"], ["generate", "edit"], ["favorite", "context"], ["copy", "quote", "fork"]]
            : [["sources", "details", "view-raw"],
               ["new-candidate", "reproduce", "adopt-partial", "adopt", "compare", "candidates", "versions"],
               ["favorite", "context"],
               ["copy", "copy-raw", "quote"] + speech + ["fork", "save", "artifact", "fields", "workflow", "transfer-image"],
               ["report-result"]]
        let visible = groups.flatMap { $0 }.compactMap { id in commands.first { $0.id == id } }
        return ChatActionMenuItem.grouped(visible, ids: groups)
    }
    static func primaryIDs(user: Bool, compact: Bool = false) -> [String] {
        compact ? ["copy"] : user ? ["copy", "edit"] : ["copy", "new-candidate", "speak"]
    }
    static func returnFocusID(user: Bool, compact: Bool, commands: [ChatActionMenuItem]) -> String? {
        let shown = primaryIDs(user: user, compact: compact)
        return ["edit", "copy"].first { id in
            shown.contains(id) && commands.contains { $0.id == id && $0.enabled }
        }
    }
    static func symbols(_ id: String) -> String {
        switch id { case "copy": "doc.on.doc"; case "edit": "pencil"; case "new-candidate": "arrow.clockwise"; case "transfer-image": "photo"; default: "speaker.wave.2" }
    }
}

struct ChatMessageTools: View {
    enum Variant: String { case candidates, regular, compact }
    struct AccessibleItem: Hashable {
        let variant: Variant
        let action: String
    }
    @State private var visibleVariant: Variant?

    let commands: [ChatActionMenuItem]
    let menu: [ChatActionMenuItem]
    let user: Bool
    let contextID: String
    let identifier: String
    let candidateIndex: Int
    let candidateCount: Int
    @Binding var focus: Bool
    @Binding var menuOpen: Bool
    let moreTitle: String
    let copiedTitle: String
    let regenerateHelp: String
    let readHelp: String
    let disabledReasons: [String: String]
    let layoutProbe: ((String, CGRect) -> Void)?
    let messageID: UUID
    var noticeAction: ChatMessageNotices.Action = .none
    @Environment(\.dLanguageStore) private var language
    var focusReturn: UUID? = nil
    var acceptFocusReturn: (UUID) -> Bool = { _ in false }
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focusedItem: String?
    @AccessibilityFocusState(for: .voiceOver) private var accessibleItem: AccessibleItem?
    @State private var copied = false
    @State private var copyGeneration = 0
    @State private var menuFocused = false
    var body: some View {
        ViewThatFits(in: .horizontal) {
            if candidateCount > 1 { tools(compact: false, candidates: true).fixedSize() }
            tools(compact: false, candidates: false).fixedSize()
            tools(compact: true, candidates: false).fixedSize()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("glass-chat-tools-\(messageID.uuidString)")
        .workbenchMeasureLayout("glass-chat-tools")
        .chatMeasured("glass-chat-tools-\(messageID.uuidString)", probe: layoutProbe)
        .onChange(of: focusedItem) { _, value in focus = value != nil || menuFocused || accessibleItem != nil }
        .onChange(of: accessibleItem) { _, value in focus = value != nil || menuFocused || focusedItem != nil }
        .onChange(of: focusReturn, initial: true) { _, token in requestReturn(token) }
        .onChange(of: visibleVariant) { _, _ in requestReturn(focusReturn) }
        .task(id: copyGeneration) {
            guard copyGeneration > 0 else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }; copied = false
        }
        .environment(\.workbenchMenuContext, contextID)
    }
    private func requestReturn(_ token: UUID?) {
        guard let token, let variant = visibleVariant else { return }
        focusedItem = nil; accessibleItem = nil
        DispatchQueue.main.async {
            guard visibleVariant == variant, acceptFocusReturn(token) else { return }
            guard let target = ChatMessageMenuOrganization.returnFocusID(user: user, compact: variant == .compact, commands: commands) else { return }
            if NSWorkspace.shared.isVoiceOverEnabled {
                accessibleItem = AccessibleItem(variant: variant, action: target)
            } else { focusedItem = target }
        }
    }

    private func tools(compact: Bool, candidates: Bool) -> some View {
        let variant: Variant = candidates ? .candidates : compact ? .compact : .regular
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        return HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            ForEach(ChatMessageMenuOrganization.primaryIDs(user: user, compact: compact), id: \.self) { id in
                if let item = commands.first(where: { $0.id == id }) {
                    Button { activate(item) } label: {
                        Image(systemName: id == "copy" && copied ? "checkmark" : ChatMessageMenuOrganization.symbols(id))
                            .font(.system(size: WorkbenchDesign.Icon.compactAction)).frame(width: WorkbenchDesign.Height.messageAction, height: WorkbenchDesign.Height.messageAction)
                    }
                    .buttonStyle(ChatMessageIconStyle()).focusable(interactions: [.edit, .activate]).focused($focusedItem, equals: id)
                    .accessibilityFocused($accessibleItem, equals: AccessibleItem(variant: variant, action: id))
                    .onKeyPress(phases: .down) { press in
                        guard focusedItem == id, press.modifiers.isEmpty, press.key == .space || press.key == .return else { return .ignored }
                        activate(item); return .handled
                    }
                    .disabled(!item.enabled)
                    .help(help(item)).accessibilityLabel(id == "copy" && copied ? copiedTitle : item.title)
                    .accessibilityIdentifier(identifier + "-" + id)
                }
            }
            if candidates, let choices = commands.first(where: { $0.id == "candidates" })?.children {
                Rectangle().fill(palette.ink(WorkbenchDesign.Ink.selectedDivider)).frame(width: WorkbenchDesign.Stroke.hairline, height: WorkbenchDesign.Chat.actionDividerHeight)
                    .accessibilityHidden(true)
                HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                    candidateButton("chevron.left", item: choices[max(0, candidateIndex - 1)], enabled: candidateIndex > 0)
                    Text("\(candidateIndex + 1) / \(candidateCount)").font(.system(size: WorkbenchDesign.Font.caption)).monospacedDigit()
                    candidateButton("chevron.right", item: choices[min(choices.count - 1, candidateIndex + 1)], enabled: candidateIndex + 1 < choices.count)
                }
            }
            if !user, let item = commands.first(where: { $0.id == "transfer-image" && $0.enabled }) {
                Button { activate(item) } label: {
                    Image(systemName: ChatMessageMenuOrganization.symbols(item.id))
                        .font(.system(size: WorkbenchDesign.Icon.compactAction))
                        .frame(width: WorkbenchDesign.Height.messageAction, height: WorkbenchDesign.Height.messageAction)
                }.buttonStyle(ChatMessageIconStyle()).focusable(interactions: [.edit, .activate])
                    .focused($focusedItem, equals: item.id)
                    .accessibilityFocused($accessibleItem, equals: AccessibleItem(variant: variant, action: item.id))
                    .help(item.title).accessibilityLabel(item.title).accessibilityIdentifier(identifier + "-" + item.id)
            }
            WorkbenchMenu(moreTitle, keyboardFocusable: true, onPresentationChange: { menuOpen = $0 }, onFocusChange: {
                menuFocused = $0; focus = $0 || focusedItem != nil || accessibleItem != nil
            }) { WorkbenchMenuRows(items: menu.map(ChatActionMenu.convert)) } label: {
                Image(systemName: "ellipsis").font(.system(size: WorkbenchDesign.Icon.compactAction)).frame(width: WorkbenchDesign.Height.messageAction, height: WorkbenchDesign.Height.messageAction)
            }.buttonStyle(ChatMessageIconStyle()).help(moreTitle).accessibilityLabel(moreTitle)
                .accessibilityIdentifier(identifier)
                .chatMeasured("message-menu-\(messageID.uuidString)", probe: layoutProbe)
            if noticeAction != .none, let details = commands.first(where: { $0.id == "details" }) {
                Rectangle().fill(palette.ink(WorkbenchDesign.Ink.selectedDivider))
                    .frame(width: WorkbenchDesign.Stroke.hairline, height: WorkbenchDesign.Chat.actionDividerHeight)
                    .accessibilityHidden(true)
                if noticeAction == .failure {
                    Text(workflowText(language, "chat.status.failed"))
                        .font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.red)
                        .padding(.leading, WorkbenchDesign.Space.segmentGap)
                        .accessibilityIdentifier(identifier + "-failed")
                }
                Button { activate(details) } label: {
                    Text(details.title).font(.system(size: WorkbenchDesign.Font.caption))
                        .padding(.horizontal, WorkbenchDesign.Space.compactInset)
                        .frame(height: WorkbenchDesign.Height.messageAction)
                }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .foregroundStyle(palette.secondaryColor)
                .focusable(interactions: [.edit, .activate]).focused($focusedItem, equals: details.id)
                .accessibilityFocused($accessibleItem, equals: AccessibleItem(variant: variant, action: details.id))
                .disabled(!details.enabled)
                .accessibilityIdentifier(identifier + "-details")
            }
        }
        .padding(WorkbenchDesign.Space.messageActionsInset).frame(height: WorkbenchDesign.Height.messageActions)
        .background {
            Color.clear.workbenchPanel(in: Capsule())
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .onAppear {
            visibleVariant = variant
            #if DEBUG
            ChatRowUpdateProbe.messageToolsVariant?(messageID, variant.rawValue, true)
            #endif
        }
        .onDisappear {
            if visibleVariant == variant { visibleVariant = nil }
            #if DEBUG
            ChatRowUpdateProbe.messageToolsVariant?(messageID, variant.rawValue, false)
            #endif
        }
    }
    private func activate(_ item: ChatActionMenuItem) {
        guard item.enabled, item.isCurrent() else { return }
        item.action?()
        if item.id == "copy" { copied = true; copyGeneration += 1 }
    }
    private func candidateButton(_ symbol: String, item: ChatActionMenuItem, enabled: Bool) -> some View {
        Button { if enabled { activate(item) } } label: {
            Image(systemName: symbol).font(.system(size: WorkbenchDesign.Icon.compactAction))
                .frame(width: WorkbenchDesign.Height.messageAction, height: WorkbenchDesign.Height.messageAction)

        }
            .buttonStyle(ChatMessageIconStyle())
            .focusable(interactions: [.edit, .activate]).focused($focusedItem, equals: symbol)
            .onKeyPress(phases: .down) { press in
                guard focusedItem == symbol, press.modifiers.isEmpty, press.key == .space || press.key == .return else { return .ignored }
                if enabled { activate(item) }; return .handled
            }.disabled(!enabled).help(item.title).accessibilityLabel(item.title)
    }
    private func help(_ item: ChatActionMenuItem) -> String {
        if item.id == "copy", copied { return copiedTitle }
        let detail = item.id == "new-candidate" ? regenerateHelp : item.id == "speak" ? readHelp : ""
        return item.title + (detail.isEmpty ? "" : "\n" + detail) + (item.enabled ? "" : "\n" + (disabledReasons[item.id] ?? ""))
    }
}

/// Main failure and incomplete output are independent of publication failure.
/// Normal completion deliberately contributes no status row.
enum ChatMessageNotices {
    enum Action { case none, details, failure }

    // Older records can display the generic failure label even on a partial
    // answer. Move that label once, without changing the saved terminal cause.
    static func genericFailure(_ attempt: ChatAttempt) -> Bool {
        attempt.issue != nil && (attempt.issueCode == nil || attempt.issueCode == "workflow.stepStatus.failed")
    }

    static func action(_ attempt: ChatAttempt?, hasNotice: Bool) -> Action {
        guard let attempt, hasNotice || attempt.proposedMediaGeneration else { return .none }
        let showsIssue = attempt.languageEnd?.interrupted == true ||
            LowMemoryExecutionPresentation.nonExecutionCode(attempt.executionRecords) == nil
        return attempt.status == .failed || (showsIssue && genericFailure(attempt)) ? .failure : .details
    }

    /// Application termination facts also exist for accepted, unparsed prefixes.
    /// A model's normal stop marker must not override a later execution failure.
    static func finishKey(_ attempt: ChatAttempt) -> String {
        if let end = attempt.languageEnd, end.interrupted { return end.noticeKey() }
        if attempt.proposedMediaGeneration { return "chat.requestField.response.responseToolCalls" }
        if let reason = attempt.response?.finishReason { return "chat.finish." + reason.rawValue }
        return "chat.clarity.notRecorded"
    }

    static func answerNotice(_ attempt: ChatAttempt) -> PartialOutputPresentation.AnswerNotice? {
        guard attempt.status != .running else { return nil }
        if attempt.proposedMediaGeneration, attempt.answerBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        let terminal = attempt.languageEnd ?? {
            switch attempt.status {
            case .cancelled: return WorkflowLanguageEnd(.stopped)
            case .failed, .interrupted: return WorkflowLanguageEnd(.executionError)
            default: return nil
            }
        }()
        return PartialOutputPresentation.answerNotice(response: attempt.response, end: terminal,
            outputLimit: attempt.node.languageOutputLimit,
            hasUnseparatedContent: attempt.response == nil && !attempt.rawText.isEmpty)
    }

    static func footerIssue(_ attempt: ChatAttempt, emptyNoticeInBubble: Bool) -> String? {
        // The line above the issue already says the same thing in the same words.
        let stopped = InferenceFailure.memoryPressureStopped.localizedDescription
        if let end = attempt.languageEnd, end.cause == .pressureStopped, attempt.issueCode == end.noticeKey(),
           attempt.issue == end.cause.rawValue || attempt.issue == stopped,
           attempt.issueArguments?.isEmpty != false { return nil }
        // A terminal-only failure carries its stable cause as the raw issue.
        // Keep any separate diagnostic, even when it has the same presentation code.
        guard emptyNoticeInBubble, let end = attempt.languageEnd,
              attempt.issueCode == end.noticeKey(), attempt.issue == end.cause.rawValue,
              end.diagnostic == nil, attempt.issueArguments?.isEmpty != false,
              let notice = answerNotice(attempt), notice.emptyAnswer else { return attempt.issue }
        let showsCause = notice.keys.contains(end.noticeKey()) || notice.keys.contains(end.noticeKey(reasoningOnly: true))
            || (end.cause == .length && notice.keys.contains("chat.notice.outputLimitDuringThinking"))
        return showsCause ? nil : attempt.issue
    }

    static func revisionKey(_ origin: ChatTextRevision.Origin?) -> String {
        switch origin { case .edited: "edited"; case .partialAccepted: "partialSelected"; case nil: "versionSelected" }
    }
    static func keys(attempt: ChatAttempt?, edited: Bool, revisionOrigin: ChatTextRevision.Origin? = nil, pendingSave: Bool, activePhase: ChatGenerationPhase? = nil) -> [String] {
        var result: [String] = []
        if let attempt {
            switch attempt.status {
            case .running: result.append(activePhase.map { "phase." + $0.rawValue } ?? "generating")
            case .saving: break
            case .completed: break
            case .cancelled: result.append("stopped")
            case .partial, .interrupted: result.append("partial")
            case .failed: result.append("failed")
            }
            let showsEmptyNotice = !edited && answerNotice(attempt)?.emptyAnswer == true
            if attempt.response?.finishReason == .length && !showsEmptyNotice { result.append("length") }
            if attempt.response?.finishReason == .incomplete, !result.contains("partial") { result.append("partial") }
            let presentation = ChatChannelPresentation(attempt)
            if revisionOrigin != .edited, presentation.isUnseparatedRaw { result.append(attempt.status == .running ? "preview" : "unparsed") }
            if attempt.status != .running, !showsEmptyNotice, revisionOrigin != .edited, !presentation.isUnseparatedRaw, presentation.text.isEmpty { result.append("emptyBody") }
            if presentation.formatReport?.status == .invalid { result.append("invalidFormat") }
            if attempt.proposedMediaGeneration {
                // The review card owns its own execution state, even if no prose preceded the call.
                result.removeAll { $0 == "partial" || $0 == "emptyBody" }
            } else if !(attempt.response?.toolCalls.isEmpty ?? true) { result.append("toolsUnexecuted") }
            // A pressure stop publishes the kept text before offering the retry, so
            // only a save that failed may ask the user to save again.
            let waitsForRetry = attempt.status == .saving && attempt.languageEnd?.cause == .pressureStopped
            if pendingSave || (attempt.status == .saving && !waitsForRetry) { result.append("notSaved") }
        }
        if edited { result.append(revisionKey(revisionOrigin)) }
        return result
    }
}

struct ChatMessageNoticeView: View {
    let attempt: ChatAttempt?
    let keys: [String]
    var reusedSearch: ChatReusedSearchSource? = nil
    var emptyNoticeInBubble = false
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        if !keys.isEmpty || attempt?.issue != nil || attempt?.automaticSearch?.noticeKey != nil || reusedSearch != nil {
            VStack(alignment: .leading, spacing: 2) {
                if let source = reusedSearch {
                    Label(workflowText(language, source.noticeKey), systemImage: "arrow.triangle.branch")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-reused-search-source")
                }
                if let key = attempt?.automaticSearch?.noticeKey {
                    Label(workflowText(language, key), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-automatic-search-notice")
                }
                let hasTimer = attempt?.status == .running && keys.contains { $0.hasPrefix("phase.") }
                let visible = hasTimer ? keys.filter { !$0.hasPrefix("phase.") && $0 != "preview" } : keys
                let summary = visible.map { workflowText(language, ($0.hasPrefix("phase.") ? "chat." : "chat.clarity.") + $0) }.joined(separator: " · ")
                if let attempt, attempt.languageEnd?.cause == .stopped ||
                    (attempt.languageEnd == nil && attempt.status == .cancelled) {
                    if let issue = attempt.issue, attempt.issueCode != "partial.stopped" &&
                        attempt.issueCode != "partial.stoppedReasoning" && attempt.issueCode != "workflow.stepStatus.cancelled" {
                        Text(ChatErrorText.display(issue, code: attempt.issueCode, arguments: attempt.issueArguments ?? [:], language: language))
                            .foregroundStyle(.red)
                    }
                    if keys.contains("notSaved") { Text(workflowText(language, "partial.notSaved")).foregroundStyle(.red) }
                } else if let attempt, let end = attempt.languageEnd, end.interrupted {
                    if !emptyNoticeInBubble {
                        Text(PartialOutputPresentation.notice(end,
                            reasoningOnly: attempt.response?.finalText?.isEmpty != false && attempt.response?.reasoningText?.isEmpty == false,
                            outputLimit: attempt.node.languageOutputLimit, language: language))
                            .foregroundStyle(.workbenchDetail)
                    }
                    if !ChatMessageNotices.genericFailure(attempt), let issue = ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: emptyNoticeInBubble) {
                        Text(ChatErrorText.display(issue, code: attempt.issueCode, arguments: attempt.issueArguments ?? [:], language: language))
                            .foregroundStyle(.red)
                    }
                    if keys.contains("notSaved") { Text(workflowText(language, "partial.notSaved")).foregroundStyle(.red) }
                } else if let code = LowMemoryExecutionPresentation.nonExecutionCode(attempt?.executionRecords) {
                    Text(workflowText(language, code)).foregroundStyle(.workbenchDetail)
                    if keys.contains("notSaved") { Text(workflowText(language, "chat.clarity.notSaved")).foregroundStyle(.red) }
                } else if let attempt, let issue = attempt.issue, !ChatMessageNotices.genericFailure(attempt) {
                    (Text(summary + (summary.isEmpty ? "" : " · ")) + Text(ChatErrorText.display(issue, code: attempt.issueCode, arguments: attempt.issueArguments ?? [:], language: language)))
                        .lineLimit(2).foregroundStyle(.red)
                } else if !summary.isEmpty {
                    Text(summary).lineLimit(2).foregroundStyle(.workbenchDetail)
                }
            }.font(.system(size: 12)).textSelection(.enabled)
        }
    }
}
