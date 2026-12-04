import DInference
import DWorkbench
import SwiftUI

/// The presentation deliberately distinguishes a valid no-pitch result from invalid data.
enum PitchAnalysisViewResultState: Equatable {
    case absent
    case valid(PitchInterpretation)
    case invalid
}

/// The permitted callback routes for the stateless pitch-analysis presentation.
/// Keeping these rules separate makes the view's action gating independently testable.
enum PitchAnalysisViewActionGate {
    static func resultState(result: PitchAnalysisResult?) -> PitchAnalysisViewResultState {
        guard let result else { return .absent }
        do {
            return .valid(try PitchInterpretation(result: result))
        } catch {
            return .invalid
        }
    }

    static func canAnalyze(result: PitchAnalysisResult?, isBusy: Bool, hasSaved: Bool, canAnalyze: Bool) -> Bool {
        !isBusy && canAnalyze && (result == nil || hasSaved)
    }

    static func canCancel(isBusy: Bool) -> Bool {
        isBusy
    }

    static func canSave(result: PitchAnalysisResult?, isBusy: Bool, isStale: Bool, hasSaved: Bool) -> Bool {
        !isBusy && Self.resultState(result: result).isValid && !isStale && !hasSaved
    }

    static func canReject(result: PitchAnalysisResult?, isBusy: Bool, hasSaved: Bool) -> Bool {
        !isBusy && result != nil && !hasSaved
    }

    static func canExport(result: PitchAnalysisResult?, isBusy: Bool) -> Bool {
        !isBusy && Self.resultState(result: result).isValid
    }

    @discardableResult
    static func analyze(result: PitchAnalysisResult?, isBusy: Bool, hasSaved: Bool, canAnalyze: Bool,
                        action: () -> Void) -> Bool {
        guard Self.canAnalyze(result: result, isBusy: isBusy, hasSaved: hasSaved, canAnalyze: canAnalyze) else { return false }
        action()
        return true
    }

    @discardableResult
    static func cancel(isBusy: Bool, action: () -> Void) -> Bool {
        guard Self.canCancel(isBusy: isBusy) else { return false }
        action()
        return true
    }

    @discardableResult
    static func save(result: PitchAnalysisResult?, isBusy: Bool, isStale: Bool, hasSaved: Bool,
                     action: () -> Void) -> Bool {
        guard Self.canSave(result: result, isBusy: isBusy, isStale: isStale, hasSaved: hasSaved) else { return false }
        action()
        return true
    }

    @discardableResult
    static func reject(result: PitchAnalysisResult?, isBusy: Bool, hasSaved: Bool, action: () -> Void) -> Bool {
        guard Self.canReject(result: result, isBusy: isBusy, hasSaved: hasSaved) else { return false }
        action()
        return true
    }

    @discardableResult
    static func export(result: PitchAnalysisResult?, isBusy: Bool, action: () -> Void) -> Bool {
        guard Self.canExport(result: result, isBusy: isBusy) else { return false }
        action()
        return true
    }
}

private extension PitchAnalysisViewResultState {
    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}
