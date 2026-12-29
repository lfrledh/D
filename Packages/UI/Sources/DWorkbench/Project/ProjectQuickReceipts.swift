import Foundation
import DInference

extension QuickCollectionRecord {
    func receipt(in manifest: ProjectManifest, collection: WorkflowAssetCollection) -> WorkflowCollection.CollectionReceipt? {
        guard target.instanceID == manifest.effectiveInstanceID, destination.projectID == manifest.id,
              target.name == manifest.name else { return nil }
        if collection.contains(.asset(destination)) {
            return .saved(target, destination: destination, reused: true)
        }
        // A removed or undone saved item must never reappear as a retry.
        guard !saved else { return nil }
        return .failed(target, .init("Retained copy", code: "workflow.issue.collectionCopyRetained"), copyRetained: true)
    }
}

/// One prompt stem for presentation names and Quick export suggestions.
public enum GeneratedAssetName {
    public static func stem(_ prompt: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:"))
        let clean = prompt.components(separatedBy: forbidden).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = String(clean.prefix(24).prefix { !"，。,.；;".contains($0) }).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return stem
    }

    static func title(prompt: String, project: String, existing: [ProjectAsset]) -> String {
        // Respect the tightest media name limit without splitting graphemes.
        func prefix(_ text: String, bytes: Int) -> String {
            var result = ""
            for ch in text {
                guard result.utf8.count + ch.utf8.count <= bytes else { break }
                result.append(ch)
            }
            return result
        }
        let name = prefix(stem(prompt), bytes: 256)
        if !name.isEmpty { return name }
        let taken = Set(existing.map(\.name))
        var ordinal = 1
        while true {
            let suffix = " " + String(ordinal)
            let candidate = prefix(project, bytes: 256 - suffix.utf8.count) + suffix
            if !taken.contains(candidate) { return candidate }
            ordinal += 1
        }
    }
}
