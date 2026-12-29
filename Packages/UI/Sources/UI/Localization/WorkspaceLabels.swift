import Foundation

@MainActor func metadataText(_ language: UILanguageStore?, _ key: String, _ zh: String = "", _ en: String = "") -> String {
    workflowText(language, "metadata.panel." + key, fallback: zh.isEmpty ? en : zh)
}

@MainActor func workspaceText(_ language: UILanguageStore?, _ key: String, _ zh: String = "", _ en: String = "") -> String {
    metadataText(language, "workspace." + key, zh, en)
}
