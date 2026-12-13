import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Unified 24pt-radius frosted-glass floating popover card used across every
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
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(surfaceFill.opacity(0.78))
                )
                .shadow(color: .black.opacity(0.12), radius: 24, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
        )
    }

    private var surfaceFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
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
            .opacity(0.45)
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
                    .fill(active ? Color.primary.opacity(0.07) : Color.clear)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
