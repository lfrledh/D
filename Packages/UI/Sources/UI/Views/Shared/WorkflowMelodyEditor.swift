import Foundation
import DInference
import SwiftUI

struct WorkflowMelodyEditor: View {
    @Binding var source: String
    @State private var open = false
    let language: UILanguageStore?
    @FocusState private var editingLyrics: Bool
    @State private var startingScore: MelodyGrid?
    @State private var lastEdit: String?
    private var value: MelodyGrid? {
        try? JSONDecoder().decode(MelodyGrid.self, from: Data(source.utf8))
    }

    @discardableResult private func write(_ change: (inout MelodyGrid) -> Void) -> String? {
        guard var grid = value else { return nil }
        change(&grid)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let result = try? encoder.encode(grid) else { return nil }
        let next = String(decoding: result, as: UTF8.self)
        source = next
        return next
    }

    private func field(_ index: Int, _ key: WritableKeyPath<MelodyGrid.Row, String>) -> Binding<String> {
        Binding(get: {
            guard let grid = value, grid.rows.indices.contains(index) else { return "" }
            let row = grid.rows[index]
            return key == \.pinyin ? row.reading : row[keyPath: key]
        }, set: { text in
            write { grid in
                guard grid.rows.indices.contains(index) else { return }
                grid.rows[index][keyPath: key] = text
                if key == \.pinyin {
                    grid.rows[index].phonemes = nil
                    grid.rows[index].vowel = nil
                }
            }
        })
    }

    var body: some View {
        if let grid = value {
            VStack(alignment: .leading) {
                Button(workflowText(language, "melody.edit")) { open = true }
                    .accessibilityIdentifier("melody-editor")
                    .workbenchSheet(isPresented: $open, title: workflowText(language, "melody.edit"), size: .browse) {
                        MelodyPhraseSheet(source: $source, language: language)
                    }
                TextField(workflowText(language, "quick.audio.lyrics"),
                    text: Binding(get: { value?.draftLyrics ?? value?.lyrics ?? "" }, set: { text in
                        if startingScore == nil || lastEdit != source { startingScore = value }
                        lastEdit = write { grid in
                            grid = startingScore ?? grid
                            grid.assignLyricsKeepingNotes(text)
                        }
                    }))
                    .focused($editingLyrics)
                    .onChange(of: editingLyrics) { _, _ in startingScore = nil; lastEdit = nil }
                    .accessibilityIdentifier("melody-lyrics")
                Text(workflowText(language, "melody.tie")).font(.caption).foregroundStyle(.secondary)
                pause(0)
                ForEach(grid.rows.indices, id: \.self) { index in
                    item(index, row: grid.rows[index])
                }
            }
        } else {
            Text(workflowText(language, "melody.unreadable"))
        }
    }

    private func pause(_ index: Int) -> some View {
        Button {
            write { if $0.rows.count >= index { $0.rows.insert(.pause, at: index) } }
        } label: {
            Label(workflowText(language, "melody.pause"), systemImage: "plus")
                .lineLimit(1).fixedSize()
        }
    }

    @ViewBuilder private func pitchFields(_ index: Int) -> some View {
        let pitch = field(index, \.pitch)
        TextField(workflowText(language, "workflow.kind.pitch"), text: pitch)
        Menu(workflowText(language, "workflow.kind.pitch")) {
            ForEach(-1...9, id: \.self) { octave in
                Menu("C" + String(octave)) {
                    ForEach(["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"], id: \.self) { name in
                        let note = name + String(octave)
                        if MelodyGrid.midi(note) != nil { Button(note) { pitch.wrappedValue = note } }
                    }
                }
            }
        }
    }

    private func item(_ index: Int, row: MelodyGrid.Row) -> some View {
        VStack(alignment: .leading) {
            HStack {
                if row.rest {
                    Text(workflowText(language, "melody.rest"))
                    Button {
                        write { if $0.rows.indices.contains(index), $0.rows[index].rest { $0.rows.remove(at: index) } }
                    } label: {
                        Image(systemName: "minus.circle")
                    }.accessibilityLabel(workflowText(language, "melody.removeRest"))
                } else {
                    Text(row.lyric)
                    if !row.tie {
                        TextField(workflowText(language, "melody.pinyin"), text: field(index, \.pinyin))
                    }
                }
                TextField(workflowText(language, "melody.seconds"), text: field(index, \.seconds))
                    .accessibilityLabel(workflowText(language, "melody.seconds"))
                Text(workflowText(language, "melody.unit"))
            }
            if !row.rest {
                ViewThatFits(in: .horizontal) {
                    HStack { pitchFields(index); pause(index + 1) }
                    VStack(alignment: .leading) { HStack { pitchFields(index) }; pause(index + 1) }
                }
            }
        }
        .accessibilityIdentifier("melody-row-\(index)")
    }
}
