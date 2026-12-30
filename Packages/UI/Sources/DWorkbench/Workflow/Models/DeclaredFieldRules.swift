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
    // A draft can contain unfinished lyrics. Check only the selected operation
    // at run time, and defer a connected score until both inputs are resolved.
    static func inlineScoreIssue(_ node: WorkflowNode, present: Set<String>) -> DIssue? {
        guard present.isDisjoint(with: ["lyrics", "pitch"]),
              DeclaredModel.route(node.operationID)?.acceptsScoreSources == true else { return nil }
        guard let raw = node.parameters["notes"]?.string,
              let grid = try? JSONDecoder().decode(MelodyGrid.self, from: Data(raw.utf8)),
              (try? MelodyTimeline(grid).canRun) == true else { return DIssue(code: "melody.unreadable") }
        return nil
    }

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

    /// Snap a user edit, never a stored request. Different constraints on a shared
    /// operation must be resolved by its model before any correction is safe.
    public static func snappedFrames(_ text: String, operation: String) -> Int? {
        let rows = WorkflowModelRoutes.catalogEntries.filter { $0.workflowProfileID == operation }
        let fields = rows.compactMap { $0.installationDeclaration?.tasks.first { $0.task == .video }?.parameters.first { $0.id == "frameCount" } }
        guard let field = fields.first, fields.count == rows.count, fields.allSatisfy({ $0 == field }),
              field.type == .integer, field.fixed == nil, field.oneOf == nil, field.multipleOf == nil,
              let n = Int64(text), let step = field.step, step.every > 0, step.base >= 0,
              let minRaw = field.min, let lo = Int64(minRaw.description),
              let hi = Int64(field.max?.description ?? String(Int64.max)), hi >= max(step.base, lo) else { return nil }
        let d = step.every, a = step.base, lower = max(a, lo) - a
        let first = lower / d + (lower % d == 0 ? 0 : 1), last = (hi - a) / d
        guard first <= last else { return nil }
        let x = min(hi, max(a, n)) - a
        let k = x / d + (x % d > d / 2 ? 1 : 0)
        return Int(exactly: a + min(last, max(first, k)) * d)
    }

    public static func usesSourceDuration(_ node: WorkflowNode) -> Bool {
        if let route = DeclaredModel.route(node.operationID) {
            return route.schema.activeRules(for: node).contains { $0.require?.contains("sourceAudio") == true }
        }
        return WorkflowRegistry.standard.definition(for: node)?.quickAudio == .vocalTrack
            && QuickAudioPresentation.requiresSource(node)
    }

    public static func hides(_ id: String, on node: WorkflowNode) -> Bool {
        if id == "duration", usesSourceDuration(node) { return true }
        guard let route = DeclaredModel.route(node.operationID) else { return false }
        let rules = route.schema.activeRules(for: node)
        return rules.contains { rule in
            rule.hide?.contains(id) == true || rule.forbid?.contains(id) == true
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
