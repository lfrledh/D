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
    static func maximumWidth(at width: CGFloat) -> CGFloat { max(0, (width - 392) / 2) }
    var panelTop: CGFloat { WorkbenchDesign.Shell.panelTop }
    var panelHeight: CGFloat { max(1, viewport.height - panelTop - 8) }
    func panel(leading: Bool) -> CGRect {
        let width = leading ? widths.leading : widths.trailing
        return .init(x: leading ? 8 : viewport.width - 8 - width, y: panelTop, width: width, height: panelHeight)
    }
    var center: CGRect {
        let left = 8 + (leading ? widths.leading : 36) + 8
        let right = viewport.width - 8 - (trailing ? widths.trailing : 36) - 8
        return .init(x: left, y: panelTop, width: max(1, right - left), height: panelHeight)
    }
    var navigationWidth: CGFloat { max(264, min(600, viewport.width - 2 * (16 + modeWidth + 12))) }
}
private struct WorkbenchNavigationTopKey: EnvironmentKey { static let defaultValue: CGFloat = 8 }
private struct WorkbenchNavigationModeWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 232 }
extension EnvironmentValues {
    @Entry var workbenchMaximumSidebarWidth: CGFloat = 444
    var workbenchNavigationTop: CGFloat { get { self[WorkbenchNavigationTopKey.self] } set { self[WorkbenchNavigationTopKey.self] = newValue } }
    var workbenchNavigationModeWidth: CGFloat { get { self[WorkbenchNavigationModeWidthKey.self] } set { self[WorkbenchNavigationModeWidthKey.self] = newValue } }
}

/// Controls belong to the central operation area, never the full window corner.
enum WorkbenchFloatingLayout {
    static func runPanelHeight(available: CGFloat) -> CGFloat { min(420, max(120, available - 152)) }
    static func canvasTools(center: CGRect, dockWidth: CGFloat, toolsWidth: CGFloat, runPanelHeight: CGFloat = 0, panelWidth: CGFloat? = nil) -> CGRect {
        let dock = CGRect(x: center.midX - dockWidth / 2, y: center.maxY - 8 - 44, width: dockWidth, height: 44)
        var tools = CGRect(x: center.maxX - 8 - toolsWidth, y: center.maxY - 12 - 36, width: toolsWidth, height: 36)
        if tools.intersects(dock.insetBy(dx: -8, dy: -8)) {
            tools.origin.y = max(center.minY, dock.minY - 8 - tools.height)
        }
        if runPanelHeight > 0 {
            let width = panelWidth ?? WorkflowDockLayout.panelWidth(available: center.width)
            let panel = CGRect(x: center.midX - width / 2, y: dock.minY - 8 - runPanelHeight,
                               width: width, height: runPanelHeight)
            if tools.intersects(panel.insetBy(dx: -8, dy: -8)) {
                tools.origin.y = max(center.minY, panel.minY - 8 - tools.height)
            }
        }
        return tools
    }
}
