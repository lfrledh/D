import Foundation

/// The base is the preceding *frozen request*, never a projection of today's
/// conversation. A template change, fork or edit can share zero bytes. The
/// public Codable form stays unchanged (including historical source hashes).
final class ChatFrozenInput: Sendable {
    struct Delta: Codable, Sendable {
        let prefix: Int
        let tail: Data
        let sha256: String
    }
    let delta: Delta
    let base: ChatFrozenInput?
    let count: Int

    init(_ text: String, after base: ChatFrozenInput?, previous: Data) {
        let bytes = Data(text.utf8)
        let n = min(bytes.count, previous.count)
        // Common case: all preceding messages except the final array bracket.
        let prefix = bytes.withUnsafeBytes { (a: UnsafeRawBufferPointer) -> Int in
            previous.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Int in
                guard n > 0, let x = a.baseAddress, let y = b.baseAddress else { return 0 }
                if memcmp(x, y, n - 1) == 0 { return a[n - 1] == b[n - 1] ? n : n - 1 }
                var i = 0
                while i + 4096 <= n, memcmp(x + i, y + i, 4096) == 0 { i += 4096 }
                while i < n, a[i] == b[i] { i += 1 }
                return i
            }
        }
        self.base = prefix == 0 ? nil : base
        count = bytes.count
        delta = Delta(prefix: prefix, tail: Data(bytes.dropFirst(prefix)), sha256: AssetLocationFiles.hash(bytes))
    }

    init(checking delta: Delta, after base: ChatFrozenInput?, bytes: inout Data) throws {
        guard delta.prefix >= 0, delta.prefix <= bytes.count, bytes.count == (base?.count ?? 0) else {
            throw ProjectStoreError.externalModification
        }
        bytes.removeSubrange(delta.prefix...)
        bytes.append(delta.tail)
        guard AssetLocationFiles.hash(bytes) == delta.sha256, String(data: bytes, encoding: .utf8) != nil else {
            throw ProjectStoreError.externalModification
        }
        self.delta = delta
        self.base = delta.prefix == 0 ? nil : base
        count = bytes.count
    }

    /// Iterative, including when a later request uses only part of an earlier prefix.
    var bytes: Data {
        var result = Data(count: count)
        var end = count, part: ChatFrozenInput? = self
        while let current = part, end > 0 {
            let start = current.delta.prefix
            if start < end {
                result.replaceSubrange(start..<end, with: current.delta.tail.prefix(end - start))
                end = start
            }
            part = current.base
        }
        return result
    }

    struct Text: Codable, Equatable {
        let plain: String
        let frozen: ChatFrozenInput?
        var value: String { frozen.map { String(decoding: $0.bytes, as: UTF8.self) } ?? plain }
        init(_ plain: String, _ frozen: ChatFrozenInput? = nil) { self.plain = plain; self.frozen = frozen }
        init(from decoder: Decoder) throws { self.init(try String(from: decoder)) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
        static func == (a: Self, b: Self) -> Bool {
            if let f = a.frozen, let g = b.frozen { return f === g || f.delta.sha256 == g.delta.sha256 }
            return a.value.utf8.elementsEqual(b.value.utf8)
        }
    }

    struct Node: Codable, Equatable {
        let plain: WorkflowNode
        let input: Text?
        var value: WorkflowNode {
            guard let input else { return plain }
            var n = plain
            n.parameters["messagesJSON"] = .text(input.value)
            return n
        }
        init(_ node: WorkflowNode, _ input: Text? = nil) { plain = node; self.input = input }
        init(from decoder: Decoder) throws { self.init(try WorkflowNode(from: decoder)) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
        static func == (a: Self, b: Self) -> Bool {
            if let x = a.input, let y = b.input { return x == y && a.plain == b.plain }
            return a.value == b.value
        }
    }
}
