import Foundation

/// Content measurements include the header, page insets and footer. Before
/// measuring the live page, resolve(in:) supplies the available viewport.
public struct WorkbenchChildPanelSize: Equatable, Sendable {
    private enum Kind: Sendable, Equatable {
        case ask, form, read, browse, media, popover, settings
        case legacy(CGSize, download: Bool)
    }
    private let kind: Kind
    private init(_ kind: Kind) { self.kind = kind }
    public init() { self = .read }
    public static let ask = Self(.ask)
    public static let form = Self(.form)
    public static let read = Self(.read)
    public static let browse = Self(.browse)
    public static let media = Self(.media)
    public static let popover = Self(.popover)
    public static let settings = Self(.settings)

    // Internal compatibility for pre-migration callers and their regression tests.
    package static let alert = ask
    package var isAlert: Bool { self == .ask }
    package init(width: CGFloat = 840, height: CGFloat = 560, download: Bool = false) {
        self.init(.legacy(CGSize(width: width, height: height), download: download))
    }

    /// The host owns the page margin. Only browsers and settings align
    /// outside text to the inside of a card, rather than its outer edge.
    package var pageInset: CGFloat {
        switch kind {
        case .ask, .form, .read: 20
        case .browse, .settings, .media, .popover, .legacy: WorkbenchDesign.Sheet.contentInset
        }
    }

    package var textInsetWithinPage: CGFloat {
        switch kind {
        case .ask, .form, .read: 0
        case .browse, .settings: WorkbenchDesign.Sheet.blockLeading
        case .media, .popover, .legacy: WorkbenchDesign.Sheet.headingInset
        }
    }

    package func resolve(in parent: CGSize) -> CGSize {
        resolve(in: parent, content: .zero)
    }

    package func resolve(in parent: CGSize, content: CGSize, fontSize: CGFloat = WorkbenchDesign.Font.body,
                 mediaAspectRatio: CGFloat? = nil) -> CGSize {
        let limit = CGSize(width: max(1, parent.width - 48), height: max(1, parent.height - 48))
        let scale = fontSize > 0 && fontSize.isFinite ? fontSize / WorkbenchDesign.Font.body : 1
        let height = content.height > 0 ? content.height : limit.height
        let proposed: CGSize
        switch kind {
        case .ask: proposed = .init(width: 360 * scale, height: height)
        case .form: proposed = .init(width: 460 * scale, height: height)
        case .read: proposed = .init(width: 640 * scale, height: height)
        case .settings, .browse:
            proposed = .init(width: min(1200, max(720, parent.width * 0.82)),
                             height: min(860, max(480, parent.height * 0.86)))
        case .media:
            let width = min(limit.width, parent.width * 0.86)
            let height = min(limit.height, parent.height * 0.86)
            let ratio = mediaAspectRatio ?? (content.height > 0 ? content.width / content.height : 0)
            if ratio.isFinite && ratio > 0 {
                proposed = .init(width: min(width, height * ratio), height: min(height, width / ratio))
            } else {
                // Text, audio and media still loading have no known picture aspect.
                proposed = .init(width: width, height: height)
            }
        case .popover:
            proposed = .init(width: content.width > 0 ? min(content.width, 360) : 360, height: height)
        case let .legacy(size, download):
            proposed = download
                ? .init(width: min(size.width, parent.width * 0.82, parent.width - 64),
                        height: min(size.height, parent.height * 0.78, parent.height - 64))
                : size
        }
        return .init(width: max(1, min(proposed.width, limit.width)),
                     height: max(1, min(proposed.height, limit.height)))
    }

    /// Equal action widths are resolved before measuring wrapped label heights.
    package func actionSlots(count: Int, widest: CGFloat, available: CGFloat?) -> (width: CGFloat, stacked: Bool) {
        guard count > 0 else { return (0, false) }
        let gap = WorkbenchDesign.Space.gap
        let natural = self == .form ? max(widest, WorkbenchDesign.Height.sheetRow * 2) : widest
        let ideal = count == 2 ? natural * 2 + gap : natural
        let width = max(0, available.flatMap { $0.isFinite ? $0 : nil } ?? ideal)
        let pair = max(0, (width - gap) / 2)
        let stack = count > 2 || (count == 2 && widest > pair)
        let limit = count == 2 && !stack ? pair : width
        return (self == .form && !stack ? min(natural, limit) : limit, stack)
    }

    /// Keep the top edge unless growth would put the footer outside the window.
    /// An explicit drag still has the original eight-point travel limit.
    package static func frame(in bounds: CGRect, size: CGSize, top: CGFloat? = nil, dragged: CGPoint? = nil) -> CGRect {
        let inset: CGFloat = dragged == nil ? 24 : WorkbenchDesign.Space.edge
        let dx = min(inset, max(0, (bounds.width - size.width) / 2))
        let dy = min(inset, max(0, (bounds.height - size.height) / 2))
        let x = dragged?.x ?? (bounds.midX - size.width / 2)
        let y = dragged?.y ?? top ?? (bounds.midY - size.height / 2)
        return CGRect(x: max(bounds.minX + dx, min(x, bounds.maxX - size.width - dx)),
                      y: max(bounds.minY + dy, min(y, bounds.maxY - size.height - dy)),
                      width: size.width, height: size.height)
    }
}

extension WorkbenchChildPanelSize {
    /// Use the same vertical and submenu placements as the menu. Prefer an
    /// unobstructed side when a short window would otherwise lose the footer.
    @MainActor package static func popoverFrame(size: CGSize, anchor: CGRect, area: CGRect) -> CGRect {
        let size = CGSize(width: min(size.width, area.width), height: min(size.height, area.height))
        let vertical = WorkbenchPopupOverlay.menuFrame(size: size, anchor: anchor, parent: nil, area: area)
        if vertical.height < size.height || vertical.intersects(anchor) {
            let side = WorkbenchPopupOverlay.menuFrame(size: size, anchor: anchor, parent: anchor, area: area)
            if !side.intersects(anchor) { return side }
        }
        return vertical
    }
}
