import Foundation

/// Display evidence. A profile retained to describe an older record never
/// grants the right to create an installation, choose a model or execute it.
public struct EngineSpecification: Codable, Equatable, Sendable {
    public struct Scale: Codable, Equatable, Sendable {
        public enum Scope: String, Codable, Sendable {
            case total, languageModel, transformer, vocoder, officialPublished
        }
        public let publishedBillions: String
        public let activeBillions: String?
        public let scope: Scope
        public let sourceURLs: [String]
        public let checkedAt: String
        public let noteKey: String?

        public init(publishedBillions: String, activeBillions: String?, scope: Scope,
                    sourceURLs: [String], checkedAt: String, noteKey: String? = nil) {
            self.publishedBillions = publishedBillions
            self.activeBillions = activeBillions
            self.scope = scope
            self.sourceURLs = sourceURLs
            self.checkedAt = checkedAt
            self.noteKey = noteKey
        }
    }
    public struct Archive: Codable, Equatable, Sendable {
        public enum Visibility: String, Codable, Sendable { case workbench, evaluation, backend }
        public let title, validationKey: String
        public let availability: Visibility
        public let maximumDuration: Int
        public struct Operation: Codable, Equatable, Sendable {
            public enum Role: String, Codable, Sendable { case generate, variation, inpaint }
            public let id, titleKey: String
            public let role: Role
        }
        public let operations: [Operation]
    }

    public let descriptorID: String
    public let weight, weightKey, unknownKey: String?
    public let scale: Scale?
    public let archive: Archive?

    public var languageKeys: Set<String> {
        Set([weightKey, unknownKey, scale?.noteKey, archive?.validationKey].compactMap { $0 })
            .union(archive?.operations.map(\.titleKey) ?? [])
    }
    func validate(keys: Set<String>) throws {
        try requireModel(EngineDeclaration.identifier(descriptorID) && languageKeys.isSubset(of: keys)
            && (weight != nil) != (weightKey != nil) && weight?.isEmpty != true
            && (scale == nil || unknownKey == nil), "specification")
        if let archive {
            try requireModel(!archive.title.isEmpty && archive.maximumDuration > 0
                && !archive.operations.isEmpty && Set(archive.operations.map(\.id)).count == archive.operations.count
                && archive.operations.allSatisfy { EngineDeclaration.identifier($0.id) }, "archived operations")
        }
        if let scale {
            guard let total = Double(scale.publishedBillions), total.isFinite, total > 0,
                  !scale.checkedAt.isEmpty, !scale.sourceURLs.isEmpty else {
                throw InferenceFailure.invalidRequest("Invalid parameter evidence")
            }
            if let active = scale.activeBillions {
                try requireModel(Double(active).map { $0 > 0 && $0 <= total } == true, "active count")
            }
            for source in scale.sourceURLs {
                let url = URL(string: source)
                try requireModel(url?.scheme == "https" && url?.host != nil
                    && url?.user == nil && url?.password == nil, "parameter source")
            }
        }
    }
}
