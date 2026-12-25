import Foundation

extension WorkflowArchive {
    var requiresLanguageVersion: Bool {
        assets.contains { ![WorkflowDataKind.text, .image].contains($0.reference.kind) } || tools != nil || runs.contains { run in
            run.planCheckpoint != nil || run.steps.contains { step in
                step.node.requiresLanguageVersion || step.humanTask != nil || (Array(step.inputs.values) + Array(step.outputs.values)).contains {
                    if case .data = $0 { true } else { false }
                }
            }
        } ||
        (graphs + runs.map(\.graph)).contains { graph in
            graph.interface != nil || graph.nodes.contains {
                $0.requiresLanguageVersion
            }
        }
    }
}

private extension WorkflowNode {
    var requiresLanguageVersion: Bool {
        control != nil || dataConfiguration != nil || operationID.hasPrefix("d.value.") ||
        operationID.hasPrefix("d.control.")
    }
}

/// Pure validation shared by the durable Store. Unknown source keys are retained read-only.
enum WorkflowArchiveInspection {
    /// Rebuild trusted plan structure from the frozen graph and versioned tools,
    /// never from the checkpoint being checked. Older M0 runs have no plan.
    static func validateRun(_ run: WorkflowRun, tools: [WorkflowToolDefinition], registry: WorkflowRegistry = .standard) throws {
        try validateProjection(run)
        guard run.planCheckpoint != nil else { return }
        _ = try scopeSource(run, tools: tools, registry: registry)
    }

    private static func validateProjection(_ run: WorkflowRun) throws {
        guard let checkpoint = run.planCheckpoint else { return }
        guard checkpoint.runID == run.id,
              checkpoint.records.filter({ $0.address.path.count == 1 }).map(\.step) == run.steps else {
            throw WorkflowIssue("运行身份或顶层步骤投影与恢复点不符。", code: "workflow.issue.runCheckpointMismatch")
        }
    }

    static func scopeSource(_ run: WorkflowRun, tools: [WorkflowToolDefinition], registry: WorkflowRegistry = .standard) throws -> WorkflowScopeSource {
        guard let checkpoint = run.planCheckpoint, checkpoint.runID == run.id else { throw WorkflowIssue("历史运行没有可验证的结构化恢复点。", code: "workflow.issue.historicalCheckpointMissing") }
        let selection: WorkflowGraphSelection
        if let scope = run.scope {
            guard scope.version == 1 else { throw WorkflowIssue("未知的局部运行版本；保持原记录。", code: "workflow.issue.unknownPartialRunVersion") }
            selection = scope.selection
            let target: UUID
            switch selection {
            case .through(let id), .only(let id), .downstream(let id, _): target = id
            }
            guard target == run.targetNodeID else { throw WorkflowIssue("局部运行锚点与记录不符。", code: "workflow.issue.partialRunAnchorMismatch") }
            let plan = try WorkflowScopePlanner.rebuild(graph: run.graph, selection: selection,
                modelDefaults: checkpoint.modelDefaults ?? [:], tools: tools, registry: registry)
            try WorkflowCheckpointValidation.validate(checkpoint, expected: plan, registry: registry)
            return .init(graph: run.graph, selection: selection, checkpoint: checkpoint)
        }
        let compiler = WorkflowPlanCompiler(registry: registry)
        // These are the two persisted run scopes currently offered by the controller.
        // Exact comparison includes topology, interfaces, signatures and nested tools.
        var matched: (plan: WorkflowPlan, selection: WorkflowGraphSelection)?
        for only in [false, true] {
            let compiled = try compiler.compile(run.graph, tools: tools, target: run.targetNodeID, only: only)
            let bound = try WorkflowPlanBinding.freeze(compiled, defaults: checkpoint.modelDefaults ?? [:], registry: registry)
            if bound == checkpoint.plan {
                matched = (bound, only ? .only(run.targetNodeID) : .through(run.targetNodeID))
                break
            }
        }
        guard let matched else { throw WorkflowIssue("恢复计划与已保存的流程、工具版本或运行范围不符。", code: "workflow.issue.recoveryPlanMismatch") }
        try WorkflowCheckpointValidation.validate(checkpoint, expected: matched.plan, registry: registry)
        selection = matched.selection
        return .init(graph: run.graph, selection: selection, checkpoint: checkpoint)
    }

    /// References are an acyclic history, not permission to trust edited checkpoint inputs.
    /// Returns the number of distinct frozen sources rebuilt. The cache exists only
    /// inside this validation of immutable runs/tools; no trust survives a save.
    @discardableResult
    static func validateScopeHistory(_ runs: [WorkflowRun], tools: [WorkflowToolDefinition], registry: WorkflowRegistry = .standard) throws -> Int {
        guard Set(runs.map(\.id)).count == runs.count else { throw WorkflowIssue("重复运行身份。", code: "workflow.issue.duplicateRunIdentity") }
        try WorkflowBatchValidation.validateParents(runs, registry: registry)
        let byID = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
        var validated: [UUID: WorkflowScopeSource] = [:]
        func source(_ run: WorkflowRun) throws -> WorkflowScopeSource {
            if let result = validated[run.id] { return result }
            try validateProjection(run)
            let result = try scopeSource(run, tools: tools, registry: registry)
            validated[run.id] = result
            return result
        }
        var visiting = Set<UUID>(), done = Set<UUID>()
        func visit(_ run: WorkflowRun) throws {
            if done.contains(run.id) { return }
            guard visiting.insert(run.id).inserted else { throw WorkflowIssue("运行来源形成循环。", code: "workflow.issue.runProvenanceCycle") }
            defer { visiting.remove(run.id) }
            guard visiting.count <= 256 else { throw WorkflowIssue("历史派生链超过 256 层；请从新流程开始。", code: "workflow.issue.historicalDerivationDepth") }
            if run.planCheckpoint != nil { _ = try source(run) }
            guard let scope = run.scope else { done.insert(run.id); return }
            let destination = try source(run)
            let dependencyIDs = Set(scope.historicalInputs.map { $0.sourceCall.address.runID } + [scope.originCall?.address.runID].compactMap { $0 })
            var sources: [WorkflowScopeSource] = []
            for id in dependencyIDs {
                guard let original = byID[id] else { throw WorkflowIssue("局部运行引用的原历史已缺失。", code: "workflow.issue.partialRunHistoryMissing") }
                try visit(original)
                sources.append(try source(original))
            }
            if let origin = scope.originCall {
                guard scope.historicalInputs.isEmpty, scope.recomputeSelected,
                      case .only = scope.selection,
                      let source = sources.first(where: { $0.checkpoint.runID == origin.address.runID }) else {
                    throw WorkflowIssue("具体调用的派生范围或来源不符。", code: "workflow.issue.concreteCallScopeMismatch")
                }
                let resolved = try WorkflowScopePlanner.resolveRetainedCall(origin, source: source, tools: tools, registry: registry)
                guard resolved.graph == run.graph, resolved.plan == destination.checkpoint.plan,
                      resolved.arguments == destination.checkpoint.arguments,
                      resolved.externalInputs == destination.checkpoint.externalInputs else {
                    throw WorkflowIssue("派生调用的输入与原调用快照不符。", code: "workflow.issue.derivedCallInputMismatch")
                }
            } else {
                let inputs = try WorkflowScopePlanner.resolveHistoricalInputs(scope.historicalInputs, destination: destination,
                    sources: sources, tools: tools, registry: registry)
                guard inputs == destination.checkpoint.externalInputs else { throw WorkflowIssue("边界输入与固定的历史产物不符。", code: "workflow.issue.boundaryHistoricalOutputMismatch") }
            }
            done.insert(run.id)
        }
        for run in runs { try visit(run) }
        return validated.count
    }

    static func containsUnknownFields(original: Data, decoded: WorkflowArchive) throws -> Bool {
        // A byte-identical round trip proves that no fields were discarded.
        // Avoid materializing two large object trees for canonical store output.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let roundTrip = try encoder.encode(decoded)
        if original == roundTrip { return false }
        let source = try JSONSerialization.jsonObject(with: original)
        let encoded = try JSONSerialization.jsonObject(with: roundTrip)
        func unknown(_ source: Any, _ known: Any, path: [String], depth: Int) throws -> Bool {
            guard depth <= 192 else { throw WorkflowIssue("流程数据层级过深。", code: "workflow.issue.workflowDataDepth") }
            if let object = source as? [String: Any], let recognized = known as? [String: Any] {
                for (key, value) in object {
                    guard let counterpart = recognized[key] else {
                        // Explicit null is not an unknown property if a known optional omitted it.
                        // Conservatively preserve it read-only rather than guessing the schema.
                        return true
                    }
                    if try unknown(value, counterpart, path: path + [key], depth: depth + 1) { return true }
                }
            } else if let items = source as? [Any], let counterparts = known as? [Any] {
                guard items.count == counterparts.count else { return true }
                // These schema fields are Sets, not UUID-keyed dictionary pairs.
                // Decode/encode may reorder them, including a two-UUID set.
                if path.count == 2, path[0] == "assetCollection",
                   ["legacyAssetIDs", "legacyRuntimeKeys", "excluded"].contains(path[1]) {
                    guard let values = items as? [String], let expected = counterparts as? [String],
                          Set(values).count == values.count, Set(expected).count == expected.count else { return true }
                    if path[1] == "legacyAssetIDs" {
                        let ids = values.compactMap(UUID.init(uuidString:)), knownIDs = expected.compactMap(UUID.init(uuidString:))
                        guard ids.count == values.count, knownIDs.count == expected.count,
                              Set(ids).count == ids.count else { return true }
                        return Set(ids) != Set(knownIDs)
                    }
                    return Set(values) != Set(expected)
                }
                // Codable represents non-string-key dictionaries as alternating key/value arrays.
                // Dictionary iteration order is not a semantic change (checkpoint inputs use UUID keys).
                let dictionaryField = path == ["runs", "*", "planCheckpoint", "externalInputs"] ||
                    path == ["runs", "*", "batchParent", "stepIDs"]
                let pairs = dictionaryField && items.count.isMultiple(of: 2) && !items.isEmpty &&
                    stride(from: 0, to: items.count, by: 2).allSatisfy { index in
                        (items[index] as? String).flatMap(UUID.init(uuidString:)) != nil &&
                        (counterparts[index] as? String).flatMap(UUID.init(uuidString:)) != nil
                    }
                if pairs {
                    for index in stride(from: 0, to: items.count, by: 2) {
                        guard let target = stride(from: 0, to: counterparts.count, by: 2).first(where: {
                            counterparts[$0] as? String == items[index] as? String
                        }) else { return true }
                        if try unknown(items[index + 1], counterparts[target + 1], path: path + ["*"], depth: depth + 1) { return true }
                    }
                    return false
                }
                for (a, b) in zip(items, counterparts) where try unknown(a, b, path: path + ["*"], depth: depth + 1) { return true }
            }
            return false
        }
        return try unknown(source, encoded, path: [], depth: 0)
    }

    static func unknownOperation(in data: Data, registry: WorkflowRegistry = .standard) throws -> String? {
        func visit(_ value: Any, depth: Int) throws -> String? {
            guard depth <= 192 else { throw WorkflowIssue("流程数据层级过深。", code: "workflow.issue.workflowDataDepth") }
            if let object = value as? [String: Any] {
                if let id = object["operationID"] as? String, let version = object["definitionVersion"] as? Int {
                    guard let op = registry.operation(id), op.definition.version == version else { return "\(id) v\(version)" }
                }
                for value in object.values { if let issue = try visit(value, depth: depth + 1) { return issue } }
            } else if let items = value as? [Any] {
                for value in items { if let issue = try visit(value, depth: depth + 1) { return issue } }
            }
            return nil
        }
        return try visit(JSONSerialization.jsonObject(with: data), depth: 0)
    }

    static func validateStructure(_ archive: WorkflowArchive) throws {
        guard archive.version >= 2 || !archive.requiresLanguageVersion else {
            throw WorkflowIssue("新语言数据必须使用流程格式 v2；不能写入旧格式。", code: "workflow.issue.languageFormatVersion")
        }
        guard archive.version >= 3 || (archive.batchStages == nil && !archive.runs.contains(where: { $0.batchParent != nil })) else { throw WorkflowIssue("批次需要流程格式 v3。", code: "workflow.issue.batchFormatVersion") }
        try WorkflowBatchValidation.validate(archive.batchStages ?? [], runs: archive.runs)
        if let submissions = archive.containerSubmissions {
            guard archive.version >= 4, submissions.count <= ProjectStorageBudget.workflowRuns,
                  Set(submissions.map(\.id)).count == submissions.count,
                  Set(submissions.map { $0.scope.key }).count == submissions.count else { throw WorkflowIssue("Invalid container submission ledger.", code: "workflow.validation.containerLedgerInvalid") }
            let byRun = Dictionary(archive.runs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let byStage = Dictionary((archive.batchStages ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for submission in submissions {
                guard (submission.scope.stageID == nil) != (submission.scope.runID == nil), !submission.scope.path.isEmpty else { throw WorkflowIssue("Container scope must identify exactly one stage or run.", code: "workflow.validation.containerScopeInvalid") }
                guard (1...64).contains(submission.repetitions), !submission.choices.isEmpty,
                      Set(submission.choices.map { $0.call.stepID }).count == submission.choices.count else { throw WorkflowIssue("Invalid container submission choices.", code: "workflow.validation.containerChoicesInvalid") }
                for choice in submission.choices {
                    guard let run = byRun[choice.call.address.runID],
                          let call = run.planCheckpoint?.records.first(where: { $0.address == choice.call.address && $0.id == choice.call.stepID }),
                          call.address.path == submission.scope.path,
                          call.step.decision?.selectedItemIDs == choice.selectedIDs else { throw WorkflowIssue("Container submission lost its exact decision.", code: "workflow.validation.containerDecisionMissing") }
                    if let stageID = submission.scope.stageID {
                        guard byStage[stageID]?.attempts.contains(where: { $0.runID == run.id }) == true else { throw WorkflowIssue("Container submission crossed stages.", code: "workflow.validation.containerStageMismatch") }
                    } else if submission.scope.runID != run.id { throw WorkflowIssue("Container submission crossed runs.", code: "workflow.validation.containerRunMismatch") }
                }
                if let nextID = submission.nextStageID {
                    let parents = submission.choices.filter { !$0.selectedIDs.isEmpty }.map { $0.call.address.runID }
                    guard let next = byStage[nextID],
                          next.parentRunIDs == parents, next.repetitions == submission.repetitions,
                          next.seedStrategy == submission.seedStrategy else { throw WorkflowIssue("Container continuation differs from its saved intent.", code: "workflow.validation.containerIntentMismatch") }
                }
            }
        }
        let tools = archive.tools ?? []
        guard tools.count <= 256, Set(tools.map { "\($0.id):\($0.version)" }).count == tools.count else {
            throw WorkflowIssue("工具版本重复或数量超限。", code: "workflow.issue.toolVersionCount")
        }
        var count = 0
        func graph(_ value: WorkflowGraph, depth: Int) throws {
            guard depth <= 16 else { throw WorkflowIssue("局部流程超过 16 层。", code: "workflow.issue.localWorkflowDepth") }
            try WorkflowRegistry.standard.validate(value, tools: tools)
            if let source = value.toolSource {
                guard let exact = tools.first(where: { $0.id == source.id && $0.version == source.version }),
                      try WorkflowPlanCompiler.digest(exact) == source.digest else {
                    throw WorkflowIssue("编辑副本的来源工具版本已缺失或改变。", code: "workflow.issue.editingSourceToolChanged")
                }
            }
            count += value.nodes.count
            guard count <= 65_536 else { throw WorkflowIssue("流程存储节点总数超过预算。", code: "workflow.issue.storedWorkflowNodeBudget") }
            if let interface = value.interface {
                try WorkflowDataSchema.record(interface.inputs).validateDefinition()
                guard Set(interface.outputs.map(\.name)).count == interface.outputs.count,
                      interface.outputs.count <= 256 else { throw WorkflowIssue("工具输出名称重复或超限。", code: "workflow.issue.toolOutputNamesInvalid") }
                for output in interface.outputs {
                    guard !output.name.isEmpty, value.nodes.contains(where: { $0.id == output.nodeID }) else {
                        throw WorkflowIssue("工具输出未指向局部节点。", code: "workflow.issue.toolOutputNodeMissing")
                    }
                    try output.schema.validateDefinition()
                }
            }
            for node in value.nodes {
                if let config = node.dataConfiguration {
                    try config.schema?.validateDefinition()
                    try config.value?.validate()
                    try WorkflowDataSchema.record(config.fields).validateDefinition()
                    guard config.path.count <= 24, config.rules.count <= 256, config.items.count <= 4096 else {
                        throw WorkflowIssue("节点数据配置超过预算。", nodeID: node.id, code: "workflow.validation.nodeDataBudgetExceeded")
                    }
                    for item in config.items { try item.value.validate() }
                    for rule in config.rules { try rule.value?.validate() }
                }
                switch node.control {
                case .branch(let predicate, let yes, let no):
                    try predicate.value?.validate(); try graph(yes, depth: depth + 1); try graph(no, depth: depth + 1)
                case .map(let body, _): try graph(body, depth: depth + 1)
                case .loop(let body, let schema, let maximum, let until):
                    guard (1...1000).contains(maximum) else { throw WorkflowIssue("循环上限必须为 1—1000。", code: "workflow.issue.loopLimitRange") }
                    try schema.validateDefinition(); try until.value?.validate(); try graph(body, depth: depth + 1)
                case .invoke(let reference):
                    guard reference.version > 0, reference.digest.count == 64,
                          reference.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                        throw WorkflowIssue("工具引用版本或摘要无效。", code: "workflow.issue.toolReferenceInvalid")
                    }
                case nil: break
                }
            }
        }
        for item in archive.graphs + archive.runs.map(\.graph) + tools.map(\.graph) { try graph(item, depth: 0) }
        for tool in tools {
            try tool.registration?.validate(interface: tool.graph.interface ?? .init())
            guard tool.version > 0, !tool.name.isEmpty, tool.graph.interface != nil else { throw WorkflowIssue("工具缺少版本或接口。", code: "workflow.issue.toolInterfaceMissing") }
        }
    }
}
