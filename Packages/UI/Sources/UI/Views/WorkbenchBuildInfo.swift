import AppKit
import DWorkbench
import SwiftUI

public enum WorkbenchBuildInfo {
    public static var displayName: String {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = Bundle.main.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
        }
        return ProcessInfo.processInfo.processName
    }

    public static func formatted(_ pattern: String) -> String {
        let info = Bundle.main.infoDictionary
        return pattern.replacingOccurrences(of: "{version}", with: info?["CFBundleShortVersionString"] as? String ?? "—")
            .replacingOccurrences(of: "{build}", with: info?["DBuildLabel"] as? String ?? "—")
    }

    @MainActor public static func showAbout(_ pattern: String) {
        guard let revision = Bundle.main.infoDictionary?["DSourceCommit"] as? String else {
            NSApp.orderFrontStandardAboutPanel(nil)
            return
        }
        let credits = NSMutableAttributedString(string: formatted(pattern) + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor
        ])
        credits.append(NSAttributedString(string: String(revision.prefix(8)), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.45)
        ]))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        credits.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: "", .version: "", .credits: credits])
    }
}
