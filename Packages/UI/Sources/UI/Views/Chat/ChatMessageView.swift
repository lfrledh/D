import AppKit
import DWorkbench
import SwiftUI

/// A projection of the stored attempt. Bytes without a stored parsed response
/// cannot be assigned to an answer or reasoning channel, even after interruption.
struct ChatChannelPresentation {
    let text: String
    let rawText: String
    /// Whether generation is still active; this is independent of parsing.
    let isStreaming: Bool
    let isUnseparatedRaw: Bool
    let formatReport: ChatOutputFormat.Report?
    let structuredResult: String?

    init(_ attempt: ChatAttempt, checksFormat: Bool = true) {
        let runtimeActive = attempt.status == .running
        let unseparated = (runtimeActive && attempt.languageEnd == nil) || attempt.response == nil
        let selectedText = unseparated ? attempt.rawText : (attempt.response?.finalText ?? "")
        isStreaming = runtimeActive
        isUnseparatedRaw = unseparated
        rawText = runtimeActive ? attempt.rawText : (attempt.response?.rawText ?? attempt.rawText)
        text = selectedText
        if checksFormat, !unseparated, !selectedText.isEmpty, attempt.status != .saving,
           let format = attempt.outputFormat, [.json, .schema].contains(format.kind) {
            let checkedText = selectedText
            let report = format.check(checkedText)
            formatReport = report
            // JSON has no datum; schema output has one only after the strict parse.
            // The checked original is the read-only result, never executable content.
            structuredResult = report.status == .valid &&
                (format.kind == .json || report.datum != nil) ? checkedText : nil
        } else {
            formatReport = nil
            structuredResult = nil
        }
    }
}

@MainActor
struct ChatEmptyConversationView: View {
    let onNew: () -> Void
    var hasModel = false
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles").font(.system(size: 28, weight: .light)).foregroundStyle(.workbenchDetail)
            Text(workflowText(language, "refinement.chat.begin")).font(.title2.weight(.semibold))
            Text(workflowText(language, hasModel ? "refinement.chat.beginReady" : "refinement.chat.beginModel"))
                .foregroundStyle(.workbenchDetail).multilineTextAlignment(.center)
            if !hasModel {
                ChatChooseModelButton(onNew: onNew)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 44)
    }
}

struct ChatChooseModelButton: View {
    let onNew: () -> Void
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        Button(workflowText(language, "chat.start.choose"), action: onNew)
            .buttonStyle(WorkbenchPrimaryButtonStyle())
            .accessibilityIdentifier("chat-empty-choose")
    }
}

struct WorkbenchElapsedLabel: View {
    let start: Date
    let label: (String) -> String
    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { event in
            let seconds = max(0, Int(event.date.timeIntervalSince(start)))
            Text(label(String(format: "%d:%02d", seconds / 60, seconds % 60))).monospacedDigit()
        }
    }
}

/// The same message content is used by the transcript and offscreen presentation fixtures.
@MainActor
struct ChatMessageContent: View {
    let message: ChatMessage
    let attempt: ChatAttempt?
    var selectedAnswer: ChatSelectedAnswer? = nil
    var activePhase: ChatGenerationPhase? = nil
    var activityOwner: ChatController? = nil
    var thoughtPreview: ChatThoughtPreview? = nil
    let onPreview: (WorkflowAssetReference) -> Void
    var onAdjustLimits: (() -> Void)? = nil
    var onAnswerDirectly: (() -> Void)? = nil

    @State private var reasoningExpanded = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatDisplayPreferences) private var displayPreferences

    @Environment(\.dLanguageStore) private var language

    private func label(_ key: String, _ fallback: String) -> String {
        workflowText(language, "chat." + key, fallback: fallback)
    }


    /// Copy, speech and editing require a reusable answer even when inspection is available.
    static func answerText(message: ChatMessage, attempt: ChatAttempt?, selectedAnswer: ChatSelectedAnswer?) -> String {
        message.textForUse(attempt: attempt, selectedAnswer: selectedAnswer)
    }

    var recordedReasoning: String? {
        guard attempt?.status != .running, attempt?.node.parameters["thinking"]?.string != "off" else { return nil }
        return ChatThoughtPreview.visibleReasoning(attempt?.response?.reasoningText)
    }

    @ViewBuilder private var stoppedActions: some View {
        Text(workflowText(language, "chat.stoppedBeforeAnswer")).foregroundStyle(.workbenchDetail)
        if attempt?.directAnswerConfiguration != nil {
            Button { onAnswerDirectly?() } label: {
                Text(workflowText(language, "chat.answerDirectly"))
            }
                .buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(onAnswerDirectly == nil)
                .accessibilityIdentifier("chat-answer-directly")
        }
    }

    var primaryText: String { selectedAnswer?.text ?? attempt?.answerBody ?? message.text }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let notice = selectedAnswer?.revisionID == nil ? attempt.flatMap(ChatMessageNotices.answerNotice) : nil
            let stopped = attempt?.languageEnd?.cause == .stopped || (attempt?.languageEnd == nil && attempt?.status == .cancelled)
            let showDirectAnswer = selectedAnswer?.revisionID == nil && attempt?.stoppedBeforeAnswer == true
            if stopped, selectedAnswer?.revisionID == nil, !showDirectAnswer {
                Text(workflowText(language, primaryText.isEmpty && recordedReasoning != nil
                    ? "partial.stoppedReasoning" : "partial.stopped")).foregroundStyle(.workbenchDetail)
            } else if !showDirectAnswer, let notice, notice.emptyAnswer {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchDesign.Space.block) {
                    emptyNoticeContent(notice)
                }
            }
            if let phase = activePhase, let attempt, attempt.status == .running {
                WorkbenchElapsedLabel(start: attempt.createdAt) { time in
                    if let owner = activityOwner, let activity = owner.executionSnapshot,
                       activity.stepID == attempt.id, phase != .stopping, phase != .saving,
                       let label = executionStageText(activity, language: language) {
                        return label + " · " + time
                    }
                    switch phase {
                    case .preparing, .reasoning, .lowMemoryReasoning:
                        return workflowText(language, phase == .preparing ? "chat.start.preparing" : "chat.start.thinking",
                                     arguments: ["time": time])
                    default: return workflowText(language, "chat.phase." + phase.rawValue) + " · " + time
                    }
                }.foregroundStyle(.workbenchDetail).accessibilityIdentifier("chat-waiting")
            }
            if selectedAnswer?.revisionID != nil {
                ChatMarkdownView(messageID: message.id, text: primaryText,
                                 rawText: primaryText, isStreaming: false)
            } else if activePhase == nil || attempt?.status != .running || !primaryText.isEmpty {
                sourceContent
            }
            if let thoughtPreview {
                LiveChatThought(preview: thoughtPreview,
                    title: label("reasoning", "思考过程"), pointSize: CGFloat(displayPreferences.textPointSize))
                    .id(message.id)
            }
            if let reasoning = recordedReasoning {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                    if notice?.emptyAnswer == true || (stopped && primaryText.isEmpty) {
                        HStack {
                            Text(workflowText(language, "partial.reasoning")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            copyReasoningButton(reasoning)
                        }
                        if stopped {
                            // A stopped thought is an unfinished stream. Keep it selectable
                            // as a single text view instead of rebuilding one host per paragraph.
                            ChatSelectableText(text: reasoning, pointSize: CGFloat(displayPreferences.textPointSize),
                                               color: .labelColor, identifier: "chat-stopped-reasoning")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ChatMarkdownView(messageID: message.id, text: reasoning, rawText: reasoning, isStreaming: false)
                        }
                    } else {
                        DisclosureGroup(label("reasoning", "思考过程"), isExpanded: $reasoningExpanded) {
                            ChatMarkdownView(messageID: message.id, text: reasoning, rawText: reasoning, isStreaming: false)
                            copyReasoningButton(reasoning)
                        }
                    }
                }.padding(WorkbenchDesign.Space.block).modifier(ChatContentBlock())
            }
            if showDirectAnswer {
                ViewThatFits(in: .horizontal) {
                    HStack { stoppedActions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { stoppedActions }
                }
            }
            if !stopped, let notice, !notice.emptyAnswer {
                Text(notice.text(language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("chat-message-content-\(message.id.uuidString)")
    }

    @ViewBuilder private func emptyNoticeContent(_ notice: PartialOutputPresentation.AnswerNotice) -> some View {
        Label(notice.text(language), systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        if let onAdjustLimits, notice.keys.contains(where: {
            ["chat.notice.outputLimitDuringThinking", "chat.notice.noAnswerAfterBudget",
             "chat.notice.thinkingBudgetReached", "partial.length", "partial.lengthReasoning"].contains($0)
        }) {
            Button(workflowText(language, "chat.notice.adjustLimits"), action: onAdjustLimits)
                .fixedSize().accessibilityIdentifier("chat-adjust-output-limits")
        }
    }

    private func copyReasoningButton(_ reasoning: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(reasoning, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc").font(.system(size: WorkbenchDesign.Icon.compactAction))
                .frame(width: WorkbenchDesign.Height.messageAction, height: WorkbenchDesign.Height.messageAction)
        }
        .buttonStyle(ChatMessageIconStyle()).help(label("copyReasoning", "复制思考内容"))
        .accessibilityLabel(label("copyReasoning", "复制思考内容"))
    }

    private var sourceContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let attempt {
                let presentation = ChatChannelPresentation(attempt, checksFormat: false)
                if !presentation.text.isEmpty {
                    ChatMarkdownView(messageID: message.id, text: presentation.text,
                                     rawText: presentation.rawText, isStreaming: presentation.isUnseparatedRaw)
                        .id(message.id)
                }
                if !presentation.isUnseparatedRaw,
                   let calls = attempt.response?.toolCalls, !calls.isEmpty {
                    DisclosureGroup(label("toolCalls", "工具调用声明 · 未执行")) {
                        ForEach(calls, id: \.id) { call in
                            VStack(alignment: .leading) {
                                Text(call.name).font(.subheadline.bold())
                                Text(String(data: (try? JSONEncoder().encode(call)) ?? Data(), encoding: .utf8) ?? "")
                                    .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            }
                        }
                    }.padding(WorkbenchDesign.Space.block).modifier(ChatContentBlock())
                }
            } else {
                ChatSelectableText(text: message.text, pointSize: CGFloat(displayPreferences.textPointSize),
                    color: NSColor(displayPreferences.resolvedAppearance.palette(for: displayPreferences.preferredColorScheme ?? colorScheme).foregroundColor))
                ForEach(message.attachments) { attachment in
                    HStack(spacing: 6) {
                        Image(systemName: attachment.reference.kind == .image ? "photo" :
                            attachment.reference.kind == .video ? "film" : "doc.text")
                        Text(attachment.name).lineLimit(1).help(attachment.name)
                        Button(label("preview", "预览")) { onPreview(attachment.reference) }
                    }
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).padding(WorkbenchDesign.Space.iconLabelGap).modifier(ChatContentBlock())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Plain message text keeps native selection without the SwiftUI selectable-Text
/// host participating in lazy row remount layout. SwiftUI owns its measured size.

struct ChatSelectableText: NSViewRepresentable {
    let text: String
    let pointSize: CGFloat
    let color: NSColor
    var growing = false
    var identifier: String?

    /// One measurement tree for the transient disclosure, independent of the
    /// live selection and of LazyVStack's actual width. TextKit can invalidate
    /// the trailing paragraph without relaying out every completed paragraph.
    @MainActor final class GrowingLayout {
        private let storage = NSTextStorage()
        private let manager = NSLayoutManager()
        private let container = NSTextContainer(size: .zero)
        private var pointSize: CGFloat?
        init() {
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
        }
        func fit(_ text: String, pointSize: CGFloat, width: CGFloat) -> CGSize {
            let value = text as NSString
            let start = storage.length
            let appending = self.pointSize == pointSize && value.length >= start &&
                value.compare(storage.string, options: .literal, range: NSRange(location: 0, length: start)) == .orderedSame
            if !appending || value.length != start {
                let addition = NSAttributedString(string: appending ? value.substring(from: start) : text,
                    attributes: [.font: NSFont.systemFont(ofSize: pointSize)])
                if appending { storage.append(addition) } else { storage.setAttributedString(addition) }
                self.pointSize = pointSize
            }
            if container.size.width != width {
                container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            return CGSize(width: ceil(used.width), height: ceil(used.height))
        }
    }
    final class NativeText: NSTextView {
        var growingLayout: GrowingLayout?
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    }
    func makeNSView(context: Context) -> NativeText {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let view = NativeText(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFontPanel = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        updateNSView(view, context: context)
        return view
    }
    func updateNSView(_ view: NativeText, context: Context) {
        if view.accessibilityIdentifier() != identifier { view.setAccessibilityIdentifier(identifier) }
        if growing, let storage = view.textStorage, storage.length > 0,
           (text as NSString).length > storage.length,
           (text as NSString).compare(storage.string, options: .literal,
                                      range: NSRange(location: 0, length: storage.length)) == .orderedSame {
            storage.append(NSAttributedString(string: (text as NSString).substring(from: storage.length),
                                             attributes: [.font: NSFont.systemFont(ofSize: pointSize), .foregroundColor: color]))
        } else if growing ? !view.string.utf8.elementsEqual(text.utf8) : view.string != text { view.string = text }
        let font = NSFont.systemFont(ofSize: pointSize)
        if view.font != font { view.font = font }
        if view.textColor != color { view.textColor = color }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeText, context: Context) -> CGSize? {
        let width = proposal.width ?? CGFloat.greatestFiniteMagnitude
        guard width > 0, width.isFinite else { return .zero }
        if growing {
            let layout = nsView.growingLayout ?? GrowingLayout()
            nsView.growingLayout = layout
            return layout.fit(text, pointSize: pointSize, width: width)
        }
        let storage = NSTextStorage(attributedString: nsView.attributedString())
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}

/// Only this subview observes the changing reasoning channel.
@MainActor private struct LiveChatThought: View {
    @Bindable var preview: ChatThoughtPreview
    let title: String
    let pointSize: CGFloat

    static func readable(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: #"(?m)^#{1,6}[ \t]+"#, with: "", options: .regularExpression)
    }

    var body: some View {
        if !preview.text.isEmpty {
            DisclosureGroup(title, isExpanded: $preview.isExpanded) {
                ChatSelectableText(text: Self.readable(preview.text), pointSize: pointSize, color: .labelColor, growing: true)
            }
            .padding(WorkbenchDesign.Space.block).modifier(ChatContentBlock())
            .accessibilityIdentifier("chat-live-reasoning")
        }
    }
}
