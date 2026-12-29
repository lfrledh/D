import DInference
import Foundation

extension DeclaredModel {
    var output: WorkflowDataKind {
        switch kind {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music: .audio
        case .pitch: .pitch
        }
    }
}

extension CompiledTextRegistration {
    func accepts(_ adapter: WorkflowModelAdapter) -> Bool {
        offered && adapter.kind == .text && adapter.modelRevision == revision &&
        adapter.operationID == operation && adapter.backendID == backendID &&
        adapter.textCapability == capability && adapter.imageRecipe == nil
    }
}

extension EngineParameter {
    func field() throws -> WorkflowFieldDefinition {
        switch (type, self.default) {
        case (.seed, .number(let value)): return .init(id, helpKey, .text(multiline: false), .text(value.description))
        case (.text, .text(let value)):
            if let choices = oneOf {
                let names = choices.compactMap { if case .text(let option) = $0 { return option }; return nil }
                guard names.count == choices.count, names.contains(value) else { throw InferenceFailure.invalidRequest(id) }
                return .init(id, helpKey, .choice(names), .text(value))
            }
            return .init(id, helpKey, .text(multiline: true), .text(value))
        case (.boolean, .flag(let value)): return .init(id, helpKey, .flag, .flag(value))
        case (.integer, .number(let value)):
            if let number = Int(value.description) { return .init(id, helpKey, .integer, .integer(number)) }
        case (.decimal, .number(let value)):
            if let number = Double(value.description), number.isFinite {
                return .init(id, helpKey, .decimal, .decimal(number))
            }
        default: break
        }
        throw InferenceFailure.invalidRequest(id)
    }

    func scalar(_ value: WorkflowScalar?) throws -> EngineScalar {
        switch (type, value) {
        case (.seed, .text(let digits)):
            if let number = UInt64(digits), String(number) == digits { return .number(Decimal(number)) }
        case (.integer, .integer(let n)): return .number(Decimal(n))
        case (.decimal, .decimal(let n)) where n.isFinite:
            if let exact = Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX")) {
                return .number(exact)
            }
        case (.text, .text(let text)): return .text(text)
        case (.boolean, .flag(let flag)): return .flag(flag)
        default: break
        }
        throw InferenceFailure.invalidRequest(id)
    }
}
