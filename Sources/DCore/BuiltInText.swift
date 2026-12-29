import DLanguageResources
import Foundation

/// Archive diagnostics have a stable source language. Presentation continues to
/// select the user's language at read time, including imported language packs.
public enum BuiltInText {
    public static var bundle: Bundle { Bundle.languagePacks }

    private struct Pack: Decodable { let strings: [String: String] }

    private static let source: [String: String] = {
        for locale in ["zh-Hans", "en"] {
            guard let url = bundle.url(forResource: locale, withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let pack = try? JSONDecoder().decode(Pack.self, from: data) else { continue }
            return pack.strings
        }
        return [:]
    }()

    static func diagnostic(_ key: String, arguments: [String: String], cause: String? = nil, depth: Int = 0) -> String {
        // Some archived diagnostics need details not shown in short UI captions.
        guard depth < 8, let template = source[key] else {
            if let cause, !cause.isEmpty { return key + "\n" + cause }
            return key
        }
        var values = arguments
        for name in ["cause", "additionalCause"] where values[name] == nil {
            guard let code = arguments[name + "Code"] else { continue }
            let prefix = name + "."
            var nested = [String: String]()
            for (path, value) in arguments where path.hasPrefix(prefix) {
                nested[String(path.dropFirst(prefix.count))] = value
            }
            values[name] = diagnostic(code, arguments: nested, depth: depth + 1)
        }
        let text = render(template, arguments: values)
        // Some concise summaries deliberately omit the cause. Keep the original
        // diagnostic in the archive even where the localized caption omits it.
        if let cause, !cause.isEmpty, !template.contains("{cause}") { return text + "\n" + cause }
        return text
    }

    public static func render(_ template: String, arguments: [String: String]) -> String {
        guard !arguments.isEmpty else { return template }
        var result = ""
        var index = template.startIndex
        while index < template.endIndex {
            guard template[index] == "{", let close = template[index...].firstIndex(of: "}") else {
                result.append(template[index])
                index = template.index(after: index)
                continue
            }
            let nameStart = template.index(after: index)
            let name = String(template[nameStart..<close])
            if isPlaceholderName(name), let replacement = arguments[name] {
                result.append(replacement)
            } else {
                result.append(contentsOf: template[index...close])
            }
            index = template.index(after: close)
        }
        return result
    }

    public static func isPlaceholderName(_ name: String) -> Bool {
        guard let first = name.utf8.first,
              (65 ... 90).contains(first) || (97 ... 122).contains(first) || first == 95 else { return false }
        return name.utf8.dropFirst().allSatisfy { byte in
            (65 ... 90).contains(byte) || (97 ... 122).contains(byte) ||
            (48 ... 57).contains(byte) || byte == 95 || byte == 45 || byte == 46
        }
    }
}
