import Foundation

struct CheckpointAssetCollector {
    private static let maximumDepth = 64
    private static let maximumValues = 262_144
    private var seen = Set<WorkflowAssetReference>()
    private var valueCount = 0
    private(set) var references: [WorkflowAssetReference] = []

    mutating func collect(_ checkpoint: WorkflowPlanCheckpoint) throws {
        try collect(plan: checkpoint.plan, depth: 0)
        for name in checkpoint.arguments.keys.sorted() {
            if let value = checkpoint.arguments[name] { try collect(datum: value, depth: 0) }
        }
        for nodeID in checkpoint.externalInputs.keys.sorted(by: uuidOrder) {
            for name in (checkpoint.externalInputs[nodeID] ?? [:]).keys.sorted() {
                if let value = checkpoint.externalInputs[nodeID]?[name] { try collect(value: value, depth: 0) }
            }
        }
        for record in checkpoint.records {
            try collect(step: record.step)
        }
        for name in checkpoint.outputs.keys.sorted() {
            if let value = checkpoint.outputs[name] { try collect(value: value, depth: 0) }
        }
    }

    mutating func collect(step: WorkflowStepRun) throws {
        try collect(node: step.node, depth: 0)
        for name in step.inputs.keys.sorted() {
            if let value = step.inputs[name] { try collect(value: value, depth: 0) }
        }
        for name in step.outputs.keys.sorted() {
            if let value = step.outputs[name] { try collect(value: value, depth: 0) }
        }
        if let task = step.humanTask {
            try collect(datum: task.materials, depth: 0)
            if let draft = task.draft { try collect(datum: draft, depth: 0) }
            if let decision = task.decision { try collect(datum: decision, depth: 0) }
        }
        if let output = step.decision?.output { try append(output) }
        if let output = step.decision?.typedOutput { try collect(value: output, depth: 0) }
    }

    private mutating func collect(plan: WorkflowPlan, depth: Int) throws {
        try count(depth)
        for step in plan.steps {
            try collect(node: step.node, depth: depth + 1)
            switch step.kind {
            case .call:
                break
            case .branch(let predicate, let yes, let no):
                if let value = predicate.value { try collect(datum: value, depth: depth + 1) }
                try collect(plan: yes, depth: depth + 1)
                try collect(plan: no, depth: depth + 1)
            case .map(let body, _):
                try collect(plan: body, depth: depth + 1)
            case .loop(let body, _, _, let until):
                if let value = until.value { try collect(datum: value, depth: depth + 1) }
                try collect(plan: body, depth: depth + 1)
            case .invoke(_, let body):
                try collect(plan: body, depth: depth + 1)
            }
        }
    }

    mutating func collect(graph: WorkflowGraph, depth: Int) throws {
        try count(depth)
        for node in graph.nodes { try collect(node: node, depth: depth + 1) }
    }

    mutating func collect(node: WorkflowNode, depth: Int, includingNestedGraphs: Bool = true) throws {
        try count(depth)
        if let reference = node.assetReference { try append(reference) }
        for source in node.librarySources ?? [] { if case .asset(let reference) = source { try append(reference) } }
        if let configuration = node.dataConfiguration {
            if let value = configuration.value { try collect(datum: value, depth: depth + 1) }
            for item in configuration.items { try collect(datum: item.value, depth: depth + 1) }
            for rule in configuration.rules {
                if let value = rule.value { try collect(datum: value, depth: depth + 1) }
            }
        }
        switch node.control {
        case .branch(let predicate, let yes, let no):
            if let value = predicate.value { try collect(datum: value, depth: depth + 1) }
            if includingNestedGraphs {
                try collect(graph: yes, depth: depth + 1)
                try collect(graph: no, depth: depth + 1)
            }
        case .map(let body, _):
            if includingNestedGraphs { try collect(graph: body, depth: depth + 1) }
        case .loop(let body, _, _, let until):
            if let value = until.value { try collect(datum: value, depth: depth + 1) }
            if includingNestedGraphs { try collect(graph: body, depth: depth + 1) }
        case .invoke, nil:
            break
        }
    }

    private mutating func collect(value: WorkflowValue, depth: Int) throws {
        try count(depth)
        switch value {
        case .asset(let reference):
            try append(reference)
        case .collection(let candidates):
            for candidate in candidates {
                if let reference = candidate.asset { try append(reference) }
            }
        case .receipt:
            break
        case .data(let datum):
            try collect(datum: datum, depth: depth + 1)
        }
    }

    private mutating func collect(datum: WorkflowDatum, depth: Int) throws {
        try count(depth)
        switch datum {
        case .asset(let reference):
            try append(reference)
        case .record(_, let fields):
            for name in fields.keys.sorted() {
                guard let value = fields[name] else { continue }
                if name == "sources" { try collectMusicSources(value, depth: depth + 1) }
                try collect(datum: value, depth: depth + 1)
            }
        case .list(_, let items):
            for item in items { try collect(datum: item.value, depth: depth + 1) }
        case .result(let result):
            guard result.issues.allSatisfy({ $0.utf8.count <= 1_048_576 }) else {
                throw DIssue("A result issue exceeds the 1 MiB text limit.", code: "workflow.validation.resultIssueTextLimit")
            }
            if let value = result.value { try collect(datum: value, depth: depth + 1) }
        default:
            break
        }
    }

    /// Workflow music values intentionally encode their durable source references as
    /// ordinary Record data. Recognize only the exact versioned source-record shape.
    private mutating func collectMusicSources(_ datum: WorkflowDatum, depth: Int) throws {
        guard case .list(let element, let items) = datum,
              case .record(let declarations) = element,
              isMusicSourceSchema(declarations) else { return }
        for item in items {
            guard case .record(let itemSchema, let fields) = item.value,
                  itemSchema == declarations,
                  case .text(let projectText)? = fields["projectID"],
                  case .text(let assetText)? = fields["assetID"],
                  case .text(let versionText)? = fields["version"],
                  case .text(let kindText)? = fields["kind"],
                  case .text(let sha256)? = fields["sha256"],
                  let projectID = UUID(uuidString: projectText),
                  let assetID = UUID(uuidString: assetText),
                  let version = UUID(uuidString: versionText),
                  let kind = WorkflowDataKind(rawValue: kindText),
                  item.id == "\(assetID.uuidString):\(version.uuidString)" else {
                throw DIssue("A music source Record contains an invalid asset reference.", code: "workflow.validation.musicSourceAssetInvalid")
            }
            try append(.init(
                projectID: projectID,
                assetID: assetID,
                version: version,
                kind: kind,
                sha256: sha256
            ))
        }
    }

    private func isMusicSourceSchema(_ fields: [WorkflowRecordField]) -> Bool {
        let expected = ["projectID", "assetID", "version", "kind", "sha256"]
        guard fields.map(\.name) == expected else { return false }
        return fields.allSatisfy { field in
            field.required && field.type == .text
        }
    }

    private mutating func append(_ reference: WorkflowAssetReference) throws {
        try WorkflowDatum.asset(reference).validate(as: .asset(reference.kind))
        if seen.insert(reference).inserted { references.append(reference) }
    }

    private mutating func count(_ depth: Int) throws {
        valueCount += 1
        guard depth <= Self.maximumDepth, valueCount <= Self.maximumValues else {
            throw DIssue("Checkpoint asset traversal exceeds its depth or value limit.", code: "workflow.validation.assetTraversalLimit")
        }
    }

    private func uuidOrder(_ lhs: UUID, _ rhs: UUID) -> Bool {
        lhs.uuidString.lowercased() < rhs.uuidString.lowercased()
    }
}
