import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

enum PicturePrompt {
    // Transform a copy only after the exact source answer has been checked.
    static func plain(_ text: String) -> String {
        var fence: (Character, Int)?
        return text.components(separatedBy: "\n").map { line in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let first = trimmed.first, first == "~" || first == "`" {
                let run = trimmed.prefix(while: { $0 == first }).count
                if run >= 3 {
                    if let (symbol, length) = fence {
                        if first == symbol && run >= length && trimmed.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
                    } else { fence = (first, run) }
                    return line
                }
            }
            guard fence == nil, !line.hasPrefix("    "), !line.hasPrefix("\t") else { return line }
            return line.replacingOccurrences(of: #"^([ ]{0,3})(?:#{1,6}|[-*>]|[0-9]+\.)[ \t]+"#,
                with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"((`+).*?\2)|\*\*(?=\S)(.+?)(?<!\s)\*\*|(?<!\w)__(?=\S)(.+?)(?<!\s)__(?!\w)"#, with: "$1$3$4", options: .regularExpression)
        }.joined(separator: "\n")
    }

    static func height(_ text: String) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .body)
        let measured = (text as NSString).boundingRect(with: CGSize(width: 494, height: 240),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return 206 + min(12 * ceil(font.ascender - font.descender + font.leading), max(64, ceil(measured.height)))
    }
}

enum FirstModelChoice {
    static func canAutoSelect(transfer: Bool, verifying: Bool, picker: Bool, awaitingDismissal: Bool) -> Bool {
        !transfer && !verifying && !picker && !awaitingDismissal
    }

    static func unique(_ installed: [String: Int]) -> String? {
        let available = installed.filter { $0.value > 0 }
        guard available.count == 1, let only = available.first, only.value == 1 else { return nil }
        return only.key
    }
}
