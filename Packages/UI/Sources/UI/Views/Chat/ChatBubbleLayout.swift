import SwiftUI

enum ChatComposerIdentity: Equatable {
    case empty, current(UUID), stale
    static func resolve(captured: UUID, empty: UUID, created: UUID?, selected: UUID?) -> Self {
        if selected == captured { return .current(captured) }
        if captured == empty {
            if let created, selected == created { return .current(created) }
            return selected == nil ? .empty : .stale
        }
        return selected == captured ? .current(captured) : .stale
    }
}

struct ChatMessageAcceptance: Equatable {
    let owner: ObjectIdentifier
    let session: UUID?
    let loaded: Bool
    let visible: Bool
    let count: Int
    func acceptsArrival(after old: Self) -> Bool {
        owner == old.owner && session != nil && session == old.session && loaded && old.loaded && visible && old.visible && count > old.count
    }
}

/// The row occupies the reading track; only its content-sized child paints glass.
/// A finite proposal keeps code and tables within this message's own bounds.
struct ChatBubbleLayout: Layout {
    var user: Bool
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let track = proposal.width ?? 600
        let natural = child.sizeThatFits(.unspecified).width
        let width = min(track * (user ? WorkbenchDesign.Chat.userWidthFraction : WorkbenchDesign.Chat.assistantWidthFraction), max(80, natural.isFinite ? natural : track))
        return .init(width: track, height: child.sizeThatFits(.init(width: width, height: nil)).height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let natural = child.sizeThatFits(.unspecified).width
        let width = min(bounds.width * (user ? WorkbenchDesign.Chat.userWidthFraction : WorkbenchDesign.Chat.assistantWidthFraction), max(80, natural.isFinite ? natural : bounds.width))
        child.place(at: .init(x: user ? bounds.maxX - width : bounds.minX, y: bounds.minY),
                    proposal: .init(width: width, height: nil))
    }
}

/// Once for newly accepted IDs. Streaming bytes, old history and tab restoration
/// do not affect this key, and the existing reading markers keep their identity.
struct ChatMessageEntrance: ViewModifier {
    let accepted: Bool
    @State private var entered = false
    @State private var progress: Double = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatDisplayPreferences) private var preferences
    func body(content: Content) -> some View {
        content.opacity(progress).offset(y: reduceMotion ? 0 : 8 * (1 - progress))
            .animation(reduceMotion || preferences.resolvedAppearance.lightweight || preferences.resolvedAppearance.motion == 0 ? nil : .easeOut(duration: 0.2), value: progress)
            .task(id: accepted) {
                guard accepted, !entered else { return }; entered = true
                guard !reduceMotion, !preferences.resolvedAppearance.lightweight, preferences.resolvedAppearance.motion > 0 else { return }
                var preparation = Transaction(animation: nil); preparation.disablesAnimations = true
                withTransaction(preparation) { progress = 0 }
                await Task.yield()
                guard !Task.isCancelled else { progress = 1; return }
                withAnimation(.easeOut(duration: 0.2)) { progress = 1 }
            }
    }
}

/// Measures the body separately: action width can never enlarge its glass.
struct ChatMessageStack: Layout {
    let user: Bool
    private static let toolsGap: CGFloat = WorkbenchDesign.Chat.toolsGap
    private static let toolsHeight = WorkbenchDesign.Height.messageActions
    private static let footerGap: CGFloat = WorkbenchDesign.Chat.footerGap
    struct Geometry: Equatable {
        let bubble: CGSize
        let tools: CGSize
        let foot: CGSize
        var toolsY: CGFloat { bubble.height + ChatMessageStack.toolsGap }
        var footerY: CGFloat { toolsY + ChatMessageStack.toolsHeight + ChatMessageStack.footerGap }
        var size: CGSize {
            .init(width: max(bubble.width, tools.width, foot.width),
                height: foot.height > 0 ? footerY + foot.height : toolsY + ChatMessageStack.toolsHeight)
        }
        func x(_ width: CGFloat) -> CGFloat { userAlignment ? size.width - width : 0 }
        var userAlignment = false
    }
    func measure(_ proposal: ProposedViewSize, _ subviews: Subviews) -> Geometry {
        guard subviews.count == 3 else { return .init(bubble: .zero, tools: .zero, foot: .zero) }
        let limit = proposal.width ?? 600
        let natural = subviews[0].sizeThatFits(.unspecified)
        let width = min(limit, max(1, natural.width.isFinite ? natural.width : limit))
        return .init(bubble: subviews[0].sizeThatFits(.init(width: width, height: nil)),
            tools: subviews[1].sizeThatFits(.init(width: limit, height: Self.toolsHeight)),
            foot: subviews[2].sizeThatFits(.init(width: limit, height: nil)), userAlignment: user)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { measure(proposal, subviews).size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let g = measure(proposal, subviews)
        guard subviews.count == 3 else { return }
        for (i, size, y) in [(0, g.bubble, CGFloat(0)), (1, g.tools, g.toolsY), (2, g.foot, g.footerY)] {
            subviews[i].place(at: .init(x: bounds.minX + g.x(size.width), y: bounds.minY + y), proposal: .init(width: size.width, height: size.height))
        }
    }
}
