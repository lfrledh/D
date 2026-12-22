import Foundation

/// Recognize user input in either language independently of the display locale.
enum ChatImageSuggestion {
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func proposal(for input: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        return prompt(input)
    }

    static func prompt(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = value.lowercased()
        if let verb = ["请帮我画", "给我画", "帮我画", "请画", "画"].first(where: value.hasPrefix) {
            let rest = value.dropFirst(verb.count)
            guard let first = rest.first else { return nil }
            if "个张幅只".contains(first) { return String(rest) }
            guard "一两几".contains(first), let unit = rest.dropFirst().first, "个张幅只条位座片组".contains(unit) else { return nil }
            return String(rest)
        }
        if value.hasPrefix("生成图片") || value.hasPrefix("生成图像") { return value }
        if let verb = ["生成", "做", "来"].first(where: value.hasPrefix),
           ["一张", "两张", "几张"].contains(where: value.dropFirst(verb.count).hasPrefix),
           ["图", "画", "照片", "海报", "插画", "壁纸"].contains(where: value.contains) { return value }
        if let prefix = ["draw a ", "draw an "].first(where: folded.hasPrefix) {
            let word = folded.dropFirst(prefix.count).split(whereSeparator: { !$0.isLetter }).first
            if let word, ["conclusion", "comparison", "distinction", "parallel", "line"].contains(String(word)) {
                return nil
            }
            return value
        }
        return ["draw me ", "paint a ", "paint an ", "paint me ", "generate an image", "make a picture",
                "make an image", "create an image"].contains(where: folded.hasPrefix) ? value : nil
    }
}
