import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Shared fluid spring curves for `LoopRemote` — gives popovers, dock tab
/// transitions, swipe rows, and button presses lively, tactile elasticity.
enum RemoteMotion {
    /// Elastic spring for floating glass popovers & drawers.
    static let popover: Animation = .spring(response: 0.36, dampingFraction: 0.74, blendDuration: 0.10)
    /// Playful, responsive spring for Dock tab & filter pill sliding.
    static let switchTab: Animation = .spring(response: 0.38, dampingFraction: 0.72, blendDuration: 0.08)
    /// Tactile spring for Inbox swipe snap-back, armed color shifts, and row removal.
    static let rowAction: Animation = .spring(response: 0.34, dampingFraction: 0.76, blendDuration: 0.08)
    /// Quick bounce-back on button press/release.
    static let press: Animation = .spring(response: 0.24, dampingFraction: 0.62)
}

/// Subtle elastic press scale feedback for glass pills, dock tabs, and action buttons.
struct RemoteBouncyButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.93

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(RemoteMotion.press, value: configuration.isPressed)
    }
}

/// Reusable translucent Liquid Glass surface with top-left specular rim highlight
/// and layered soft ambient elevation.
struct RemoteLiquidGlassSurface<S: InsettableShape>: View {
    let shape: S
    var tintOpacity: Double = 0.28
    var shadowRadius: CGFloat = 20
    var shadowY: CGFloat = 8

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        shape
            .fill(.ultraThinMaterial)
            .overlay(
                shape.fill(surfaceTint.opacity(colorScheme == .dark ? tintOpacity * 0.7 : tintOpacity))
            )
            .overlay(
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.14 : 0.42),
                            Color.white.opacity(colorScheme == .dark ? 0.02 : 0.06),
                            Color.clear,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.28 : 0.78),
                            Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08),
                            Color.white.opacity(colorScheme == .dark ? 0.14 : 0.38),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: shadowRadius, y: shadowY)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 3, y: 1)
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
                tintOpacity: 0.36,
                shadowRadius: 26,
                shadowY: 12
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
            .opacity(0.38)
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
