import AppKit
import DWorkbench
import Foundation
import UniformTypeIdentifiers

public enum AudioWorkbenchIsolation {
    public static func isEnabled(environment: [String: String]) -> Bool {
        #if DEBUG
        guard environment["D_AUDIO_WORKBENCH_TEST"] == "1",
              let token = environment["D_UI_TEST_SESSION"],
              UUID(uuidString: token) != nil else { return false }
        return true
        #else
        return false
        #endif
    }
}

public enum AudioExportPanelKind: Equatable, Sendable {
    case original(AudioContainer)
    case float32WAVRange

    var filenameExtension: String {
        switch self {
        case .original(.wav), .float32WAVRange: "wav"
        case .original(.caf): "caf"
        }
    }
}

public struct AudioExportPanelRequest: Equatable, Sendable {
    public let kind: AudioExportPanelKind
    public let suggestedName: String
    public let title: String
    public let explanation: String

    public init(kind: AudioExportPanelKind, suggestedName: String,
                title: String, explanation: String) {
        self.kind = kind
        self.suggestedName = suggestedName
        self.title = title
        self.explanation = explanation
    }
}

@MainActor
public protocol AudioWorkbenchPanelProviding: AnyObject {
    func chooseAudioImport() async -> URL?
    func chooseAudioExport(_ request: AudioExportPanelRequest) async -> URL?
}

@MainActor
public final class NativeAudioWorkbenchPanels: AudioWorkbenchPanelProviding {
    private let language: UILanguageStore?
    public init(language: UILanguageStore? = nil) { self.language = language }

    public func chooseAudioImport() async -> URL? {
        let panel = NSOpenPanel()
        panel.title = workflowText(language, "workbench.native.audioImport.title")
        panel.message = workflowText(language, "workbench.native.audioImport.message")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["wav", "caf"].compactMap { extensionName in
            UTType(filenameExtension: extensionName)
        }
        guard await panel.begin() == .OK else { return nil }
        return panel.url
    }

    public func chooseAudioExport(_ request: AudioExportPanelRequest) async -> URL? {
        let panel = NSSavePanel()
        panel.title = request.title
        panel.message = request.explanation
        panel.nameFieldStringValue = request.suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let type = UTType(filenameExtension: request.kind.filenameExtension) {
            panel.allowedContentTypes = [type]
        }
        guard await panel.begin() == .OK else { return nil }
        return panel.url
    }
}
