import AppKit
import DWorkbench

/// Only Info.plist supplies destinations. Resolving a destination never opens it.
public struct ReleaseContacts: Sendable {
    public static let current = ReleaseContacts(info: Bundle.main.infoDictionary ?? [:])
    public let supportDestination: URL?
    let privacyURL: URL?
    let email: String?
    private let version: String?

    init(info: [String: Any]) {
        func value(_ key: String) -> String? {
            guard let raw = info[key] as? String else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.contains("$("), !text.contains("${"),
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return text
        }
        func website(_ key: String) -> URL? {
            guard let text = value(key),
                  let url = URL(string: text, encodingInvalidCharacters: false),
                  url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { return nil }
            return url
        }
        // One bare address only. Never accept URL parameters or extra recipients.
        let address = value("DSupportEmail").flatMap { text -> String? in
            guard text.utf8.count <= 254,
                  text.wholeMatch(of: /[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}/) != nil
            else { return nil }
            return text
        }
        email = address
        supportDestination = website("DSupportURL") ?? address.flatMap { URL(string: "mailto:" + $0) }
        privacyURL = website("DPrivacyURL")
        version = value("CFBundleShortVersionString").flatMap {
            $0.wholeMatch(of: /[0-9]+(?:\.[0-9]+){0,2}/) == nil ? nil : $0
        }
    }

    // Imported packs are user content. Keep the policy and outgoing template
    // on the corresponding bundled language even for a custom UI translation.
    @MainActor private static let english = UILanguageStore(preferredLanguages: ["en"])
    @MainActor private static let chinese = UILanguageStore(preferredLanguages: ["zh-Hans"])

    @MainActor static func bundledLanguage(_ language: UILanguageStore?) -> UILanguageStore {
        guard let language else { return chinese }
        let identifier = language.effectiveLanguageIdentifier
        if identifier == "en" || identifier == "zh-Hans" { return language }
        return identifier.split(separator: "-").first == "zh" ? chinese : english
    }

    @MainActor func reportURL(for node: WorkflowNode, language: UILanguageStore?) -> URL? {
        guard let email else { return nil }
        // Never echo a project-supplied name, identifier or diagnostic. The two
        // frozen identifiers can only select a name from the fixed model routes.
        let bundled = Self.bundledLanguage(language)
        let model = node.parameters["modelID"]?.string.flatMap {
            WorkflowModelRoutes.draftChoice(operationID: node.operationID, modelID: $0)
        }.map { choice in
            SharedLibraryProjection.descriptor(for: choice).map {
                ModelNodeUILocalization.title($0, language: bundled)
            } ?? ModelNodeUILocalization.owned(choice.displayName, language: bundled)
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let template = workflowText(bundled, "release.report.body")
            .components(separatedBy: "\n")
            .filter { (model != nil || !$0.contains("{model}")) && (version != nil || !$0.contains("{version}")) }
            .joined(separator: "\n")
        let body = LanguagePackCodec.render(template, arguments: [
            "model": model ?? "", "version": version ?? "", "system": system
        ])
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = email
        mail.queryItems = [
            URLQueryItem(name: "subject", value: workflowText(bundled, "release.report.subject")),
            URLQueryItem(name: "body", value: body)
        ]
        mail.percentEncodedQuery = mail.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return mail.url
    }

    @MainActor func composeReport(for node: WorkflowNode, language: UILanguageStore?) {
        if let url = reportURL(for: node, language: language) { NSWorkspace.shared.open(url) }
    }
}
