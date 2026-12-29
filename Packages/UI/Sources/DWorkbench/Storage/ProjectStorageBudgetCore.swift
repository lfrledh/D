import Foundation

/// The existing JSON formats remain self-contained. Only accumulated records earn
/// extra space. A large prompt, draft or document by itself gets no larger budget.
enum ProjectStorageBudget {
    static let quickRuns = 24_576
    static let workflowRuns = 8_192
    static let graphs = 8_192
    static let assets = 65_536
    static let quickBytes = 64 * 1_024 * 1_024
    static let workflowBytes = 128 * 1_024 * 1_024
    static let manifestBytes = 96 * 1_024 * 1_024
    static let originalQuickBytes = 16 * 1_024 * 1_024
    static let originalProjectBytes = 32 * 1_024 * 1_024

    static func quickLimit(runs: Int) -> Int {
        min(quickBytes, max(originalQuickBytes, runs * 4_096))
    }

    static func workflowLimit(runs: Int, graphs: Int, assets: Int) -> Int {
        // Frozen plans include both the checkpoint and the projected steps.
        min(workflowBytes, max(originalProjectBytes, runs * 12_288 + graphs * 4_096 + assets * 8_192))
    }

    /// Prevent one enormous field or a dense array of tiny values from using
    /// the larger history allowance. Check before Foundation builds its JSON
    /// index and on publication. JSONDecoder still owns all syntax and types.
    static func boundedStructure(_ bytes: Data, originalLimit: Int) -> Bool {
        guard bytes.count > originalLimit else { return true }
        return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var stringStart: Int?
            var escaped = false
            var remaining = 4 * 1_024 * 1_024
            guard let start = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            let end = raw.count
            var i = 0
            while i < end {
                let byte = start[i]
                i += 1
                // Expanded documents must be UTF-8, like the store encoder.
                if byte == 0 { return false }
                if let opened = stringStart {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 {
                        guard i - opened <= originalLimit else { return false }
                        stringStart = nil
                    }
                } else if byte == 34 {
                    stringStart = i
                } else if byte == 44 || byte == 91 || byte == 123 { // comma, array, object
                    remaining -= 1
                    if remaining < 0 { return false }
                }
            }
            return stringStart == nil
        }
    }
}
