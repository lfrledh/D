import Foundation
import DInference

public struct WorkflowRegistry: Sendable {
    private static let maximumNodes = 1_024
    private static let maximumConnections = 8_192
    private static let maximumTextBytes = 1_048_576

    private let orderedOperations: [WorkflowOperation]
    private let operationsByID: [String: WorkflowOperation]
    private let compiledText: @Sendable (WorkflowNode) -> CompiledTextRegistration?

    public init(operations: [WorkflowOperation]) throws {
        try self.init(operations: operations, internalOperations: [])
    }

    private init(operations: [WorkflowOperation], internalOperations: [WorkflowOperation]) throws {
        try self.init(operations: operations, internalOperations: internalOperations) { node in
            if node.operationID == "d.text.rewrite" {
                guard let identity = node.parameters["modelID"]?.string else { return nil }
                return CompiledTextRegistration.identity(identity)
            }
            return CompiledTextRegistration.operation(node.operationID)
        }
    }

    init(operations: [WorkflowOperation], internalOperations: [WorkflowOperation] = [],
         compiledText: @escaping @Sendable (WorkflowNode) -> CompiledTextRegistration?) throws {
        self.compiledText = compiledText
        var table: [String: WorkflowOperation] = [:]
        for operation in operations + internalOperations {
            let definition = operation.definition
            guard !definition.id.isEmpty else { throw DIssue(code: "workflow.issue.emptyOperationID") }
            guard table[definition.id] == nil else {
                throw DIssue(code: "workflow.issue.duplicateOperationID", arguments: ["id": String(describing: definition.id)])
            }
            try Self.validateSchema(definition)
            table[definition.id] = operation
        }
        orderedOperations = operations
        operationsByID = table
    }

    public static let standard: WorkflowRegistry = {
        do {
            let declared = try DeclaredModel.routes.map { try $0.operation() }
            return try WorkflowRegistry(operations: WorkflowBuiltins.operations + declared)
        }
        catch { preconditionFailure("内置工作流注册无效：\(error.localizedDescription)") }
    }()

    public var definitions: [WorkflowOperationDefinition] { orderedOperations.map(\.definition) }

    /// Unlisted operations may resolve for saved execution without being insertable.
    func isInternalOnly(_ id: String) -> Bool {
        operationsByID[id] != nil && !orderedOperations.contains { $0.definition.id == id }
    }

    public func operation(_ id: String) -> WorkflowOperation? { operationsByID[id] }

    /// Inspect selected operations only. A disconnected node remains editable.
    func connectionIssue(for node: WorkflowNode, present ports: Set<String>, owner: UUID,
                         tools: [WorkflowToolDefinition]) -> DIssue? {
        do throws(DIssue) {
            if let issue = DeclaredFieldRules.inlineScoreIssue(node, present: ports) { throw issue }
            try DeclaredFieldRules.checkConnections(node, present: ports)
        } catch var issue {
            issue.nodeID = owner
            return issue
        }
        if let port = definition(for: node, tools: tools)?.inputs.first(where: { $0.required && !ports.contains($0.id) }) {
            return DIssue("Missing required connection", nodeID: owner, port: port.id,
                                 code: "workflow.plan.connectInput")
        }
        return nil
    }

    /// Project the instance's typed interface; display strings never define validation.
    public func definition(for node: WorkflowNode, tools: [WorkflowToolDefinition] = [],
                           inferred: [UUID: [WorkflowDataKind]] = [:]) -> WorkflowOperationDefinition? {
        guard var result = operation(node.operationID)?.definition else { return nil }
        if CreativeControl.role(for: node, field: "x") == .position, node.parameters["verticalAnchor"] == nil {
            result.fields.removeAll { $0.id == "verticalAnchor" }
        }
        // Preserve frozen, frame-accurate pre-release edits. Do not infer
        // a frame rate from a filename or from an unrelated output.
        if node.operationID == MovieEdit.trim.rawValue,
           Set(node.parameters.keys) == ["startFrame", "endFrame"] {
            result.fields = [.init("startFrame", "Start frame", .integer, .integer(0)),
                             .init("endFrame", "End frame (exclusive)", .integer, .integer(1))]
        }
        if result.modelKind == .text, let model = compiledText(node) {
            if node.operationID == "d.text.rewrite" {
                // Project defaults and choices without changing any frozen node values.
                let parameters = WorkflowLanguageOperations.compiledParameters(model)
                result.fields = result.fields.map { field in
                    parameters.first { $0.id == field.id } ?? field
                }
            } else if let index = result.outputs.firstIndex(where: { $0.id == "output" }) {
                let schema: WorkflowDataSchema? = node.parameters["outputMode"] == .text("json")
                    ? node.dataConfiguration?.schema : .text
                if let schema, (try? WorkflowStructuredText.validateSchema(schema)) != nil {
                    result.outputs[index] = .init("output", result.outputs[index].title, kinds: schema.portKinds)
                } else {
                    result.outputs.remove(at: index)
                }
            }
        }
        // These fields preserve exact settings from existing project documents.
        // Historical nodes without them retain their original schema and meaning.
        if WorkflowModelRoutes.isImage(node.operationID), node.parameters["randomSeed"] != nil {
            result.fields.append(.init("randomSeed", "随机种子", .flag, .flag(false)))
        }
        if WorkflowModelRoutes.isImage(node.operationID),
           node.parameters["projectImageProfile"] != nil || node.parameters["projectImageProfileRevision"] != nil {
            result.fields.append(.init("projectImageProfile", "执行配方", .text(multiline: false), .text("")))
            result.fields.append(.init("projectImageProfileRevision", "配方版本", .integer, .integer(1)))
        }
        if node.operationID == "d.video.generate" {
            if node.parameters["frameRateDenominator"] != nil {
                result.fields.append(.init("frameRateDenominator", "帧率分母", .integer, .integer(1)))
            }
            if node.parameters["memoryBudgetMiBText"] != nil {
                // Keep a conflicting GiB value visible and reject it at admission.
                if node.parameters["memoryBudgetGiB"] == nil {
                    result.fields.removeAll { $0.id == "memoryBudgetGiB" }
                }
                result.fields.append(.init("memoryBudgetMiBText", "内存预算 MiB", .text(multiline: false), .text("")))
            }
        }
        if ["d.value.record", "d.value.list", "d.control.invoke"].contains(node.operationID) {
            result.inputs = (node.dataConfiguration?.fields ?? []).map {
                .init($0.name, $0.name, kinds: $0.type.portKinds, required: $0.required)
            }
        }
        if node.operationID == "d.asset.reference", node.assetReference?.kind == .vector {
            result.outputs = result.outputs.map {
                .init($0.id, $0.title, kinds: [.vector], required: $0.required, assetListKind: $0.assetListKind)
            }
        }
        if WorkflowAssetContainer.hasSelectableInput(node.operationID) {
            let raw = node.parameters["kind"]?.string
            if let kinds = raw == "auto" ? inferred[node.id] : raw.flatMap(WorkflowDataKind.init(rawValue:)).map({ [$0] }) {
                result.inputs = [.init("input", "资产", kinds: kinds)]
                result.outputs = [.init("output", "资产", kinds: kinds)]
            }
        }
        if node.operationID == WorkflowAssetContainer.sourceID {
            if node.librarySources != nil {
                result.outputs = node.parameters["kind"]?.string.flatMap(WorkflowDataKind.init(rawValue:)).map { [.init("output", "资产", kinds: [$0])] } ?? []
            } else if let value = node.dataConfiguration?.value {
                result.outputs = [.init("output", "资产", kinds: [value.kind])]
            } else if let items = node.dataConfiguration?.items, let schema = items.first?.value.schema,
                      items.allSatisfy({ $0.value.schema == schema }) {
                result.outputs = [.init("output", "资产列表", kinds: [.list])]
            } else { result.outputs = [] } // A mixed preview never invents an Any port.
        }
        if node.operationID == "d.value.input", let value = node.dataConfiguration?.value {
            result.outputs = [.init("output", "值", kinds: [value.kind])]
        }
        if node.operationID == "d.value.field", let type = node.dataConfiguration?.schema {
            result.outputs = [.init("output", "字段", kinds: type.portKinds)]
        }
        if node.operationID == "d.value.validate", node.dataConfiguration?.validationInputFormat == .jsonText {
            result.inputs = [.init("input", "JSON text", kinds: [.text])]
        }
        if case .invoke(let reference) = node.control,
           let tool = tools.first(where: { $0.id == reference.id && $0.version == reference.version }),
           let interface = tool.graph.interface {
            result.inputs = interface.inputs.map { .init($0.name, tool.registration?.inputLabels[$0.name] ?? $0.name, kinds: $0.type.portKinds, required: $0.required) }
            result.outputs = interface.outputs.map { .init($0.name, tool.registration?.outputLabels[$0.name] ?? $0.name, kinds: $0.schema.portKinds) }
        }
        return result
    }

    /// Only called on an unedited node. Never substitute defaults during
    /// decoding, changing a model on an existing draft, or replaying a request.
    func setInitialModel(_ modelID: String, on node: inout WorkflowNode) {
        node.parameters["modelID"] = .text(modelID)
        guard node.operationID == "d.text.rewrite", let spec = compiledText(node), spec.rewrite else { return }
        for field in WorkflowLanguageOperations.compiledParameters(spec)
        where node.parameters[field.id] != nil && field.id != "modelID" {
            node.parameters[field.id] = field.defaultValue
        }
    }

    public func validate(_ node: WorkflowNode) throws {
        try validate(node, ordered: WorkflowModelRoutes.acceptsOrderedMessages(node.operationID))
    }

    // Read-only validators for signed, previously shipped chat declarations.
    // A project cannot supply a schema or re-enable an unavailable operation.
    private static let historicalChat = Result<[String: [String: WorkflowRegistry]], Error> {
        let bundle = Bundle.module
        guard let url = bundle.url(forResource: "archived-chat-declarations", withExtension: "json")
        else { return [:] }
        let specs = try JSONDecoder().decode([EngineDeclaration].self, from: Data(contentsOf: url))
        var known = [String: [String: WorkflowRegistry]]()
        for model in specs where model.commandOnly != true {
            for schema in model.tasks {
                let route = DeclaredModel(model: model, schema: schema)
                guard route.chatReady else { continue }
                guard known[route.id]?[route.identity] == nil else { throw DIssue(code: "workflow.issue.modelIdentityMismatch") }
                let op = try route.operation()
                let readOnly = WorkflowOperation(definition: op.definition, validate: op.validate) { _, _ in
                    throw DIssue(code: "model.availability.notInThisVersion")
                }
                known[route.id, default: [:]][route.identity] = try WorkflowRegistry(operations: [readOnly])
            }
        }
        return known
    }

    static func validateHistoricalChat(_ node: WorkflowNode) throws {
        guard let id = node.parameters["modelID"]?.string,
              let validator = try historicalChat.get()[node.operationID]?[id] else {
            throw DIssue(code: "workflow.issue.modelIdentityMismatch")
        }
        try validator.validate(node, ordered: true)
    }

    private func validate(_ node: WorkflowNode, ordered: Bool) throws {
        guard let operation = operationsByID[node.operationID] else {
            throw DIssue(nodeID: node.id, code: "workflow.validation.namedUnknownOperation", arguments: ["operationID": String(describing: node.operationID)])
        }
        let definition = definition(for: node) ?? operation.definition
        guard node.definitionVersion == definition.version else {
            throw DIssue(
                nodeID: node.id
            , code: "workflow.validation.unsupportedOperationVersion", arguments: ["operationID": String(describing: node.operationID), "savedVersion": String(describing: node.definitionVersion), "currentVersion": String(describing: definition.version)])
        }

        if node.dataConfiguration?.modelEdits != nil {
            guard case .invoke = node.control else {
                throw DIssue("Tool reference required.", nodeID: node.id, code: "workflow.validation.invokeOperationMismatch")
            }
        }
        let textModel = definition.modelKind == .text ? compiledText(node) : nil
        let fields = Dictionary(uniqueKeysWithValues: definition.fields.map { ($0.id, $0) })
        for key in node.parameters.keys where fields[key] == nil {
            throw DIssue(nodeID: node.id, code: "workflow.validation.unknownField", arguments: ["fieldID": String(describing: key)])
        }
        for field in definition.fields {
            guard let value = node.parameters[field.id] else {
                if node.operationID == "d.model.language", field.id == "thinking" { continue }
                // Earlier N11 v1 nodes predate the optional cardinality constraint.
                // Preserve their stored parameters/signatures; missing means unrestricted.
                if node.operationID == "d.value.validate", field.id == "expectedItemCount" { continue }
                if WorkflowModelRoutes.isImage(node.operationID), ["loadingStrategy", "memoryBudgetGiB", "referenceAutoFit"].contains(field.id) { continue }
                if node.operationID == WorkflowModelRoutes.ace, ["loadingStrategy", "memoryBudgetGiB"].contains(field.id) { continue }
                // N25 defaults affect only newly created nodes. Missing stored
                // fields retain the old fixed request; no history is rewritten.
                if textModel == nil, ["d.model.language", "d.text.rewrite"].contains(node.operationID),
                   ["loadingStrategy", "memoryBudgetGiB"].contains(field.id) { continue }
                if ["d.video.generate", "d.music.generate"].contains(node.operationID), field.id == "loadingStrategy" { continue }
                if field.id == "memoryStrategySelection",
                   ExternalVideoExecutionProfile.allCases.contains(where: { "d.video." + $0.rawValue == node.operationID }) { continue }
                if textModel == nil, ordered,
                   WorkflowLanguageMessageForm.optionalFields.contains(field.id) { continue }
                throw DIssue(nodeID: node.id, code: "workflow.validation.requiredFieldMissing", arguments: ["fieldID": String(describing: field.id)])
            }
            let orderedMessages = field.id == "messagesJSON" && definition.modelKind == .text &&
                (textModel?.orderedMessages ?? ordered)
            try Self.validate(value, for: field, nodeID: node.id, orderedMessages: orderedMessages)
        }
        try operation.validate(node)
        if node.operationID == "d.text.rewrite", let textModel {
            try WorkflowLanguageOperations.validateCompiledParameters(node, contract: textModel)
        }
    }

    public func validate(_ graph: WorkflowGraph, tools: [WorkflowToolDefinition] = []) throws {
        guard graph.nodes.count <= Self.maximumNodes else {
            throw DIssue(code: "workflow.issue.graphNodeLimit", arguments: ["maximumNodes": String(describing: Self.maximumNodes)])
        }
        guard graph.connections.count <= Self.maximumConnections else {
            throw DIssue(code: "workflow.issue.graphConnectionLimit", arguments: ["maximumConnections": String(describing: Self.maximumConnections)])
        }

        let nodeIDs = Set(graph.nodes.map(\.id))
        guard nodeIDs.count == graph.nodes.count else { throw DIssue(code: "workflow.issue.duplicateNodeIdentity") }
        let connectionIDs = Set(graph.connections.map(\.id))
        guard connectionIDs.count == graph.connections.count else { throw DIssue(code: "workflow.issue.duplicateConnectionIdentity") }
        let layoutIDs = Set(graph.layout.map(\.nodeID))
        guard layoutIDs.count == graph.layout.count else { throw DIssue(code: "workflow.issue.duplicateNodeLayout") }
        guard graph.layout.allSatisfy({ item in
            item.x.isFinite && item.y.isFinite && (item.width.map { $0.isFinite && (300...1200).contains($0) } ?? true)
                && (item.height.map { $0.isFinite && (280...1000).contains($0) } ?? true)
        }) else { throw DIssue("Invalid node presentation size.", code: "workflow.validation.nodePresentationSizeInvalid") }
        guard layoutIDs.isSubset(of: nodeIDs) else { throw DIssue(code: "workflow.issue.layoutNodeMissing") }

        for node in graph.nodes { try validate(node) }
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var occupiedInputs = Set<TargetPort>()
        var outgoing: [UUID: [UUID]] = [:]
        var indegree = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, 0) })

        let inferred = inferredContainerKinds(in: graph, tools: tools)
        for connection in graph.connections {
            guard let source = nodes[connection.sourceNode] else {
                throw DIssue(code: "workflow.issue.connectionSourceMissing")
            }
            guard let target = nodes[connection.targetNode] else {
                throw DIssue(code: "workflow.issue.connectionTargetMissing")
            }
            guard let sourceDefinition = definition(for: source, tools: tools, inferred: inferred),
                  let output = sourceDefinition.outputs.first(where: { $0.id == connection.sourcePort }) else {
                throw DIssue(nodeID: source.id, port: connection.sourcePort, code: "workflow.validation.sourcePortMissing")
            }
            guard let targetDefinition = definition(for: target, tools: tools, inferred: inferred),
                  let input = targetDefinition.inputs.first(where: { $0.id == connection.targetPort }) else {
                throw DIssue(nodeID: target.id, port: connection.targetPort, code: "workflow.validation.targetPortMissing")
            }
            guard !Set(output.kinds).isDisjoint(with: input.kinds) else {
                throw DIssue(nodeID: target.id, port: input.id, code: "workflow.validation.connectionTypeMismatch")
            }
            guard occupiedInputs.insert(TargetPort(nodeID: target.id, port: input.id)).inserted else {
                throw DIssue(nodeID: target.id, port: input.id, code: "workflow.validation.multipleInputSources")
            }
            outgoing[source.id, default: []].append(target.id)
            indegree[target.id, default: 0] += 1
        }

        var ready = indegree.compactMap { $0.value == 0 ? $0.key : nil }.sorted(by: Self.uuidOrder)
        var visited = 0
        while !ready.isEmpty {
            let current = ready.removeFirst()
            visited += 1
            for next in (outgoing[current] ?? []).sorted(by: Self.uuidOrder) {
                indegree[next, default: 0] -= 1
                if indegree[next] == 0 {
                    ready.append(next)
                    ready.sort(by: Self.uuidOrder)
                }
            }
        }
        guard visited == graph.nodes.count else { throw DIssue(code: "workflow.issue.graphCycle") }
    }

    public func plan(_ graph: WorkflowGraph, target: UUID, only: Bool, tools: [WorkflowToolDefinition] = []) throws -> [UUID] {
        try validate(graph, tools: tools)
        return try plannedOrder(graph, target: target, only: only,
            incoming: Dictionary(grouping: graph.connections, by: \.targetNode))
    }

    private func plannedOrder(_ graph: WorkflowGraph, target: UUID, only: Bool,
                              incoming: [UUID: [WorkflowConnection]]) throws -> [UUID] {
        guard graph.nodes.contains(where: { $0.id == target }) else {
            throw DIssue(nodeID: target, code: "workflow.validation.targetNodeMissing")
        }
        if only { return [target] }

        var included: Set<UUID> = [target]
        var frontier = [target]
        while let current = frontier.popLast() {
            for connection in incoming[current] ?? [] {
                if included.insert(connection.sourceNode).inserted { frontier.append(connection.sourceNode) }
            }
        }

        var indegree = Dictionary(uniqueKeysWithValues: included.map { ($0, 0) })
        var outgoing: [UUID: [UUID]] = [:]
        for connection in graph.connections
        where included.contains(connection.sourceNode) && included.contains(connection.targetNode) {
            outgoing[connection.sourceNode, default: []].append(connection.targetNode)
            indegree[connection.targetNode, default: 0] += 1
        }
        var ready = indegree.compactMap { $0.value == 0 ? $0.key : nil }.sorted(by: Self.uuidOrder)
        var result: [UUID] = []
        while !ready.isEmpty {
            let current = ready.removeFirst()
            result.append(current)
            for next in (outgoing[current] ?? []).sorted(by: Self.uuidOrder) {
                indegree[next, default: 0] -= 1
                if indegree[next] == 0 {
                    ready.append(next)
                    ready.sort(by: Self.uuidOrder)
                }
            }
        }
        return result
    }

    public func signature(_ nodeID: UUID, in graph: WorkflowGraph, tools: [WorkflowToolDefinition] = []) throws -> String {
        let nodeOrder = try plan(graph, target: nodeID, only: false, tools: tools)
        return try signature(nodeOrder: nodeOrder,
            nodes: Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) }), connections: graph.connections)
    }

    /// A display snapshot validates once. The canonical bytes and per-target UUID ordering
    /// are identical to signature(_:in:tools:); execution admission still validates independently.
    func signatures(in graph: WorkflowGraph, tools: [WorkflowToolDefinition]) throws -> [UUID: String] {
        try signatureEvidence(in: graph, tools: tools).values
    }

    /// Preserve per-branch encoding failures for display without a second analysis.
    func signatureEvidence(in graph: WorkflowGraph, tools: [WorkflowToolDefinition]) throws -> (values: [UUID: String], failures: [UUID: String]) {
        try validate(graph, tools: tools)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let incoming = Dictionary(grouping: graph.connections, by: \.targetNode)
        var result: [UUID: String] = [:]
        var failures: [UUID: String] = [:]
        for node in graph.nodes {
            let order = try plannedOrder(graph, target: node.id, only: false, incoming: incoming)
            // Encoding one branch may fail without invalidating independent branches.
            do { result[node.id] = try signature(nodeOrder: order, nodes: nodes, connections: graph.connections) }
            catch { failures[node.id] = error.localizedDescription }
        }
        return (result, failures)
    }

    private func signature(nodeOrder: [UUID], nodes: [UUID: WorkflowNode],
                           connections graphConnections: [WorkflowConnection]) throws -> String {
        let included = Set(nodeOrder)
        var canonical = SignatureBytes()
        canonical.append("d.workflow.signature.v1")

        for id in nodeOrder {
            guard let node = nodes[id] else { throw DIssue(nodeID: id, code: "workflow.validation.signatureNodeMissing") }
            canonical.append("node")
            canonical.append(Self.uuidString(id))
            canonical.append(node.operationID)
            canonical.append(String(node.definitionVersion))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            if let sources = node.librarySources {
                canonical.append("librarySources-v1")
                canonical.append(String(decoding: try encoder.encode(sources), as: UTF8.self))
            }
            if let configuration = node.dataConfiguration {
                canonical.append("dataConfiguration-v1")
                canonical.append(String(decoding: try encoder.encode(configuration), as: UTF8.self))
            }
            if let control = node.control {
                canonical.append("control-v1")
                canonical.append(String(decoding: try encoder.encode(control), as: UTF8.self))
            }
            for key in node.parameters.keys.sorted() {
                guard let value = node.parameters[key] else { continue }
                canonical.append("field")
                canonical.append(key)
                canonical.append(value)
            }
            if let asset = node.assetReference {
                canonical.append("asset")
                canonical.append(Self.uuidString(asset.projectID))
                canonical.append(Self.uuidString(asset.assetID))
                canonical.append(Self.uuidString(asset.version))
                canonical.append(asset.kind.rawValue)
                canonical.append(asset.sha256)
            } else {
                canonical.append("no-asset")
            }
        }

        let connections = graphConnections
            .filter { included.contains($0.sourceNode) && included.contains($0.targetNode) }
            .sorted(by: Self.connectionOrder)
        for connection in connections {
            canonical.append("connection")
            canonical.append(Self.uuidString(connection.sourceNode))
            canonical.append(connection.sourcePort)
            canonical.append(Self.uuidString(connection.targetNode))
            canonical.append(connection.targetPort)
        }

        return DChecksum.sha256(Data(canonical.bytes))
    }

    public func validateInputs(
        _ inputs: [String: WorkflowValue],
        node: WorkflowNode,
        connectedPorts: Set<String>
    ) throws {
        try validate(node)
        guard let definition = definition(for: node) else {
            throw DIssue(nodeID: node.id, code: "workflow.validation.namedUnknownOperation", arguments: ["operationID": String(describing: node.operationID)])
        }
        let ports = Dictionary(uniqueKeysWithValues: definition.inputs.map { ($0.id, $0) })
        for port in connectedPorts where ports[port] == nil {
            throw DIssue(nodeID: node.id, port: port, code: "workflow.validation.connectedPortMissing")
        }
        for key in inputs.keys where ports[key] == nil {
            throw DIssue(nodeID: node.id, port: key, code: "workflow.validation.unknownInput")
        }
        try DeclaredFieldRules.checkConnections(node, present: connectedPorts.union(inputs.keys))
        for port in definition.inputs where port.required || connectedPorts.contains(port.id) {
            guard inputs[port.id] != nil else {
                throw DIssue(nodeID: node.id, port: port.id, code: "workflow.validation.boundInputNotReady")
            }
        }
        for (key, value) in inputs {
            guard let port = ports[key], port.kinds.contains(value.kind) else {
                throw DIssue(nodeID: node.id, port: key, code: "workflow.validation.inputTypeMismatch")
            }
            if port.assetListKind != nil { _ = try port.resolveAssets(value) }
        }
        try operation(node.operationID)?.validateResolvedInputs(node, inputs)
    }

    private static func validateSchema(_ definition: WorkflowOperationDefinition) throws {
        if definition.modelKind != nil {
            guard let field = definition.fields.first(where: { $0.id == "modelID" }),
                  case .text = field.kind, case .text = field.defaultValue else {
                throw DIssue(code: "workflow.issue.modelIDFieldRequired")
            }
        }
        guard definition.version > 0 else { throw DIssue(code: "workflow.issue.operationVersionPositive", arguments: ["id": String(describing: definition.id)]) }
        guard definition.outputs.allSatisfy({ $0.assetListKind == nil }) else {
            throw DIssue(code: "workflow.issue.orderedAssetOutputUnsupported")
        }
        for port in definition.inputs where port.assetListKind != nil {
            guard port.kinds.contains(.list),
                  let kind = port.assetListKind,
                  [.image, .audio, .video, .text, .notes, .chords, .tempo, .pitch].contains(kind),
                  port.kinds.allSatisfy({ $0 == .list || $0 == kind }) else {
                throw DIssue(code: "workflow.issue.orderedAssetPortInvalid", arguments: ["id": String(describing: port.id)])
            }
        }
        guard Set(definition.inputs.map(\.id)).count == definition.inputs.count,
              Set(definition.outputs.map(\.id)).count == definition.outputs.count,
              Set(definition.fields.map(\.id)).count == definition.fields.count else {
            throw DIssue(code: "workflow.issue.operationDuplicateFields", arguments: ["id": String(describing: definition.id)])
        }
        guard definition.inputs.allSatisfy({ !$0.id.isEmpty && !$0.kinds.isEmpty }),
              definition.outputs.allSatisfy({ !$0.id.isEmpty && !$0.kinds.isEmpty }),
              definition.fields.allSatisfy({ !$0.id.isEmpty }) else {
            throw DIssue(code: "workflow.issue.operationEmptyFields", arguments: ["id": String(describing: definition.id)])
        }
    }

    private static func validate(_ value: WorkflowScalar, for field: WorkflowFieldDefinition, nodeID: UUID,
                                 orderedMessages: Bool) throws {
        switch (field.kind, value) {
        case (.text, .text(let text)):
            // A frozen history is an array. Avoid reparsing every historical
            // snapshot here. Admission checks keys, part shapes and media indexes.
            guard text.utf8.count <= maximumTextBytes ||
                    (orderedMessages && text.first(where: { !$0.isWhitespace }) == "[" &&
                     text.last(where: { !$0.isWhitespace }) == "]") else {
                throw DIssue(nodeID: nodeID, code: "workflow.validation.fieldTextTooLarge", arguments: ["maximumBytes": String(describing: maximumTextBytes)])
            }
        case (.integer, .integer): break
        case (.decimal, .decimal(let number)):
            guard number.isFinite else { throw DIssue(nodeID: nodeID, code: "workflow.validation.finiteDecimalRequired") }
        case (.flag, .flag): break
        case (.choice(let choices), .text(let choice)):
            guard choices.contains(choice) else { throw DIssue(nodeID: nodeID, code: "workflow.validation.fieldChoiceInvalid", arguments: ["choice": String(describing: choice)]) }
        default:
            throw DIssue(nodeID: nodeID, code: "workflow.validation.fieldScalarTypeMismatch", arguments: ["fieldID": String(describing: field.id)])
        }
    }

    private static func uuidOrder(_ lhs: UUID, _ rhs: UUID) -> Bool { uuidString(lhs) < uuidString(rhs) }
    private static func uuidString(_ id: UUID) -> String { id.uuidString.lowercased() }
    private static func connectionOrder(_ lhs: WorkflowConnection, _ rhs: WorkflowConnection) -> Bool {
        let left = [uuidString(lhs.sourceNode), lhs.sourcePort, uuidString(lhs.targetNode), lhs.targetPort]
        let right = [uuidString(rhs.sourceNode), rhs.sourcePort, uuidString(rhs.targetNode), rhs.targetPort]
        for (a, b) in zip(left, right) where a != b { return a < b }
        return false
    }
}

private struct TargetPort: Hashable {
    let nodeID: UUID
    let port: String
}

private struct SignatureBytes {
    private(set) var bytes: [UInt8] = []

    mutating func append(_ value: String) {
        let encoded = Array(value.utf8)
        let length = UInt64(encoded.count)
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((length >> shift) & 0xff))
        }
        bytes.append(contentsOf: encoded)
    }

    mutating func append(_ value: WorkflowScalar) {
        switch value {
        case .text(let text): append("text"); append(text)
        case .integer(let integer): append("integer"); append(String(integer))
        case .decimal(let decimal): append("decimal"); append(String(decimal.bitPattern, radix: 16))
        case .flag(let flag): append("flag"); append(flag ? "true" : "false")
        }
    }
}
