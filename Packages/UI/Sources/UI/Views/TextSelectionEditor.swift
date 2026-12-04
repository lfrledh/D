import AppKit
import DWorkbench
import SwiftUI

/// The native editor deliberately compares UTF-8 bytes.  Swift `String` equality
/// normalizes canonically equivalent text, while a draft revision must retain the
/// exact bytes the user entered.
enum TextSelectionEditorState {
    static func needsTextReplacement(current: String, incoming: String) -> Bool {
        !current.utf8.elementsEqual(incoming.utf8)
    }

    static func validRange(_ range: NSRange, in document: TextDraftDocument) -> NSRange? {
        guard (try? TextRewriteSelection(document: document, range: range)) != nil else { return nil }
        return range
    }

    static func validCursorRange(_ range: NSRange, in document: TextDraftDocument) -> NSRange? {
        guard range.location != NSNotFound, range.location >= 0, range.length == 0,
              range.location <= document.text.utf16.count else { return nil }
        let index = String.Index(utf16Offset: range.location, in: document.text)
        guard index == document.text.endIndex || document.text.indices.contains(index) else { return nil }
        return range
    }

    static func validRange(_ range: NSRange, inNativeText text: String, document: TextDraftDocument) -> NSRange? {
        guard let nativeDocument = try? TextDraftDocument(id: document.id, revision: document.revision, text: text),
              (try? TextRewriteSelection(document: nativeDocument, range: range)) != nil else { return nil }
        return range
    }
}
