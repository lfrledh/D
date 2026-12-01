import SwiftUI

enum WorkbenchDesign {
    // MARK: Spacing (pt)
    enum Space {
        static let edge: CGFloat = 8          // window edge → any top-level glass
        static let gap: CGFloat = 8           // between top-level glass pieces
        static let inset: CGFloat = 8         // panel content ↔ panel glass edge; panel bottom padding
        static let cornerInset: CGFloat = 4   // panel header row (toggle, tabs) ↔ panel glass edge
        static let block: CGFloat = 8         // between content blocks inside a panel
        static let composerSide: CGFloat = 12 // composer ↔ center column edges
    }

    // MARK: Corner radii (always .continuous; capsules use Capsule())
    enum Radius {
        static let window: CGFloat = 26       // sheets
        static let panel: CGFloat = 18        // side panels, droplet, node cards, menus, message bubbles
        static let block: CGFloat = 10        // content blocks, menu rows, thumbnails
        static let composer: CGFloat = 24
        static let sheetBlock: CGFloat = 14
        static let sheetRow: CGFloat = 8
        static let media: CGFloat = 12
        static let player: CGFloat = 26
    }

    // MARK: Control heights
    enum Height {
        static let bar: CGFloat = 36              // top-level capsules, droplet
        static let control: CGFloat = 28          // buttons inside bars, header row, fields
        static let tab: CGFloat = 24              // tab items inside a 28 track
        static let composerControl: CGFloat = 32
        static let messageActions: CGFloat = 30
        static let messageAction: CGFloat = 24
        static let row: CGFloat = 40              // min row height in a content block
        static let sheetRow: CGFloat = 44
        static let menuRow: CGFloat = 30
        static let runDock: CGFloat = 44
        static let composerSingle: CGFloat = 48
        static let modelBlock: CGFloat = 52
    }

    // MARK: Shell geometry
    enum Shell {
        static let stripTop: CGFloat = 8
        static let panelTop: CGFloat = 52                 // 8 + 36 + 8
        static let panelWidth: CGFloat = 288              // both sides
        static let compactPanelWidth: CGFloat = 256       // available width < 1180
        static let compactThreshold: CGFloat = 1180
        static let dropletSize: CGFloat = 36
        static let toggleSize: CGFloat = 28               // expanded toggle, at Space.cornerInset
        static let minimumCenterWidth: CGFloat = 360
        static let navModeButton: CGFloat = 28
        static let navContextWidth: CGFloat = 232
        static let navWidth: CGFloat = 309                // 4 + 28 + 2 + 28 + 5 + 1 + 5 + 232 + 4
        static let globalWidth: CGFloat = 96              // 4 + 28 * 3 + 2 * 2 + 4
        static let trafficLightCenterY: CGFloat = 26
        static let trafficLightLeading: CGFloat = 20
    }

    // MARK: Type (default text size 13; scale with the existing text-size preference)
    enum Font {
        static let body: CGFloat = 13
        static let caption: CGFloat = 12
        static let title: CGFloat = 15
        static let sheetTitle: CGFloat = 17
        static let lineSpacingBody: CGFloat = 13 * 0.4
        static let lineSpacingInput: CGFloat = 13 * 0.45
    }

    // MARK: Overlay opacities over palette.foregroundColor ("ink")
    enum Ink {
        static let block: Double = 0.07
        static let field: Double = 0.09
        static let track: Double = 0.08
        static let toggle: Double = 0.10
        static let hover: Double = 0.10
        static let iconHover: Double = 0.16
        static let selected: Double = 0.20
        static let listSelected: Double = 0.14
        static let separator: Double = 0.09
        static let divider: Double = 0.20
        static let menuSeparator: Double = 0.12
        static let menuHover: Double = 0.12
        static let disabled: Double = 0.45   // opacity of a disabled control
    }

    // MARK: Motion
    enum Motion {
        static let droplet = Animation.timingCurve(0.34, 1.32, 0.64, 1, duration: 0.55)
        static let dropletWidthDelayOnOpen: Double = 0.08
        static let dropletHeightDelayOnClose: Double = 0.12
        static let contentFadeOut: Double = 0.15
        static let fade = Animation.easeInOut(duration: 0.2)
        static let select = Animation.spring(response: 0.3, dampingFraction: 0.85)
    }
}

extension WorkbenchPalette {
    /// Foreground color at a design-token opacity, e.g. `palette.ink(WorkbenchDesign.Ink.block)`.
    func ink(_ opacity: Double) -> Color { foregroundColor.opacity(opacity) }
}

/// The owning workspace supplies the context menu or category control. The two
/// mode buttons stay in the window host as its retained pages switch.
struct WorkbenchNavigationShell<Modes: View, Context: View>: View {
    @ViewBuilder let modes: () -> Modes
    @ViewBuilder let context: () -> Context
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            modes().frame(width: 58, height: 28)
            Rectangle().fill(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.divider))
                .frame(width: 1, height: 18).padding(.horizontal, 5).accessibilityHidden(true)
            ZStack { context() }.frame(width: 232, height: 28)
                .accessibilityElement(children: .contain).accessibilityIdentifier("workbench-nav-context")
        }
        .padding(4).frame(width: WorkbenchDesign.Shell.navWidth, height: WorkbenchDesign.Height.bar)
        .workbenchPanel(in: Capsule())
        .accessibilityElement(children: .contain).accessibilityIdentifier("workbench-nav")
    }
}

struct WorkbenchChromeButtonStyle: ButtonStyle {
    var shapeIsCircle = true
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        let ink = preferences.resolvedAppearance.palette(for: scheme).foregroundColor
        configuration.label.modifier(WorkbenchButtonFeedback(shape: Capsule(), isPressed: configuration.isPressed,
            ink: ink, hoverOpacity: shapeIsCircle ? WorkbenchDesign.Ink.iconHover : WorkbenchDesign.Ink.hover))
    }
}

struct WorkbenchMeasuredID: ViewModifier {
    let id: String?
    @ViewBuilder func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

struct WorkbenchSidebarMotion: ViewModifier {
    let expanded: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let policy = WorkbenchEffectsPolicy(appearance: preferences.resolvedAppearance, reduceMotion: reduceMotion,
            reduceTransparency: false, increasedContrast: false)
        let delay = expanded ? WorkbenchDesign.Motion.dropletWidthDelayOnOpen : 0
        content.animation(policy.morphDuration == nil ? nil : WorkbenchDesign.Motion.droplet.delay(delay), value: expanded)
    }
}
