import SwiftUI

package enum WorkbenchDesign {
    // MARK: Spacing (pt)
    package enum Space {
        package static let edge: CGFloat = 8          // window edge → any top-level glass
        package static let gap: CGFloat = 8           // between top-level glass pieces
        package static let inset: CGFloat = 8         // panel content ↔ panel glass edge; panel bottom padding
        package static let cornerInset: CGFloat = 4   // panel header row (toggle, tabs) ↔ panel glass edge
        package static let block: CGFloat = 8         // between content blocks inside a panel
        package static let composerSide: CGFloat = 12 // composer ↔ center column edges
    }

    // MARK: Corner radii (always .continuous; capsules use Capsule())
    package enum Radius {
        package static let window: CGFloat = 26       // sheets
        package static let panel: CGFloat = 18        // side panels, droplet, node cards, menus, message bubbles
        package static let block: CGFloat = 10        // content blocks, menu rows, thumbnails
        package static let composer: CGFloat = 24
        package static let sheetBlock: CGFloat = 14
        package static let sheetRow: CGFloat = 8
        package static let media: CGFloat = 12
        package static let player: CGFloat = 26
    }

    // MARK: Control heights
    package enum Height {
        package static let bar: CGFloat = 36              // top-level capsules, droplet
        package static let control: CGFloat = 28          // buttons inside bars, header row, fields
        package static let tab: CGFloat = 24              // tab items inside a 28 track
        package static let composerControl: CGFloat = 32
        package static let messageActions: CGFloat = 30
        package static let messageAction: CGFloat = 24
        package static let row: CGFloat = 40              // min row height in a content block
        package static let sheetRow: CGFloat = 44
        package static let menuRow: CGFloat = 30
        package static let runDock: CGFloat = 44
        package static let composerSingle: CGFloat = 48
        package static let modelBlock: CGFloat = 52
    }

    package enum SidebarTab {
        package static let regularInset: CGFloat = 14
        package static let reducedInset: CGFloat = 12
        package static let tightInset: CGFloat = 10
        package static let minimumInset: CGFloat = 8
        package static let trackInset: CGFloat = 2
        package static let itemGap: CGFloat = 2
        package static let labelGap: CGFloat = 6
        package static let iconSide: CGFloat = 15
    }

    package enum Glass {
        package static let tint = 0.70
        package static let transparency = 1.0
    }

    // MARK: Shell geometry
    package enum Shell {
        package static let stripTop: CGFloat = 8
        package static let panelTop: CGFloat = 52                 // 8 + 36 + 8
        package static let minimumWindowWidth: CGFloat = 1080
        package static func maximumDropletOvershoot(width: CGFloat) -> CGFloat {
            max(0, width - dropletSize) * 0.12
        }
        package static let panelWidth: CGFloat = 288              // both sides
        package static let compactPanelWidth: CGFloat = 256       // available width < 1180
        package static let compactThreshold: CGFloat = 1180
        package static let dropletSize: CGFloat = 36
        package static let toggleSize: CGFloat = 28               // expanded toggle, at Space.cornerInset
        package static let minimumCenterWidth: CGFloat = 360
        package static let navModeButton: CGFloat = 28
        package static let navContextWidth: CGFloat = 232
        package static let navWidth: CGFloat = 309                // 4 + 28 + 2 + 28 + 5 + 1 + 5 + 232 + 4
        package static let globalWidth: CGFloat = 96              // 4 + 28 * 3 + 2 * 2 + 4
        package static let trafficLightCenterY: CGFloat = 26
        package static let trafficLightLeading: CGFloat = 20
    }

    // MARK: Type (default text size 13; scale with the existing text-size preference)
    package enum Font {
        package static let body: CGFloat = 13
        package static let caption: CGFloat = 12
        package static let title: CGFloat = 15
        package static let sheetTitle: CGFloat = 17
        package static let lineSpacingBody: CGFloat = 13 * 0.4
        package static let lineSpacingInput: CGFloat = 13 * 0.45
    }

    // MARK: Overlay opacities over palette.foregroundColor ("ink")
    package enum Ink {
        package static let block: Double = 0.07
        package static let field: Double = 0.09
        package static let track: Double = 0.08
        package static let toggle: Double = 0.10
        package static let hover: Double = 0.10
        package static let inactiveNavigation: Double = 0.80
        package static let iconHover: Double = 0.16
        package static let selected: Double = 0.20
        package static let listSelected: Double = 0.14
        package static let separator: Double = 0.09
        package static let divider: Double = 0.20
        package static let menuSeparator: Double = 0.12
        package static let menuHover: Double = 0.12
        package static let disabled: Double = 0.45   // opacity of a disabled control
    }

    // MARK: Motion
    package enum Motion {
        package static let sidebarOpenWidth = Animation.spring(duration: 0.30, bounce: 0.40).delay(0.03)
        package static let sidebarOpenHeight = Animation.spring(duration: 0.24, bounce: 0)
        package static let sidebarClose = Animation.spring(duration: 0.26, bounce: 0.15)
        package static let sidebarRevealDelay: Double = 0.16
        package static let sidebarFadeIn = Animation.easeInOut(duration: 0.12)
        package static let sidebarFadeOut: Double = 0.08
        package static let contentFadeOut: Double = 0.15
        package static let fade = Animation.easeInOut(duration: 0.2)
        package static let select = Animation.spring(response: 0.3, dampingFraction: 0.85)
    }
}

extension WorkbenchDesign {
    package enum SheetGeometry {
        package static let settingsSize = CGSize(width: 920, height: 660)
        package static let centeredPopoverSize = CGSize(width: 560, height: 520)
    }
}

extension WorkbenchDesign.Space {
    package static let textBaselineGap: CGFloat = 1
    package static let segmentGap: CGFloat = 2
    package static let messageActionsInset: CGFloat = 3
    package static let compactInset: CGFloat = 4
    package static let dividerGap: CGFloat = 5
    package static let iconLabelGap: CGFloat = 6
    package static let captionInset: CGFloat = 7
    package static let labelInset: CGFloat = 10
    package static let contentInset: CGFloat = 12
    package static let wideLabelInset: CGFloat = 14
    package static let groupInset: CGFloat = 16
    package static let historyInset: CGFloat = 20
    package static let previewInset: CGFloat = 24
}

extension WorkbenchDesign {
    package enum Sheet {
        package static let contentInset: CGFloat = 12
        package static let headingInset: CGFloat = 6
        package static let sectionTopInset: CGFloat = 4
        package static let blockLeading: CGFloat = 14
        package static let blockTrailing: CGFloat = 12
        package static let navWidth: CGFloat = 196
        package static let navInset: CGFloat = 6
        package static let navRowGap: CGFloat = 2
        package static let navLabelInset: CGFloat = 10
        package static let titleBottomInset: CGFloat = 8
        package static let navRowHeight: CGFloat = 32
        package static let bodyTopInset: CGFloat = 8
        package static let bodyTrailingInset: CGFloat = 4
        package static let swatchWidth: CGFloat = 96
        package static let swatchHeight: CGFloat = 56
        package static let swatchRadius: CGFloat = 8
        package static let segmentInlinePadding: CGFloat = 24
    }
}

extension WorkbenchDesign {
    package enum Icon {
        package static let statusDot: CGFloat = 8
        package static let remove: CGFloat = 10
        package static let chevron: CGFloat = 11
        package static let small: CGFloat = 12
        package static let compactAction: CGFloat = 13
        package static let tool: CGFloat = 14
        package static let action: CGFloat = 15
        package static let largeAction: CGFloat = 16
        package static let emptyPreview: CGFloat = 28
    }
}

extension WorkbenchDesign {
    package enum Stroke {
        package static let hairline: CGFloat = 1
        package static let dropTarget: CGFloat = 1.5
        package static let selection: CGFloat = 2
        package static let dashLength: CGFloat = 3
    }
}

extension WorkbenchDesign {
    package enum Control {
        package static let compactSide: CGFloat = 24
        package static let labelIndicatorHeight: CGFloat = 20
        package static let focusMarkerWidth: CGFloat = 3
        package static let rowControl: CGFloat = 32
        package static let numberFieldWidth: CGFloat = 64
        package static let textFieldMaxWidth: CGFloat = 100
        package static let audioTextFieldWidth: CGFloat = 112
        package static let languageFieldWidth: CGFloat = 48
        package static let countWidth: CGFloat = 18
    }
}

extension WorkbenchDesign {
    package enum Menu {
        package static let submenuGap: CGFloat = 4
        package static let anchorGap: CGFloat = 6
        package static let rowInset: CGFloat = 10
        package static let labelGap: CGFloat = 8
        package static let rowIcon: CGFloat = 15
        package static let checkmark: CGFloat = 12
        package static let disclosure: CGFloat = 11
        package static let separatorInset: CGFloat = 5
        package static let minWidth: CGFloat = 200
        package static let maxWidth: CGFloat = 320
        package static let maximumHeightFraction: CGFloat = 0.7
        package static let rowVerticalPadding: CGFloat = 8
        package static let leadingLabelWithIcon: CGFloat = rowInset + rowIcon + labelGap
        package static let accessorySlot: CGFloat = checkmark + labelGap
        package static let separatorHeight: CGFloat = 2 * separatorInset + WorkbenchDesign.Stroke.hairline
        package static let separatorHorizontalPadding: CGFloat = 2 * rowInset
    }
}

extension WorkbenchDesign.Shell {
    package static let modeGroupWidth: CGFloat = 2 * navModeButton + WorkbenchDesign.Space.segmentGap
    package static let categorySegmentWidth: CGFloat = 56.5
    package static let navigationDividerInset: CGFloat = 5
    package static let navigationDividerHeight: CGFloat = 18
    package static let defaultMaxSidebarWidth: CGFloat = 444
    package static let minimumSidebarReservation: CGFloat = minimumCenterWidth + 2 * (WorkbenchDesign.Space.edge + WorkbenchDesign.Space.gap)
    package static let draggedPanelMinimum: CGFloat = 260
}

extension WorkbenchDesign {
    package enum Chat {
        package static let userWidthFraction: CGFloat = 0.72
        package static let assistantWidthFraction: CGFloat = 0.8
        package static let toolsGap: CGFloat = 6
        package static let footerGap: CGFloat = 4
        package static let actionDividerHeight: CGFloat = 14
        package static let maximumInputLines: Int = 10
        package static let bubbleVerticalInset: CGFloat = 9
        package static let minimumRulesLines: Int = 2
        package static let maximumRulesLines: Int = 8
        package static let singleResultWidth: CGFloat = 720
    }
}

extension WorkbenchDesign {
    package enum Audio {
        package static let playControl: CGFloat = 44
        package static let volumeWidth: CGFloat = 96
        package static let playerMaxWidth: CGFloat = 560
        package static let playerSectionGap: CGFloat = 14
        package static let playerSideInset: CGFloat = 22
        package static let playerTopInset: CGFloat = 18
        package static let playerBottomInset: CGFloat = 16
        package static let promptMaximumLines: Int = 6
    }
}

extension WorkbenchDesign {
    package enum Material {
        package static let thumbnailSize: CGFloat = 24
        package static let labelMaxWidth: CGFloat = 140
        package static let insertionWidth: CGFloat = 2
        package static let stripFadeWidth: CGFloat = 12
        package static let promptMaximumLines: Int = 8
        package static let promptMinimumHeight: CGFloat = 30
    }
}

extension WorkbenchDesign {
    package enum Workflow {
        package static let nodeTitleHeight: CGFloat = 40
        package static let portRowHeight: CGFloat = 24
        package static let gridPitch: CGFloat = 20
        package static let gridDotOrigin: CGFloat = (gridPitch - WorkbenchDesign.Stroke.hairline) / 2
        package static let portDiameter: CGFloat = 10
        package static let portLabelInset: CGFloat = 14
        package static let handControl: CGFloat = 36
        package static let runDisclosureWidth: CGFloat = 30
        package static let runControlHeight: CGFloat = 32
        package static let actionClearance: CGFloat = 44
        package static let breadcrumbMaxWidth: CGFloat = 360
        package static let runDividerHeight: CGFloat = 18
        package static let containerHeaderReserve: CGFloat = 96
        package static let captionLineHeight: CGFloat = 16
        package static let assetColumns: Int = 2
        package static let candidateColumns: Int = 3
        package static let toolbarBottomReserve: CGFloat = 52
        package static let toolbarSideReserve: CGFloat = 16
    }
}

extension WorkbenchDesign.Ink {
    package static let sheetSelection: Double = 0.22
    package static let sheetButton: Double = 0.12
    package static let navigationSelection: Double = 0.18
    package static let fieldFocused: Double = 0.14
    package static let mediaDisabled: Double = 0.4
    package static let dropGuide: Double = 0.3
    package static let shortcut: Double = 0.65
    package static let portOutline: Double = 0.6
    package static let buttonPressed: Double = 0.22
    package static let toolbarResting: Double = 0.8
    package static let thumbnailBadge: Double = 0.4
    package static let subtleButton: Double = 0.06
    package static let saved: Double = 0.55
    package static let selectedDivider: Double = 0.22
    package static let grid: Double = 0.10
    package static let focusedChannel: Double = 0.14
}

extension WorkbenchDesign.Motion {
    package static let pressScale: CGFloat = 0.96
    package static let pressResponse: Double = 0.24
    package static let pressDamping: Double = 0.6
}

extension WorkbenchDesign {
    package enum Quick {
        package static let resultColumns: Int = 2
    }
}

extension WorkbenchPalette {
    /// Foreground color at a design-token opacity, e.g. `palette.ink(WorkbenchDesign.Ink.block)`.
    package func ink(_ opacity: Double) -> Color { foregroundColor.opacity(opacity) }
}

/// The owning workspace supplies the context menu or category control. The two
/// mode buttons stay in the window host as its retained pages switch.
package struct WorkbenchNavigationShell<Modes: View, Context: View>: View {
    @ViewBuilder package let modes: () -> Modes
    @ViewBuilder package let context: () -> Context
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    package var body: some View {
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
    package init(@ViewBuilder modes: @escaping () -> Modes, @ViewBuilder context: @escaping () -> Context) {
        self.modes = modes
        self.context = context
    }
}

package struct WorkbenchControlShape: InsettableShape, Equatable {
    private enum Outline: Equatable { case circle, capsule, rounded(CGFloat) }
    private let outline: Outline
    private var inset: CGFloat = 0

    private init(_ outline: Outline) { self.outline = outline }
    package static let circle = Self(.circle)
    package static let capsule = Self(.capsule)
    package static let block = Self.rounded(WorkbenchDesign.Radius.block)
    package static let rectangle = Self.rounded(0)
    package static func rounded(_ radius: CGFloat) -> Self { Self(.rounded(radius)) }

    package func path(in rect: CGRect) -> Path {
        switch outline {
        case .circle: Circle().inset(by: inset).path(in: rect)
        case .capsule: Capsule().inset(by: inset).path(in: rect)
        case .rounded(let radius):
            RoundedRectangle(cornerRadius: radius, style: .continuous).inset(by: inset).path(in: rect)
        }
    }

    package func inset(by amount: CGFloat) -> Self {
        var shape = self
        shape.inset += amount
        return shape
    }
}

package struct WorkbenchChromeButtonStyle: ButtonStyle {
    package let shape: WorkbenchControlShape
    package var hoverOpacity = WorkbenchDesign.Ink.iconHover
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    package func makeBody(configuration: Configuration) -> some View {
        let ink = preferences.resolvedAppearance.palette(for: scheme).foregroundColor
        configuration.label.modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed,
            ink: ink, hoverOpacity: hoverOpacity))
    }
    package init(shape: WorkbenchControlShape, hoverOpacity: Double = WorkbenchDesign.Ink.iconHover) {
        self.shape = shape
        self.hoverOpacity = hoverOpacity
    }
}

// The preparation cell in UI/State still uses the original capsule-only API.
extension WorkbenchChromeButtonStyle {
    @available(*, deprecated, message: "Pass the shape used for the control's plate.")
    package init() { self.init(shape: .capsule) }
}

package struct WorkbenchMeasuredID: ViewModifier {
    package let id: String?
    @ViewBuilder package func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
    package init(id: String? = nil) {
        self.id = id
    }
}

package struct WorkbenchSidebarMotion: ViewModifier {
    package let expanded: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    package func body(content: Content) -> some View {
        let policy = WorkbenchEffectsPolicy(appearance: preferences.resolvedAppearance, reduceMotion: reduceMotion,
            reduceTransparency: false, increasedContrast: false)
        // The canvas and results track the layout change without the plate's rebound.
        let layout = Animation.easeInOut(duration: expanded ? 0.30 : 0.26).delay(expanded ? 0.03 : 0)
        content.animation(policy.morphDuration == nil ? nil : layout, value: expanded)
    }
    package init(expanded: Bool) {
        self.expanded = expanded
    }
}

package struct WorkbenchDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.dLanguageStore) private var language
    package func makeBody(configuration: Configuration) -> some View {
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
    package init() {}
}
