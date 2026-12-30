import Testing
import Foundation
import DInference

@Test func melodyDraft() throws {
    var t = try MelodyTimeline(.init(rows: [
        .init(lyric: "行", pinyin: "hang"), .pause, .init(lyric: "云")]))
    t.setLyrics("行，云")
    #expect(t.grid.rows[0].pinyin == "hang")
    #expect(t.grid.rows[1].rest)
    #expect(t.canRun)
    t.setLyrics("行-")
    #expect(!t.canRun)
    t.setLyrics("行")
    #expect(t.delta == -1 && !t.canRun)
    t.setLyrics("行云水")
    let g = try JSONDecoder().decode(MelodyGrid.self, from: JSONEncoder().encode(t.grid))
    let u = try MelodyTimeline(g)
    #expect(u.delta == 1 && !u.canRun)
    #expect(u.lyrics == "行云水")
}

@Test func melodyKeepsTimingAcrossIncompleteEdit() throws {
    let old = MelodyGrid(rows: [.init(lyric: "雨"), .init(lyric: "后"),
                                .init(lyric: "晴", pitch: "A4", seconds: "1.25")])
    var t = try MelodyTimeline(old)
    t.setLyrics("雨后")
    let reopened = try JSONDecoder().decode(MelodyGrid.self, from: JSONEncoder().encode(t.grid))
    #expect(reopened.rows.count == 3)
    #expect(reopened.rows[2].pitch == "A4" && reopened.rows[2].seconds == "1.25")
    #expect(try !MelodyTimeline(reopened).canRun)
    t.setLyrics("雨后晴")
    t.setPronunciation(["q","ing"], vowel: 1, at: 2)
    #expect(t.canRun)
    t.setLyrics("雨后云")
    #expect(t.grid.rows[2].phonemes == nil && t.grid.rows[2].vowel == nil)
}

@Test(arguments: [true, false])
func melodyQuarterStepRespectsGridOverride(_ snap: Bool) throws {
    var timeline = try MelodyTimeline(.init(rows: [.init(lyric: "云"), .pause, .init(lyric: "光")]))
    timeline.move(0, to: 130_000, midi: 69, snap: false)
    timeline.resize(0, length: 130_000, snap: false)
    let note = timeline.notes[0], step = timeline.quarter
    timeline.moveOnAxis(0, to: note.start + timeline.leadingPadding + step, midi: note.midi, snap: snap)
    timeline.resize(0, length: note.length + step, snap: snap)
    let expected: Int64 = snap ? 250_000 : 255_000
    #expect(timeline.notes[0].start == expected)
    #expect(timeline.notes[0].length == expected)
    let reopened = try MelodyTimeline(timeline.grid)
    #expect(reopened.notes[0].start == expected)
    #expect(reopened.notes[0].length == expected)
}

@Test func melodyGridNeverReversesAnOffGridAdjustment() throws {
    var t = try MelodyTimeline(.init(rows: [.init(lyric: "云"), .pause, .init(lyric: "光")]))
    t.moveOnAxis(0, to: 50_000, midi: 60, snap: false)
    t.resize(0, length: 50_000, snap: false)
    let note = t.notes[0], step = t.quarter
    #expect(note.start == 50_000 && note.length == 50_000 && step == 125_000)
    t.moveOnAxis(0, to: note.start - step, midi: 61)
    t.resize(0, length: note.length - step)
    let saved = try JSONEncoder().encode(t.grid)
    var reopened = try MelodyTimeline(JSONDecoder().decode(MelodyGrid.self, from: saved))
    #expect(reopened.notes[0].start == 50_000)
    #expect(reopened.notes[0].length == 50_000)
    #expect(reopened.notes[0].midi == 61)
    #expect(reopened.notes[1].start == t.notes[1].start)
    reopened.moveOnAxis(0, to: note.start + step, midi: 61)
    reopened.resize(0, length: note.length + step)
    #expect(reopened.notes[0].start == 125_000)
    #expect(reopened.notes[0].length == 125_000)
}

@Test func melodyMovement() throws {
    var t = try MelodyTimeline(.init(rows: [.init(lyric: "云"), .pause, .init(lyric: "光")]))
    #expect(t.quarter == 125000)
    #expect(t.duration == 2500000)
    t.move(0, to: 130000, midi: 69)
    #expect(t.notes.first?.start == 125000)
    t.move(0, to: 130000, midi: 69, snap: false)
    #expect(t.notes.first?.start == 130000)
    t.resize(0, length: 2000000)
    #expect(t.notes.first?.end == t.notes.last?.start)
    t.setLyrics("云-")
    #expect(t.canRun)
    t.move(1, to: 0, midi: 61)
    #expect(t.notes.last?.start == 1000000)
    let saved = t
    #expect(throws: MelodyTimeline.Issue.self) { try t.tempo(0) }
    #expect(t == saved)
    try t.tempo(60)
    #expect(t.notes[1].start == 2000000)
    t.insert(at: 1600000, midi: 61)
    #expect(t.notes.count == 2)
    t.insert(at: 3000000, midi: 70)
    #expect(t.notes.count == 3 && t.delta == -1)
    t.remove(2)
    #expect(t.canRun)
}

@Test func melodyDraftIncompleteDurationPreservesTail() throws {
    var draft = MelodyGrid(rows: [
        .init(lyric: "行", pitch: "G4", seconds: "", pinyin: "hang"), .pause,
        .init(lyric: "云", pitch: "F4"), .init(lyric: "水", pitch: "D4", seconds: "1.5", pinyin: "shui")])
    draft.assignLyricsKeepingNotes("行，云")
    let old = try JSONDecoder().decode(MelodyGrid.self, from: JSONEncoder().encode(draft))
    #expect(old.rows.count == 4 && old.rows[1].rest)
    #expect(old.rows[0].seconds.isEmpty && old.rows[0].pinyin == "hang")
    #expect(old.rows[3].pitch == "D4" && old.rows[3].seconds == "1.5")
    #expect(old.rows[3].lyric.isEmpty && old.rows[3].pinyin.isEmpty)
    draft.rows[0].seconds = "0.75"
    #expect(try MelodyTimeline(draft).delta == -1)
    draft.assignLyricsKeepingNotes("")
    #expect(try MelodyTimeline(draft).delta == -3)
}

@Test func melodyEmptyGridKeepsTextNotPunctuation() throws {
    var grid = MelodyGrid(rows: [.pause])
    grid.assignLyricsKeepingNotes(" 春， 风。")
    #expect(grid.lyrics == "春风")
    #expect(grid.draftLyrics == " 春， 风。")
    var t = try MelodyTimeline(grid)
    #expect(t.delta == 0)
    #expect(throws: MelodyTimeline.Issue.self) { try t.tempo(1000) }
    grid.bpm = 1000
    #expect(throws: MelodyTimeline.Issue.self) { try MelodyTimeline(grid) }
}

@Test func melodyPausesSurviveLyricsAndPronunciationEdits() throws {
    let note = MelodyGrid.Row(lyric: "风")
    var gap = MelodyGrid.Row.pause
    gap.seconds = "0.123"
    let old = MelodyGrid(rows: [note, gap, .pause, note, .pause, gap])
    var t = try MelodyTimeline(old)
    #expect(t.leadingPadding == 500_000)
    t.setLyrics("风雨")
    t.setPinyin("feng", at: 0)
    #expect(t.grid.rows.count == 6)
    #expect(t.grid.rows.filter(\.rest) == [gap, .pause, .pause, gap])
    t.move(1, to: 1_100_000, midi: 64, snap: false)
    #expect(t.grid.rows[1].seconds == "0.600000")
    let prefixed = try MelodyTimeline(.init(rows: [.pause, gap, note]))
    #expect(prefixed.leadingPadding == 0)
    #expect(prefixed.grid.rows == [.pause, gap, note])
}

@Test func melodyFirstDragPreservesPlaybackOriginAndTempoScalesPauses() throws {
    let n = MelodyGrid.Row(lyric: "风")
    var t = try MelodyTimeline(.init(rows: [n, .pause, .pause, n]))
    let other = t.leadingPadding + t.notes[1].start
    t.moveOnAxis(0, to: 625_000, midi: 63)
    #expect(t.notes.first?.start == 625_000)
    #expect(t.notes[1].start + t.leadingPadding == other)
    var scaled = try MelodyTimeline(.init(rows: [n, .pause, .pause, n, .pause, .pause]))
    try scaled.tempo(60)
    #expect(scaled.grid.rows.filter(\.rest).map(\.seconds) == Array(repeating: "1.000000", count: 4))
    #expect(try MelodyTimeline(scaled.grid).notes[1].start == 3_000_000)
}

@Test func melodyEditsRetainDownstreamPlaybackTimes() throws {
    func reopen(_ t: MelodyTimeline) throws -> MelodyTimeline {
        try MelodyTimeline(JSONDecoder().decode(MelodyGrid.self, from: JSONEncoder().encode(t.grid)))
    }
    var t = try MelodyTimeline(.init(rows: [.init(lyric: "春", pitch: "60", seconds: "0.5"),
                                            .init(lyric: "风", pitch: "61", seconds: "0.5")]))
    let expected = t.notes[1].start + t.leadingPadding
    #expect(expected == 1_000_000)
    t.remove(0)
    var next = try reopen(t)
    #expect(next.notes[0].start + next.leadingPadding == expected)
    let before = next
    next.insertOnAxis(at: 0, midi: 65)
    #expect(before == next)
    next.insertOnAxis(at: 250_000, midi: 65)
    next = try reopen(next)
    #expect(next.notes.count == 2)
    #expect(next.notes.last?.start == expected - next.leadingPadding)
}
