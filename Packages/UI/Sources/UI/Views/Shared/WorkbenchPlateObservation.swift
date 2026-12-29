import SwiftUI

// Optional geometry observation used by the real-host regression. No observer is
// installed in the application and no view/controller identity depends on it.
private struct WorkbenchLayoutObservationKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String, CGSize) -> Void)? = nil
}
extension EnvironmentValues {
    var workbenchLayoutObservation: (@MainActor @Sendable (String, CGSize) -> Void)? {
        get { self[WorkbenchLayoutObservationKey.self] }
        set { self[WorkbenchLayoutObservationKey.self] = newValue }
    }
}
private struct WorkbenchMeasureLayout: ViewModifier {
    let id: String
    @Environment(\.workbenchLayoutObservation) private var observe
    @ViewBuilder func body(content: Content) -> some View {
        if let observe { content.onGeometryChange(for: CGSize.self) { $0.size } action: { observe(id, $0) } }
        else { content }
    }
}
extension View {
    func workbenchMeasureLayout(_ id: String) -> some View { modifier(WorkbenchMeasureLayout(id: id)) }
}
