import DWorkbench
import Foundation

extension ModelLibraryModel {
    static func acquisitionResources(_ entry: ModelCatalogEntry, snapshot: ModelLibrarySnapshot?) -> [ModelResource] {
        (snapshot?.resources ?? []).filter {
            $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.control.role == .original &&
            ![.deleted, .deleting].contains($0.control.fileState) &&
            ($0.record.storage == .managed || $0.control.fileState == .verified)
        }
    }
    struct LocalCandidateOption: Identifiable {
        let id: String
        let title: String
        let selection: ModelLocalFileSelection
    }
    var localCandidateOptions: [LocalCandidateOption] {
        let grouped = Dictionary(grouping: localFileChoices, by: \.catalogID)
        return localFileChoices.map { choice in
            let title = catalog.first { $0.id == choice.catalogID }?.displayTitle ?? choice.catalogID
            if let path = choice.discoveredPath {
                return LocalCandidateOption(id: choice.catalogID + "/" + path,
                    title: grouped[choice.catalogID]?.count == 1 ? title : title + " · " + path, selection: choice)
            }
            guard choice.isForeignInstallation, let matches = grouped[choice.catalogID], matches.count > 1 else {
                return LocalCandidateOption(id: choice.catalogID, title: title, selection: choice)
            }
            let name = choice.directory.lastPathComponent
            return LocalCandidateOption(id: localInspectionID.uuidString + "/" + choice.catalogID + "/" + name,
                title: title + " · " + name, selection: choice)
        }
    }
    /// Keep the complete option list for selection, including collapsed alternatives.
    static func folderRows(_ options: [LocalCandidateOption]) ->
        (main: [LocalCandidateOption], others: [LocalCandidateOption]) {
        let direct = options.filter { $0.selection.supportsOriginal }
        let keys = Dictionary(grouping: direct, by: { $0.selection.catalogID })
        var main = direct, others = [LocalCandidateOption]()
        for option in options where !option.selection.supportsOriginal {
            let item = option.selection
            if keys[item.catalogID]?.contains(where: { $0.selection.revision == item.revision }) == true {
                others.append(option)
            } else { main.append(option) }
        }
        return (main, others)
    }
}
