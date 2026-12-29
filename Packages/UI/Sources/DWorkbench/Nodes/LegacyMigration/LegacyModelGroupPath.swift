import Foundation

public extension ModelNodeCatalog {
    /// Only for reading saved sidebar positions. Do not rewrite the user's path.
    /// One old group covered several versions. Restore at its first successor.
    static func restoredFamilyPath(_ path: String) -> String {
        guard let marker = path.range(of: "/family:", options: .backwards) else { return path }
        let old = String(path[marker.upperBound...])
        let previous: [String: String] = [
            "h3.c": "minimax-h3-fl2va-bf16",
            "ltx-2-mlx": "local-ltx-2.3-dev-bf16-full-v1",
            "Stable Audio": "stable-audio-small-music",
            "ACE-Step": "ace-step-1.5-xl-sft-f32-no-lm"
        ]
        guard let id = previous[old], let current = declaredFamily(for: id) else { return path }
        return String(path[..<marker.upperBound]) + current
    }
}
