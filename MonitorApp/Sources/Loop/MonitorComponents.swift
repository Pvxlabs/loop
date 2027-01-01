import AppKit
import SwiftUI

// Shared presentation components. Geometry, colour and typography come from the Figma
// "Components" and "Design Tokens" pages; every value resolves through `DS`.

// MARK: - Status glyph

/// Each status has a unique shape, so state never depends on colour alone.
struct StatusGlyphView: View {
    let glyph: StatusGlyph
    let color: Color
    var size: CGFloat = 12

    var body: some View {
        Group {
            switch glyph {
            case .spinner:
                LayerSpinner(color: color)
                    // Leave room for the centered stroke without changing glyph layout.
                    .frame(width: size + 4, height: size + 4)
                    .frame(width: size, height: size)
            case .circleMinus:
                ZStack {
                    Circle().fill(color)
                    Capsule().fill(.white).frame(width: size * 0.34, height: 1.5)
                }
            case .squareCross:
                Image(systemName: "xmark.square.fill").resizable().foregroundStyle(color)
            case .circleCheck:
                Image(systemName: "checkmark.circle.fill").resizable().foregroundStyle(color)
            case .slash:
                Image(systemName: "slash.circle").resizable().foregroundStyle(color)
            case .triangle:
                Image(systemName: "exclamationmark.triangle.fill").resizable().foregroundStyle(color)
            case .dashedRing:
                Image(systemName: "circle.dashed").resizable().foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct StatusIcon: View {
    let status: MonitorStatus
    var size: CGFloat = 12

    var body: some View {
        StatusGlyphView(glyph: status.glyph, color: status.color, size: size)
            .help(status.label)
            .accessibilityLabel(status.label)
    }
}

// MARK: - Status pill

struct StatusPill: View {
    let status: MonitorStatus
    var compact = false
    var label: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            StatusIcon(status: status, size: compact ? 10 : 12)
            Text(label ?? status.label)
                .interfaceFont(size: compact ? 11 : 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
        }
        .padding(.horizontal, compact ? 6 : 8)
        .frame(height: compact ? 18 : 22)
        .background(Capsule().fill(DS.Palette.surface))
        .overlay(Capsule().strokeBorder(DS.Palette.border, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Stage badge

/// The row's stage chip. Figma fixes its metrics at 16pt tall with 6pt horizontal
/// padding, the label set at 8pt mono and the chip hugging the text — no fixed width,
/// no leftover slack, and no fill: the panel already supplies the surface.
struct StageBadge: View {
    let stage: String
    var tone: Tone = .neutral

    enum Tone: Equatable { case neutral, warn, error }

    enum Metrics {
        static let height: CGFloat = 16
        static let horizontalPadding: CGFloat = 6
        static let textSize: CGFloat = 8
    }

    private var color: Color {
        switch tone {
        case .neutral: return DS.Palette.textSecondary
        case .warn: return DS.Palette.warning
        case .error: return DS.Palette.error
        }
    }

    /// Neutral chips take the shared hairline; warn/error keep their tone as a tint.
    private var border: Color {
        switch tone {
        case .neutral: return DS.Palette.border
        case .warn, .error: return color.opacity(0.35)
        }
    }

    var body: some View {
        Text(stage)
            .font(DS.Font.mono(Metrics.textSize))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, Metrics.horizontalPadding)
            .frame(height: Metrics.height)
            .overlay(RoundedRectangle(cornerRadius: DS.Metric.controlRadius)
                .strokeBorder(border, lineWidth: 1))
    }
}

/// A discovered CLI session was started manually, outside managed execution.
/// The tag is intentionally quieter than a status pill: it explains provenance,
/// not outcome, and stays visible in both rows and the detail header.
struct ExternalSessionBadge: View {
    var body: some View {
        Text("External")
            .font(DS.Font.mono(8))
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .overlay(RoundedRectangle(cornerRadius: DS.Metric.controlRadius)
                .strokeBorder(DS.Palette.border, lineWidth: 1))
            .help("External CLI session discovered outside managed execution")
            .accessibilityLabel("External CLI session")
    }
}

extension StageBadge.Tone {
    /// Row status → chip tone. One shared mapping for every list, so no screen invents its
    /// own colour rule for a stage chip.
    static func forStatus(_ status: MonitorStatus) -> StageBadge.Tone {
        switch status {
        case .blocked: return .warn
        case .failed: return .error
        default: return .neutral
        }
    }
}

// MARK: - Runtime status

/// Environment and connection merged into the one `RuntimeStatus` semantic
/// (Figma component `RuntimeStatus`), docked at the window's bottom-right.
///
/// Finalized design: **transparent**. There is no card, no fill, no stroke and no
/// capsule — only the status dot and the two labels. The element is informational and
/// read-only, so it must never grow a container layer or an action affordance.
struct RuntimeStatus: View {
    let state: RuntimeStatusState
    var environment: String? = nil
    private var source: String { environment ?? state.environment }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.color)
                .frame(width: 7, height: 7)
            Text(source)
                .font(DS.Font.mono(10, weight: .bold))
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            Text("·")
                .interfaceFont(size: 11, weight: .medium)
                .foregroundStyle(DS.Palette.textTertiary)
            Text(state.connection)
                .interfaceFont(size: 11.5, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(source), \(state.connection)")
        .help("Runtime status — \(source) \(state.connection.lowercased()). Read-only.")
    }
}

// MARK: - Small controls

struct Kbd: View {
    let text: String

    var body: some View {
        Text(text)
            .interfaceFont(size: 10)
            .foregroundStyle(DS.Palette.textTertiary)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))
    }
}

struct CopyButton: View {
    let text: String
    var label: String = "Copy"

    @State private var copied = false

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10))
                Text(copied ? "Copied" : label)
                    .font(DS.Font.meta)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy \(label.lowercased())")
    }
}

/// Opens the observed task's tmux session in Terminal.app on this Mac.
/// It is a client-side shortcut only; the Observer surface remains read-only.
struct OpenTmuxButton: View {
    let task: ObservedTask

    var body: some View {
        Button {
            TmuxSessionAccess.open(task)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(.system(size: 10))
                Text("Open tmux")
                    .font(DS.Font.meta)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this tmux session in Terminal on this Mac")
        .accessibilityLabel("Open tmux session")
    }
}

// MARK: - Section label

struct SectionLabel: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack {
            Text(title)
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(DS.Font.micro)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
    }
}

/// Compact label/value grid used by the inspector overview.
struct MetadataGrid: View {
    struct Row {
        let label: String
        let value: String?
        let mono: Bool
        var copyable = false
    }

    let rows: [Row]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                GridRow {
                    Text(row.label)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textTertiary)
                    if let value = row.value {
                        Group {
                            if row.copyable {
                                CopyableMetadataValue(label: row.label, value: value)
                                    .id(value)
                            } else {
                                Text(value)
                                    .textSelection(.enabled)
                            }
                        }
                            .font(row.mono ? DS.Font.mono(12) : DS.Font.body)
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.copyable ? "Click to copy\n\(value)" : value)
                    } else {
                        Text("—")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
            }
        }
    }
}
