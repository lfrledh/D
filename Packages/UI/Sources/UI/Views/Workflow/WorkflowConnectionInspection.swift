import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

struct WorkflowPendingConnection: Equatable {
    let nodeID: UUID
    let port: String
    var input: Bool = false
}

struct WorkflowConnectionInspection: View {
    let controller: WorkflowController
    let connection: WorkflowConnection
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        DisclosureGroup(workflowText(language, "workflow.connection.inspect")) {
            if let value = WorkflowConnectionPresentation.configuredValue(source: controller.graph?.nodes.first {
                $0.id == connection.sourceNode
            }) {
                WorkflowStepValues(title: workflowText(language, "workflow.connection.configured"),
                    values: [connection.targetPort: value], portOwner: controller.graph?.nodes.first { $0.id == connection.targetNode }, portsAreInputs: true,
                    controller: controller, onReturnText: { _ in }, allowsReturn: false)
            }
            let snapshots = WorkflowConnectionPresentation.snapshots(connection, graphID: controller.graph?.id ?? UUID(), runs: controller.history(for: connection.targetNode))
            Text(workflowText(language, "workflow.connection.history"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if snapshots.isEmpty {
                Text(workflowText(language, "workflow.connection.noData"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
            ForEach(snapshots.reversed()) { snapshot in
                DisclosureGroup(WorkflowHumanPresentation.run(snapshot.run, in: controller.runs, stages: controller.batchStages, language: language) + " · " + WorkflowHumanPresentation.call(snapshot.call, in: WorkflowWorkspacePanels.records(in: snapshot.run), language: language)) {
                    WorkflowTechnicalDetails(value: snapshot.runID.uuidString + "\n" + snapshot.stepID.uuidString + "\n" + snapshot.revision.uuidString + "\n" + String(describing: snapshot.address))
                    WorkflowStepValues(title: snapshot.call.step.node.title, values: [connection.targetPort: snapshot.value],
                        portOwner: snapshot.call.step.node, portsAreInputs: true, controller: controller,
                        onReturnText: { _ in }, allowsReturn: false)
                }
            }
        }.accessibilityIdentifier("workflow-connection-inspect-" + connection.id.uuidString)
    }
}

struct WorkflowCanvasConnectionInspector: View {
    let controller: WorkflowController
    let connection: WorkflowConnection
    let onClose: () -> Void
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button(workflowText(language, "baseline02.ui.label.back"), systemImage: "chevron.left") { onClose() }
                    Text(workflowText(language, "canvas.connection.title", fallback: "连接"))
                        .font(.title3.weight(.semibold))
                    Spacer()
                }
                if let source = controller.graph?.nodes.first(where: { $0.id == connection.sourceNode }),
                   let target = controller.graph?.nodes.first(where: { $0.id == connection.targetNode }) {
                    let sourceDefinition = controller.registry.definition(for: source, tools: controller.tools)
                    let targetDefinition = controller.registry.definition(for: target, tools: controller.tools)
                    let sourceName = WorkflowNodeIdentity.resolve(node: source, definition: sourceDefinition,
                        modelChoices: controller.modelChoices, assets: controller.availableAssets,
                        tools: controller.tools, language: language).title
                    let targetName = WorkflowNodeIdentity.resolve(node: target, definition: targetDefinition,
                        modelChoices: controller.modelChoices, assets: controller.availableAssets,
                        tools: controller.tools, language: language).title
                    let sourceTitle = WorkflowCanvasPresentation.portTitle(operationID: source.operationID, portID: connection.sourcePort, fallback: sourceDefinition?.outputs.first(where: { $0.id == connection.sourcePort })?.title ?? connection.sourcePort, input: false, language: language)
                    Text(sourceName + " · " + sourceTitle)
                    Image(systemName: "arrow.down").foregroundStyle(.workbenchDetail)
                    Text(targetName + " · " + WorkflowCanvasPresentation.portTitle(operationID: target.operationID, portID: connection.targetPort, fallback: targetDefinition?.inputs.first(where: { $0.id == connection.targetPort })?.title ?? connection.targetPort, input: true, language: language))
                    if let port = sourceDefinition?.outputs.first(where: { $0.id == connection.sourcePort }) {
                        Text(WorkflowCanvasPresentation.portDetail(port, language: language))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                    if let step = controller.latestStep(for: source.id),
                       let value = step.outputs[connection.sourcePort] {
                        Text(controller.presentationStatus(for: source.id).map {
                            $0.comparison == .matching ? workflowText(language, "canvas.connection.saved")
                                : WorkflowOutputComparisonText.title($0.comparison, language: language)
                        } ?? workflowText(language, "canvas.connection.saved"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        WorkflowStepValues(title: sourceTitle,
                            values: [connection.sourcePort: value], portOwner: source,
                            portsAreInputs: false, controller: controller,
                            onReturnText: { _ in }, allowsReturn: false)
                    } else {
                        Text(workflowText(language, "canvas.connection.notRun", fallback: "未运行：没有已保存的来源输出"))
                            .foregroundStyle(.workbenchDetail)
                    }
                }
                Button(workflowText(language, "workflow.action.disconnect"),
                       systemImage: "link.badge.minus", role: .destructive) {
                    controller.disconnect(connection.id)
                    onClose()
                }
                .disabled(!controller.canEditCanvas)
                .accessibilityIdentifier("canvas-disconnect-" + connection.id.uuidString)
                WorkflowConnectionInspection(controller: controller, connection: connection)
            }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .workbenchPanel(cornerRadius: 12)
        .accessibilityIdentifier("canvas-connection-inspector")
    }
}

struct WorkflowStepValues: View {
    let title: String
    let values: [String: WorkflowValue]
    let portOwner: WorkflowNode?
    let portsAreInputs: Bool
    let controller: WorkflowController
    let onReturnText: (WorkflowAssetReference) -> Void
    let allowsReturn: Bool
    var metadata: SharedLibraryStore? = nil
    var resultScope: SharedLibraryQueryScope? = nil
    private var displayTitles: [String: String] {
        guard let node = portOwner, let definition = controller.registry.definition(for: node, tools: controller.tools) else { return [:] }
        let ports = portsAreInputs ? definition.inputs : definition.outputs
        return Dictionary(ports.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }
    var scopeDescription: String? = nil
    @State private var resultQuery = WorkflowResultQueryState()
    @State private var annotationRequest: AssetAnnotationRequest?
    private var references: [WorkflowAssetReference] {
        var seen = Set<WorkflowAssetReference>()
        return values.keys.sorted().flatMap { values[$0].map(savedAssets) ?? [] }.filter { seen.insert($0).inserted }
    }
    private var resultIdentity: WorkflowResultQueryState.Identity { .init(controller: controller, references: references) }
    private func matches(_ reference: WorkflowAssetReference) -> Bool { portsAreInputs || resultQuery.matches(reference, store: metadata) }
    private func visible(_ value: WorkflowValue) -> Bool {
        portsAreInputs || resultQuery.keepsVisible(value, store: metadata)
    }
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            if !portsAreInputs, let metadata, !references.isEmpty {
                WorkflowResultQueryControls(state: resultQuery, store: metadata, scope: resultScope, scopeDescription: scopeDescription).workbenchHelp("RESULT-FILTER")
            }
            if values.isEmpty {
                Text(workflowText(languageStore, "workflow.value.none"))
                    .foregroundStyle(.workbenchDetail)
            }
            let titles = displayTitles
            ForEach(values.keys.sorted(), id: \.self) { port in
                if let value = values[port], visible(value) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(WorkflowCanvasPresentation.portTitle(
                            operationID: portOwner?.operationID ?? "",
                            portID: port,
                            fallback: titles[port] ?? port,
                            input: portsAreInputs,
                            language: languageStore
                        )).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        switch value {
                        case .asset(let reference):
                            WorkflowAssetPreview(controller: controller, reference: reference)
                            WorkflowAssetIdentity(reference: reference)
                            if reference.kind == .text && allowsReturn {
                                Button(workflowText(languageStore, "workflow.action.returnToText"),
                                       systemImage: "arrowshape.turn.up.backward") {
                                    onReturnText(reference)
                                }
                            }
                        case .collection(let candidates):
                            ForEach(candidates.filter { $0.asset.map(matches) ?? true }) { candidate in
                                WorkflowCandidatePreview(controller: controller, candidate: candidate,
                                                         selected: false, onSelect: nil)
                            }
                        case .data(let value):
                            WorkflowDatumSnapshotView(value: value)
                        case .receipt(let receipt):
                            Text(receipt.names.joined(separator: "、"))
                            WorkflowTechnicalDetails(value: receipt.hashes.joined(separator: "\n"))
                        }
                        ForEach(savedAssets(value).filter(matches), id: \.self) { reference in
                            WorkflowAssetOrganization(controller: controller, reference: reference, metadata: metadata,
                                onQuery: portsAreInputs ? nil : { properties in resultQuery.query.properties = .merging(resultQuery.query.properties, properties) },
                                onEdit: { request in var captured = request; captured.context = scopeDescription; annotationRequest = captured })
                        }
                    }
                    .padding(8)
                    .foregroundStyle(.workbenchPrimary)
                    .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .task(id: resultIdentity) {
            guard !portsAreInputs, metadata != nil, !references.isEmpty else { return }
            await resultQuery.load(identity: resultIdentity) { try await controller.services.store.libraryMetadataSnapshots() }
        }
        .onDisappear { resultQuery.invalidate() }
        .workbenchSheet(item: $annotationRequest, title: workflowText(languageStore, "childPanel.name.metadata"), size: .form) { request in
            AssetAnnotationEditor(snapshot: request.snapshot, context: request.context, validate: request.validate, save: request.save) { annotationRequest = nil }
        }
    }
    private func savedAssets(_ value: WorkflowValue) -> [WorkflowAssetReference] {
        WorkflowResultQueryState.references(in: value)
    }

}
