import Foundation

/// Immutable transport snapshots are kept as MelodyGrid. Coordinates here are in microseconds.
public struct MelodyTimeline: Sendable, Equatable {
    public enum Issue: Error { case invalid }
    public struct Note: Sendable, Equatable {
        public fileprivate(set) var start, length: Int64
        public fileprivate(set) var midi: Int
        public fileprivate(set) var row: MelodyGrid.Row
        public var end: Int64 { start + length }
    }
    private static let limit: Int64 = 600_000_000
    public private(set) var notes: [Note] = []
    public private(set) var bpm: Int
    public private(set) var lyrics: String
    private var tail: Int64 = 0
    // Preserve articulation on a lyrics-only edit. A gap can contain several distinct pauses.
    private struct Gap: Sendable, Equatable {
        var end: Int64
        var rows: [MelodyGrid.Row]
    }
    private var rests: [Int64: Gap] = [:]
    public var leadingPadding: Int64 { notes.first?.start == 0 ? 500_000 : 0 }

    public init(_ grid: MelodyGrid) throws {
        bpm = grid.bpm ?? 120
        lyrics = grid.draftLyrics ?? grid.lyrics
        guard Self.tempoRange.contains(bpm), grid.rows.count <= 4096 else { throw Issue.invalid }
        var t: Int64 = 0
        for row in grid.rows {
            guard let n = MelodyGrid.ticks(row.seconds), n <= Self.limit - t else { throw Issue.invalid }
            if row.rest {
                let start = notes.last?.end ?? 0
                rests[start, default: Gap(end: t, rows: [])].rows.append(row)
                rests[start]?.end = t + n
                guard row.lyric.isEmpty, row.pitch.isEmpty, row.pinyin.isEmpty, row.phonemes == nil, row.vowel == nil else { throw Issue.invalid }
            } else {
                guard let p = MelodyGrid.midi(row.pitch) else { throw Issue.invalid }
                notes.append(Note(start: t, length: n, midi: p, row: row))
            }
            t += n
        }
        tail = t - (notes.last?.end ?? 0)
    }
    public static let tempoRange = 1...999
    public var quarter: Int64 { Int64((15_000_000.0 / Double(bpm)).rounded()) }
    public var duration: Int64 {
        guard let last = notes.last else { return tail }
        return last.end + (tail == 0 ? 500_000 : tail) + leadingPadding
    }
    private var letters: [Character] {
        Array(lyrics.filter { $0 == "-" || (!$0.isWhitespace && !$0.isPunctuation) })
    }
    public var delta: Int { letters.count - notes.count }
    public var canRun: Bool {
        let chars = letters
        guard !notes.isEmpty, chars.count == notes.count, duration <= Self.limit else { return false }
        var end: Int64 = 0
        for (i, n) in notes.enumerated() {
            let r = n.row
            guard r.lyric == String(chars[i]) else { return false }
            if r.tie {
                guard i > 0, n.start == end, r.pinyin.isEmpty, r.phonemes == nil, r.vowel == nil else { return false }
            } else {
                if r.phonemes != nil || r.vowel != nil {
                    guard let phones = r.phonemes, let anchor = r.vowel, phones.indices.contains(anchor),
                          !phones.contains(where: { $0.isEmpty }), r.lyric.count == 1,
                          r.lyric.unicodeScalars.first?.properties.isIdeographic == true else { return false }
                    end = n.end
                    continue
                }
                let key = MelodyGrid.key(r.reading)
                guard r.lyric.unicodeScalars.first?.properties.isIdeographic == true, !key.isEmpty,
                      key.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
            }
            end = n.end
        }
        return grid.rows.count + (notes[0].start == 0 ? 1 : 0) + (tail == 0 ? 1 : 0) <= 4096
    }

    public mutating func setLyrics(_ text: String) {
        lyrics = text
        let chars = letters
        for i in notes.indices {
            let s = i < chars.count ? String(chars[i]) : ""
            if notes[i].row.lyric != s {
                notes[i].row.lyric = s
                notes[i].row.pinyin = ""
                notes[i].row.phonemes = nil
                notes[i].row.vowel = nil
            }
        }
    }

    public mutating func setPinyin(_ text: String, at i: Int) {
        guard notes.indices.contains(i), !notes[i].row.tie, !notes[i].row.lyric.isEmpty else { return }
        notes[i].row.pinyin = text
        notes[i].row.phonemes = nil
        notes[i].row.vowel = nil
    }
    public mutating func setPronunciation(_ phones: [String]?, vowel: Int?, at i: Int) {
        guard notes.indices.contains(i), !notes[i].row.tie, !notes[i].row.lyric.isEmpty else { return }
        notes[i].row.phonemes = phones
        notes[i].row.vowel = vowel
    }
    private func snapped(_ t: Int64, _ snap: Bool) -> Int64 {
        let v = min(Self.limit, max(0, t))
        return snap ? (v + quarter / 2) / quarter * quarter : v
    }
    // A note placed with Option can be shorter or earlier than the first grid step.
    // Snapping a leftward edit must never make it longer or move it to the right.
    private func adjusted(_ requested: Int64, from current: Int64, snap: Bool) -> Int64 {
        let target = max(snap ? quarter : 1, snapped(requested, snap))
        if requested == current { return current }
        return requested < current ? min(current, target) : max(current, target)
    }
    private func right(_ i: Int) -> Int64 {
        i + 1 < notes.count ? notes[i + 1].start : Self.limit - tail
    }
    // The renderer pads a phrase that starts on a note. Editing its first
    // onset turns this implicit space into an explicit gap, without shifting the rest.
    public mutating func moveOnAxis(_ i: Int, to t: Int64, midi: Int, snap: Bool = true) {
        guard notes.indices.contains(i), (0...127).contains(midi) else { return }
        let offset = leadingPadding
        let wanted = adjusted(t, from: notes[i].start + offset, snap: snap)
        if i == 0, offset > 0, wanted != offset, !materializeLead() { return }
        move(i, to: wanted - leadingPadding, midi: midi, snap: false)
    }
    public mutating func move(_ i: Int, to t: Int64, midi: Int, snap: Bool = true) {
        guard notes.indices.contains(i), (0...127).contains(midi) else { return }
        let left = i == 0 ? 0 : notes[i - 1].end
        let start = min(right(i) - notes[i].length, max(left, snapped(t, snap)))
        notes[i].start = start
        if notes[i].midi != midi {
            notes[i].midi = midi
            notes[i].row.pitch = String(midi)
        }
    }
    public mutating func resize(_ i: Int, length: Int64, snap: Bool = true) {
        guard notes.indices.contains(i) else { return }
        let wanted = adjusted(length, from: notes[i].length, snap: snap)
        notes[i].length = min(right(i) - notes[i].start, wanted)
    }
    private mutating func materializeLead() -> Bool {
        let offset = leadingPadding
        if offset > 0 {
            guard let last = notes.last, last.end + tail + offset <= Self.limit else { return false }
            for j in notes.indices { notes[j].start += offset }
            rests = Dictionary(uniqueKeysWithValues: rests.map { start, value in
                (start + offset, Gap(end: value.end + offset, rows: value.rows))
            })
        }
        return true
    }
    public mutating func insertOnAxis(at t: Int64, midi: Int, snap: Bool = true) {
        let x = snapped(t, snap)
        // Zero introduces an implicit lead and would move every existing note.
        guard notes.isEmpty || x > 0 else { return }
        var candidate = self
        if x < leadingPadding, !candidate.materializeLead() { return }
        candidate.insert(at: x - candidate.leadingPadding, midi: midi, snap: false)
        if candidate.notes.count > notes.count { self = candidate }
    }
    public mutating func insert(at t: Int64, midi: Int, snap: Bool = true) {
        guard (0...127).contains(midi), notes.count < 4096 else { return }
        let x = snapped(t, snap)
        let i = notes.firstIndex { $0.start >= x } ?? notes.count
        let stop = i < notes.count ? notes[i].start : Self.limit - tail
        guard (x > 0 || notes.isEmpty), x < stop, i == 0 || notes[i - 1].end <= x else { return }
        notes.insert(Note(start: x, length: min(quarter * 4, stop - x),
                          midi: midi, row: .init(lyric: "", pitch: String(midi))), at: i)
        setLyrics(lyrics)
    }
    public mutating func remove(_ i: Int) {
        guard notes.indices.contains(i) else { return }
        if i == 0, notes.count > 1, !materializeLead() { return }
        notes.remove(at: i)
        setLyrics(lyrics)
    }
    public mutating func tempo(_ value: Int) throws {
        guard Self.tempoRange.contains(value) else { throw Issue.invalid }
        let old = Int64(bpm), new = Int64(value)
        func scaled(_ t: Int64) -> Int64 { (t * old + new / 2) / new }
        var next = self
        next.bpm = value
        for (i,n) in notes.enumerated() {
            let x = scaled(n.start), y = scaled(n.end)
            guard y > x, y <= Self.limit else { throw Issue.invalid }
            next.notes[i].start = x
            next.notes[i].length = y - x
        }
        next.rests.removeAll()
        for (start, gap) in rests {
            guard gap.end <= Self.limit else { throw Issue.invalid }
            var pos = start
            var rows: [MelodyGrid.Row] = []
            for var row in gap.rows {
                guard let n = MelodyGrid.ticks(row.seconds) else { throw Issue.invalid }
                let count = scaled(pos + n) - scaled(pos)
                guard count > 0 else { throw Issue.invalid }
                if count != n { row.seconds = Self.seconds(count) }
                rows.append(row)
                pos += n
            }
            guard next.rests.updateValue(Gap(end: scaled(pos), rows: rows), forKey: scaled(start)) == nil
            else { throw Issue.invalid }
        }
        next.tail = scaled((notes.last?.end ?? 0) + tail) - (next.notes.last?.end ?? 0)
        guard next.duration <= Self.limit else { throw Issue.invalid }
        self = next
    }
    private static func seconds(_ t: Int64) -> String {
            "\(t / 1_000_000)." + String(1_000_000 + t % 1_000_000).dropFirst()
    }
    public var grid: MelodyGrid {
        var rows: [MelodyGrid.Row] = []
        var end: Int64 = 0
        func rest(_ t: Int64) {
            if let original = rests[end], original.end == end + t {
                rows.append(contentsOf: original.rows)
            } else if t > 0 {
                var r = MelodyGrid.Row.pause
                r.seconds = Self.seconds(t)
                rows.append(r)
            }
        }
        for n in notes {
            rest(n.start - end)
            var row = n.row
            if MelodyGrid.ticks(row.seconds) != n.length { row.seconds = Self.seconds(n.length) }
            rows.append(row)
            end = n.end
        }
        rest(tail)
        var result = MelodyGrid(rows: rows)
        result.bpm = bpm
        result.draftLyrics = lyrics == result.lyrics ? nil : lyrics
        return result
    }
}
