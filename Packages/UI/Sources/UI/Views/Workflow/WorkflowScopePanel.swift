import DWorkbench
import SwiftUI

struct WorkflowScopePresentation: Identifiable {
    let id = UUID()
    let graphID: UUID
    let revision: UUID
    let nodeID: UUID
    var mode = 0
    init(graph: WorkflowGraph, nodeID: UUID, mode: Int = 0) {
        self.mode = mode
        self.graphID = graph.id; self.revision = graph.revision; self.nodeID = nodeID
    }
}

/// Explicit run controls, not another operation or scheduler.
@MainActor struct WorkflowScopePanel: View {
    let controller: WorkflowController
    let graphID: UUID
    let revision: UUID
    let nodeID: UUID
    @WorkbenchDismiss private var dismiss
    @Environment(\.dLanguageStore) private var language
    @State private var mode = 0
    @State private var choices: [String: UUID] = [:]

    init(controller: WorkflowController, graphID: UUID, revision: UUID, nodeID: UUID, initialMode: Int = 0) {
        self.controller = controller; self.graphID = graphID; self.revision = revision; self.nodeID = nodeID
        _mode = State(initialValue: initialMode)
    }

    private func text(_ key: String, _ fallback: String) -> String {
        language?.text("workflow.scope." + key, fallback: fallback) ?? fallback
    }
    private var selection: WorkflowGraphSelection {
        switch mode {
        case 1: .only(nodeID)
        case 2: .downstream(nodeID, includingAnchor: true)
        case 3: .downstream(nodeID, includingAnchor: false)
        default: .through(nodeID)
        }
    }
    private func key(_ boundary: WorkflowScopeBoundary) -> String {
        boundary.destinationNodeID.uuidString + ":" + boundary.destinationPort
    }
    private func pins(_ boundaries: [WorkflowScopeBoundary]) -> [WorkflowHistoricalInput] {
        boundaries.compactMap { boundary in
            guard let id = choices[key(boundary)],
                  let call = controller.historicalCalls(for: boundary).first(where: { $0.id == id }) else { return nil }
            return .init(destinationNodeID: boundary.destinationNodeID, destinationPort: boundary.destinationPort,
                sourceCall: .init(address: call.address, stepID: call.step.id), sourcePort: boundary.sourcePort)
        }
    }
    var body: some View {
        let slice = controller.rootGraph.flatMap {
            try? WorkflowScopePlanner.select(graph: $0, selection: selection, tools: controller.tools, registry: controller.registry)
        }
        return VStack(alignment: .leading, spacing: 14) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    WorkbenchPicker(text("range", "运行范围"), selection: $mode) {
                        WorkbenchChoice(CommonText.runThroughNode.text(language), value:0)
                        WorkbenchChoice(CommonText.runOnlyNode.text(language), value:1)
                        WorkbenchChoice(CommonText.rerunFromNode.text(language), value:2)
                        WorkbenchChoice(CommonText.continueAfterNode.text(language), value:3)
                    }.onChange(of: mode) { _, _ in choices = [:] }
                    Text(text("explanation", "边界输入必须选择一个明确的已保存结果；不会自动取最新版本。重新运行产生新记录，旧记录不变。"))
                        .font(.callout).foregroundStyle(.workbenchDetail)
                    if let graph = controller.rootGraph, let slice {
                        let boundaries = slice.boundaries
                        Text(text("plan", "本次范围中的节点（执行时仍会校验输入与资源）")).font(.subheadline)
                        Text(slice.plan.steps.map { step in graph.nodes.first(where: { $0.id == step.id })?.title ?? step.id.uuidString }.joined(separator: " → "))
                            .font(.callout).textSelection(.enabled)
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(boundaries.enumerated()), id: \.offset) { _, boundary in
                                let records = controller.historicalCalls(for: boundary)
                                VStack(alignment: .leading) {
                                    Text((controller.rootGraph?.nodes.first { $0.id == boundary.destinationNodeID }?.title ?? "") + " · " + WorkflowHumanPresentation.port(boundary.destinationPort, nodeID: boundary.destinationNodeID, graph: graph, controller: controller, input: true, language: language))
                                    WorkbenchPicker(text("version", "历史输出版本"), selection: Binding<UUID?>(
                                        get: { choices[key(boundary)] }, set: { choices[key(boundary)] = $0 })) {
                                        WorkbenchChoice(text("choose", "请选择一个结果"), value:Optional<UUID>.none)
                                        WorkbenchChoiceForEach(records) { call in
                                            WorkbenchChoice(call.step.node.title + " · " + (controller.runs.first { $0.id == call.address.runID }.map { WorkflowHumanPresentation.run($0, in: controller.runs, stages: controller.batchStages, language: language) } ?? text("unavailableRun", "历史运行不可访问")) + " · " + WorkflowHumanPresentation.call(call, in: records, language: language), value:Optional(call.id))
                                        }
                                    }
                                    if let call = records.first(where: { $0.id == choices[key(boundary)] }) {
                                        if let value = call.step.outputs[boundary.sourcePort] {
                                            WorkflowHistoricalValuePreview(value: value, controller: controller)
                                        } else { Text(text("missingOutput", "此输出不可访问")) }
                                        DisclosureGroup(text("identity", "完整来源身份")) {
                                            WorkflowTechnicalDetails(value: String(describing: call.address) + "\n" + call.step.id.uuidString + " / " + boundary.sourcePort)
                                        }
                                    }
                                }.padding(8).foregroundStyle(.workbenchPrimary)
                                .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    } else {
                        Text(text("invalid", "该范围不存在或不能编译；请先检查图和锚点。"))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let slice {
                let boundaries = slice.boundaries
                HStack {
                    Spacer()
                    Button(text("run", "运行所选范围")) {
                        let chosen = pins(boundaries), requested = selection
                        dismiss()
                        Task { await controller.runScoped(requested, pins: chosen, expectedGraphID: graphID, expectedRevision: revision) }
                    }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                        .disabled(pins(boundaries).count != boundaries.count || controller.isRunning ||
                            controller.rootGraph?.id != graphID || controller.rootGraph?.revision != revision)
                }
            }
        }.padding(WorkbenchDesign.Space.contentInset)
    }
}

/// Reads an explicitly selected frozen output. It never starts an operation or edits a draft.
private struct WorkflowHistoricalValuePreview: View {
    let value: WorkflowValue
    let controller: WorkflowController
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch value {
            case .data(let datum): WorkflowDatumSnapshotView(value: datum)
            case .asset(let reference): WorkflowAssetPreview(controller: controller, reference: reference)
            case .collection(let candidates):
                ForEach(candidates) { candidate in WorkflowCandidatePreview(controller: controller, candidate: candidate, selected: false, onSelect: nil) }
            case .receipt(let receipt): Text(receipt.names.joined(separator: "、"))
            }
            WorkflowTechnicalDetails(value: String(describing: value))
        }
    }
}
