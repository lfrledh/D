import AppKit
import DWorkbench
import SwiftUI

struct WorkbenchElapsedLabel: View {
    let start: Date
    let label: (String) -> String
    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { event in
            let seconds = max(0, Int(event.date.timeIntervalSince(start)))
            Text(label(String(format: "%d:%02d", seconds / 60, seconds % 60))).monospacedDigit()
        }
    }
}
