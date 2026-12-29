import DInference
import DMLXBackend
@testable import DAdapterSingingEngine
import Foundation
import Testing

@Suite("SING1 strict wire")
struct SingingWireTests {
    @Test("Old requests confirm both granted folders, never grant new ones", arguments: [false, true])
    func priorRecord(mps: Bool) throws {
        let job = makeSingingRequest(profileID: mps ? SingingBackendConfiguration.mpsProfileID : SingingBackendConfiguration.profileID)
        enum Input: Encodable { case singing(SingingRequest) }
        struct Record: Encodable {
            let id: UUID
            let input: Input
            let model: ModelReference
            let memoryBudgetBytes: UInt64?
        }
        let bytes = try JSONEncoder().encode(Record(id: job.id, input: .singing(job.score), model: job.model,
                                                   memoryBudgetBytes: job.memoryBudgetBytes))
        #expect(try SingingJob.readLegacy(bytes, bank: job.model, vocoder: job.score.vocoder) == job)
        let catalog = try SignedEngineIndex.catalog.get()
        let spec = try #require(catalog.models.first { $0.engine.id == SingingEngine.engineID && $0.allowsCommand })
        let root = URL(fileURLWithPath: "/nonexistent/score-command", isDirectory: true)
        let current = try SingingRequestWire.encode(job)
        let budget = try #require(job.memoryBudgetBytes)
        func open(_ legacy: Bool, _ limit: UInt64, _ component: URL) throws -> InferenceRequest {
            let command = DocumentCommand(model: job.model, component: component,
                executable: root.appendingPathComponent("python"), provider: root.appendingPathComponent("provider.py"),
                vendor: root, manifest: root.appendingPathComponent("manifest.json"), output: root,
                document: legacy ? bytes : current, legacy: legacy, budget: limit, timeout: 600)
            return try SingingEngine.openCommand(command, declaration: spec).1
        }
        for legacy in [false, true] {
            let request = try open(legacy, budget, job.score.vocoder.directory)
            #expect(request.id == job.id)
            #expect(request.model == job.model)
            #expect(request.memoryBudgetBytes == job.memoryBudgetBytes)
            guard case let .declared(call) = request.input else {
                Issue.record("Missing declared score request")
                continue
            }
            #expect(call.modelID == spec.id)
            #expect(call.task == .music)
            #expect(call.outputDirectory == root)
            #expect(call.parameters["device"] == .text(mps ? "MPS" : "CPU"))
            #expect(call.inputs["notes"] == [.text(String(decoding: current, as: UTF8.self))])
            #expect(try spec.checkedInvocation(call) == call)
        }
        #expect(throws: InferenceFailure.self) { try open(true, budget - 1, job.score.vocoder.directory) }
        #expect(throws: InferenceFailure.self) { try open(true, budget, root) }
        let text = String(decoding: bytes, as: UTF8.self)
        for replacement in [#""schemaVersion":1.0"#, #""schemaVersion":1e0"#, #""extra":1,"schemaVersion":1"#] {
            let malformed = text.replacingOccurrences(of: #""schemaVersion":1"#, with: replacement)
            #expect(text != malformed)
            #expect(throws: (any Error).self) {
                try SingingJob.readLegacy(Data(malformed.utf8), bank: job.model, vocoder: job.score.vocoder)
            }
        }
        #expect(throws: InferenceFailure.self) {
            try SingingJob.readLegacy(bytes, bank: job.score.vocoder, vocoder: job.model)
        }
    }

    @Test("Round trip preserves Unicode, UUID spelling, Int64, and explicit rests")
    func roundTrip() throws {
        let request = makeSingingRequest(revision: Int64.max)
        let encoded = try SingingRequestWire.encode(request)
        let decoded = try SingingRequestWire.decode(
            encoded, model: request.model, vocoder: request.score.vocoder,
            memoryBudgetBytes: request.memoryBudgetBytes)
        #expect(decoded == request)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(text.contains("e\\u0301") || text.contains("é"))
        #expect(text.contains("\"midiPitch\":null"))
        #expect(text.contains(String(Int64.max)))
    }

    @Test("MPS profile reuses schema 1 request wire without adding device parameters")
    func mpsProfileRoundTrip() throws {
        let request = makeSingingRequest(profileID: SingingBackendConfiguration.mpsProfileID)
        let encoded = try SingingRequestWire.encode(request)
        let decoded = try SingingRequestWire.decode(
            encoded, model: request.model, vocoder: request.score.vocoder,
            memoryBudgetBytes: request.memoryBudgetBytes)
        #expect(decoded == request)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(text.contains("\"schemaVersion\":1"))
        #expect(text.contains(SingingBackendConfiguration.mpsProfileID))
        #expect(!text.contains("vocoderDevice"))
        #expect(!text.contains("fallback"))
    }

    @Test("Lexical integer, duplicate, unknown, depth, and canonical run rules fail closed")
    func strictFailures() throws {
        let request = makeSingingRequest()
        let encoded = try SingingRequestWire.encode(request)
        let source = String(decoding: encoded, as: UTF8.self)
        let mutations = [
            source.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":true"),
            source.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":1.0"),
            source.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":1e0"),
            source.replacingOccurrences(of: "{", with: "{\"profileID\":\"duplicate\",", options: [], range: source.startIndex..<source.index(after: source.startIndex)),
            source.replacingOccurrences(of: "{", with: "{\"unknown\":0,", options: [], range: source.startIndex..<source.index(after: source.startIndex)),
            source.replacingOccurrences(of: request.id.uuidString.lowercased(), with: request.id.uuidString),
        ]
        for mutation in mutations {
            expectInvalidWire(Data(mutation.utf8), model: request.model, vocoder: request.score.vocoder)
        }
        let nested = String(repeating: "[", count: 33) + String(repeating: "]", count: 33)
        expectInvalidWire(Data(nested.utf8), model: request.model, vocoder: request.score.vocoder)
    }

    @Test("Missing midiPitch is not treated as an explicit null rest")
    func missingRestPitch() throws {
        let request = makeSingingRequest()
        let source = String(decoding: try SingingRequestWire.encode(request), as: UTF8.self)
        let missing = source.replacingOccurrences(of: "\"midiPitch\":null,", with: "")
        #expect(missing != source)
        expectInvalidWire(Data(missing.utf8), model: request.model, vocoder: request.score.vocoder)
    }

    @Test("Nested integer fields reject decimal, exponent, and Boolean spellings")
    func nestedLexicalIntegers() throws {
        let request = makeSingingRequest()
        let source = String(decoding: try SingingRequestWire.encode(request), as: UTF8.self)
        let mutations = [
            source.replacingOccurrences(of: "\"endTick\":1500000", with: "\"endTick\":1500000.0"),
            source.replacingOccurrences(of: "\"phraseRevision\":7", with: "\"phraseRevision\":7e0"),
            source.replacingOccurrences(of: "\"vowelIndices\":[1,null]", with: "\"vowelIndices\":[true,null]"),
        ]
        for mutation in mutations {
            #expect(mutation != source)
            expectInvalidWire(Data(mutation.utf8), model: request.model,
                              vocoder: request.score.vocoder)
        }
    }

    @Test("Source digests are mandatory and legacy flags round trip without acting as gates")
    func qualificationRequired() throws {
        let request = makeSingingRequest()
        let data = try SingingRequestWire.encode(request)
        let source = String(decoding: data, as: UTF8.self)
        var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var q = try #require(root["qualification"] as? [String: Any])
        q["confirmedApplicable"] = false
        for remove in [false, true] {
            if remove { q.removeValue(forKey: "confirmedApplicable"); q.removeValue(forKey: "purpose") }
            root["qualification"] = q
            let bytes = try JSONSerialization.data(withJSONObject: root)
            let decoded = try SingingRequestWire.decode(bytes, model: request.model, vocoder: request.score.vocoder)
            #expect(decoded.score.qualification.confirmedApplicable == (remove ? nil : false))
            let encoded = try SingingRequestWire.encode(decoded)
            let roundTrip = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(roundTrip["qualification"] as? NSDictionary == q as NSDictionary)
        }
        q["confirmedApplicable"] = "false"
        root["qualification"] = q
        expectInvalidWire(try JSONSerialization.data(withJSONObject: root), model: request.model, vocoder: request.score.vocoder)
        let absent = source.replacingOccurrences(
            of: ",\"qualification\":{\"bankArchiveSHA256\"",
            with: ",\"qualificationMissing\":{\"bankArchiveSHA256\"")
        expectInvalidWire(Data(absent.utf8), model: request.model, vocoder: request.score.vocoder)
    }
}

private func makeSingingRequest(
    revision: Int64 = 7,
    profileID: String = SingingBackendConfiguration.profileID
) -> SingingJob {
    let runID = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
    let phraseID = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEE1"
    let voicedNote = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEE2"
    let restNote = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEE3"
    let voicedUnit = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEE4"
    let restUnit = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEE5"
    let phrase = SingingPhrase(
        id: phraseID, revision: revision, language: "zh", durationTicks: 2_000_000,
        notes: [
            SingingNote(id: voicedNote, startTick: 0, endTick: 1_500_000, midiPitch: 69),
            SingingNote(id: restNote, startTick: 1_500_000, endTick: 2_000_000, midiPitch: nil),
        ],
        lyricUnits: [
            SingingLyricUnit(id: voicedUnit, text: "唱 e\u{301}", noteIDs: [voicedNote]),
            SingingLyricUnit(id: restUnit, text: "", noteIDs: [restNote]),
        ])
    let pronunciations = SingingPronunciations(
        phraseID: phraseID, phraseRevision: revision, language: "zh",
        inventoryID: "qixuan-phonemes", inventoryRevision: "原样-R1",
        symbols: ["ch", "ang", "SP"], silenceToken: "SP",
        units: [
            SingingPronunciationUnit(unitID: voicedUnit, phonemes: ["ch", "ang"]),
            SingingPronunciationUnit(unitID: restUnit, phonemes: ["SP"]),
        ])
    let vocoder = ModelReference(
        directory: URL(fileURLWithPath: "/nonexistent/只读-vocoder", isDirectory: true),
        revision: SingingBackendConfiguration.vocoderRevision)
    let qualification = SingingUseQualification(
        confirmedApplicable: true, purpose: .internalDevelopment,
        bankArchiveSHA256: SingingBackendConfiguration.bankArchiveSHA256,
        bankTermsSHA256: String(repeating: "a", count: 64),
        vocoderRevision: SingingBackendConfiguration.vocoderRevision,
        vocoderLicenseSHA256: String(repeating: "b", count: 64))
    return SingingJob(
        id: runID,
        model: ModelReference(directory: URL(fileURLWithPath: "/nonexistent/只读-bank", isDirectory: true),
                              revision: SingingBackendConfiguration.bankArchiveSHA256),
        score: SingingRequest(
            profileID: profileID, phrase: phrase,
            pronunciations: pronunciations, vowelIndices: [1, nil],
            vocoder: vocoder, qualification: qualification),
        memoryBudgetBytes: UInt64(Int64.max))
}

private func expectInvalidWire(_ data: Data, model: ModelReference, vocoder: ModelReference) {
    do {
        _ = try SingingRequestWire.decode(data, model: model, vocoder: vocoder)
        Issue.record("Expected strict singing wire rejection")
    } catch {
        #expect(error is InferenceFailure)
    }
}
