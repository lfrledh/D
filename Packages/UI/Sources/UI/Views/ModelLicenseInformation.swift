import DWorkbench
import SwiftUI

/// The publisher's documents are independent of the host's access checks.
/// Show all sources without collapsing different components into one grant.
struct ModelLicenseInformation: View {
    let entry: ModelCatalogEntry
    @Environment(\.dLanguageStore) private var language
    @State private var showing = false

    private var parts: [ModelAcquisitionDisclosure.Component] {
        entry.acquisitionDisclosure?.components.filter { !$0.sources.isEmpty } ?? []
    }

    private var heading: String {
        var names = [String]()
        for name in parts.filter({ $0.scopes.contains("weights") }).compactMap(\.license) where !names.contains(name) { names.append(name) }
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
                    ForEach(parts) { part in
                        Text(part.scopes.map(scopeName)
                            .joined(separator: " · ")).font(.headline)
                        ForEach(Array(part.sources.enumerated()), id: \.offset) { _, source in
                            Link(part.license ?? workflowText(language, "modelAcquisition.source"), destination: source.url)
                            WorkflowTechnicalDetails(value: [source.url.absoluteString, source.revision, source.sha256]
                                .compactMap { $0 }.joined(separator: "\n"))
                        }
                    }
                    WorkflowTechnicalDetails(value: [entry.repository, entry.revision, entry.provenance]
                        .compactMap { $0 }.joined(separator: "\n"))
                }.workbenchSheetTextPadding()
            }
        }
    }
}
