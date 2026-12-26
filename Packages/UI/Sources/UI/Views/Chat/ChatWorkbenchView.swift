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

/// Shared presentation gate for every control that can start model work.
/// ChatController still performs the final admission check.
enum ChatRunAdmission {
    static func allowsReplay(_ session: ChatSession, attempt: ChatAttempt, isRunning: Bool,
                             hasPendingSave: Bool, hasSaveIssue: Bool) -> Bool {
        guard let seed = attempt.node.parameters["seed"]?.string, UInt64(seed) != nil else { return false }
        return !session.archived && session.contextChoices?.deletedAt == nil && !isRunning && !hasPendingSave && !hasSaveIssue &&
            attempt.sessionID == session.id && attempt.status != .running && attempt.status != .saving
    }

    static func allows(_ session: ChatSession, isRunning: Bool, hasPendingSave: Bool,
                       hasSaveIssue: Bool, invalidFields: Set<String>) -> Bool {
        !session.archived && session.contextChoices?.deletedAt == nil && session.configuration != nil && !isRunning &&
        !hasPendingSave && !hasSaveIssue &&
        !invalidFields.contains(where: { $0.hasPrefix(session.id.uuidString + ":") })
    }

    static func allowsSend(_ session: ChatSession, isRunning: Bool, hasPendingSave: Bool,
                           hasSaveIssue: Bool, invalidFields: Set<String>) -> Bool {
        allows(session, isRunning: isRunning, hasPendingSave: hasPendingSave,
               hasSaveIssue: hasSaveIssue, invalidFields: invalidFields) &&
        !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor enum ChatNewConversation {
    /// The usual only-model selection waits until generation ends. Until then,
    /// carry the generating conversation's model, never its other settings.
    @discardableResult
    static func create(in chat: ChatController, title: String, language: UILanguageStore?) throws -> UUID {
        let source = chat.canStopGeneration ? chat.activeSessionID ?? chat.preparingSendSessionID : nil
        let node = chat.state.sessions.first { $0.id == source }?.configuration
        let id = try chat.newSession(title: title)
        if let node, let identity = node.parameters["modelID"]?.string, !identity.isEmpty,
           let carried = configuration(operation: node.operationID, identity: identity, language: language) {
            try chat.selectModelConfiguration(carried, sessionID: id)
        }
        return id
    }

    static func configuration(operation: String, identity: String, language: UILanguageStore?) -> WorkflowNode? {
        guard let definition = WorkflowRegistry.standard.operation(operation)?.definition else { return nil }
        var node = definition.makeNode { key, fallback in workflowText(language, key, fallback: fallback) }
        node.title = WorkflowCanvasPresentation.operationTitle(definition, language: language)
        node.parameters["modelID"] = .text(identity); node.parameters["outputMode"] = .text("text")
        return node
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
private struct ChatComposerLayout: Layout {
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

private enum ChatInspectorTab: String, CaseIterable { case conversations, artifacts, sources }
private enum ChatPreparationTab: String, CaseIterable { case settings, assets, tools }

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

private enum ChatDetail: Identifiable {
    case edit(ChatEdit), preview(WorkflowAssetReference)
    case projectAttachments(UUID), context(UUID), storage(ObjectIdentifier)
    case request(ChatAttempt)
    case message(ChatSession, ChatMessage, ChatAttempt?), raw(UUID, String), searchHit(ChatSearchHit)
    case comparison(UUID, UUID), presetImport([ChatPromptPreset], Data)
    case conversationImport(Data, String)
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
              session.contextChoices?.deletedAt == nil else { throw WorkflowIssue("对话已删除或不存在。", code: "chat.error.deletedConversation") }
        guard ChatHistorySearch.isCurrent(hit, in: session) else { throw WorkflowIssue("搜索命中的内容已变化，请重新搜索。", code: "chat.error.searchChanged") }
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
            throw WorkflowIssue("请返回原对话后再采用此回答。", code: "chat.error.returnToAdopt")
        }
        guard let session = chat.selectedSession,
              let attemptID = session.messages.first(where: { $0.id == messageID && $0.role == .assistant })?.attemptID,
              canAdopt(session.attempts.first(where: { $0.id == attemptID }), in: chat) else {
            throw WorkflowIssue("回答仍在运行、待保存或等待工具完成，不能采用。", code: "chat.error.answerNotReadyToAdopt")
        }
        _ = try chat.adoptAnswer(messageID, text: text, sessionID: sessionID, origin: origin)
    }

    static func choices(_ session: ChatSession, mutate: (inout ChatContextChoices) -> Void,
                        in chat: ChatController) throws {
        guard let current = chat.state.sessions.first(where: { $0.id == session.id }) else {
            throw WorkflowIssue("对话不存在。", code: "chat.error.missingConversation")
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
            throw WorkflowIssue("请等待回答完成并返回原对话后再选择版本。", code: "chat.error.versionNotReady")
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

struct ChatScrollPosition: Equatable {
    let offset: CGFloat
    let distanceToBottom: CGFloat
    var viewport: CGSize = .zero
    var contentHeight: CGFloat = 0

    static func movedUpToRead(previous: Self, current: Self) -> Bool {
        let previousExtent = previous.offset + previous.distanceToBottom
        let currentExtent = current.offset + current.distanceToBottom
        return abs(currentExtent - previousExtent) <= 1
            && current.offset < previous.offset - 1 && current.distanceToBottom > 1
    }

    static func followsBottom(previous: Self, current: Self, wasFollowing: Bool) -> Bool {
        guard abs(previous.offset - current.offset) > 1 else { return wasFollowing }
        return current.distanceToBottom <= 1
    }
}

struct ChatSessionScrollState {
    var followsBottom: Bool
    var hasNewContent: Bool
    var anchor: UUID?
    var readingPoint: ChatReadingPoint?
    var leafID: UUID?
}

/// Owned by the existing presentation facade, not the conditional chat view. No project I/O,
/// native view ownership or model history retention. Rebinding a controller drops old snapshots.
@MainActor final class ChatReadingStateStore {
    private weak var owner: AnyObject?
    private var snapshots: [UUID: ChatSessionScrollState] = [:]
    weak var markers: ChatReadingMarkers?

    func bind(_ owner: AnyObject) {
        guard self.owner !== owner else { return }
        reset(); self.owner = owner
    }
    func reset() { owner = nil; snapshots.removeAll(); markers = nil }
    func isOwned(by owner: AnyObject) -> Bool { self.owner === owner }
    func state(for session: ChatSession, owner: AnyObject) -> ChatSessionScrollState? {
        bind(owner)
        guard var saved = snapshots[session.id], saved.leafID == session.selectedLeafID,
              saved.anchor.map({ id in ((try? session.path(to: session.selectedLeafID)) ?? []).contains { $0.id == id } }) ?? true else { return nil }
        // A changed output invalidates exact internal geometry, not the user's intent to
        // stay away from Bottom. Restore only the still-current message anchor in that case.
        if saved.readingPoint?.matches(session) == false { saved.readingPoint = nil }
        return saved
    }
    subscript(sessionID: UUID) -> ChatSessionScrollState? {
        get { owner == nil ? nil : snapshots[sessionID] }
        set { if owner != nil { snapshots[sessionID] = newValue } }
    }
    func capture(_ chat: ChatController) {
        guard owner === chat, let session = chat.selectedSession,
              var saved = state(for: session, owner: chat), !saved.followsBottom,
              var point = markers?.capture(sessionID: session.id, path: chat.selectedPath.map(\.id)) else { return }
        point.leafID = session.selectedLeafID
        point.revisionID = session.selectedAnswer(messageID: point.messageID)?.revisionID
        point.outputBytes = session.messages.first { $0.id == point.messageID }?.attemptID
            .flatMap { id in session.attempts.first { $0.id == id } }?.rawText.utf8.count ?? 0
        saved.anchor = point.messageID; saved.readingPoint = point
        snapshots[session.id] = saved
    }
}

/// Ephemeral view geometry, never project data or a continuously bound scroll target.
struct ChatReadingPoint: Equatable {
    let messageID: UUID
    let offset: CGFloat
    let width: CGFloat
    let height: CGFloat
    var leafID: UUID?
    var revisionID: UUID?
    var outputBytes: Int = 0

    func matches(_ session: ChatSession) -> Bool {
        let message = session.messages.first { $0.id == messageID }
        let bytes = message?.attemptID.flatMap { id in session.attempts.first { $0.id == id } }?.rawText.utf8.count ?? 0
        return session.selectedLeafID == leafID && message != nil
            && session.selectedAnswer(messageID: messageID)?.revisionID == revisionID && bytes == outputBytes
    }
}

@MainActor final class ChatReadingMarkers {
    private struct Key: Hashable { let sessionID: UUID; let messageID: UUID }
    private struct Entry { weak var view: NSView? }
    private var entries: [Key: Entry] = [:]

    func register(_ view: NSView, messageID: UUID, sessionID: UUID) {
        entries[Key(sessionID: sessionID, messageID: messageID)] = Entry(view: view)
    }

    func capture(sessionID: UUID, path: [UUID]) -> ChatReadingPoint? {
        entries = entries.filter { $0.value.view != nil }
        for id in path {
            guard let entry = entries[Key(sessionID: sessionID, messageID: id)],
                  let view = entry.view, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
                  let scroll = view.enclosingScrollView else { continue }
            let rect = view.convert(view.bounds, to: nil)
            let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
            // Window coordinates have an upward y axis. Keep the first visible
            // message and its internal reading point, including a small top gap.
            guard rect.intersects(viewport), rect.height > 0 else { continue }
            return .init(messageID: id, offset: rect.maxY - viewport.maxY,
                         width: rect.width, height: rect.height)
        }
        return nil
    }

    func isOnScreen(messageID: UUID, sessionID: UUID) -> Bool {
        guard let view = entries[Key(sessionID: sessionID, messageID: messageID)]?.view,
              view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let clip = view.enclosingScrollView?.contentView else { return false }
        return view.convert(view.bounds, to: nil).intersects(clip.convert(clip.bounds, to: nil))
    }

    /// Puts the end of the lowest message that was laid out in the middle of the viewport.
    /// Rows scrolled far out of view are hidden but keep their place in the document.
    func returnToLaidOutMessages(sessionID: UUID) -> Bool {
        let views = entries.filter { $0.key.sessionID == sessionID }.compactMap { $0.value.view }
            .filter { $0.window != nil && $0.bounds.height > 0 }
        guard let last = views.min(by: { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }),
              let scroll = last.enclosingScrollView else { return false }
        let rect = last.convert(last.bounds, to: nil)
        return align(offset: rect.height - scroll.contentView.bounds.height / 2, rect: rect, in: scroll)
    }

    struct TopAlignment: Equatable {
        let offset: CGFloat
        let messageSize: CGSize
        let viewportSize: CGSize
        var isAligned: Bool { abs(offset) <= 0.5 }
    }

    /// A collapsing live thought can leave the old clip outside the new document.
    /// Never force layout while SwiftUI is replacing the lazy rows.
    func constrain(sessionID: UUID, answer: UUID? = nil, settled: ((Bool) -> Void)? = nil) -> Bool {
        let target = answer.flatMap { entries[Key(sessionID: sessionID, messageID: $0)]?.view }
        let view = target ?? entries.first(where: {
            $0.key.sessionID == sessionID && $0.value.view?.window != nil &&
                $0.value.view?.isHiddenOrHasHiddenAncestor == false
        })?.value.view
        guard let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let scroll = view.enclosingScrollView else { return false }
        let clip = scroll.contentView
        if target != nil, view.bounds.height > 0 {
            _ = align(offset: -clip.bounds.height / 3, rect: view.convert(view.bounds, to: nil), in: scroll)
            if let document = scroll.documentView {
                let remaining = document.isFlipped
                    ? document.bounds.maxY - document.visibleRect.maxY
                    : document.visibleRect.minY - document.bounds.minY
                settled?(remaining <= 1)
            }
            return true
        }
        let point = clip.constrainBoundsRect(clip.bounds).origin
        if abs(point.y - clip.bounds.origin.y) > 0.5 {
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
        }
        return false
    }

    /// Reports geometry before correction so a later layout can confirm that the
    /// explicit search stayed aligned, rather than treating a scroll call as success.
    func alignTop(messageID: UUID, sessionID: UUID, layoutIfNeeded: Bool = true) -> TopAlignment? {
        guard let view = entries[Key(sessionID: sessionID, messageID: messageID)]?.view,
              view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let scroll = view.enclosingScrollView else { return nil }
        if layoutIfNeeded { scroll.layoutSubtreeIfNeeded() }
        // Lazy content may retain the former version's hidden native marker.
        // Its coordinates cannot establish that the selected answer is visible.
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              view.enclosingScrollView === scroll else { return nil }
        let rect = view.convert(view.bounds, to: nil)
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        guard !rect.isEmpty, !viewport.isEmpty, rect.minY.isFinite, rect.maxY.isFinite,
              viewport.minY.isFinite, viewport.maxY.isFinite else { return nil }
        let measured = TopAlignment(offset: rect.maxY - viewport.maxY,
            messageSize: rect.size, viewportSize: viewport.size)
        if !measured.isAligned { _ = align(offset: 0, rect: rect, in: scroll) }
        return measured
    }

    /// Called only after Reader has made the saved message available. It neither
    /// changes focus nor responds to a link's focus/geometry notifications.
    func restore(_ point: ChatReadingPoint, sessionID: UUID, reflow: Bool = false) -> Bool {
        guard let entry = entries[Key(sessionID: sessionID, messageID: point.messageID)],
              let view = entry.view, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let scroll = view.enclosingScrollView else { return false }
        if !reflow { scroll.layoutSubtreeIfNeeded() }
        let rect = view.convert(view.bounds, to: nil)
        let clip = scroll.contentView
        let viewport = clip.convert(clip.bounds, to: nil)
        guard !rect.isEmpty, !viewport.isEmpty, rect.minY.isFinite, rect.maxY.isFinite,
              viewport.minY.isFinite, viewport.maxY.isFinite else { return false }
        // A remounted Markdown view may still have its temporary literal-text size.
        // Do not consume the bounded restoration while layout is incomplete. Permanent
        // reflow keeps Reader's message anchor after that bounded attempt expires.
        guard reflow || (abs(rect.width - point.width) < 1 && abs(rect.height - point.height) < 1) else { return false }
        // If a wide window makes the same paragraph shorter than its old
        // reading offset, keep the anchor message on screen.
        let offset = reflow && point.offset >= rect.height ? 0 : point.offset
        if abs(rect.maxY - viewport.maxY - offset) <= 0.5 { return true }
        return align(offset: offset, rect: rect, in: scroll)
    }

    private func align(offset: CGFloat, rect: CGRect, in scroll: NSScrollView) -> Bool {
        let clip = scroll.contentView
        let viewport = clip.convert(clip.bounds, to: nil)
        guard !rect.isEmpty, !viewport.isEmpty, rect.minY.isFinite, rect.maxY.isFinite,
              viewport.minY.isFinite, viewport.maxY.isFinite, offset.isFinite else { return false }
        let delta = offset - (rect.maxY - viewport.maxY)
        let before = clip.bounds.origin.y
        var proposed = clip.bounds
        proposed.origin.y += clip.isFlipped ? delta : -delta
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scroll.reflectScrolledClipView(clip)
        let movement = clip.bounds.origin.y - before
        let reached = rect.maxY - viewport.maxY + (clip.isFlipped ? movement : -movement)
        return abs(reached - offset) <= 0.5
    }
}

/// VoiceOver Find may inspect virtual rows far beyond the clip view. Limit discovery
/// to the viewport and a screen of context in each direction as the reader scrolls.
private struct ChatVoiceOverRange: ViewModifier {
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

private struct ChatReadingMarker: NSViewRepresentable {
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
@MainActor private enum ChatScrollTrace {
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
    @Bindable var chat: ChatController
    let model: WorkbenchModel
    let onChooseModel: () -> Void
    let onImagePrompt: ((String, UUID?) -> Void)?
    @State private var dismissedSuggestions: Set<UUID> = []
    private struct SuggestionSource: Equatable {
        let session: UUID
        let draft: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session == rhs.session && lhs.draft.utf8.elementsEqual(rhs.draft.utf8)
        }
    }
    private var suggestionSource: SuggestionSource? {
        chat.selectedSession.map { SuggestionSource(session: $0.id, draft: $0.draft) }
    }
    @State private var suggestion: (source: SuggestionSource, prompt: String)?
    let onRecoverModel: () -> Void
    let onOpenLibrary: () -> Void
    let onImportAsset: () -> Void
    let importTargetTitle: String
    let onSavedAsset: (WorkflowAssetReference) -> Void
    let onRetainTemporary: ((WorkflowAssetReference, Bool, UUID) async throws -> Void)?
    let onAssetsChanged: () -> Void
    let onSavedValue: ((WorkflowDatum, UUID) async throws -> Void)?
    let onResolveSharedAsset: ((UUID, UUID?) async throws -> ProjectStore)?

    @Environment(\.dLanguageStore) private var language
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var commandScope = WorkbenchCommandScope()
    @State private var search = ""
    @State private var showArchived = false
    @State private var showDeleted = false
    @State private var favoritesOnly = false
    @State private var selectedTag = ""
    @State private var searchJump: ChatSearchJump?
    @State private var pendingBottomScroll: UUID?
    @State private var lastTailUpdate = DispatchTime(uptimeNanoseconds: 0)
    @State private var inspectedAttemptID: UUID?
    @State private var showContextPreview = false
    @State private var lastBodyWidth: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWorkbenchSettings) private var openSettings
    @State private var advancedModelSettingsExpanded = false
    @State private var limitFocusRequest: UUID?
    @State private var limitFocusSessionID: UUID?
    @State private var samplingFocus = QwenSamplingFocus()
    @State private var contextExpanded = false
    @State private var organizationExpanded = false
    @State private var organizationRequest = 0
    @State private var speechExpanded = false
    @Environment(\.workbenchContentVisible) private var workspaceVisible
    @State private var enteringMessages: Set<UUID> = []
    @State private var emptyDraftSession = ChatSession()
    @State private var rejectedDraftOwner: ObjectIdentifier?
    @State private var fullStorage: StorageSnapshot?
    private struct StorageSnapshot: Equatable {
        let owner: ObjectIdentifier
        let revision: UInt64
        let limit: Int
    }
    private var storageSnapshot: StorageSnapshot? {
        guard chat.isLoaded, let limit = chat.state.storageLimitBytes else { return nil }
        return StorageSnapshot(owner: ObjectIdentifier(chat), revision: chat.state.revision, limit: limit)
    }
    @State private var composerUsesTwoRows = false
    @State private var composerFileTargeted = false
    @State private var composerAssetTargeted = false
    @State private var composerLink = false
    @State private var composerFocusRequest: UUID?
    @State private var pendingMessageFocus: ChatMessageFocusReturn?
    @State private var messageFocusReturn: ChatMessageFocusReturn?
    @Environment(\.workbenchSidebars) private var sharedSidebars
    @Environment(\.workbenchLayoutObservation) private var layoutObservation
    @State private var localSidebars = WorkbenchSidebarState()
    private var sidebars: WorkbenchSidebarState { sharedSidebars ?? localSidebars }
    private var showSidebar: Bool {
        get { sidebars.leading }
        nonmutating set { sidebars.leading = newValue }
    }
    @State private var preparationTab: ChatPreparationTab = .settings
    @State private var sourceSelections: [UUID: ChatSourceSelection] = [:]
    private var showInspector: Bool {
        get { sidebars.trailing }
        nonmutating set { sidebars.trailing = newValue }
    }
    @State private var sidebarWasPresented = false
    @State private var inspectorTab: ChatInspectorTab = .conversations
    @State private var sheets = ChatSheetQueue<ChatDetail>()
    @State private var messagePreview: WorkflowAssetReference?
    @State private var followsBottom = true
    @State private var hasNewContent = false
    private let scrollStates: ChatReadingStateStore
    @State private var readingMarkers = ChatReadingMarkers()
    @State private var visibleMessageID: UUID?
    @State private var userScrollingTranscript = false
    @State private var scrollRestoration: ChatScrollRestoration?
    @State private var issues: [UUID: String] = [:]
    @State private var importFailures: [UUID: [AttachmentImportFailure]] = [:]
    @State private var issueCodes: [UUID: String] = [:]
    @State private var issueArguments: [UUID: [String: String]] = [:]
    @State private var globalIssue: String?
    @State private var globalIssueCode: String?
    @State private var globalIssueArguments: [String: String] = [:]
    @State private var newPresetName = ""
    @State private var filePanelBusy = false
    @State private var ocrImport = false
    private var textWorkspaceActions: (WorkbenchGenerationCommand) -> AnyView
    private var openToolsRequest: ChatToolsNavigationRequest?
    private var onToolsOpened: (UUID) -> Void
    private var layoutProbe: ((String, CGRect) -> Void)?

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

    private func label(_ key: String, _ fallback: String) -> String {
        workflowText(language, "chat." + key, fallback: fallback)
    }
    private func newLabel(_ key: String, english: String = "", chinese: String = "") -> String {
        workflowText(language, "chat." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private var session: ChatSession? { chat.selectedSession }
    private func canRun(_ session: ChatSession) -> Bool {
        (chat.rejectedPrompts[session.id] == nil && ChatRunAdmission.allows(session, isRunning: chat.isRunning,
            hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
            invalidFields: chat.invalidParameterFields))
    }
    private struct AttachmentImportFailure {
        let name: String
        let raw: String
        let code: String?
        var arguments: [String: String] = [:]
    }
    private func reportImportFailures(_ failures: [AttachmentImportFailure], for sessionID: UUID) {
        report(nil, for: sessionID)
        importFailures[sessionID] = failures.isEmpty ? nil : failures
    }
    @ViewBuilder private func importFailureText(for sessionID: UUID) -> some View {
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
    private func report(_ message: String?, for sessionID: UUID?, code: String? = nil, arguments: [String: String] = [:]) {
        if let sessionID { importFailures[sessionID] = nil; issues[sessionID] = message; issueCodes[sessionID] = code; issueArguments[sessionID] = message == nil ? nil : arguments }
        else { globalIssue = message; globalIssueCode = code; globalIssueArguments = message == nil ? [:] : arguments }
    }
    private func visibleSessions(_ sessions: [ChatSession]) -> [ChatSession] {
        ChatContextSessionList.visible(sessions, archived: showArchived, deleted: showDeleted,
                                       favoritesOnly: favoritesOnly, tag: selectedTag)
    }
    private func searchHits(_ sessions: [ChatSession]) -> [ChatSearchHit] {
        guard !showDeleted else { return [] }
        #if DEBUG
        ChatRowUpdateProbe.searchQuery?()
        #endif
        return ChatHistorySearch.matches(in: visibleSessions(sessions), query: search)
    }
    private func allTags(_ sessions: [ChatSession]) -> [String] {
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

    @ViewBuilder private func detailContent(_ item: ChatDetail) -> some View {
        switch item {
        case .edit(let edit): editSheet(edit)
        case .message(let owner, let message, let attempt):
            WorkbenchScrollView { messageDetails(message, session: owner, attempt: attempt).workbenchSheetTextPadding() }
                .workbenchSheet(item: $messagePreview, title: label("preview", "预览"), size: .read) { reference in
                    assetPreview(reference)
                }
        case .context(let owner):
            if let session, session.id == owner {
                WorkbenchScrollView { contextPreviewPanel(session).workbenchSheetTextPadding() }
            }
        case .storage(let owner):
            if owner == ObjectIdentifier(chat) {
                WorkbenchScrollView { WorkbenchChatStorageSection(chat: chat).workbenchSheetTextPadding() }
            }
        case .raw(_, let text):
            VStack(alignment: .leading, spacing: 12) {
                Button(clarity("copyRaw"), systemImage: "doc.on.doc") { copy(text) }
                WorkbenchScrollView { Text(text).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }.workbenchSheetTextPadding()

        case .searchHit(let hit):
            VStack(alignment: .leading, spacing: 12) {
                Text(label(hit.textVersion == .selected ? "searchSelectedVersion" : "searchOriginalVersion", "")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                Button(CommonText.copy.text(language), systemImage: "doc.on.doc") { copy(hit.sourceText) }
                WorkbenchScrollView { Text(hit.sourceText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }.workbenchSheetTextPadding()
        case .request(let attempt):
            WorkbenchScrollView { requestInspectionPanel(attempt).workbenchSheetTextPadding() }

        case .projectAttachments(let owner):
            ChatProjectAttachmentSheet(chat: chat, sessionID: owner, resolveSession: {
                    guard let id = try composerOwner(owner, creating: true) else { throw CancellationError() }; return id
                },
                wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                close: { sheets.detail = nil })
        case .knowledgeDirectory(let owner, let url, let inventory, let scoped):
            ChatKnowledgeDirectorySheet(inventory: inventory, wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                importEntries: { entries in
                    guard chat.state.sessions.contains(where: { $0.id == owner }) else { throw WorkflowIssue("原会话已离开。", code: "chat.error.originalSessionClosed") }
                    await importURLs(entries.map(\.url), sessionID: owner, knowledge: true, directoryEntries: entries)
                    if let failure = importFailures[owner]?.first {
                        throw WorkflowIssue(failure.raw, code: failure.code ?? "workflow.stepStatus.failed", arguments: failure.arguments)
                    }
                    if let issue = issues[owner] { throw WorkflowIssue(issue, code: issueCodes[owner] ?? "workflow.stepStatus.failed", arguments: issueArguments[owner] ?? [:]) }
                }, close: { sheets.detail = nil })
                .onDisappear { if scoped { url.stopAccessingSecurityScopedResource() } }
        case .artifact(let content):
            ChatArtifactEditor(content: content, mermaidDocument: ChatMermaidDocument.document,
                onSave: { value in
                    let saved = try await chat.saveArtifact(value)
                    onAssetsChanged(); return saved
                }, onClose: { sheets.detail = nil })

        case .fields(let choices):
            ChatAnswerFieldSheet(choices: choices, wording: { en, zh in newLabel(en, english: en, chinese: zh) },
                onSave: { field, publication, useInWorkflow in
                    let activity = try chat.beginExternalActivity(); defer { chat.endExternalActivity(activity) }
                    let envelope = try await chat.saveAnswerField(field, assetID: publication, name: workflowText(language, "chat.answerFieldSheet.assetName"), sourceName: workflowText(language, "chat.message.responseAssetName"))
                    try Task.checkCancellation()
                    if chat.isTemporary {
                        guard let source = envelope.fields?["source"]?.assetReferences.first, let onRetainTemporary else { throw WorkflowIssue("长期保存入口不可用。", code: "chat.error.retainUnavailable") }
                        if useInWorkflow, let onSavedValue { try await onSavedValue(envelope, activity) }
                        else { try await onRetainTemporary(source, false, activity) }
                    } else {
                        onAssetsChanged()
                        if useInWorkflow, let onSavedValue { try await onSavedValue(envelope, activity) }
                    }
                }, onClose: { sheets.detail = nil })
        case .quote(let sessionID, let source):
            ChatQuoteSheet(chat: chat, sessionID: sessionID, source: source,
                onSaved: { onAssetsChanged() }, onKeep: { reference, workflow, activity in
                    if chat.isTemporary {
                        guard let onRetainTemporary else { throw WorkflowIssue("长期保存入口不可用。", code: "chat.error.retainUnavailable") }
                        try await onRetainTemporary(reference, workflow, activity)
                    } else {
                        onAssetsChanged()
                        if workflow, let onSavedValue { try await onSavedValue(.asset(reference), activity) }
                    }
                }, onClose: { sheets.detail = nil })
        case .comparison(let sessionID, let attemptID):
            ChatComparisonPanel(chat: chat, sessionID: sessionID, sourceAttemptID: attemptID,
                onClose: { sheets.detail = nil })
        case .presetImport(let presets, let data):
            VStack(alignment: .trailing, spacing: WorkbenchDesign.Space.contentInset) {
                WorkbenchScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        Text(newLabel("importPresetsNote"))
                        ForEach(presets) { item in
                            VStack(alignment: .leading) {
                                Text(item.name).font(.headline)
                                Text(item.prompt).textSelection(.enabled)
                                if let configuration = item.configuration { Text(configuration.operationID).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                            }.padding(.vertical, 6)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(newLabel("importCopies")) {
                    perform(sessionID: chat.state.selectedSessionID) { try chat.importPresets(data); sheets.detail = nil }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }.workbenchSheetTextPadding()
        case .conversationImport(let data, let title):
            ChatConversationImportSheet(data: data, title: title, containsImport: { id in chat.state.sessions.contains { $0.id == id } },
                onClose: { sheets.detail = nil }, onAccept: { index, chosenTitle, allowingLosses, importID in
                    _ = try await chat.importConversation(data, title: chosenTitle, allowingLosses: allowingLosses,
                                                          importID: importID, selectedConversationIndex: index,
                                                          defaultTitle: workflowText(language, "chat.import.defaultTitle"))
                })
        case .preview(let preview): assetPreview(preview)
        }
    }

    private func assetPreview(_ reference: WorkflowAssetReference) -> some View {
        WorkbenchScrollView {
            QuickAssetPreview(store: chat.store, reference: reference, compact: false).workbenchSheetTextPadding()
        }
    }

    private func emptyConversation(width: CGFloat, sidebarShown: Bool) -> some View {
        VStack(spacing: 0) {
            conversationTitle(nil)
            ChatEmptyConversationView(onNew: {
                createSession()
                if chat.state.selectedSessionID != nil { onChooseModel() }
            }).disabled(chat.saveIssue != nil).frame(maxHeight: .infinity)
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .chatMeasured("empty-conversation", probe: layoutProbe)
    }

    private func refinement(_ key: String, _ en: String, _ zh: String) -> String {
        workflowText(language, "refinement.chat." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en)
    }

    private var preparationTabs: some View {
        WorkbenchSidebarTabs(title: consistencyText(language, "BAR-LEFT"), selection: $preparationTab, choices: [
                (.settings, consistencyText(language, "TAB-CHAT-LEFT-SETTINGS")),
                (.assets, consistencyText(language, "TAB-CHAT-LEFT-ASSETS")),
                (.tools, consistencyText(language, "TAB-CHAT-LEFT-TOOLS"))], helpPrefix: "TAB-CHAT-LEFT-", measurementScope: "chat-left")
    }
    private var configurationPane: some View {
        VStack(spacing: 0) {

            WorkbenchSidebarPages(selection: preparationTab, choices: ChatPreparationTab.allCases, identifier: "chat-left") { tab in
                switch tab {
                case .settings: configurationContent
                case .assets:
                    if let session { materialsContent(session) }
                case .tools:
                    if let session { toolsContent(session) }
                }
            }
        }
    }
    private var configurationContent: some View {
        ScrollViewReader { proxy in
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    if let session, let node = session.configuration,
                       let definition = WorkflowRegistry.standard.operation(node.operationID)?.definition {
                        let identity = node.parameters["modelID"]?.string ?? ""
                        WorkbenchModelCard(definition: definition, modelID: node.parameters["modelID"]?.string,
                            choices: model.projectSession.explicitModelChoices, status: readiness(identity),
                            statusProject: model.projectSession,
                            change: onChooseModel, canChange: chat.isLoaded && session.contextChoices?.deletedAt == nil,
                            changeUnavailableReason: consistencyText(language, !chat.isLoaded ? "help.reason.loading" : "help.reason.deleted"),
                            blockSymbol: "text.bubble")
                            .accessibilityIdentifier("chat-model-picker").chatMeasured("change-model", probe: layoutProbe)
                        WorkbenchModelRecoveryView(identity: identity,
                            project: model.projectSession, onRecover: onRecoverModel)
                            .modifier(ChatContentBlock())
                            .disabled(chat.isRunning || !chat.isLoaded || session.contextChoices?.deletedAt != nil)
                    } else {
                        let title = CommonText.chat.text(language)
                        let change = label("changeModel", "更换模型")
                        Button(action: onChooseModel) {
                            WorkbenchModelBlockLabel(symbol: "text.bubble", title: title) { Text(change) }
                        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                            .disabled(!chat.isLoaded || session?.contextChoices?.deletedAt != nil)
                            .help(change).accessibilityLabel(change).accessibilityIdentifier("chat-model-picker")
                    }
                    if let session {
                        settings(session).id(session.id.uuidString + ":settings")
                    } else {
                        Button(label("new", "新建")) { createSession() }.disabled(!chat.isLoaded || chat.saveIssue != nil)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.onChange(of: organizationRequest) { _, _ in proxy.scrollTo("conversation-organization", anchor: .top) }
                .onChange(of: limitFocusRequest, initial: true) { _, request in
                    if request != nil, let owner = limitFocusSessionID, session?.id == owner {
                        proxy.scrollTo("maximumOutputTokens-" + owner.uuidString, anchor: .center)
                    }
                }
        }
    }

    private func materialsContent(_ session: ChatSession) -> some View {
        VStack(spacing: WorkbenchDesign.Space.block) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.historyInset) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                        HStack {
                            Text(workflowText(language, "close04.chat.attachments")).fontWeight(.semibold)
                            Spacer(minLength: 0)
                            attachmentMenu(session, sidebar: true)
                        }.padding(.leading, WorkbenchDesign.Space.block)
                        if !session.attachments.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(session.attachments) { item in
                                    if item.id != session.attachments.first?.id { WorkbenchDivider() }
                                    attachmentRow(item, removable: true, sessionID: session.id)
                                        .padding(.horizontal, WorkbenchDesign.Space.contentInset)
                                }
                            }.modifier(ChatContentBlock())
                        }
                    }
                    ChatKnowledgePanel(chat: chat, session: session, quote: { id in
                        perform(sessionID: session.id) { present(.quote(session.id, try chat.quoteSource(kind: .document, id: id, sessionID: session.id))) }
                    },
                        importDocuments: { Task { await chooseAttachments(for: session.id, knowledge: true) } },
                        importDirectory: { Task { await chooseKnowledgeDirectory(for: session.id) } },
                        preview: { present(.preview($0)) },
                        wording: { english, chinese in
                            language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english
                        }).id(session.id.uuidString + ":knowledge")
                }
            }
            WorkbenchActionRow(workflowText(language, "close04.chat.review"), icon: "eye") {
                present(.context(session.id))
            }.modifier(ChatContentBlock())
                .accessibilityIdentifier("chat-context-preview-toggle")
        }
    }

    private func toolsContent(_ session: ChatSession) -> some View {
        WorkbenchScrollView {
            ChatToolsPanel(chat: chat, session: session,
                chooseSearchCredential: { _ in openSettings?("network") },
                openArtifact: { present(.artifact($0)) },
                wording: { en, zh in newLabel(en, english: en, chinese: zh) })
                .id(session.id.uuidString + ":tools")
                .padding(WorkbenchDesign.Space.block).modifier(ChatContentBlock())
        }
    }

    private var conversationBrowser: some View {
        let sessions = chat.state.sessions, selected = chat.state.selectedSessionID
        return ChatSessionBrowser(projection: .init(owner: ObjectIdentifier(chat), sessions: sessions,
            selected: selected, query: search, archived: showArchived, deleted: showDeleted,
            favorites: favoritesOnly, tag: selectedTag, language: language?.effectiveLanguageIdentifier ?? "",
            filePanelBusy: filePanelBusy, isLoaded: chat.isLoaded, hasSaveIssue: chat.saveIssue != nil)) {
                sidebarContent(sessions, selected: selected, filePanelBusy: filePanelBusy)
            }.equatable()
    }

    private func sidebarContent(_ sessions: [ChatSession], selected: UUID?, filePanelBusy: Bool) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let filter = workflowText(language, "baseline02.library.filters")
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: "magnifyingglass").font(.system(size: WorkbenchDesign.Icon.tool)).accessibilityHidden(true)
                    TextField(newLabel("lexicalSearch"), text: $search)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("chat-history-search")
                        .help(label("searchHelp", "")).disabled(showDeleted)
                }
                .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.trailing, WorkbenchDesign.Space.contentInset)
                .frame(minHeight: WorkbenchDesign.Height.composerControl)
                .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("glass-chat-search")
                .workbenchMeasureLayout("glass-chat-search")
                .chatMeasured("glass-chat-search", probe: layoutProbe)
                WorkbenchMenu(filter) {
                    WorkbenchMenuRows(items: [
                        .init(id: "favorites", title: newLabel("favoritesOnly"), checked: favoritesOnly,
                            action: { favoritesOnly.toggle() }),
                        .init(id: "tags", title: newLabel("tagFilterAccessibility"), children:
                            ([""] + allTags(sessions)).map { tag in
                                .init(id: "tag:" + tag, title: tag.isEmpty ? newLabel("allTags") : tag,
                                    checked: selectedTag == tag, action: { selectedTag = tag })
                            }),
                        .init(id: "separator-archived", title: "", separator: true),
                        .init(id: "archived", title: label("archived", "已归档"), checked: showArchived,
                            action: { showArchived.toggle() }),
                        .init(id: "deleted", title: newLabel("deleted"), checked: showDeleted,
                            action: { showDeleted.toggle() })
                    ])
                } label: {
                    Image(systemName: "line.3.horizontal.decrease").font(.system(size: WorkbenchDesign.Icon.tool))
                }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl, fill: WorkbenchDesign.Ink.block))
                    .help(filter).accessibilityLabel(filter).accessibilityIdentifier("chat-history-filter")
                    .workbenchMeasureLayout("glass-chat-filter")
                    .chatMeasured("glass-chat-filter", probe: layoutProbe)
            }
            .onChange(of: showDeleted) { _, _ in selectedTag = "" }
            WorkbenchScrollView {
                LazyVStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    if !search.isEmpty && !showDeleted {
                        Text(newLabel("lexicalResults"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        let hits = searchHits(sessions)
                        let titles = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.title) })
                        ForEach(hits.indices, id: \.self) { index in
                            let hit = hits[index]
                            Button {
                                do {
                                    if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                                    searchJump = try ChatContextCommands.open(hit, in: chat)
                                    closeNarrowPanel()
                                    if hit.textVersion != nil { present(.searchHit(hit)) }
                                } catch {
                                    report(error.localizedDescription, for: hit.sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(titles[hit.sessionID] ?? "")
                                        .workbenchSheetFont(WorkbenchDesign.Font.caption).bold().lineLimit(1).help(titles[hit.sessionID] ?? "")
                                    Text(searchExcerpt(hit)).lineLimit(2).help(searchExcerpt(hit))
                                    if let version = hit.textVersion {
                                        Text(label(version == .selected ? "searchSelectedVersion" : "searchOriginalVersion", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, WorkbenchDesign.Space.block).padding(.horizontal, WorkbenchDesign.Space.contentInset)
                            }.buttonStyle(ChatRowButtonStyle())
                                .accessibilityLabel(newLabel("searchResult") + searchExcerpt(hit))
                                .accessibilityIdentifier("chat-search-hit-\(hit.sessionID.uuidString)-\(hit.messageID?.uuidString ?? "title")-\(index)")
                        }
                    } else {
                        ForEach(visibleSessions(sessions)) { item in
                            sessionRow(item, selected: selected == item.id)
                        }
                    }
                }
            }
        }
    }

    private func sessionRow(_ item: ChatSession, selected: Bool) -> some View {
        let actions = newLabel("sessionActionsShort")
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let context = "session:\(item.id):\(item.selectedLeafID?.uuidString ?? "none"):\(item.archived):\(String(describing: item.contextChoices))"
        func selectRow(closePanel: Bool) {
            do {
                if chat.state.selectedSessionID != item.id {
                    if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                    searchJump = nil
                    try chat.selectSession(item.id)
                }
                if closePanel { closeNarrowPanel() }
            } catch {
                report(error.localizedDescription, for: item.id, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
            }
        }
        return HStack(spacing: WorkbenchDesign.Space.block) {
            Button { selectRow(closePanel: true) } label: {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                    HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                        if item.contextChoices?.pinned == true {
                            Image(systemName: "pin.fill").font(.system(size: WorkbenchDesign.Icon.chevron))
                        }
                        Text(item.title).font(.system(size: CGFloat(model.chatDisplaySettings.preferences.textPointSize), weight: selected ? .semibold : .regular))
                            .lineLimit(1).help(item.title)
                        if ownsGeneration(item.id) {
                            ProgressView().controlSize(.mini)
                                .accessibilityLabel(workflowText(language, "chat.list.generating"))
                                .accessibilityIdentifier("chat-list-generating")
                        }
                    }
                    Text(item.isUnreadable ? workflowText(language, "chat.repair.pageBadge") : "\(item.messages.count) " + label("messages", "条消息"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).monospacedDigit().foregroundStyle(.workbenchDetail)
                    if let tags = item.contextChoices?.tags, !tags.isEmpty {
                        Text(tags.joined(separator: " · ")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .foregroundStyle(.workbenchDetail).lineLimit(1).help(tags.joined(separator: " · "))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, WorkbenchDesign.Space.block).padding(.leading, WorkbenchDesign.Space.contentInset)
            }.buttonStyle(ChatRowButtonStyle()).help(([item.title] + (item.contextChoices?.tags ?? [])).joined(separator: " · "))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("chat-session-select-\(item.id.uuidString)")
            WorkbenchMenu(actions) {
                WorkbenchMenuRows(items: sessionMenuItems(item).map(ChatActionMenu.convert))
            } label: {
                Image(systemName: "ellipsis").font(.system(size: WorkbenchDesign.Icon.compactAction))
            }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.messageAction))
                .help(actions).accessibilityLabel(actions)
                .accessibilityIdentifier("chat-session-actions-" + item.id.uuidString)
                .modifier(ChatMenuScope(contextID: context))
        }.padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
            .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : 0),
                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
            .workbenchContextMenu(shape: .block, beforeOpen: { selectRow(closePanel: false) }) {
                if chat.state.selectedSessionID == item.id {
                    WorkbenchMenuRows(items: sessionMenuItems(item).map(ChatActionMenu.convert))
                }
            }
            .environment(\.workbenchMenuContext, "session:\(ObjectIdentifier(chat.store)):" + context)
    }

    private func searchExcerpt(_ hit: ChatSearchHit) -> String {
        guard let range = Range(hit.range, in: hit.sourceText) else { return String(hit.sourceText.prefix(80)) }
        let start = hit.sourceText.index(range.lowerBound, offsetBy: -35, limitedBy: hit.sourceText.startIndex) ?? hit.sourceText.startIndex
        let end = hit.sourceText.index(range.upperBound, offsetBy: 45, limitedBy: hit.sourceText.endIndex) ?? hit.sourceText.endIndex
        return String(hit.sourceText[start..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    private func conversationTitle(_ session: ChatSession?, leaves: [ChatMessage] = []) -> some View {
        let new = CommonText.newConversation.text(language)
        let paths = label("paths", "路径")
        return ChatTitleCapsule(title: session?.title ?? CommonText.chat.text(language)) {
            if chat.isTemporary {
                let notice = workflowText(language, "refinement.chat.temporaryNotice")
                let shortNotice = workflowText(language, "close04.chat.cacheNotice")
                let initialTitle = session?.id == chat.state.sessions.first?.id &&
                    session?.messages.isEmpty == true && session?.contextChoices?.manuallyNamed != true
                Text(initialTitle ? shortNotice : notice).help(notice)
            } else if session?.contextChoices?.deletedAt != nil {
                Text(newLabel("deletedReadOnly")).help(newLabel("deletedReadOnly"))
            } else if session?.archived == true {
                Text(newLabel("archivedReadOnly")).help(newLabel("archivedReadOnly"))
            } else if let node = session?.configuration,
                      let id = node.parameters["modelID"]?.string, !id.isEmpty {
                let name = WorkbenchModelCard.chatModelName(operationID: node.operationID, modelID: id,
                    choices: model.projectSession.explicitModelChoices, language: language)
                WorkbenchModelStatusText(identity: id, project: model.projectSession, fallback: readiness(id),
                    prefix: name + " · ").help(name + " · " + readiness(id))
            } else {
                let status = workflowText(language, "chat.noModel")
                Text(status).help(status)
            }
        } actions: {
            if let session, !session.messages.isEmpty {
                WorkbenchMenu(paths) {
                    WorkbenchMenuRows(items: leaves.map { leaf in
                        .init(id: leaf.id.uuidString, title: branchSummary(leaf), checked: leaf.id == session.selectedLeafID,
                            action: { perform(sessionID: session.id) { try chat.selectLeaf(leaf.id, sessionID: session.id) } })
                    })
                } label: {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: WorkbenchDesign.Icon.action))
                }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                    .help(paths).accessibilityLabel(paths).accessibilityIdentifier("chat-paths")
                    .modifier(ChatMenuScope(contextID: "path:\(session.id):\(session.selectedLeafID?.uuidString ?? "none")"))
                    .chatMeasured("paths", probe: layoutProbe)
            }
            Button(action: createSession) {
                Image(systemName: "square.and.pencil").font(.system(size: WorkbenchDesign.Icon.action))
            }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                .disabled(!chat.isLoaded || chat.saveIssue != nil)
                .help(new).accessibilityLabel(new).accessibilityIdentifier("chat-new-conversation")
            textWorkspaceActions(chatCommands.importConversation)
        }.chatMeasured("topbar", probe: layoutProbe)
    }

    private func conversation(_ session: ChatSession, width: CGFloat, height: CGFloat, sidebarShown: Bool) -> some View {
        let structure = chat.transcriptStructure(for: session)
        let latestAnswerID = structure.path.last(where: { $0.role == .assistant })?.id
        let centerGuide = session.selectedLeafID == nil && session.messages.isEmpty
            && session.originSessionID == nil && session.importLossNotes?.isEmpty != false
        let draftIsEmpty = session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 0) {
            conversationTitle(session, leaves: structure.leaves)
              ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: centerGuide ? 0 : 14) {
                        if let notes = session.importLossNotes, !notes.isEmpty {
                            DisclosureGroup(newLabel("importLosses")) {
                                if let losses = session.importLossDetails { ChatImportLossList(losses: losses) }
                                else { ForEach(notes.indices, id: \.self) { Text(notes[$0]).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) } }
                            }
                        }
                        if session.originSessionID != nil {
                            Text(label("forkOrigin", "此对话从另一条路径分叉；原对话仍保留。"))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                        ForEach(structure.path) { message in
                            let siblings = structure.siblings[(message.parentID?.uuidString ?? "root") + ":" + message.role.rawValue] ?? []
                            let attempt = chat.transcriptAttempt(message.attemptID, in: session)
                            let source = chat.reusedSearchSource(attempt, in: session)
                            ChatMessageRow(projection: .init(owner: ObjectIdentifier(chat), sessionID: session.id,
                                message: message, attempt: attempt, siblings: siblings, choices: session.contextChoices,
                                selectedLeafID: session.selectedLeafID,
                                canExclude: !(message.role == .user && session.selectedLeafID == message.id && draftIsEmpty),
                                archived: session.archived, hasConfiguration: session.configuration != nil,
                                canRun: canRun(session),
                                canReplay: attempt.map { ChatRunAdmission.allowsReplay(session, attempt: $0,
                                    isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil) } ?? false,
                                canAdopt: session.contextChoices?.deletedAt == nil && ChatContextCommands.canAdopt(attempt, in: chat),
                                speech: chat.speechPlaybackState, language: language?.effectiveLanguageIdentifier ?? "",
                                reusedSearch: source, latestAnswer: message.id == latestAnswerID,
                                pendingSave: attempt.map { chat.hasUnsavedResult($0.id) } == true,
                                saveIssue: attempt.map { chat.hasUnsavedResult($0.id) } == true ? chat.saveIssue : nil,
                                focusReturn: focusReturnToken(for: message.id, in: session.id))) {
                                    messageCard(message, session: session, siblings: siblings, attempt: attempt, reusedSearch: source,
                                        latestAnswer: message.id == latestAnswerID)
                                }.equatable()
                                .modifier(ChatMessageEntrance(accepted: enteringMessages.contains(message.id)))
                                .background(ChatReadingMarker(owner: readingMarkers, sessionID: session.id, messageID: message.id))
                                .modifier(ChatVoiceOverRange(enabled: voiceOverEnabled))
                                .id(message.id)
                                .chatMeasured("message-\(message.id.uuidString)", probe: layoutProbe)
                        }
                        if session.selectedLeafID == nil {
                            ZStack {
                                if centerGuide {
                                    // Fill the viewport until the first send, allowing taller text to grow.
                                    // Reserve one point for the existing bottom target.
                                    Color.clear.containerRelativeFrame(.vertical) { height, _ in max(0, height - 1) }
                                        .allowsHitTesting(false)
                                }
                                ChatEmptyConversationView(onNew: onChooseModel, hasModel: Self.hasModel(session))
                                    .disabled(chat.saveIssue != nil || session.archived || session.contextChoices?.deletedAt != nil)
                            }
                            // Only empty conversations use this fallback target.
                            // With messages, an extra row adds trailing stack spacing.
                            Color.clear.frame(height: 1).id("chat-transcript-bottom")
                        }
                    }.scrollTargetLayout()
                        // A viewport-height launch guide is not an estimate for
                        // message rows. Retire only that empty layout on first send.
                        // Keep the scroll host, reader, and all message IDs stable.
                        .id(centerGuide)
                        .background(WorkbenchScrollGeometry().allowsHitTesting(false))
                        .frame(maxWidth: CGFloat(model.chatDisplaySettings.preferences.transcriptWidth))
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, WorkbenchDesign.Space.historyInset)
                        .padding(.top, centerGuide ? 0 : WorkbenchDesign.Space.block)
                        .padding(.bottom, centerGuide ? 0 : WorkbenchDesign.Space.historyInset)
                }
                // Reading is observation, not a persistent request to align the
                // entire message. A Markdown paragraph may regain focus after a
                // link alert; binding that event to a tall message moves the reader.
                .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.001) { ids in
                    // A restore can produce the only visibility callback. Record
                    // its current-path ID; the state-saving observer below still
                    // defers while restoration is pending. This never scrolls.
                    guard chat.state.selectedSessionID == session.id,
                          let first = chat.selectedPath.first(where: { ids.contains($0.id) }) else { return }
                    visibleMessageID = first.id
                }
                .defaultScrollAnchor(followsBottom ? .bottom : nil, for: .sizeChanges)
                .onScrollPhaseChange { _, newPhase, context in
                    guard chat.state.selectedSessionID == session.id else { return }
                    let userPhase = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                    if userPhase { scrollRestoration = nil; searchJump = nil; pendingBottomScroll = nil }
                    guard scrollRestoration?.sessionID != session.id else { return }
                    if userPhase || (userScrollingTranscript && newPhase == .idle) {
                        followsBottom = context.geometry.contentSize.height - context.geometry.contentOffset.y
                            - context.geometry.containerSize.height <= 1
                        if followsBottom { hasNewContent = false }
                        saveScrollState(for: session.id, captureReadingPoint: newPhase == .idle)
                    }
                    userScrollingTranscript = userPhase
                }
                .chatMeasured("transcript", probe: layoutProbe)
                .onScrollGeometryChange(for: ChatScrollPosition.self) { geometry in
                    ChatScrollPosition(offset: geometry.contentOffset.y,
                        distanceToBottom: geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height,
                        viewport: geometry.containerSize, contentHeight: geometry.contentSize.height)
                } action: { previous, current in
                    guard chat.state.selectedSessionID == session.id,
                          scrollRestoration?.sessionID != session.id else { return }
                    if userScrollingTranscript {
                        followsBottom = ChatScrollPosition.followsBottom(previous: previous, current: current,
                            wasFollowing: followsBottom)
                        if followsBottom { hasNewContent = false }
                    } else if voiceOverEnabled && ChatScrollPosition.movedUpToRead(previous: previous, current: current) {
                        // AX reading can move above the tail without a pointer-scroll phase.
                        followsBottom = false
                        pendingBottomScroll = nil
                        scrollStates[session.id]?.readingPoint = nil
                        saveScrollState(for: session.id, captureReadingPoint: true)
                    }
                    if !userScrollingTranscript && !followsBottom && (current.offset < -1 || current.distanceToBottom < -1) {
                        DispatchQueue.main.async {
                            guard workspaceVisible, !userScrollingTranscript, !followsBottom,
                                  chat.state.selectedSessionID == session.id else { return }
                            _ = readingMarkers.constrain(sessionID: session.id)
                        }
                    }
                    // Live reasoning and the async Markdown replacement can change the
                    // height without changing the answer text. Ignore offset-only feedback.
                    if !userScrollingTranscript, searchJump == nil, workspaceVisible,
                       previous.viewport != .zero,
                       previous.contentHeight != current.contentHeight || previous.viewport != current.viewport {
                        if followsBottom {
                            scrollToLastMessage(in: session, using: scrollProxy, throttled: true)
                        } else if let point = scrollStates[session.id]?.readingPoint,
                                  point.matches(session),
                                  previous.viewport.width != current.viewport.width ||
                                  session.attempts.last?.status != .running {
                            DispatchQueue.main.async {
                                guard !userScrollingTranscript, !followsBottom, searchJump == nil, workspaceVisible,
                                      scrollRestoration == nil, chat.state.selectedSessionID == session.id,
                                      let latest = chat.selectedSession, point.matches(latest),
                                      chat.selectedPath.contains(where: { $0.id == point.messageID }),
                                      scrollStates[session.id]?.readingPoint == point else { return }
                                _ = readingMarkers.restore(point, sessionID: session.id, reflow: true)
                            }
                        }
                    }
                    traceScroll("geometry", session: session, position: current)
                    saveScrollState(for: session.id)
                }
                .onChange(of: visibleMessageID) { _, _ in
                    if chat.state.selectedSessionID == session.id, scrollRestoration?.sessionID != session.id {
                        traceScroll("anchor", session: session)
                        saveScrollState(for: session.id)
                    }
                }
                .onChange(of: transcriptRevision(session)) { previous, _ in
                    guard previous.hasPrefix(session.id.uuidString + ":"),
                          scrollRestoration?.sessionID != session.id else { return }
                    if followsBottom, !userScrollingTranscript, searchJump == nil,
                       let latest = session.attempts.last, latest.assistantMessageID == session.selectedLeafID,
                       previous.hasPrefix("\(session.id):\(latest.assistantMessageID):"),
                       previous.hasSuffix(":\(ChatAttempt.Status.running.rawValue)"), latest.status != .running,
                       ChatThoughtPreview.visibleReasoning(latest.response?.reasoningText) != nil,
                       latest.response?.finalText?.isEmpty == false {
                        // A saving → completed notification must not move this answer a second time.
                        followsBottom = false
                        hasNewContent = false
                        revealAnswer(latest.assistantMessageID, in: session.id, using: scrollProxy)
                    } else if previous.hasSuffix(":\(ChatAttempt.Status.saving.rawValue)"),
                              let latest = session.attempts.last, latest.status == .completed,
                              previous.hasPrefix("\(session.id):\(latest.assistantMessageID):"),
                              session.selectedLeafID == latest.assistantMessageID,
                              ChatThoughtPreview.visibleReasoning(latest.response?.reasoningText) != nil {
                        // Persistence alone is neither new content nor a second scroll request.
                        return
                    } else if followsBottom {
                        traceScroll("scroll:auto-bottom", session: session, target: "bottom")
                        scrollToLastMessage(in: session, using: scrollProxy, throttled: true)
                    } else {
                        hasNewContent = true
                        traceScroll("revision:no-scroll", session: session)
                    }
                    saveScrollState(for: session.id)
                }
                .onChange(of: session.id) { oldID, newID in
                    if scrollStates[oldID] == nil { saveScrollState(for: oldID) }
                    let restored = scrollStates.state(for: session, owner: chat)
                    followsBottom = restored?.followsBottom ?? true
                    hasNewContent = restored?.hasNewContent ?? false
                    visibleMessageID = nil
                    userScrollingTranscript = false
                    let restore = ChatScrollRestoration(sessionID: newID,
                        followsBottom: followsBottom, anchor: restored?.anchor)
                    scrollRestoration = restore
                    Task { @MainActor in
                        await Task.yield()
                        // A sibling can change while this task yields. Resolve the
                        // current path only after validating the restoration ticket.
                        guard let current = restore.currentSession(in: chat.state, pending: scrollRestoration),
                              searchJump?.sessionID != newID else { return }
                        if restore.followsBottom {
                            traceScroll("scroll:restore", session: current, target: "bottom")
                            scrollToLastMessage(in: current, using: scrollProxy)
                        } else if let anchor = restore.anchor {
                            traceScroll("scroll:restore", session: session, target: anchor.uuidString)
                            scrollProxy.scrollTo(anchor, anchor: .top)
                            if let point = restored?.readingPoint {
                                await restoreReadingPoint(point, ticket: restore)
                            }
                        }
                        if scrollRestoration?.ticket == restore.ticket { scrollRestoration = nil }
                    }
                }
                .onAppear {
                    scrollStates.markers = readingMarkers
                    if let jump = searchJump, jump.sessionID == session.id {
                        pendingBottomScroll = nil
                        followsBottom = false
                    Task { @MainActor in
                            await Task.yield()
                            guard searchJump == jump, chat.state.selectedSessionID == jump.sessionID else { return }
                            followsBottom = false; hasNewContent = false
                            traceScroll("scroll:appear-search", session: session, target: jump.messageID.uuidString)
                            await alignSearchResult(jump, using: scrollProxy)
                        }
                        return
                    }
                    if let saved = scrollStates.state(for: session, owner: chat) {
                        followsBottom = saved.followsBottom
                        hasNewContent = saved.hasNewContent
                        if saved.followsBottom {
                            traceScroll("scroll:appear-saved", session: session, target: "bottom")
                            scrollToLastMessage(in: session, using: scrollProxy)
                        } else if let anchor = saved.anchor {
                            traceScroll("scroll:appear-saved", session: session, target: anchor.uuidString)
                            scrollProxy.scrollTo(anchor, anchor: .top)
                            if let point = saved.readingPoint {
                                let restore = ChatScrollRestoration(sessionID: session.id, followsBottom: false, anchor: anchor)
                                scrollRestoration = restore
                                Task { @MainActor in
                                    await restoreReadingPoint(point, ticket: restore)
                                    if scrollRestoration?.ticket == restore.ticket { scrollRestoration = nil }
                                }
                            }
                        }
                    } else if followsBottom {
                        traceScroll("scroll:appear-bottom", session: session, target: "bottom")
                        scrollToLastMessage(in: session, using: scrollProxy)
                    }
                }
                .onDisappear {
                    // Primary capture happens before shell navigation. This fallback never
                    // replaces a valid internal point with a missing/unmounted marker.
                    scrollStates.capture(chat)
                    if scrollStates.markers === readingMarkers { scrollStates.markers = nil }
                    scrollRestoration = nil
                    pendingBottomScroll = nil
                    messageFocusReturn = nil
                }
                .onChange(of: searchJump) { _, jump in
                    guard let jump, jump.sessionID == session.id,
                          chat.state.selectedSessionID == jump.sessionID else { return }
                    scrollRestoration = nil
                    pendingBottomScroll = nil
                    followsBottom = false
                    Task { @MainActor in
                        await Task.yield()
                        guard searchJump == jump, chat.state.selectedSessionID == jump.sessionID else { return }
                        followsBottom = false; hasNewContent = false
                        traceScroll("scroll:search", session: session, target: jump.messageID.uuidString)
                        await alignSearchResult(jump, using: scrollProxy)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsBottom {
                        Button(hasNewContent ? newLabel("newContent") : label("bottom", "到底部"),
                               systemImage: "arrow.down") {
                            scrollRestoration = nil; searchJump = nil
                            followsBottom = true; hasNewContent = false
                            saveScrollState(for: session.id)
                            _ = readingMarkers.constrain(sessionID: session.id)
                            traceScroll("scroll:manual-bottom", session: session, target: "bottom")
                            scrollToLastMessage(in: session, using: scrollProxy)
                        }.padding(12).accessibilityIdentifier("chat-bottom-button")
                            .chatMeasured("bottom-button", probe: layoutProbe)
                    }
                }
              }.padding(.horizontal, 8)
        }
    }

    private func transcriptRevision(_ session: ChatSession) -> String {
        let latest = session.attempts.last
        return "\(session.id):\(session.selectedLeafID?.uuidString ?? ""):\(session.messages.count):\(latest?.rawText.utf8.count ?? 0):\(latest?.status.rawValue ?? "")"
    }

    private func revealAnswer(_ leaf: UUID, in session: UUID, using proxy: ScrollViewProxy) {
        let ticket = UUID()
        pendingBottomScroll = ticket
        // As with a version switch, leave the old tall row at its top before
        // the lazy stack can virtualize the answer at the old thought offset.
        _ = readingMarkers.alignTop(messageID: leaf, sessionID: session, layoutIfNeeded: false)
        showAnswer(leaf, in: session, ticket: ticket, using: proxy, attempts: 8)
    }

    /// Collapsing a long thought can leave the answer outside the laid-out rows, so the first
    /// jump may stop in estimated space, as in confirmLastMessage. Repeat until it is placed.
    private func showAnswer(_ leaf: UUID, in session: UUID, ticket: UUID, using proxy: ScrollViewProxy, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempts == 8 ? 0 : 50)) {
            guard pendingBottomScroll == ticket else { return }
            guard attempts > 0, workspaceVisible, !userScrollingTranscript, searchJump == nil, scrollRestoration == nil,
                  chat.state.selectedSessionID == session, chat.selectedSession?.selectedLeafID == leaf,
                  !readingMarkers.constrain(sessionID: session, answer: leaf, settled: { atBottom in
                      followsBottom = atBottom
                      saveScrollState(for: session)
                  }) else {
                pendingBottomScroll = nil
                return
            }
            if !attempts.isMultiple(of: 2) || !readingMarkers.returnToLaidOutMessages(sessionID: session) {
                // With every row gone, only another message can bring the answer's row back.
                let before = chat.selectedSession?.messages.first { $0.id == leaf }?.parentID
                proxy.scrollTo(attempts.isMultiple(of: 2) ? before ?? leaf : leaf, anchor: .top)
            }
            showAnswer(leaf, in: session, ticket: ticket, using: proxy, attempts: attempts - 1)
        }
    }

    private func scrollToLastMessage(in session: ChatSession, using proxy: ScrollViewProxy, throttled: Bool = false) {
        guard !throttled || (!userScrollingTranscript && followsBottom) else { return }
        let deadline = throttled ? max(.now(), lastTailUpdate + .milliseconds(100)) : DispatchTime.now()
        let request = UUID(), sessionID = session.id, leaf = session.selectedLeafID
        pendingBottomScroll = request
        // Do not ask a newly replaced lazy path to resolve another layout while
        // SwiftUI is still applying that path. Only the latest intent may scroll.
        DispatchQueue.main.asyncAfter(deadline: deadline) {
            guard pendingBottomScroll == request else { return }
            var confirming = false
            defer { if !confirming { pendingBottomScroll = nil } }
            guard workspaceVisible, followsBottom, chat.state.selectedSessionID == sessionID,
                  searchJump?.sessionID != sessionID,
                  chat.selectedSession?.selectedLeafID == leaf else { return }
            guard !userScrollingTranscript else { return }
            if throttled { lastTailUpdate = .now() }
            if let leaf {
                proxy.scrollTo(leaf, anchor: .bottom)
                confirming = true
                confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: 7)
            } else { proxy.scrollTo("chat-transcript-bottom", anchor: .bottom) }
        }
    }

    /// The lazy stack estimates the rows it has not laid out. A jump from far above can stop in
    /// that estimated space, past the real last message, and leave the transcript blank: asking
    /// again changes nothing, because the scroll view is already where it was asked to be. Go back
    /// to the rows that exist so the next ones are laid out, then return to the message. The
    /// request stays pending meanwhile, so whatever replaces or cancels it also ends this.
    private func confirmLastMessage(_ leaf: UUID, in sessionID: UUID, request: UUID, using proxy: ScrollViewProxy, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            guard pendingBottomScroll == request else { return }
            guard attempts > 0, workspaceVisible, followsBottom, !userScrollingTranscript,
                  searchJump == nil, scrollRestoration == nil, chat.state.selectedSessionID == sessionID,
                  chat.selectedSession?.selectedLeafID == leaf else {
                pendingBottomScroll = nil
                return
            }
            if readingMarkers.isOnScreen(messageID: leaf, sessionID: sessionID) {
                // On the first answer the waiting row can still be visible before
                // the final Markdown layout replaces it. Observe again without
                // moving a visible row. A new reading intent cancels this ticket.
                if let current = chat.selectedSession, current.attempts.count == 1,
                   let only = current.attempts.first, only.assistantMessageID == leaf,
                   only.status == .completed, attempts > 1 {
                    confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: attempts - 1)
                } else { pendingBottomScroll = nil }
                return
            }
            if attempts.isMultiple(of: 2) {
                proxy.scrollTo(leaf, anchor: .bottom)
            } else if !readingMarkers.returnToLaidOutMessages(sessionID: sessionID) {
                // Requests that replaced each other can leave no row at all; see showAnswer.
                let before = chat.selectedSession?.messages.first { $0.id == leaf }?.parentID
                proxy.scrollTo(before ?? leaf, anchor: .bottom)
            }
            confirmLastMessage(leaf, in: sessionID, request: request, using: proxy, attempts: attempts - 1)
        }
    }

    private func selectDisplayedVersion(_ revisionID: UUID?, messageID: UUID, sessionID: UUID) throws {
        guard let jump = try ChatContextCommands.selectVersion(revisionID, messageID: messageID,
                                                              sessionID: sessionID, in: chat) else { return }
        searchJump = jump
        // The choice has passed the controller's validation. Before SwiftUI applies
        // the shorter row, reveal this same visible message in its existing layout.
        // Forcing layout here can already virtualize the target out of the viewport.
        // The normal bounded navigation still verifies the new version afterwards.
        _ = readingMarkers.alignTop(messageID: messageID, sessionID: sessionID, layoutIfNeeded: false)
    }

    private func alignSearchResult(_ jump: ChatSearchJump, using proxy: ScrollViewProxy) async {
        func isCurrent() -> Bool {
            searchJump == jump && chat.state.selectedSessionID == jump.sessionID
                && chat.selectedPath.contains { $0.id == jump.messageID }
        }
        guard isCurrent() else { return }
        // Leaving bottom-follow and moving a tall lazy message can each change
        // layout after the first correction. Confirm the measured edge across
        // two separate layouts, only for this explicit, cancellable navigation.
        var previous: ChatReadingMarkers.TopAlignment?
        var materialized = false
        var aligned = false
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(20))
            guard isCurrent() else { return }
            if let measured = readingMarkers.alignTop(messageID: jump.messageID, sessionID: jump.sessionID) {
                if measured.isAligned, previous == measured { aligned = true; break }
                previous = measured
            } else {
                previous = nil
                if !materialized {
                    proxy.scrollTo(jump.messageID, anchor: .top)
                    materialized = true
                }
            }
        }
        if !aligned, let current = chat.selectedSession {
            traceScroll("search:alignment-incomplete", session: current, target: jump.messageID.uuidString)
        }
        guard isCurrent() else { return }
        guard aligned else {
            // End only this bounded request; do not commit a hidden target as
            // the user's reading position. Version checks invalidate old points.
            searchJump = nil
            return
        }
        visibleMessageID = jump.messageID
        // Do not retain the reading point from before this explicit navigation.
        scrollStates[jump.sessionID]?.readingPoint = nil
        saveScrollState(for: jump.sessionID, captureReadingPoint: true)
        scrollRestoration = nil
        searchJump = nil
    }

    private func saveScrollState(for sessionID: UUID, captureReadingPoint: Bool = false) {
        var point = captureReadingPoint && chat.state.selectedSessionID == sessionID
            ? readingMarkers.capture(sessionID: sessionID, path: chat.selectedPath.map(\.id)) : nil
        if let id = point?.messageID, let current = chat.selectedSession {
            point?.leafID = current.selectedLeafID
            point?.revisionID = current.selectedAnswer(messageID: id)?.revisionID
            point?.outputBytes = current.messages.first(where: { $0.id == id })?.attemptID
                .flatMap { attemptID in current.attempts.first { $0.id == attemptID } }?.rawText.utf8.count ?? 0
        }
        let previous = scrollStates[sessionID]
        scrollStates[sessionID] = .init(followsBottom: followsBottom,
            hasNewContent: hasNewContent, anchor: point?.messageID ?? visibleMessageID ?? previous?.anchor,
            readingPoint: followsBottom ? nil : point ?? previous?.readingPoint,
            leafID: chat.state.sessions.first { $0.id == sessionID }?.selectedLeafID)
    }

    private func restoreReadingPoint(_ point: ChatReadingPoint, ticket: ChatScrollRestoration) async {
        // A lazy target may be materialized on the next layout pass. This bounded
        // wait belongs to one explicit session navigation, not ongoing scrolling.
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(20))
            guard let current = ticket.currentSession(in: chat.state, pending: scrollRestoration),
                  searchJump?.sessionID != ticket.sessionID,
                  chat.selectedPath.contains(where: { $0.id == point.messageID }),
                  current.id == ticket.sessionID, point.matches(current) else { return }
            if readingMarkers.restore(point, sessionID: ticket.sessionID) { return }
        }
    }

    private func traceScroll(_ event: String, session: ChatSession, position: ChatScrollPosition? = nil,
                             target: String? = nil) {
        #if DEBUG
        guard ChatScrollTrace.canRecord else { return }
        var row: [String: Any] = ["event": event, "session": session.id.uuidString,
            "revision": transcriptRevision(session), "followsBottom": followsBottom,
            "newContent": hasNewContent, "anchor": visibleMessageID?.uuidString ?? "none",
            "restoreTicket": scrollRestoration?.ticket.uuidString ?? "none",
            "inspectorRequested": showInspector, "sidebarRequested": showSidebar,
            "bodyWidth": lastBodyWidth]
        if let target { row["target"] = target }
        if let position {
            row["offset"] = position.offset
            row["distanceToBottom"] = position.distanceToBottom
        }
        ChatScrollTrace.write(row)
        #endif
    }

    private func branchSummary(_ message: ChatMessage) -> String {
        ChatPresentationText.branchSummary(message, you: label("you", "你"), assistant: label("assistant", "助手"))
    }

    private func openDataInspector(attemptID: UUID? = nil, preview: Bool = false) {
        if let attemptID, let attempt = session?.attempts.first(where: { $0.id == attemptID }) {
            present(.request(attempt)); return
        }
        showContextPreview = preview
        contextExpanded = true
        preparationTab = .settings
        showSidebar = true
    }

    private func retainedPane<Content: View>(_ visible: Bool, id: String, @ViewBuilder content: () -> Content) -> some View {
        RetainedContentHost(content: content()
            .environment(\.dLanguageStore, language)
            .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
            .preferredColorScheme(colorScheme)
            .foregroundStyle(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor,
                model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).secondaryColor)
            .tint(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).accentColor)
            .disabled(!visible), visible: visible, identifier: id)
            .allowsHitTesting(visible).accessibilityHidden(!visible)
    }

    private func changeMessageChoice(session: ChatSession,
                                     mutate: (inout ChatContextChoices) -> Void) {
        perform(sessionID: session.id) {
            guard chat.state.selectedSessionID == session.id else { throw WorkflowIssue("请返回原对话后再修改消息。", code: "chat.error.returnToEdit") }
            guard chat.selectedSession?.contextChoices?.deletedAt == nil else { throw WorkflowIssue("请先恢复已删除的对话。", code: "chat.error.restoreConversation") }
            try ChatContextCommands.choices(session, mutate: mutate, in: chat)
        }
    }

    private struct ChatSourceSelection: Equatable {
        let owner: ObjectIdentifier
        let sessionID: UUID
        let messageID: UUID
        let attemptID: UUID?
    }
    private struct ChatSourceProjection {
        let message: ChatMessage
        let attempt: ChatAttempt?
        let question: ChatMessage?
    }
    private func sourceSelection(for session: ChatSession) -> ChatSourceSelection? {
        if let explicit = sourceSelections[session.id] { return explicit }
        let selected = inspectedAttemptID.flatMap { id in session.attempts.first { $0.id == id } }
        let message = selected.flatMap { attempt in session.messages.first { $0.id == attempt.assistantMessageID } }
            ?? (try? session.path(to: session.selectedLeafID))?.last(where: { $0.role == .assistant })
        guard let message else { return nil }
        return .init(owner: ObjectIdentifier(chat), sessionID: session.id, messageID: message.id, attemptID: message.attemptID)
    }
    private func sourceProjection(_ selection: ChatSourceSelection, in session: ChatSession) -> ChatSourceProjection? {
        guard selection.owner == ObjectIdentifier(chat), selection.sessionID == session.id,
              let message = session.messages.first(where: { $0.id == selection.messageID && $0.role == .assistant }),
              message.attemptID == selection.attemptID else { return nil }
        guard let attemptID = selection.attemptID else { return .init(message: message, attempt: nil, question: nil) }
        guard let attempt = session.attempts.first(where: { $0.id == attemptID && $0.sessionID == session.id && $0.assistantMessageID == message.id }),
              let question = session.messages.first(where: { $0.id == attempt.userMessageID && $0.role == .user }) else { return nil }
        return .init(message: message, attempt: attempt, question: question)
    }
    private func openSources(messageID: UUID, sessionID: UUID, attemptID: UUID?) {
        guard chat.state.selectedSessionID == sessionID, let current = chat.selectedSession else { return }
        let selection = ChatSourceSelection(owner: ObjectIdentifier(chat), sessionID: sessionID, messageID: messageID, attemptID: attemptID)
        guard sourceProjection(selection, in: current) != nil else { return }
        sourceSelections[sessionID] = selection; inspectorTab = .sources; showInspector = true
    }
    @ViewBuilder private func sourcesContent(_ session: ChatSession) -> some View {
        if let selection = sourceSelection(for: session), let value = sourceProjection(selection, in: session) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(newLabel("answerSources")).font(.headline)
                    if let attempt = value.attempt, let question = value.question {
                        Text(attempt.createdAt, style: .date).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        Text(newLabel("questionMaterials")).font(.subheadline)
                        ForEach(question.attachments.filter { $0.sourceOnly != true }) { item in attachmentRow(item, removable: false, sessionID: session.id) }
                        if question.attachments.contains(where: { $0.sourceOnly == true }) {
                            Text(newLabel("recordedOriginals")).font(.subheadline)
                            Text(newLabel("originalsNote")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            ForEach(question.attachments.filter { $0.sourceOnly == true }) { item in attachmentRow(item, removable: false, sessionID: session.id) }
                        }
                        ForEach(question.knowledgeExcerpts ?? []) { excerpt in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(excerpt.name).font(.subheadline)
                                Text(excerpt.text).textSelection(.enabled)
                                Button(newLabel("sourceOriginal")) { present(.preview(excerpt.source)) }
                            }
                        }
                        if question.attachments.isEmpty, (question.knowledgeExcerpts ?? []).isEmpty {
                            Text(newLabel("noQuestionMaterials")).foregroundStyle(.workbenchDetail)
                        }
                        Text(newLabel("sourceHistoryNote")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        Button(newLabel("inspectRequest")) {
                            guard let current = chat.selectedSession, let recorded = sourceProjection(selection, in: current)?.attempt else { return }
                            present(.request(recorded))
                        }
                    } else {
                        Text(newLabel("importedSourcesUnavailable")).foregroundStyle(.workbenchDetail)
                    }
                }.padding(WorkbenchDesign.Space.contentInset).modifier(ChatContentBlock())
            }
        } else {
            ContentUnavailableView(newLabel("noSourceSelection"), systemImage: "text.book.closed",
                description: Text(newLabel("chooseAnswerSources")))
        }
    }

    private var inspectorTitle: String {
        switch inspectorTab {
        case .conversations: CommonText.conversations.text(language)
        case .artifacts: CommonText.results.text(language)
        case .sources: CommonText.sources.text(language)
        }
    }

    private var inspectorTabs: some View {
        WorkbenchSidebarTabs(title: consistencyText(language, "BAR-RIGHT"), selection: $inspectorTab, choices: [
                (.conversations, CommonText.conversations.text(language)),
                (.artifacts, CommonText.results.text(language)),
                (.sources, CommonText.sources.text(language))], helpPrefix: "TAB-CHAT-RIGHT-", measurementScope: "chat-right")
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            WorkbenchSidebarPages(selection: inspectorTab, choices: ChatInspectorTab.allCases, identifier: "chat-right") { tab in
                switch tab {
                case .conversations:
                    conversationBrowser.environment(\.workbenchLayoutObservation, layoutObservation)
                case .artifacts, .sources:
                    if let session {
                        if tab == .artifacts {
                            artifactsContent(session).id(session.id)
                        } else {
                            sourcesContent(session).id(session.id)
                        }
                    } else {
                        Text(label("noConversation", "尚未选择对话")).foregroundStyle(.workbenchDetail).padding()
                    }
                }
            }
        }.accessibilityIdentifier("chat-inspector")
    }
    private func artifactsContent(_ session: ChatSession) -> some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                Text(newLabel("savedAnswers")).font(.headline)
                Button(newLabel("newArtifact")) {
                    present(.artifact(.init(sessionID: session.id, title: newLabel("untitledArtifact"), kind: .markdown, text: "")))
                }
                ForEach(session.artifacts ?? [], id: \.output) { value in
                    let displayTitle = workflowText(language, "chat.artifact.versionTitle", arguments: ["title": value.title, "version": String(value.revision)])
                    HStack {
                        Button(displayTitle) { present(.artifact(value)) }
                        if let output = value.output {
                            Button(CommonText.useResultInWorkflow.text(language)) { onSavedAsset(output) }
                        }
                    }
                }
                ForEach(session.attempts.filter { $0.output != nil }) { attempt in
                    if let output = attempt.output {
                        Button(label("preview", "预览") + " · " +
                               String(attempt.answerBody.prefix(36))) {
                            present(.preview(output))
                        }
                    }
                }
                if !session.attempts.contains(where: { $0.output != nil }) {
                    Text(newLabel("noArtifacts")).foregroundStyle(.workbenchDetail)
                }
            }.padding(WorkbenchDesign.Space.contentInset).modifier(ChatContentBlock())
        }
    }

    @ViewBuilder private func contextPreviewPanel(_ session: ChatSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showContextPreview {
                Text(newLabel("contextPreviewTitle")).font(.subheadline.bold())
            }
            Text(newLabel("contextPreviewNote"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if chat.hasPendingAutomaticSearch(for: session) {
                Text(label("pendingSearchNote", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            let result = Result { try chat.contextPreview(sessionID: session.id) }
            let summaries = (try? result.get().summaryUses) ?? []
            ForEach(chat.selectedPath) { message in
                let status = ChatContextRowStatus.forMessage(message, in: session, summaryUses: summaries)
                let summary = newLabel("contextRow.\(status.rawValue)") + " · " + branchSummary(message)
                Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2).help(summary)
                    .chatMeasured("context-row-\(message.id.uuidString)", probe: layoutProbe)
                    .accessibilityIdentifier("chat-context-row-\(message.id.uuidString)")
            }
            switch result {
            case .success(let plan):
                Text(workflowText(language, "chat.estimatedInput", arguments: ["count": String(plan.estimatedTokens)]))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    .help(label("inputEstimateHelp", ""))
                if let limit = session.configuration?.parameters["maximumPromptTokens"]?.integer {
                    Text(workflowText(language, "chat.inputLimit", arguments: ["count": String(limit)]))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    if plan.estimatedTokens > limit {
                        Text(newLabel("overEstimate"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                        Text(label("inputEstimateHelp", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
                Text(newLabel("contextMedia") + String(plan.images.count) +
                     newLabel("contextVideos") + String(plan.videos.count))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
            case .failure(let error):
                WorkbenchIssueText(raw: error.localizedDescription, key: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                    .accessibilityIdentifier("chat-context-preview-error")
            }
        }.accessibilityIdentifier("chat-context-preview")
            .chatMeasured("context-preview-\(session.id.uuidString)", probe: layoutProbe)
    }

    func requestInspectionPanel(_ attempt: ChatAttempt) -> some View {
        let snapshot = ChatRequestInspection(attempt: attempt)
        return VStack(alignment: .leading, spacing: 8) {
            Text(newLabel("frozenRequest"))
                .font(.subheadline.bold())
            Text(newLabel("frozenRequestNote"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            ForEach(snapshot.sections.filter { ["input", "messages"].contains($0.id) }) { section in
                VStack(alignment: .leading, spacing: 8) {
                    Text(requestSectionTitle(section)).font(.subheadline.bold())
                    requestFields(section, attempt: attempt)
                }
            }
            ForEach(snapshot.sections.filter { !["input", "messages"].contains($0.id) }) { section in
                DisclosureGroup(requestSectionTitle(section)) {
                    requestFields(section, attempt: attempt)
                }.chatMeasured("request-section-" + section.id + "-" + attempt.id.uuidString, probe: layoutProbe)
            }
            Button(newLabel("copyRedactedJSON")) {
                copy(snapshot.redactedJSON)
            }.accessibilityIdentifier("chat-copy-request-json")
            ChatRunFeedbackView(chat: chat, attempt: attempt).id(attempt.id)
            DisclosureGroup(newLabel("rawDetails")) {
                Text(snapshot.redactedJSON).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                    .accessibilityIdentifier("chat-request-json")
            }
        }.accessibilityIdentifier("chat-request-inspection")
            .chatMeasured("request-inspection-\(attempt.id.uuidString)", probe: layoutProbe)
    }

    private func requestSectionTitle(_ section: ChatRequestInspection.Section) -> String {
        workflowText(language, "chat.requestSection.\(section.id)", fallback: section.title)
    }
    @ViewBuilder private func requestFields(_ section: ChatRequestInspection.Section, attempt: ChatAttempt) -> some View {
        if section.id == "input" {
            ForEach(section.fields.filter { ["system", "format"].contains($0.id) }) { field in
                requestField(field, section: section.id, attempt: attempt.id)
            }
            DisclosureGroup(newLabel("inputTechnicalDetails")) {
                ForEach(section.fields.filter { !["system", "format"].contains($0.id) }) { field in
                    requestField(field, section: section.id, attempt: attempt.id)
                }
            }
        } else {
            ForEach(section.fields) { field in requestField(field, section: section.id, attempt: attempt.id) }
        }
    }
    private func requestField(_ field: ChatRequestInspection.Field, section: String, attempt: UUID) -> some View {
        let title = field.labelText.map { requestDisplayText($0) }
            ?? workflowText(language, "chat.requestField.\(section).\(field.id)", fallback: field.label)
        let value = field.valueParts.map { requestDisplayText($0) }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            Text(value.isEmpty ? newLabel("notSpecified") : value)
                .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
        }.chatMeasured("request-field-\(section)-\(field.id)-\(attempt.uuidString)", probe: layoutProbe)
    }

    private func requestDisplayText(_ text: ChatRequestInspection.DisplayText) -> String {
        guard let key = text.key else { return text.source }
        return workflowText(language, key, fallback: text.source, arguments: text.arguments)
    }

    private func sessionMenuItems(_ item: ChatSession) -> [ChatActionMenuItem] {
        var result: [ChatActionMenuItem] = [
            .init(id: "rename", title: label("rename", "重命名")) {
                present(.edit(ChatEdit(kind: .rename, sessionID: item.id, messageID: nil, text: item.title)))
            },
            .init(id: "pin", title: item.contextChoices?.pinned == true
                ? newLabel("unpin") : newLabel("pin")) {
                perform(sessionID: item.id) { try ChatContextCommands.choices(item, mutate: { $0.pinned.toggle() }, in: chat) }
            },
            .init(id: "tags", title: newLabel("editTags")) {
                present(.edit(ChatEdit(kind: .tags, sessionID: item.id, messageID: nil, text: (item.contextChoices?.tags ?? []).joined(separator: "\n"))))
            },
            .init(id: item.archived ? "restore-archive" : "archive", title: item.archived ? newLabel("restoreArchive") : label("archive", "归档"), enabled: chat.activeSessionID != item.id) {
                perform(sessionID: item.id) { try chat.setArchived(!item.archived, sessionID: item.id) }
            },
            .init(id: item.contextChoices?.deletedAt == nil ? "delete" : "restore-deleted", title: item.contextChoices?.deletedAt == nil ? newLabel("softDelete") : newLabel("restoreDeleted"), enabled: chat.activeSessionID != item.id, destructive: item.contextChoices?.deletedAt == nil) {
                perform(sessionID: item.id) { try chat.setDeleted(item.contextChoices?.deletedAt == nil, sessionID: item.id) }
            }
        ]
        if item.selectedLeafID != nil {
            result += [
                .init(id: "copy", title: label("copyPath", "复制所选路径"), help: workflowText(language, "chat.exportBranchHelp")) { perform(sessionID: item.id) { copy(try chat.exportSelectedPath(sessionID: item.id, markdown: false, labels: exportLabels)) } },
                .init(id: "export", title: workflowText(language, "chat.exportAs"), children: [
                    .init(id: "markdown", title: workflowText(language, "chat.export.markdown"), help: workflowText(language, "chat.exportBranchHelp")) { Task { await export(sessionID: item.id, markdown: true) } },
                    .init(id: "text", title: workflowText(language, "chat.export.plainText"), help: workflowText(language, "chat.exportBranchHelp")) { Task { await export(sessionID: item.id, markdown: false) } },
                    .init(id: "html", title: workflowText(language, "chat.export.html"), help: workflowText(language, "chat.exportBranchHelp") + "\n" + workflowText(language, "chat.exportHTMLHelp")) { Task { await export(sessionID: item.id, markdown: false, html: true) } }
                ])
            ]
        }
        if !chat.isTemporary {
            result.append(.init(id: "sessionPackage", title: newLabel("exportSessionPackage"), enabled: !chat.isBusy) {
                Task { await exportSessionPackage(sessionID: item.id) }
            })
        }
        result.append(.init(id: "organization", title: newLabel("conversationOrganization")) {
            perform(sessionID: item.id) {
                if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
                searchJump = nil
                try chat.selectSession(item.id)
                organizationExpanded = true; organizationRequest += 1
                preparationTab = .settings; showSidebar = true
            }
        })
        if ReleaseContacts.current.email != nil, let attempt = ChatResultReport.selectedAttempt(in: item) {
            result.append(.init(id: "report-result", title: workflowText(language, "release.report")) {
                guard let current = chat.state.sessions.first(where: { $0.id == item.id }),
                      current.selectedLeafID == item.selectedLeafID,
                      let answer = ChatResultReport.selectedAttempt(in: current), answer == attempt else { return }
                ReleaseContacts.current.composeReport(for: answer.node, language: language)
            })
        }
        return ChatActionMenuItem.grouped(result, ids: [
            ["rename", "pin", "tags", "organization"], ["copy", "export", "sessionPackage"],
            ["report-result"], ["restore-archive", "restore-deleted"], ["archive", "delete"]
        ])
    }

    private func messageMenuItems(_ message: ChatMessage, session: ChatSession, attempt: ChatAttempt?, siblings: [ChatMessage]) -> [ChatActionMenuItem] {
        let captured = ChatMessageCommandTarget(session: session, message: message, attempt: attempt)
        @MainActor func stillCurrent(_ strict: Bool = false) -> Bool {
            let current = chat.state.sessions.first { $0.id == session.id }
            return captured.isCurrent(selectedSession: chat.state.selectedSessionID, session: current,
                displayedAttempt: current.flatMap { chat.transcriptAttempt(message.attemptID, in: $0) }, requiresUnchangedValue: strict)
        }
        @MainActor func currentValues() -> (ChatSession, ChatAttempt?) {
            let owner = chat.state.sessions.first { $0.id == session.id } ?? session
            return (owner, chat.transcriptAttempt(message.attemptID, in: owner))
        }
        @MainActor func currentActionText() -> String {
            let (owner, current) = currentValues()
            return ChatMessageContent.answerText(message: message, attempt: current, selectedAnswer: owner.selectedAnswer(messageID: message.id))
        }
        let choices = session.contextChoices
        let favorite = choices?.favoriteMessageIDs.contains(message.id) == true
        let excluded = choices?.excludedMessageIDs.contains(message.id) == true
        let revisions = choices?.revisions.filter { $0.messageID == message.id } ?? []
        let adoptedID = session.selectedAnswer(messageID: message.id)?.revisionID
        let answerText = ChatMessageContent.answerText(message: message, attempt: attempt,
            selectedAnswer: session.selectedAnswer(messageID: message.id))
        let canAdopt = session.contextChoices?.deletedAt == nil && ChatContextCommands.canAdopt(attempt, in: chat)
        var result: [ChatActionMenuItem] = [
            .init(id: "copy", title: CommonText.copy.text(language), enabled: !answerText.isEmpty) {
                let text = currentActionText()
                guard !text.isEmpty else { return }
                copy(text)
            },
            .init(id: "details", title: CommonText.details.text(language)) { let (owner, current) = currentValues(); present(.message(owner, message, current)) },
            .init(id: "favorite", title: favorite ? newLabel("unfavorite") : CommonText.favorite.text(language)) {
                changeMessageChoice(session: session) { value in
                    if value.favoriteMessageIDs.contains(message.id) { value.favoriteMessageIDs.removeAll { $0 == message.id } }
                    else { value.favoriteMessageIDs.append(message.id) }
                }
            }
        ]
        result.append(.init(id: "quote", title: clarity("quote"), enabled: attempt?.status != .running && attempt?.status != .saving) {
            perform(sessionID: session.id) { present(.quote(session.id, try chat.quoteSource(kind: .message, id: message.id, sessionID: session.id))) }
        })
        if ChatContextRowStatus.forMessage(message, in: session).canExclude {
            result.append(.init(id: "context", title: excluded ? newLabel("includeContext") : newLabel("excludeContext"), help: label("contextChangeHelp", "")) {
                changeMessageChoice(session: session) { value in
                    if value.excludedMessageIDs.contains(message.id) { value.excludedMessageIDs.removeAll { $0 == message.id } }
                    else { value.excludedMessageIDs.append(message.id) }
                }
            })
        }
        if message.role == .user {
            result.append(.init(id: "edit", title: CommonText.edit.text(language), enabled: session.contextChoices?.deletedAt == nil && !chat.isBusy && chat.saveIssue == nil) {
                present(.edit(ChatEdit(kind: .message, sessionID: session.id, messageID: message.id, text: message.text)))
            })
            result.append(.init(id: "generate", title: label("generateReply", "生成回复"), enabled: canRun(session)) {
                Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.regenerate(message.id, sessionID: session.id) } }
            })
        } else if let parent = message.parentID {
            result.append(.init(id: "new-candidate", title: CommonText.regenerate.text(language), enabled: canRun(session)) {
                Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.regenerate(parent, sessionID: session.id) } }
            })
            if let attempt {
                result += [
                    .init(id: "inspect", title: newLabel("inspectRequest")) { openDataInspector(attemptID: attempt.id) },
                    .init(id: "compare", title: newLabel("compareAnswers")) { present(.comparison(session.id, attempt.id)) },
                    .init(id: "reproduce", title: CommonText.regenerateWithOriginalSettings.text(language), enabled: ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil), help: clarity("reproduceHelp")) {
                        Task { guard stillCurrent(true) else { return }; await run(sessionID: session.id) { try await chat.reproduce(attempt.id, sessionID: session.id) } }
                    }
                ]
            }
        }
        if message.role == .assistant {
            if ReleaseContacts.current.email != nil, let attempt,
               ChatResultReport.isAnswer(attempt, to: message, in: session) {
                result.append(.init(id: "report-result", title: workflowText(language, "release.report")) {
                    guard stillCurrent(true) else { return }
                    ReleaseContacts.current.composeReport(for: attempt.node, language: language)
                })
            }
            if message.parentID == nil {
                result.append(.init(id: "new-candidate", title: CommonText.regenerate.text(language), enabled: false))
            }
            if let onImagePrompt, canAdopt, attempt?.status == .completed,
               attempt?.languageEnd?.interrupted != true, !answerText.isEmpty {
                result.append(.init(id: "transfer-image", title: workflowText(language, "chat.transfer.imageAction")) {
                    guard stillCurrent(true), currentActionText() == answerText else { return }
                    onImagePrompt(answerText, message.id)
                })
            }
            result.append(.init(id: "sources", title: newLabel("viewSources")) {
                openSources(messageID: message.id, sessionID: session.id, attemptID: message.attemptID)
            })
            result += [
                .init(id: "speak", title: CommonText.readAloud.text(language), enabled: !answerText.isEmpty && chat.speechPlaybackState == .idle) {
                    let text = currentActionText()
                    guard !text.isEmpty else { return }
                    perform(sessionID: session.id) { try chat.speech.speak(text) }
                },
                .init(id: "adopt", title: clarity("editAnswer"), enabled: canAdopt) {
                    guard stillCurrent(true), !answerText.isEmpty else { return }
                    present(.edit(ChatEdit(kind: .answer, sessionID: session.id, messageID: message.id, text: answerText)))
                }
            ]
            if let attempt, attempt.status != .completed {
                result.append(.init(id: "adopt-partial", title: newLabel("adoptPartial"), enabled: canAdopt, help: label("adoptPartialHelp", "")) {
                    guard stillCurrent(true) else { return }
                    perform(sessionID: session.id) { try ChatContextCommands.adopt(attempt.answerBody, messageID: message.id, sessionID: session.id, in: chat, origin: .partialAccepted) }
                })
            }
            if !revisions.isEmpty {
                var versions: [ChatActionMenuItem] = [.init(id: "original", title: newLabel("originalOutput"), selected: adoptedID == nil) {
                    perform(sessionID: session.id) { try selectDisplayedVersion(nil, messageID: message.id, sessionID: session.id) }
                }]
                versions += revisions.enumerated().map { index, revision in
                    .init(id: revision.id.uuidString, title: workflowText(language, "chat.textVersion", arguments: ["index": String(index + 1)]) + " · " + String(revision.text.prefix(28)), selected: adoptedID == revision.id) {
                        perform(sessionID: session.id) { try selectDisplayedVersion(revision.id, messageID: message.id, sessionID: session.id) }
                    }
                }
                result.append(.init(id: "versions", title: newLabel("answerVersions"), enabled: canAdopt, children: versions))
            }
        }
        result.append(.init(id: "fork", title: clarity("fork"), help: clarity("forkHelp")) {
            perform(sessionID: session.id) { _ = try chat.forkSession(session.id, leafID: message.id, titleSuffix: label("branchSuffix", " · 分支")) }
        })
        if session.selectedAnswer(messageID: message.id) != nil {
            result += [
                .init(id: "artifact", title: clarity("artifact")) {
                    Task { @MainActor in
                        guard stillCurrent(true) else { return }
                        do {
                            let content = try await chat.artifactFromAnswer(message.id, sessionID: session.id, name: workflowText(language, "chat.message.responseAssetName"))
                            onAssetsChanged()
                            guard chat.state.selectedSessionID == session.id else { return }
                            present(.artifact(content))
                        } catch { report(error.localizedDescription, for: session.id, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
                    }
                },
                .init(id: "save", title: CommonText.saveAsAsset.text(language)) { Task { guard stillCurrent(true) else { return }; await saveFinal(message.id, sessionID: session.id, useInWorkflow: false) } },
                .init(id: "workflow", title: CommonText.useAnswerInWorkflow.text(language)) { Task { guard stillCurrent(true) else { return }; await saveFinal(message.id, sessionID: session.id, useInWorkflow: true) } }
            ]
        }
        if session.selectedAnswer(messageID: message.id)?.attempt?.outputFormat?.kind == .schema {
            result.append(.init(id: "fields", title: clarity("fields")) {
                perform(sessionID: session.id) { present(.fields(try ChatAnswerField.choices(session: session, messageID: message.id))) }
            })
        }
        if chat.speechPlaybackState == .speaking {
            result.append(.init(id: "pause-reading", title: newLabel("pauseReading")) { chat.speech.pauseSpeech() })
        } else if chat.speechPlaybackState == .paused {
            result.append(.init(id: "resume-reading", title: newLabel("resumeReading")) { chat.speech.resumeSpeech() })
        }
        if chat.speechPlaybackState != .idle {
            result.append(.init(id: "stop-reading", title: newLabel("stopReading")) { chat.speech.stopSpeech() })
        }
        if let attempt {
            @MainActor func rawOutput() -> String {
                let current = currentValues().1 ?? attempt
                return current.response?.rawText ?? current.rawText
            }
            result += [
                .init(id: "view-raw", title: clarity("viewRaw")) { present(.raw(attempt.id, rawOutput())) },
                .init(id: "copy-raw", title: clarity("copyRaw")) { copy(rawOutput()) }
            ]
        }
        if siblings.count > 1 {
            result.append(.init(id: "candidates", title: clarity("candidates"), children: siblings.enumerated().map { index, sibling in
                .init(id: sibling.id.uuidString, title: "\(index + 1) · " + branchSummary(sibling), selected: sibling.id == message.id) {
                    perform(sessionID: session.id) { try chat.selectLeaf(sibling.id, sessionID: session.id) }
                }
            }))
        }
        return result.map { $0.validated { stillCurrent() } }
    }

    private func clarity(_ key: String) -> String { workflowText(language, "chat.clarity." + key) }

    private var detailTitle: String {
        switch sheets.detail {
        case .edit(let edit): edit.title(language)
        case .raw: clarity("raw")
        case .searchHit: label("lexicalResults", "搜索结果")
        case .message: clarity("detailsTitle")
        case .request: newLabel("requestDetails")
        case .projectAttachments: workflowText(language, "chat.projectAttachmentSheet.projectAssets")
        case .context: workflowText(language, "close04.chat.review")
        case .storage: workflowText(language, "close04.chat.raiseLimit")
        case .knowledgeDirectory: workflowText(language, "chat.knowledgeDirectorySheet.chooseDocumentsToCopy")
        case .artifact: workflowText(language, "chat.artifactEditor.artifact")
        case .fields: workflowText(language, "chat.answerFieldSheet.structuredAnswerFields")
        case .quote: workflowText(language, "chat.quoteSheet.selectTextToQuote")
        case .comparison: workflowText(language, "chat.config.comparison")
        case .presetImport: newLabel("importPresetsTitle")
        case .conversationImport: workflowText(language, "chat.conversationImportSheet.importConversation")
        case .preview: label("preview", "预览")
        case nil: ""
        }
    }

    private func messageDisabledReasons(_ message: ChatMessage, session: ChatSession) -> [String: String] {
        let gate: String
        if !chat.isLoaded { gate = clarity("reasonLoading") }
        else if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil { gate = clarity("reasonSaving") }
        else if chat.isBusy { gate = clarity("reasonBusy") }
        else if session.archived || session.contextChoices?.deletedAt != nil { gate = clarity("reasonArchived") }
        else if session.configuration == nil { gate = clarity("reasonModel") }
        else { gate = clarity("reasonParameters") }
        return ["new-candidate": message.parentID == nil ? clarity("reasonNoQuestion") : gate,
                "edit": gate, "speak": clarity("reasonSpeech")]
    }

    private func organizedMessageMenu(_ commands: [ChatActionMenuItem], user: Bool) -> [ChatActionMenuItem] {
        ChatMessageMenuOrganization.organize(commands, user: user)
    }

    private func messageCard(_ message: ChatMessage, session: ChatSession,
                             siblings: [ChatMessage], attempt: ChatAttempt?, reusedSearch: ChatReusedSearchSource?, latestAnswer: Bool = false) -> some View {
        let commands = messageMenuItems(message, session: session, attempt: attempt, siblings: siblings)
        let menu = organizedMessageMenu(commands, user: message.role == .user)
        let selectedAnswer = session.selectedAnswer(messageID: message.id)
        let revision = session.contextChoices?.revisions.first { $0.id == selectedAnswer?.revisionID }
        let noticeKeys = ChatMessageNotices.keys(attempt: attempt, edited: selectedAnswer?.revisionID != nil, revisionOrigin: revision?.origin,
            pendingSave: attempt.map { chat.hasUnsavedResult($0.id) } == true,
            activePhase: attempt?.id == chat.activeAttemptID ? chat.displayPhase : nil)
        let hasNotice = !noticeKeys.isEmpty || attempt?.issue != nil || attempt?.automaticSearch?.noticeKey != nil || reusedSearch != nil
        let context = "message:\(session.id):\(message.id):\(attempt?.id.uuidString ?? "none"):\(selectedAnswer?.revisionID?.uuidString ?? "original")"
        return ChatBubbleLayout(user: message.role == .user) {
            ChatMessageChrome(user: message.role == .user, latestAnswer: latestAnswer) { open in
                ChatMessageContent(message: message, attempt: attempt,
                    selectedAnswer: selectedAnswer, activePhase: attempt?.id == chat.activeAttemptID ? chat.displayPhase : nil,
                    activityOwner: attempt?.id == chat.activeAttemptID && chat.activeSessionID == session.id &&
                        attempt?.assistantMessageID == message.id && selectedAnswer?.revisionID == nil ? chat : nil,
                    thoughtPreview: attempt?.status == .running && attempt?.id == chat.activeAttemptID &&
                        chat.activeSessionID == session.id && attempt?.assistantMessageID == message.id &&
                        selectedAnswer?.revisionID == nil ? chat.thoughtPreview : nil,
                    onPreview: { present(.preview($0)) }, onAdjustLimits: {
                        guard chat.state.selectedSessionID == session.id else { return }
                        preparationTab = .settings
                        showSidebar = true
                        advancedModelSettingsExpanded = true
                        limitFocusSessionID = session.id
                        limitFocusRequest = UUID()
                    })
                    .chatMeasured(selectedAnswer?.revisionID != nil
                        ? "adopted-version-\(message.id.uuidString)" : "original-version-\(message.id.uuidString)", probe: layoutProbe)
                    .padding(.horizontal, WorkbenchDesign.Space.wideLabelInset).padding(.vertical, WorkbenchDesign.Chat.bubbleVerticalInset)
                    .frame(minHeight: WorkbenchDesign.Height.bar)
                    .workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
                    .workbenchMeasureLayout("glass-chat-message")
                    .chatMeasured("glass-chat-message-\(message.id.uuidString)", probe: layoutProbe)
                    .background {
                        // Behind selectable text: native selection-copy keeps priority.
                        Color.clear.workbenchContextMenu(onPresentationChange: { open.wrappedValue = $0 }) { WorkbenchMenuRows(items: menu.map(ChatActionMenu.convert)) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(message.role == .user ? label("you", "你") : label("assistant", "助手"))
                    .accessibilityIdentifier("glass-chat-message-\(message.id.uuidString)")
            } actions: { focused, open in
                ChatMessageTools(commands: commands, menu: menu, user: message.role == .user,
                    contextID: context, identifier: "chat-message-actions-" + message.id.uuidString,
                    candidateIndex: siblings.firstIndex { $0.id == message.id } ?? 0, candidateCount: siblings.count,
                    focus: focused, menuOpen: open, moreTitle: clarity("more"), copiedTitle: clarity("copied"),
                    regenerateHelp: clarity("regenerateHelp"), readHelp: clarity("readHelp"),
                    disabledReasons: messageDisabledReasons(message, session: session),
                    layoutProbe: layoutProbe, messageID: message.id,
                    noticeAction: ChatMessageNotices.action(attempt, hasNotice: hasNotice),
                    focusReturn: focusReturnToken(for: message.id, in: session.id),
                    acceptFocusReturn: acceptMessageFocusReturn)
            } footer: {
                if hasNotice {
                    ChatMessageNoticeView(attempt: attempt, keys: noticeKeys.filter { $0 != "failed" }, reusedSearch: reusedSearch,
                        emptyNoticeInBubble: selectedAnswer?.revisionID == nil && attempt.flatMap(ChatMessageNotices.answerNotice)?.emptyAnswer == true)
                        .chatMeasured("attempt-status-\(attempt?.id.uuidString ?? "none")", probe: layoutProbe)
                }
            }
        }
    }

    @ViewBuilder private func messageDetails(_ message: ChatMessage, session: ChatSession, attempt: ChatAttempt?) -> some View {
        let selected = session.selectedAnswer(messageID: message.id)
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent(clarity("sender"), value: message.role == .user ? label("you", "你") : label("assistant", "助手"))
            LabeledContent(clarity("time"), value: attempt?.createdAt.formatted() ?? clarity("notRecorded"))
            LabeledContent(clarity("displayedVersion"), value: selected?.revisionID != nil ? clarity(ChatMessageNotices.revisionKey(session.contextChoices?.revisions.first { $0.id == selected?.revisionID }?.origin)) : clarity("originalVersion"))
            if let attempt {
                let snapshot = ChatRequestInspection(attempt: attempt)
                Text(clarity("recordedModel")).font(.headline)
                // Only the frozen node is used; never today's selected model.
                let descriptor = attempt.node.parameters["modelID"]?.string.flatMap {
                    WorkflowModelRoutes.draftChoice(operationID: attempt.node.operationID, modelID: $0)
                }.flatMap { SharedLibraryProjection.descriptor(for: $0) }
                LabeledContent(clarity("model"), value: descriptor.map { ModelNodeUILocalization.title($0, language: language) } ?? clarity("notRecorded"))
                LabeledContent(clarity("modelRevision"), value: descriptor?.revision ?? clarity("notRecorded"))
                LabeledContent(clarity("precision"), value: ModelSpecificationPresentation(descriptor: descriptor, language: language).precisionValue)
                if let parameters = snapshot.sections.first(where: { $0.id == "parameters" }) {
                    DisclosureGroup(clarity("parameters")) { requestFields(parameters, attempt: attempt) }
                }
                LowMemoryExecutionDetails(records: attempt.executionRecords ?? [])
                ChatRunFeedbackView(chat: chat, attempt: attempt)
                if let reused = chat.reusedSearchSource(attempt, in: session) { Text(workflowText(language, reused.noticeKey)) }
                if let search = attempt.automaticSearch {
                    Text(workflowText(language, "chat.automaticSearch.title")).font(.headline)
                    Text(workflowText(language, search.noticeKey ?? "chat.automaticSearch.included"))
                    if let issue = search.issue { WorkbenchIssueText(raw: issue, key: search.issueCode, arguments: search.issueArguments ?? [:]) }
                }
                WorkbenchDivider()
                LabeledContent(clarity("state"), value: status(attempt))
                LabeledContent(label("finish", "结束原因"), value: workflowText(language, ChatMessageNotices.finishKey(attempt)))
                LabeledContent(clarity("reasoningTokens"), value: attempt.response?.reasoningTokenCount.map {
                    workflowText(language, "chat.clarity.reasoningTokenCount", arguments: ["count": String($0)])
                } ?? clarity("notRecorded"))
                LabeledContent(clarity("reasoningEnd"), value: attempt.response?.reasoningEnd.map {
                    clarity("reasoningEnd." + $0.rawValue)
                } ?? clarity("notRecorded"))
                if chat.hasUnsavedResult(attempt.id) || attempt.status == .saving { Text(clarity("notSaved")) }
                if let issue = attempt.issue { WorkbenchIssueText(raw: issue, key: LowMemoryExecutionPresentation.nonExecutionCode(attempt.executionRecords) ?? attempt.issueCode, arguments: attempt.issueArguments ?? [:]).foregroundStyle(.red).textSelection(.enabled) }
                if chat.hasUnsavedResult(attempt.id), let issue = chat.saveIssue { WorkbenchIssueText(raw: issue, key: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:]).textSelection(.enabled) }
                if let report = ChatChannelPresentation(attempt).formatReport {
                    Text(report.status == .valid ? label("validFormat", "原文符合请求的格式") : clarity("invalidFormat"))
                    if let reason = report.reason { WorkbenchIssueText(raw: reason, key: report.code, arguments: report.arguments ?? [:]).textSelection(.enabled) }
                }
                DisclosureGroup(CommonText.technicalInformation.text(language)) { requestInspectionPanel(attempt) }
            }
            if let excerpts = message.knowledgeExcerpts, !excerpts.isEmpty {
                DisclosureGroup(newLabel("usedSources")) {
                    ForEach(excerpts) { excerpt in
                        Text(excerpt.name).font(.headline)
                        Text(excerpt.text).textSelection(.enabled)
                        Button(newLabel("sourceOriginal")) { messagePreview = excerpt.source }
                    }
                }
            }
            if attempt == nil {
                DisclosureGroup(CommonText.technicalInformation.text(language)) { Text(message.id.uuidString).textSelection(.enabled) }
            }
        }.accessibilityIdentifier("chat-message-details-" + message.id.uuidString)
    }

    private func settings(_ session: ChatSession) -> some View {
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

    private func composerHeightLimit(_ available: CGFloat, font: NSFont, singleLine: CGFloat) -> CGFloat {
        let maxLines = WorkbenchDesign.Chat.maximumInputLines
        let full = chatEditorLineHeight(lines: maxLines, font: font)
        guard full > available else { return full }
        let step = max(1, (full - singleLine) / CGFloat(max(1, maxLines - 1)))
        let lines = min(maxLines, max(1, 1 + Int((available - singleLine) / step)))
        return chatEditorLineHeight(lines: lines, font: font)
    }

    @ViewBuilder private func parameterFields(_ session: ChatSession, definition: WorkflowOperationDefinition?, advanced: Bool) -> some View {
        if let node = session.configuration, let definition {
            let common = ["thinking", "maximumOutputTokens", "thinkingBudgetTokens", "temperature", "topP"]
            let fields = advanced ? definition.fields.filter {
                !["modelID", "task", "messagesJSON", "outputMode"].contains($0.id) && !common.contains($0.id)
            } : common.compactMap { key in definition.fields.first { $0.id == key } }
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
                    focusRequest: field.id == "maximumOutputTokens" && limitFocusSessionID == session.id ? limitFocusRequest : nil,
                    focusHandled: { request in if limitFocusRequest == request { limitFocusRequest = nil } })
                    .chatSettingsRow()
                    .id(field.id + "-" + session.id.uuidString)
                    .qwenSamplingField(field, operationID: node.operationID, owner: session.id.uuidString, focus: samplingFocus)
                QwenBudgetDescription(node: node, field: field, raw: raw)
            }
            if !advanced {
                QwenSamplingControls(node: node, raw: raw, owner: session.id.uuidString, focus: samplingFocus) { row, undo in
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
        func read(_ owner: ChatController) -> QwenSamplingEdit.Snapshot? {
            guard let current = current(owner) else { return nil }
            var result = QwenSamplingEdit.Snapshot(values: current.parameters.filter { keys.contains($0.key) })
            for key in keys {
                let input = sessionID.uuidString + ":" + key
                result.raw[key] = owner.parameterText[input]
                if owner.invalidParameterFields.contains(input) { result.invalid.insert(key) }
            }
            return result
        }
        guard current(chat) == node, let before = read(chat) else { return }
        QwenSamplingEdit.apply(to: chat, undo: undo, name: workflowText(language, "chat.sampling.useRecommended"),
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

    private static let storageLimitCode = "project.failure.chatRecordSizeLimit"
    private var storageBlocked: Bool {
        chat.state.storageLimitBytes != nil &&
            (chat.storageLimitRequiresDecision || chat.saveIssueCode == Self.storageLimitCode)
    }
    private func isStorageDecision(_ code: String?) -> Bool {
        code == Self.storageLimitCode && storageBlocked
    }

    @ViewBuilder private var storageNotice: some View {
        if let snapshot = storageSnapshot,
           storageBlocked || fullStorage == snapshot {
            let limit = ByteCountFormatStyle(style: .file, spellsOutZero: false,
                locale: Locale(identifier: language?.effectiveLanguageIdentifier ?? "zh-Hans")).format(Int64(snapshot.limit))
            let notice = workflowText(language, "close04.chat.limitReached", arguments: ["limit": limit])
            ViewThatFits(in: .horizontal) {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Text(notice).fixedSize()
                    Spacer(minLength: 0)
                    storageActions.fixedSize()
                }
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                    storageActions
                }
            }
            .workbenchSheetFont(WorkbenchDesign.Font.caption)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-storage-limit")
        }
    }

    private var storageActions: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Button(workflowText(language, "close04.chat.raiseLimit")) { present(.storage(ObjectIdentifier(chat))) }
                .accessibilityIdentifier("chat-storage-raise")
            Button(workflowText(language, "close04.chat.manage")) {
                inspectorTab = .conversations
                showInspector = true
            }.accessibilityIdentifier("chat-storage-manage")
        }
    }

    private func closedComposer(_ session: ChatSession) -> some View {
        let deleted = session.contextChoices?.deletedAt != nil
        return VStack(alignment: .leading, spacing: 10) {
            Text(deleted
                ? newLabel("composerDeleted")
                : newLabel("composerArchived"))
            if !session.draft.isEmpty {
                DisclosureGroup(newLabel("preservedDraft")) {
                    Text(session.draft).textSelection(.enabled).lineLimit(6)
                }
            }
            HStack {
                Button(newLabel("restoreForInput")) {
                    perform(sessionID: session.id) {
                        if deleted { try chat.setDeleted(false, sessionID: session.id) }
                        else { try chat.setArchived(false, sessionID: session.id) }
                    }
                }.buttonStyle(WorkbenchPrimaryButtonStyle()).accessibilityIdentifier("chat-composer-restore")
                Button(CommonText.newConversation.text(language)) { createSession() }
                    .accessibilityIdentifier("chat-composer-new")
            }.disabled(!chat.isLoaded || chat.saveIssue != nil || chat.activeSessionID == session.id)
            if chat.canStopGeneration { composerSubmitButton(session) }
            if chat.isAssisting {
                Button(newLabel("stopAssistance")) {
                    Task { await chat.cancelAssistance() }
                }
            }
            importFailureText(for: session.id)
            if let issue = issues[session.id], !isStorageDecision(issueCodes[session.id]) {
                WorkbenchIssueText(raw: issue, key: issueCodes[session.id], arguments: issueArguments[session.id] ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
            }
            storageNotice
            if let issue = chat.saveIssue, !isStorageDecision(chat.saveIssueCode) {
                Text(label("projectSaveIssue", "项目聊天保存失败：") + ChatErrorText.display(issue, code: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:], language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
            }
            if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil {
                Button(CommonText.retrySaving.text(language)) { Task { await chat.retrySave() } }
                    .help(clarity("retrySaveHelp"))
                    .disabled(chat.isRunning).accessibilityIdentifier("chat-composer-retry-save")
                    .chatMeasured("composer-retry-save", probe: layoutProbe)
                recoveryButton(session.id)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .workbenchPanel(cornerRadius: 20).padding(.horizontal, 8).padding(.top, 8)
            .accessibilityIdentifier("chat-composer-readonly")
    }

    private func composer(_ session: ChatSession, availableHeight: CGFloat) -> some View {
        let font = NSFont.systemFont(ofSize: CGFloat(model.chatDisplaySettings.preferences.textPointSize))
        let heightLimit = speechExpanded ? min(100, max(52, availableHeight * 0.16)) : max(52, availableHeight * 0.3)
        let singleLineHeight = chatEditorLineHeight(lines: 1, font: font)
        // Keep complete lines at the viewport boundaries. NativeTextEditor
        // owns scrolling, including the inset above and below the last line.
        let editorLimit = composerHeightLimit(heightLimit, font: font, singleLine: singleLineHeight)
        let speechLimit = min(180, max(72, availableHeight * 0.24))
        let hardBreak = session.draft.contains("\n")
        let shape = ChatComposerShape(multiline: !session.attachments.isEmpty || composerUsesTwoRows || hardBreak)
        let extensionShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        return VStack(alignment: .leading, spacing: 8) {
            if let onImagePrompt, let suggestion, suggestion.source.session == session.id,
               suggestionSource == suggestion.source, !dismissedSuggestions.contains(session.id) {
                HStack {
                    Button {
                        guard composerIsCurrent(session.id), suggestionSource == suggestion.source else { return }
                        onImagePrompt(suggestion.prompt, nil)
                    } label: { Text(workflowText(language, "chat.start.imageHint")) }.buttonStyle(.link)
                    Spacer()
                    Button { dismissedSuggestions.insert(session.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .accessibilityLabel(workflowText(language, "workflow.preview.close"))
                }.padding(.horizontal, 12)
            }
            if chat.isAssisting {
                HStack {
                    Text(newLabel("assistanceRunning")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    Spacer()
                    Button(newLabel("stopAssistance")) { Task { await chat.cancelAssistance() } }
                }
            }
            RetainedContentHost(content:
                WorkbenchScrollView {
                    ChatSpeechPanel(chat: chat, project: model.projectSession, sessionID: session.id,
                        onImportAudio: { locale in Task { await chooseTranscriptionFile(sessionID: session.id, locale: locale) } },
                        onOpenSettings: openSettings.map { open in { open("voice") } })
                        .padding(8)
                }.environment(\.dLanguageStore, language)
                    .environment(\.chatDisplayPreferences, model.chatDisplaySettings.preferences)
                    .preferredColorScheme(colorScheme)
                    .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
                    .tint(palette.accentColor).disabled(!speechExpanded),
                visible: speechExpanded, identifier: "chat-speech-host")
                .id(session.id.uuidString + ":speech")
                .transaction { $0.animation = nil }
                .frame(height: speechExpanded ? speechLimit : 0).clipped()
                .allowsHitTesting(speechExpanded)
                .accessibilityHidden(!speechExpanded)
                .clipShape(extensionShape)
                .background {
                    if speechExpanded { Color.clear.workbenchPanel(in: extensionShape) }
                }
                .workbenchMotion(value: speechExpanded)
            if chat.pendingSaveAttemptID != nil || chat.saveIssue != nil {
                HStack(spacing: WorkbenchDesign.Space.block) {
                        Button(CommonText.retrySaving.text(language)) { Task { await chat.retrySave() } }
                            .help(clarity("retrySaveHelp"))
                            .disabled(chat.isRunning)
                        recoveryButton(session.id)
                }
            }
            importFailureText(for: session.id)
            if let issue = issues[session.id], !isStorageDecision(issueCodes[session.id]) {
                WorkbenchIssueText(raw: issue, key: issueCodes[session.id], arguments: issueArguments[session.id] ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if let saveIssue = chat.saveIssue, saveIssue != issues[session.id], !isStorageDecision(chat.saveIssueCode) {
                Text(label("projectSaveIssue", "项目聊天保存失败：") + ChatErrorText.display(saveIssue, code: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:], language: language))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if let globalIssue, !isStorageDecision(globalIssueCode) {
                WorkbenchIssueText(raw: globalIssue, key: globalIssueCode, arguments: globalIssueArguments).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if chat.selectedPath.last?.role == .user {
                Text(label("awaitingReply", "所选路径止于用户消息；请点“生成回复”，或选已完成路径。"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            storageNotice
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
                if !session.attachments.isEmpty {
                    WorkbenchHorizontalStrip(height: attachmentHeight) {
                        ForEach(session.attachments) { item in
                            attachmentChip(item, sessionID: session.id)
                        }
                    }
                    .accessibilityIdentifier("chat-attachment-strip")
                }
                ChatComposerLayout(singleLine: singleLineHeight, hardBreak: hardBreak) {
                    attachmentMenu(session, sidebar: false)
                    NativeTextEditor(value: session.draft, editEpoch: 0,
                        isEditable: !session.archived && session.contextChoices?.deletedAt == nil && chat.canEditDraft(session.id),
                        accessibilityIdentifier: "chat-draft-\(session.id.uuidString)",
                        accessibilityLabel: newLabel("messageDraft"),
                        onEdit: { value in editComposer(value, captured: session.id) },
                        pointSize: CGFloat(model.chatDisplaySettings.preferences.textPointSize),
                        sendsOnReturn: model.chatDisplaySettings.preferences.sendShortcut == .return,
                        onSubmit: { submitFromComposer(session.id) },
                        onFileDrop: { urls in
                            let owner = session.id
                            Task { await importURLs(urls, sessionID: owner) }
                        }, onImagePromise: { receiveComposerImages($0, owner: session.id) },
                        onFileHover: { composerFileTargeted = $0 }, onWebLinkHover: { composerLink = $0 }, onCanvasDrop: { items in
                            let owner = session.id
                            Task { await importSharedAssets(items, sessionID: owner) }
                        }, contentHeight: singleLineHeight...editorLimit, transparentBackground: true,
                        foregroundColor: NSColor(model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor),
                        placeholder: chat.canStopGeneration && !ownsGeneration(session.id)
                            ? workflowText(language, "chat.otherRunning.placeholder") : chat.saveIssue == nil
                            ? !Self.hasModel(session) ? workflowText(language, "chat.start.first") : refinement("draftPlaceholder", "Write a message, or drop files here…", "输入消息，或拖入文件…")
                            : newLabel("draftSaveBlocked"),
                        focusRequest: composerFocusRequest,
                        liveValue: Binding(get: {
                            guard let id = try? composerOwner(session.id, creating: false),
                                  let current = chat.state.sessions.first(where: { $0.id == id }) else { return session.draft }
                            return current.draft
                        }, set: { editComposer($0, captured: session.id) }))
                        .id(session.id.uuidString + ":draft")
                        .fixedSize(horizontal: false, vertical: true)
                        .chatMeasured("composer-editor", probe: layoutProbe)
                        .help(composerShortcutHint)
                        .frame(minHeight: WorkbenchDesign.Height.composerControl)
                    HStack(spacing: WorkbenchDesign.Space.compactInset) {
                        thinkingMenu(session)
                        composerSpeechButton
                    }
                    HStack(spacing: 0) { composerSubmitButton(session) }
                }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: Bool.self) {
                    $0.size.height > max(singleLineHeight, WorkbenchDesign.Height.composerControl) + 1
                } action: { composerUsesTwoRows = $0 }
            }
            .padding(WorkbenchDesign.Space.block)
            .background {
                Color.clear.contentShape(shape).onTapGesture { composerFocusRequest = UUID() }
                    .accessibilityHidden(true)
            }
            .background {
                Color.clear.workbenchPanel(in: shape)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("glass-chat-composer")
                    .allowsHitTesting(false)
            }
            .overlay {
                if composerFileTargeted || composerAssetTargeted {
                    shape.strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.dropTarget)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .workbenchMeasureLayout("glass-chat-composer")
            .chatMeasured("composer-capsule", probe: layoutProbe)
            .workbenchMotion(value: chat.canStopGeneration)
        }
        .workbenchMotion(value: session.attachments.map(\.id))
        .frame(maxWidth: .infinity)
        .padding(.horizontal, WorkbenchDesign.Space.composerSide).padding(.top, WorkbenchDesign.Space.block)
        .background {
            QuickFilePromiseDrop(enabled: workspaceVisible && !session.archived && session.contextChoices?.deletedAt == nil && chat.saveIssue == nil,
                hover: { _ in composerAssetTargeted = true; return true }, leave: { composerAssetTargeted = false },
                receive: { reads, _ in receiveComposerImages(.success(reads), owner: session.id) },
                failure: { _ = receiveComposerImages(.failure($0), owner: session.id) })
        }
        .mediaDrop(isTargeted: $composerAssetTargeted, editorLink: composerLink) { providers, _ in
            guard workspaceVisible, !providers.isEmpty else { return false }
            // One representation per gesture. Never ask URL Transferable to
            // inspect an internal item (even if its payload later fails).
            let custom = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier) }
            guard custom.isEmpty || custom.count == providers.count else { return false }
            if custom.isEmpty {
                do {
                    if let reads = try QuickDropFileRead.beginImages(providers) {
                        return receiveComposerImages(.success(reads), owner: session.id)
                    }
                } catch { return receiveComposerImages(.failure(error), owner: session.id) }
            }
            let selected = custom.isEmpty ? providers : custom
            guard !custom.isEmpty || selected.allSatisfy({ $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
            let owner = session.id
            let controller = chat
            let reads = selected.map { provider in
                let type: UTType = custom.isEmpty ? .fileURL : .workflowCanvasItem
                return WorkflowCanvasTransfer.beginDataRead(provider, type: type)
            }
            Task { @MainActor in
                do {
                    var items: [WorkflowCanvasTransfer] = [], urls: [URL] = []
                    for read in reads {
                        let bytes = try await WorkflowCanvasTransfer.consumeDataRead(read)
                        guard model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                        if custom.isEmpty {
                            guard let url = URL(dataRepresentation: bytes, relativeTo: nil) else { throw CocoaError(.fileReadCorruptFile) }
                            urls.append(url)
                        } else { items.append(try WorkflowCanvasTransfer.decode(bytes)) }
                    }
                    guard !Task.isCancelled, model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                    if custom.isEmpty { await importURLs(urls, sessionID: owner) }
                    else { await importSharedAssets(items, sessionID: owner) }
                } catch {
                    guard !Task.isCancelled, model.projectSession.chat === controller, !controller.isDiscarding, composerIsCurrent(owner) else { return }
                    report(error.localizedDescription, for: owner, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
                }
            }
            return true
        }
    }

    private func receiveComposerImages(_ result: Result<[QuickDropFileRead], Error>, owner: UUID) -> Bool {
        let controller = chat
        let current = {
            workspaceVisible && model.projectSession.chat === controller && !controller.isDiscarding &&
                controller.saveIssue == nil && composerIsCurrent(owner) &&
                !controller.state.sessions.contains { $0.id == owner && ($0.archived || $0.contextChoices?.deletedAt != nil) }
        }
        guard current() else { return false }
        Task { @MainActor in
            do {
                let files = try await QuickDropFileRead.consume(result.get(), isCurrent: current)
                defer { withExtendedLifetime(files) {} }
                guard !Task.isCancelled, current() else { return }
                await importURLs(files.map(\.url), sessionID: owner)
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, current() else { return }
                let issue = WorkflowIssue(presenting: error, fallbackCode: "viewer.imageUnreadable")
                report(issue.reason, for: owner, code: issue.code, arguments: issue.arguments ?? [:])
            }
        }
        return true
    }

    private func composerOwner(_ captured: UUID, creating: Bool) throws -> UUID? {
        switch ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
            created: nil, selected: chat.state.selectedSessionID) {
        case .current(let id): return id
        case .empty:
            guard creating else { return nil }
            let id = try chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                id: emptyDraftSession.id, initialDraft: emptyDraftSession.draft)
            emptyDraftSession.draft = ""
            return id
        case .stale: return nil
        }
    }
    private func composerIsCurrent(_ captured: UUID) -> Bool {
        ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
            created: nil, selected: chat.state.selectedSessionID) != .stale
    }
    private func editComposer(_ value: String, captured: UUID) {
        do {
            if ChatComposerIdentity.resolve(captured: captured, empty: emptyDraftSession.id,
                created: nil, selected: chat.state.selectedSessionID) == .empty {
                guard !value.isEmpty else { emptyDraftSession.draft = ""; return }
                do {
                    try chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                        id: emptyDraftSession.id, initialDraft: value)
                    emptyDraftSession.draft = ""
                } catch {
                    // No session exists yet to own this first rejected paste.
                    if isStorageDecision(ChatToolIssue.code(error)) {
                        // Retain this input in the normal unsaved draft path whenever
                        // the empty session fits. The controller guards close and retry.
                        if let id = try? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"),
                                                         id: emptyDraftSession.id) {
                            try chat.updateDraft(value, sessionID: id)
                            emptyDraftSession.draft = ""
                            rejectedDraftOwner = nil
                            return
                        }
                        rejectedDraftOwner = ObjectIdentifier(chat)
                        emptyDraftSession.draft = value
                    }
                    throw error
                }
            } else if let id = try composerOwner(captured, creating: false) {
                try chat.updateDraft(value, sessionID: id)
            }
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private static func hasModel(_ session: ChatSession) -> Bool {
        session.configuration?.parameters["modelID"]?.string?.isEmpty == false
    }

    private var composerShortcutHint: String {
        workflowText(language, model.chatDisplaySettings.preferences.sendShortcut == .return
            ? "refinement.chat.returnHint" : "refinement.chat.commandHint")
    }

    @State private var submittingFromComposer = false
    @ViewBuilder private func thinkingMenu(_ session: ChatSession) -> some View {
        if let node = session.configuration,
           let field = WorkflowRegistry.standard.definition(for: node)?.fields.first(where: { $0.id == "thinking" }),
           case .choice(let options) = field.kind {
            let selected = WorkflowParameterPresentation.value(field, node: node).string ?? "model"
            let title = workflowText(language, "chat.thinking." + selected)
            WorkbenchMenu(title, keyboardFocusable: true) {
                WorkbenchMenuForEach(["model", "on", "off"].filter(options.contains), id: \.self) { value in
                    WorkbenchMenuAction(workflowText(language, "chat.thinking.item." + value), checked: value == selected) {
                        changeParameter("thinking", value: .text(value), node: node, sessionID: session.id)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1).help(title)
                    Image(systemName: "chevron.down").workbenchSheetFont(WorkbenchDesign.Font.caption)
                }.padding(.horizontal, 8).frame(minHeight: WorkbenchDesign.Height.control).contentShape(Capsule())
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule)).workbenchPanel(in: Capsule())
                .disabled(chat.isRunning || chat.saveIssue != nil || chat.pendingSaveAttemptID != nil || session.archived)
                .help(title + " · " + workflowText(language, "chat.thinking.help"))
                .accessibilityLabel(title).accessibilityIdentifier("chat-thinking-menu")
        }
    }

    private func ownsGeneration(_ id: UUID) -> Bool {
        chat.canStopGeneration && (chat.activeSessionID == id || chat.preparingSendSessionID == id)
    }

    @ViewBuilder private func composerSubmitButton(_ session: ChatSession) -> some View {
        if ownsGeneration(session.id) {
            let requestID = chat.stopRequestID
            Button {
                guard chat.state.selectedSessionID == session.id, ownsGeneration(session.id) else { return }
                if let requestID { chat.requestStop(for: requestID) }
            } label: {
                Image(systemName: "stop.fill").font(.system(size: WorkbenchDesign.Icon.compactAction))
            }
            .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl, fill: WorkbenchDesign.Ink.iconHover))
            .disabled(chat.isCancelling || requestID == nil)
            .opacity(chat.isCancelling ? WorkbenchDesign.Ink.disabled : 1)
            .accessibilityLabel(chat.isCancelling
                ? newLabel("stopping")
                : label("stop", "停止当前生成"))
            .accessibilityIdentifier("chat-stop")
            .help(newLabel(chat.isCancelling ? "stopping" : "stopHelp"))
            .chatMeasured("composer-stop", probe: layoutProbe)
            .transition(.identity)
        } else {
            let hint = chat.canStopGeneration ? workflowText(language, "chat.otherRunning.help") :
                (Self.hasModel(session) ? composerShortcutHint : workflowText(language, "chat.start.first"))
            let sendTitle = label("send", "发送")
            let canSend = !submittingFromComposer && chat.rejectedPrompts[session.id] == nil &&
                ChatRunAdmission.allowsSend(session, isRunning: chat.isRunning,
                    hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                    invalidFields: chat.invalidParameterFields)
            Button { submitFromComposer(session.id) } label: {
                Image(systemName: "arrow.up").font(.system(size: WorkbenchDesign.Icon.action))
            }
                .buttonStyle(ChatComposerButtonStyle())
                .accessibilityLabel(sendTitle)
                .help(hint)
                .accessibilityHint(hint)
                .accessibilityIdentifier("chat-send")
                .disabled(!canSend)
                .disabledWorkbenchAction(chat.canStopGeneration, label: sendTitle, help: hint, identifier: "chat-send")
                .chatMeasured("composer-send", probe: layoutProbe)
                .transition(.identity)
        }
    }

    private var composerSpeechButton: some View {
        let title = workflowText(language, "refinement.chat.speech")
        return Button { speechExpanded.toggle() } label: {
            Image(systemName: "mic").font(.system(size: WorkbenchDesign.Icon.largeAction))
        }.buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.composerControl))
            .help(title).accessibilityLabel(title)
            .accessibilityIdentifier("chat-speech-toggle")
    }

    private func attachmentMenu(_ session: ChatSession, sidebar: Bool) -> some View {
        let title = newLabel("addMaterials")
        let editable = !session.archived && session.contextChoices?.deletedAt == nil
        return WorkbenchMenu(title, keyboardFocusable: true) {
            WorkbenchMenuAction(workflowText(language, "close04.chat.chooseFiles"), systemImage: "doc", id: "files") {
                guard composerIsCurrent(session.id), !filePanelBusy else { return }
                Task { await chooseAttachments(for: session.id) }
            }.disabled(filePanelBusy || !editable)
            if sidebar {
                WorkbenchMenuAction(workflowText(language, "close04.chat.chooseLibrary"), systemImage: "books.vertical",
                    id: "library", action: onOpenLibrary)
                WorkbenchMenuAction(workflowText(language, "close04.chat.importProject"), systemImage: "square.and.arrow.down",
                    id: "import", action: onImportAsset).help(importTargetTitle)
                WorkbenchMenuDivider()
            }
            WorkbenchMenuAction(newLabel("projectAttachments"), systemImage: "folder", id: "project-assets") {
                guard composerIsCurrent(session.id), !filePanelBusy else { return }
                present(.projectAttachments(session.id))
            }.disabled(filePanelBusy || !editable)
            WorkbenchMenuAction(newLabel("pasteAttachments"), systemImage: "document.on.clipboard", id: "paste") {
                Task { await pasteAttachments(sessionID: session.id) }
            }.disabled(!editable).accessibilityIdentifier(sidebar ? "chat-paste-attachments-sidebar" : "chat-paste-attachments")
            WorkbenchMenuDivider()
            if sidebar {
                WorkbenchSubmenu(newLabel("importOptions")) {
                    WorkbenchMenuToggle(newLabel("importOCR"), isOn: $ocrImport)
                }
            } else {
                WorkbenchMenuAction(newLabel("importOCR"), checked: ocrImport, id: "ocr") { ocrImport.toggle() }
            }
        } label: { Image(systemName: "plus").font(.system(size: WorkbenchDesign.Icon.action)) }
            .buttonStyle(ChatChromeIconStyle(diameter: sidebar ? WorkbenchDesign.Height.control : WorkbenchDesign.Height.composerControl,
                fill: sidebar ? 0 : WorkbenchDesign.Ink.block))
            .help(title).accessibilityLabel(title).accessibilityIdentifier(sidebar ? "chat-attachments-sidebar-menu" : "chat-attachments-menu")
            .disabled(!sidebar && (filePanelBusy || !editable))
    }

    private var chatCommands: WorkbenchChatCommands {
        let controller = chat, id = chat.state.selectedSessionID
        let requestID = id.map(ownsGeneration) == true ? controller.stopRequestID : nil
        func command(_ title: String, enabled: Bool, _ perform: @escaping () -> Void) -> WorkbenchGenerationCommand {
            .init(title: title, isEnabled: workspaceVisible && enabled && !filePanelBusy) {
                guard workspaceVisible, commandScope.permitsVisibleCommands, chat === controller, chat.state.selectedSessionID == id, !filePanelBusy else { return }
                perform()
            }
        }
        return .init(importConversation: command(newLabel("importConversation"),
            enabled: chat.isLoaded && chat.saveIssue == nil && !chat.isDiscarding) {
                Task { guard importOwnerIsCurrent(controller, sessionID: id) else { return }; await importConversation() }
            }, run: command(label("send", "发送"), enabled: !submittingFromComposer && !chat.canStopGeneration &&
                (session.map { chat.rejectedPrompts[$0.id] == nil && ChatRunAdmission.allowsSend($0, isRunning: chat.isRunning,
                    hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                    invalidFields: chat.invalidParameterFields) } ?? false)) { if let id { submitFromComposer(id) } },
            stop: command(CommonText.stopGeneration.text(language), enabled: requestID != nil && !chat.isCancelling) {
                if let requestID { controller.requestStop(for: requestID) }
            },
            retrySave: chat.pendingSaveAttemptID != nil || chat.saveIssue != nil ? command(CommonText.retrySaving.text(language), enabled: !chat.isRunning) { Task { await controller.retrySave() } } : nil)
    }

    private func submitFromComposer(_ captured: UUID) {
        guard !submittingFromComposer, !chat.canStopGeneration,
              let sessionID = try? composerOwner(captured, creating: false), let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              (chat.rejectedPrompts[session.id] == nil && ChatRunAdmission.allowsSend(session, isRunning: chat.isRunning,
                hasPendingSave: chat.pendingSaveAttemptID != nil, hasSaveIssue: chat.saveIssue != nil,
                invalidFields: chat.invalidParameterFields)) else { return }
        submittingFromComposer = true
        Task {
            defer { submittingFromComposer = false }
            await run(sessionID: sessionID) { try await chat.send(sessionID: sessionID) }
        }
    }

    private func attachmentIcon(_ item: ChatAttachment) -> String {
        WorkflowResourceCategory.libraryKind(item.reference.kind).symbol
    }

    private func removeAttachment(_ item: ChatAttachment, _ owner: UUID) {
        perform(sessionID: owner) { try chat.removeAttachment(item.id, sessionID: owner) }
    }

    @WorkbenchMenuBuilder private func attachmentActions(_ item: ChatAttachment, _ owner: UUID) -> WorkbenchMenuRows {
        let items = chat.state.sessions.first(where: { $0.id == owner })?.attachments ?? []
        WorkbenchMenuAction(newLabel("attachmentEarlier")) {
            perform(sessionID: owner) { try chat.moveAttachment(item.id, by: -1, sessionID: owner) }
        }.disabled(items.first?.id == item.id)
        WorkbenchMenuAction(newLabel("attachmentLater")) {
            perform(sessionID: owner) { try chat.moveAttachment(item.id, by: 1, sessionID: owner) }
        }.disabled(items.last?.id == item.id)
        WorkbenchMenuDivider()
        WorkbenchMenuAction(label("remove", "移除"), role: .destructive) { removeAttachment(item, owner) }
    }

    private var attachmentHeight: CGFloat {
        max(WorkbenchDesign.Height.control, ceil(CGFloat(model.chatDisplaySettings.preferences.textPointSize) * 1.4))
    }

    private func attachmentChip(_ item: ChatAttachment, sessionID: UUID) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        return HStack(spacing: 4) {
            Button { present(.preview(item.reference)) } label: {
                HStack(spacing: 6) {
                    Image(systemName: attachmentIcon(item)).font(.system(size: 12))
                    Text(item.name).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1).truncationMode(.middle).frame(maxWidth: attachmentHeight * 6)
                }.frame(minHeight: attachmentHeight).contentShape(Capsule())
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: 0)).help(item.name)
            Button { removeAttachment(item, sessionID) } label: {
                Image(systemName: "xmark").workbenchSheetFont(WorkbenchDesign.Font.caption)
            }.buttonStyle(ChatChromeIconStyle(diameter: attachmentHeight - WorkbenchDesign.Space.contentInset))
                .help(label("remove", "移除")).accessibilityLabel(label("remove", "移除"))
                .accessibilityIdentifier("chat-attachment-remove-" + item.id.uuidString)
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(minHeight: attachmentHeight)
        .background(palette.ink(WorkbenchDesign.Ink.block), in: Capsule())
        .modifier(WorkbenchGestureFeedback(shape: WorkbenchControlShape.capsule, ink: palette.foregroundColor, hoverOpacity: WorkbenchDesign.Ink.hover))
        .workbenchContextMenu(shape: .capsule) { attachmentActions(item, sessionID) }
    }

    private func attachmentRow(_ item: ChatAttachment, removable: Bool, sessionID: UUID) -> some View {
        let palette = model.chatDisplaySettings.preferences.resolvedAppearance.palette(for: colorScheme)
        let more = clarity("more")
        let kind = attachmentKind(item.reference.kind)
        return HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Button { present(.preview(item.reference)) } label: {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    Image(systemName: attachmentIcon(item)).accessibilityHidden(true)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !removable { Text(kind).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
                }.frame(minHeight: WorkbenchDesign.Height.row).contentShape(Rectangle())
            }.buttonStyle(ChatRowButtonStyle()).help(item.name + " · " + kind)
                .accessibilityLabel(label("preview", "预览") + " · " + item.name + " · " + kind)
            if removable {
                WorkbenchMenu(more) { attachmentActions(item, sessionID) } label: { Image(systemName: "ellipsis") }
                    .buttonStyle(ChatChromeIconStyle(diameter: WorkbenchDesign.Height.control))
                    .accessibilityLabel(more + " · " + item.name).help(more)
            }
        }
            .modifier(WorkbenchGestureFeedback(shape: WorkbenchControlShape.block, ink: palette.foregroundColor, hoverOpacity: WorkbenchDesign.Ink.hover))
            .chatMeasured("attachment-\(item.id.uuidString)", probe: layoutProbe)
    }

    private func readiness(_ id: String) -> String {
        switch model.projectSession.explicitModelReadiness[id] ?? .unknown {
        case .available: workflowText(language, "workflow.preparation.ready")
        case .unprepared: label("unprepared", "需要准备模型文件")
        case .unavailable: label("unavailable", "文件或授权暂不可用")
        case .unsupported: label("unsupported", "当前入口未适配")
        case .unknown: label("unknown", "准备状态待核验")
        }
    }
    private func status(_ attempt: ChatAttempt) -> String {
        return workflowText(language, "chat.status." + attempt.status.rawValue)
    }
    private func attachmentKind(_ kind: WorkflowDataKind) -> String {
        switch kind {
        case .text: label("kind.text", "文字")
        case .image: label("kind.image", "图像")
        case .video: label("kind.video", "视频")
        case .document: newLabel("kind.document")
        default: kind.rawValue
        }
    }
    private func copy(_ string: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(string, forType: .string)
    }
    private func perform(sessionID: UUID? = nil, clearOnSuccess: Bool = true, _ action: () throws -> Void) {
        let owner = sessionID ?? chat.state.selectedSessionID
        do { try action(); if clearOnSuccess { report(nil, for: owner) } }
        catch { report(error.localizedDescription, for: owner, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func run(sessionID: UUID, _ action: () async throws -> Void) async {
        guard chat.state.selectedSessionID == sessionID else { return }
        do { try await action(); report(nil, for: sessionID) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func savePreset(_ session: ChatSession) {
        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        perform(sessionID: session.id) { try chat.setPreset(ChatPromptPreset(name: name, prompt: session.systemPrompt)) }
        if issues[session.id] == nil { newPresetName = "" }
    }
    private func changeParameter(_ key: String, value: WorkflowScalar, node: WorkflowNode, sessionID: UUID) {
        guard chat.selectedSession?.id == sessionID, var copy = chat.selectedSession?.configuration,
              copy.id == node.id, copy.operationID == node.operationID,
              copy.parameters["modelID"] == node.parameters["modelID"] else { return }
        copy.parameters[key] = value
        perform(sessionID: sessionID) { try chat.updateConfiguration(copy, sessionID: sessionID) }
        let fieldKey = sessionID.uuidString + ":" + key
        if issues[sessionID] == nil { chat.invalidParameterFields.remove(fieldKey) }
        else { chat.invalidParameterFields.insert(fieldKey) }
    }
    private func changeNumeric(field: WorkflowFieldDefinition, raw: String, node: WorkflowNode, sessionID: UUID) {
        let key = sessionID.uuidString + ":" + field.id
        chat.parameterText[key] = raw
        switch field.kind {
        case .integer:
            if let value = Int(raw) { changeParameter(field.id, value: .integer(value), node: node, sessionID: sessionID) }
            else { chat.invalidParameterFields.insert(key); report(label("invalidNumber", "数值未完成或无效；修正后才能生成。"), for: sessionID) }
        case .decimal:
            if let value = Double(raw), value.isFinite { changeParameter(field.id, value: .decimal(value), node: node, sessionID: sessionID) }
            else { chat.invalidParameterFields.insert(key); report(label("invalidNumber", "数值未完成或无效；修正后才能生成。"), for: sessionID) }
        default: break
        }
    }

    private func chooseSearchCredential(_ provider: ChatSearchProvider, sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = workflowText(language, "chat.searchKeyFile", arguments: ["provider": provider.rawValue])
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store,
              chat.state.sessions.contains(where: { $0.id == sessionID }) else { return }
        do { try chat.configureSearchCredential(url, provider: provider); report(nil, for: sessionID) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func chooseKnowledgeDirectory(for sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let inspection = Task.detached(priority: .userInitiated) { try ChatKnowledgeDirectoryInventory.inspect(url) }
            let inventory = try await withTaskCancellationHandler { try await inspection.value } onCancel: { inspection.cancel() }
            guard owner === chat, store === chat.store, chat.state.sessions.contains(where: { $0.id == sessionID }) else {
                if scoped { url.stopAccessingSecurityScopedResource() }; return
            }
            sheets.present(.knowledgeDirectory(sessionID, url, inventory, scoped))
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])
        }
    }

    private func chooseAttachments(for sessionID: UUID, knowledge: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        guard await panel.begin() == .OK, owner === chat, store === chat.store else { return }
        await importURLs(panel.urls, sessionID: sessionID, knowledge: knowledge)
    }
    private func chooseTranscriptionFile(sessionID: UUID, locale: String) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = newLabel("audioImport")
        guard await panel.begin() == .OK, let url = panel.url, owner === chat, store === chat.store else { return }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            guard ["wav", "caf"].contains(url.pathExtension.lowercased()) else { throw WorkflowIssue(panel.message, code: "chat.audioImport") }
            guard let sessionID = try composerOwner(sessionID, creating: true) else { return }
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            let asset = try await store.importWorkflowMediaFile(at: url)
            onAssetsChanged(); try Task.checkCancellation()
            try await owner.transcribeSpeech(asset.record.reference, sessionID: sessionID, locale: locale, transcriptName: workflowText(language, "chat.speechPanel.transcriptName"), draftName: workflowText(language, "chat.speechPanel.transcriptDraftName"))
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func pasteAttachments(sessionID: UUID) async {
        // Explicit user action only; never poll the clipboard or follow web URLs.
        let pasteboard = NSPasteboard.general
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { await importURLs(files, sessionID: sessionID); return }
        if StillImageDrop.webOnly(pasteboard) {
            report(workflowText(language, "image.drop.webOnly"), for: sessionID, code: "image.drop.webOnly")
            return
        }
        guard let png = StillImageDrop.clipboard(pasteboard) else {
            report(newLabel("pasteAttachmentMissing"), for: sessionID); return
        }
        let owner = chat
        do {
            guard let sessionID = try composerOwner(sessionID, creating: true) else { return }
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            _ = try await owner.addPastedPNG(png, sessionID: sessionID)
            onAssetsChanged()
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func importURLs(_ urls: [URL], sessionID: UUID, knowledge: Bool = false,
                            directoryEntries: [ChatKnowledgeDirectoryInventory.Entry] = []) async {
        guard !urls.isEmpty else { return }
        guard urls.contains(where: \.isFileURL) else {
            report(workflowText(language, "image.drop.webOnly"), for: sessionID, code: "image.drop.webOnly")
            return
        }
        let resolved: UUID?
        do { resolved = try composerOwner(sessionID, creating: true) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        guard let sessionID = resolved else { return }
        let ocr = ocrImport
        let owner = chat, store = chat.store
        guard let activity = try? owner.beginExternalActivity() else { return }
        defer { owner.endExternalActivity(activity) }
        var failures: [AttachmentImportFailure] = []
        for url in urls {
            guard owner === chat, store === chat.store, chat.isLoaded,
                  chat.state.sessions.contains(where: { $0.id == sessionID }) else { break }
            guard url.isFileURL else { failures.append(.init(name: url.absoluteString, raw: "", code: "chat.fileOnly")); continue }
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                if let entry = directoryEntries.first(where: { $0.url == url }) { try entry.validateUnchanged() }
                try Task.checkCancellation()
                let published = try await store.importChatAttachment(at: url)
                onAssetsChanged()
                if knowledge {
                    try await chat.addKnowledgeDocument(published.record.reference, name: url.lastPathComponent, ocr: ocr)
                } else {
                    _ = try await chat.addAttachment(published.record.reference, name: url.lastPathComponent, sessionID: sessionID, ocr: ocr)
                }
            } catch { failures.append(.init(name: url.lastPathComponent, raw: error.localizedDescription, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:])) }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        reportImportFailures(failures, for: sessionID)
    }
    private func importSharedAssets(_ items: [WorkflowCanvasTransfer], sessionID: UUID) async {
        guard !items.isEmpty, composerIsCurrent(sessionID) else { return }
        let selections: [WorkflowCanvasTransfer.ManagedSelection]
        do { selections = try items.map(WorkflowCanvasTransfer.ManagedSelection.init) }
        catch {
            report(label("unsupportedDrop", "只能拖入项目素材。"), for: chat.state.selectedSessionID, code: "chat.unsupportedDrop")
            return
        }
        let resolved: UUID?
        do { resolved = try composerOwner(sessionID, creating: true) }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        guard let sessionID = resolved else { return }
        let owner = chat, store = chat.store
        guard let activity = try? owner.beginExternalActivity() else { return }
        defer { owner.endExternalActivity(activity) }
        func checkOwner() throws {
            try Task.checkCancellation()
            guard importOwnerIsCurrent(owner, sessionID: sessionID), owner.store === store else { throw CancellationError() }
        }
        var itemName = ""
        do {
            let manifest = await store.snapshot()
            let state = try await store.workflowState()
            try checkOwner()
            guard let archive = state.archive else { throw WorkflowIssue(state.readOnlyReason ?? "Asset record is unreadable.", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
            var attachments: [(reference: WorkflowAssetReference, source: ProjectStore, name: String)] = []
            for selection in selections {
                let source: ProjectStore
                let local = ChatAssetDropScope.accepts(projectID: selection.project, instanceID: selection.instance,
                    manifestProjectID: manifest.id, manifestInstanceID: manifest.effectiveInstanceID)
                if local { source = store }
                else {
                    guard let onResolveSharedAsset else { throw WorkflowIssue("请从资料库重新拖入具有明确项目实例的素材。", code: "consistency.ownedIssue.e28") }
                    source = try await onResolveSharedAsset(selection.project, selection.instance)
                }
                let sourceManifest = await source.snapshot()
                try checkOwner()
                guard sourceManifest.id == selection.project,
                      selection.instance == nil || selection.instance == sourceManifest.effectiveInstanceID else {
                    throw WorkflowIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                }
                for member in selection.members {
                    itemName = String(member.id.uuidString.prefix(8))
                    guard let asset = sourceManifest.assets.first(where: { $0.id == member.id }) else {
                        throw WorkflowIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                    }
                    itemName = asset.name
                    let reference: WorkflowAssetReference
                    if local, case .current = member {
                        // Legacy local chat drops require an already registered version.
                        guard let record = archive.assets.first(where: { $0.reference.assetID == member.id }) else {
                            throw WorkflowIssue(label("dropScope", "拖入素材不属于此聊天项目，或缺少受管理的版本。"), code: "chat.dropScope")
                        }
                        reference = record.reference
                    } else { reference = try await member.resolve(in: source) }
                    try checkOwner()
                    attachments.append((reference, source, asset.name))
                }
            }
            itemName = ""
            try await owner.addDroppedAttachments(attachments, sessionID: sessionID) {
                importOwnerIsCurrent(owner, sessionID: sessionID)
            }
            try checkOwner()
            if attachments.contains(where: { $0.source !== store }) { onAssetsChanged() }
            reportImportFailures([], for: sessionID)
        } catch is CancellationError {
            // A closed or replaced destination has no new visible attachment or failure.
        } catch {
            guard importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
            reportImportFailures([.init(name: itemName, raw: error.localizedDescription, code: ChatToolIssue.code(error),
                arguments: ChatToolIssue.arguments(error) ?? [:])], for: sessionID)
        }
    }

    private func importOwnerIsCurrent(_ owner: ChatController, sessionID: UUID?) -> Bool {
        workspaceVisible && model.projectSession.chat === owner && chat === owner && chat.state.selectedSessionID == sessionID
            && owner.isLoaded && !owner.isDiscarding && owner.saveIssue == nil && !model.projectSession.isChangingProject
    }

    private func importConversation() async {
        let owner = chat, sessionID = chat.state.selectedSessionID
        guard !filePanelBusy, importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, importOwnerIsCurrent(owner, sessionID: sessionID) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true else {
                throw WorkflowIssue("The selected item cannot be read as a conversation file. Choose another file.",
                                    code: "chat.import.invalidFile")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: ChatInterchange.maximumImportBytes + 1) ?? Data()
            present(.conversationImport(data, String(url.deletingPathExtension().lastPathComponent.prefix(100))))
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func importPresets() async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, owner === chat else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= 2_097_152 else { throw WorkflowIssue("Preset file must be at most 2 MiB.", code: "chat.error.presetFileLimit") }
            let data = try Data(contentsOf: url)
            let presets = try ChatPresetFile.decode(data)
            present(.presetImport(presets, data))
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func exportPresets(_ presets: [ChatPromptPreset], sessionID: UUID) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        do {
            _ = try ChatPresetFile.encode(presets)
            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
            guard await panel.begin() == .OK, let directory = panel.url, owner === chat, store === chat.store else { return }
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            _ = try await store.exportChatPresets(presets, exportID: UUID(), directory: directory,
                name: workflowText(language, "chat.export.presetsPackageName"))
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private var exportLabels: ChatInterchange.ExportLabels {
        .init(languageTag: language?.effectiveLanguageIdentifier ?? "zh-Hans",
              system: workflowText(language, "chat.role.system"), user: workflowText(language, "chat.role.user"),
              assistant: workflowText(language, "chat.role.assistant"))
    }

    @ViewBuilder private func recoveryButton(_ id: UUID) -> some View {
        if chat.offersConflictRecovery {
            Button(workflowText(language, "chat.recovery.saveChanges")) {
                Task { await exportSessionPackage(sessionID: id, allChanges: true) }
            }
            .disabled(filePanelBusy || chat.isBusy)
            .accessibilityIdentifier("chat-recover-unsaved")
        }
    }

    private func exportSessionPackage(sessionID: UUID, allChanges: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat
        var scopes: [URL] = []
        defer { for url in scopes { url.stopAccessingSecurityScopedResource() } }
        do {
            var ids = [sessionID]
            if allChanges {
                ids = try await owner.conflictRecoverySessions()
                if ids.isEmpty { ids = [sessionID] }
            }
            var packages: [ChatController.RecoveryReceipt] = []
            for (index, id) in ids.enumerated() {
                guard owner === chat, let session = owner.state.sessions.first(where: { $0.id == id }) else { return }
                let panel = sessionPackagePanel()
                if allChanges {
                    panel.title += " (\(index + 1)/\(ids.count))"
                    panel.message = session.title + "\n" + panel.message
                    panel.nameFieldStringValue = workflowText(language, "chat.sessionPackage.defaultName")
                        + "-\(index + 1).dbackup"
                }
                guard await panel.begin() == .OK, let destination = panel.url, owner === chat else { return }
                if destination.startAccessingSecurityScopedResource() { scopes.append(destination) }
                if let receipt = try await owner.exportSessionPackage(
                    sessionID: id, to: destination, following: packages.first) {
                    packages.append(receipt)
                } else { break }
            }
            if packages.count == ids.count, let receipt = packages.first, owner === chat {
                let alert = NSAlert()
                alert.messageText = workflowText(language, "chat.recovery.verified")
                let grouped = packages.count > 1

                if !receipt.isDetached && !receipt.needsReload && !receipt.independentFiles {
                    alert.informativeText = workflowText(language, "chat.recovery.retireAtCapacity")
                    alert.addButton(withTitle: workflowText(language, "chat.recovery.keep"))
                    alert.addButton(withTitle: workflowText(language, "quick.archive.remove"))
                    if alert.runModal() == .alertSecondButtonReturn, owner === chat {
                        try await owner.retireArchivedSession(receipt)
                    }
                    report(nil, for: sessionID)
                    return
                }
                if !receipt.needsReload {
                    alert.informativeText = workflowText(language, "chat.recovery.filesOnly")
                    alert.runModal()
                    report(nil, for: sessionID)
                    return
                }
                if receipt.isDetached {
                    alert.informativeText = workflowText(language, grouped ? "chat.recovery.grouped" : "chat.recovery.detached")
                    if packages.contains(where: { $0.independentFiles }) {
                        alert.informativeText += "\n" + workflowText(language, "chat.recovery.filesOnly")
                    }
                } else {
                    alert.informativeText = workflowText(language, receipt.independentFiles
                        ? "chat.recovery.separate" : "chat.recovery.reloadExplanation")
                }
                alert.addButton(withTitle: workflowText(language, "chat.recovery.keep"))
                alert.addButton(withTitle: workflowText(language, grouped ? "chat.recovery.reloadAll" : "chat.recovery.reload"))
                if alert.runModal() == .alertSecondButtonReturn, owner === chat {
                    try await owner.reloadExportedSessions(packages)
                }
            }
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func sessionPackagePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = workflowText(language, "chat.sessionPackage.defaultName") + ".dbackup"
        panel.title = workflowText(language, "chat.sessionPackageTitle")
        panel.message = ["chat.sessionPackageSummary", "chat.sessionPackagePrivacy"].map { workflowText(language, $0) }.joined(separator: "\n")
        let memoryNote = workflowText(language, "chat.sessionPackageMemory")
        panel.accessoryView = NSHostingView(rootView:
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                Text(memoryNote).workbenchSheetFont(WorkbenchDesign.Font.caption).fixedSize(horizontal: false, vertical: true)
            }.frame(width: 360, alignment: .leading).padding(6))
        return panel
    }

    private func export(sessionID: UUID, markdown: Bool, html: Bool = false) async {
        guard !filePanelBusy else { return }
        filePanelBusy = true; defer { filePanelBusy = false }
        let owner = chat, store = chat.store
        let snapshot = chat.state.sessions.first(where: { $0.id == sessionID })
        let labels = exportLabels
        let assetName = workflowText(language, markdown ? "chat.exportAsset.markdown" : "chat.exportAsset.plain")
        let packageName = workflowText(language, html ? "chat.export.htmlPackageName"
            : markdown ? "chat.export.markdownPackageName" : "chat.export.textPackageName")
        let value: String
        do {
            if html {
                guard let session = snapshot, let leaf = session.selectedLeafID else { throw WorkflowIssue("No selected conversation path.", code: "chat.error.noSelectedPath") }
                value = try ChatInterchange.exportHTML(session: session, leafID: leaf, labels: labels)
            } else { value = try chat.exportSelectedPath(sessionID: sessionID, markdown: markdown, labels: labels) }
        }
        catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = workflowText(language, "chat.exportBranchHelp") + (html ? "\n" + workflowText(language, "chat.exportHTMLHelp") : "")
        guard await panel.begin() == .OK, let directory = panel.url,
              owner === chat, store === chat.store else { return }
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        do {
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            if html, let snapshot, let leaf = snapshot.selectedLeafID {
                _ = try await store.exportChatHTML(snapshot, leafID: leaf, labels: labels, exportID: UUID(), directory: directory, name: packageName)
                report(nil, for: sessionID); return
            }
            let reference = try await store.publishWorkflowAsset(data: Data(value.utf8), mediaType: html ? "text/html" : markdown ? "text/markdown" : "text/plain",
                name: assetName, operationID: "d.chat.export-path",
                details: ["chatSessionID": sessionID.uuidString, "format": html ? "html" : markdown ? "markdown" : "plain"]).record.reference
            onAssetsChanged()
            _ = try await store.exportWorkflowAssets([reference], name: packageName,
                                                      exportID: UUID(), directory: directory)
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }
    private func saveFinal(_ messageID: UUID, sessionID: UUID, useInWorkflow: Bool) async {
        let owner = chat
        do {
            let activity = try owner.beginExternalActivity(); defer { owner.endExternalActivity(activity) }
            let revision = owner.selectedSession?.selectedAnswer(messageID: messageID)?.revisionID
            let asset = try await owner.saveAssistantFinal(messageID, sessionID: sessionID, name: workflowText(language, "chat.message.responseAssetName"))
            guard owner === chat else { return }
            if useInWorkflow {
                guard let session = owner.selectedSession, session.id == sessionID,
                      session.selectedAnswer(messageID: messageID)?.revisionID == revision else { return }
            }
            if owner.isTemporary {
                guard let onRetainTemporary else { throw WorkflowIssue("长期保存入口不可用；成果仍在临时会话。", code: "chat.error.retainTemporary") }
                try await onRetainTemporary(asset, useInWorkflow, activity)
            } else {
                onAssetsChanged()
                if useInWorkflow { onSavedAsset(asset) }
            }
            report(nil, for: sessionID)
        } catch { report(error.localizedDescription, for: sessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func focusReturnToken(for message: UUID, in session: UUID) -> UUID? {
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

    private func acceptMessageFocusReturn(_ token: UUID) -> Bool {
        guard let request = messageFocusReturn, request.token == token else { return false }
        messageFocusReturn = nil
        return NSApp.isActive && sheets.detail == nil && sheets.narrowPanel == nil &&
            commandScope.permitsVisibleCommands && commandScope.permitsNavigation &&
            request.matches(owner: ObjectIdentifier(chat), session: session, visible: workspaceVisible)
    }

    private func present(_ item: ChatDetail) {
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

    private func closeNarrowPanel(keepPreference: Bool = true) {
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

    private func createSession() {
        do {
            if let currentID = chat.state.selectedSessionID { saveScrollState(for: currentID, captureReadingPoint: true) }
            searchJump = nil
            try ChatNewConversation.create(in: chat, title: workflowText(language, "quick.textWorkspace.newConversation"), language: language)
            closeNarrowPanel()
        } catch { report(error.localizedDescription, for: chat.state.selectedSessionID, code: ChatToolIssue.code(error), arguments: ChatToolIssue.arguments(error) ?? [:]) }
    }

    private func editSheet(_ edit: ChatEdit) -> some View {
        ChatEditForm(edit: edit, issue: issues[edit.sessionID], issueCode: issueCodes[edit.sessionID], issueArguments: issueArguments[edit.sessionID] ?? [:], onCancel: { sheets.detail = nil }, onCommit: { text in
                switch edit.kind {
                case .rename: try chat.rename(edit.sessionID, title: text)
                case .message:
                    guard let id = edit.messageID else { throw WorkflowIssue("消息不存在。", code: "chat.error.missingMessage") }
                    guard chat.state.selectedSessionID == edit.sessionID else { throw WorkflowIssue("请返回原对话后再编辑消息。", code: "chat.error.returnToEditMessage") }
                    let replacement = try chat.editUserMessage(id, text: text, sessionID: edit.sessionID)
                    if pendingMessageFocus?.editID == edit.id {
                        pendingMessageFocus?.messageID = replacement
                        pendingMessageFocus?.leafID = replacement
                    }
                case .answer:
                    guard let id = edit.messageID else { throw WorkflowIssue("回答不存在。", code: "chat.error.missingAnswer") }
                    try ChatContextCommands.adopt(text, messageID: id, sessionID: edit.sessionID, in: chat)
                case .tags:
                    guard let session = chat.state.sessions.first(where: { $0.id == edit.sessionID }) else {
                        throw WorkflowIssue("对话不存在。", code: "chat.error.missingConversation")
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

private struct ChatEdit: Identifiable {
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
