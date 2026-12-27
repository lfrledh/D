import AppKit
import SwiftUI

/// Colors are stored as opaque sRGB values so saved choices are independent of the current system theme.
package struct WorkbenchPalette: Codable, Equatable {
    package var foreground: String
    package var secondary: String
    package var canvas: String
    package var panel: String
    package var accent: String

    package static let defaultLight = WorkbenchPalette(
        foreground: "#162F29", secondary: "#3D544B", canvas: "#EDF2EB",
        panel: "#FAFCF9", accent: "#24634F")
    package static let defaultDark = WorkbenchPalette(
        foreground: "#E8F2EC", secondary: "#B8CCC0", canvas: "#111D1A",
        panel: "#1D2B25", accent: "#9AD3B8")

    package static func isValidHex(_ value: String) -> Bool { RGB(hex: value) != nil }
    package var isValid: Bool {
        [foreground, secondary, canvas, panel, accent].allSatisfy(Self.isValidHex)
    }

    package var foregroundColor: Color { Color(rgb: foreground) }
    package var secondaryColor: Color { Color(rgb: secondary) }
    package var canvasColor: Color { Color(rgb: canvas) }
    package var panelColor: Color { Color(rgb: panel) }
    package var accentColor: Color { Color(rgb: accent) }

    /// Paint an opaque result, rather than asking a platform backdrop to choose
    /// a sampling surface. This blends canvas color only, not underlying media.
    package func panelFill(canvasBlend: Double) -> Color {
        guard let panel = RGB(hex: panel), let canvas = RGB(hex: canvas),
              canvasBlend.isFinite, (0...1).contains(canvasBlend) else { return .black }
        let fill = panel.composited(over: canvas, opacity: 1 - canvasBlend)
        return Color(.sRGB, red: fill.red, green: fill.green, blue: fill.blue, opacity: 1)
    }

    /// WCAG contrast against the canvas, composited panel, and opaque panel fallback.
    /// Invalid hex is reported by `isValid`, rather than being treated as a passing contrast value.
    package func contrastIssues(backgroundTransparency: Double) -> [String] {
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

    package func hasSufficientContrast(backgroundTransparency: Double) -> Bool {
        contrastIssues(backgroundTransparency: backgroundTransparency).isEmpty
    }
    package init(foreground: String, secondary: String, canvas: String, panel: String, accent: String) {
        self.foreground = foreground
        self.secondary = secondary
        self.canvas = canvas
        self.panel = panel
        self.accent = accent
    }
}

package struct WorkbenchAppearance: Codable, Equatable {
    package var light = WorkbenchPalette.defaultLight
    package var dark = WorkbenchPalette.defaultDark
    /// Saved key retained for compatibility. 0 is panel color, 1 is canvas color;
    /// the rendered plate stays opaque at every blend value.
    package var backgroundTransparency = 0.12
    /// 0 disables decorative motion; 1 selects the full subtle transition.
    package var motion = 0.5
    package var lightweight = false
    package var local: WorkbenchLocalAppearance? = nil
    package var readability: WorkbenchReadabilitySettings? = nil

    package func palette(for colorScheme: ColorScheme) -> WorkbenchPalette {
        colorScheme == .dark ? dark : light
    }

    package mutating func resetPalette(for colorScheme: ColorScheme) {
        if colorScheme == .dark { dark = .defaultDark }
        else { light = .defaultLight }
    }

    package var isValid: Bool {
        light.isValid && dark.isValid && backgroundTransparency.isFinite && motion.isFinite
            && (0...1).contains(backgroundTransparency) && (0...1).contains(motion) && (local?.isValid ?? true) && (readability?.isValid ?? true)
    }
    package init(light: WorkbenchPalette = WorkbenchPalette.defaultLight,
                 dark: WorkbenchPalette = WorkbenchPalette.defaultDark, backgroundTransparency: Double = 0.12,
                 motion: Double = 0.5, lightweight: Bool = false, local: WorkbenchLocalAppearance? = nil,
                 readability: WorkbenchReadabilitySettings? = nil) {
        self.light = light
        self.dark = dark
        self.backgroundTransparency = backgroundTransparency
        self.motion = motion
        self.lightweight = lightweight
        self.local = local
        self.readability = readability
    }
}

/// Decorative effects only. Saved appearance values and contrast calculations stay independent
/// of the current accessibility settings.
package struct WorkbenchEffectsPolicy {
    package let usesCanvasBlend: Bool
    package let duration: Double?
    package let morphDuration: Double?
    package let morphCurve: UnitCurve
    package let morphAnimation: Animation?

    package init(appearance: WorkbenchAppearance, reduceMotion: Bool,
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
package struct WorkbenchResolvedAppearance {
    package let palette: WorkbenchPalette
    package let scheme: ColorScheme
    package let increasedContrast: Bool
    package let effects: WorkbenchEffectsPolicy
    package let nativeGlass: Bool
    package let legacyBlend: Double?
    package let readability: WorkbenchReadabilitySettings
    package let nativeTintOpacity: Double
    package let backingOpacity: Double

    package init(preferences: ChatDisplayPreferences, scheme: ColorScheme, reduceMotion: Bool,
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

package enum WorkbenchSurfaceMetrics {
    package static let childRadius: CGFloat = WorkbenchDesign.Radius.window
    package static let menuRadius = WorkbenchDesign.Radius.panel
    package static let menuPadding = WorkbenchDesign.Space.inset
    package static let menuRowHeight = WorkbenchDesign.Height.menuRow
    package static let actionRadius: CGFloat = 8
}

/// Native hosts preserve the inherited environment (including read-only system
/// accessibility values); visual preferences still come from their live owner.
package struct WorkbenchVisualContext {
    package var state: ChatDisplayPreferencesState? = nil
    package var background: WorkbenchBackgroundOwner? = nil
    package var language: UILanguageStore? = nil
    package var fallback = ChatDisplayPreferences()
    package var scheme: ColorScheme? = nil
    package var inherited: EnvironmentValues? = nil

    package init() {}
    package init(_ environment: EnvironmentValues) {
        state = environment.workbenchAppearanceState; background = environment.workbenchBackground
        language = environment.dLanguageStore; fallback = environment.chatDisplayPreferences
        scheme = environment.colorScheme; inherited = environment
    }

    /// Resolve the panel against its captured window. An outer sheet can inherit
    /// the default preferences, or a retained view can carry a different owner.
    @MainActor package static func child(in window: NSWindow, cached: WorkbenchBackgroundOwner? = nil,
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

package struct WorkbenchVisualBridge: ViewModifier {
    package let context: WorkbenchVisualContext
    @Environment(\.self) private var environment
    package func body(content: Content) -> some View {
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
    package init(context: WorkbenchVisualContext) {
        self.context = context
    }
}

/// Keep the accepted travel curve and finite clock. Amplify only its small
/// overshoot to the previous spring's peak, without reintroducing its long tail.
package struct WorkbenchRebound: CustomAnimation {
    package let duration: Double
    package let strength: Double
    package static var curve: UnitCurve {
        .bezier(startControlPoint: .init(x: 0.36, y: 0), endControlPoint: .init(x: 0.22, y: 1.12))
    }
    package var peakOvershoot: Double {
        let damping = 0.82 - 0.12 * strength
        return exp(-damping * .pi / sqrt(1 - damping * damping))
    }
    package func progress(at fraction: Double) -> Double {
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
    package func animate<V: VectorArithmetic>(value: V, time: TimeInterval,
                                      context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: progress(at: time / duration))
    }
    package init(duration: Double, strength: Double) {
        self.duration = duration
        self.strength = strength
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
@MainActor @Observable package final class WorkbenchGlassPreview {
    private static let previews = NSMapTable<ChatDisplayPreferencesState, WorkbenchGlassPreview>.weakToStrongObjects()
    package static func forOwner(_ state: ChatDisplayPreferencesState) -> WorkbenchGlassPreview {
        if let preview = previews.object(forKey: state) { return preview }
        let preview = WorkbenchGlassPreview()
        previews.setObject(preview, forKey: state)
        return preview
    }

    package var tint: Double?
    package var transparency: Double?

    package func applying(to preferences: ChatDisplayPreferences) -> ChatDisplayPreferences {
        guard tint != nil || transparency != nil else { return preferences }
        var candidate = preferences
        var appearance = candidate.resolvedAppearance
        if let tint { appearance.local?.tint = tint }
        if let transparency { appearance.local?.transparency = transparency }
        candidate.appearance = appearance
        return candidate
    }
    package init() {}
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
    package func workbenchGlassPlate<S: InsettableShape>(in shape: S) -> some View {
        modifier(WorkbenchGlassPlate(shape: shape))
    }

    package func workbenchMorph<Value: Equatable>(value: Value) -> some View {
        modifier(WorkbenchMorphModifier(value: value))
    }

    package func workbenchPanel(cornerRadius: CGFloat = 12) -> some View {
        workbenchPanel(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    package func workbenchPanel<S: InsettableShape>(in shape: S) -> some View {
        modifier(WorkbenchPanelModifier(shape: shape))
    }

    package func workbenchMotion<Value: Equatable>(value: Value) -> some View {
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
        content.workbenchScrollOverlays()
            .focusEffectDisabled()
            .background(WorkbenchFocusAnchor().allowsHitTesting(false).accessibilityHidden(true))
            .foregroundStyle(palette.foregroundColor, palette.secondaryColor)
            .tint(palette.accentColor)
            .buttonStyle(WorkbenchGlassButtonStyle())
            .menuStyle(WorkbenchGlassMenuStyle())
            .textFieldStyle(WorkbenchGlassTextFieldStyle())
            .background { if paintsCanvas { palette.canvasColor } }
    }
}
extension View {
    package func workbenchTheme(paintsCanvas: Bool = true) -> some View {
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
    package func disabledWorkbenchAction(_ disabled: Bool, label: String, help: String,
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
    package var workbenchActionHeight: CGFloat {
        get { self[WorkbenchActionHeightKey.self] }
        set { self[WorkbenchActionHeightKey.self] = newValue }
    }
}
package struct WorkbenchGlassButtonStyle: ButtonStyle {
    package var prominent = false
    package var compact = false
    package func makeBody(configuration: Configuration) -> some View {
        WorkbenchGlassButtonBody(configuration: configuration, prominent: prominent, compact: compact)
    }
    package init(prominent: Bool = false, compact: Bool = false) {
        self.prominent = prominent
        self.compact = compact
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

private struct WorkbenchAppearanceStateKey: EnvironmentKey {
    static let defaultValue: ChatDisplayPreferencesState? = nil
}
extension EnvironmentValues {
    package var workbenchAppearanceState: ChatDisplayPreferencesState? {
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
    package func workbenchPresentation() -> some View { modifier(WorkbenchPresentedSurface()) }
    package func workbenchPresentation(state: ChatDisplayPreferencesState) -> some View {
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

package struct WorkbenchGlassMenuStyle: MenuStyle {
    package func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(WorkbenchSurfaceMetrics.actionRadius)
        return Menu(configuration).menuStyle(.borderlessButton)
            .padding(.horizontal, 12).frame(minHeight: 32)
            .background(.primary.opacity(0.06), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: false))
    }
    package init() {}
}
package struct WorkbenchPrimaryButtonStyle: ButtonStyle {
    package func makeBody(configuration: Configuration) -> some View {
        WorkbenchGlassButtonBody(configuration: configuration, prominent: true)
    }
    package init() {}
}

/// The composer keeps one fixed circular action in both send and stop states.
package struct ChatComposerButtonStyle: ButtonStyle {
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    package func makeBody(configuration: Configuration) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: preferences.preferredColorScheme ?? scheme)
        let shape = WorkbenchControlShape.circle
        configuration.label.frame(width: WorkbenchDesign.Control.rowControl, height: WorkbenchDesign.Control.rowControl)
            .foregroundStyle(palette.canvasColor)
            .background(palette.accentColor, in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed, ink: palette.canvasColor))
            .opacity(isEnabled ? 1 : 0.45)
    }
    package init() {}
}

/// The complete visible plate belongs to the label. Its geometry never changes
/// while pressing or hovering, so feedback cannot move an edge out from under the pointer.
package struct WorkbenchIconButtonStyle: ButtonStyle {
    package var diameter: CGFloat = 28
    package var panel = false
    @Environment(\.isEnabled) private var isEnabled

    package func makeBody(configuration: Configuration) -> some View {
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
    package init(diameter: CGFloat = 28, panel: Bool = false) {
        self.diameter = diameter
        self.panel = panel
    }
}

package struct WorkbenchRowButtonStyle: ButtonStyle {
    package var cornerRadius: CGFloat = 8
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.workbenchGroupedRow) private var grouped
    package func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(cornerRadius)
        return configuration.label
            .background(.primary.opacity(grouped ? 0 : 0.035), in: shape)
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed))
            .opacity(isEnabled ? 1 : 0.45)
    }
    package init(cornerRadius: CGFloat = 8) {
        self.cornerRadius = cornerRadius
    }
}

extension EnvironmentValues {
    @Entry package var workbenchKeyboardFocusVisible: Bool = true
    @Entry package var workbenchHoverEnabled: Bool = true
}

package struct WorkbenchButtonFeedback<S: InsettableShape>: ViewModifier {
    @Environment(\.workbenchKeyboardFocusVisible) private var keyboardFocusVisible
    @Environment(\.workbenchHoverEnabled) private var hoverEnabled
    package let shape: S
    package let isPressed: Bool
    package var ink: Color = .primary
    package var hoverOpacity = WorkbenchDesign.Ink.hover
    package var pressedOpacity = WorkbenchDesign.Ink.buttonPressed
    package var focusOverride: Bool? = nil
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    // A hosting ancestor can be focused while none of its children is.
    // The window marks Tab focus. Custom owners can supply a local cue.
    @State private var hovering = false

    package func body(content: Content) -> some View {
        let showsFocus = isEnabled && keyboardFocusVisible && focusOverride == true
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
    package init(shape: S, isPressed: Bool, ink: Color = .primary,
                 hoverOpacity: Double = WorkbenchDesign.Ink.hover,
                 pressedOpacity: Double = WorkbenchDesign.Ink.buttonPressed, focusOverride: Bool? = nil) {
        self.shape = shape
        self.isPressed = isPressed
        self.ink = ink
        self.hoverOpacity = hoverOpacity
        self.pressedOpacity = pressedOpacity
        self.focusOverride = focusOverride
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
package final class WorkbenchPressObserver: NSGestureRecognizer {
    package var contains: (NSEvent) -> Bool = { _ in false }
    package var onPress: (Bool) -> Void = { _ in }
    private var origin: CGPoint?
    private var pressed = false

    package override func canPrevent(_ preventedGestureRecognizer: NSGestureRecognizer) -> Bool { false }
    package override func canBePrevented(by preventingGestureRecognizer: NSGestureRecognizer) -> Bool { false }

    package override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard !event.modifierFlags.contains(.control), contains(event) else { finish(); return }
        origin = event.locationInWindow
        setPressed(true)
    }

    package override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        guard let origin else { return }
        let point = event.locationInWindow
        // An existing drag owner can enter a native tracking loop before mouse-up.
        guard hypot(point.x - origin.x, point.y - origin.y) < 5 else { finish(); return }
        setPressed(contains(event))
    }

    package override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finish()
    }

    package override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        finish()
    }

    package override func reset() {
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

@MainActor package final class WorkbenchPressBounds {
    package weak var view: NSView?

    package func contains<S: Shape>(_ event: NSEvent, shape: S) -> Bool {
        guard let view, let window = view.window, event.window === window,
              !view.isHiddenOrHasHiddenAncestor else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        return view.visibleRect.contains(point) && shape.path(in: view.bounds).contains(point)
    }
    package init() {}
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

package struct WorkbenchGestureFeedback<S: InsettableShape>: ViewModifier {
    package let shape: S
    package var ink: Color = .primary
    package var hoverOpacity = WorkbenchDesign.Ink.hover
    package var focusOverride: Bool? = nil
    package var observesPress = true
    @Environment(\.isEnabled) private var enabled
    @State private var bounds = WorkbenchPressBounds()
    @State private var pressed = false

    package func body(content: Content) -> some View {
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
    package init(shape: S, ink: Color = .primary, hoverOpacity: Double = WorkbenchDesign.Ink.hover,
                 focusOverride: Bool? = nil, observesPress: Bool = true) {
        self.shape = shape
        self.ink = ink
        self.hoverOpacity = hoverOpacity
        self.focusOverride = focusOverride
        self.observesPress = observesPress
    }
}

/// Keep the native field, marked text, selection and Undo. The quiet input plate
/// sits inside the owning surface and does not add another glass effect.
package struct WorkbenchGlassTextFieldStyle: TextFieldStyle {
    package func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .modifier(WorkbenchInputSurface())
    }
    package init() {}
}

private struct WorkbenchInputSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollContentBackground(.hidden)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.13), lineWidth: 0.6).allowsHitTesting(false) }
    }
}

extension View {
    package func workbenchInputSurface() -> some View { modifier(WorkbenchInputSurface()) }
}

/// Native text remains an unfiltered foreground over the same SwiftUI shell.
/// Appearance updates deliberately do not touch contents, selection or Undo.
@MainActor package enum WorkbenchNativeTextAppearance {
    package static func apply(_ scroll: NSScrollView, editor: NSTextView, color: NSColor) {
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        editor.drawsBackground = false
        if editor.textColor != color { editor.textColor = color }
        if editor.insertionPointColor != color { editor.insertionPointColor = color }
    }
}

@MainActor package func layoutText(_ language: UILanguageStore?, _ key: String, arguments: [String: String] = [:]) -> String {
    workflowText(language, "layoutInteraction." + key, arguments: arguments)
}

// Item-local feedback: hover changes only this surface, never a sidebar host.
package struct WorkbenchItemFeedback: ViewModifier {
    @Environment(\.workbenchKeyboardFocusVisible) private var keyboardFocusVisible
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    package let selected: Bool
    package let focused: Bool
    package let shape: WorkbenchControlShape
    package func body(content: Content) -> some View {
        content
            .background(selected ? preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.listSelected) : .clear, in: shape)
            .fontWeight(selected ? .semibold : nil)
            .modifier(WorkbenchGestureFeedback(shape: shape, hoverOpacity: 0.05, focusOverride: focused))
            .overlay(alignment: .leading) {
                if focused && keyboardFocusVisible { Capsule().fill(preferences.resolvedAppearance.palette(for: scheme).accentColor).frame(width: 3, height: 20).allowsHitTesting(false) }
            }
    }
    package init(selected: Bool, focused: Bool, shape: WorkbenchControlShape) {
        self.selected = selected
        self.focused = focused
        self.shape = shape
    }
}

/// Hierarchical .secondary can resolve to half-opacity primary inside a
/// panel or a native hosting boundary. Use the actual palette for light text.
package struct WorkbenchTextInk: ShapeStyle {
    package enum Role { case primary, detail, block, caution, group }
    package let role: Role

    package func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        let preferences = environment.chatDisplayPreferences
        let scheme = preferences.preferredColorScheme ?? environment.colorScheme
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        switch role {
        case .primary: return AnyShapeStyle(palette.foregroundColor)
        case .block: return AnyShapeStyle(palette.ink(WorkbenchDesign.Ink.hover))
        case .detail, .group: return AnyShapeStyle(palette.secondaryColor)
        case .caution:
            return scheme == .light ? AnyShapeStyle(palette.foregroundColor) : AnyShapeStyle(Color.orange)
        }
    }
}

extension ShapeStyle where Self == WorkbenchTextInk {
    package static var workbenchDetail: Self { .init(role: .detail) }
    package static var workbenchPrimary: Self { .init(role: .primary) }
    package static var workbenchBlock: Self { .init(role: .block) }
    package static var workbenchGroup: Self { .init(role: .group) }
    package static var workbenchCaution: Self { .init(role: .caution) }
}

/// Let AppKit supply the default dark prompt. In light appearances a native
/// grey placeholder on the panel plate falls below the explanatory-text target.
package struct WorkbenchSearchField: View {
    package let label: String
    @Binding package var text: String
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme

    package var body: some View {
        let light = (preferences.preferredColorScheme ?? scheme) == .light
        TextField(label, text: $text, prompt: light ? Text(label).foregroundStyle(.workbenchDetail) : nil)
    }
    package init(label: String, text: Binding<String>) {
        self.label = label
        self._text = text
    }
}
