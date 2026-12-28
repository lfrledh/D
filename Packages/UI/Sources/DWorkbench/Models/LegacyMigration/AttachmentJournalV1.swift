import Foundation

/// v1 journals were already persisted under these filenames. A renamed
/// journal would lose the old owner's pending writes on the next launch.
/// No property of the payload selects an engine or a directory to delete.
extension ModelLibrary {
    enum AttachmentJournal: String, CaseIterable, Codable {
        case preparation = "ace-preparation"
        case attachment = "ace-attachment"
        case cleanup = "ace-cleanup"

        static let stagingPrefix = "ace-"
        static let retiredPrefix = "ace-retired-"
        static let setAsideIntent = "ace-set-aside.json"

        var legacyName: String { rawValue + ".json" }
        func name(for id: ModelID) -> String { rawValue + "." + id.description + ".json" }
        func scopedID(_ name: String) -> ModelID? {
            let prefix = rawValue + "."
            guard name.hasPrefix(prefix), name.hasSuffix(".json"),
                  let uuid = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(5))) else { return nil }
            let id = ModelID(rawValue: uuid)
            return name == self.name(for: id) ? id : nil
        }
    }
}
