import Foundation

/// Stable fact identity, separate from display names and user labels.
/// Schema 1–3 wire tokens are intentionally frozen, including old Chinese bytes.
/// They are compatibility encoding, never validator/adapter dispatch controls.
/// Unknown saved strings remain unknown: no namespace guessing or canonicalizing.
public enum SharedLibraryConcept: Sendable, Hashable {
    case operation(String)
    case content(WorkflowDataKind)
    case structured(WorkflowDataKind)

    public var wireValue: String? {
        switch self {
        case .operation(let id): Self.operationWireValues[id]
        case .content(let kind): "content." + kind.rawValue
        case .structured(.notes): "音符序列"
        case .structured(.chords): "和弦轨"
        case .structured(.tempo): "速度映射"
        case .structured: nil
        }
    }
    public var wireValues: Set<String> { wireValue.map { [$0] } ?? [] }
    public init?(wireValue: String) {
        if let id = Self.operationIDsByWire[wireValue] { self = .operation(id); return }
        if wireValue.hasPrefix("content."), let kind = WorkflowDataKind(rawValue: String(wireValue.dropFirst(8))) {
            self = .content(kind); return
        }
        switch wireValue {
        case "音符序列": self = .structured(.notes)
        case "和弦轨": self = .structured(.chords)
        case "速度映射": self = .structured(.tempo)
        default: return nil
        }
    }
    public static let operationWireValues: [String: String] = {
        var values = LibraryWireTokens.operations
        for id in CreativeOperations.groups.keys where values[id] == nil {
            values[id] = "d.concept.operation." + id
        }
        for module in CompiledTextRegistration.all where values[module.operation] == nil {
            values[module.operation] = "d.concept.operation." + module.operation
        }
        for route in DeclaredModel.routes where values[route.id] == nil {
            values[route.id] = "d.concept.operation." + route.id
        }
        return values
    }()
    private static let operationIDsByWire = Dictionary(uniqueKeysWithValues: operationWireValues.map { ($0.value, $0.key) })
}
