import DWorkbench
import SwiftUI

struct VideoDurationDescription: View {
    let node: WorkflowNode
    var raw: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if let seconds = Self.seconds(node: node, raw: raw) {
            Text(workflowText(language, "workflow.video.duration", arguments: ["seconds": seconds]))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("video-duration")
        }
    }

    static func seconds(node: WorkflowNode, raw: [String: String] = [:]) -> String? {
        // An incomplete edit supersedes the last parsed value, even when empty.
        func integer(_ key: String) -> Int? {
            if let text = raw[key] { return Int(text) }
            return node.parameters[key]?.integer
        }
        guard WorkflowVideoRecipe.isTimingField("frameCount", operationID: node.operationID),
              let frames = integer("frameCount"), frames > 0,
              let rate = integer("frameRate"), rate > 0, Int32(exactly: rate) != nil else { return nil }

        var denominator = 1
        let key = "frameRateDenominator"
        if WorkflowVideoRecipe.isTimingField(key, operationID: node.operationID), raw[key] != nil || node.parameters[key] != nil {
            guard let value = integer(key), value > 0, Int32(exactly: value) != nil else { return nil }
            denominator = value
        }
        let (ticks, overflow) = frames.multipliedReportingOverflow(by: denominator)
        guard !overflow else { return nil }
        // Round the rational duration once. Below ten seconds ticks < 10 × Int32.max.
        if ticks < 10 * rate {
            let tenths = (ticks * 10 + rate / 2) / rate
            return "\(tenths / 10).\(tenths % 10)"
        }
        let (whole, remainder) = ticks.quotientAndRemainder(dividingBy: rate)
        return String(whole + (remainder * 2 >= rate ? 1 : 0))
    }
}
