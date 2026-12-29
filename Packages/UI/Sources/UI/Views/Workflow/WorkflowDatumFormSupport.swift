import DWorkbench
import Foundation
import SwiftUI

enum WorkflowDatumSeedKind: String, CaseIterable, Identifiable {
    case text, number, boolean, enumeration, record, list, optional
    var id: String { rawValue }

    var schema: WorkflowDataSchema {
        switch self {
        case .text: .text
        case .number: .number(unit: nil)
        case .boolean: .boolean
        case .enumeration: .enumeration([])
        case .record: .record([])
        case .list: .list(.text)
        case .optional: .optional(.text)
        }
    }

    var seed: WorkflowDatum? {
        switch self {
        case .text: .text("")
        case .number: .number(0, unit: nil)
        case .boolean: .boolean(false)
        case .enumeration: nil
        case .record: .record(schema: [], fields: [:])
        case .list: .list(element: .text, items: [])
        case .optional: .none(.text)
        }
    }
}

/// Uncommitted field text is distinct from the last valid typed datum.
/// Descendant editors report invalid text without writing it into the run.
struct WorkflowDatumInvalidEditKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

struct WorkflowDatumFormState: Equatable {
    var numberDraft: String
    var error: String?

    init(numberDraft: String = "", error: String? = nil) {
        self.numberDraft = numberDraft
        self.error = error
    }

    mutating func updateNumber(_ draft: String, unit: String?, current: WorkflowDatum?) -> WorkflowDatum? {
        numberDraft = draft
        guard let number = Double(draft), number.isFinite else {
            error = "Number is incomplete or invalid."
            return current
        }
        error = nil
        return .number(number, unit: unit)
    }
}

struct WorkflowEnumerationFormState: Equatable {
    var choices: [String]
    var choiceDraft: String
    var selected: String?
    var isIncomplete: Bool

    init(value: WorkflowDatum?, choices: [String]) {
        self.choices = choices
        choiceDraft = ""
        if case .enumeration(let selected, let committedChoices)? = value,
           committedChoices == choices,
           choices.contains(selected) {
            self.selected = selected
            isIncomplete = false
        } else {
            self.selected = nil
            isIncomplete = true
        }
    }

    var candidate: WorkflowDatum? {
        guard !choices.isEmpty, Set(choices).count == choices.count,
              let selected, choices.contains(selected) else { return nil }
        let candidate = WorkflowDatum.enumeration(selected, choices: choices)
        guard (try? candidate.validate()) != nil else { return nil }
        return candidate
    }

    mutating func select(_ choice: String) -> WorkflowDatum? {
        guard choices.contains(choice) else { return nil }
        selected = choice
        return refreshCandidate()
    }

    mutating func addDraftChoice() -> WorkflowDatum? {
        guard !choiceDraft.isEmpty, !choices.contains(choiceDraft) else { return nil }
        choices.append(choiceDraft)
        choiceDraft = ""
        return refreshCandidate()
    }

    mutating func remove(_ choice: String) -> WorkflowDatum? {
        choices.removeAll { $0 == choice }
        if selected == choice { selected = nil }
        return refreshCandidate()
    }

    private mutating func refreshCandidate() -> WorkflowDatum? {
        let next = candidate
        isIncomplete = next == nil
        return next
    }
}

struct WorkflowNamedRowFormState: Equatable, Identifiable {
    let id: String
    var nameDraft: String
    var hasInvalidName: Bool

    init(id: String) {
        self.id = id
        nameDraft = id
        hasInvalidName = false
    }

    mutating func proposeName(_ next: String, siblingNames: Set<String>) -> String? {
        nameDraft = next
        guard !next.isEmpty, next.utf8.count <= 256, !siblingNames.contains(next) else {
            hasInvalidName = true
            return nil
        }
        hasInvalidName = false
        return next
    }
}

enum WorkflowFormSupport {
    static func editsStructuredData(_ operationID: String) -> Bool {
        WorkflowModelRoutes.isLanguage(operationID) || operationID.hasPrefix("d.value.") ||
            ["d.control.human", "d.music.chords"].contains(operationID)
    }

    /// Suggestions from the connected, declared data only. This does not execute
    /// upstream nodes or turn labels/history into a validation schema.
    static func connectedRecordFields(nodeID: UUID, graph: WorkflowGraph?, tools: [WorkflowToolDefinition]) -> [WorkflowRecordField] {
        guard let graph else { return [] }
        func inputSchema(_ id: UUID, visited: Set<UUID>) -> WorkflowDataSchema? {
            let edges = graph.connections.filter { $0.targetNode == id && $0.targetPort == "input" }
            guard edges.count == 1, let edge = edges.first else { return nil }
            return outputSchema(edge.sourceNode, port: edge.sourcePort, visited: visited)
        }
        func outputSchema(_ id: UUID, port: String, visited: Set<UUID>) -> WorkflowDataSchema? {
            guard visited.count < 64, !visited.contains(id), let source = graph.nodes.first(where: { $0.id == id }) else { return nil }
            let next = visited.union([id])
            if case .invoke(let reference) = source.control {
                guard let tool = tools.first(where: { $0.id == reference.id && $0.version == reference.version }),
                      (try? WorkflowPlanCompiler.digest(tool)) == reference.digest else { return nil }
                return tool.graph.interface?.outputs.first(where: { $0.name == port })?.schema
            }
            guard port == "output" else { return nil }
            switch source.operationID {
            case "d.value.input":
                if let name = source.parameters["publicName"]?.string, !name.isEmpty,
                   let field = graph.interface?.inputs.first(where: { $0.name == name }) { return field.type }
                return source.dataConfiguration?.value?.schema
            case "d.value.record": return .record(source.dataConfiguration?.fields ?? [])
            case "d.value.validate": return source.dataConfiguration?.schema.map { WorkflowDataConfiguration.validationReportSchema(for: $0) }
            case "d.value.field", "d.control.human": return source.dataConfiguration?.schema
            case let id where WorkflowModelRoutes.isLanguage(id): return source.parameters["outputMode"]?.string == "json" ? source.dataConfiguration?.schema : .text
            case "d.value.return", "d.value.filter": return inputSchema(id, visited: next)
            default: return nil
            }
        }
        guard let schema = inputSchema(nodeID, visited: [nodeID]), (try? schema.validateDefinition()) != nil else { return [] }
        if case .record(let fields) = schema { return fields }
        if case .list(.record(let fields)) = schema { return fields }
        return []
    }

    static func isReadOnlyDepth(_ depth: Int) -> Bool { depth >= 8 }

    static func seed(for schema: WorkflowDataSchema) -> WorkflowDatum? {
        switch schema {
        case .text: .text("")
        case .number(let unit): .number(0, unit: unit)
        case .boolean: .boolean(false)
        case .enumeration: nil
        case .record(let fields): .record(schema: fields, fields: [:])
        case .list(let element): .list(element: element, items: [])
        case .optional(let inner): .none(inner)
        case .asset, .result: nil
        }
    }

    static func schemaName(_ schema: WorkflowDataSchema) -> String {
        switch schema {
        case .text: "Text"
        case .number(let unit): unit.map { "Number (\($0))" } ?? "Number"
        case .boolean: "Bool"
        case .enumeration: "Enum"
        case .record: "Record"
        case .list: "List"
        case .optional: "Optional"
        case .result: "Result"
        case .asset(let kind): "Asset (\(kind.rawValue))"
        }
    }

    static func validationError(_ value: WorkflowDatum?, as schema: WorkflowDataSchema) -> String? {
        guard let value else { return "A value is required." }
        do {
            try value.validate(as: schema)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func validatedExplicitValue(_ value: WorkflowDatum?, as schema: WorkflowDataSchema) -> WorkflowDatum? {
        guard validationError(value, as: schema) == nil else { return nil }
        return value
    }

    static func appendingExplicitItem(
        to items: [WorkflowDataItem],
        schema: WorkflowDataSchema,
        id: String,
        value: WorkflowDatum?
    ) -> [WorkflowDataItem]? {
        guard !id.isEmpty, !items.contains(where: { $0.id == id }),
              let value = validatedExplicitValue(value, as: schema) else { return nil }
        return items + [WorkflowDataItem(id: id, value: value)]
    }

    static func moved(_ items: [WorkflowDataItem], from index: Int, by offset: Int) -> [WorkflowDataItem] {
        let destination = index + offset
        guard items.indices.contains(index), items.indices.contains(destination) else { return items }
        var result = items
        result.swapAt(index, destination)
        return result
    }

    static func appendingItem(to items: [WorkflowDataItem], schema: WorkflowDataSchema, id: String = UUID().uuidString) -> [WorkflowDataItem]? {
        guard !id.isEmpty, !items.contains(where: { $0.id == id }), let value = seed(for: schema) else { return nil }
        return items + [WorkflowDataItem(id: id, value: value)]
    }

    static func schema(at path: [String], in root: WorkflowDataSchema) -> WorkflowDataSchema? {
        var current = root
        for component in path {
            guard case .record(let fields) = current,
                  let field = fields.first(where: { $0.name == component }) else { return nil }
            current = field.type
        }
        return current
    }

    static func recordPaths(in fields: [WorkflowRecordField], maximumDepth: Int = 8) -> [[String]] {
        func visit(_ fields: [WorkflowRecordField], prefix: [String], depth: Int) -> [[String]] {
            guard depth < maximumDepth else { return [] }
            return fields.flatMap { field -> [[String]] in
                let path = prefix + [field.name]
                if case .record(let nested) = field.type {
                    return [path] + visit(nested, prefix: path, depth: depth + 1)
                }
                return [path]
            }
        }
        return visit(fields, prefix: [], depth: 0)
    }

    static func replacingField(
        in configuration: WorkflowDataConfiguration,
        at index: Int,
        name: String? = nil,
        type: WorkflowDataSchema? = nil,
        required: Bool? = nil
    ) throws -> WorkflowDataConfiguration {
        guard configuration.fields.indices.contains(index) else { return configuration }
        var result = configuration
        let old = result.fields[index]
        let nextName = name ?? old.name
        let nextType = type ?? old.type
        let nextRequired = required ?? old.required
        try nextType.validateDefinition()
        guard !nextName.isEmpty, nextName.utf8.count <= 256,
              !result.fields.enumerated().contains(where: { $0.offset != index && $0.element.name == nextName }) else {
            throw DIssue("Field names must be nonempty and unique.", code: "workflow.validation.recordFieldNames")
        }

        var fallbackFields: [String: WorkflowDatum] = [:]
        if case .record(_, let fields)? = result.value { fallbackFields = fields }
        if let fallback = fallbackFields.removeValue(forKey: old.name) {
            try fallback.validate(as: nextType)
            fallbackFields[nextName] = fallback
        }
        result.fields[index] = WorkflowRecordField(nextName, nextType, required: nextRequired)
        result.value = .record(schema: result.fields, fields: fallbackFields)
        return result
    }
}

@MainActor
struct WorkflowDatumSnapshotView: View {
    let value: WorkflowDatum
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        // Published values have no editor draft or schema-changing controls.
        // Keep one selectable native reader; unchanged text retains selection.
        WorkflowViewerText(text: WorkflowDatumSnapshotText.render(value, language: language), query: "", next: 0, readingIdentity: value)
            .frame(minHeight: 240, idealHeight: 360)
    }
}

@MainActor
enum WorkflowDatumSnapshotText {
    static func schema(_ schema: WorkflowDataSchema, language: UILanguageStore?) -> String {
        let name = workflowFormSchemaName(schema, language: language)
        switch schema {
        case .enumeration(let choices): return name + " [" + choices.joined(separator: ", ") + "]"
        case .record(let fields):
            return name + " {" + fields.map { field in
                field.name + ": " + self.schema(field.type, language: language) + " · " + workflowText(language, field.required ? "workflow.port.required" : "workflow.language.form.optional")
            }.joined(separator: "; ") + "}"
        case .list(let element), .optional(let element), .result(let element): return name + " · " + self.schema(element, language: language)
        default: return name
        }
    }
    static func render(_ value: WorkflowDatum, language: UILanguageStore?) -> String {
        func t(_ key: String) -> String { workflowText(language, "workflow.snapshot." + key) }
        func indent(_ text: String) -> String { text.components(separatedBy: "\n").map { "  " + $0 }.joined(separator: "\n") }
        switch value {
        case .text(let text): return text.isEmpty ? t("emptyText") : text
        case .number(let number, let unit): return String(number) + (unit.map { " " + $0 } ?? "")
        case .boolean(let flag): return t(flag ? "true" : "false")
        case .enumeration(let selected, let choices): return selected + "\n" + schema(.enumeration(choices), language: language)
        case .record(let schema, let fields):
            if schema.isEmpty { return t("emptyRecord") }
            return schema.map { field in
                field.name + " · " + self.schema(field.type, language: language) + (" · " + workflowText(language, field.required ? "workflow.port.required" : "workflow.language.form.optional")) + "\n" +
                    indent(fields[field.name].map { render($0, language: language) } ?? t("missing"))
            }.joined(separator: "\n\n")
        case .list(let element, let items):
            let heading = schema(.list(element), language: language) + "\n"
            if items.isEmpty { return heading + t("emptyList") }
            return heading + items.enumerated().map { index, item in
                "[" + String(index + 1) + "]\n" + indent(render(item.value, language: language))
            }.joined(separator: "\n\n")
        case .none(let schema): return self.schema(.optional(schema), language: language) + " · " + t("none")
        case .result(let result):
            var lines = [t("result." + result.status.rawValue), schema(.result(result.expected), language: language)]
            lines.append(result.value.map { render($0, language: language) } ?? t("missing"))
            lines.append(contentsOf: result.issues.enumerated().map { index, _ in
                let code = result.issueCodes?.count == result.issues.count ? result.issueCodes?[index] : nil
                let arguments = result.issueArguments?.count == result.issues.count ? result.issueArguments?[index] : nil
                return workflowText(language, code ?? "workflow.stepStatus.failed", arguments: arguments ?? [:])
            })
            return lines.joined(separator: "\n\n")
        case .asset(let asset):
            return workflowFormSchemaName(.asset(asset.kind), language: language) + "\n" + asset.assetID.uuidString
        }
    }
}
