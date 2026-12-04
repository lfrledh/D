import DInference
import DWorkbench
import Foundation
import SwiftUI
import Observation

public enum AudioCreationPresentation { case complete, content, parameters }

/// Shared by the editor and its collapsible parameter surface. Closing a popover must
/// not silently lose an unapplied interval; changing document/source resets it explicitly.
@MainActor @Observable public final class AudioCreationRangeState {
    var startText = ""
    var endText = ""
    var pendingMessage: String?
    private(set) var contextID: UUID?
    private var sourceID: UUID?
    private var appliedRange: AudioFrameRange?
    private var initialized = false
    public init() {}
    func synchronize(contextID: UUID?, range: AudioFrameRange?, source: ProjectAsset?) {
        guard !initialized || self.contextID != contextID || sourceID != source?.id || appliedRange != range else { return }
        initialized = true
        self.contextID = contextID; sourceID = source?.id; appliedRange = range
        let values = AudioCreationButtonHandler.displayedRange(range, source: source)
        startText = values.0; endText = values.1; pendingMessage = nil
    }
}
