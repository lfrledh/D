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

    enum SidebarTab {
        static let regularInset: CGFloat = 14
        static let reducedInset: CGFloat = 12
        static let tightInset: CGFloat = 10
        static let minimumInset: CGFloat = 8
        static let trackInset: CGFloat = 2
        static let itemGap: CGFloat = 2
        static let labelGap: CGFloat = 6
        static let iconSide: CGFloat = 15
    }

    enum Glass {
        static let tint = 0.70
        static let transparency = 1.0
    }

    // MARK: Shell geometry
    enum Shell {
        static let stripTop: CGFloat = 8
        static let panelTop: CGFloat = 52                 // 8 + 36 + 8
        static let minimumWindowWidth: CGFloat = 1080
        static func maximumDropletOvershoot(width: CGFloat) -> CGFloat {
            max(0, width - dropletSize) * 0.12
        }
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
        static let inactiveNavigation: Double = 0.80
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
        static let sidebarOpenWidth = Animation.spring(duration: 0.30, bounce: 0.40).delay(0.03)
        static let sidebarOpenHeight = Animation.spring(duration: 0.24, bounce: 0)
        static let sidebarClose = Animation.spring(duration: 0.26, bounce: 0.15)
        static let sidebarRevealDelay: Double = 0.16
        static let sidebarFadeIn = Animation.easeInOut(duration: 0.12)
        static let sidebarFadeOut: Double = 0.08
        static let contentFadeOut: Double = 0.15
        static let fade = Animation.easeInOut(duration: 0.2)
        static let select = Animation.spring(response: 0.3, dampingFraction: 0.85)
    }
}

extension WorkbenchDesign {
    enum SheetGeometry {
        static let settingsSize = CGSize(width: 920, height: 660)
        static let centeredPopoverSize = CGSize(width: 560, height: 520)
    }
}

extension WorkbenchDesign.Space {
    static let textBaselineGap: CGFloat = 1
    static let segmentGap: CGFloat = 2
    static let messageActionsInset: CGFloat = 3
    static let compactInset: CGFloat = 4
    static let dividerGap: CGFloat = 5
    static let iconLabelGap: CGFloat = 6
    static let captionInset: CGFloat = 7
    static let labelInset: CGFloat = 10
    static let contentInset: CGFloat = 12
    static let wideLabelInset: CGFloat = 14
    static let groupInset: CGFloat = 16
    static let historyInset: CGFloat = 20
    static let previewInset: CGFloat = 24
}

extension WorkbenchDesign {
    enum Sheet {
        static let contentInset: CGFloat = 12
        static let headingInset: CGFloat = 6
        static let sectionTopInset: CGFloat = 4
        static let blockLeading: CGFloat = 14
        static let blockTrailing: CGFloat = 12
        static let navWidth: CGFloat = 196
        static let navInset: CGFloat = 6
        static let navRowGap: CGFloat = 2
        static let navLabelInset: CGFloat = 10
        static let titleBottomInset: CGFloat = 8
        static let navRowHeight: CGFloat = 32
        static let bodyTopInset: CGFloat = 8
        static let bodyTrailingInset: CGFloat = 4
        static let swatchWidth: CGFloat = 96
        static let swatchHeight: CGFloat = 56
        static let swatchRadius: CGFloat = 8
        static let segmentInlinePadding: CGFloat = 24
    }
}

extension WorkbenchDesign {
    enum Icon {
        static let statusDot: CGFloat = 8
        static let remove: CGFloat = 10
        static let chevron: CGFloat = 11
        static let small: CGFloat = 12
        static let compactAction: CGFloat = 13
        static let tool: CGFloat = 14
        static let action: CGFloat = 15
        static let largeAction: CGFloat = 16
        static let emptyPreview: CGFloat = 28
    }
}

extension WorkbenchDesign {
    enum Stroke {
        static let hairline: CGFloat = 1
        static let dropTarget: CGFloat = 1.5
        static let selection: CGFloat = 2
        static let dashLength: CGFloat = 3
    }
}

extension WorkbenchDesign {
    enum Control {
        static let compactSide: CGFloat = 24
        static let labelIndicatorHeight: CGFloat = 20
        static let focusMarkerWidth: CGFloat = 3
        static let rowControl: CGFloat = 32
        static let numberFieldWidth: CGFloat = 64
        static let textFieldMaxWidth: CGFloat = 100
        static let audioTextFieldWidth: CGFloat = 112
        static let languageFieldWidth: CGFloat = 48
        static let countWidth: CGFloat = 18
    }
}

extension WorkbenchDesign {
    enum Menu {
        static let submenuGap: CGFloat = 4
        static let anchorGap: CGFloat = 6
        static let rowInset: CGFloat = 10
        static let labelGap: CGFloat = 8
        static let rowIcon: CGFloat = 15
        static let checkmark: CGFloat = 12
        static let disclosure: CGFloat = 11
        static let separatorInset: CGFloat = 5
        static let minWidth: CGFloat = 200
        static let maxWidth: CGFloat = 320
        static let maximumHeightFraction: CGFloat = 0.7
        static let rowVerticalPadding: CGFloat = 8
        static let leadingLabelWithIcon: CGFloat = rowInset + rowIcon + labelGap
        static let accessorySlot: CGFloat = checkmark + labelGap
        static let separatorHeight: CGFloat = 2 * separatorInset + WorkbenchDesign.Stroke.hairline
        static let separatorHorizontalPadding: CGFloat = 2 * rowInset
    }
}

extension WorkbenchDesign.Shell {
    static let modeGroupWidth: CGFloat = 2 * navModeButton + WorkbenchDesign.Space.segmentGap
    static let categorySegmentWidth: CGFloat = 56.5
    static let navigationDividerInset: CGFloat = 5
    static let navigationDividerHeight: CGFloat = 18
    static let defaultMaxSidebarWidth: CGFloat = 444
    static let minimumSidebarReservation: CGFloat = minimumCenterWidth + 2 * (WorkbenchDesign.Space.edge + WorkbenchDesign.Space.gap)
    static let draggedPanelMinimum: CGFloat = 260
}

extension WorkbenchDesign {
    enum Chat {
        static let userWidthFraction: CGFloat = 0.72
        static let assistantWidthFraction: CGFloat = 0.8
        static let toolsGap: CGFloat = 6
        static let footerGap: CGFloat = 4
        static let actionDividerHeight: CGFloat = 14
        static let maximumInputLines: Int = 10
        static let bubbleVerticalInset: CGFloat = 9
        static let minimumRulesLines: Int = 2
        static let maximumRulesLines: Int = 8
        static let singleResultWidth: CGFloat = 720
    }
}

extension WorkbenchDesign {
    enum Audio {
        static let playControl: CGFloat = 44
        static let volumeWidth: CGFloat = 96
        static let playerMaxWidth: CGFloat = 560
        static let playerSectionGap: CGFloat = 14
        static let playerSideInset: CGFloat = 22
        static let playerTopInset: CGFloat = 18
        static let playerBottomInset: CGFloat = 16
        static let promptMaximumLines: Int = 6
    }
}

extension WorkbenchDesign {
    enum Material {
        static let thumbnailSize: CGFloat = 24
        static let labelMaxWidth: CGFloat = 140
        static let insertionWidth: CGFloat = 2
        static let stripFadeWidth: CGFloat = 12
        static let promptMaximumLines: Int = 8
        static let promptMinimumHeight: CGFloat = 30
    }
}

extension WorkbenchDesign {
    enum Workflow {
        static let nodeTitleHeight: CGFloat = 40
        static let portRowHeight: CGFloat = 24
        static let gridPitch: CGFloat = 20
        static let gridDotOrigin: CGFloat = (gridPitch - WorkbenchDesign.Stroke.hairline) / 2
        static let portDiameter: CGFloat = 10
        static let portLabelInset: CGFloat = 14
        static let handControl: CGFloat = 36
        static let runDisclosureWidth: CGFloat = 30
        static let runControlHeight: CGFloat = 32
        static let actionClearance: CGFloat = 44
        static let breadcrumbMaxWidth: CGFloat = 360
        static let runDividerHeight: CGFloat = 18
        static let containerHeaderReserve: CGFloat = 96
        static let captionLineHeight: CGFloat = 16
        static let assetColumns: Int = 2
        static let candidateColumns: Int = 3
        static let toolbarBottomReserve: CGFloat = 52
        static let toolbarSideReserve: CGFloat = 16
    }
}

extension WorkbenchDesign.Ink {
    static let sheetSelection: Double = 0.22
    static let sheetButton: Double = 0.12
    static let navigationSelection: Double = 0.18
    static let fieldFocused: Double = 0.14
    static let mediaDisabled: Double = 0.4
    static let dropGuide: Double = 0.3
    static let shortcut: Double = 0.65
    static let portOutline: Double = 0.6
    static let buttonPressed: Double = 0.22
    static let toolbarResting: Double = 0.8
    static let thumbnailBadge: Double = 0.4
    static let subtleButton: Double = 0.06
    static let saved: Double = 0.55
    static let selectedDivider: Double = 0.22
    static let grid: Double = 0.10
    static let focusedChannel: Double = 0.14
}

extension WorkbenchDesign.Motion {
    static let pressScale: CGFloat = 0.96
    static let pressResponse: Double = 0.24
    static let pressDamping: Double = 0.6
}

extension WorkbenchDesign {
    enum Quick {
        static let resultColumns: Int = 2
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
            modes().frame(width: WorkbenchDesign.Shell.modeGroupWidth, height: WorkbenchDesign.Height.control)
            Rectangle().fill(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.divider))
                .frame(width: WorkbenchDesign.Stroke.hairline, height: WorkbenchDesign.Shell.navigationDividerHeight).padding(.horizontal, WorkbenchDesign.Shell.navigationDividerInset).accessibilityHidden(true)
            ZStack { context() }.frame(width: WorkbenchDesign.Shell.navContextWidth, height: WorkbenchDesign.Height.control)
                .accessibilityElement(children: .contain).accessibilityIdentifier("workbench-nav-context")
        }
        .padding(WorkbenchDesign.Space.compactInset).frame(width: WorkbenchDesign.Shell.navWidth, height: WorkbenchDesign.Height.bar)
        .workbenchPanel(in: Capsule())
        .accessibilityElement(children: .contain).accessibilityIdentifier("workbench-nav")
    }
}

struct WorkbenchControlShape: InsettableShape, Equatable {
    private enum Outline: Equatable { case circle, capsule, rounded(CGFloat) }
    private let outline: Outline
    private var inset: CGFloat = 0

    private init(_ outline: Outline) { self.outline = outline }
    static let circle = Self(.circle)
    static let capsule = Self(.capsule)
    static let block = Self.rounded(WorkbenchDesign.Radius.block)
    static let rectangle = Self.rounded(0)
    static func rounded(_ radius: CGFloat) -> Self { Self(.rounded(radius)) }

    func path(in rect: CGRect) -> Path {
        switch outline {
        case .circle: Circle().inset(by: inset).path(in: rect)
        case .capsule: Capsule().inset(by: inset).path(in: rect)
        case .rounded(let radius):
            RoundedRectangle(cornerRadius: radius, style: .continuous).inset(by: inset).path(in: rect)
        }
    }

    func inset(by amount: CGFloat) -> Self {
        var shape = self
        shape.inset += amount
        return shape
    }
}

struct WorkbenchChromeButtonStyle: ButtonStyle {
    let shape: WorkbenchControlShape
    var hoverOpacity = WorkbenchDesign.Ink.iconHover
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        let ink = preferences.resolvedAppearance.palette(for: scheme).foregroundColor
        configuration.label.modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed,
            ink: ink, hoverOpacity: hoverOpacity))
    }
}

// The preparation cell in UI/State still uses the original capsule-only API.
extension WorkbenchChromeButtonStyle {
    @available(*, deprecated, message: "Pass the shape used for the control's plate.")
    init() { self.init(shape: .capsule) }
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
        // The canvas and results track the layout change without the plate's rebound.
        let layout = Animation.easeInOut(duration: expanded ? 0.30 : 0.26).delay(expanded ? 0.03 : 0)
        content.animation(policy.morphDuration == nil ? nil : layout, value: expanded)
    }
}

struct WorkbenchDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.dLanguageStore) private var language
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: WorkbenchDesign.Space.block) {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: WorkbenchDesign.Icon.small))
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: WorkbenchDesign.Height.row)
                .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap)
                .contentShape(RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block))
                .accessibilityValue(workflowText(language, configuration.isExpanded
                    ? "metadata.panel.workspace.treeExpanded" : "metadata.panel.workspace.treeCollapsed"))
            if configuration.isExpanded {
                configuration.content.disclosureGroupStyle(WorkbenchDisclosureStyle())
                    .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.bottom, WorkbenchDesign.Space.block)
            }
        }
    }
}
