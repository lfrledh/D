import SwiftUI

struct WorkbenchShellLayout: Equatable {
    let viewport: CGSize
    let navigationTop: CGFloat
    let modeWidth: CGFloat
    let widths: WorkbenchPanelWidths
    let leading: Bool
    let trailing: Bool
    init(viewport: CGSize, navigationTop: CGFloat, modeWidth: CGFloat = 232,
         requested: WorkbenchPanelWidths, leading: Bool, trailing: Bool) {
        self.viewport = viewport; self.navigationTop = navigationTop; self.modeWidth = modeWidth
        self.leading = leading; self.trailing = trailing
        let maximum = Self.maximumWidth(at: viewport.width)
        widths = .init(leading: min(requested.leading, maximum), trailing: min(requested.trailing, maximum))
    }
    static func maximumWidth(at width: CGFloat) -> CGFloat { max(0, (width - WorkbenchDesign.Shell.minimumSidebarReservation) / 2) }
    var panelTop: CGFloat { WorkbenchDesign.Shell.panelTop }
    var panelHeight: CGFloat { max(1, viewport.height - panelTop - WorkbenchDesign.Space.gap) }
    func panel(leading: Bool) -> CGRect {
        let width = leading ? widths.leading : widths.trailing
        return .init(x: leading ? WorkbenchDesign.Space.gap : viewport.width - WorkbenchDesign.Space.gap - width, y: panelTop, width: width, height: panelHeight)
    }
    var center: CGRect {
        let left = WorkbenchDesign.Space.gap + (leading ? widths.leading : WorkbenchDesign.Shell.dropletSize) + WorkbenchDesign.Space.gap
        let right = viewport.width - WorkbenchDesign.Space.gap - (trailing ? widths.trailing : WorkbenchDesign.Shell.dropletSize) - WorkbenchDesign.Space.gap
        return .init(x: left, y: panelTop, width: max(1, right - left), height: panelHeight)
    }
    var navigationWidth: CGFloat { max(264, min(600, viewport.width - 2 * (16 + modeWidth + 12))) }
}
private struct WorkbenchNavigationTopKey: EnvironmentKey { static let defaultValue: CGFloat = WorkbenchDesign.Shell.stripTop }
private struct WorkbenchNavigationModeWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 232 }
extension EnvironmentValues {
    @Entry var workbenchMaximumSidebarWidth: CGFloat = WorkbenchDesign.Shell.defaultMaxSidebarWidth
    var workbenchNavigationTop: CGFloat { get { self[WorkbenchNavigationTopKey.self] } set { self[WorkbenchNavigationTopKey.self] = newValue } }
    var workbenchNavigationModeWidth: CGFloat { get { self[WorkbenchNavigationModeWidthKey.self] } set { self[WorkbenchNavigationModeWidthKey.self] = newValue } }
}

/// Controls belong to the central operation area, never the full window corner.
enum WorkbenchFloatingLayout {
    static func runPanelHeight(available: CGFloat) -> CGFloat { min(420, max(120, available - 152)) }
    static func canvasTools(center: CGRect, dockWidth: CGFloat, toolsWidth: CGFloat, runPanelHeight: CGFloat = 0, panelWidth: CGFloat? = nil) -> CGRect {
        let dock = CGRect(x: center.midX - dockWidth / 2, y: center.maxY - WorkbenchDesign.Space.edge - WorkbenchDesign.Height.runDock, width: dockWidth, height: WorkbenchDesign.Height.runDock)
        var tools = CGRect(x: center.maxX - WorkbenchDesign.Space.edge - toolsWidth, y: center.maxY - WorkbenchDesign.Space.contentInset - WorkbenchDesign.Height.bar, width: toolsWidth, height: WorkbenchDesign.Height.bar)
        if tools.intersects(dock.insetBy(dx: -WorkbenchDesign.Space.gap, dy: -WorkbenchDesign.Space.gap)) {
            tools.origin.y = max(center.minY, dock.minY - WorkbenchDesign.Space.gap - tools.height)
        }
        if runPanelHeight > 0 {
            let width = panelWidth ?? WorkflowDockLayout.panelWidth(available: center.width)
            let panel = CGRect(x: center.midX - width / 2, y: dock.minY - WorkbenchDesign.Space.gap - runPanelHeight,
                               width: width, height: runPanelHeight)
            if tools.intersects(panel.insetBy(dx: -WorkbenchDesign.Space.gap, dy: -WorkbenchDesign.Space.gap)) {
                tools.origin.y = max(center.minY, panel.minY - WorkbenchDesign.Space.gap - tools.height)
            }
        }
        return tools
    }
}
