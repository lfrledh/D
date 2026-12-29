import DWorkbench

extension ModelLibraryModel {
    static func noLocalFiles(catalogID: String?, inventory: ModelLibrarySnapshot?) -> Bool {
        guard let catalogID, let inventory,
              inventory.rootURL == nil || inventory.connectedRootID != nil else { return false }
        // A lost grant, a partial download and an offline original still have records.
        return !inventory.records.contains { $0.catalogID == catalogID }
            && !inventory.resources.contains { $0.record.catalogID == catalogID && $0.control.fileState != .deleted }
            && !inventory.downloads.contains { $0.catalogID == catalogID && $0.state.isActive }
    }
}
