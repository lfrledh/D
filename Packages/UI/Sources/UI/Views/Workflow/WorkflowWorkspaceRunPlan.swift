import DWorkbench
import SwiftUI

@MainActor struct WorkflowWorkspaceRunPlan: View {
    let controller:WorkflowController
    let draft:WorkflowWorkspaceRunDraft
    let close:() -> Void
    var inputsChanged:([UUID:String])->Void = { _ in }
    let preview:(WorkflowValue,WorkflowCallReference,String,String) -> Void
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchModelReadiness) private var readiness
    @Binding var options: WorkflowWorkspaceRunOptions
    var settings: () -> Void = {}
    private func text(_ key: String) -> String { workspaceText(language, key) }
    private func key(_ boundary:WorkflowScopeBoundary)->String { boundary.destinationNodeID.uuidString+":"+boundary.destinationPort }
    private var current:Bool { draft.isCurrent(in:controller) }
    let recheck: () -> Void
    var chooseModel: (UUID) -> Void = { _ in }
    var chooseFolder: (() -> Void)?
    private func nestedTitle(_ row: WorkflowWorkspaceRunDraft.NestedStep,
                             definition: WorkflowOperationDefinition, kind: WorkflowModelKind) -> String {
        let choice = row.resolution(in: draft.selections)
        let manual = row.node.parameters["modelID"]?.string ?? ""
        let id = choice != nil ? choice?.identity : (manual.isEmpty
            ? WorkflowPlanBinding.identity(for: row.node.operationID, kind: kind, defaults: draft.defaults) : manual)
        let name = WorkbenchModelCard.selectedName(definition: definition, modelID: id,
                                                   choices: controller.modelChoices, language: language)
        let status: String?
        switch choice?.blocker {
        case .multipleInstallations: status = workflowText(language, "modelManagement.multipleFiles")
        case .ambiguous: status = workflowText(language, "workflow.validation.nodeModelSelectionRequired")
        case .notInstalled: status = workflowText(language, "state.failure.installedModelRequiredForNode")
        case .withdrawn: status = workflowText(language, "model.availability.notInThisVersion")
        case .unavailable, .unsupported: status = workflowText(language, "model.failure.unavailable")
        case nil: status = choice?.isAutomatic == true ? consistencyText(language, "copy.usingDefault") : nil
        }
        let parts = [name, status].compactMap { $0 }
        return parts.isEmpty ? workflowText(language, "workflow.validation.nodeModelSelectionRequired") : parts.joined(separator: " · ")
    }
    private var missingModels: [UUID] {
        draft.slice.plan.steps.compactMap { step in
            guard let definition = controller.registry.definition(for: step.node, tools: draft.tools),
                  definition.modelKind != nil,
                  WorkflowNodeIdentity.modelIdentity(node: step.node, definition: definition, defaults: draft.defaults)?.isEmpty != false
            else { return nil }
            return step.node.id
        }
    }
    private var missingFolders: [UUID] {
        guard controller.services.destination == nil else { return [] }
        return draft.slice.plan.steps.compactMap { $0.effect == .externalExport ? $0.node.id : nil }
    }
    private var otherIssue: WorkflowIssue? {
        guard let issue = draft.blocker else { return nil }
        if issue.code == "workflow.issue.exportGrantRequired", !missingFolders.isEmpty { return nil }
        if let id = issue.nodeID, missingModels.contains(id),
           issue.code == "state.failure.installedModelRequiredForNode" || issue.code == "workflow.validation.nodeModelSelectionRequired" || issue.code == "state.failure.localModelDirectoryNotRegistered" { return nil }
        return issue
    }
    private var ready: Bool { current && draft.checkedBatch == options.batch && draft.blocker == nil && missingModels.isEmpty && missingFolders.isEmpty }
    private var pins:[WorkflowHistoricalInput] {
        draft.slice.boundaries.compactMap { boundary in
            guard let choice=options.choices[key(boundary)],controller.historicalCalls(for:boundary).contains(where:{$0.address == choice.address && $0.id == choice.stepID}) else { return nil }
            return .init(destinationNodeID:boundary.destinationNodeID,destinationPort:boundary.destinationPort,sourceCall:choice,sourcePort:boundary.sourcePort)
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(text("plan")).font(.headline)
                Text(draft.mode == 0 ? workflowText(language, "workflow.plan.through",
                    arguments: ["node": name(draft.target)]) : name(draft.target)).lineLimit(2)
                Spacer()
                Button(text("close"),systemImage:"xmark",action:close)
            }
            if !current { Label(text("stalePlan"),systemImage:"exclamationmark.triangle").foregroundStyle(.orange) }
            WorkbenchScrollView {
                VStack(alignment:.leading,spacing:10) {
                    let models = missingModels, folders = missingFolders
                    let count = models.count + folders.count + (otherIssue == nil ? 0 : 1)
                    if count > 0 {
                        Text(workflowText(language, count == 1 ? "workflow.start.remainingOne" : "workflow.start.remaining", arguments: ["count": String(count)])).font(.headline)
                        ForEach(models, id: \.self) { id in
                            HStack {
                                Text(workflowText(language, "workflow.start.model", arguments: ["node": name(id)]))
                                Spacer()
                                Button(workflowText(language, "quick.action.chooseModel")) { chooseModel(id) }
                                    .disabled(!current || !controller.canEditCanvas)
                            }
                        }
                        ForEach(folders, id: \.self) { id in
                            HStack {
                                Text(workflowText(language, "workflow.start.folder", arguments: ["node": name(id)]))
                                Spacer()
                                Button(workflowText(language, "chat.knowledgePanel.chooseFolder")) { chooseFolder?() }
                                    .disabled(!current || chooseFolder == nil)
                            }
                        }
                    }
                    if current && draft.checkedBatch != options.batch {
                        Text(workflowText(language, "state.model.checkingFiles"))
                    } else if let blocker = otherIssue {
                        if let id = blocker.nodeID {
                            Label(name(id), systemImage: "exclamationmark.triangle")
                        }
                        if let id = blocker.nodeID, let port = blocker.port, blocker.code == "workflow.plan.connectInput" {
                            let label = WorkflowHumanPresentation.port(port, nodeID: id, graph: draft.graph,
                                controller: controller, input: true, language: language)
                            Text(workflowText(language, "workflow.plan.connectInput", arguments: ["port": label]))
                        } else {
                            Text(workbenchIssueSummary(blocker, language: language))
                        }
                        Button(workflowText(language, "workflow.host.retry"), action: recheck)
                        if blocker.code == "state.failure.localModelDirectoryNotRegistered" {
                            Text(workflowText(language, "state.failure.installedModelRequiredForNode"))
                        }
                    }
                    if let blocker = draft.blocker, let code = blocker.code {
                        DisclosureGroup(consistencyText(language, "error.original")) {
                            Text(code).textSelection(.enabled)
                            let arguments = blocker.arguments ?? [:]
                            ForEach(arguments.keys.sorted(), id: \.self) { name in
                                Text(name + ": " + (arguments[name] ?? "")).textSelection(.enabled)
                            }
                        }
                    }
                    Text(options.batch ? text("batchFresh") : draft.mode == 0 ? text("reuseNote") : draft.mode == 1 ? text("singleNote") : text("boundaryNote"))
                        .font(.callout).foregroundStyle(.workbenchDetail)
                    if draft.mode != 0 { Text(workflowText(language, "workflow.dock.range." + String(draft.mode))).font(.subheadline) }
                    if draft.mode >= 1 || options.batch {
                        ForEach(Array(draft.slice.boundaries.enumerated()),id:\.offset) { _,boundary in boundaryPicker(boundary) }
                    }
                    DisclosureGroup(workflowText(language, "workflow.dock.steps")) {
                    let layers=WorkflowWorkspaceRunDraft.layers(draft.slice.plan)
                    ForEach(layers.indices,id:\.self) { index in
                        VStack(alignment:.leading,spacing:5) {
                            Text(workflowText(language, "metadata.panel.workspace.frontier", arguments: ["n": String(index + 1)])).font(.caption.weight(.semibold))
                            ForEach(layers[index]) { step in
                                HStack {
                                    let mark=draft.marks(batch: options.batch)[step.id]!
                                    Label(WorkflowHumanPresentation.name(step.node,in:draft.graph.nodes,language:language),systemImage:mark.icon)
                                    Text(mark.title(language)).font(.caption).foregroundStyle(.workbenchDetail)
                                        .help(mark.kind == .mayReuse ? text("mayReuse.help") : mark.title(language))
                                }
                                if let definition=controller.registry.definition(for:step.node,tools:draft.tools),let kind=definition.modelKind {
                                    let selected = step.node.parameters["modelID"]?.string ?? ""
                                    let choice = draft.selections.first { $0.path.isEmpty && $0.nodeID == step.id }?.resolution
                                    let modelID = choice != nil ? choice?.identity : (selected.isEmpty ? WorkflowPlanBinding.identity(for: step.node.operationID, kind: kind, defaults: draft.defaults) : selected)
                                    WorkbenchModelCard(definition:definition,modelID:modelID,choices:controller.modelChoices,
                                        status: choice?.blockerCode.map { workflowText(language, $0) }
                                            ?? workbenchModelReadinessText(readiness[modelID ?? ""] ?? .unknown, language: language),
                                        usingDefault: choice?.isAutomatic ?? selected.isEmpty)
                                }
                                let nested = WorkflowWorkspaceRunDraft.nestedSteps(step)
                                ForEach(nested.indices, id: \.self) { i in
                                    let row = nested[i]
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(workflowText(language, row.context)).font(.caption).foregroundStyle(.workbenchDetail)
                                        Text(WorkflowHumanPresentation.name(row.node, in: row.siblings, language: language))
                                        if let operation = controller.registry.definition(for: row.node, tools: draft.tools), let kind = operation.modelKind {
                                            Text(nestedTitle(row, definition: operation, kind: kind)).font(.caption)
                                        }
                                    }.padding(.leading, CGFloat(min(row.depth, 4)) * 12)
                                }
                            }
                        }.padding(8).frame(maxWidth:.infinity,alignment:.leading)
                    }
                    }
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        WorkflowTechnicalDetails(value:"\(draft.project) / \(draft.instance)\n\(draft.graph.id) / \(draft.graph.revision)\n\(draft.target)")
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            HStack {
                Button(workflowText(language, "workflow.dock.settings"), action: settings)
                Spacer()
                Button(options.batch ? text("batchStart") + " ×\(options.repetitions)" : text("submit"),systemImage:"play.fill") {
                    guard ready else { return }
                    let inputs=pins, isBatch=options.batch, count=options.repetitions, selectedSeed=options.seedStrategy
                    guard (!options.batch && draft.mode == 0) || inputs.count == draft.slice.boundaries.count else { return }
                    close()
                    Task {
                        guard draft.isCurrent(in:controller) else { controller.reportIssue(WorkflowIssue("Run plan changed", code: "metadata.panel.workspace.stalePlan"));return }
                        if isBatch {
                            do {
                                let id = try await controller.createBatchStage(selection: draft.selection, pins: inputs,
                                    repetitions: count, expectedGraphID: draft.graph.id, expectedRevision: draft.graph.revision, seedStrategy: selectedSeed)
                                await controller.runBatchStage(id)
                            } catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                        } else if draft.mode == 0 { await controller.run(target:draft.target,only:false) }
                        else { await controller.runScoped(draft.selection,pins:inputs,expectedGraphID:draft.graph.id,expectedRevision:draft.graph.revision) }
                    }
                }.buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(!ready || !controller.canEditCanvas || controller.isRunning || ((draft.mode >= 1 || options.batch) && pins.count != draft.slice.boundaries.count))
                    .accessibilityIdentifier("workflow-run-preview-submit")
            }.environment(\.workbenchActionHeight, 36)
        }.padding(WorkbenchDesign.Space.contentInset).buttonStyle(WorkbenchGlassButtonStyle())
            .onChange(of:options.choices, initial: true) { _,_ in
                var labels:[UUID:String]=[:]
                for boundary in draft.slice.boundaries {
                    if let choice=options.choices[key(boundary)],let run=controller.runs.first(where:{$0.id == choice.address.runID}) {
                        labels[boundary.sourceNodeID]=run.createdAt.formatted(date:.abbreviated,time:.shortened)
                    }
                }
                inputsChanged(labels)
            }
    }
    private func name(_ id:UUID)->String { draft.graph.nodes.first { $0.id == id }.map { WorkflowHumanPresentation.name($0,in:draft.graph.nodes,language:language) } ?? text("missing") }
    private func boundaryPicker(_ boundary:WorkflowScopeBoundary)->some View {
        let records=controller.historicalCalls(for:boundary)
        return VStack(alignment:.leading,spacing:6) {
            Text(name(boundary.sourceNodeID)+" · "+WorkflowHumanPresentation.port(boundary.sourcePort, nodeID: boundary.sourceNodeID, graph: draft.graph, controller: controller, input: false, language: language)+" → "+name(boundary.destinationNodeID)+" · "+WorkflowHumanPresentation.port(boundary.destinationPort, nodeID: boundary.destinationNodeID, graph: draft.graph, controller: controller, input: true, language: language)).font(.subheadline)
            WorkbenchPicker(text("chooseInput"),selection:Binding<UUID?>(get:{options.choices[key(boundary)]?.stepID},set:{ id in
                options.choices[key(boundary)]=records.first { $0.id == id }.map { .init(address:$0.address,stepID:$0.id) }
            })) {
                WorkbenchChoice(text("none"),value:UUID?.none)
                WorkbenchChoiceForEach(records) { call in
                    WorkbenchChoice((controller.runs.first { $0.id == call.address.runID }.map { WorkflowHumanPresentation.run($0,in:controller.runs,stages:controller.batchStages,language:language) } ?? text("missing"))+" · "+WorkflowHumanPresentation.call(call,in:records,language:language),value:Optional(call.id))
                }
            }.disabled(!current).help(text("historicalInput.help"))
            if let choice=options.choices[key(boundary)],let call=records.first(where:{$0.address == choice.address && $0.id == choice.stepID}),let value=call.step.outputs[boundary.sourcePort] {
                Button(text("previewInput"),systemImage:"arrow.up.right.square") { preview(value,choice,name(boundary.sourceNodeID),boundary.sourcePort) }
            }
        }.padding(8)
    }
}

struct WorkflowPlanBadge:View {
    let mark:WorkflowPlanMark
    let scale:CGFloat
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchModelReadiness) private var readiness
    var body:some View {
        RoundedRectangle(cornerRadius:13*scale,style:.continuous)
            .strokeBorder(mark.kind == .historicalInput ? Color.orange : Color.accentColor,style:StrokeStyle(lineWidth:2*scale,dash:mark.kind == .mayReuse ? [6*scale,4*scale] : []))
            .overlay(alignment:.bottom) {
                Label(mark.title(language),systemImage:mark.icon).font(.system(size:10*scale,weight:.semibold))
                    .padding(3*scale).background(.background,in:RoundedRectangle(cornerRadius:4*scale))
                    .offset(y:10*scale)
            }.allowsHitTesting(false).accessibilityLabel(mark.title(language))
    }
}
