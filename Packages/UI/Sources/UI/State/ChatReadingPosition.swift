import AppKit
import DInference
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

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
