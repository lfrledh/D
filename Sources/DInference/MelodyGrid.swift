import Foundation

/// Editable score in transport-independent units. A silence has no syllable,
/// a dash continues the previous one. Conversion into phones belongs to the voice.
public struct MelodyGrid: Sendable, Codable, Equatable {
    public struct Row: Sendable, Codable, Equatable {
        public var lyric: String
        public var pitch: String
        public var seconds: String
        public var pinyin: String
        public var rest: Bool
        public var phonemes: [String]?
        public var vowel: Int?

        public init(lyric: String, pitch: String = "C4", seconds: String = "0.5", pinyin: String = "", rest: Bool = false) {
            self.lyric = lyric
            self.pitch = pitch
            self.seconds = seconds
            self.pinyin = pinyin
            self.rest = rest
        }

        public static var pause: Self { .init(lyric: "", pitch: "", rest: true) }
        public var tie: Bool { !rest && lyric == "-" }
        public var reading: String {
            guard !rest, !tie else { return "" }
            if !pinyin.isEmpty { return pinyin }
            return MelodyGrid.key(lyric.applyingTransform(.mandarinToLatin, reverse: false) ?? "")
        }
    }

    public var rows: [Row]
    public var bpm: Int?
    public var draftLyrics: String?
    public init(rows: [Row]) { self.rows = rows }
    public var lyrics: String { rows.filter { !$0.rest }.map(\.lyric).joined() }

    /// While a duration or note name is being edited, the timeline may not parse.
    /// Keep the hand-edited notes and rest positions even for an incomplete line.
    public mutating func assignLyricsKeepingNotes(_ text: String) {
        guard rows.contains(where: { !$0.rest }) else {
            updateLyrics(text.filter { $0 == "-" || (!$0.isWhitespace && !$0.isPunctuation) })
            draftLyrics = text
            return
        }
        draftLyrics = text
        var letters = text.filter { $0 == "-" || (!$0.isWhitespace && !$0.isPunctuation) }.makeIterator()
        for i in rows.indices where !rows[i].rest {
            let value = letters.next().map { String($0) } ?? ""
            if rows[i].lyric != value {
                rows[i].lyric = value
                rows[i].pinyin = ""
                rows[i].phonemes = nil
                rows[i].vowel = nil
            }
        }
    }

    public mutating func updateLyrics(_ text: String) {
        draftLyrics = nil
        var characters = text.makeIterator(), next: [Row] = []
        for var row in rows {
            if row.rest { next.append(row); continue }
            guard let c = characters.next() else { continue }
            if row.lyric != String(c) { row.lyric = String(c); row.pinyin = ""; row.phonemes = nil; row.vowel = nil }
            next.append(row)
        }
        var tail = next.endIndex
        while tail > 0 && next[tail - 1].rest { tail -= 1 }
        let padding = Array(next[tail...])
        next.removeSubrange(tail...)
        while let c = characters.next() { next.append(Row(lyric: String(c))) }
        rows = next + padding
    }

    public static func key(_ raw: String) -> String {
        var s = ""
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .decomposedStringWithCanonicalMapping.unicodeScalars {
            if ![0x0304, 0x0301, 0x030c, 0x0300].contains(Int(scalar.value)) { s.unicodeScalars.append(scalar) }
        }
        s = s.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "ü", with: "v")
        if let tone = s.last, "12345".contains(tone) { s.removeLast() }
        return s
    }

    public static func midi(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()[...]
        guard !s.isEmpty, s.utf8.count <= 8 else { return nil }
        if let value = Int(s) { return (0...127).contains(value) ? value : nil }
        let notes: [Character: Int] = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
        guard var value = notes[s.removeFirst()] else { return nil }
        if s.first == "#" || s.first == "♯" { value += 1; s.removeFirst() }
        else if s.first == "b" || s.first == "♭" { value -= 1; s.removeFirst() }
        guard let octave = Int(s), (-1...9).contains(octave) else { return nil }
        value += (octave + 1) * 12
        return (0...127).contains(value) ? value : nil
    }

    public static func ticks(_ raw: String) -> Int64? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let whole = Int64(parts[0]), whole <= 600 else { return nil }
        let decimal = parts.count == 2 ? String(parts[1]) : ""
        guard decimal.count <= 6, let fraction = Int64(decimal + String(repeating: "0", count: 6-decimal.count)) else { return nil }
        let us = whole * 1_000_000 + fraction
        return us > 0 ? us : nil
    }
}
