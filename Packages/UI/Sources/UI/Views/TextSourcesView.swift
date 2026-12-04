import AppKit
import DWorkbench
import Foundation
import SwiftUI

/// Operations are supplied by the owning project session. This view never reads a
/// source file, opens a panel, saves a project, or starts a model itself.
public struct TextSourcesViewActions {
    public let importSource: () -> Void
    public let removeSource: (UUID) -> Void
    public let useExcerpt: (UUID, NSRange?) -> Void
    public let changeQuestion: (String) -> Void
    public let ask: () -> Void
    public let cancel: () -> Void
    public let accept: (UUID) -> Void
    public let reject: (UUID) -> Void
    public let undo: () -> Void
    public let save: () -> Void

    public init(importSource: @escaping () -> Void, removeSource: @escaping (UUID) -> Void,
                useExcerpt: @escaping (UUID, NSRange?) -> Void,
                changeQuestion: @escaping (String) -> Void, ask: @escaping () -> Void,
                cancel: @escaping () -> Void, accept: @escaping (UUID) -> Void,
                reject: @escaping (UUID) -> Void, undo: @escaping () -> Void,
                save: @escaping () -> Void) {
        self.importSource = importSource
        self.removeSource = removeSource
        self.useExcerpt = useExcerpt
        self.changeQuestion = changeQuestion
        self.ask = ask
        self.cancel = cancel
        self.accept = accept
        self.reject = reject
        self.undo = undo
        self.save = save
    }
}

/// Keeps a native text selection tied to the exact source revision that displayed it.
/// A selection from an older source can therefore never be sent to a replacement source.
struct TextSourcesSelectionState: Equatable {
    private(set) var sourceID: UUID?
    private(set) var sourceRevision: UUID?
    private(set) var range = NSRange(location: NSNotFound, length: 0)

    mutating func select(_ source: TextSourceSnapshot?) {
        guard sourceID != source?.id || sourceRevision != source?.revision else { return }
        sourceID = source?.id
        sourceRevision = source?.revision
        range = NSRange(location: NSNotFound, length: 0)
    }

    mutating func record(_ range: NSRange, for source: TextSourceSnapshot) {
        guard sourceID == source.id, sourceRevision == source.revision,
              (try? TextSourceExcerpt(source: source, range: range)) != nil else {
            self.range = NSRange(location: NSNotFound, length: 0)
            return
        }
        self.range = range
    }

    func excerptRange(for source: TextSourceSnapshot) -> NSRange? {
        guard sourceID == source.id, sourceRevision == source.revision,
              (try? TextSourceExcerpt(source: source, range: range)) != nil else { return nil }
        return range
    }

    /// A notebook revision also changes for questions and answers. Those changes must
    /// not discard a selection unless its exact source identity has disappeared.
    mutating func reconcile(with sources: [TextSourceSnapshot]) {
        guard let sourceID, let sourceRevision,
              sources.contains(where: { $0.id == sourceID && $0.revision == sourceRevision }) else {
            select(nil)
            return
        }
    }
}

enum TextSourcesQuestionPresentation {
    /// The caller's stored question is the only displayed value. In particular, a
    /// rejected edit is replaced by the caller's unchanged value on the next render.
    static func displayedQuestion(_ acceptedQuestion: String) -> String { acceptedQuestion }

    static func needsReplacement(current: String, accepted: String) -> Bool {
        !current.utf8.elementsEqual(accepted.utf8)
    }
}

enum TextSourcesLayoutPolicy {
    static func stacksVertically(width: CGFloat) -> Bool { width < 760 }
    static func usesWholePanelScroll(width: CGFloat) -> Bool { stacksVertically(width: width) }
    static func stacksSourceActions(width: CGFloat) -> Bool { width < 540 }
}

enum TextSourcesHistoryPresentation {
    struct ExcerptRow: Identifiable, Equatable {
        let id: UUID
        let label: String
        let sourceName: String
        let sourceRevision: UUID
        let sourceDigest: String
        let text: String
    }

    @MainActor static func disposition(_ value: TextSourceAnswerDisposition, language: UILanguageStore? = nil) -> String {
        workflowText(language, "text.sources.disposition." + value.rawValue)
    }

    /// Citation labels are defined by the submission's excerpt order, not source order.
    /// Source resolution uses the immutable submission snapshot, including revision and digest.
    @MainActor static func excerptRows(sources: [TextSourceSnapshot], excerpts: [TextSourceExcerpt], language: UILanguageStore? = nil) -> [ExcerptRow] {
        excerpts.enumerated().map { index, excerpt in
            let source = sources.first {
                $0.id == excerpt.sourceID && $0.revision == excerpt.sourceRevision && $0.sha256 == excerpt.sourceSHA256
            }
            return ExcerptRow(id: excerpt.id, label: "[S\(index + 1)]",
                              sourceName: source?.displayName ?? workflowText(language, "text.sources.sourceMismatch"),
                              sourceRevision: excerpt.sourceRevision, sourceDigest: excerpt.sourceSHA256,
                              text: excerpt.text)
        }
    }
}
