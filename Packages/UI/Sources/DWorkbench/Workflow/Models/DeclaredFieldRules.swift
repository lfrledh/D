import Foundation
import DInference

extension EngineTaskSchema {
    func activeRules(for node: WorkflowNode) -> [Condition] {
        let current = Dictionary(uniqueKeysWithValues: parameters.map { parameter in
            (parameter.id, (try? parameter.scalar(node.parameters[parameter.id])) ?? parameter.default)
        })
        return (conditions ?? []).filter { rule in rule.when.allSatisfy { current[$0.key] == $0.value } }
    }
}

public enum DeclaredFieldRules {
    static func checkConnections(_ node: WorkflowNode, present: Set<String>) throws(DIssue) {
        guard let route = DeclaredModel.route(node.operationID) else { return }
        for rule in route.schema.activeRules(for: node) {
            if rule.require?.contains("sourceAudio") == true && !present.contains("sourceAudio") {
                throw DIssue(nodeID: node.id, port: "sourceAudio", code: "workflow.issue.connectSoundFirst")
            }
            if rule.forbid?.contains("sourceAudio") == true && present.contains("sourceAudio") {
                throw DIssue(nodeID: node.id, port: "sourceAudio", code: "workflow.issue.disconnectSoundFirst")
            }
        }
    }

    public static func hides(_ id: String, on node: WorkflowNode) -> Bool {
        guard let route = DeclaredModel.route(node.operationID) else { return false }
        let rules = route.schema.activeRules(for: node)
        return rules.contains { rule in
            rule.hide?.contains(id) == true || rule.forbid?.contains(id) == true ||
            (id == "duration" && rule.require?.contains("sourceAudio") == true)
        } || id == "recordedLoading"
    }

    public static func editsMelody(_ id: String, operation: String) -> Bool {
        guard id == "notes", let route = DeclaredModel.route(operation) else { return false }
        return route.schema.inputs[id] != nil && route.model.initialMelody != nil
    }

    public static func sampleRate(_ field: String, operation: String) -> Int? {
        guard ["startFrame", "endFrame"].contains(field), let route = DeclaredModel.route(operation),
              route.schema.inputs["sourceAudio"] != nil,
              case .int(let value)? = route.model.engine.config["sampleRate"],
              let rate = Int(exactly: value), rate > 0 else { return nil }
        return rate
    }

    public static func frames(seconds: Double, rate: Int) -> Int? {
        let scaled = seconds * Double(rate)
        guard seconds >= 0, rate > 0, scaled.isFinite else { return nil }
        return Int(exactly: scaled.rounded())
    }
}

extension DeclaredModel {
    func arguments(_ node: WorkflowNode, inputs: [String: [EngineInputValue]]) throws -> [String: EngineScalar] {
        var fields = try parameters(node)
        if schema.activeRules(for: node).contains(where: { $0.require?.contains("sourceAudio") == true }) {
            guard case .audioSource(let source)? = inputs["sourceAudio"]?.first else {
                throw DIssue(code: "workflow.issue.connectSoundFirst")
            }
            if schema.parameters.contains(where: { $0.id == "duration" && $0.type == .decimal }) {
                fields["duration"] = .number(Decimal(source.frameCount) / Decimal(source.sampleRate))
            }
        }
        return fields
    }
}
