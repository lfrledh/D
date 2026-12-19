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
        if let verb = ["给我画", "帮我画", "画"].first(where: value.hasPrefix) {
            let prompt = String(value.dropFirst(verb.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return prompt.isEmpty ? nil : prompt
        }
        if ["生成一张", "生成图片", "生成图像", "做一张图", "draw", "paint", "generate an image", "make a picture"].contains(where: folded.hasPrefix)
            || ["画一只", "画一张", "画一幅", "画个"].contains(where: value.contains) { return value }
        return nil
    }
}
