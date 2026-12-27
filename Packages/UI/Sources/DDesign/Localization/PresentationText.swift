import SwiftUI

@MainActor package func consistencyText(_ language: UILanguageStore?, _ key: String, arguments: [String: String] = [:]) -> String {
    let store = language ?? ConsistencyLanguageDefaults.english
    let fullKey = "consistency." + key
    return store.text(fullKey, fallback: store.sourceFallback(fullKey, fallback: key), arguments: arguments)
}

@MainActor package func workbenchIntegerEditingError(_ raw: String, field: String, language: UILanguageStore?) -> String? {
    if raw.isEmpty { return consistencyText(language, "validation.integerRequired", arguments: ["field": field]) }
    if Int(raw) == nil { return consistencyText(language, "validation.integerInvalid", arguments: ["field": field]) }
    return nil
}

@MainActor private enum ConsistencyLanguageDefaults { static let english = UILanguageStore(preferredLanguages: ["en"]) }
@MainActor
package func workflowText(
    _ store: UILanguageStore?,
    _ key: String,
    fallback: String = "",
    arguments: [String: String] = [:]
) -> String {
    let language = store ?? WorkflowLanguageDefaults.chinese
    if let video = VideoImportDiagnostic(key, arguments) { return video.summary(language) }
    func resolve(_ values: [String: String], depth: Int) -> [String: String] {
        guard depth < 8 else { return values }
        var result = values
        for name in ["cause", "additionalCause"] {
            guard let cause = values[name + "Code"] else { continue }
            let prefix = name + "."
            let nested = values.reduce(into: [String: String]()) { result, item in
                if item.key.hasPrefix(prefix) { result[String(item.key.dropFirst(prefix.count))] = item.value }
            }
            result[name] = VideoImportDiagnostic(cause, nested)?.summary(language) ?? language.text(cause, fallback: language.sourceFallback(cause, fallback: "—"),
                arguments: resolve(nested, depth: depth + 1))
        }
        return result
    }
    return language.text(key, fallback: language.sourceFallback(key, fallback: fallback.isEmpty ? "—" : fallback), arguments: resolve(arguments, depth: 0))
}

@MainActor private enum WorkflowLanguageDefaults { static let chinese = UILanguageStore(preferredLanguages: ["zh-Hans"]) }
