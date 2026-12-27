import DWorkbench
import SwiftUI

// Captures diagnostics without translating business identity or matching sentences.
extension DIssue {
    public init(presenting error: any Error, fallbackCode: String) {
        self = DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: fallbackCode, arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
        if code == nil { code = fallbackCode }
    }
}
