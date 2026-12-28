import Foundation

/// Two previously released inventories. A journal cannot opt a new installation into either one.
enum LegacyDecoderInventory {
    static let revision = "d06de46b4622f781cf07f4a013a67d591ca52819"
    static let checkpoint = "checkpoints/acestep-v15-xl-sft/"
    static let catalogID = "ace-step-1.5-xl-sft-f32-no-lm"
    // Historical installation ownership and decoder provenance only.
    static let legacyCode: [ModelFile] = [
        ("apg_guidance.py", UInt64(8340), "89ecdc4686e174225d6e6d304939d75892297dc3c19fbb11e04345dc3d4685db"),
        ("configuration_acestep_v15.py", UInt64(13225), "0d66f38eba6a3d1665c9449a1a52724d68354477bc88dcf02389640e3602a0c7"),
        ("modeling_acestep_v15_xl_base.py", UInt64(105981), "e367811c6d8cd9162e630da86622dd6edc9d5c2b7f605eadd68e69a227c35e88")
    ].map { name, size, digest in
        ModelFile(path: checkpoint + name, size: size, sha256: digest,
                  sourceRepository: "ACE-Step/acestep-v15-xl-sft", sourceRevision: revision, remotePath: name)
    }

    static func legacyInstallation(_ entry: ModelCatalogEntry) -> ModelCatalogEntry {
        let xl = entry.files.filter { $0.path.hasPrefix(checkpoint) }
        let companions = entry.files.filter { !$0.path.hasPrefix(checkpoint) }
        let files = (xl + legacyCode).sorted { $0.path < $1.path } + companions
        return .init(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
                     files: files, workflowProfileID: entry.workflowProfileID, workflowIdentity: entry.workflowIdentity,
                     preparation: entry.preparation, modelSpec: entry.modelSpec, memoryGuidance: entry.memoryGuidance,
                     provenance: entry.provenance, acquisitionDisclosure: entry.acquisitionDisclosure)
    }
    static func unscopedAttachment() throws -> ModelAttachment {
        guard let model = try ModelCatalog.entries().first(where: { $0.id == catalogID }) else {
            throw ModelLibraryError.unavailable("Legacy installation unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        return try ModelAttachment(model)
    }

    static func recognizes(consent: String, for entry: ModelCatalogEntry) -> Bool {
        guard consent == "ace-xl-f32-ssd-v1", entry.id == catalogID, entry.revision == revision,
              let current = try? ModelCatalog.entries().first(where: { $0.id == catalogID }),
              entry == current || entry == legacyInstallation(current),
              let step = current.installationDeclaration?.preparation.first(where: { $0.residency == .low })
        else { return false }
        return step.engine == "mlx.audio.ace15xl" && step.converter == "decoder-layers-f32" && step.version == 1
    }

    static func normalized(_ entry: ModelCatalogEntry) -> ModelCatalogEntry? {
        guard entry.id == catalogID, entry.revision == revision,
              let pinned = try? ModelCatalog.entries().first(where: { $0.id == catalogID }),
              entry == legacyInstallation(pinned) else { return nil }
        return pinned
    }

    static func previous(_ entry: ModelCatalogEntry) -> [ModelFile] {
        guard entry.id == catalogID, entry.revision == revision else { return [] }
        return legacyCode
    }
}
