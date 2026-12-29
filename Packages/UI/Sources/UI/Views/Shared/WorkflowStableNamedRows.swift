import Foundation

struct WorkflowStableNamedRow: Equatable, Identifiable {
    let id: UUID
    var fieldName: String

    init(id: UUID = UUID(), fieldName: String) {
        self.id = id
        self.fieldName = fieldName
    }
}

struct WorkflowStableNamedRows: Equatable {
    var rows: [WorkflowStableNamedRow]

    init(names: [String]) {
        rows = names.map { WorkflowStableNamedRow(fieldName: $0) }
    }

    mutating func append(_ name: String) {
        rows.append(WorkflowStableNamedRow(fieldName: name))
    }

    mutating func rename(id: UUID, to name: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].fieldName = name
    }

    mutating func remove(id: UUID) {
        rows.removeAll { $0.id == id }
    }
}
