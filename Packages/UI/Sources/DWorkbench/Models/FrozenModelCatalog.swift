import CryptoKit
import Foundation

/// One bundled, normalized frozen catalog. Missing or damaged resources fail closed.
enum FrozenModelCatalog {
    private struct Document: Decodable { let schemaVersion: Int; let entries: [ModelCatalogEntry] }
    private static let loaded: Result<[ModelCatalogEntry], any Error> = Result { try load() }

    static func entries() throws -> [ModelCatalogEntry] { try loaded.get() }

    private static func load() throws -> [ModelCatalogEntry] {
        guard let url = Bundle.module.url(forResource: "release-model-catalog", withExtension: "json"),
              let pin = Bundle.module.url(forResource: "release-model-catalog", withExtension: "sha256") else {
            throw ModelLibraryError.invalidCatalog("缺少固定模型目录资源 release-model-catalog.json。", presentationCode: "model.failure.catalogResourceMissing")
        }
        do {
            let expected = try String(contentsOf: pin, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            return try decode(Data(contentsOf: url), expectedSHA256: expected)
        } catch let error as ModelLibraryError {
            throw error
        } catch {
            throw ModelLibraryError.invalidCatalog("固定模型目录资源无法读取或格式无效：\(error.localizedDescription)", presentationCode: "model.failure.catalogResourceInvalid", arguments: WorkflowIssue.causeArguments(for: error))
        }
    }

    // Check the exact release resource separately from the size-independent
    // schema. A partial catalog or a same-count substitution must fail closed.
    static func decode(_ data: Data, expectedSHA256: String) throws -> [ModelCatalogEntry] {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256 else {
            throw ModelLibraryError.invalidCatalog("固定目录版本、条目数或身份无效。", presentationCode: "model.failure.catalogIdentityInvalid")
        }
        let document = try JSONDecoder().decode(Document.self, from: data)
        // Download IDs and execution identities are separate namespaces. A
        // lookup by execution identity must never depend on catalog order.
        let identities = document.entries.compactMap(\.workflowIdentity)
        guard document.schemaVersion == 1,
              Set(identities).count == identities.count,
              document.entries.allSatisfy({ entry in
                  switch (entry.workflowProfileID, entry.workflowIdentity) {
                  case (nil, nil): return true
                  case let (operation?, identity?):
                      return !operation.isEmpty && !identity.isEmpty &&
                          [operation, identity].allSatisfy { $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                  default: return false
                  }
              }),
              document.entries.allSatisfy({ $0.id == $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }) else {
            throw ModelLibraryError.invalidCatalog("固定目录版本、条目数或身份无效。", presentationCode: "model.failure.catalogIdentityInvalid")
        }
        try ModelLibrary.validateCatalog(document.entries)
        for entry in document.entries {
            // Reserve both namespaces even when the workflow fields have been
            // stripped or changed. A module must never bypass a legacy manifest.
            let legacy = TextModelProfiles.byRevision[entry.revision] != nil ||
                TextModelProfiles.definitions.contains { $0.catalogID == entry.id }
            if CompiledTextRegistration.claims(entry) {
                guard !legacy, CompiledTextRegistration.matchingEntry(entry) != nil else {
                    throw ModelLibraryError.invalidCatalog("Invalid text registration.", presentationCode: "model.failure.catalogIdentityInvalid")
                }
            } else if legacy || entry.workflowIdentity?.hasPrefix("text:") == true {
                guard try TextModelProfiles.validatesFiles(entry) else {
                    throw ModelLibraryError.invalidCatalog("Invalid text registration.", presentationCode: "model.failure.catalogIdentityInvalid")
                }
            }
        }
        return document.entries
    }
}
