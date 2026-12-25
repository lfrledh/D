import Foundation
import DInference

/// A self-contained prefix tree inside this snapshot. Indices always point
/// backwards. Interleaved sessions, auxiliary tools and forks can share an
/// exact prefix without tying the asset's provenance to a live conversation.
struct WorkflowMessageCell: Codable, Sendable, Equatable {
    let parent: Int?
    let message: TextMessage
}

struct WorkflowRecordedRequest: Codable, Sendable, Equatable {
    let header: InferenceRequest
    let table: [WorkflowMessageCell]
    let end: Int?

    init(_ request: InferenceRequest, table: [WorkflowMessageCell] = [], end: Int? = nil) {
        self.header = request
        self.table = table
        self.end = end
    }

    var value: InferenceRequest {
        guard var index = end, case .text(let text) = header.input else { return header }
        var messages: [TextMessage] = []
        while true {
            let cell = table[index]
            messages.append(cell.message)
            guard let previous = cell.parent else { break }
            index = previous
        }
        return header.replacingInput(.text(text.replacingMessages(messages.reversed())))
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }
    init(from decoder: Decoder) throws { self.init(try InferenceRequest(from: decoder)) }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}

extension WorkflowArchive {
    func packingTextHistory() throws -> Self {
        // String equality folds canonically equivalent Unicode. Keep exact
        // bytes, roles, tool IDs, media references and reasoning separate.
        struct Edge: Hashable { let parent: Int?; let body: Data }
        guard messageTable == nil else { throw ProjectStoreError.externalModification }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var copy = self
        var edges = [Edge: Int]()
        var cells = [WorkflowMessageCell]()
        func append(_ message: TextMessage, to parent: Int?) throws -> Int {
            let key = Edge(parent: parent, body: try encoder.encode(message))
            if let existing = edges[key] { return existing }
            let index = cells.count
            edges[key] = index
            cells.append(.init(parent: parent, message: message))
            return index
        }
        // Share traversal work, too. Never copy an entire existing table into
        // an export: it may contain private messages outside the selection.
        var mapped = [Int: Int]()
        var source = [WorkflowMessageCell]()
        for i in assets.indices {
            guard assets[i].messageEnd == nil else { throw ProjectStoreError.externalModification }
            guard let stored = assets[i].storedRequest, case .text(let text) = stored.header.input else { continue }
            var end: Int?
            if let leaf = stored.end {
                if !source.withUnsafeBufferPointer({ a in stored.table.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }) {
                    mapped.removeAll(keepingCapacity: true)
                    source = stored.table
                }
                var missing = [Int]()
                var cursor: Int? = leaf
                while let index = cursor, mapped[index] == nil {
                    missing.append(index)
                    cursor = source[index].parent
                }
                end = cursor.flatMap { mapped[$0] }
                for index in missing.reversed() {
                    end = try append(source[index].message, to: end)
                    mapped[index] = end
                }
            } else if let messages = text.messages, !messages.isEmpty {
                for message in messages { end = try append(message, to: end) }
            } else { continue }
            copy.assets[i].messageEnd = end
            copy.assets[i].request = stored.header.replacingInput(.text(text.replacingMessages(nil)))
        }
        if !cells.isEmpty { copy.messageTable = cells }
        return copy
    }

    mutating func unpackTextHistory() throws {
        let cells = messageTable ?? []
        var used = Set<Int>()
        for i in assets.indices {
            guard let end = assets[i].messageEnd else { continue }
            guard let request = assets[i].request, case .text(let text) = request.input, text.messages == nil,
                  cells.indices.contains(end) else { throw ProjectStoreError.externalModification }
            var cursor: Int? = end
            while let index = cursor, used.insert(index).inserted {
                cursor = cells[index].parent
                if let parent = cursor, parent < 0 || parent >= index { throw ProjectStoreError.externalModification }
            }
            assets[i].storedRequest = .init(request, table: cells, end: end)
            assets[i].messageEnd = nil
        }
        guard used.count == cells.count, messageTable?.isEmpty != true else { throw ProjectStoreError.externalModification }
        messageTable = nil
    }
}
