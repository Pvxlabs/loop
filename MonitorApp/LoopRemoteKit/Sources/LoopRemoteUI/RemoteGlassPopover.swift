import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Native iOS 26 / 27 interruptible spring presets aligned with Apple HIG Motion:
/// short, responsive, zero-lag transitions that never block consecutive touches.
enum RemoteMotion {
    static let snappy: Animation = .snappy(duration: 0.24, extraBounce: 0.04)
    static let smooth: Animation = .smooth(duration: 0.28, extraBounce: 0.02)
    static let rowAction: Animation = .snappy(duration: 0.26, extraBounce: 0.0)
}

/// Lightweight native haptic helpers for explicit actions where SwiftUI system
/// controls do not already emit built-in feedback.
enum RemoteHaptics {
    @MainActor
    static func lightImpact() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    @MainActor
    static func mediumImpact() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    @MainActor
    static func success() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    @MainActor
    static func warning() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        #endif
    }

    @MainActor
    static func error() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        #endif
    }
}

/// Quiet semantic surfaces for the **content layer** (cards, code blocks, telemetry tiles).
/// Per Apple's iOS 26/27 Liquid Glass HIG: never put Liquid Glass on scrollable content cards
/// or list rows — reserve Liquid Glass strictly for floating navigation, toolbars, tab bars,
/// and bottom input bars.
enum RemoteSemanticSurface {
    static var canvas: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    static var groupedCanvas: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    static var elevatedCard: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        LoopPalette.surface
        #endif
    }

    static var subtleFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemFill)
        #else
        Color.primary.opacity(0.05)
        #endif
    }
}
