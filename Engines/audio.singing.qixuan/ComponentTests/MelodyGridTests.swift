import DInference
import Foundation
import XCTest
@testable import DAdapterSingingEngine

final class MelodyGridTests: XCTestCase {
    func testChangingLyricsPreservesInnerRestsAndDropsTrailingRests() {
        var grid = MelodyGrid(rows: [.init(lyric: "A"), .pause,
            .init(lyric: "B", pitch: "D4", seconds: "1.25"), .pause, .init(lyric: "C"), .pause])
        grid.updateLyrics("XY")
        XCTAssertEqual(grid.rows.map(\.rest), [false, true, false])
        XCTAssertEqual(grid.rows.last?.pitch, "D4")
        XCTAssertEqual(grid.rows.last?.seconds, "1.25")
        grid.updateLyrics("XYZ")
        XCTAssertEqual(grid.rows.map(\.rest), [false, true, false, false])
        grid.updateLyrics("")
        XCTAssertTrue(grid.rows.isEmpty)
    }

    func testEditMaintainsExistingNotesAndResetsStaleReadings() throws {
        var grid = MelodyGrid(rows: [.init(lyric: "潮", pitch: "D4", seconds: "1.125", pinyin: "chao"), .pause,
                                     .init(lyric: "云", pitch: "66", seconds: "1", pinyin: "yun")])
        grid.updateLyrics("春云好")
        XCTAssertEqual(grid.lyrics, "春云好")
        XCTAssertEqual(grid.rows.map(\.pitch), ["D4", "", "66", "C4"])
        XCTAssertEqual(grid.rows.map(\.seconds), ["1.125", "0.5", "1", "0.5"])
        XCTAssertEqual(grid.rows.map(\.pinyin), ["", "", "yun", ""])
        XCTAssertEqual(grid.rows[0].reading, "chun")
        XCTAssertEqual(MelodyGrid.key("Lǚ"), "lv")
        XCTAssertEqual(MelodyGrid.key("nü3"), "nv")
        XCTAssertEqual(MelodyGrid.midi("C4"), 60)
        XCTAssertEqual(MelodyGrid.midi("A#4"), 70)
        XCTAssertEqual(MelodyGrid.midi("70"), 70)
        XCTAssertNil(MelodyGrid.midi("128"))
        XCTAssertNil(MelodyGrid.midi("C90"))
        XCTAssertNil(MelodyGrid.ticks("0.0"))
        XCTAssertNil(MelodyGrid.ticks("1.0000001"))
        XCTAssertEqual(MelodyGrid.ticks("0.125"), 125_000)
        XCTAssertEqual(try JSONDecoder().decode(MelodyGrid.self, from: JSONEncoder().encode(grid)), grid)
    }

    func testInstalledDictionaryFromIsolatedMaterials() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["D_TEST_SCORE_BANK"], let profile = environment["D_TEST_SCORE_MANIFEST"],
              let vocoder = environment["D_TEST_SCORE_COMPONENT"] else {
            throw XCTSkip("Requires the pinned voice files")
        }
        let url = URL(fileURLWithPath: directory)
        let profileURL = URL(fileURLWithPath: profile)
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as? [String: Any]
        let pin = try XCTUnwrap(file?["bankArchiveSHA256"] as? String)
        let bank = ModelReference(directory: url, revision: pin)
        let decoder = ModelReference(directory: URL(fileURLWithPath: vocoder),
                                     revision: SingingBackendConfiguration.vocoderRevision)
        let config = SingingBackendConfiguration(pythonExecutable: url, providerScript: url, vendorDirectory: url,
            profileManifest: profileURL, artifactDirectory: url)
        let profileID = (profileURL.lastPathComponent.contains("mps")
                         ? SingingBackendConfiguration.mpsProfileID : SingingBackendConfiguration.profileID)
        let dictionary = try MandarinLexicon(bank: bank, configuration: config, profileID: profileID)
        XCTAssertEqual(dictionary.entries.count, 601)
        let id = UUID()
        var grid = MelodyGrid(rows: [.init(lyric: "啦", seconds: "1"), .init(lyric: "-", pitch: "D4"), .pause,
            .init(lyric: "呀", pitch: "E4", seconds: "1.5"), .init(lyric: "啦", pitch: "G4", seconds: "1.5")])
        let job = try dictionary.freeze(grid, id: id, bank: bank, vocoder: decoder, budget: nil)
        XCTAssertEqual(job.score.phrase.durationTicks, 6_000_000)
        XCTAssertEqual(job.score.phrase.notes.count, 7)
        XCTAssertEqual(job.score.phrase.lyricUnits[1].noteIDs.count, 2)
        XCTAssertEqual(job.score.pronunciations.units[3].phonemes, ["zh/y", "zh/ia"])
        XCTAssertEqual(job.score.vowelIndices[3], 1)
        grid.updateLyrics("春风吹过山间小路")
        XCTAssertTrue(grid.rows[2].rest)
        var invalid = grid
        invalid.rows[2].pitch = "F4"
        XCTAssertThrowsError(try dictionary.freeze(invalid, id: id, bank: bank, vocoder: decoder, budget: nil))
        grid.rows[3].pitch = "F4"
        let second = try dictionary.freeze(grid, id: id, bank: bank, vocoder: decoder, budget: nil)
        XCTAssertEqual(second.score.phrase.lyricUnits.map(\.text).joined(), "春风吹过山间小路")
        grid.rows[0].pinyin = "bad"
        XCTAssertThrowsError(try dictionary.freeze(grid, id: id, bank: bank, vocoder: decoder, budget: nil))
        grid.rows[0] = .init(lyric: "-")
        XCTAssertThrowsError(try dictionary.freeze(grid, id: id, bank: bank, vocoder: decoder, budget: nil))
    }
}
