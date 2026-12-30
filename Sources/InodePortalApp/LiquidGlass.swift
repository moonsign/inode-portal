import SwiftUI
import AppKit

/// Availability-gated Liquid Glass styling. macOS 26+ uses the system glass
/// effects; older macOS versions keep the original opaque controls so the
/// minimum deployment target remains macOS 13.
extension View {
    @ViewBuilder
    func appSecondaryButton() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
                .buttonBorderShape(.roundedRectangle(radius: 8))
                .foregroundStyle(Color.primary)
        } else {
            self.buttonStyle(.bordered)
        }
        #else
        self.buttonStyle(.bordered)
        #endif
    }

    func appProminentButton(tint: Color) -> some View {
        modifier(AppProminentButtonModifier(tint: tint))
    }

    /// Glass surface for compact tab/profile pill groups. The fallback keeps
    /// the exact opaque background used by the pre-Liquid-Glass design.
    @ViewBuilder
    func appGlassGroup(cornerRadius: CGFloat,
                       fallbackCornerRadius: CGFloat,
                       fallbackOpacity: Double,
                       prominence: AppGlassGroupProminence = .nested) -> some View {
        modifier(
            AppGlassGroupModifier(
                cornerRadius: cornerRadius,
                fallbackCornerRadius: fallbackCornerRadius,
                fallbackOpacity: fallbackOpacity,
                prominence: prominence
            )
        )
    }

}

enum AppGlassGroupProminence {
    /// Primary top-level navigation track sitting on the window backdrop.
    case primary
    /// Secondary segmented/profile control nested inside a frosted card.
    case nested
}

private struct AppGlassGroupModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat
    let fallbackCornerRadius: CGFloat
    let fallbackOpacity: Double
    let prominence: AppGlassGroupProminence

    private var lightBackingOpacity: Double {
        switch prominence {
        case .primary: return 0.84
        case .nested: return 0.72
        }
    }

    private var darkBackingOpacity: Double {
        switch prominence {
        case .primary: return 0.035
        case .nested: return 0.025
        }
    }

    private var borderOpacity: Double {
        switch (colorScheme, prominence) {
        case (.dark, .primary): return 0.16
        case (.dark, .nested): return 0.13
        case (_, .primary): return 0.10
        case (_, .nested): return 0.085
        }
    }

    private var shadowOpacity: Double {
        switch (colorScheme, prominence) {
        case (.dark, .primary): return 0.28
        case (.dark, .nested): return 0.20
        case (_, .primary): return 0.07
        case (_, .nested): return 0.045
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let backing = colorScheme == .dark
                ? Color.white.opacity(darkBackingOpacity)
                : Color.white.opacity(lightBackingOpacity)
            content
                .background {
                    shape
                        .fill(backing)
                        .glassEffect(.regular, in: shape)
                        .clipShape(shape)
                }
                .overlay(shape.strokeBorder(Color.primary.opacity(borderOpacity), lineWidth: 1))
                .shadow(color: Color.black.opacity(shadowOpacity), radius: prominence == .primary ? 4 : 2.5, x: 0, y: 1)
        } else {
            content.background(
                RoundedRectangle(cornerRadius: fallbackCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(fallbackOpacity))
            )
        }
        #else
        content.background(
            RoundedRectangle(cornerRadius: fallbackCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(fallbackOpacity))
        )
        #endif
    }
}

/// Colored glass buttons lose their color when disabled and fall back to a
/// neutral gray surface so disabled actions never look active.
private struct AppProminentButtonModifier: ViewModifier {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            // Use Apple's regular glass style for every button. Tint is
            // applied through the environment: passing a tinted Glass value
            // to .glass(_:) renders as clear glass on this macOS version.
            content.buttonStyle(.glass)
                .tint(isEnabled ? tint.opacity(0.42) : Color.gray.opacity(0.45))
                .opacity(isEnabled ? 1 : 0.55)
                .buttonBorderShape(.roundedRectangle(radius: 8))
        } else {
            content.buttonStyle(.borderedProminent)
                .tint(isEnabled ? tint : Color.gray)
        }
        #else
        content.buttonStyle(.borderedProminent)
            .tint(isEnabled ? tint : Color.gray)
        #endif
    }
}

/// The glass button style controls its own label color, so colored glass
/// buttons must set this inside their label closure. Light mode uses dark
/// primary text and dark mode uses light primary text; the pre-glass
/// prominent style keeps its original white label.
func appProminentLabelColor() -> Color {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        return Color.primary
    }
    #endif
    return Color.white
}

/// Selected-tab foreground: glass uses the accent on the tinted glass pill;
/// legacy keeps its original solid-accent tab text.
func appGlassTabForeground(selected: Bool,
                           unselected: Color,
                           legacySelected: Color) -> Color {
    guard selected else { return unselected }
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        // Keep the tinted glass pill for selection, but use adaptive primary
        // text on the tinted surface so it remains legible in both modes.
        return Color.primary
    }
    #endif
    return legacySelected
}

/// Sliding glass selection pill for segmented/tab controls. On macOS 26+ it is
/// a tinted glass surface animated with matchedGeometryEffect; older systems
/// keep the original solid pill.
struct GlassTabSelectionBackground: View {
    let selected: Bool
    let namespace: Namespace.ID
    let id: String
    let cornerRadius: CGFloat
    let legacyFill: Color
    let legacyUnselectedFill: Color
    let legacyRadius: CGFloat
    let capsule: Bool

    init(selected: Bool,
         namespace: Namespace.ID,
         id: String,
         cornerRadius: CGFloat,
         legacyFill: Color,
         legacyUnselectedFill: Color = .clear,
         legacyRadius: CGFloat,
         capsule: Bool = false) {
        self.selected = selected
        self.namespace = namespace
        self.id = id
        self.cornerRadius = cornerRadius
        self.legacyFill = legacyFill
        self.legacyUnselectedFill = legacyUnselectedFill
        self.legacyRadius = legacyRadius
        self.capsule = capsule
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if selected {
                let shape: AnyShape = capsule
                    ? AnyShape(Capsule(style: .continuous))
                    : AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                Color.clear
                    .glassEffect(.regular.tint(appAccent.opacity(0.42)).interactive(), in: shape)
                    .matchedGeometryEffect(id: id, in: namespace)
            }
        } else if capsule {
            Capsule(style: .continuous)
                .fill(selected ? legacyFill : legacyUnselectedFill)
        } else {
            RoundedRectangle(cornerRadius: legacyRadius, style: .continuous)
                .fill(selected ? legacyFill : legacyUnselectedFill)
        }
        #else
        if capsule {
            Capsule(style: .continuous)
                .fill(selected ? legacyFill : legacyUnselectedFill)
        } else {
            RoundedRectangle(cornerRadius: legacyRadius, style: .continuous)
                .fill(selected ? legacyFill : legacyUnselectedFill)
        }
        #endif
    }
}

/// Concentric inner radius for a selected pill inside a padded glass group.
/// Uses the legacy radius on macOS 13–25 so the opaque design stays unchanged.
func appInnerPillRadius(glassOuter: CGFloat, padding: CGFloat, legacyRadius: CGFloat) -> CGFloat {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        return glassOuter - padding
    }
    #endif
    return legacyRadius
}

/// Soft accent-tinted window backdrop used only on macOS 26+. It stays inside
/// the opaque window so the glass cards never rely on desktop transparency or
/// create a shaded band against the window edge.
struct LiquidGlassBackdrop: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor)
            .ignoresSafeArea()
    }
}
