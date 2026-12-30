import AppKit
import AVKit
import ImageIO
import DWorkbench
import Observation
import SwiftUI

/// Read-only native text, with native selection/copy/find and stable reading offset.
struct WorkflowViewerText:NSViewRepresentable {
    let text:String
    let query:String
    let next:Int
    var readingIdentity: WorkflowDatum? = nil
    var onSelection: ((NSRange) -> Void)? = nil
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    final class Coordinator: NSObject, NSTextViewDelegate {
        var query = ""
        var next = 0
        var last = NSRange(location: 0, length: 0)
        var readingIdentity: WorkflowDatum?
        var selected: ((NSRange) -> Void)?
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let selected else { return }
            let range = view.selectedRanges.count == 1 ? view.selectedRange() : NSRange(location: 0, length: 0)
            Task { @MainActor [weak view] in
                guard let view, view.selectedRanges.count != 1 || view.selectedRange() == range else { return }
                selected(range)
            }
        }
    }
    func makeCoordinator()->Coordinator { Coordinator() }
    func makeNSView(context:Context)->NSScrollView {
        let view=NSTextView();view.isEditable=false;view.isSelectable=true;view.isRichText=false;view.usesFindBar=true
        view.font = .preferredFont(forTextStyle:.body);view.isVerticallyResizable=true;view.isHorizontallyResizable=false
        view.autoresizingMask=[.width];view.textContainer?.widthTracksTextView=true;view.textContainerInset=CGSize(width:12,height:12)
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.documentView=view
        if onSelection != nil { view.delegate = context.coordinator }
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let view=scroll.documentView as? NSTextView else { return }
        context.coordinator.selected = onSelection
        WorkbenchNativeTextAppearance.apply(scroll,editor:view,color:NSColor(preferences.resolvedAppearance.palette(for:scheme).foregroundColor))
        let size = CGFloat(preferences.textPointSize)
        if view.font?.pointSize != size { view.font = .systemFont(ofSize: size) }
        if !view.string.utf8.elementsEqual(text.utf8) {
            let preserve = readingIdentity != nil && context.coordinator.readingIdentity == readingIdentity
            let selection = view.selectedRange(), origin = scroll.contentView.bounds.origin
            let previous = view.string as NSString
            let selected = preserve && selection.length > 0 && NSMaxRange(selection) <= previous.length ? previous.substring(with: selection) : nil
            var ordinal = 0
            if let selected {
                var cursor = 0
                while cursor < selection.location {
                    let match = previous.range(of: selected, range: NSRange(location: cursor, length: previous.length-cursor))
                    if match.location == NSNotFound || match.location >= selection.location { break }
                    ordinal += 1;cursor = NSMaxRange(match)
                }
            }
            view.string=text;context.coordinator.last=NSRange(location:0,length:0)
            if preserve {
                let updated = text as NSString
                var range = NSRange(location: min(selection.location, updated.length), length: 0)
                if let selected {
                    // Preserve the exact occurrence when localized headings change length.
                    // Searching forward from the old offset can jump to a later equal value.
                    var cursor = 0
                    for occurrence in 0...ordinal {
                        let match = updated.range(of: selected, range: NSRange(location: cursor, length: updated.length-cursor))
                        if match.location == NSNotFound { break }
                        if occurrence == ordinal { range = match;break }
                        cursor = NSMaxRange(match)
                    }
                }
                view.setSelectedRange(range)
                scroll.contentView.scroll(to: origin);scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        context.coordinator.readingIdentity = readingIdentity
        guard context.coordinator.query != query || context.coordinator.next != next else { return }
        let changed=context.coordinator.query != query
        context.coordinator.query=query;context.coordinator.next=next
        guard !query.isEmpty else { return }
        let native=text as NSString, start=changed ? 0:min(native.length,NSMaxRange(context.coordinator.last))
        var found=native.range(of:query,options:[.caseInsensitive,.diacriticInsensitive],range:NSRange(location:start,length:native.length-start))
        if found.location == NSNotFound { found=native.range(of:query,options:[.caseInsensitive,.diacriticInsensitive]) }
        if found.location != NSNotFound { context.coordinator.last=found;view.setSelectedRange(found);view.scrollRangeToVisible(found) }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
}
