import DWorkbench
import SwiftUI

/// The publisher's documents are independent of the host's access checks.
/// Show all sources without collapsing different components into one grant.
struct ModelLicenseInformation: View {
    let entry: ModelCatalogEntry
    @Environment(\.dLanguageStore) private var language
    @State private var showing = false

    private var parts: [ModelAcquisitionDisclosure.Component] {
        entry.acquisitionDisclosure?.components ?? []
    }

    /// Show the exact source of the installed files separately from any
    /// documentation for an upstream family or its code.
    static func sourcePages(for entry: ModelCatalogEntry) -> [URL] {
        if !entry.componentPages.isEmpty { return entry.componentPages }
        var result: [URL] = []
        for file in entry.files {
            let base = file.source == .githubRaw ? "https://github.com" : "https://huggingface.co"
            let repository = file.sourceRepository ?? entry.repository
            let revision = file.sourceRevision ?? entry.revision
            let fields = repository.components(separatedBy: "/")
            guard fields.count == 2, fields.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  revision.count == 40 && revision.allSatisfy(\.isHexDigit),
                  let url = URL(string: base)?.appendingPathComponent(repository)
                    .appendingPathComponent("tree").appendingPathComponent(revision) else { continue }
            if !result.contains(url) { result.append(url) }
        }
        return result
    }

    static func licenseNames(for entry: ModelCatalogEntry) -> [String] {
        var names = [String]()
        for part in entry.acquisitionDisclosure?.components ?? [] {
            guard part.scopes.contains(where: { $0 == "weights" || $0 == "textEncoder" || $0 == "vae" }),
                  part.sources.contains(where: { $0.evidence != "currentOfficialFamilyTerms" }),
                  let name = part.license, !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }

    private var heading: String {
        let names = Self.licenseNames(for: entry)
        if names.isEmpty { return workflowText(language, "modelAcquisition.noLicense") }
        return workflowText(language, "start.picker.license", arguments: ["license": names.joined(separator: ", ")])
    }

    private func scopeName(_ scope: String) -> String {
        let key: String
        switch scope {
        case "code": key = "modelAcquisition.scope.code"
        case "weights": key = "modelAcquisition.scope.weights"
        case "outputs": key = "modelAcquisition.scope.outputs"
        case "textEncoder": key = "modelAcquisition.scope.textEncoder"
        case "vae": key = "modelAcquisition.scope.vae"
        default: key = "modelAcquisition.scope." + scope
        }
        return workflowText(language, key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(heading) { showing = true }.buttonStyle(.link)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Text(workflowText(language, "modelAcquisition.responsibility"))
                .font(.callout).textSelection(.enabled)
        }
        .workbenchSheet(isPresented: $showing, title: workflowText(language, "modelAcquisition.sources"), size: .read) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Self.sourcePages(for: entry), id: \.self) { url in
                        Link(workflowText(language, "modelAcquisition.source") + " · " + url.path,
                             destination: url)
                    }
                    ForEach(parts.filter { !$0.sources.isEmpty }) { part in
                        Text(part.scopes.map(scopeName)
                            .joined(separator: " · ")).font(.headline)
                        ForEach(Array(part.sources.enumerated()), id: \.offset) { _, source in
                            Link(part.license ?? workflowText(language, "modelAcquisition.source"), destination: source.url)
                            WorkflowTechnicalDetails(value: [source.url.absoluteString, source.revision, source.sha256]
                                .compactMap { $0 }.joined(separator: "\n"))
                        }
                    }
                    WorkflowTechnicalDetails(value: [entry.repository, entry.revision].joined(separator: "\n"))
                }.workbenchSheetTextPadding()
            }
        }
    }
}
