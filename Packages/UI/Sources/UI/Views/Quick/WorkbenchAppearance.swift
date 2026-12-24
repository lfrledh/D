import AppKit
import SwiftUI

/// Colors are stored as opaque sRGB values so saved choices are independent of the current system theme.
struct WorkbenchPalette: Codable, Equatable {
    var foreground: String
    var secondary: String
    var canvas: String
    var panel: String
    var accent: String

    static let defaultLight = WorkbenchPalette(
        foreground: "#162F29", secondary: "#3D544B", canvas: "#EDF2EB",
        panel: "#FAFCF9", accent: "#24634F")
    static let defaultDark = WorkbenchPalette(
        foreground: "#E8F2EC", secondary: "#B8CCC0", canvas: "#111D1A",
        panel: "#1D2B25", accent: "#9AD3B8")

    static func isValidHex(_ value: String) -> Bool { RGB(hex: value) != nil }
    var isValid: Bool {
        [foreground, secondary, canvas, panel, accent].allSatisfy(Self.isValidHex)
    }

    var foregroundColor: Color { Color(rgb: foreground) }
    var secondaryColor: Color { Color(rgb: secondary) }
    var canvasColor: Color { Color(rgb: canvas) }
    var panelColor: Color { Color(rgb: panel) }
    var accentColor: Color { Color(rgb: accent) }

    /// Paint an opaque result, rather than asking a platform backdrop to choose
    /// a sampling surface. This blends canvas color only, not underlying media.
    func panelFill(canvasBlend: Double) -> Color {
        guard let panel = RGB(hex: panel), let canvas = RGB(hex: canvas),
              canvasBlend.isFinite, (0...1).contains(canvasBlend) else { return .black }
        let fill = panel.composited(over: canvas, opacity: 1 - canvasBlend)
        return Color(.sRGB, red: fill.red, green: fill.green, blue: fill.blue, opacity: 1)
    }

    /// WCAG contrast against the canvas, composited panel, and opaque panel fallback.
    /// Invalid hex is reported by `isValid`, rather than being treated as a passing contrast value.
    func contrastIssues(backgroundTransparency: Double) -> [String] {
        guard let foreground = RGB(hex: foreground), let secondary = RGB(hex: secondary),
              let canvas = RGB(hex: canvas), let panel = RGB(hex: panel),
              let accent = RGB(hex: accent), backgroundTransparency.isFinite,
              (0...1).contains(backgroundTransparency) else { return ["invalid color or transparency"] }
        let effectivePanel = panel.composited(over: canvas, opacity: 1 - backgroundTransparency)
        let backgrounds = [("canvas", canvas), ("panel", effectivePanel), ("opaque panel", panel)]
        let inks = [("foreground", foreground), ("secondary", secondary), ("accent", accent)]
        return backgrounds.flatMap { name, background in
            inks.compactMap { inkName, ink in
                ink.contrastRatio(with: background) < 4.5 ? "\(inkName) on \(name)" : nil
            }
        }
    }

    func hasSufficientContrast(backgroundTransparency: Double) -> Bool {
        contrastIssues(backgroundTransparency: backgroundTransparency).isEmpty
    }
}

struct WorkbenchAppearance: Codable, Equatable {
    var light = WorkbenchPalette.defaultLight
    var dark = WorkbenchPalette.defaultDark
    /// Saved key retained for compatibility. 0 is panel color, 1 is canvas color;
    /// the rendered plate stays opaque at every blend value.
    var backgroundTransparency = 0.12
    /// 0 disables decorative motion; 1 selects the full subtle transition.
    var motion = 0.5
    var lightweight = false
    var local: WorkbenchLocalAppearance? = nil
    var readability: WorkbenchReadabilitySettings? = nil

    func palette(for colorScheme: ColorScheme) -> WorkbenchPalette {
        colorScheme == .dark ? dark : light
    }

    mutating func resetPalette(for colorScheme: ColorScheme) {
        if colorScheme == .dark { dark = .defaultDark }
        else { light = .defaultLight }
    }

    var isValid: Bool {
        light.isValid && dark.isValid && backgroundTransparency.isFinite && motion.isFinite
            && (0...1).contains(backgroundTransparency) && (0...1).contains(motion) && (local?.isValid ?? true) && (readability?.isValid ?? true)
    }
}

/// Decorative effects only. Saved appearance values and contrast calculations stay independent
/// of the current accessibility settings.
struct WorkbenchEffectsPolicy {
    let usesCanvasBlend: Bool
    let duration: Double?
    let morphDuration: Double?
    let morphCurve: UnitCurve
    let morphAnimation: Animation?

    init(appearance: WorkbenchAppearance, reduceMotion: Bool,
         reduceTransparency: Bool, increasedContrast: Bool) {
        usesCanvasBlend = !appearance.lightweight && !reduceTransparency && !increasedContrast
        duration = appearance.lightweight || reduceMotion || appearance.motion == 0
            ? nil : 0.1 + 0.25 * appearance.motion
        // Finite timing curve: acceleration, deceleration and a small return.
        // Unlike a spring's response, this duration is the entire transition.
        morphDuration = duration == nil ? nil : 0.18 + 0.04 * appearance.motion
        let curve = WorkbenchRebound.curve
        morphCurve = curve
        morphAnimation = morphDuration.map { Animation(WorkbenchRebound(duration: $0, strength: appearance.motion)) }
    }
}

/// One value resolution for SwiftUI surfaces and AppKit popup panes. This is
/// presentation data, not another preference owner or a runtime progress model.
struct WorkbenchResolvedAppearance {
    let palette: WorkbenchPalette
    let scheme: ColorScheme
    let increasedContrast: Bool
    let effects: WorkbenchEffectsPolicy
    let nativeGlass: Bool
    let legacyBlend: Double?
    let readability: WorkbenchReadabilitySettings
    let nativeTintOpacity: Double
    let backingOpacity: Double

    init(preferences: ChatDisplayPreferences, scheme: ColorScheme, reduceMotion: Bool,
         reduceTransparency: Bool, increasedContrast: Bool) {
        let appearance = preferences.resolvedAppearance
        self.scheme = preferences.preferredColorScheme ?? scheme
        self.increasedContrast = increasedContrast
        palette = appearance.palette(for: self.scheme)
        effects = WorkbenchEffectsPolicy(appearance: appearance, reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency, increasedContrast: increasedContrast)
        let material = appearance.local ?? .init()
        nativeTintOpacity = material.resolvedTint
        backingOpacity = 1 - material.resolvedTransparency
        nativeGlass = effects.usesCanvasBlend && appearance.local?.material == .glass
        legacyBlend = appearance.local == nil ? (effects.usesCanvasBlend ? appearance.backgroundTransparency : 0) : nil
        readability = .init()
    }
}

enum WorkbenchSurfaceMetrics {
    static let childRadius: CGFloat = WorkbenchDesign.Radius.window
    static let menuRadius = WorkbenchDesign.Radius.panel
    static let menuPadding = WorkbenchDesign.Space.inset
    static let menuRowHeight = WorkbenchDesign.Height.menuRow
    static let actionRadius: CGFloat = 8
}

/// Native hosts preserve the inherited environment (including read-only system
/// accessibility values); visual preferences still come from their live owner.
struct WorkbenchVisualContext {
    var state: ChatDisplayPreferencesState? = nil
    var background: WorkbenchBackgroundOwner? = nil
    var language: UILanguageStore? = nil
    var fallback = ChatDisplayPreferences()
    var scheme: ColorScheme? = nil
    var inherited: EnvironmentValues? = nil

    init() {}
    init(_ environment: EnvironmentValues) {
        state = environment.workbenchAppearanceState; background = environment.workbenchBackground
        language = environment.dLanguageStore; fallback = environment.chatDisplayPreferences
        scheme = environment.colorScheme; inherited = environment
    }

    /// Resolve the panel against its captured window. An outer sheet can inherit
    /// the default preferences, or a retained view can carry a different owner.
    @MainActor static func child(in window: NSWindow, cached: WorkbenchBackgroundOwner? = nil,
                                 environment: EnvironmentValues? = nil,
                                 fallbackState: ChatDisplayPreferencesState? = nil,
                                 fallbackLanguage: UILanguageStore? = nil) -> Self {
        var context = Self()
        context.inherited = environment
        let canvas: WorkbenchBackgroundOwner?
        if let cached, cached.root?.window === window, cached.root?.stylesWindowTitlebar == true {
            canvas = cached
        } else {
            canvas = WorkbenchBackgroundOwner.attachedCanvas(in: window)
        }
        context.background = canvas
        context.state = canvas?.presentationState ?? fallbackState
        context.language = canvas?.presentationLanguage ?? fallbackLanguage
        if canvas == nil, let environment, environment.workbenchBackground == nil {
            context.state = context.state ?? environment.workbenchAppearanceState
            context.language = context.language ?? environment.dLanguageStore
            context.fallback = environment.chatDisplayPreferences
        }
        return context
    }
}

struct WorkbenchVisualBridge: ViewModifier {
    let context: WorkbenchVisualContext
    @Environment(\.self) private var environment
    func body(content: Content) -> some View {
        let preferences = context.state?.preferences ?? context.fallback
        let liveScheme = context.state?.resolvedColorScheme ?? preferences.preferredColorScheme
        content.workbenchTheme(paintsCanvas: false)
            .environment(\.workbenchAppearanceState, context.state)
            .environment(\.workbenchBackground, context.background)
            .environment(\.chatDisplayPreferences, preferences)
            .environment(\.dLanguageStore, context.language)
            .environment(\.locale, Locale(identifier: context.language?.effectiveLanguageIdentifier ?? Locale.current.identifier))
            .transformEnvironment(\.colorScheme) { value in
                if let scheme = liveScheme ?? context.scheme { value = scheme }
            }
            .preferredColorScheme(liveScheme)
            .environment(\.self, context.inherited ?? environment)
    }
}

/// Keep the accepted travel curve and finite clock. Amplify only its small
/// overshoot to the previous spring's peak, without reintroducing its long tail.
struct WorkbenchRebound: CustomAnimation {
    let duration: Double
    let strength: Double
    static var curve: UnitCurve {
        .bezier(startControlPoint: .init(x: 0.36, y: 0), endControlPoint: .init(x: 0.22, y: 1.12))
    }
    var peakOvershoot: Double {
        let damping = 0.82 - 0.12 * strength
        return exp(-damping * .pi / sqrt(1 - damping * damping))
    }
    func progress(at fraction: Double) -> Double {
        let base = Self.curve.value(at: min(1, max(0, fraction)))
        guard base > 1 else { return base }
        // Exact maximum of the original Bezier's y polynomial.
        let t = 6.72 / 7.08
        let originalPeak = 3 * (1 - t) * t * t * 1.12 + t * t * t - 1
        let phase = min(1, (base - 1) / originalPeak)
        // Zero correction slope at either end avoids a velocity kink when
        // crossing the target, while leaving all pre-target travel unchanged.
        return base + (peakOvershoot - originalPeak) * phase * phase * (3 - 2 * phase)
    }
    func animate<V: VectorArithmetic>(value: V, time: TimeInterval,
                                      context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: progress(at: time / duration))
    }
}

/// Quiet shell over the shared app-owned background. Legacy records keep their
/// opaque blend; local material samples only prepared D background pixels.
private struct WorkbenchGlassPlate<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let decorated = !preferences.resolvedAppearance.lightweight && !reduceTransparency && contrast != .increased
        content.workbenchPanel(in: shape)
            .overlay {
                if decorated {
                    shape.strokeBorder(preferences.resolvedAppearance.palette(for: scheme)
                        .foregroundColor.opacity(0.12), lineWidth: 0.5)
                }
            }
            .allowsHitTesting(false)
    }
}

private struct WorkbenchMorphModifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let policy = WorkbenchEffectsPolicy(appearance: preferences.resolvedAppearance,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
        content.animation(policy.morphAnimation, value: value)
    }
}

private struct RGB {
    let red: Double
    let green: Double
    let blue: Double

    init?(hex: String) {
        guard hex.count == 7, hex.first == "#",
              hex.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let bits = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        red = Double((bits >> 16) & 0xff) / 255
        green = Double((bits >> 8) & 0xff) / 255
        blue = Double(bits & 0xff) / 255
    }

    func composited(over background: RGB, opacity: Double) -> RGB {
        RGB(red: red * opacity + background.red * (1 - opacity),
            green: green * opacity + background.green * (1 - opacity),
            blue: blue * opacity + background.blue * (1 - opacity))
    }

    private init(red: Double, green: Double, blue: Double) {
        self.red = red; self.green = green; self.blue = blue
    }

    private var luminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrastRatio(with other: RGB) -> Double {
        (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
    }
}

private extension Color {
    init(rgb hex: String) {
        guard let value = RGB(hex: hex) else { self = .clear; return }
        self.init(.sRGB, red: value.red, green: value.green, blue: value.blue, opacity: 1)
    }
}

/// A drag previews the two scalar values only, never a pending preferences record.
/// Retained panels and the main window share the same settings owner.
@MainActor @Observable final class WorkbenchGlassPreview {
    private static let previews = NSMapTable<ChatDisplayPreferencesState, WorkbenchGlassPreview>.weakToStrongObjects()
    static func forOwner(_ state: ChatDisplayPreferencesState) -> WorkbenchGlassPreview {
        if let preview = previews.object(forKey: state) { return preview }
        let preview = WorkbenchGlassPreview()
        previews.setObject(preview, forKey: state)
        return preview
    }

    var tint: Double?
    var transparency: Double?

    func applying(to preferences: ChatDisplayPreferences) -> ChatDisplayPreferences {
        guard tint != nil || transparency != nil else { return preferences }
        var candidate = preferences
        var appearance = candidate.resolvedAppearance
        if let tint { appearance.local?.tint = tint }
        if let transparency { appearance.local?.transparency = transparency }
        candidate.appearance = appearance
        return candidate
    }
}

private struct WorkbenchPanelModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.workbenchAppearanceState) private var state
    @State private var group = UUID().uuidString
    @Environment(\.workbenchSurfaceGroup) private var inheritedGroup
    @Environment(\.workbenchSurfaceRole) private var role
    @Environment(\.workbenchBackground) private var background
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let appearance = preferences.resolvedAppearance
        let owner = state ?? background?.presentationState
        let live = owner.map { WorkbenchGlassPreview.forOwner($0).applying(to: preferences) } ?? preferences
        let resolved = WorkbenchResolvedAppearance(preferences: live, scheme: colorScheme,
            reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
        let palette = resolved.palette, effects = resolved.effects, native = resolved.nativeGlass
        content
            .environment(\.workbenchSurfaceGroup, inheritedGroup ?? group)
            .foregroundStyle(palette.foregroundColor)
            .background {
                Group {
                    if native { Color.clear }
                    else if let local = appearance.local {
                        WorkbenchLocalSurface(owner: background, palette: palette, strength: 0,
                            drawsGlass: effects.usesCanvasBlend && local.material == .glass,
                            surfaceGroup: inheritedGroup ?? group, surfaceRole: role,
                            readability: resolved.readability,
                            contour: { rect, inset in shape.inset(by: inset).path(in: rect).cgPath })
                            .clipShape(shape)
                    } else {
                        shape.fill(palette.panelFill(canvasBlend:
                            effects.usesCanvasBlend ? appearance.backgroundTransparency : 0))
                    }
                }
                    .accessibilityHidden(true)
                    .overlay {
                        if !native {
                        // Thin curved rim, like the category lens. No light wash
                        // over the interior or any filtering of the content layer.
                        shape.strokeBorder(palette.foregroundColor.opacity(
                            effects.usesCanvasBlend && appearance.local?.material == .glass ? 0.24 : 0.08), lineWidth: 0.6)
                        if effects.usesCanvasBlend && appearance.local?.material == .glass {
                            shape.inset(by: 1).strokeBorder(palette.canvasColor.opacity(0.30), lineWidth: 0.6)
                        }
                    }
                    }
                    .shadow(color: !native && effects.usesCanvasBlend ? .black.opacity(0.10) : .clear,
                            radius: effects.usesCanvasBlend ? 8 : 0, y: effects.usesCanvasBlend ? 2 : 0)
                    .allowsHitTesting(false)
            }
            .glassEffect(native ? .regular.tint(palette.canvasColor.opacity(resolved.nativeTintOpacity)) : .identity, in: shape)
            .background {
                // Outside glassEffect so the material can sample the opaque panel colour.
                if native && resolved.backingOpacity > 0 {
                    WorkbenchLocalSurface(owner: background, palette: palette, strength: 0, drawsGlass: false,
                        surfaceGroup: inheritedGroup ?? group, surfaceRole: role,
                        contour: { rect, inset in shape.inset(by: inset).path(in: rect).cgPath })
                        .clipShape(shape)
                        .opacity(resolved.backingOpacity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(effects.duration.map { .easeInOut(duration: $0) }, value: palette)
    }

}

private struct WorkbenchMotionModifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let effects = WorkbenchEffectsPolicy(
            appearance: preferences.resolvedAppearance, reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
        content.symbolEffectsRemoved(effects.duration == nil)
            .animation(effects.duration.map { .easeInOut(duration: $0) }, value: value)
    }
}

extension View {
    func workbenchGlassPlate<S: InsettableShape>(in shape: S) -> some View {
        modifier(WorkbenchGlassPlate(shape: shape))
    }

    func workbenchMorph<Value: Equatable>(value: Value) -> some View {
        modifier(WorkbenchMorphModifier(value: value))
    }

    func workbenchPanel(cornerRadius: CGFloat = 12) -> some View {
        workbenchPanel(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    func workbenchPanel<S: InsettableShape>(in shape: S) -> some View {
        modifier(WorkbenchPanelModifier(shape: shape))
    }

    func workbenchMotion<Value: Equatable>(value: Value) -> some View {
        modifier(WorkbenchMotionModifier(value: value))
    }
}

/// A presentation environment shared by SwiftUI and retained native hosts.
private struct WorkbenchThemeModifier: ViewModifier {
    var paintsCanvas = true
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var systemScheme
    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? systemScheme)
        content.foregroundStyle(palette.foregroundColor, palette.secondaryColor)
            .focusEffectDisabled()
            .tint(palette.accentColor)
            .buttonStyle(WorkbenchGlassButtonStyle())
            .menuStyle(WorkbenchGlassMenuStyle())
            .textFieldStyle(WorkbenchGlassTextFieldStyle())
            .background { if paintsCanvas { palette.canvasColor } }
    }
}
extension View {
    func workbenchTheme(paintsCanvas: Bool = true) -> some View {
        modifier(WorkbenchThemeModifier(paintsCanvas: paintsCanvas))
    }
}

/// The retained canvas can expose a disabled, styled SwiftUI button as
/// enabled. Expose one inert native button at the control's actual bounds
/// while it is disabled. The real action and hit target stay in SwiftUI.
private struct DisabledActionDescription: NSViewRepresentable {
    let title: String
    let help: String
    let identifier: String?

    final class DescriptionView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityEnabled() -> Bool { false }
    }

    func makeNSView(context: Context) -> DescriptionView {
        let view = DescriptionView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityEnabled(false)
        return view
    }

    func updateNSView(_ view: DescriptionView, context: Context) {
        view.setAccessibilityLabel(title)
        view.setAccessibilityHelp(help)
        view.setAccessibilityIdentifier(identifier)
    }
}

extension View {
    func disabledWorkbenchAction(_ disabled: Bool, label: String, help: String,
                                 identifier: String? = nil) -> some View {
        self.disabled(disabled)
            .accessibilityHidden(disabled)
            .overlay {
                if disabled {
                    DisabledActionDescription(title: label, help: help, identifier: identifier)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Ordinary actions use a quiet plate inside their owning surface. The legacy
/// name remains source-compatible; it no longer adds an independent glass lens.
private struct WorkbenchActionHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 32 }
extension EnvironmentValues {
    var workbenchActionHeight: CGFloat {
        get { self[WorkbenchActionHeightKey.self] }
        set { self[WorkbenchActionHeightKey.self] = newValue }
    }
}
struct WorkbenchGlassButtonStyle: ButtonStyle {
    var prominent = false
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        WorkbenchGlassButtonBody(configuration: configuration, prominent: prominent, compact: compact)
    }
}
private struct WorkbenchGlassButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    var compact = false
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.workbenchActionHeight) private var actionHeight
    @Environment(\.workbenchChildClose) private var sheet
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let destructive = configuration.role == .destructive
        let fill = prominent ? (destructive ? Color.red : palette.accentColor) : palette.ink(sheet == nil ? WorkbenchDesign.Ink.subtleButton : WorkbenchDesign.Ink.sheetButton)
        let ink = prominent ? palette.canvasColor : destructive ? .red : palette.foregroundColor
        let shape = WorkbenchControlShape.rounded(sheet == nil ? WorkbenchSurfaceMetrics.actionRadius : WorkbenchDesign.Radius.sheetBlock)
        configuration.label
            .padding(.horizontal, compact && sheet == nil ? 0 : WorkbenchDesign.Space.contentInset)
            .frame(minHeight: compact || sheet != nil ? WorkbenchDesign.Height.control : actionHeight)
            .foregroundStyle(ink)
            .background(fill, in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: ink))
            .opacity(isEnabled ? 1 : 0.45)
    }
}
/// All finite lens selectors share local preview; business bindings only receive a
/// final choice. Native buttons retain keyboard and accessibility activation.
struct WorkbenchGlassSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [(Value, String)]
    var featureIDs: [String]? = nil
    var identifiers: [String]? = nil
    var owner: AnyHashable? = nil
    var standard = false
    var trackThickness: CGFloat? = nil
    var compactNavigation = false
    var direction: WorkbenchSegmentGeometry.Direction = .horizontal
    var unavailable: Set<Value> = []
    var minimumItemLength: CGFloat = 0
    @Environment(\.workbenchChildClose) private var childPanel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.workbenchContentVisible) private var visible
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Value?
    @State private var identity = NSObject()
    @State private var preview: CGFloat?
    @State private var hovered: Int?
    @State private var pressed: Int?
    private var indices: Set<Int> { Set(choices.indices.filter { !unavailable.contains(choices[$0].0) }) }
    private var index: Int { choices.firstIndex(where: { $0.0 == selection }) ?? -1 }
    private var inSheet: Bool { childPanel != nil && !compactNavigation && direction == .horizontal }
    private var thickness: CGFloat { inSheet ? WorkbenchDesign.Height.tab : trackThickness ?? (standard ? 44 : 32) }
    private var itemMinimum: CGFloat {
        if compactNavigation { return WorkbenchDesign.Shell.categorySegmentWidth }
        if inSheet {
            let font = NSFont.systemFont(ofSize: CGFloat(preferences.textPointSize), weight: .semibold)
            let widest = choices.map { ($0.1 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return max(minimumItemLength, ceil(widest) + WorkbenchDesign.Sheet.segmentInlinePadding)
        }
        if standard && minimumItemLength == 0 { return 66 }
        return max(minimumItemLength, (choices.map { ($0.1 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width }.max() ?? 0) + 24)
    }
    private var minimumTrackLength: CGFloat {
        // The sheet track reserves its 2 pt inter-item gaps in addition to each label's two 12 pt insets.
        itemMinimum * CGFloat(choices.count) + (inSheet ? CGFloat(max(0, choices.count - 1)) * WorkbenchDesign.Space.segmentGap : 0)
    }
    private var motion: Animation? {
        let policy = WorkbenchEffectsPolicy(appearance: preferences.resolvedAppearance, reduceMotion: reduceMotion,
            reduceTransparency: false, increasedContrast: false)
        guard policy.morphDuration != nil else { return nil }
        return compactNavigation ? WorkbenchDesign.Motion.select : policy.morphAnimation
    }
    private func select(_ i: Int) {
        guard enabled && visible, indices.contains(i), choices[i].0 != selection else { return }
        selection = choices[i].0
    }
    private func clear() { preview = nil; hovered = nil; pressed = nil }
    var body: some View {
        GeometryReader { proxy in
            let length = direction == .horizontal ? proxy.size.width : proxy.size.height
            let geometry = WorkbenchSegmentGeometry(direction: direction, count: choices.count, length: length, thickness: thickness, compactNavigation: compactNavigation || inSheet)
            ZStack(alignment: .topLeading) {
                if !compactNavigation && !inSheet { Capsule().fill(.clear).frame(width: geometry.track.width, height: geometry.track.height)
                    .workbenchPanel(in: Capsule()).offset(x: geometry.track.minX, y: geometry.track.minY)
                    .allowsHitTesting(false) }
                ForEach(Array(choices.enumerated()), id: \.element.0) { i, choice in
                    let rect = geometry.lens(CGFloat(i), engagement: 0)
                    Button { select(i); focus = selection } label: { Text(choice.1).foregroundStyle(.clear) }
                        .buttonStyle(WorkbenchCategoryButtonStyle(height: rect.height, onPressChanged: { down in
                            if down { pressed = i } else if pressed == i { pressed = nil }
                        }))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .disabled(unavailable.contains(choice.0))
                        .focusable().focusEffectDisabled()
                        .focused($focus, equals: choice.0)
                        .accessibilityAddTraits(selection == choice.0 ? .isSelected : [])
                        .accessibilityIdentifier(identifiers.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? "")
                        .workbenchHelp(featureIDs.flatMap { $0.indices.contains(i) ? $0[i] : nil })
                }
                if !choices.isEmpty {
                    WorkbenchCategoryLensTrack(selection: preview ?? CGFloat(max(0, index)), titles: choices.map(\.1),
                        engagement: preview != nil || pressed == index ? 1 : 0, hovered: hovered,
                        pressed: preview.flatMap { geometry.target($0, available: indices, original: index) } ?? pressed,
                        focused: choices.firstIndex { $0.0 == focus },
                        dragReceiver: WorkbenchCategoryDragReceiver(selection: index, owner: owner ?? AnyHashable(ObjectIdentifier(identity)),
                            enabled: enabled && visible, onPreview: { preview = $0 }, onCommit: select,
                            onFinish: { focus = selection },
                            onHover: { if hovered != $0 { hovered = $0 } },
                            geometry: geometry, options: choices.map { AnyHashable($0.0) }, available: indices),
                        geometry: geometry, available: indices, showsSelection: index >= 0,
                        selectionOpacity: inSheet ? WorkbenchDesign.Ink.sheetSelection : WorkbenchDesign.Ink.selected)
                        .animation(preview == nil ? motion : nil, value: preview ?? CGFloat(index))
                        .animation(reduceMotion || preferences.resolvedAppearance.motion == 0 ? nil : .easeOut(duration: 0.1), value: preview != nil || pressed == index)
                }

            }.frame(width: geometry.slotSize.width, height: geometry.slotSize.height)
                .onChange(of: geometry) { _, _ in clear() }
        }
        .frame(minWidth: direction == .horizontal ? minimumTrackLength : thickness + 8,
               idealWidth: direction == .horizontal ? minimumTrackLength : thickness + 8,
               maxWidth: direction == .horizontal ? .infinity : thickness + 8,
               minHeight: direction == .horizontal ? thickness + (compactNavigation || inSheet ? 0 : 8) : itemMinimum * CGFloat(choices.count),
               idealHeight: direction == .horizontal ? thickness + (compactNavigation || inSheet ? 0 : 8) : itemMinimum * CGFloat(choices.count),
               maxHeight: direction == .horizontal ? thickness + (compactNavigation || inSheet ? 0 : 8) : .infinity)
        .padding(inSheet ? WorkbenchDesign.Space.segmentGap : 0)
        .background {
            if inSheet { Capsule().fill(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.field)) }
        }
        .opacity(enabled ? 1 : 0.45)
        .onChange(of: visible) { _, value in if !value { clear() } }
        .onChange(of: enabled) { _, value in if !value { clear() } }
        .onChange(of: owner) { _, _ in clear() }
        .onChange(of: choices.map(\.0)) { _, _ in clear() }
        .onChange(of: unavailable) { _, _ in clear() }
        .onChange(of: selection) { _, value in
            preview = nil
            // Some adapters publish their authoritative selection on the next
            // render. Follow that accepted value without focusing an editor-outside change.
            if focus != nil { focus = value }
        }
        .onDisappear { clear() }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
        .onMoveCommand { command in
            guard enabled && visible, let current = choices.firstIndex(where: { $0.0 == selection }) else { return }
            let delta: Int
            switch (direction, command) {
            case (.horizontal, .left), (.vertical, .up): delta = -1
            case (.horizontal, .right), (.vertical, .down): delta = 1
            default: return
            }
            var next = current + delta
            while choices.indices.contains(next) {
                if indices.contains(next) { select(next); focus = selection; return }
                next += delta
            }
        }
    }
}

private struct WorkbenchAppearanceStateKey: EnvironmentKey {
    static let defaultValue: ChatDisplayPreferencesState? = nil
}
extension EnvironmentValues {
    var workbenchAppearanceState: ChatDisplayPreferencesState? {
        get { self[WorkbenchAppearanceStateKey.self] }
        set { self[WorkbenchAppearanceStateKey.self] = newValue }
    }
}
private struct WorkbenchPresentedSurface: ViewModifier {
    @Environment(\.workbenchAppearanceState) private var state
    @Environment(\.workbenchChildClose) private var panel
    func body(content: Content) -> some View {
        if panel != nil { content.workbenchTheme(paintsCanvas: false) }
        else if let state { content.workbenchPresentation(state: state) }
        else { content.workbenchTheme() }
    }
}

/// Sheets own a separate canvas coordinate space instead of converting against
/// the presenting window. Only the existing appearance preference owner is shared.
extension View {
    func workbenchPresentation() -> some View { modifier(WorkbenchPresentedSurface()) }
    func workbenchPresentation(state: ChatDisplayPreferencesState) -> some View {
        modifier(WorkbenchSpecifiedPresentation(state: state))
    }
}

private struct WorkbenchSpecifiedPresentation: ViewModifier {
    let state: ChatDisplayPreferencesState
    @Environment(\.workbenchChildClose) private var panel
    func body(content: Content) -> some View {
        if panel != nil { content.workbenchTheme(paintsCanvas: false) }
        else {
            content.workbenchTheme(paintsCanvas: false)
                .modifier(WorkbenchCanvasModifier(state: state))
                .environment(\.chatDisplayPreferences, state.preferences)
                .preferredColorScheme(state.resolvedColorScheme)
        }
    }
}

struct WorkbenchGlassMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(WorkbenchSurfaceMetrics.actionRadius)
        return Menu(configuration).menuStyle(.borderlessButton)
            .padding(.horizontal, 12).frame(minHeight: 32)
            .background(.primary.opacity(0.06), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: false))
    }
}
struct WorkbenchPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        WorkbenchGlassButtonBody(configuration: configuration, prominent: true)
    }
}

/// The composer keeps one fixed circular action in both send and stop states.
struct ChatComposerButtonStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let shape = WorkbenchControlShape.circle
        configuration.label.frame(width: WorkbenchDesign.Control.rowControl, height: WorkbenchDesign.Control.rowControl)
            .foregroundStyle(palette.canvasColor)
            .background(palette.accentColor, in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: palette.canvasColor))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// The complete visible plate belongs to the label. Its geometry never changes
/// while pressing or hovering, so feedback cannot move an edge out from under the pointer.
struct WorkbenchIconButtonStyle: ButtonStyle {
    var diameter: CGFloat = 28
    var panel = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.circle
        Group {
            if panel {
                configuration.label.font(.system(size: 16)).frame(width: diameter, height: diameter)
                    .workbenchPanel(in: shape)
                    .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed))
            } else {
                configuration.label.font(.system(size: 16)).frame(width: diameter, height: diameter)
                    .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, hoverOpacity: WorkbenchDesign.Ink.iconHover))
            }
        }.opacity(isEnabled ? 1 : 0.45)
    }
}

/// Fixed capsule targets sit above the decorative moving lens.
struct WorkbenchCategoryButtonStyle: ButtonStyle {
    var height: CGFloat = 44
    var onPressChanged: (Bool) -> Void = { _ in }
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .frame(maxWidth: .infinity).frame(height: height)
            .contentShape(.interaction, WorkbenchSegmentGeometry.shape)
            .contentShape(.focusEffect, WorkbenchSegmentGeometry.shape)
            .onChange(of: configuration.isPressed) { _, pressed in onPressChanged(isEnabled && pressed) }
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct WorkbenchRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 8
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(cornerRadius)
        return configuration.label
            .background(.primary.opacity(0.035), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

extension EnvironmentValues {
    @Entry var workbenchKeyboardFocusVisible: Bool = true
    @Entry var workbenchHoverEnabled: Bool = true
}

struct WorkbenchButtonFeedback<S: InsettableShape>: ViewModifier {
    @Environment(\.workbenchKeyboardFocusVisible) private var keyboardFocusVisible
    @Environment(\.workbenchHoverEnabled) private var hoverEnabled
    let shape: S
    let isPressed: Bool
    var ink: Color = .primary
    var hoverOpacity = WorkbenchDesign.Ink.hover
    var pressedOpacity = WorkbenchDesign.Ink.buttonPressed
    var focusOverride: Bool? = nil
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    func body(content: Content) -> some View {
        let showsFocus = isEnabled && keyboardFocusVisible && (focusOverride ?? focused)
        let motion = !reduceMotion && preferences.resolvedAppearance.motion > 0 && !preferences.resolvedAppearance.lightweight
        content
            .overlay {
                shape.fill(ink.opacity(isEnabled ? (isPressed ? pressedOpacity : hoverEnabled && hovering ? hoverOpacity : 0) : 0))
                    .animation(motion ? .spring(response: WorkbenchDesign.Motion.pressResponse, dampingFraction: WorkbenchDesign.Motion.pressDamping) : nil, value: isPressed)
                    .overlay {
                        if showsFocus { shape.strokeBorder(ink.opacity(WorkbenchDesign.Ink.buttonPressed), lineWidth: WorkbenchDesign.Stroke.hairline) }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .contentShape(.interaction, shape)
            .contentShape(.focusEffect, shape)
            .modifier(WorkbenchShapeHover(shape: shape) { hovering = hoverEnabled && $0 })
            .onChange(of: hoverEnabled) { _, allowed in if !allowed { hovering = false } }
            .workbenchMotion(value: hovering)
    }
}

private struct WorkbenchShapeHover<S: Shape>: ViewModifier {
    let shape: S
    let update: (Bool) -> Void
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): update(shape.path(in: CGRect(origin: .zero, size: size)).contains(point))
                case .ended: update(false)
                }
            }
    }
}

/// This recognizer reports paint state only. It never recognizes a gesture or
/// delays pointer delivery to the existing button, tap, menu or drag owner.
final class WorkbenchPressObserver: NSGestureRecognizer {
    var contains: (NSEvent) -> Bool = { _ in false }
    var onPress: (Bool) -> Void = { _ in }
    private var origin: CGPoint?
    private var pressed = false

    override func canPrevent(_ preventedGestureRecognizer: NSGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: NSGestureRecognizer) -> Bool { false }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard !event.modifierFlags.contains(.control), contains(event) else { finish(); return }
        origin = event.locationInWindow
        setPressed(true)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        guard let origin else { return }
        let point = event.locationInWindow
        // An existing drag owner can enter a native tracking loop before mouse-up.
        guard hypot(point.x - origin.x, point.y - origin.y) < 5 else { finish(); return }
        setPressed(contains(event))
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finish()
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        finish()
    }

    override func reset() {
        super.reset()
        origin = nil
        setPressed(false)
    }

    private func finish() {
        origin = nil
        setPressed(false)
        state = .failed
    }

    private func setPressed(_ value: Bool) {
        guard pressed != value else { return }
        pressed = value
        onPress(value)
    }
}

private struct WorkbenchPassivePress: NSGestureRecognizerRepresentable {
    let contains: (NSEvent) -> Bool
    let onPress: (Bool) -> Void

    func makeNSGestureRecognizer(context: Context) -> WorkbenchPressObserver {
        let observer = WorkbenchPressObserver(target: nil, action: nil)
        observer.delaysPrimaryMouseButtonEvents = false
        observer.delaysSecondaryMouseButtonEvents = false
        observer.delaysOtherMouseButtonEvents = false
        updateNSGestureRecognizer(observer, context: context)
        return observer
    }

    func updateNSGestureRecognizer(_ observer: WorkbenchPressObserver, context: Context) {
        observer.contains = contains
        observer.onPress = onPress
    }
}

@MainActor final class WorkbenchPressBounds {
    weak var view: NSView?

    func contains<S: Shape>(_ event: NSEvent, shape: S) -> Bool {
        guard let view, let window = view.window, event.window === window,
              !view.isHiddenOrHasHiddenAncestor else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        return view.visibleRect.contains(point) && shape.path(in: view.bounds).contains(point)
    }
}

private struct WorkbenchPressBoundsView: NSViewRepresentable {
    let bounds: WorkbenchPressBounds

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        bounds.view = view
        return view
    }

    func updateNSView(_ view: Marker, context: Context) {}

    final class Marker: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct WorkbenchGestureFeedback<S: InsettableShape>: ViewModifier {
    let shape: S
    var ink: Color = .primary
    var hoverOpacity = WorkbenchDesign.Ink.hover
    var focusOverride: Bool? = nil
    var observesPress = true
    @Environment(\.isEnabled) private var enabled
    @State private var bounds = WorkbenchPressBounds()
    @State private var pressed = false

    func body(content: Content) -> some View {
        let styled = content.modifier(WorkbenchButtonFeedback(shape: shape, isPressed: pressed, ink: ink,
            hoverOpacity: hoverOpacity, focusOverride: focusOverride))
        if observesPress {
            styled
                .background(WorkbenchPressBoundsView(bounds: bounds).accessibilityHidden(true))
                .gesture(WorkbenchPassivePress(contains: { enabled && bounds.contains($0, shape: shape) },
                                               onPress: { pressed = $0 }))
                .onChange(of: enabled) { _, value in if !value { pressed = false } }
                .onDisappear { pressed = false }
        } else {
            styled
        }
    }
}

/// Keep the native field, marked text, selection and Undo. The quiet input plate
/// sits inside the owning surface and does not add another glass effect.
struct WorkbenchGlassTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .modifier(WorkbenchInputSurface())
    }
}

private struct WorkbenchInputSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollContentBackground(.hidden)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.13), lineWidth: 0.6).allowsHitTesting(false) }
    }
}

extension View {
    func workbenchInputSurface() -> some View { modifier(WorkbenchInputSurface()) }
}

/// Native text remains an unfiltered foreground over the same SwiftUI shell.
/// Appearance updates deliberately do not touch contents, selection or Undo.
@MainActor enum WorkbenchNativeTextAppearance {
    static func apply(_ scroll: NSScrollView, editor: NSTextView, color: NSColor) {
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        editor.drawsBackground = false
        if editor.textColor != color { editor.textColor = color }
        if editor.insertionPointColor != color { editor.insertionPointColor = color }
    }
}

@MainActor func layoutText(_ language: UILanguageStore?, _ key: String, arguments: [String: String] = [:]) -> String {
    workflowText(language, "layoutInteraction." + key, arguments: arguments)
}

// Item-local feedback: hover changes only this surface, never a sidebar host.
struct WorkbenchItemFeedback: ViewModifier {
    @Environment(\.workbenchKeyboardFocusVisible) private var keyboardFocusVisible
    let selected: Bool
    let focused: Bool
    let shape: WorkbenchControlShape
    func body(content: Content) -> some View {
        content
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: shape)
            .modifier(WorkbenchGestureFeedback(shape: shape, hoverOpacity: 0.05, focusOverride: focused))
            .overlay(alignment: .leading) {
                if focused && keyboardFocusVisible { Capsule().fill(Color.accentColor).frame(width: 3, height: 20).allowsHitTesting(false) }
            }
    }
}

/// Hierarchical .secondary can resolve to half-opacity primary inside a
/// panel or a native hosting boundary. Use the actual palette for light text.
struct WorkbenchTextInk: ShapeStyle {
    enum Role { case primary, detail, block, caution, group }
    let role: Role

    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        let preferences = environment.chatDisplayPreferences
        let scheme = preferences.preferredColorScheme ?? environment.colorScheme
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        switch role {
        case .primary: return AnyShapeStyle(palette.foregroundColor)
        case .block: return AnyShapeStyle(palette.ink(WorkbenchDesign.Ink.hover))
        case .detail:
            return scheme == .light ? AnyShapeStyle(palette.secondaryColor) : AnyShapeStyle(HierarchicalShapeStyle.secondary)
        case .group:
            return scheme == .light ? AnyShapeStyle(palette.secondaryColor) : AnyShapeStyle(HierarchicalShapeStyle.primary.opacity(0.55))
        case .caution:
            return scheme == .light ? AnyShapeStyle(palette.foregroundColor) : AnyShapeStyle(Color.orange)
        }
    }
}

extension ShapeStyle where Self == WorkbenchTextInk {
    static var workbenchDetail: Self { .init(role: .detail) }
    static var workbenchPrimary: Self { .init(role: .primary) }
    static var workbenchBlock: Self { .init(role: .block) }
    static var workbenchGroup: Self { .init(role: .group) }
    static var workbenchCaution: Self { .init(role: .caution) }
}

/// Let AppKit supply the default dark prompt. In light appearances a native
/// grey placeholder on the panel plate falls below the explanatory-text target.
struct WorkbenchSearchField: View {
    let label: String
    @Binding var text: String
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let light = (preferences.preferredColorScheme ?? scheme) == .light
        TextField(label, text: $text, prompt: light ? Text(label).foregroundStyle(.workbenchDetail) : nil)
    }
}
