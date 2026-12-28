import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct InstallationSelectionTests {
    @Test func imageRegistrationRequiresAnUnambiguousSelectedRoot() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let other = ModelCatalogEntry(id: "sibling", title: "Sibling", repository: "fixture/other",
            revision: String(repeating: "b", count: 40), files: f.entry.files, imageProfile: f.entry.imageProfile)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, other])
        let matches = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)
        #expect(Set(matches.map(\.catalogID)) == [f.entry.id, other.id])
        await #expect(throws: ModelLibraryError.self) { _ = try await library.registerImage(at: f.source) }
        #expect(await library.snapshot().records.isEmpty)
        let selected = try await library.registerExisting(at: f.source, catalogID: other.id)
        let lease = try await library.acquire(selected)
        #expect(lease.reference.revision == other.revision)
        await library.release(lease)
        try await library.shutdown()
    }

    @Test func imageRegistrationNeverChoosesAChildOnBehalfOfTheCaller() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let selected = f.destination.appendingPathComponent("child")
        try f.writeModel(at: selected)
        let library = try await f.library()
        let choices = try await library.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        #expect(choices.count == 1 && choices.first?.discoveredPath == "child")
        await #expect(throws: ModelLibraryError.self) { _ = try await library.registerImage(at: f.destination) }
        #expect(await library.snapshot().records.isEmpty)
        let exact = try await library.registerImage(at: selected)
        let lease = try await library.acquire(exact)
        #expect(lease.reference.revision == f.entry.revision)
        await library.release(lease)
        try await library.shutdown()
    }
}
