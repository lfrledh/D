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
    var addModel: () -> Void
    var chooseNested: (WorkflowController.ScopedSelection) -> Void
    @ViewBuilder private func chooseNestedButton(_ item: WorkflowController.ScopedSelection) -> some View {
        Button(workflowText(language, item.resolution.source == .manual ?
            "quick.action.chooseModel" : "workflow.start.choosePreferred")) { chooseNested(item) }
            .disabled(!current || !controller.canEditCanvas)
    }
    private func requiresSelection(_ item: WorkflowController.ScopedSelection) -> Bool {
        guard !item.path.isEmpty, let reason = item.resolution.blocker else { return false }
        switch reason {
        case .ambiguous, .multipleInstallations: return true
        case .withdrawn, .unsupported, .unavailable, .notInstalled:
            // A stale preference can be replaced explicitly. Never replace the
            // model pinned in a saved node with a different model.
            return item.resolution.source == .project || item.resolution.source == .quick
        }
    }
    var chooseFolder: (() -> Void)?
    private func requirement(_ kind: WorkflowModelKind) -> String {
        let key = switch kind {
        case .text: "workflow.start.needsText"
        case .image: "workflow.start.needsImage"
        case .video: "workflow.start.needsVideo"
        case .music: "workflow.start.needsAudio"
        case .pitch: "workflow.start.needsPitch"
        }
        return workflowText(language, key)
    }
    private func missingKind(_ resolution: WorkflowModelResolution?) -> Bool {
        resolution?.blocker == .notInstalled || (resolution?.blocker == .unavailable &&
            resolution?.source != .manual)
    }

    @ViewBuilder private func addButton(_ kind: WorkflowModelKind) -> some View {
        Button(workflowText(language, "modelManagement.register"), action: addModel)
            .disabled(!current || !controller.canEditCanvas)
            .accessibilityIdentifier("workflow-add-model-" + kind.rawValue)
    }
    private var blockedKinds: [WorkflowModelKind] {
        guard let blocker = draft.blocker else { return [] }
        // Include only missing dependencies of the actual blocked step.
        // In particular a conditional branch that may never run is not a gate.
        let kinds = draft.selections.compactMap { item -> WorkflowModelKind? in
            guard let owner = blocker.nodeID, (item.path.first?.nodeID ?? item.nodeID) == owner,
                  missingKind(item.resolution), item.resolution.blockerCode == blocker.code else { return nil }
            return controller.registry.operation(item.operationID)?.definition.modelKind
        }
        return WorkflowModelKind.allCases.filter { kinds.contains($0) }
    }
    private func nestedModel(_ row: WorkflowWorkspaceRunDraft.NestedStep,
                             definition: WorkflowOperationDefinition, kind: WorkflowModelKind) -> (title: String, id: String?) {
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
        case .notInstalled: status = requirement(kind)
        case .withdrawn: status = workflowText(language, "model.availability.notInThisVersion")
        case .unavailable, .unsupported: status = workflowText(language, "model.failure.unavailable")
        case nil: status = choice?.isAutomatic == true ? consistencyText(language, "copy.usingDefault") : nil
        }
        let parts = [name, status].compactMap { $0 }
        return (parts.isEmpty ? workflowText(language, "workflow.validation.nodeModelSelectionRequired")
                               : parts.joined(separator: " · "), id)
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
    private var otherIssue: DIssue? {
        guard let issue = draft.blocker else { return nil }
        if issue.code == "workflow.issue.exportGrantRequired", !missingFolders.isEmpty { return nil }
        if let id = issue.nodeID, missingModels.contains(id),
           issue.code == "state.failure.installedModelRequiredForNode" || issue.code == "workflow.validation.nodeModelSelectionRequired" || issue.code == "state.failure.localModelDirectoryNotRegistered" { return nil }
        return issue
    }
    private var ready: Bool { current && draft.checkedBatch == options.batch && draft.blocker == nil && missingModels.isEmpty && missingFolders.isEmpty }
    private var submitDisabled: Bool {
        !ready || !controller.canEditCanvas || controller.isRunning ||
            ((draft.mode >= 1 || options.batch) && pins.count != draft.slice.boundaries.count)
    }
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
                let target = draft.mode == 0 ? workflowText(language, "workflow.plan.through",
                    arguments: ["node": name(draft.target)]) : name(draft.target)
                Text(target).lineLimit(2).help(target)
                Spacer()
                Button(text("close"), systemImage: "xmark", action: close).labelStyle(.iconOnly).help(text("close"))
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
                                if let item = draft.selections.first(where: { $0.path.isEmpty && $0.nodeID == id }),
                                   missingKind(item.resolution),
                                   let kind = controller.registry.operation(item.operationID)?.definition.modelKind {
                                    Text(name(id) + " · " + requirement(kind))
                                    Spacer()
                                    addButton(kind)
                                } else {
                                    Text(workflowText(language, "workflow.start.model", arguments: ["node": name(id)]))
                                    Spacer()
                                    Button(workflowText(language, "quick.action.chooseModel")) { chooseModel(id) }
                                        .disabled(!current || !controller.canEditCanvas)
                                }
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
                        if !blockedKinds.isEmpty {
                            ForEach(blockedKinds, id: \.rawValue) { kind in
                                HStack { Text(requirement(kind)); Spacer(); addButton(kind) }
                            }
                        } else if let id = blocker.nodeID, let port = blocker.port, blocker.code == "workflow.plan.connectInput" {
                            let label = WorkflowHumanPresentation.port(port, nodeID: id, graph: draft.graph,
                                controller: controller, input: true, language: language)
                            Text(workflowText(language, "workflow.plan.connectInput", arguments: ["port": label]))
                        } else {
                            Text(workbenchIssueSummary(blocker, language: language))
                        }
                        if let owner = blocker.nodeID,
                           let item = draft.selections.first(where: { $0.path.first?.nodeID == owner &&
                               requiresSelection($0) && $0.resolution.blockerCode == blocker.code }) {
                            chooseNestedButton(item)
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
                            Text(workflowText(language, "metadata.panel.workspace.frontier", arguments: ["n": String(index + 1)])).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
                            ForEach(layers[index]) { step in
                                HStack {
                                    let mark=draft.marks(batch: options.batch)[step.id]!
                                    Label(WorkflowHumanPresentation.name(step.node,in:draft.graph.nodes,language:language),systemImage:mark.icon)
                                    Text(mark.title(language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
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
                                        Text(workflowText(language, row.context)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                        Text(WorkflowHumanPresentation.name(row.node, in: row.siblings, language: language))
                                        if let operation = controller.registry.definition(for: row.node, tools: draft.tools), let kind = operation.modelKind {
                                            let selected = nestedModel(row, definition: operation, kind: kind)
                                            Text(selected.title).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                            ModelAttributionLink(operationID: operation.id, modelID: selected.id)
                                            if missingKind(row.resolution(in: draft.selections)) { addButton(kind) }
                                            if let item = draft.selections.first(where: { $0.path == row.path && $0.nodeID == row.node.id }),
                                                    requiresSelection(item) { chooseNestedButton(item) }
                                        }
                                    }.padding(.leading, CGFloat(min(row.depth, 4)) * 12)
                                }
                            }
                        }.padding(8).frame(maxWidth:.infinity,alignment:.leading)
                    }
                    }
                    WorkflowTechnicalDetails(value:"\(draft.project) / \(draft.instance)\n\(draft.graph.id) / \(draft.graph.revision)\n\(draft.target)")
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            HStack {
                Button(workflowText(language, "workflow.dock.settings"), action: settings)
                Spacer()
                let title = options.batch ? text("batchStart") + " ×\(options.repetitions)" : text("submit")
                Button(title, systemImage: "play.fill") {
                    guard !submitDisabled else { return }
                    let inputs=pins, isBatch=options.batch, count=options.repetitions, selectedSeed=options.seedStrategy
                    guard (!options.batch && draft.mode == 0) || inputs.count == draft.slice.boundaries.count else { return }
                    close()
                    Task {
                        guard draft.isCurrent(in:controller) else { controller.reportIssue(DIssue("Run plan changed", code: "metadata.panel.workspace.stalePlan"));return }
                        if isBatch {
                            do {
                                let id = try await controller.createBatchStage(selection: draft.selection, pins: inputs,
                                    repetitions: count, expectedGraphID: draft.graph.id, expectedRevision: draft.graph.revision, seedStrategy: selectedSeed)
                                await controller.runBatchStage(id)
                            } catch { controller.reportIssue(error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                        } else if draft.mode == 0 { await controller.run(target:draft.target,only:false) }
                        else { await controller.runScoped(draft.selection,pins:inputs,expectedGraphID:draft.graph.id,expectedRevision:draft.graph.revision) }
                    }
                }.buttonStyle(WorkbenchPrimaryButtonStyle())
                    .accessibilityIdentifier("workflow-run-preview-submit")
                    .disabledWorkbenchAction(submitDisabled, label: title,
                        help: draft.blocker.map { workbenchIssueSummary($0, language: language) } ?? title,
                        identifier: "workflow-run-preview-submit")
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
    var body:some View {
        // The plan lists the mark text. Keep the canvas outline and spoken
        // description without drawing a second label over the ports.
        RoundedRectangle(cornerRadius:13*scale,style:.continuous)
            .strokeBorder(mark.kind == .historicalInput ? Color.orange : Color.accentColor,style:StrokeStyle(lineWidth:2*scale,dash:mark.kind == .mayReuse ? [6*scale,4*scale] : []))
            .allowsHitTesting(false).accessibilityElement().accessibilityLabel(mark.title(language))
    }
}
