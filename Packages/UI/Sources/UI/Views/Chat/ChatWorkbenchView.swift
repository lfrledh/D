import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

enum ChatAssetDropScope {
    static func accepts(projectID: UUID, instanceID: UUID?,
                        manifestProjectID: UUID, manifestInstanceID: UUID) -> Bool {
        // A legacy payload needs the shared library's uniqueness resolution, even
        // when this Store is the original: a restored instance may also be open.
        projectID == manifestProjectID && instanceID == manifestInstanceID
    }
}

enum ChatPresentationLayout {
    static let sidebarWidth: CGFloat = 260
    static let inspectorWidth: CGFloat = 288
    static let messageWidth: CGFloat = 760
    // The transcript and composer each reserve 16 points on both sides.
    // Actions have their own compact rows; the body no longer needs room for
    // every attachment and submit button on a single line.
    static let minimumBodyWidth: CGFloat = 400 + 32
    static func showsSidebar(width: CGFloat, requested: Bool) -> Bool {
        requested && width >= minimumBodyWidth + sidebarWidth + 16
    }
    static func showsInspector(width: CGFloat, requested: Bool, sidebar: Bool) -> Bool {
        requested && width >= minimumBodyWidth + inspectorWidth + 16 + (sidebar ? sidebarWidth + 16 : 0)
    }
}

/// One outline is shared by the plate, border and whitespace hit region.
/// The native editor is never replaced when its content wraps onto another line.
struct ChatComposerShape: InsettableShape {
    var multiline: Bool
    private var insetAmount: CGFloat = 0
    init(multiline: Bool) { self.multiline = multiline }

    func path(in rect: CGRect) -> Path {
        if multiline {
            return RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.composer, style: .continuous)
                .inset(by: insetAmount).path(in: rect)
        }
        return Capsule().inset(by: insetAmount).path(in: rect)
    }
    func inset(by amount: CGFloat) -> ChatComposerShape {
        var result = self; result.insetAmount += amount; return result
    }
}

/// Measure the inline proposal even when expanded. A draft that wraps next
/// to the buttons can fit on one full-width line, so measuring the last
/// displayed height to choose the next layout would oscillate between them.
struct ChatComposerLayout: Layout {
    let singleLine: CGFloat
    let hardBreak: Bool

    private func frames(width: CGFloat, views: Subviews) -> [CGRect] {
        guard views.count == 4 else { return [] }
        let gap = WorkbenchDesign.Space.compactInset
        let plus = views[0].sizeThatFits(.unspecified)
        let submit = views[3].sizeThatFits(.unspecified)
        let toolsWidth = max(0, width - plus.width - submit.width - 2 * gap)
        let tools = views[2].sizeThatFits(.init(width: toolsWidth, height: nil))
        let rowHeight = max(plus.height, tools.height, submit.height)
        let inlineWidth = max(0, toolsWidth - tools.width - gap)
        let stacked = hardBreak || inlineWidth < singleLine ||
            views[1].sizeThatFits(.init(width: inlineWidth, height: nil)).height > max(singleLine, rowHeight) + 1
        let editorWidth = stacked ? width : inlineWidth
        let editor = views[1].sizeThatFits(.init(width: editorWidth, height: nil))
        let height = stacked ? editor.height + gap + rowHeight : max(editor.height, rowHeight)
        func control(_ size: CGSize, x: CGFloat) -> CGRect {
            CGRect(origin: .init(x: x, y: height - size.height), size: size)
        }
        return [
            control(plus, x: 0),
            CGRect(x: stacked ? 0 : plus.width + gap, y: stacked ? 0 : height - editor.height,
                   width: editorWidth, height: editor.height),
            control(tools, x: stacked ? plus.width + gap : width - submit.width - gap - tools.width),
            control(submit, x: width - submit.width)
        ]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? WorkbenchDesign.Shell.minimumCenterWidth
        return .init(width: width, height: frames(width: width, views: subviews).last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, frames(width: bounds.width, views: subviews)) {
            view.place(at: .init(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: .init(rect.size))
        }
    }
}

enum ChatInspectorTab: String, CaseIterable { case conversations, artifacts, sources }
enum ChatPreparationTab: String, CaseIterable { case settings, assets, tools }

enum ChatNarrowPanel: String, Identifiable {
    case sessions, inspector
    var id: Self { self }
}

extension ChatPresentationLayout {
    static func dismissesNarrowPanel(_ panel: ChatNarrowPanel, width: CGFloat,
                                     sidebarRequested: Bool, inspectorRequested: Bool) -> Bool {
        let sidebar = showsSidebar(width: width, requested: sidebarRequested)
        switch panel {
        case .sessions: return sidebar
        case .inspector: return showsInspector(width: width, requested: inspectorRequested, sidebar: sidebar)
        }
    }
}

enum ChatDetail: Identifiable {
    case edit(ChatEdit), preview(WorkflowAssetReference)
    case projectAttachments(UUID), context(UUID), storage(ObjectIdentifier)
    case request(ChatAttempt)
    case message(ChatSession, ChatMessage, ChatAttempt?), raw(UUID, String), searchHit(ChatSearchHit)
    case comparison(UUID, UUID), presetImport([ChatPromptPreset], Data)
    case conversationImport(Data, String)
    case citation(ChatQuoteSource, ChatQuoteSelection)
    case quote(UUID, ChatQuoteSource), artifact(ChatArtifactContent), fields([ChatAnswerField])
    case knowledgeDirectory(UUID, URL, ChatKnowledgeDirectoryInventory, Bool)

    var isEdit: Bool {
        if case .edit = self { return true }
        return false
    }

    var id: String {
        switch self {
        case .edit(let edit): "edit-\(edit.id)"
        case .request(let attempt): "request-\(attempt.id)"
        case .message(let session, let message, _): "message-detail-\(session.id)-\(message.id)"
        case .raw(let id, _): "raw-output-\(id)"
        case .searchHit(let hit): "search-\(hit.sessionID)-\(hit.messageID?.uuidString ?? "title")-\(hit.revisionID?.uuidString ?? "original")"
        case .context(let owner): "context-\(owner)"
        case .storage(let owner): "chat-storage-\(owner)"
        case .projectAttachments(let owner): "project-attachments-\(owner)"
        case .preview(let reference): "preview-\(reference.assetID)"
        case .comparison(let session, let attempt): "compare-\(session)-\(attempt)"
        case .presetImport: "preset-import"
        case .conversationImport: "conversation-import"
        case .knowledgeDirectory(let owner, let url, _, _): "knowledge-directory-\(owner)-\(url.path)"
        case .artifact(let value): "artifact-\(value.id)-\(value.revision)"
        case .fields(let values): "fields-\(values.first?.answer.assetID.uuidString ?? "empty")"
        case .citation(let source, let q): "citation-\(source.id)-\(source.version)-\(q.utf16Location)-\(q.utf16Length)"
        case .quote(let session, let source): "quote-\(session)-\(source.id)"
        }
    }
}

struct ChatSearchJump: Equatable {
    let sessionID: UUID
    let messageID: UUID
    let ticket = UUID()
}

enum ChatContextSessionList {
    static func visible(_ sessions: [ChatSession], archived: Bool, deleted: Bool,
                        favoritesOnly: Bool, tag: String) -> [ChatSession] {
        sessions.enumerated().filter { pair in
            let item = pair.element
            return item.archived == archived && (item.contextChoices?.deletedAt != nil) == deleted &&
                (tag.isEmpty || item.contextChoices?.tags.contains(tag) == true) &&
                (!favoritesOnly || item.contextChoices?.favoriteMessageIDs.isEmpty == false)
        }.sorted { lhs, rhs in
            let left = lhs.element.contextChoices?.pinned == true
            let right = rhs.element.contextChoices?.pinned == true
            return left == right ? lhs.offset > rhs.offset : left
        }.map { $0.element }
    }
}

/// These commands are used by the hosted controls and by the presentation fixture.
@MainActor enum ChatContextCommands {
    static func open(_ hit: ChatSearchHit, in chat: ChatController) throws -> ChatSearchJump? {
        guard let session = chat.state.sessions.first(where: { $0.id == hit.sessionID }),
              session.contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.deletedConversation") }
        guard ChatHistorySearch.isCurrent(hit, in: session) else { throw DIssue(code: "chat.error.searchChanged") }
        try chat.selectSession(session.id)
        guard let messageID = hit.messageID else { return nil }
        // An ancestor is already visible; changing the leaf would discard the rest of this path.
        if !chat.selectedPath.contains(where: { $0.id == messageID }) {
            try chat.selectLeaf(messageID, sessionID: session.id)
        }
        return .init(sessionID: session.id, messageID: messageID)
    }

    static func adopt(_ text: String, messageID: UUID, sessionID: UUID,
                      in chat: ChatController, origin: ChatTextRevision.Origin? = nil) throws {
        guard chat.state.selectedSessionID == sessionID else {
            throw DIssue(code: "chat.error.returnToAdopt")
        }
        guard let session = chat.selectedSession,
              let attemptID = session.messages.first(where: { $0.id == messageID && $0.role == .assistant })?.attemptID,
              canAdopt(session.attempts.first(where: { $0.id == attemptID }), in: chat) else {
            throw DIssue(code: "chat.error.answerNotReadyToAdopt")
        }
        _ = try chat.adoptAnswer(messageID, text: text, sessionID: sessionID, origin: origin)
    }

    static func choices(_ session: ChatSession, mutate: (inout ChatContextChoices) -> Void,
                        in chat: ChatController) throws {
        guard let current = chat.state.sessions.first(where: { $0.id == session.id }) else {
            throw DIssue(code: "chat.error.missingConversation")
        }
        var value = current.contextChoices ?? .init()
        mutate(&value)
        try chat.updateContextChoices(value, sessionID: session.id)
    }

    static func canAdopt(_ attempt: ChatAttempt?, in chat: ChatController) -> Bool {
        guard let attempt, attempt.permitsAnswerUse,
              !chat.isRunning, chat.pendingSaveAttemptID == nil, chat.saveIssue == nil else { return false }
        return !attempt.answerBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult static func selectVersion(_ revisionID: UUID?, messageID: UUID, sessionID: UUID,
                              in chat: ChatController) throws -> ChatSearchJump? {
        guard chat.state.selectedSessionID == sessionID,
              let session = chat.selectedSession,
              let attemptID = session.messages.first(where: { $0.id == messageID && $0.role == .assistant })?.attemptID,
              canAdopt(session.attempts.first(where: { $0.id == attemptID }), in: chat) else {
            throw DIssue(code: "chat.error.versionNotReady")
        }
        let previous = session.selectedAnswer(messageID: messageID)?.revisionID
        try chat.selectAnswerRevision(revisionID, messageID: messageID, sessionID: sessionID)
        // An explicit version change invalidates an offset inside the former
        // text. Reuse the bounded, owner-checked message navigation; ordinary
        // scrolling, page restoration and selecting the same version stay put.
        return previous == revisionID ? nil : .init(sessionID: sessionID, messageID: messageID)
    }
}

enum ChatContextRowStatus: String, Equatable {
    case currentQuestion, excluded, summarized, adopted, included

    static func forMessage(_ message: ChatMessage, in session: ChatSession, summaryUses: [ChatContextSummary] = []) -> Self {
        if message.role == .user && session.selectedLeafID == message.id &&
            session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .currentQuestion
        }
        if session.contextChoices?.excludedMessageIDs.contains(message.id) == true { return .excluded }
        if summaryUses.contains(where: { $0.source.coveredMessageIDs.contains(message.id) }) { return .summarized }
        if session.selectedAnswer(messageID: message.id)?.revisionID != nil { return .adopted }
        return .included
    }

    var canExclude: Bool { self != .currentQuestion }

}

struct ChatSheetQueue<Detail: Identifiable> {
    var narrowPanel: ChatNarrowPanel?
    var detail: Detail?
    private(set) var pendingDetail: Detail?
    private(set) var narrowSheetVisible = false

    init() {}

    mutating func openNarrow(_ panel: ChatNarrowPanel) {
        narrowPanel = panel
        narrowSheetVisible = true
    }

    mutating func present(_ item: Detail) {
        if narrowSheetVisible {
            pendingDetail = item
            narrowPanel = nil
        } else {
            detail = item
        }
    }

    mutating func didDismissNarrowPanel() {
        guard narrowPanel == nil else { return }
        narrowSheetVisible = false
        if let pendingDetail {
            detail = pendingDetail
            self.pendingDetail = nil
        }
    }
}

/// VoiceOver Find may inspect virtual rows far beyond the clip view. Limit discovery
/// to the viewport and a screen of context in each direction as the reader scrolls.
struct ChatVoiceOverRange: ViewModifier {
    let enabled: Bool
    @State private var inRange = false

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(true, isEnabled: enabled && !inRange)
            .background {
                if enabled {
                    Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                        .onGeometryChange(for: Bool.self) { row in
                            guard let clip = row.bounds(of: .scrollView), clip.height > 0 else { return false }
                            return CGRect(origin: .zero, size: row.size)
                                .intersects(clip.insetBy(dx: 0, dy: -clip.height))
                        } action: { inRange = $0 }
                        .onDisappear { inRange = false }
                }
            }
    }
}

struct ChatReadingMarker: NSViewRepresentable {
    let owner: ChatReadingMarkers
    let sessionID: UUID
    let messageID: UUID
    final class MarkerView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> MarkerView { MarkerView() }
    func updateNSView(_ view: MarkerView, context: Context) {
        owner.register(view, messageID: messageID, sessionID: sessionID)
    }
}

#if DEBUG
/// The existing layout probe measures offscreen fixtures. This bounded trace
/// supplies the missing command/callback order in an ordinary diagnostic App.
/// It observes only IDs, counts and geometry; never message text or input state.
@MainActor enum ChatScrollTrace {
    static let enabled = ProcessInfo.processInfo.environment["D_CHAT_SCROLL_TRACE"] == "1"
        && UUID(uuidString: ProcessInfo.processInfo.environment["D_UI_TEST_SESSION"] ?? "") != nil
    private static var count = 0
    static var canRecord: Bool { enabled && count <= 512 }
    static func write(_ values: [String: Any]) {
        guard canRecord else { return }
        var row = count == 512 ? ["event": "limit", "incomplete": true] : values
        row["sequence"] = count
        row["uptime"] = ProcessInfo.processInfo.systemUptime
        count += 1
        guard let bytes = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              let text = String(data: bytes, encoding: .utf8) else { return }
        NSLog("D_CHAT_SCROLL_TRACE %@", text)
    }
}
#endif

private enum ChatLayoutSpace { static let name = "chat-presentation-layout" }

extension View {
    @ViewBuilder
    func chatMeasured(_ id: String, probe: ((String, CGRect) -> Void)?) -> some View {
        if let probe {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChatLayoutSpace.name)) }
                action: { probe(id, $0) }
        } else { self }
    }
}


struct ChatScrollRestoration: Equatable {
    let ticket = UUID()
    let sessionID: UUID
    let followsBottom: Bool
    let anchor: UUID?

    func isCurrent(sessionID: UUID?, pending: Self?) -> Bool {
        sessionID == self.sessionID && pending?.ticket == ticket
    }

    func currentSession(in state: ChatState, pending: Self?) -> ChatSession? {
        guard isCurrent(sessionID: state.selectedSessionID, pending: pending) else { return nil }
        return state.sessions.first { $0.id == sessionID }
    }
}

enum ChatPresentationText {
    static func branchSummary(_ message: ChatMessage, you: String, assistant: String) -> String {
        let summary = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return String((summary.isEmpty ? (message.role == .user ? you : assistant) : summary).prefix(44))
    }
}

/// Presentation for a Store-owned chat. Lead owns construction, loading, and
/// model selection; this view never constructs a second controller or backend.
@MainActor
struct ChatWorkbenchView: View {
    func refinement(_ key: String, _ en: String, _ zh: String) -> String {
        workflowText(language, "refinement.chat." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en)
    }

    @Bindable var chat: ChatController
    let model: WorkbenchModel
    let onChooseModel: () -> Void
    let onImagePrompt: ((String, UUID?) -> Void)?
    @State var dismissedSuggestions: Set<UUID> = []
    struct SuggestionSource: Equatable {
        let session: UUID
        let draft: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session == rhs.session && lhs.draft.utf8.elementsEqual(rhs.draft.utf8)
        }
    }
    var suggestionSource: SuggestionSource? {
        chat.selectedSession.map { SuggestionSource(session: $0.id, draft: $0.draft) }
    }
    @State var suggestion: (source: SuggestionSource, prompt: String)?
    let onRecoverModel: () -> Void
    let onOpenLibrary: () -> Void
    let onImportAsset: () -> Void
    let importTargetTitle: String
    let onSavedAsset: (WorkflowAssetReference) -> Void
    let onRetainTemporary: ((WorkflowAssetReference, Bool, UUID) async throws -> Void)?
    let onAssetsChanged: () -> Void
    let onSavedValue: ((WorkflowDatum, UUID) async throws -> Void)?
    let onResolveSharedAsset: ((UUID, UUID?) async throws -> ProjectStore)?

    @Environment(\.dLanguageStore) var language
    @Environment(\.accessibilityVoiceOverEnabled) var voiceOverEnabled
    @State var commandScope = WorkbenchCommandScope()
    @State var search = ""
    @State var showArchived = false
    @State var showDeleted = false
    @State var favoritesOnly = false
    @State var selectedTag = ""
    @State var searchJump: ChatSearchJump?
    @State var pendingBottomScroll: UUID?
    @State var lastTailUpdate = DispatchTime(uptimeNanoseconds: 0)
    @State var inspectedAttemptID: UUID?
    @State var showContextPreview = false
    @State var lastBodyWidth: CGFloat = 0
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.openWorkbenchSettings) var openSettings
    @State var advancedModelSettingsExpanded = false
    @State var limitFocusRequest: UUID?
    @State var limitFocusSessionID: UUID?
    @State private var samplingFocus = TextSamplingFocus()
    @State var contextExpanded = false
    @State var organizationExpanded = false
    @State var organizationRequest = 0
    @State var speechExpanded = false
    @Environment(\.workbenchContentVisible) var workspaceVisible
    @State var enteringMessages: Set<UUID> = []
    @State var emptyDraftSession = ChatSession()
    @State var rejectedDraftOwner: ObjectIdentifier?
    @State var fullStorage: StorageSnapshot?
    struct StorageSnapshot: Equatable {
        let owner: ObjectIdentifier
        let revision: UInt64
        let limit: Int
    }
    var storageSnapshot: StorageSnapshot? {
        guard chat.isLoaded, let limit = chat.state.storageLimitBytes else { return nil }
        return StorageSnapshot(owner: ObjectIdentifier(chat), revision: chat.state.revision, limit: limit)
    }
    @State var composerUsesTwoRows = false
    @State var composerFileTargeted = false
    @State var composerAssetTargeted = false
    @State var composerLink = false
    @State var composerFocusRequest: UUID?
    @State private var pendingMessageFocus: ChatMessageFocusReturn?
    @State var messageFocusReturn: ChatMessageFocusReturn?
    @Environment(\.workbenchSidebars) private var sharedSidebars
    @Environment(\.workbenchLayoutObservation) var layoutObservation
    @State private var localSidebars = WorkbenchSidebarState()
    private var sidebars: WorkbenchSidebarState { sharedSidebars ?? localSidebars }
    var showSidebar: Bool {
        get { sidebars.leading }
        nonmutating set { sidebars.leading = newValue }
    }
    @State var preparationTab: ChatPreparationTab = .settings
    @State var sourceSelections: [UUID: ChatSourceSelection] = [:]
    var showInspector: Bool {
        get { sidebars.trailing }
        nonmutating set { sidebars.trailing = newValue }
    }
    @State private var sidebarWasPresented = false
    @State var inspectorTab: ChatInspectorTab = .conversations
    @State var sheets = ChatSheetQueue<ChatDetail>()
    @State var messagePreview: WorkflowAssetReference?
    @State var followsBottom = true
    @State var hasNewContent = false
    let scrollStates: ChatReadingStateStore
    @State var readingMarkers = ChatReadingMarkers()
    @State var visibleMessageID: UUID?
    @State var userScrollingTranscript = false
    @State var scrollRestoration: ChatScrollRestoration?
    @State var issues: [UUID: String] = [:]
    @State var importFailures: [UUID: [AttachmentImportFailure]] = [:]
    @State var issueCodes: [UUID: String] = [:]
    @State var issueArguments: [UUID: [String: String]] = [:]
    @State var globalIssue: String?
    @State var globalIssueCode: String?
    @State var globalIssueArguments: [String: String] = [:]
    @State var newPresetName = ""
    @State var filePanelBusy = false
    @State var ocrImport = false
    var textWorkspaceActions: (WorkbenchGenerationCommand) -> AnyView
    private var openToolsRequest: ChatToolsNavigationRequest?
    private var onToolsOpened: (UUID) -> Void
    var layoutProbe: ((String, CGRect) -> Void)?

    func observingLayout(_ observer: @escaping (String, CGRect) -> Void) -> Self {
        var copy = self
        copy.layoutProbe = observer
        return copy
    }

    init(chat: ChatController, model: WorkbenchModel,
         onChooseModel: @escaping () -> Void,
         onImagePrompt: ((String, UUID?) -> Void)? = nil,
         onRecoverModel: (() -> Void)? = nil,
         onOpenLibrary: @escaping () -> Void = {},
         onImportAsset: @escaping () -> Void = {},
         importTargetTitle: String = "",
         openToolsRequest: ChatToolsNavigationRequest? = nil,
         onToolsOpened: @escaping (UUID) -> Void = { _ in },
         onSavedAsset: @escaping (WorkflowAssetReference) -> Void,
         onRetainTemporary: ((WorkflowAssetReference, Bool, UUID) async throws -> Void)? = nil,
         onAssetsChanged: @escaping () -> Void,
         onSavedValue: ((WorkflowDatum, UUID) async throws -> Void)? = nil,
         onResolveSharedAsset: ((UUID, UUID?) async throws -> ProjectStore)? = nil,
         textWorkspaceActions: @escaping (WorkbenchGenerationCommand) -> AnyView = { _ in AnyView(EmptyView()) },
         initialPreparationTab: String = "settings",
         initialInspectorVisible: Bool = false,
         initialSettingsVisible: Bool = false,
         initialContextPreviewVisible: Bool = false,
         initialInspectedAttemptID: UUID? = nil,
         initiallyFollowsBottom: Bool = true,
         initiallyHasNewContent: Bool = false) {
        self.textWorkspaceActions = textWorkspaceActions
        self.openToolsRequest = openToolsRequest
        self.onToolsOpened = onToolsOpened
        self.chat = chat; self.model = model; self.onChooseModel = onChooseModel
        self.onImagePrompt = onImagePrompt
        self.onRecoverModel = onRecoverModel ?? onChooseModel
        self.onOpenLibrary = onOpenLibrary; self.onImportAsset = onImportAsset; self.importTargetTitle = importTargetTitle
        self.scrollStates = model.readingState(for: chat)
        self.onSavedAsset = onSavedAsset; self.onRetainTemporary = onRetainTemporary; self.onAssetsChanged = onAssetsChanged; self.onSavedValue = onSavedValue
        self.onResolveSharedAsset = onResolveSharedAsset
        let initialSidebars = WorkbenchSidebarState()
        initialSidebars.trailing = initialInspectorVisible
        _localSidebars = State(initialValue: initialSidebars)
        _inspectorTab = State(initialValue: initialInspectedAttemptID == nil ? .conversations : .sources)
        // Compatibility for callers requesting the system-prompt editor: it now lives on the left.
        _preparationTab = State(initialValue: ChatPreparationTab(rawValue: initialPreparationTab) ?? .settings)
        _showContextPreview = State(initialValue: initialContextPreviewVisible)
        _contextExpanded = State(initialValue: initialContextPreviewVisible)
        _inspectedAttemptID = State(initialValue: initialInspectedAttemptID)
        let saved = chat.selectedSession.flatMap { scrollStates.state(for: $0, owner: chat) }
        _followsBottom = State(initialValue: saved?.followsBottom ?? initiallyFollowsBottom)
        _hasNewContent = State(initialValue: saved?.hasNewContent ?? initiallyHasNewContent)
        _visibleMessageID = State(initialValue: saved?.anchor)
    }

    func label(_ key: String, _ fallback: String) -> String {
        workflowText(language, "chat." + key, fallback: fallback)
    }
    func newLabel(_ key: String, english: String = "", chinese: String = "") -> String {
        workflowText(language, "chat." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    var session: ChatSession? { chat.selectedSession }
    func canRun(_ session: ChatSession) -> Bool {
        (chat.rejectedPrompts[session.id] == nil && ChatRunAdmission.allows(session, isRunning: chat.isRunning,
            hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
            invalidFields: chat.invalidParameterFields))
    }
    struct AttachmentImportFailure {
        let name: String
        let raw: String
        let code: String?
        var arguments: [String: String] = [:]
    }
    func reportImportFailures(_ failures: [AttachmentImportFailure], for sessionID: UUID) {
        report(nil, for: sessionID)
        importFailures[sessionID] = failures.isEmpty ? nil : failures
    }
    @ViewBuilder func importFailureText(for sessionID: UUID) -> some View {
        if let failures = importFailures[sessionID] {
            let message = failures.map { item in
                let summary = ChatErrorText.display(item.raw, code: item.code, arguments: item.arguments, language: language)
                if VideoImportDiagnostic(item.code, item.arguments) != nil {
                    return summary + (item.name.isEmpty ? "" : "\n" + item.name)
                }
                return (item.name.isEmpty ? "" : item.name + ": ") + summary
            }.joined(separator: "\n")
            Text(message).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            ForEach(Array(failures.enumerated()), id: \.offset) { _, item in
                if let video = VideoImportDiagnostic(item.code, item.arguments) {
                    video.technicalInformation(language)
                }
            }
        }
    }
    func report(_ message: String?, for sessionID: UUID?, code: String? = nil, arguments: [String: String] = [:]) {
        if let sessionID { importFailures[sessionID] = nil; issues[sessionID] = message; issueCodes[sessionID] = code; issueArguments[sessionID] = message == nil ? nil : arguments }
        else { globalIssue = message; globalIssueCode = code; globalIssueArguments = message == nil ? [:] : arguments }
    }
    func visibleSessions(_ sessions: [ChatSession]) -> [ChatSession] {
        ChatContextSessionList.visible(sessions, archived: showArchived, deleted: showDeleted,
                                       favoritesOnly: favoritesOnly, tag: selectedTag)
    }
    func searchHits(_ sessions: [ChatSession]) -> [ChatSearchHit] {
        guard !showDeleted else { return [] }
        #if DEBUG
        ChatRowUpdateProbe.searchQuery?()
        #endif
        return ChatHistorySearch.matches(in: visibleSessions(sessions), query: search)
    }
    func allTags(_ sessions: [ChatSession]) -> [String] {
        Array(Set(sessions.filter { ($0.contextChoices?.deletedAt != nil) == showDeleted }
            .flatMap { $0.contextChoices?.tags ?? [] })).sorted()
    }

    @Environment(\.workbenchNavigationTop) private var navigationTop
    var body: some View {
        GeometryReader { geometry in
            let sidebarShown = showSidebar
            let inspectorShown = showInspector
            let shell = WorkbenchShellLayout(viewport: geometry.size, navigationTop: navigationTop,
                requested: sidebars.requestedWidths(at: geometry.size.width), leading: sidebarShown, trailing: inspectorShown)
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                Group {
                    if chat.canRestartUnreadableChat {
                        ContentUnavailableView {
                            Label(workflowText(language, "chat.repair.title"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(workflowText(language, "chat.repair.detail"))
                        } actions: {
                            Button(workflowText(language, "common.action.showInFinder")) {
                                NSWorkspace.shared.activateFileViewerSelecting([chat.store.rootURL.appendingPathComponent("quick-chat.json")])
                            }
                            Button(workflowText(language, "chat.repair.restart")) {
                                Task { await chat.restartUnreadableChat() }
                            }
                        }
                    } else if !chat.isLoaded {
                        VStack(spacing: 0) {
                            conversationTitle(nil)
                            ContentUnavailableView(label("loadFailed", "聊天记录不可用"), systemImage: "exclamationmark.triangle",
                                description: Text(chat.error.map { ChatErrorText.display($0, code: chat.errorCode, arguments: chat.errorArguments ?? [:], language: language) } ?? label("loading", "正在读取聊天记录…")))
                        }
                    } else if let session, session.isUnreadable {
                        ContentUnavailableView(workflowText(language, "chat.repair.pageTitle"), systemImage: "exclamationmark.triangle",
                            description: Text(workflowText(language, "chat.repair.pageDetail")))
                    } else if let session {
                        conversation(session, width: geometry.size.width, height: geometry.size.height, sidebarShown: sidebarShown)
                    } else {
                        emptyConversation(width: geometry.size.width, sidebarShown: sidebarShown)
                    }
                }
                if chat.isLoaded, session?.isUnreadable != true {
                    if let name = chat.preservedChatFilename, chat.state.sessions.isEmpty {
                        Text(workflowText(language, "chat.repair.preserved", arguments: ["name": name]))
                    }
                    if let session, session.archived || session.contextChoices?.deletedAt != nil {
                        closedComposer(session).chatMeasured("composer-readonly", probe: layoutProbe)
                    } else {
                        composer(session ?? emptyDraftSession, availableHeight: geometry.size.height)
                            .chatMeasured("composer", probe: layoutProbe)
                    }
                }
                }
                .frame(width: shell.center.width, height: shell.center.height)
                .workbenchMeasureLayout("chat-center")
                .transaction { $0.animation = nil }
                .chatMeasured("conversation", probe: layoutProbe)
                .position(x: shell.center.midX, y: shell.center.midY)
                .transaction { $0.animation = nil }

                WorkbenchSidebar(leading: true, expanded: sidebarShown,
                    title: preparationTab == .assets ? consistencyText(language, "TAB-CHAT-LEFT-ASSETS") : consistencyText(language, "tabs." + preparationTab.rawValue),
                    identifier: "chat-sessions-toggle", hostIdentifier: "chat-sessions-host",
                    toggle: { showSidebar.toggle(); sidebarWasPresented = showSidebar }, header: { AnyView(preparationTabs) }) {
                        configurationPane
                    }.frame(width: shell.widths.leading, height: shell.panelHeight)
                    .chatMeasured("sessions-pane", probe: layoutProbe)
                    .position(x: shell.panel(leading: true).midX, y: shell.panel(leading: true).midY)
                WorkbenchSidebar(leading: false, expanded: inspectorShown,
                    title: inspectorTitle,
                    identifier: "chat-inspector-toggle", hostIdentifier: "chat-inspector-host",
                    toggle: { showInspector.toggle() }, header: { AnyView(inspectorTabs) }) {
                        inspector
                    }.frame(width: shell.widths.trailing, height: shell.panelHeight)
                    .chatMeasured("inspector-pane", probe: layoutProbe)
                    .position(x: shell.panel(leading: false).midX, y: shell.panel(leading: false).midY)
            }
            // Pane content owns its clipping. The layout container must leave
            // room for each floating plate's outer shadow.
            .environment(\.workbenchMaximumSidebarWidth, WorkbenchShellLayout.maximumWidth(at: geometry.size.width))
            .environment(\.workbenchPanelWidths, shell.widths)
            .onAppear { sidebarWasPresented = sidebarShown; lastBodyWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in lastBodyWidth = width }

        }
        .background(WorkbenchCommandWindow(scope: commandScope))
        .focusedSceneValue(\.workbenchChat, workspaceVisible ? chatCommands : nil)
        .coordinateSpace(name: ChatLayoutSpace.name)
        .environment(\.workbenchMenuContext, "chat:\(ObjectIdentifier(chat)):\(ObjectIdentifier(chat.store)):\(chat.state.selectedSessionID?.uuidString ?? "none")")
        .task(id: suggestionSource) { [source = suggestionSource] in
            guard !Task.isCancelled, source == suggestionSource else { return }
            suggestion = nil
            guard onImagePrompt != nil, let source, !source.draft.isEmpty,
                  !dismissedSuggestions.contains(source.session) else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, let prompt = await ChatImageSuggestion.proposal(for: source.draft),
                  !Task.isCancelled, suggestionSource == source,
                  !dismissedSuggestions.contains(source.session) else { return }
            suggestion = (source, prompt)
        }
        .task(id: openToolsRequest) {
            if let openToolsRequest {
                guard openToolsRequest.matches(chat) else { onToolsOpened(openToolsRequest.id); return }
                showSidebar = true; preparationTab = .tools
                onToolsOpened(openToolsRequest.id)
            }
        }
        .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
        // Computing usage may encode the transcript. Only check an explicit limit
        // on load or after a save. Failed admissions report synchronously below.
        .onChange(of: storageSnapshot, initial: true) { _, snapshot in
            guard let snapshot else { fullStorage = nil; return }
            fullStorage = (try? chat.storageUsage().isAtLimit) == true ? snapshot : nil
        }
        .onChange(of: chat.storageLimitRequiresDecision) { _, blocked in
            // Keep failures available to the parameter and import callers.
            // Retire only the matching notice when admission succeeds again.
            guard !blocked, chat.saveIssueCode != Self.storageLimitCode else { return }
            if rejectedDraftOwner == ObjectIdentifier(chat), !emptyDraftSession.draft.isEmpty,
               chat.state.selectedSessionID == nil {
                // Saving a larger cap is not a send. Admit the rejected first
                // paste under the original draft identity, without resubmitting.
                editComposer(emptyDraftSession.draft, captured: emptyDraftSession.id)
                if storageBlocked { return }
            }
            for id in issueCodes.filter({ $0.value == Self.storageLimitCode }).keys {
                report(nil, for: id)
            }
            if globalIssueCode == Self.storageLimitCode { report(nil, for: nil) }
        }
        .onChange(of: ObjectIdentifier(chat)) { _, _ in
            emptyDraftSession = ChatSession()
            rejectedDraftOwner = nil
            if case .storage = sheets.detail { sheets.detail = nil }
            messagePreview = nil
            sourceSelections = [:]; pendingMessageFocus = nil; messageFocusReturn = nil; pendingBottomScroll = nil
        }
        .onChange(of: workspaceVisible) { _, visible in
            if !visible {
                pendingMessageFocus = nil; messageFocusReturn = nil; pendingBottomScroll = nil
            }
        }
        .onChange(of: chat.state.selectedSessionID) { _, _ in
            composerFocusRequest = nil; pendingMessageFocus = nil; messageFocusReturn = nil; pendingBottomScroll = nil
        }
        .onChange(of: session?.selectedLeafID) { _, leaf in
            if messageFocusReturn?.leafID != leaf { messageFocusReturn = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            messageFocusReturn = nil
        }
        .onChange(of: ChatMessageAcceptance(owner: ObjectIdentifier(chat), session: chat.state.selectedSessionID,
            loaded: chat.isLoaded, visible: workspaceVisible, count: session?.messages.count ?? 0)) { before, after in
            enteringMessages = after.acceptsArrival(after: before) ? Set((session?.messages.suffix(after.count - before.count) ?? []).map(\.id)) : []
        }
        .preferredColorScheme(model.chatDisplaySettings.resolvedColorScheme)
        .task {
            let preferences = model.chatDisplaySettings
            chat.onPersistedTerminal = { _ in
                if preferences.preferences.endSound == true { NSSound(named: "Glass")?.play() }
            }
            if !chat.isLoaded { await chat.load() }
        }
        .workbenchSheet(item: Binding(get: { sheets.detail }, set: { sheets.detail = $0 }), title: detailTitle,
            size: sheets.detail?.isEdit == true ? .form : .read, onDismiss: returnMessageFocus) { item in
            detailContent(item)
        }
    }

    func settings(_ session: ChatSession) -> some View {
        let definition = session.configuration.flatMap { WorkflowRegistry.standard.definition(for: $0) }
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            rulesBlock(session)
            VStack(alignment: .leading, spacing: 0) {
                presetsRow(session)
                WorkbenchDivider()
                ChatOutputFormatPanel(chat: chat, sessionID: session.id)
                    .id(session.id.uuidString + ":output-format")
                WorkbenchDivider()
                DisclosureGroup(newLabel("contextMemory"), isExpanded: $contextExpanded) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        if showContextPreview { contextPreviewPanel(session) }
                        Text(newLabel("contextScopeHint")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        ChatMemoryPanel(chat: chat, session: session, wording: { en, zh in newLabel(en, english: en, chinese: zh) })
                            .id(session.id.uuidString + ":memory")
                    }
                }.disclosureGroupStyle(WorkbenchDisclosureStyle())
                WorkbenchDivider()
                ChatAssistancePanel(chat: chat, session: session, section: .organization, expanded: $organizationExpanded,
                    wording: { en, zh in newLabel(en, english: en, chinese: zh) })
                    .disclosureGroupStyle(WorkbenchDisclosureStyle())
                    .id(session.id.uuidString + ":organization").id("conversation-organization")
                WorkbenchDivider()
                DisclosureGroup(newLabel("advancedModelSettings"), isExpanded: $advancedModelSettingsExpanded) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        parameterFields(session, definition: definition, advanced: false)
                        parameterFields(session, definition: definition, advanced: true)
                        DisclosureGroup(newLabel("templatePreview")) {
                            Text(newLabel("templatePurpose")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            ChatTemplatePanel(chat: chat, sessionID: session.id).id(session.id.uuidString + ":template")
                        }
                    }
                }.disclosureGroupStyle(WorkbenchDisclosureStyle())
                #if DEBUG
                .samplingHitMarker("chat-advanced-disclosure")
                #endif
            }.modifier(ChatContentBlock())
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                Text(label("futureOnly", "更改只影响之后的生成。")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                DisclosureGroup(newLabel("technicalName")) {
                    Text(newLabel("systemPromptMeaning")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if let notes = session.importLossNotes, !notes.isEmpty {
                    DisclosureGroup(newLabel("importLosses")) {
                        if let losses = session.importLossDetails { ChatImportLossList(losses: losses) }
                        else { ForEach(notes.indices, id: \.self) { Text(notes[$0]).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) } }
                    }
                }
                if session.originSessionID != nil {
                    Text(label("forkOrigin", "此对话从另一条路径分叉；原对话仍保留。")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
            }.padding(.horizontal, WorkbenchDesign.Space.labelInset)
        }
    }

    private func rulesBlock(_ session: ChatSession) -> some View {
        let title = label("systemPrompt", "系统提示（默认空）")
        let defaults = newLabel("defaultRulesSettings")
        let pointSize = CGFloat(model.chatDisplaySettings.preferences.textPointSize)
        let range = chatEditorHeightRange(pointSize: pointSize)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            HStack(spacing: WorkbenchDesign.Space.block) {
                Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                Spacer(minLength: 0)
                WorkbenchMenu(title) {
                    WorkbenchMenuAction(label("clearSystem", "清空系统提示")) {
                        perform(sessionID: session.id) { try chat.setSystemPrompt("", sessionID: session.id) }
                    }
                    WorkbenchMenuAction(defaults) { openSettings?("defaults") }
                        .disabled(openSettings == nil).accessibilityIdentifier("chat-edit-default-system")
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: WorkbenchDesign.Icon.compactAction))
                }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.messageAction))
                    .help(title).accessibilityLabel(title)
            }
            NativeTextEditor(value: chat.rejectedPrompts[session.id] ?? session.systemPrompt, editEpoch: 0, isEditable: true,
                accessibilityIdentifier: "chat-system-\(session.id.uuidString)",
                accessibilityLabel: title,
                onEdit: { value in perform(sessionID: session.id) { try chat.editSystemPrompt(value, sessionID: session.id) } },
                pointSize: pointSize, contentHeight: range, transparentBackground: true,
                foregroundColor: NSColor(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor))
                .id(session.id.uuidString + ":system")
                .fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.top, WorkbenchDesign.Space.block).padding(.bottom, WorkbenchDesign.Space.labelInset)
            .modifier(ChatContentBlock())
    }

    private func presetsRow(_ session: ChatSession) -> some View {
        let title = CommonText.chatPresets.text(language)
        let canApply = chat.isLoaded && !session.archived && session.contextChoices?.deletedAt == nil && chat.saveIssue == nil
        return HStack(spacing: WorkbenchDesign.Space.block) {
            Text(title)
            Spacer(minLength: 0)
            WorkbenchMenu(title) {
                WorkbenchMenuRows(items: chat.state.presets.map { preset in
                    .init(id: preset.id.uuidString, title: preset.name + " · " +
                        newLabel(preset.configuration == nil ? "rulesOnly" : "rulesAndModel"),
                        enabled: canApply,
                        action: { perform(sessionID: session.id) { try chat.applyPreset(preset.id, sessionID: session.id) } })
                })
                if !chat.state.presets.isEmpty { WorkbenchMenuDivider() }
                WorkbenchMenuAction(newLabel("manageCommonPresets")) { openSettings?("defaults") }.disabled(openSettings == nil)
            } label: {
                ChatSettingsMenuLabel(title: newLabel("applyPreset"))
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .help(title).accessibilityLabel(title)
        }.frame(minHeight: WorkbenchDesign.Height.row)
            .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
    }

    func composerHeightLimit(_ available: CGFloat, font: NSFont, singleLine: CGFloat) -> CGFloat {
        let maxLines = WorkbenchDesign.Chat.maximumInputLines
        let full = chatEditorLineHeight(lines: maxLines, font: font)
        guard full > available else { return full }
        let step = max(1, (full - singleLine) / CGFloat(max(1, maxLines - 1)))
        let lines = min(maxLines, max(1, 1 + Int((available - singleLine) / step)))
        return chatEditorLineHeight(lines: lines, font: font)
    }

    @ViewBuilder private func parameterFields(_ session: ChatSession, definition: WorkflowOperationDefinition?, advanced: Bool) -> some View {
        if let node = session.configuration, let definition {
            let common = ["thinking", node.outputBudgetKey, "thinkingBudgetTokens",
                          "thinkingBudget", "temperature", "topP"]
            let editable = definition.fields.filter { !DeclaredFieldRules.hides($0.id, on: node) }
            let fields = advanced ? editable.filter {
                !["modelID", "task", "messagesJSON", "outputMode"].contains($0.id) && !common.contains($0.id)
            } : common.compactMap { key in editable.first { $0.id == key } }
            let prefix = session.id.uuidString + ":"
            let raw = Dictionary(uniqueKeysWithValues: chat.parameterText.compactMap { key, value -> (String, String)? in
                key.hasPrefix(prefix) ? (String(key.dropFirst(prefix.count)), value) : nil
            })
            ForEach(fields) { field in
                if field.id != fields.first?.id { WorkbenchDivider() }
                if field.id == "toolsJSON" {
                    Text(newLabel("customTools")).font(.subheadline)
                    Text(label("toolsUnexecuted", "仅向模型提供声明；此字段尚未接通自动执行。右侧工具仍可手动运行。")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                QuickParameterField(ownerID: session.id.uuidString, operationID: node.operationID,
                    modelIdentity: node.parameters["modelID"]?.string,
                    field: field, value: WorkflowParameterPresentation.value(field, node: node),
                    onChange: { value in changeParameter(field.id, value: value, node: node, sessionID: session.id) },
                    raw: raw[field.id],
                    onRaw: samplingFocus.guardingNumericEdit(field.id) { raw in
                        changeNumeric(field: field, raw: raw, node: node, sessionID: session.id)
                    },
                    samplingFocus: samplingFocus,
                    focusRequest: field.id == node.outputBudgetKey && limitFocusSessionID == session.id ? limitFocusRequest : nil,
                    focusHandled: { request in if limitFocusRequest == request { limitFocusRequest = nil } })
                    .chatSettingsRow()
                    .id(field.id + "-" + session.id.uuidString)
                    .textSamplingField(field, operationID: node.operationID, owner: session.id.uuidString, focus: samplingFocus)
                TextBudgetDescription(node: node, field: field, raw: raw)
            }
            if !advanced {
                TextSamplingControls(node: node, raw: raw, owner: session.id.uuidString, focus: samplingFocus) { row, undo in
                    applySampling(row, sessionID: session.id, node: node, undo: undo)
                }
            }
        }
    }

    private func applySampling(_ row: [String: WorkflowScalar], sessionID: UUID, node: WorkflowNode, undo: UndoManager) {
        let keys = Set(row.keys)
        func current(_ owner: ChatController) -> WorkflowNode? {
            guard owner.selectedSession?.id == sessionID, let current = owner.selectedSession?.configuration,
                  current.id == node.id, current.operationID == node.operationID,
                  current.parameters["modelID"] == node.parameters["modelID"] else { return nil }
            return current
        }
        func read(_ owner: ChatController) -> TextSamplingEdit.Snapshot? {
            guard let current = current(owner) else { return nil }
            var result = TextSamplingEdit.Snapshot(values: current.parameters.filter { keys.contains($0.key) })
            for key in keys {
                let input = sessionID.uuidString + ":" + key
                result.raw[key] = owner.parameterText[input]
                if owner.invalidParameterFields.contains(input) { result.invalid.insert(key) }
            }
            return result
        }
        guard current(chat) == node, let before = read(chat) else { return }
        TextSamplingEdit.apply(to: chat, undo: undo, name: workflowText(language, "chat.sampling.useRecommended"),
            before: before, after: .init(values: row), read: read,
            write: { owner, replacement in
                guard var updated = current(owner) else { return false }
                for key in keys { updated.parameters[key] = replacement.values[key] }
                do {
                    try owner.updateConfiguration(updated, sessionID: sessionID)
                } catch {
                    report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error),
                        arguments: ChatToolIssue.arguments(error) ?? [:])
                    return false
                }
                for key in keys {
                    let input = sessionID.uuidString + ":" + key
                    owner.parameterText[input] = replacement.raw[key]
                    if replacement.invalid.contains(key) { owner.invalidParameterFields.insert(input) }
                    else { owner.invalidParameterFields.remove(input) }
                }
                samplingFocus.replacedSamplingValues()
                if !owner.invalidParameterFields.contains(where: { $0.hasPrefix(sessionID.uuidString + ":") }) {
                    report(nil, for: sessionID)
                }
                return true
            })
    }

    @State var submittingFromComposer = false
    func focusReturnToken(for message: UUID, in session: UUID) -> UUID? {
        guard let request = messageFocusReturn, request.messageID == message,
              request.sessionID == session else { return nil }
        return request.token
    }

    private func returnMessageFocus() {
        guard sheets.detail == nil else { return }
        messagePreview = nil
        guard let request = pendingMessageFocus else { return }
        pendingMessageFocus = nil
        // Run after the shared child panel restores its native responder.
        DispatchQueue.main.async {
            guard sheets.detail == nil, sheets.narrowPanel == nil,
                  NSApp.isActive, commandScope.permitsVisibleCommands, commandScope.permitsNavigation,
                  request.matches(owner: ObjectIdentifier(chat), session: session, visible: workspaceVisible) else { return }
            messageFocusReturn = request
        }
    }

    func acceptMessageFocusReturn(_ token: UUID) -> Bool {
        guard let request = messageFocusReturn, request.token == token else { return false }
        messageFocusReturn = nil
        return NSApp.isActive && sheets.detail == nil && sheets.narrowPanel == nil &&
            commandScope.permitsVisibleCommands && commandScope.permitsNavigation &&
            request.matches(owner: ObjectIdentifier(chat), session: session, visible: workspaceVisible)
    }

    func present(_ item: ChatDetail) {
        messageFocusReturn = nil
        pendingMessageFocus = nil
        if case .edit(let edit) = item, let message = edit.messageID,
           edit.kind == .message || edit.kind == .answer {
            pendingMessageFocus = .init(owner: ObjectIdentifier(chat), sessionID: edit.sessionID,
                editID: edit.id, messageID: message, leafID: session?.selectedLeafID)
        }
        // Close the actual narrow pane as well as its presentation state before
        // replacing it with a detail sheet. Inline panes remain in place.
        if sheets.narrowPanel != nil { closeNarrowPanel() }
        sheets.present(item)
    }

    func closeNarrowPanel(keepPreference: Bool = true) {
        if !keepPreference {
            switch sheets.narrowPanel {
            case .sessions: showSidebar = false
            case .inspector: showInspector = false
            case nil: break
            }
        }
        sheets.narrowPanel = nil
        sheets.didDismissNarrowPanel()
    }

    func createSession() {
        do {
            if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
            searchJump = nil
            try ChatNewConversation.create(in: chat, title: workflowText(language, "quick.textWorkspace.newConversation"), language: language)
            closeNarrowPanel()
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    func editSheet(_ edit: ChatEdit) -> some View {
        ChatEditForm(edit: edit, issue: issues[edit.sessionID], issueCode: issueCodes[edit.sessionID], issueArguments: issueArguments[edit.sessionID] ?? [:], onCancel: { sheets.detail = nil }, onCommit: { text in
                switch edit.kind {
                case .rename: try chat.rename(edit.sessionID, title: text)
                case .message:
                    guard let id = edit.messageID else { throw DIssue(code: "chat.error.missingMessage") }
                    guard chat.state.selectedSessionID == edit.sessionID else { throw DIssue(code: "chat.error.returnToEditMessage") }
                    let replacement = try chat.editUserMessage(id, text: text, sessionID: edit.sessionID)
                    if pendingMessageFocus?.editID == edit.id {
                        pendingMessageFocus?.messageID = replacement
                        pendingMessageFocus?.leafID = replacement
                    }
                case .answer:
                    guard let id = edit.messageID else { throw DIssue(code: "chat.error.missingAnswer") }
                    try ChatContextCommands.adopt(text, messageID: id, sessionID: edit.sessionID, in: chat)
                case .tags:
                    guard let session = chat.state.sessions.first(where: { $0.id == edit.sessionID }) else {
                        throw DIssue(code: "chat.error.missingConversation")
                    }
                    let tags = text.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    try ChatContextCommands.choices(session, mutate: { $0.tags = tags }, in: chat)
                case .defaultSystem: try chat.setDefaultSystemPrompt(text)
                }
        }, onFlush: { try await chat.flush() }, onSaved: { sheets.detail = nil })
    }
}

struct ChatEdit: Identifiable {
    enum Kind: Equatable { case rename, message, answer, tags, defaultSystem }
    let id = UUID()
    let kind: Kind
    let sessionID: UUID
    let messageID: UUID?
    let text: String

    @MainActor func title(_ language: UILanguageStore?) -> String {
        switch kind {
        case .rename: workflowText(language, "close04.chat.rename")
        case .message: workflowText(language, "chat.createBranch")
        case .answer: workflowText(language, "chat.editAdopt")
        case .tags: workflowText(language, "canvas.library.editTags")
        case .defaultSystem: workflowText(language, "chat.editDefaultSystem")
        }
    }
}

@MainActor
private struct ChatEditForm: View {
    let edit: ChatEdit
    let issue: String?
    let issueCode: String?
    let issueArguments: [String: String]
    let onCancel: () -> Void
    let onCommit: (String) throws -> Void
    let onFlush: () async throws -> Void
    let onSaved: () -> Void
    @Environment(\.workbenchChildClose) private var closeGate
    @Environment(\.chatDisplayPreferences) private var preferences
    @FocusState private var renameFocused: Bool
    @State private var applied = false
    @State private var text: String
    @State private var saving = false
    @State private var saveFailure: String?
    @State private var saveFailureCode: String?
    @State private var saveFailureArguments: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language

    private func label(_ key: String, _ fallback: String) -> String {
        workflowText(language, "chat." + key, fallback: fallback)
    }
    private func newLabel(_ key: String, english: String = "", chinese: String = "") -> String {
        workflowText(language, "chat." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }

    init(edit: ChatEdit, issue: String?, issueCode: String?, issueArguments: [String: String], onCancel: @escaping () -> Void, onCommit: @escaping (String) throws -> Void, onFlush: @escaping () async throws -> Void, onSaved: @escaping () -> Void) {
        self.edit = edit; self.issue = issue; self.issueCode = issueCode; self.issueArguments = issueArguments; self.onCancel = onCancel; self.onCommit = onCommit; self.onFlush = onFlush; self.onSaved = onSaved
        _text = State(initialValue: edit.text)
    }
    private var cannotSave: Bool {
        saving || ((edit.kind == .rename || edit.kind == .message || edit.kind == .answer) &&
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var actionTitle: String {
        if applied { return CommonText.retrySaving.text(language) }
        switch edit.kind {
        case .rename: return newLabel("done")
        case .message: return label("createBranch", "创建分支")
        case .answer: return label("saveAndUse", "保存并采用")
        case .tags, .defaultSystem: return label("save", "保存")
        }
    }

    var body: some View {
        let pointSize = CGFloat(preferences.textPointSize)
        let title = edit.title(language)
        VStack(alignment: .trailing, spacing: WorkbenchDesign.Space.groupInset) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    if edit.kind == .message { Text(label("editMessageNote", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                    if edit.kind == .answer { Text(newLabel("originalPreserved")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                    if edit.kind == .tags { Text(newLabel("tagLines")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                    if edit.kind == .rename {
                        TextField(title, text: $text)
                            .textFieldStyle(.plain).font(.system(size: pointSize))
                            .padding(WorkbenchDesign.Space.block).workbenchInputSurface()
                            .accessibilityIdentifier("chat-edit-\(edit.sessionID.uuidString)")
                            .disabled(applied).focused($renameFocused)
                            .onSubmit(submit)
                            .onAppear { renameFocused = true }
                    } else {
                        NativeTextEditor(value: text, editEpoch: 0, isEditable: !applied && !saving,
                            accessibilityIdentifier: "chat-edit-\(edit.sessionID.uuidString)", accessibilityLabel: title,
                            onEdit: { text = $0 }, pointSize: pointSize,
                            contentHeight: chatEditorHeightRange(pointSize: pointSize))
                            .id(edit.id).fixedSize(horizontal: false, vertical: true).workbenchInputSurface()
                    }
                    if let issue = saveFailure ?? issue {
                        WorkbenchIssueText(raw: issue, key: saveFailure == nil ? issueCode : saveFailureCode,
                            arguments: saveFailure == nil ? issueArguments : saveFailureArguments)
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: WorkbenchDesign.Space.block) {
                Button {
                    if let closeGate { closeGate.requestClose() } else { onCancel() }
                } label: { Text(label("cancel", "取消")).frame(maxWidth: .infinity) }
                    .buttonStyle(WorkbenchGlassButtonStyle()).keyboardShortcut(.cancelAction)
                Button(action: submit) { Text(actionTitle).frame(maxWidth: .infinity) }
                    .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(cannotSave)
                    .accessibilityIdentifier("chat-edit-save")
                    .help(applied ? label("clarity.retrySaveHelp", "只重试保存，不重新生成。") : "")
            }.frame(maxWidth: pointSize * (edit.kind == .rename && !applied ? 14 : 28))
        }.workbenchSheetTextPadding().disabled(saving)
        .workbenchCloseProtection(isDirty: applied || text != edit.text, isSaving: saving, allowsDiscard: !applied, save: { try await saveDraft() })
    }

    private func submit() {
        guard !cannotSave else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await saveDraft(); onSaved() }
            catch {
                saveFailure = error.localizedDescription
                saveFailureCode = ChatToolIssue.code(error)
                saveFailureArguments = ChatToolIssue.arguments(error) ?? [:]
            }
        }
    }

    private func saveDraft() async throws {
        if !applied { try onCommit(text); applied = true }
        try await onFlush()
    }
}

/// Explicit value boundary: construction of menus/Markdown stays inside body.
/// Independent run/speech observations used by the content still invalidate it;
/// mutable chat.state is read only in action closures, never during this row's render.
struct ChatMessageRow<Content: View>: View, Equatable {
    struct Projection: Equatable {
        let owner: ObjectIdentifier
        let sessionID: UUID
        let message: ChatMessage
        let attempt: ChatAttempt?
        let siblings: [ChatMessage]
        let choices: ChatContextChoices?
        let selectedLeafID: UUID?
        let canExclude: Bool
        let archived: Bool
        let hasConfiguration: Bool
        let canRun: Bool
        let canReplay: Bool
        let canAdopt: Bool
        let speech: ChatSpeechPlaybackState
        let language: String
        var reusedSearch: ChatReusedSearchSource? = nil
        var latestAnswer = false
        var pendingSave = false
        var saveIssue: String? = nil
        var focusReturn: UUID? = nil
    }
    let projection: Projection
    @ViewBuilder let content: () -> Content
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.projection == rhs.projection }
    var body: some View {
        #if DEBUG
        let _ = ChatRowUpdateProbe.body?(projection.message.id)
        #endif
        content()
    }
}
#if DEBUG
@MainActor enum ChatRowUpdateProbe {
    static var messageToolsVariant: ((UUID, String, Bool) -> Void)?
    static var body: ((UUID) -> Void)?
    static var browserBody: (() -> Void)?
    static var searchQuery: (() -> Void)?
}
#endif

/// The history browser observes stored message text only while searching. Its
/// ordinary list depends on summaries, not unsent draft or streaming bytes.
struct ChatSessionBrowser<Content: View>: View, Equatable {
    struct Projection: Equatable {
        struct Summary: Equatable {
            let id: UUID; let title: String; let count: Int; let archived: Bool
            let choices: ChatContextChoices?; let leaf: UUID?
        }
        struct SearchSource: Equatable {
            let messages: [ChatMessage]; let attempts: [ChatAttempt]
        }
        let owner: ObjectIdentifier
        let summaries: [Summary]
        let sources: [SearchSource]
        let selected: UUID?
        let query: String
        let archived: Bool; let deleted: Bool; let favorites: Bool; let tag: String; let language: String
        let filePanelBusy: Bool
        let isLoaded: Bool
        let hasSaveIssue: Bool
        init(owner: ObjectIdentifier, sessions: [ChatSession], selected: UUID?, query: String,
             archived: Bool, deleted: Bool, favorites: Bool, tag: String, language: String, filePanelBusy: Bool,
             isLoaded: Bool = true, hasSaveIssue: Bool = false) {
            self.owner = owner; self.selected = selected; self.query = query
            self.archived = archived; self.deleted = deleted; self.favorites = favorites
            self.tag = tag; self.language = language
            self.filePanelBusy = filePanelBusy
            self.isLoaded = isLoaded; self.hasSaveIssue = hasSaveIssue
            summaries = sessions.map { .init(id: $0.id, title: $0.title, count: $0.messages.count,
                archived: $0.archived, choices: $0.contextChoices, leaf: $0.selectedLeafID) }
            sources = query.isEmpty || deleted ? [] : sessions.map { .init(messages: $0.messages, attempts: $0.attempts) }
        }
    }
    let projection: Projection
    @ViewBuilder let content: () -> Content
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.projection == rhs.projection }
    var body: some View {
        #if DEBUG
        let _ = ChatRowUpdateProbe.browserBody?()
        #endif
        content()
    }
}
