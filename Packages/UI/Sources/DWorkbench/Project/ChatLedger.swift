import Foundation
import Darwin

/// Logical bytes reachable from the currently published chat index, excluding
/// historical migration originals and independent media. nil means unlimited.
public struct ChatStorageUsage: Equatable, Sendable {
    public let usedBytes: Int
    public let largestSessionID: UUID?
    public let largestSessionBytes: Int
    public let limitBytes: Int?
    public var isAtLimit: Bool { limitBytes.map { usedBytes >= $0 } ?? false }
}

/// quick-chat.json is the only commit point. Each immutable page owns a turn
/// (or imported messages). Array order is preserved independently on each axis:
/// a comparison, fork or interrupted turn need not have exactly two messages.
struct ChatLedger: Sendable {
    static let directory = "ChatHistory"
    struct Page: Codable {
        let messages: [ChatMessage]
        let attempt: ChatAttempt?
        let input: ChatFrozenInput.Delta?
        let assistance: ChatAssistanceExecution?
        let auxiliaryInput: ChatFrozenInput.Delta?
    }
    struct Ref: Codable, Sendable {
        let sha: String
        let size: Int
        var name: String { sha + ".json" }
        var path: String { ChatLedger.directory + "/" + name }
    }
    struct Index: Codable {
        let chatArchive: Int
        var header: ChatState
        var pages: [[Ref]]
        // A temporary chat is authenticated and retired as one file.
        var inline: [String: Data]?
    }
    let state: ChatState
    let bytes: Data
    let pages: [[Ref]]
    var additions: [String: Data]
    var fingerprints: [String: AssetFileFingerprint] = [:]
    var byteCount: Int {
        var seen = Set<String>()
        return bytes.count + pages.joined().reduce(0) { $0 + (seen.insert($1.sha).inserted ? $1.size : 0) }
    }
    var revision: UInt64 { state.revision }
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e
    }
    static var corrupt: WorkflowIssue {
        WorkflowIssue("Invalid chat archive.", code: "project.failure.chatRecordUnknownFieldsOrValues")
    }
    static var full: WorkflowIssue {
        WorkflowIssue("Chat storage limit reached.", code: "project.failure.chatRecordSizeLimit")
    }

    func usage() throws -> ChatStorageUsage {
        var largest = 0, id: UUID?
        let encoder = Self.encoder()
        for (i, session) in state.sessions.enumerated() {
            let n: Int
            if pages.isEmpty { n = try encoder.encode(session).count }
            else {
                let header = Self.header(session)
                n = try encoder.encode(header).count + encoder.encode(pages[i]).count +
                    pages[i].reduce(0) { $0 + $1.size }
            }
            if n > largest { largest = n; id = session.id }
        }
        return .init(usedBytes: byteCount, largestSessionID: id, largestSessionBytes: largest,
                     limitBytes: state.storageLimitBytes)
    }

    private static func header(_ session: ChatSession) -> ChatSession {
        var copy = session
        copy.messages = []; copy.attempts = []
        if copy.assistanceExecutions != nil { copy.assistanceExecutions = [] }
        return copy
    }

    static func make(_ state: ChatState, previous: Self? = nil, inline: Bool = false) throws -> Self {
        let e = encoder()
        guard state.sessions.contains(where: { !$0.messages.isEmpty || $0.assistanceExecutions?.isEmpty == false }) else {
            return Self(state: state, bytes: try e.encode(state), pages: [], additions: [:])
        }
        let old = Dictionary(uniqueKeysWithValues: (previous?.state.sessions ?? []).enumerated().map { ($1.id, $0) })
        var index = Index(chatArchive: 2, header: state, pages: [], inline: nil)
        var additions = [String: Data]()
        for (i, session) in state.sessions.enumerated() {
            index.header.sessions[i] = header(session)
            if let previous, !inline, !previous.pages.isEmpty, let last = old[session.id],
               session.sharesTranscript(with: previous.state.sessions[last]) {
                index.pages.append(previous.pages[last])
                continue
            }
            let aux = session.assistanceExecutions ?? []
            var refs = [Ref]()
            var mainBase: ChatFrozenInput?, auxiliaryBase: ChatFrozenInput?
            func freeze(_ value: @autoclosure () -> String, _ frozen: ChatFrozenInput?,
                        after base: inout ChatFrozenInput?) -> ChatFrozenInput.Delta {
                let next: ChatFrozenInput
                if let frozen, frozen.base == nil || frozen.base === base { next = frozen }
                else { next = ChatFrozenInput(value(), after: base, previous: base?.bytes ?? Data()) }
                base = next
                return next.delta
            }
            for j in 0..<max((session.messages.count + 1) / 2, session.attempts.count, aux.count) {
                let lo = min(j * 2, session.messages.count)
                let messages = Array(session.messages[lo...].prefix(2))
                let a = j < session.attempts.count ? session.attempts[j] : nil
                let b = j < aux.count ? aux[j] : nil
                let page = Page(messages: messages, attempt: a?.sharing(nil),
                    input: a.map { freeze($0.messagesJSON, $0.frozenInput, after: &mainBase) },
                    assistance: b?.sharing(nil),
                    auxiliaryInput: b.map { freeze($0.messagesJSON, $0.frozenInput, after: &auxiliaryBase) })
                let data = try e.encode(page)
                let ref = Ref(sha: AssetLocationFiles.hash(data), size: data.count)
                refs.append(ref)
                if inline || previous?.fingerprints[ref.sha] == nil { additions[ref.sha] = data }
            }
            index.pages.append(refs)
        }
        if inline { index.inline = additions }
        return Self(state: state, bytes: try e.encode(index), pages: inline ? [] : index.pages,
                    additions: inline ? [:] : additions)
    }

    static func decode(_ data: Data, in root: Int32) throws -> Self {
        struct Format: Decodable { let chatArchive: Int? }
        let d = JSONDecoder(), e = encoder()
        guard let format = try d.decode(Format.self, from: data).chatArchive else {
            let state = try d.decode(ChatState.self, from: data)
            let encoded = try e.encode(state)
            func normalized(_ value: Data) throws -> Data {
                try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: value), options: [.sortedKeys, .fragmentsAllowed])
            }
            if data != encoded, try normalized(data) != normalized(encoded) { throw corrupt }
            try state.validate()
            return Self(state: state, bytes: data, pages: [], additions: [:])
        }
        let index = try d.decode(Index.self, from: data)
        guard format == 2, index.pages.count == index.header.sessions.count,
              try e.encode(index) == data else { throw corrupt }
        var state = index.header
        guard Set(state.sessions.map(\.id)).count == state.sessions.count else { throw corrupt }
        var known = Set<String>(), repeated = Set<String>()
        for ref in index.pages.joined() where !known.insert(ref.sha).inserted { repeated.insert(ref.sha) }
        if let inline = index.inline, Set(inline.keys) != known { throw corrupt }
        var shared = [String: (Int, Page)]()
        let dir = index.inline == nil ? try ProjectFiles.openRelativeDirectory(directory, in: root) : -1
        defer { if dir >= 0 { Darwin.close(dir) } }
        var stamps: [String: AssetFileFingerprint] = [:]
        for (i, refs) in index.pages.enumerated() {
            var session = state.sessions[i]
            guard session.messages.isEmpty, session.attempts.isEmpty,
                  session.assistanceExecutions?.isEmpty != false else { throw corrupt }
            var mainBase: ChatFrozenInput?, auxiliaryBase: ChatFrozenInput?
            var mainBytes = Data(), auxiliaryBytes = Data()
            var seen = Set<String>()
            for ref in refs {
                guard seen.insert(ref.sha).inserted, ref.size > 0, ref.sha.utf8.count == 64,
                      ref.sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw corrupt }
                let page: Page
                if let (size, previous) = shared[ref.sha] {
                    guard ref.size == size else { throw corrupt }
                    page = previous
                } else {
                    let body: Data
                    if let embedded = index.inline {
                        guard let bytes = embedded[ref.sha] else { throw corrupt }
                        body = bytes
                    } else {
                        let stamp = try ProjectFiles.regularFingerprint(ref.name, in: dir)
                        guard stamp.byteCount == ref.size else { throw corrupt }
                        body = try ProjectFiles.read(relative: ref.name, in: dir, limit: ref.size)
                        stamps[ref.sha] = stamp
                    }
                    guard body.count == ref.size, AssetLocationFiles.hash(body) == ref.sha else { throw corrupt }
                    page = try d.decode(Page.self, from: body)
                    guard !page.messages.isEmpty || page.attempt != nil || page.assistance != nil,
                          try e.encode(page) == body, page.messages.count <= 2,
                          (page.attempt != nil) == (page.input != nil),
                          (page.assistance != nil) == (page.auxiliaryInput != nil) else { throw corrupt }
                    if repeated.contains(ref.sha) { shared[ref.sha] = (ref.size, page) }
                }
                session.messages.append(contentsOf: page.messages)
                if let a = page.attempt, let delta = page.input {
                    guard a.hasMatchingSnapshot, a.messagesJSON.isEmpty else { throw corrupt }
                    mainBase = try ChatFrozenInput(checking: delta, after: mainBase, bytes: &mainBytes)
                    session.attempts.append(a.sharing(mainBase))
                }
                if let b = page.assistance, let delta = page.auxiliaryInput {
                    guard b.hasMatchingSnapshot, b.messagesJSON.isEmpty, session.assistanceExecutions != nil else { throw corrupt }
                    auxiliaryBase = try ChatFrozenInput(checking: delta, after: auxiliaryBase, bytes: &auxiliaryBytes)
                    session.assistanceExecutions?.append(b.sharing(auxiliaryBase))
                }
            }
            state.sessions[i] = session
        }
        try state.validate()
        return Self(state: state, bytes: data, pages: index.inline == nil ? index.pages : [],
                    additions: [:], fingerprints: stamps)
    }

    func verify(in root: Int32) throws {
        guard !fingerprints.isEmpty else { return }
        let dir = try ProjectFiles.openRelativeDirectory(Self.directory, in: root)
        defer { Darwin.close(dir) }
        for (sha, expected) in fingerprints {
            guard try ProjectFiles.regularFingerprint(sha + ".json", in: dir) == expected else {
                throw ProjectStoreError.externalModification
            }
        }
    }

    mutating func stage(in root: Int32, prior: Self?) throws {
        guard !pages.isEmpty else { return }
        let dir = try ProjectFiles.openOrCreateDirectory(Self.directory, in: root)
        defer { Darwin.close(dir) }
        for ref in pages.joined() {
            if let valid = prior?.fingerprints[ref.sha] { fingerprints[ref.sha] = valid; continue }
            guard let data = additions[ref.sha] else { throw Self.corrupt }
            var info = stat()
            if fstatat(dir, ref.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard try ProjectFiles.read(relative: ref.name, in: dir, limit: data.count) == data else { throw Self.corrupt }
            } else {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: dir, name: ref.name, replacing: false) { fd in
                    try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                }
            }
            let stamp = try ProjectFiles.regularFingerprint(ref.name, in: dir)
            guard try ProjectFiles.read(relative: ref.name, in: dir, limit: data.count) == data,
                  try ProjectFiles.regularFingerprint(ref.name, in: dir) == stamp else {
                throw ProjectStoreError.externalModification
            }
            fingerprints[ref.sha] = stamp
        }
        additions.removeAll()
    }

    /// Retire only pages proven to be part of our previous committed revision.
    /// A crash can leave unreachable data, never a dangling published reference.
    func retire(replacedBy next: Self, in root: Int32) {
        guard !fingerprints.isEmpty, let dir = try? ProjectFiles.openRelativeDirectory(Self.directory, in: root) else { return }
        defer { Darwin.close(dir) }
        for (sha, stamp) in fingerprints where next.fingerprints[sha] == nil {
            let name = sha + ".json"
            guard (try? ProjectFiles.regularFingerprint(name, in: dir)) == stamp else { continue }
            _ = unlinkat(dir, name, 0)
        }
    }
}

extension ChatLedger {
    static func includeHistory(for data: Data, in root: Int32, _ add: (String, Data) throws -> Void) throws {
        let archive = try decode(data, in: root)
        var seen = Set<String>()
        for ref in archive.pages.joined() where seen.insert(ref.sha).inserted {
            try Task.checkCancellation()
            let body = try ProjectFiles.read(relative: ref.path, in: root, limit: ref.size, cancellable: true)
            guard AssetLocationFiles.hash(body) == ref.sha else { throw ProjectStoreError.externalModification }
            try add(ref.path, body)
        }
    }
}
