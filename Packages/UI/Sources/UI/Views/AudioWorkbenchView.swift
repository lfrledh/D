import DWorkbench
import Foundation
import SwiftUI

/// Stateless callbacks retained for previews and the accepted component tests. Production uses
/// `AudioWorkbenchProductionActions` and controller-owned editor input below.
public struct AudioWorkbenchActions {
    public var importOriginal: () -> Void
    public var startRecording: () -> Void
    public var finishRecording: () -> Void
    public var saveNote: (UUID, String) -> Void
    public var selectClip: (UUID?) -> Void
    public var addClip: (AudioFrameRange, String) -> Void
    public var exportOriginal: () -> Void
    public var exportRange: (AudioFrameRange) -> Void

    public init(importOriginal: @escaping () -> Void, startRecording: @escaping () -> Void,
                finishRecording: @escaping () -> Void, saveNote: @escaping (UUID, String) -> Void,
                selectClip: @escaping (UUID?) -> Void,
                addClip: @escaping (AudioFrameRange, String) -> Void,
                exportOriginal: @escaping () -> Void,
                exportRange: @escaping (AudioFrameRange) -> Void) {
        self.importOriginal = importOriginal
        self.startRecording = startRecording
        self.finishRecording = finishRecording
        self.saveNote = saveNote
        self.selectClip = selectClip
        self.addClip = addClip
        self.exportOriginal = exportOriginal
        self.exportRange = exportRange
    }
}

@MainActor
enum AudioWorkbenchButtonHandler {
    @discardableResult
    static func saveNote(documentID: UUID, editingDocumentID: UUID?, note: String,
                         actions: AudioWorkbenchActions,
                         reject: (AudioMediaError) -> Void) -> Bool {
        guard editingDocumentID == documentID else { return false }
        guard note.utf8.count <= AudioLimits.maximumNoteBytes else {
            reject(.limitExceeded)
            return false
        }
        actions.saveNote(documentID, note)
        return true
    }

    @discardableResult
    static func addClip(documentID: UUID, editingDocumentID: UUID?, existingClipCount: Int,
                        name: String, range: () -> AudioFrameRange?,
                        actions: AudioWorkbenchActions,
                        reject: (AudioMediaError) -> Void) -> Bool {
        guard editingDocumentID == documentID else { return false }
        guard !name.isEmpty, name.utf8.count <= AudioLimits.maximumNameBytes,
              existingClipCount < AudioLimits.maximumClips else {
            reject(.limitExceeded)
            return false
        }
        guard let range = range() else { return false }
        actions.addClip(range, name)
        return true
    }
}
