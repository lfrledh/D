import DInference
import Foundation

extension DeclaredModel {
    /// Flatten source links only in the execution copy. Preserve a deliberate manual reading
    /// if (and only if) the same character is still at that position.
    static func applyScore(_ node: inout WorkflowNode, melody: WorkflowNoteSequence?, lyrics: String?) throws {
        let bad = DIssue(code: "melody.unreadable")
        guard let raw = node.parameters["notes"]?.string else { throw bad }
        var grid = try JSONDecoder().decode(MelodyGrid.self, from: Data(raw.utf8))
        let old = grid.rows.filter { !$0.rest }
        let line = lyrics ?? grid.draftLyrics ?? grid.lyrics
        if let melody {
            try melody.validate()
            guard melody.clock == .seconds, !melody.notes.isEmpty, melody.duration <= 600 else { throw bad }
            var rows = [MelodyGrid.Row](), cursor = 0, previous = 0.0
            func ticks(_ s: Double) -> Int { Int((s * 1_000_000).rounded()) }
            func seconds(_ n: Int) -> String { "\(n / 1_000_000)." + String(1_000_000 + n % 1_000_000).dropFirst() }
            func gap(_ n: Int) {
                if n > 0 { rows.append(.init(lyric: "", pitch: "", seconds: seconds(n), rest: true)) }
            }
            let sounding = melody.notes.filter { $0.velocity > 0 }
            guard !sounding.isEmpty else { throw bad }
            for (i, note) in sounding.sorted(by: { $0.start < $1.start }).enumerated() {
                guard note.start >= previous else { throw bad }
                let a = ticks(note.start), b = ticks(note.end)
                guard b > a else { throw bad }
                gap(a - cursor)
                var row = old.indices.contains(i) ? old[i] : .init(lyric: "")
                row.pitch = String(note.pitch)
                row.seconds = seconds(b - a)
                rows.append(row)
                cursor = b
                previous = note.end
            }
            gap(ticks(melody.duration) - cursor)
            grid.rows = rows
        }
        var timeline = try MelodyTimeline(grid)
        timeline.setLyrics(line)
        guard timeline.canRun else { throw bad }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        node.parameters["notes"] = .text(String(decoding: try encoder.encode(timeline.grid), as: UTF8.self))
    }
}
