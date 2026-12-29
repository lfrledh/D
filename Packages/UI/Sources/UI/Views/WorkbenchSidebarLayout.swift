import SwiftUI

/// Visibility belongs to the workbench, not a particular modality or document.
@MainActor @Observable final class WorkbenchSidebarState {
    var leading = true
    var trailing = false
    var leadingOverride: CGFloat?
    var trailingOverride: CGFloat?
    func requestedWidths(at available: CGFloat) -> WorkbenchPanelWidths {
        let defaults = WorkbenchSidebarLayout.widths(available: available)
        return .init(leading: leadingOverride ?? defaults.leading, trailing: trailingOverride ?? defaults.trailing)
    }
    init(leading: Bool = true, trailing: Bool = false) { self.leading = leading; self.trailing = trailing }
}

private struct WorkbenchSidebarsKey: EnvironmentKey {
    static let defaultValue: WorkbenchSidebarState? = nil
}

extension EnvironmentValues {
    @Entry var workbenchTabCounterweight: HorizontalEdge? = nil
    var workbenchSidebars: WorkbenchSidebarState? {
        get { self[WorkbenchSidebarsKey.self] }
        set { self[WorkbenchSidebarsKey.self] = newValue }
    }
}

enum WorkbenchSidebarLayout {
    static let leadingWidth = WorkbenchDesign.Shell.panelWidth
    static let trailingWidth = WorkbenchDesign.Shell.panelWidth
    static let buttonDiameter = WorkbenchDesign.Shell.dropletSize
    static let buttonInset = WorkbenchDesign.Space.cornerInset
    static let gap = WorkbenchDesign.Space.gap
    // Keep both panels available at the minimum supported window size.
    static let minimumWindowWidth = WorkbenchDesign.Shell.minimumWindowWidth
    static func widths(available: CGFloat) -> WorkbenchPanelWidths {
        available < WorkbenchDesign.Shell.compactThreshold
            ? .init(leading: WorkbenchDesign.Shell.compactPanelWidth, trailing: WorkbenchDesign.Shell.compactPanelWidth)
            : .init(leading: leadingWidth, trailing: trailingWidth)
    }
    static func visible(available: CGFloat, leading: Bool, trailing: Bool, preferTrailing: Bool = false) -> (leading: Bool, trailing: Bool) {
        guard available < minimumWindowWidth else { return (leading, trailing) }
        let widths = widths(available: available)
        let budget = available - 32 - 2 * gap - WorkbenchDesign.Shell.minimumCenterWidth
        let first = preferTrailing ? widths.trailing : widths.leading
        let firstRequested = preferTrailing ? trailing : leading
        let firstShown = firstRequested && budget >= first + 48
        let second = preferTrailing ? widths.leading : widths.trailing
        let secondRequested = preferTrailing ? leading : trailing
        let secondShown = secondRequested && budget >= (firstShown ? first : 48) + second
        return preferTrailing ? (secondShown, firstShown) : (firstShown, secondShown)
    }
    static func occupiedWidth(_ expanded: Bool, leading: Bool, available: CGFloat = 1280) -> CGFloat {
        let widths = widths(available: available)
        return (expanded ? (leading ? widths.leading : widths.trailing) : buttonDiameter) + gap
    }
}

struct WorkbenchPanelWidths: Equatable {
    var leading = WorkbenchDesign.Shell.panelWidth
    var trailing = WorkbenchDesign.Shell.panelWidth
}
private struct WorkbenchPanelWidthsKey: EnvironmentKey { static let defaultValue = WorkbenchPanelWidths() }
extension EnvironmentValues {
    var workbenchPanelWidths: WorkbenchPanelWidths {
        get { self[WorkbenchPanelWidthsKey.self] }
        set { self[WorkbenchPanelWidthsKey.self] = newValue }
    }
}
