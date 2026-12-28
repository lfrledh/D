import Foundation

public struct ChatTranscriptStructure: Sendable {
    public let leaves: [ChatMessage]
    public let siblings: [String: [ChatMessage]]
    public let path: [ChatMessage]
}

/// One selected transcript's derived index. Arrays share immutable message storage;
/// draft/stream text and disk revision are deliberately not cache dependencies.
@MainActor final class ChatTranscriptCache {
    private var sessionID: UUID?
    private var messages: [ChatMessage] = []
    private var byID: [UUID: ChatMessage] = [:]
    private var leaves: [ChatMessage] = []
    private var siblings: [String: [ChatMessage]] = [:]
    private var leafID: UUID?
    private var path: [ChatMessage] = []
    private var attemptIndices: [UUID: Int] = [:]
    // Retain one array only after a real miss. Count alone cannot identify a snapshot.
    private var negativeLookupSnapshot: [ChatAttempt]?

    private(set) var treeBuilds = 0
    private(set) var pathBuilds = 0

    func structure(for session: ChatSession) -> ChatTranscriptStructure {
        let changed = sessionID != session.id || messages != session.messages
        if changed {
            negativeLookupSnapshot = nil
            attemptIndices = Dictionary(session.attempts.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            sessionID = session.id; messages = session.messages
            byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let parents = Set(messages.compactMap(\.parentID))
            leaves = messages.filter { !parents.contains($0.id) }
            siblings = Dictionary(grouping: messages, by: { ($0.parentID?.uuidString ?? "root") + ":" + $0.role.rawValue })
            treeBuilds += 1
        }
        if changed || leafID != session.selectedLeafID {
            leafID = session.selectedLeafID; path = []
            var cursor = leafID, seen = Set<UUID>()
            while let id = cursor {
                guard seen.insert(id).inserted, let message = byID[id] else { path = []; break }
                path.append(message); cursor = message.parentID
            }
            path.reverse(); pathBuilds += 1
        }
        return .init(leaves: leaves, siblings: siblings, path: path)
    }
    func attempt(_ id: UUID?, in session: ChatSession) -> ChatAttempt? {
        guard let id else { return nil }
        if sessionID != session.id { _ = structure(for: session) }
        if let index = attemptIndices[id], session.attempts.indices.contains(index), session.attempts[index].id == id {
            return session.attempts[index]
        }
        if attemptIndices[id] == nil, let snapshot = negativeLookupSnapshot,
           snapshot.withUnsafeBufferPointer({ captured in
               session.attempts.withUnsafeBufferPointer { captured.count == $0.count && captured.baseAddress == $0.baseAddress }
           }) { return nil }
        negativeLookupSnapshot = nil
        attemptIndices = Dictionary(session.attempts.enumerated().map { ($0.element.id, $0.offset) },
                                    uniquingKeysWith: { first, _ in first })
        guard let index = attemptIndices[id] else {
            negativeLookupSnapshot = session.attempts
            return nil
        }
        return session.attempts[index]
    }
}
