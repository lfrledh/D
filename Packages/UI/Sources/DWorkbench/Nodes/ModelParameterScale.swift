import DInference
import Foundation

public typealias ModelParameterScale = EngineSpecification.Scale

public extension ModelNodeDescriptor {
    var parameterScale: ModelParameterScale? {
        // Multiple configurations can share one repository and revision. A
        // descriptor-specific "unknown" must not inherit a sibling's scale.
        if let item = signedFacts { return item.scale }
        guard !ModelNodeCatalog.supplementalIDs.contains(id) else { return nil }
        return ModelNodeCatalog.parameterScale(modelIdentity: modelIdentity, revision: revision)
    }

    private var declaredDisplay: EngineDeclaration.Display? {
        guard ModelNodeCatalog.supplementalIDs.contains(id) else { return nil }
        return DeclaredModel.supplied.first {
            $0.id == id && $0.repository == modelIdentity && $0.revision == revision
        }?.display
    }

    /// Exact count only. No scope or activated count can be inferred from it.
    var declaredParameterCount: UInt64? {
        signedFacts == nil ? declaredDisplay?.parameterCount : nil
    }

    private var signedFacts: EngineSpecification? {
        guard ModelNodeCatalog.entries.contains(where: {
            $0.id == id && $0.modelIdentity == modelIdentity && $0.revision == revision
        }) else { return nil }
        return ModelNodeCatalog.evidence(for: self)
    }

    var weightSummary: String? {
        let supplemental = ModelNodeCatalog.supplementalIDs.contains(id)
        if !supplemental, let value = ModelNodeCatalog.weightSummaries[modelIdentity + "@" + revision] { return value }
        if let item = signedFacts { return item.weightKey ?? item.weight }
        if supplemental { return declaredDisplay?.precision }
        guard ModelNodeCatalog.entries.contains(where: {
            $0.id == id && $0.modelIdentity == modelIdentity && $0.revision == revision
        }) else { return nil }
        if let module = CompiledTextRegistration.identity("text:" + revision), module.id == id {
            return module.precision
        }
        return CompiledImageRegistration.all.first { $0.id == id && $0.revision == revision }?.precision
    }

    var unrecordedScaleReasonKey: String? { signedFacts?.unknownKey }
}

public extension ModelNodeCatalog {
    fileprivate static let specifications: [String: (owner: EngineDeclaration, item: EngineSpecification)] = {
        var rows = [String: (EngineDeclaration, EngineSpecification)]()
        for declaration in DeclaredModel.supplied {
            for item in declaration.display.specifications ?? [] {
                guard rows.updateValue((declaration, item), forKey: item.descriptorID) == nil else { return [:] }
            }
        }
        return rows
    }()

    fileprivate static let weightSummaries: [String: String] = Dictionary(
        (((try? TextModelProfiles.registered()) ?? []) + ((try? TextModelProfiles.registeredVLM()) ?? [])).map {
            ($0.repository + "@" + $0.revision, $0.quantizationBits == 0 ? "BF16" : "\($0.quantizationBits)-bit · affine")
        }, uniquingKeysWith: { first, _ in first })
    static func parameterScale(modelIdentity: String, revision: String) -> ModelParameterScale? {
        if let node = TextModelProfiles.byRevision[revision], node.profile.repository == modelIdentity { return node.scale }
        let candidates = entries.filter { $0.modelIdentity == modelIdentity && $0.revision == revision }
        guard candidates.count == 1, let matched = candidates.first else { return nil }
        return evidence(for: matched)?.scale
    }

    static func evidence(for node: ModelNodeDescriptor) -> EngineSpecification? {
        guard let (owner, item) = specifications[node.id],
              node.revision == owner.revision || node.revision == owner.executionRevision else { return nil }
        return item
    }
}
