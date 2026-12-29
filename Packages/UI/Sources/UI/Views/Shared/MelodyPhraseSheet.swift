import AVFAudio
import AppKit
import DInference
import DWorkbench
import SwiftUI

/// All writes go through the field binding that opened this sheet. A stale editor
/// must not apply an old drag, undo or render completion to another draft.
struct MelodyPhraseSheet: View {
    @Binding var source: String
    let language: UILanguageStore?
    @State private var cursor: Int?
    @State private var preview: AVAudioPlayer?
    @State private var rendering: Task<Void, Never>?
    @State private var failure = false
    @State private var before = [String]()
    @State private var after = [String]()
    @State private var authored: String?
    @State private var dragBase: MelodyTimeline?
    @State private var ghost: MelodyTimeline?
    @State private var sizing = false
    @FocusState private var keyboard: Bool

    private let dy: CGFloat = 34
    private let dx: CGFloat = 180
    private let labels = ["C","C♯","D","D♯","E","F","F♯","G","G♯","A","A♯","B"]

    private func title(_ key: String) -> String { workflowText(language, key) }
    private var current: MelodyTimeline? {
        try? MelodyTimeline(JSONDecoder().decode(MelodyGrid.self, from: Data(source.utf8)))
    }
    private func stop() {
        rendering?.cancel()
        rendering = nil
        preview?.stop()
        preview = nil
    }
    private func play(_ melody: MelodyTimeline) {
        if rendering != nil { stop(); return }
        failure = false
        let notes: [WorkflowNoteEvent] = melody.notes.enumerated().map { i, n in
            .init(id: String(i), pitch: n.midi, start: Double(n.start + melody.leadingPadding) / 1e6,
                  end: Double(n.end + melody.leadingPadding) / 1e6, velocity: 0.65)
        }
        let sequence = WorkflowNoteSequence(clock: .seconds, notes: notes, duration: Double(melody.duration) / 1e6)
        rendering = Task {
            defer { if !Task.isCancelled { stop() } }
            do {
                let task = Task.detached { try WorkflowMusicPrograms.render(sequence: sequence) }
                let data = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                preview = player
                if !player.play() { failure = true; return }
                while player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
            } catch { if !Task.isCancelled { failure = true } }
        }
    }
    private func change(_ mutation: (inout MelodyTimeline) -> Void) {
        guard var t = current else { return }
        let previous = t
        mutation(&t)
        guard t != previous, t.grid.rows.count <= 4096 else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(t.grid) else { return }
        before.append(source)
        after.removeAll()
        write(String(decoding: bytes, as: UTF8.self))
    }
    private func write(_ text: String) {
        stop()
        authored = text
        source = text
    }
    private func undo(_ redo: Bool) {
        if redo, let next = after.popLast() { before.append(source); write(next) }
        if !redo, let previous = before.popLast() { after.append(source); write(previous) }
        cursor = nil
    }

    var body: some View {
        if let current {
            let selected = ghost ?? current
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                    HStack {
                        Button(title(rendering == nil ? "quick.audio.play" : "common.action.stopGeneration")) {
                            play(current)
                        }.disabled(current.notes.isEmpty)
                        Stepper(title("workflow.operation.d.music.align.field.bpm") + " \(current.bpm)",
                                value: Binding(get: { current.bpm }, set: { value in
                                    change { try? $0.tempo(value) }
                                }), in: MelodyTimeline.tempoRange)
                        Text(String(format: "%.2f ", Double(selected.duration) / 1e6) + title("melody.unit")).monospacedDigit()
                        Spacer()
                        Button(title("baseline02.library.undo")) { undo(false) }.disabled(before.isEmpty)
                        Button(title("baseline02.library.redo")) { undo(true) }.disabled(after.isEmpty)
                    }
                    if failure { Text(title("melody.previewFailed")) }
                    notes(current, selected)
                    TextField(title("quick.audio.lyrics"), text: Binding(get: { current.lyrics }, set: { text in
                        change { $0.setLyrics(text) }
                    }))
                    if current.delta != 0 {
                        Text(workflowText(language, current.delta > 0 ? "melody.extra" : "melody.missing",
                                          arguments: ["count": String(abs(current.delta))]))
                    } else if !current.canRun {
                        Text(title("melody.unreadable"))
                    } else { Text(title("melody.tie")) }
                    if let i = cursor, current.notes.indices.contains(i), !current.notes[i].row.tie {
                        advanced(i, current.notes[i].row)
                    }
                }.padding(WorkbenchDesign.Space.contentInset)
            }
            .onDisappear { stop() }
            .onChange(of: source) { _, updated in
                if updated != authored {
                    stop()
                    cursor = nil
                    before.removeAll()
                    after.removeAll()
                    dragBase = nil
                    ghost = nil
                }
            }
        } else { Text(title("melody.unreadable")) }
    }

    private func advanced(_ i: Int, _ row: MelodyGrid.Row) -> some View {
        DisclosureGroup(title("workflow.start.advanced")) {
            HStack {
                TextField(title("melody.pinyin"), text: Binding(get: { row.reading }, set: { s in
                    change { $0.setPinyin(s, at: i) }
                }))
                TextField(title("melody.phones"), text: Binding(get: { row.phonemes?.joined(separator: " ") ?? "" },
                    set: { text in
                        let values = text.components(separatedBy: " ")
                        change { $0.setPronunciation(text.isEmpty ? nil : values,
                                                     vowel: text.isEmpty ? nil : row.vowel, at: i) }
                    }))
                TextField(title("melody.vowel"), text: Binding(get: { row.vowel.map(String.init) ?? "" },
                    set: { text in
                        if text.isEmpty || Int(text) != nil {
                            change { $0.setPronunciation(row.phonemes, vowel: Int(text), at: i) }
                        }
                    }))
            }
        }
    }

    private func notes(_ original: MelodyTimeline, _ live: MelodyTimeline) -> some View {
        let top = min(127, max(71, (original.notes.map(\.midi).max() ?? 60) + 4))
        let low = max(0, min(55, (original.notes.map(\.midi).min() ?? 60) - 4))
        let width = max(720, CGFloat(original.duration) / 1e6 * dx + 240)
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0...(top - low), id: \.self) { j in
                        let pitch = top - j
                        HStack {
                            Text(labels[pitch % 12] + String(pitch / 12 - 1)).font(.caption).frame(width: 40)
                            Divider().frame(height: dy)
                            Spacer()
                        }.frame(width: width, height: dy)
                         .overlay(alignment: .bottom) { Divider() }
                    }
                }.contentShape(Rectangle()).onTapGesture(count: 2) { location in
                    guard location.x >= 48 else { return }
                    let start = Int64((location.x - 48) * 1e6 / dx)
                    let pitch = top - Int(location.y / dy)
                    change { $0.insertOnAxis(at: start, midi: pitch, snap: !NSEvent.modifierFlags.contains(.option)) }
                    cursor = nil
                    keyboard = true
                }
                ForEach(original.notes.indices, id: \.self) { i in
                    if live.notes.indices.contains(i) {
                        block(live.notes[i], index: i, top: top, model: original, leadIn: live.leadingPadding)
                    }
                }
            }.coordinateSpace(name: "phrase-grid")
        }
        .frame(height: 355)
        .focusable().focused($keyboard).focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat]) { k in
            guard let i = cursor, original.notes.indices.contains(i) else { return .ignored }
            let n = original.notes[i]
            switch k.key {
            case .leftArrow, .rightArrow:
                let d = k.key == .leftArrow ? -original.quarter : original.quarter
                let snap = !k.modifiers.contains(.option)
                if k.modifiers.contains(.shift) {
                    change { $0.resize(i, length: n.length + d, snap: snap) }
                } else {
                    change { $0.moveOnAxis(i, to: n.start + original.leadingPadding + d, midi: n.midi, snap: snap) }
                }
            case .upArrow, .downArrow:
                let p = n.midi + (k.key == .upArrow ? 1 : -1)
                change { $0.move(i, to: n.start, midi: p, snap: false) }
            case .delete, .deleteForward:
                change { $0.remove(i) }
                cursor = nil
            default: return .ignored
            }
            return .handled
        }
    }

    private func block(_ n: MelodyTimeline.Note, index i: Int, top: Int, model: MelodyTimeline, leadIn: Int64) -> some View {
        let w = max(1, CGFloat(n.length) * dx / 1e6)
        let startX = 48 + CGFloat(n.start + leadIn) * dx / 1e6
        return VStack(spacing: 0) {
            Text(n.row.lyric)
            Text(n.row.reading).font(.caption2)
        }
        .frame(width: w, height: dy - 1).clipped()
        .background {
            if cursor == i { Color.clear.workbenchGlassPlate(in: Capsule()) }
            else { Capsule().fill(.primary.opacity(WorkbenchDesign.Ink.block)) }
        }
        .overlay(alignment: .trailing) { if w >= 18 { Capsule().frame(width: 2, height: 14).padding(.trailing, 6) } }
        .contentShape(Rectangle()).onTapGesture { cursor = i; keyboard = true }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("phrase-grid")).onChanged { drag in
            if dragBase == nil {
                sizing = drag.startLocation.x - (48 + CGFloat(model.notes[i].start + model.leadingPadding) * dx / 1e6) >= max(w * 0.55, w - 12)
                dragBase = model
                cursor = i
                keyboard = true
            }
            guard var t = dragBase, t.notes.indices.contains(i) else { return }
            let base = t.notes[i]
            let lead = t.leadingPadding
            let offset = Int64(drag.translation.width * 1e6 / dx)
            let snap = !NSEvent.modifierFlags.contains(.option)
            if sizing { t.resize(i, length: base.length + offset, snap: snap) }
            else {
                let pitch = min(127, max(0, base.midi - Int((drag.translation.height / dy).rounded())))
                if offset == 0 { t.move(i, to: base.start, midi: pitch, snap: false) }
                else { t.moveOnAxis(i, to: base.start + lead + offset, midi: pitch, snap: snap) }
            }
            ghost = t
        }.onEnded { _ in
            if let t = ghost, dragBase == current { change { $0 = t } }
            ghost = nil
            dragBase = nil
            sizing = false
        })
        .offset(x: startX, y: CGFloat(top - n.midi) * dy)
    }
}
