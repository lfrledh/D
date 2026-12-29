import CryptoKit
import DTestSupport
import Foundation
import Testing
@testable import DWorkbench

struct AcquisitionMigrationTests {
    @Test func releaseCatalogKeepsSupportedModelsAndExcludesDevelopmentEngines() throws {
        let catalog = try DeclaredModel.catalog.get()
        let release = catalog.projection(includingDevelopment: false)
        let excluded = Set(catalog.engines.filter { $0.developmentOnly == true }.map(\.id))
        #expect(release.engines.allSatisfy { $0.developmentOnly != true })
        #expect(release.models.allSatisfy { !excluded.contains($0.engine.id) })
        #expect(catalog.models.filter { $0.offered } == release.models.filter { $0.offered })
        #expect(release.models.count + catalog.models.filter { excluded.contains($0.engine.id) }.count == catalog.models.count)
        #expect(catalog.projection(includingDevelopment: true) == catalog)
    }

    @Test func offlineCommandsAreNotInstallationSourcesAndNamespaceKeepsRecipe() throws {
        let declarations = try DeclaredModel.catalog.get().models
        let entries = try ModelCatalog.entries()
        try ModelLibrary.validateCatalog(entries)
        for model in declarations where model.commandOnly == true {
            #expect(model.allowsCommand && !model.offered)
            #expect(!entries.contains { $0.id == model.id })
            #expect(!DeclaredModel.routes.contains { $0.model.id == model.id })
        }
        for entry in entries where entry.installationDeclaration?.workflowNamespace != nil {
            let identity = try #require(entry.workflowIdentity)
            let data = try JSONEncoder().encode(entry)
            var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let previous = identity.replacingOccurrences(of: entry.id + "@", with: "")
            #expect(previous != identity)
            fields["workflowIdentity"] = previous
            let old = try JSONDecoder().decode(ModelCatalogEntry.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(try ModelLibrary.recipeIdentity(old) == ModelLibrary.recipeIdentity(entry))
            let op = try #require(fields["workflowProfileID"] as? String)
            fields["workflowProfileID"] = "wrong:" + op
            let otherOperation = try JSONDecoder().decode(ModelCatalogEntry.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(try ModelLibrary.recipeIdentity(otherOperation) != ModelLibrary.recipeIdentity(entry))
            fields["workflowProfileID"] = op
            fields["workflowIdentity"] = "different:" + previous
            let other = try JSONDecoder().decode(ModelCatalogEntry.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(try ModelLibrary.recipeIdentity(other) != ModelLibrary.recipeIdentity(entry))
        }
    }

    private actor Offline: ModelRangeTransport {
        var requests = 0
        func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
            requests += 1
            throw CancellationError()
        }
    }
    @Test func originalReceiptSurvivesReopenAndNewReceiptsContainOnlyFacts() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let transfer = Offline()
        func open() async throws -> ModelLibrary {
            try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], transport: transfer)
        }
        var library: ModelLibrary? = try await open()
        try await library!.configureRoot(at: f.destination)
        try await library!.pauseQueue()
        let task = try await library!.enqueueDownloads([f.entry.id], postAction: .register)[0]
        try await library!.shutdown()
        library = nil
        let url = f.state.appendingPathComponent("index.json")
        var disk = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var tasks = try #require(disk["downloads"] as? [[String: Any]])
        var snapshot = try #require(tasks[0]["acquisitionSnapshot"] as? [String: Any])
        var facts = try #require(snapshot["disclosure"] as? [String: Any])
        #expect(Set(facts.keys) == ["version", "checkedAt", "access", "components"])
        #expect(facts["version"] as? Int == 2)
        facts["version"] = 1
        facts["commercialUse"] = "unverified"
        facts["licenseFee"] = "notStated"
        facts["summaryKey"] = "modelAcquisition.summary.unknown"
        facts["components"] = [["id": "fixture", "scopes": ["weights"], "summaryKey": "retained", "sources": []]]
        snapshot["disclosure"] = facts
        let old = try JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys])
        let hash = SHA256.hash(data: old).map { String(format: "%02x", $0) }.joined()
        snapshot["disclosureSHA256"] = hash
        tasks[0]["acquisitionSnapshot"] = snapshot
        disk["downloads"] = tasks
        try JSONSerialization.data(withJSONObject: disk).write(to: url, options: .atomic)
        let reopened = try await open()
        let restored = await reopened.snapshot().downloads.first { $0.id == task.id }
        let receipt = try #require(restored?.acquisitionSnapshot)
        #expect(receipt.disclosureSHA256 == hash)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any])
        #expect(json["disclosure"] as? NSDictionary == facts as NSDictionary)
        #expect(await transfer.requests == 0)
        try await reopened.shutdown()
    }
}
