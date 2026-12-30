import DWorkbench
import SwiftUI

struct ModelAttributionLink: View {
    let operationID: String
    let modelID: String?

    var body: some View {
        if let credit = WorkflowModelRoutes.attribution(operationID: operationID, modelID: modelID),
           let url = credit.destination {
            Link(destination: url) { Text(verbatim: credit.text) }
                .font(.caption)
                .help(Text(verbatim: credit.url))
        }
    }
}

/// Facts from the exact selected configuration and registered operation. Merely
/// reading this card cannot prepare a model, acquire a lease or start a request.
struct WorkbenchModelCard: View {
    static func selectedChoice(definition: WorkflowOperationDefinition, modelID: String?,
                               choices: [WorkflowModelChoice]) -> WorkflowModelChoice? {
        choices.first { $0.id == modelID && $0.kind == definition.modelKind }
            ?? modelID.flatMap { WorkflowModelRoutes.draftChoice(operationID: definition.id, modelID: $0) }
    }
    static func selectedName(definition: WorkflowOperationDefinition, modelID: String?,
                             choices: [WorkflowModelChoice], language: UILanguageStore?) -> String? {
        guard let choice = selectedChoice(definition: definition, modelID: modelID, choices: choices) else { return nil }
        return ModelDescriptors.descriptor(for: choice).map {
            ModelNodeUILocalization.display($0, language: language).title
        } ?? ModelNodeUILocalization.choiceName(choice, language: language)
    }
    static func chatModelName(operationID: String, modelID: String, choices: [WorkflowModelChoice],
                              language: UILanguageStore?) -> String {
        if let definition = WorkflowRegistry.standard.operation(operationID)?.definition,
           let name = selectedName(definition: definition, modelID: modelID, choices: choices, language: language),
           !name.isEmpty, name != modelID { return name }
        return workflowText(language, "chat.model.unrecognized")
    }

    let definition: WorkflowOperationDefinition
    let modelID: String?
    let choices: [WorkflowModelChoice]
    let status: String
    var statusProject: ProjectSession? = nil
    var change: (() -> Void)? = nil
    var canChange = true
    var changeUnavailableReason: String? = nil
    var usingDefault = false
    var heading: String? = nil
    var compact = false
    var blockSymbol: String? = nil
    var extraRows = WorkbenchMenuRows(items: [])
    @Environment(\.dLanguageStore) private var language
    @State private var details = false
    @Environment(\.workbenchMenuContext) private var helpOwner
    private var choice: WorkflowModelChoice? {
        Self.selectedChoice(definition: definition, modelID: modelID, choices: choices)
    }
    private var descriptor: ModelNodeDescriptor? { choice.flatMap(ModelDescriptors.descriptor(for:)).map { ModelNodeUILocalization.display($0, language: language) } }
    private var name: String {
        guard definition.modelKind != nil else { return consistencyText(language, "copy.noModelNeeded") }
        return descriptor?.title ?? choice.map { ModelNodeUILocalization.choiceName($0, language: language) }
            ?? consistencyText(language, modelID?.isEmpty == false ? "copy.boundModelUnavailable" : "copy.noModel")
    }
    var body: some View {
        control
        ModelAttributionLink(operationID: definition.id, modelID: choice?.id)
    }
    private var control: some View {
        Group {
            if let blockSymbol {
                let function = WorkflowCanvasPresentation.operationTitle(definition, language: language)
                let variant = ModelNodeUILocalization.variant(name, precision: descriptor?.precision, below: function)
                let prefix = variant.isEmpty ? "" : variant + " · "
                WorkbenchMenu(function) {
                    WorkbenchMenuAction(workflowText(language, "partial.details") + "…") { details = true }
                    if let change {
                        WorkbenchMenuDivider()
                        WorkbenchMenuAction(consistencyText(language, "MODEL-CHANGE"), action: change).disabled(!canChange)
                    }
                    WorkbenchMenuDivider()
                    extraRows
                } label: {
                    WorkbenchModelBlockLabel(symbol: blockSymbol, title: function) {
                        if let statusProject, let modelID {
                            WorkbenchModelStatusText(identity: modelID, project: statusProject, fallback: status, prefix: prefix)
                                .lineLimit(1).help(prefix + status)
                        } else { Text(prefix + status).lineLimit(1).help(prefix + status) }
                    }
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                    .help(function + " · " + prefix + status)
                    .accessibilityIdentifier("quick-model-block")
            } else { originalCard }
        }.environment(\.workbenchMenuContext, "\(helpOwner):model:\(definition.id):\(modelID ?? "none")")
        .workbenchSheet(isPresented: $details, title: name, size: .read) {
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                    Text(WorkflowCanvasPresentation.operationDetail(definition, language: language)).textSelection(.enabled)
                    if blockSymbol != nil {
                        ModelSpecificationSummary(descriptor: descriptor)
                        ForEach(definition.inputs) { port in
                            Text(consistencyText(language, "copy.input") + " · " + WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: port, input: true, language: language) + (port.required ? baselineText(language, "required") : baselineText(language, "optional")))
                        }
                        ForEach(definition.outputs) { port in
                            Text(consistencyText(language, "copy.output") + " · " + WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: port, input: false, language: language))
                        }
                    }
                    if let descriptor {
                        Text(descriptor.engine).textSelection(.enabled)
                        Text(descriptor.precision).textSelection(.enabled)
                    }
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                            if let modelID { Text(modelID).textSelection(.enabled) }
                            if let descriptor { Text(descriptor.modelIdentity).textSelection(.enabled); Text(descriptor.revision).textSelection(.enabled) }
                            Text(definition.id).textSelection(.enabled)
                        }.workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced()
                    }
                }.padding(WorkbenchDesign.Space.historyInset)
            }.workbenchPresentation()
        }
    }
    private var originalCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            let remaining = heading.map { ModelNodeUILocalization.remainder(name, below: $0) } ?? name
            if !remaining.isEmpty {
                Text(remaining).workbenchHelp("MODEL-CARD").workbenchSheetFont(WorkbenchDesign.Font.title, weight: .semibold).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if definition.modelKind != nil { ModelSpecificationSummary(descriptor: descriptor) }
            if !compact {
            Text(WorkflowCanvasPresentation.operationDetail(definition, language: language)).workbenchHelp("MODEL-PURPOSE")
                .font(.callout).foregroundStyle(.workbenchDetail).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(definition.inputs) { port in
                    Text(consistencyText(language, "copy.input") + " · " + WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: port, input: true, language: language)
                        + (port.required ? baselineText(language, "required") : baselineText(language, "optional")))
                }
                ForEach(definition.outputs) { port in
                    Text(consistencyText(language, "copy.output") + " · " + WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: port, input: false, language: language))
                }
            }.workbenchHelp("MODEL-IO").workbenchSheetFont(WorkbenchDesign.Font.caption).fixedSize(horizontal: false, vertical: true)
            }
            if usingDefault && definition.modelKind != nil { Text(consistencyText(language, "copy.usingDefault")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
            if definition.modelKind != nil {
                Group {
                    if let statusProject, let modelID {
                        WorkbenchModelStatusText(identity: modelID, project: statusProject, fallback: status)
                    } else { Text(status) }
                }.workbenchHelp("MODEL-STATUS").font(.callout).foregroundStyle(.workbenchDetail)
            }
            WorkbenchSheetRows {
                if let change {
                    WorkbenchActionRow(consistencyText(language, "MODEL-CHANGE"), icon: "arrow.left.arrow.right", action: change)
                        .workbenchHelp("MODEL-CHANGE", unavailableReason: canChange ? nil : changeUnavailableReason)
                        .disabled(!canChange)
                }
                WorkbenchActionRow(workflowText(language, "partial.details") + "…", icon: "info.circle") { details = true }
                    .workbenchHelp("MODEL-DETAILS")
            }
        }
    }
}

private struct WorkbenchModelReadinessKey: EnvironmentKey {
    static let defaultValue: [String: SharedLibraryReadiness] = [:]
}
extension EnvironmentValues {
    var workbenchModelReadiness: [String: SharedLibraryReadiness] {
        get { self[WorkbenchModelReadinessKey.self] }
        set { self[WorkbenchModelReadinessKey.self] = newValue }
    }
}
@MainActor func workbenchModelReadinessText(_ readiness: SharedLibraryReadiness, language: UILanguageStore?) -> String {
    switch readiness {
    case .available: baselineText(language, "readiness.ready")
    case .unprepared: baselineText(language, "readiness.unprepared")
    case .unavailable: baselineText(language, "readiness.unavailable")
    case .unsupported: baselineText(language, "readiness.unsupported")
    case .unknown: baselineText(language, "readiness.unknown")
    }
}

struct WorkbenchModelBlockLabel<Subtitle: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder let subtitle: () -> Subtitle
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let scale = CGFloat(preferences.textPointSize) / CGFloat(ChatDisplayPreferences.defaultTextPointSize)
        let side = WorkbenchDesign.Control.rowControl * max(1, scale)
        HStack(spacing: WorkbenchDesign.Space.labelInset) {
            Image(systemName: symbol).font(.system(size: WorkbenchDesign.Icon.largeAction * scale)).frame(width: side, height: side)
                .background(palette.ink(WorkbenchDesign.Ink.toggle), in: Circle())
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
                Text(title).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold).lineLimit(1).help(title)
                subtitle().workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(palette.secondaryColor)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: WorkbenchDesign.Icon.small * scale))
        }.padding(.leading, WorkbenchDesign.Space.block).padding(.trailing, WorkbenchDesign.Space.labelInset).frame(maxWidth: .infinity).frame(minHeight: WorkbenchDesign.Height.modelBlock * max(1, scale))
            .foregroundStyle(palette.foregroundColor)
            .background(palette.ink(WorkbenchDesign.Ink.block), in: WorkbenchControlShape.block)
    }
}
