import SwiftUI

/// Adapts the existing workbench editor-close gate; owns no project or draft state.
struct MetadataEditorLifecycle: Sendable {
    var begin: @MainActor @Sendable () -> Void = {}
    var end: @MainActor @Sendable () -> Void = {}
}
private struct MetadataEditorLifecycleKey: EnvironmentKey { static let defaultValue = MetadataEditorLifecycle() }
extension EnvironmentValues {
    var metadataEditorLifecycle: MetadataEditorLifecycle {
        get { self[MetadataEditorLifecycleKey.self] }
        set { self[MetadataEditorLifecycleKey.self] = newValue }
    }
}
