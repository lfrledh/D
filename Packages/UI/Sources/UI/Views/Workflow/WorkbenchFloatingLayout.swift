import SwiftUI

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
