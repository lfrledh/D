import Foundation
import DInference

enum ScoreIssue: Error { case reading(Int), invalid(Int), dictionary }

struct MandarinLexicon {
    let profileID: String
    let profile: SingingModelInventory.Profile
    let revision: String
    private let initialsAndFinals: Set<String>
    private let vowelSymbols: Set<String>
    let entries: [String: ([String], Int)]
    init(bank: ModelReference, configuration: SingingBackendConfiguration, profileID: String) throws {
        guard let deployment = SingingBackendConfiguration.profile(for: profileID) else { throw ScoreIssue.dictionary }
        let (ps, bytes) = try SingingSealedFile.captureData(configuration.profileManifest,
            label: "Singing profile", maximumBytes: 2 * 1024 * 1024, cancellable: true)
        guard ps.sha256 == deployment.profileSHA256 else { throw ScoreIssue.dictionary }
        let p = try SingingModelInventory.parseProfile(bytes, deployment: deployment)
        guard bank.revision == p.bankArchiveSHA256,
              let f = p.bankFiles.first(where: { $0.path == "dsdur/dsdict-zh.yaml" }) else { throw ScoreIssue.dictionary }
        let (file, data) = try SingingSealedFile.captureData(bank.directory.appendingPathComponent(f.path),
            label: "Mandarin dictionary", maximumBytes: f.byteCount, cancellable: true)
        guard file.sha256 == f.sha256, UInt64(data.count) == f.byteCount else { throw ScoreIssue.dictionary }
        self.profileID = profileID
        profile = p
        revision = f.sha256
        // Only parse the pinned dictionary's initial unprefixed Mandarin section.
        var inventory: [String: ([String], Int)] = [:], vowels = Set<String>()
        var symbol = "", name = "", phones: [String] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            if line.hasPrefix("- symbol: ") { symbol = String(line.dropFirst(10)) }
            else if line == "  type: vowel" { vowels.insert(symbol) }
            else if line.hasPrefix("- grapheme: ") {
                if !name.isEmpty && name != "AP" && name != "SP" {
                    let anchors = phones.indices.filter { vowels.contains(phones[$0]) }
                    guard anchors.count == 1, inventory[name] == nil,
                          phones.allSatisfy({ $0.hasPrefix("zh/") }) else { throw ScoreIssue.dictionary }
                    inventory[name] = (phones, anchors[0])
                }
                name = String(line.dropFirst(12))
                phones = []
                if name.contains("/") { break }
            } else if line.hasPrefix("  - ") { phones.append(String(line.dropFirst(4))) }
        }
        guard inventory.count == 601 else { throw ScoreIssue.dictionary }
        entries = inventory
        initialsAndFinals = Set(inventory.values.flatMap { $0.0 })
        vowelSymbols = vowels
    }

    func freeze(_ grid: MelodyGrid, id: UUID, bank: ModelReference, vocoder: ModelReference,
                budget: UInt64?) throws -> SingingJob {
        guard !grid.rows.isEmpty, grid.rows.count <= 4096 else { throw ScoreIssue.invalid(0) }
        if grid.draftLyrics != nil {
            guard (try? MelodyTimeline(grid).canRun) == true else { throw ScoreIssue.invalid(0) }
        }
        func key(_ index: Int) -> String {
            var bytes = id.uuid
            bytes.14 ^= UInt8(truncatingIfNeeded: index >> 8)
            bytes.15 ^= UInt8(truncatingIfNeeded: index)
            return UUID(uuid: bytes).uuidString.lowercased()
        }
        let pad = grid.rows[0].rest ? 0 : 1
        var rows = grid.rows
        if pad == 1 { rows.insert(.pause, at: 0) }
        if rows.last?.rest == false { rows.append(.pause) }
        guard rows.count <= 4096 else { throw ScoreIssue.invalid(grid.rows.count - 1) }
        var notes: [SingingNote] = [], lyrics: [SingingLyricUnit] = []
        var units: [SingingPronunciationUnit] = [], anchors: [Int?] = []
        var time: Int64 = 0, refs: [String] = [], text = ""
        func flush() {
            if let last = units.last, !refs.isEmpty { lyrics.append(.init(id: last.unitID, text: text, noteIDs: refs)) }
            refs = []
        }
        for (n, row) in rows.enumerated() {
            try Task.checkCancellation()
            let index = n - pad, pitch = row.rest ? nil : MelodyGrid.midi(row.pitch)
            guard let duration = MelodyGrid.ticks(row.seconds), duration <= 600_000_000 - time,
                  (row.rest ? (row.lyric.isEmpty && row.pinyin.isEmpty && row.pitch.isEmpty) : pitch != nil) else {
                throw ScoreIssue.invalid(max(0, index))
            }
            let note = key(n + 1)
            notes.append(.init(id: note, startTick: time, endTick: time + duration, midiPitch: pitch))
            time += duration
            if (row.rest || row.tie) && (row.phonemes != nil || row.vowel != nil) {
                throw ScoreIssue.invalid(index)
            }
            if row.tie {
                guard !text.isEmpty, row.pinyin.isEmpty else { throw ScoreIssue.invalid(index) }
                refs.append(note)
                continue
            }
            flush()
            refs.append(note)
            text = row.lyric
            let unitID = key(4097 + n)
            if row.rest {
                units.append(.init(unitID: unitID, phonemes: ["SP"]))
                anchors.append(nil)
            } else {
                guard row.lyric.count == 1, row.lyric.unicodeScalars.first?.properties.isIdeographic == true
                else { throw ScoreIssue.reading(index) }
                let phones: [String], anchor: Int
                if row.phonemes != nil || row.vowel != nil {
                    guard let selection = row.phonemes, let indexOfVowel = row.vowel,
                          selection.indices.contains(indexOfVowel), vowelSymbols.contains(selection[indexOfVowel]),
                          selection.allSatisfy(initialsAndFinals.contains)
                    else { throw ScoreIssue.invalid(index) }
                    (phones, anchor) = (selection, indexOfVowel)
                } else {
                    guard let hit = entries[MelodyGrid.key(row.reading)] else { throw ScoreIssue.reading(index) }
                    (phones, anchor) = hit
                }
                units.append(.init(unitID: unitID, phonemes: phones))
                anchors.append(anchor)
            }
        }
        flush()
        let phrase = SingingPhrase(id: key(0), revision: 1, language: "zh", durationTicks: time, notes: notes, lyricUnits: lyrics)
        let sounds = SingingPronunciations(phraseID: phrase.id, phraseRevision: phrase.revision, language: phrase.language,
            inventoryID: "dsdur/dsdict-zh.yaml", inventoryRevision: revision,
            symbols: Set(units.flatMap(\.phonemes) + ["SP"]).sorted(), silenceToken: "SP", units: units)
        let q = SingingUseQualification(bankArchiveSHA256: profile.bankArchiveSHA256, bankTermsSHA256: profile.bankTermsSHA256,
            vocoderRevision: profile.vocoderRevision, vocoderLicenseSHA256: profile.vocoderLicenseSHA256)
        let score = SingingRequest(profileID: profileID, phrase: phrase, pronunciations: sounds, vowelIndices: anchors,
                                   vocoder: vocoder, qualification: q)
        return try SingingJob.freeze(id: id, model: bank, score: score, memoryBudgetBytes: budget)
    }
}
