import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Shared fluid spring curves for `LoopRemote` — gives popovers, dock tab
/// transitions, swipe rows, and button presses lively, tactile elasticity.
enum RemoteMotion {
    /// Elastic spring for floating glass popovers & drawers.
    static let popover: Animation = .spring(response: 0.36, dampingFraction: 0.72, blendDuration: 0.08)
    /// Playful, responsive spring for Dock tab & filter pill sliding.
    static let switchTab: Animation = .spring(response: 0.36, dampingFraction: 0.70, blendDuration: 0.06)
    /// Tactile spring for Inbox/Tasks swipe snap-back, armed color shifts, and row removal.
    static let rowAction: Animation = .spring(response: 0.32, dampingFraction: 0.76, blendDuration: 0.06)
    /// Quick bounce-back on button press/release.
    static let press: Animation = .spring(response: 0.22, dampingFraction: 0.62)
}

/// Subtle elastic press scale feedback for glass pills, dock tabs, and action buttons.
struct RemoteBouncyButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.93

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.94 : 1.0)
            .animation(RemoteMotion.press, value: configuration.isPressed)
    }
}

/// Gemini iOS / iOS 26-inspired high-translucency Liquid Glass lens:
/// - High optical clarity (`tintOpacity` kept ultra-low so content underneath refracts visibly)
/// - Dedicated background shadow caster (prevents `UIVisualEffectView` rectangular shadow clipping inside ScrollViews)
/// - Top convex lens specular highlight band + dual concentric prismatic/caustic edge rims.
struct RemoteLiquidGlassSurface<S: InsettableShape>: View {
    let shape: S
    var tintOpacity: Double = 0.06
    var materialOpacity: Double = 0.66
    var shadowRadius: CGFloat = 18
    var shadowY: CGFloat = 7

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            // 1. Dedicated vector shadow caster behind the blur (eliminates rectangular UIVisualEffectView shadow boxes)
            shape
                .fill(colorScheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.06))
                .shadow(
                    color: colorScheme == .dark
                        ? Color.black.opacity(0.40)
                        : Color(red: 0.09, green: 0.14, blue: 0.28).opacity(0.11),
                    radius: shadowRadius,
                    x: 0,
                    y: shadowY
                )
                .shadow(
                    color: colorScheme == .dark
                        ? Color(red: 0.44, green: 0.54, blue: 0.98).opacity(0.10)
                        : Color(red: 0.36, green: 0.48, blue: 0.94).opacity(0.07),
                    radius: 4,
                    x: 0,
                    y: 1.5
                )

            // 2. High-clarity translucent glass blur (lets scrolling rows refract cleanly through)
            shape
                .fill(.ultraThinMaterial)
                .opacity(colorScheme == .dark ? min(0.84, materialOpacity + 0.10) : materialOpacity)

            // 3. Subtle crystal tint (only raised slightly on floating menus for text contrast)
            if tintOpacity > 0.001 {
                shape
                    .fill(surfaceTint.opacity(colorScheme == .dark ? tintOpacity * 0.65 : tintOpacity))
            }

            // 4. Convex top-edge lens reflection (restricted to top 36% so the glass core stays crystal clear)
            shape
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.22 : 0.52), location: 0.0),
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.04 : 0.12), location: 0.28),
                            .init(color: Color.clear, location: 0.46),
                            .init(color: Color(red: 0.45, green: 0.68, blue: 1.0).opacity(colorScheme == .dark ? 0.06 : 0.07), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            // 5. Outer refractive definition hairline (visible even over pure #FFFFFF white canvas)
            shape
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color(red: 0.44, green: 0.54, blue: 0.96).opacity(colorScheme == .dark ? 0.46 : 0.34), location: 0.0),
                            .init(color: Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09), location: 0.48),
                            .init(color: Color(red: 0.32, green: 0.72, blue: 0.98).opacity(colorScheme == .dark ? 0.36 : 0.30), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )

            // 6. Inner pure-light specular caustic rim (Gemini iOS / Liquid Glass signature edge gleam)
            shape
                .inset(by: 0.7)
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.48 : 0.96), location: 0.0),
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.08 : 0.24), location: 0.42),
                            .init(color: Color.clear, location: 0.62),
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.05
                )
        }
    }

    private var surfaceTint: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
    }
}

/// Unified 24pt-radius translucent Liquid Glass floating popover card used across every
/// menu/overlay in `LoopRemote`, replacing native iOS `Menu` popups for visual cohesion.
struct RemoteGlassPopoverContainer<Content: View>: View {
    var maxWidth: CGFloat = 264
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            content()
        }
        .padding(.vertical, 6)
        .frame(maxWidth: maxWidth)
        .background(
            RemoteLiquidGlassSurface(
                shape: RoundedRectangle(cornerRadius: 24, style: .continuous),
                tintOpacity: 0.20,
                materialOpacity: 0.80,
                shadowRadius: 24,
                shadowY: 10
            )
        )
    }
}

struct RemotePopoverSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.35)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }
}

struct RemotePopoverDivider: View {
    var body: some View {
        Divider()
            .opacity(0.32)
            .padding(.vertical, 4)
    }
}

struct RemotePopoverRow: View {
    let title: String
    var icon: String? = nil
    var active: Bool = false
    var checked: Bool = false
    var destructive: Bool = false
    var trailingText: String? = nil
    let action: () -> Void

    var body: some View {
        Button {
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            action()
        } label: {
            HStack(spacing: 12) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 22)
                }

                Text(title)
                    .font(.system(size: 15.5, weight: (active || checked) ? .semibold : .regular))
                    .lineLimit(1)

                Spacer(minLength: 8)

                if let trailingText {
                    Text(trailingText)
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LoopPalette.accent)
                }
            }
            .foregroundStyle(destructive ? LoopPalette.error : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(active ? Color.primary.opacity(0.08) : Color.clear)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.97))
    }
}
