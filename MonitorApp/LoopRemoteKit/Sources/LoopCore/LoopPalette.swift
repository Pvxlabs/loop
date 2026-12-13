import SwiftUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Cross-platform Linear-grade color palette shared between macOS `Loop` and iOS `LoopRemote`.
/// Values match `DesignTokens.swift` (`LOOP Monitor UI/UX Redesign`) hex-for-hex.
public enum LoopPalette {
    public static let surface = dynamic(0xFCFCFC, 0x0F1011)
    public static let canvas = dynamic(0xF4F4F5, 0x08090A)
    public static let surfaceSecondary = dynamic(0xF4F4F5, 0x17181A)
    public static let border = dynamic(0xE4E4E7, 0x23252A)
    public static let divider = dynamic(0xEFEFF1, 0x1B1C1F)
    public static let textPrimary = dynamic(0x1B1B1F, 0xF7F8F8)
    public static let textBody = dynamic(0x42454E, 0xABB0BA)
    public static let textBodyStrong = dynamic(0x22242A, 0xD5D9E1)
    public static let codeLogText = dynamic(0x6E727D, 0x7E848F)
    public static let textSecondary = dynamic(0x62626B, 0x8A8F98)
    public static let textTertiary = dynamic(0x8F8F98, 0x62666D)
    public static let selection = dynamic(0xECECEF, 0x1C1D21)
    public static let accent = dynamic(0x5E6AD2, 0x7C84E8)

    public static let running = dynamic(0x5E6AD2, 0x7C84E8)
    public static let success = dynamic(0x3D9A64, 0x4CB782)
    public static let warning = dynamic(0xD27B1E, 0xF2994A)
    public static let error = dynamic(0xD4483E, 0xEB5757)
    public static let stale = dynamic(0xB8962A, 0xD8B443)
    public static let unknown = dynamic(0x9A9AA3, 0x6B6F76)

    public static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(srgbHex: isDark ? dark : light)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
        #else
        return Color(
            red: Double((dark >> 16) & 0xFF) / 255,
            green: Double((dark >> 8) & 0xFF) / 255,
            blue: Double(dark & 0xFF) / 255
        )
        #endif
    }
}

#if os(macOS)
private extension NSColor {
    convenience init(srgbHex hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
#endif

/// Cross-platform execution status for `LoopRemote` rows and detail headers.
public enum RemoteTaskStatus: String, CaseIterable, Sendable, Equatable {
    case waitingInput
    case running
    case blocked
    case failed
    case completed
    case cancelled
    case unknown

    public var label: String {
        switch self {
        case .waitingInput: return "Waiting Input"
        case .running: return "Running"
        case .blocked: return "Blocked"
        case .failed: return "Failed"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        case .unknown: return "Unknown"
        }
    }

    public var symbolName: String {
        switch self {
        case .waitingInput: return "exclamationmark.bubble.fill"
        case .running: return "circle.dotted.circle"
        case .blocked: return "minus.circle.fill"
        case .failed: return "xmark.square.fill"
        case .completed: return "checkmark.circle.fill"
        case .cancelled: return "nosign"
        case .unknown: return "circle.dashed"
        }
    }

    public var color: Color {
        switch self {
        case .waitingInput, .blocked: return LoopPalette.warning
        case .running: return LoopPalette.running
        case .failed: return LoopPalette.error
        case .completed: return LoopPalette.success
        case .cancelled, .unknown: return LoopPalette.unknown
        }
    }

    public var needsAttention: Bool {
        self == .waitingInput || self == .blocked || self == .failed
    }

    public var isLive: Bool {
        self == .waitingInput || self == .running
    }

    public var canArchive: Bool {
        !isLive
    }
}

public extension ObservedTask {
    /// True while this snapshot represents an actively running or waiting turn (mirrors macOS `isLiveTurn`).
    var isRemoteLiveTurn: Bool {
        if jobs.contains(where: \.isActive) && !["CANCELLED", "STOPPED", "CANCEL_REQUESTED", "CANCELLATION_PENDING"].contains(state) {
            return true
        }
        if stage == "IDLE" { return false }
        if ["COMPLETED", "IN_REVIEW", "FAILED", "CANCELLED", "STOPPED"].contains(state) {
            return false
        }
        let liveStates: Set<String> = [
            "RUNNING", "QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
            "TURN_STARTED", "FINALIZING", "WAITING_JOBS", "WAITING_INPUT"
        ]
        let liveStages: Set<String> = ["RUNNING", "QUEUED", "STARTING", "WAITING_JOBS", "WAITING_INPUT"]
        return liveStates.contains(state) || liveStages.contains(stage)
    }

    /// Canonical cross-platform status projection for iOS Remote views (aligned 1-to-1 with macOS `StatusSystem.swift`).
    var remoteStatus: RemoteTaskStatus {
        let terminalStates: Set<String> = ["COMPLETED", "IN_REVIEW", "FAILED", "CANCELLED", "STOPPED"]
        let isWaiting = (stage == "WAITING_INPUT" || state == "WAITING_INPUT" || pendingQuestion != nil)
            && !terminalStates.contains(state)
        if isWaiting { return .waitingInput }

        let hasLiveJobs = jobs.contains(where: \.isActive)
            && !["CANCELLED", "STOPPED", "CANCEL_REQUESTED", "CANCELLATION_PENDING"].contains(state)
        if hasLiveJobs { return .running }
        if stage == "IDLE" && state == "RUNNING" { return .completed }

        let blockedStates: Set<String> = ["BLOCKED", "RECOVERY_REQUIRED", "TRANSPORT_UNCERTAIN"]
        if blockedStates.contains(state) || blockedStates.contains(executionState) {
            return .blocked
        }

        let queuedOrStarting = [
            "QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
            "TURN_STARTED", "FINALIZING", "WAITING_JOBS", "WAITING_INPUT"
        ].contains(state) || ["QUEUED", "STARTING", "WAITING_JOBS", "WAITING_INPUT"].contains(stage)
        let authoritativelyRunning = (state == "RUNNING" && stage != "FAILED") || queuedOrStarting || hasLiveJobs

        if state == "FAILED" || (!authoritativelyRunning && executionState == "FAILED") {
            return .failed
        }
        if retryRequired && !terminalStates.contains(state) {
            return .blocked
        }

        if ["COMPLETED", "IN_REVIEW"].contains(state) { return .completed }
        if ["CANCELLED", "STOPPED"].contains(state) { return .cancelled }

        let liveStates: Set<String> = [
            "RUNNING", "QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
            "TURN_STARTED", "CODEX_RUNNING", "FINALIZING", "WAITING_JOBS",
            "CANCEL_REQUESTED", "CANCELLATION_PENDING"
        ]
        let liveStages: Set<String> = ["RUNNING", "QUEUED", "STARTING", "WAITING_JOBS"]
        if liveStates.contains(state) || liveStages.contains(stage) || codexRunning { return .running }
        return .unknown
    }

    /// True when this task can be archived (matches macOS `MonitorStore.canArchive`).
    var canRemoteArchive: Bool {
        remoteStatus.canArchive || (remoteStatus == .running && stage == "IDLE")
    }

    /// Human-readable live activity label that never leaks raw `"Tool result"` / `"Tool ·"` headers.
    var cleanLiveActivityLabel: String? {
        let raw = currentActivity.label
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let firstLine = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? raw
        let lower = firstLine.lowercased()
        if lower.hasPrefix("tool result") || lower.hasPrefix("tool output") {
            return remoteStatus.isLive ? "Analyzing tool output…" : nil
        }
        if lower.hasPrefix("tool error") {
            return "Handling tool error…"
        }
        if lower.hasPrefix("tool ·") || lower.hasPrefix("tool:") {
            let tool = firstLine.components(separatedBy: CharacterSet(charactersIn: "·:")).dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            let leaf = tool.components(separatedBy: "__").last ?? tool
            return leaf.isEmpty ? "Running tool…" : "Running \(leaf)…"
        }
        if lower == "thinking" || lower.hasPrefix("thinking") {
            return remoteStatus.isLive ? "Thinking…" : nil
        }
        if lower.hasPrefix("prompt injected") || lower.hasPrefix("session ") || lower.hasPrefix("tmux ") {
            return remoteStatus.isLive ? "Starting execution…" : nil
        }
        return firstLine
    }

    /// Normalized short node identifier (`p620`, `imac`, `air`, etc.).
    var normalizedNodeID: String {
        let raw = (host ?? routing.host.identifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.contains("p620") { return "p620" }
        if raw.contains("imac") { return "imac" }
        if raw == "air" || raw.hasPrefix("air.") || raw.contains("macbook-air") { return "air" }
        return raw.isEmpty ? "unknown" : raw
    }

    var remoteDisplayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return taskRef
    }

    var remoteUpdatedDate: Date? {
        TimestampParser.date(from: timestamps.lastProgressAt ?? timestamps.updatedAt ?? timestamps.startedAt ?? timestamps.createdAt)
    }

    /// Resolves either an explicit backend `pendingQuestion` or falls back to `StructuredOptionParser`
    /// on the latest summary when waiting for confirmation.
    var effectivePendingQuestion: PendingQuestion? {
        if let pendingQuestion, !pendingQuestion.effectiveQuestions.isEmpty {
            return pendingQuestion
        }
        if let summary = finalResult?.summary, !summary.isEmpty {
            return StructuredOptionParser.parse(summary)
        }
        return nil
    }
}
