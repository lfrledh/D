import DCore
import DInference
import Foundation
import Testing
@testable import DWorkbench

struct ModelAttachmentTests {
    @Test(arguments: [false, true])
    func conversionSpaceCountsOnlyOwnedAllocatedBytes(wan: Bool) throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let base = try ModelDirectory(f.root)
        let leaf = wan ? ".d-wan-preparing-" + UUID().uuidString : nil
        let relative = (leaf.map { $0 + "/text" }) ?? ".ace-convert-test/.ace-prepare-test"
        let dir = f.root.appendingPathComponent(relative)
        let file = dir.appendingPathComponent(wan ? "0000.safetensors" : "resident.safetensors")
        // ACE private containers have only a receipt before conversion.
        let owned = wan ? base : try base.child("isolated", create: true)
        let scope = owned.url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        if wan {
            let tokenizer = scope.deletingLastPathComponent().appendingPathComponent("tokenizer")
            try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 65536).write(to: tokenizer.appendingPathComponent("0000.safetensors"))
        }
        let output = scope.appendingPathComponent(file.lastPathComponent)
        let entry = try #require(ModelCatalog.entries().first { $0.id == "wan21-t2v-1.3b-bf16" })
        let policy: any ConversionInspection.Type = try wan
            ? ModelConvertedPackage.inspector(for: entry) : ModelAttachment(f.entry).accounting
        func read() -> UInt64 { owned.allocatedConversionBytes(using: policy, stage: leaf, on: base.identity.device) }
        #expect(read() == 0)
        try Data(repeating: 7, count: 131072).write(to: output)
        #expect(read() == 131072)
        #expect(owned.allocatedConversionBytes(using: policy, stage: leaf, on: -1) == 0)
        try FileManager.default.linkItem(at: output, to: scope.appendingPathComponent("alias"))
        #expect(read() == 0)
    }

    // Two outputs with different names and a different completion marker.
    private enum Pair: AttachmentInspection {
        static let engine = "test.pair"
        static let converter = "split"
        static let version = 2
        static let directory = "pair-v2"
        static let recipe = "test-pair-v2"
        static let completionLeaf = "done"
        static let leaves: Set<String> = ["done", "weights"]

        static func estimate(in source: any InstallationReader) throws -> UInt64 {
            UInt64(try source.read("input", maximum: 16).count) + 1
        }
        static func inspect(_ prepared: any InstallationReader, source: any InstallationReader,
                            files: [AttachmentFile], previous: [AttachmentFile]) throws -> [AttachmentFile] {
            let name = try prepared.read("done", maximum: 1) == Data([0]) ? "weights" : "unrelated"
            let original = try source.read("input", maximum: 16)
            let weights = try prepared.read("weights", maximum: 16)
            guard weights == original, previous.isEmpty else { throw AttachmentMismatch() }
            return [.init(path: name, size: UInt64(weights.count), sha256: DChecksum.sha256(weights)),
                    .init(path: completionLeaf, size: 1, sha256: DChecksum.sha256(Data([0])))]
        }
    }

    @Test func changedConverterDoesNotBecomeOrdinaryAndCannotReuseLegacyConsent() throws {
        let f = try ACEFileFixture()
        defer { f.clean() }
        let signed = try #require(f.entry.installationDeclaration)
        var spec = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(signed)) as? [String: Any])
        var steps = try #require(spec["preparation"] as? [[String: Any]])
        steps[0]["version"] = 999
        spec["preparation"] = steps
        var changed = f.entry
        changed.bindInstallation(in: [try JSONDecoder().decode(EngineDeclaration.self,
            from: JSONSerialization.data(withJSONObject: spec))])
        #expect(ModelAttachment.requiresInspection(changed))
        #expect(throws: ModelLibraryError.self) { try ModelAttachment.ifDeclared(changed) }
        let recipe = try ModelAttachment(f.entry).recipe
        #expect(!LegacyDecoderInventory.recognizes(consent: recipe, for: f.entry))
        let current = try #require(ModelCatalog.entries().first { $0.id == LegacyDecoderInventory.catalogID })
        #expect(LegacyDecoderInventory.recognizes(consent: recipe, for: current))
        #expect(!LegacyDecoderInventory.recognizes(consent: "other", for: current))
    }

    @Test func exactInventoryControlsInspectionAndPublication() throws {
        let fm = FileManager.default
        let url = try ModelDirectory.canonicalURL(fm.temporaryDirectory).appendingPathComponent(UUID().uuidString)
        let product = url.appendingPathComponent(Pair.directory)
        try fm.createDirectory(at: product, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: url) }
        let data = Data([4, 9])
        try data.write(to: url.appendingPathComponent("input"))
        try data.write(to: product.appendingPathComponent("weights"))
        let marker = product.appendingPathComponent(Pair.completionLeaf)
        try Data([0]).write(to: marker)
        let root = try ModelDirectory(url)
        func item(_ path: String) -> ModelCatalogEntry {
            .init(id: "custom", title: "Pair", repository: "test/pair", revision: "2",
                  files: [.init(path: path, size: 2, sha256: DChecksum.sha256(data))])
        }
        #expect(!ModelAttachment.requiresInspection(item("input")))
        let pair = try ModelAttachment(item("input"), inspector: Pair.self)
        #expect(try pair.estimatedDerivedBytes(in: root) == 3)
        let inventory = try pair.requiredFiles(in: root)
        #expect(Set(inventory.map(\.path)) == ["input", "pair-v2/weights", "pair-v2/done"])
        #expect(try root.verifyRequired(inventory).files.count == 3)
        #expect(throws: ModelLibraryError.self) { try ModelAttachment(item("PAIR-V2/weights"), inspector: Pair.self) }
        let unrelated = try ModelAttachment(item("other"), inspector: Pair.self)
        #expect(throws: ModelLibraryError.self) { try unrelated.estimatedDerivedBytes(in: root) }
        try Data([1]).write(to: marker)
        #expect(throws: ModelLibraryError.self) { try pair.requiredFiles(in: root) }
    }
}
