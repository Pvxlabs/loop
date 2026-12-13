import Charts
import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Short Runtime Title Helper (matches macOS ManagedJobsPanelView.compactRuntimeTitle)

enum RemoteRuntimeTitleHelper {
    static func compactTitle(from raw: String, limit: Int = 26) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("[") || s.hasPrefix("【") {
            if s.hasPrefix("["), let end = s.firstIndex(of: "]") {
                s = String(s[s.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("【"), let end = s.firstIndex(of: "】") {
                s = String(s[s.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        if let firstLine = s.components(separatedBy: .newlines).first {
            s = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard s.count > limit else { return s.isEmpty ? "Task" : s }
        return String(s.prefix(limit - 1)) + "…"
    }
}

// MARK: - Inline RUNTIME Summary Strip (Quiet Semantic Content Surface)

/// Compact inline RUNTIME summary card modeled on Loop macOS `ManagedJobsPanelView`,
/// expanding smoothly inline into the 3-card CPU / 内存 / 磁盘 IO telemetry strip without
/// stacking Liquid Glass onto content cards.
struct RemoteRuntimeBarView: View {
    let task: ObservedTask
    @Binding var isExpanded: Bool

    private var visibleJobs: [ManagedJob] {
        task.jobs.filter(\.shouldDisplayInPanel)
    }

    private var experimentJobs: [ManagedJob] {
        visibleJobs.filter(\.isExperiment)
    }

    private var opsJobs: [ManagedJob] {
        visibleJobs.filter { !$0.isExperiment }
    }

    private var primaryJob: ManagedJob? {
        experimentJobs.first(where: \.isActive)
            ?? experimentJobs.first
            ?? opsJobs.first(where: \.isActive)
            ?? opsJobs.first
    }

    private var shortTitle: String {
        if let job = primaryJob {
            return RemoteRuntimeTitleHelper.compactTitle(from: job.name, limit: 24)
        }
        return RemoteRuntimeTitleHelper.compactTitle(from: task.remoteDisplayTitle, limit: 24)
    }

    private var elapsedLabel: String {
        if let text = primaryJob?.elapsedText {
            return text
        }
        if let sec = task.elapsedSeconds, sec > 0 {
            return ManagedJob.formatElapsed(sec)
        }
        return RelativeTime.ago(since: task.remoteUpdatedDate)
    }

    var body: some View {
        Button {
            RemoteHaptics.lightImpact()
            withAnimation(RemoteMotion.snappy) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                LinearStatusGlyph(status: task.remoteStatus, size: 14)

                if !experimentJobs.isEmpty {
                    Text("EXP")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(LoopPalette.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(LoopPalette.accent.opacity(0.12)))
                }

                Text(shortTitle)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text(elapsedLabel)
                    .font(.caption.weight(.medium).monospaced().monospacedDigit())
                    .foregroundStyle(.secondary)

                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RemoteSemanticSurface.elevatedCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Expanded RUNTIME Telemetry Card & Native Sheet

struct RemoteRuntimeTelemetrySheet: View {
    @Environment(\.dismiss) private var dismiss
    let task: ObservedTask

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    RemoteRuntimeDrawerView(task: task, alwaysShowOps: true)
                }
                .padding(18)
            }
            .background(RemoteSemanticSurface.groupedCanvas.ignoresSafeArea())
            .navigationTitle("Runtime Telemetry")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        dismiss()
                    }
                }
            }
        }
    }
}

struct RemoteRuntimeDrawerView: View {
    let task: ObservedTask
    var alwaysShowOps: Bool = false
    @State private var showOps = false

    private var visibleJobs: [ManagedJob] {
        task.jobs.filter(\.shouldDisplayInPanel)
    }

    private var opsJobs: [ManagedJob] {
        visibleJobs.filter { !$0.isExperiment }
    }

    private var telemetryJob: ManagedJob? {
        visibleJobs.first(where: \.isActive) ?? visibleJobs.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("RUNTIME")
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(.secondary)
                    .tracking(0.6)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(task.normalizedNodeID)
                    .font(.caption.weight(.medium).monospaced())
                    .foregroundStyle(.primary)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(ProviderDisplay.name(for: task.routing.provider.identifier ?? task.routing.surface.identifier))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                if !opsJobs.isEmpty && !alwaysShowOps {
                    Button {
                        withAnimation(RemoteMotion.snappy) {
                            showOps.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Ops · \(opsJobs.count)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                            Image(systemName: showOps ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(showOps ? LoopPalette.accent : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }
            }

            // 3-Card Host Compute Telemetry Strip (CPU / 内存 / 磁盘 IO)
            HStack(spacing: 8) {
                telemetryCard(
                    title: "CPU",
                    value: telemetryJob?.cpuText ?? (task.remoteStatus.isLive ? "Active" : "Idle"),
                    detail: telemetryJob?.workersText ?? task.normalizedNodeID,
                    accent: LoopPalette.accent
                )
                telemetryCard(
                    title: "内存",
                    value: telemetryJob?.rssText ?? "—",
                    detail: telemetryJob?.pid.map { "PID \($0)" } ?? "RSS",
                    accent: LoopPalette.success
                )
                telemetryCard(
                    title: "磁盘 IO",
                    value: telemetryJob?.diskIoText ?? "—",
                    detail: telemetryJob?.diskIoBreakdownText ?? "NVMe",
                    accent: LoopPalette.warning
                )
            }

            if (showOps || alwaysShowOps) && !opsJobs.isEmpty {
                VStack(spacing: 8) {
                    ForEach(opsJobs) { job in
                        RemoteManagedJobCardView(job: job)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(RemoteSemanticSurface.elevatedCard)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }

    private func telemetryCard(title: String, value: String, detail: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle()
                    .fill(accent.opacity(0.8))
                    .frame(width: 5, height: 5)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.bold).monospaced().monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(detail)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(RemoteSemanticSurface.subtleFill)
        )
    }
}

// MARK: - Loop macOS-Style Inline `loop-exp` Experiment Card

struct RemoteExperimentCardView: View {
    let experiments: [ManagedJob]
    @State private var selectedRef: String?
    @State private var sortLatency: String?
    @State private var showLogTail = false

    private var selected: ManagedJob? {
        if let ref = selectedRef, let match = experiments.first(where: { $0.jobRef == ref }) {
            return match
        }
        return experiments.first(where: \.isActive) ?? experiments.first
    }

    var body: some View {
        if let exp = selected {
            VStack(alignment: .leading, spacing: 14) {
                // Header: EXP badge + name + advisory gate + elapsed
                HStack(alignment: .center, spacing: 8) {
                    statusDot(exp.status)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("LOOP-EXP")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(LoopPalette.accent)
                            if let sha = exp.fingerprint?.shortSha {
                                Text(sha)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Text(exp.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 6)

                    VStack(alignment: .trailing, spacing: 4) {
                        if let gate = exp.advisoryGate {
                            gateBadge(gate)
                        }
                        if let elapsed = exp.elapsedText {
                            Text(elapsed)
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Multi-experiment switcher pills
                if experiments.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(experiments) { item in
                                let active = item.jobRef == exp.jobRef
                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        selectedRef = item.jobRef
                                    }
                                } label: {
                                    Text(RemoteRuntimeTitleHelper.compactTitle(from: item.name, limit: 18))
                                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? Color.primary : Color.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(active ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Time-weighted progress bar when active
                if exp.isActive, let fraction = exp.timeWeightedProgressFraction {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(exp.progressText ?? "Running")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let eta = exp.etaText {
                                Text(eta)
                                    .font(.system(size: 11.5, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(LoopPalette.accent)
                            }
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(LoopPalette.accent)
                                    .frame(width: max(6, geo.size.width * CGFloat(fraction)))
                            }
                        }
                        .frame(height: 5)
                    }
                }

                // Hero KPI Grid (2 columns on iPhone)
                if !exp.heroKPIs.isEmpty {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 8
                    ) {
                        ForEach(exp.heroKPIs) { kpi in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(kpi.label)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(kpi.value)
                                    .font(.system(size: 16, weight: .bold, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(kpiColor(kpi.polarity))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                if let detail = kpi.detail {
                                    Text(detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.primary.opacity(0.035))
                            )
                        }
                    }
                }

                // ARM × LATENCY MATRIX (horizontally scrollable)
                if let matrix = exp.armLatencyMatrix {
                    armMatrixSection(matrix)
                } else if !exp.progressLanes.isEmpty {
                    parallelLanesSection(exp.progressLanes)
                }

                // Equity Curve (Swift Charts) + Anomalies
                if exp.equityCurve.count >= 2 {
                    equityCurveSection(exp.equityCurve, anomalies: exp.anomalies)
                } else if !exp.anomalies.isEmpty {
                    anomalyStrip(exp.anomalies)
                }

                // Artifacts + Collapsible Log Tail
                if !exp.expectedArtifacts.isEmpty || !exp.logTail.isEmpty {
                    footerArtifactsAndLogs(exp)
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
        }
    }

    private func armMatrixSection(_ matrix: ManagedJobArmMatrix) -> some View {
        let activeSortLatency = sortLatency ?? matrix.latencies.last
        let sortedRows: [ManagedJobArmMatrixRow] = matrix.rows.sorted { lhs, rhs in
            if let lat = activeSortLatency {
                let lVal = lhs.cellsByLatency[lat].flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_bp", "pnl_bp"]) } ?? -.infinity
                let rVal = rhs.cellsByLatency[lat].flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_bp", "pnl_bp"]) } ?? -.infinity
                if lVal != rVal { return lVal > rVal }
            }
            return lhs.armName < rhs.armName
        }

        return VStack(alignment: .leading, spacing: 6) {
            Text("ARM × LATENCY MATRIX")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .tracking(0.4)

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Header
                    HStack(spacing: 0) {
                        Text("ARM")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 122, alignment: .leading)
                            .padding(.horizontal, 8)

                        ForEach(matrix.latencies, id: \.self) { lat in
                            Button {
                                withAnimation(.snappy(duration: 0.18)) {
                                    sortLatency = lat
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text("@\(lat)")
                                    if activeSortLatency == lat {
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 8.5, weight: .bold))
                                    }
                                }
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(activeSortLatency == lat ? LoopPalette.accent : Color.secondary)
                                .frame(width: 86, alignment: .trailing)
                                .padding(.horizontal, 6)
                            }
                            .buttonStyle(.plain)
                        }

                        Text("FILLS")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .trailing)
                            .padding(.horizontal, 6)

                        Text("GATE")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .center)
                            .padding(.horizontal, 6)
                    }
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.045))

                    Divider().opacity(0.4)

                    ForEach(sortedRows) { row in
                        HStack(spacing: 0) {
                            HStack(spacing: 5) {
                                Text(row.armName)
                                    .font(.system(size: 12, weight: row.isBest ? .semibold : .medium, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if row.isBest {
                                    Text("BEST")
                                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(LoopPalette.success)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(LoopPalette.success.opacity(0.14)))
                                }
                            }
                            .frame(width: 122, alignment: .leading)
                            .padding(.horizontal, 8)

                            ForEach(matrix.latencies, id: \.self) { lat in
                                let lane = row.cellsByLatency[lat]
                                let bp = lane.flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_bp", "pnl_bp"]) }
                                let usd = lane.flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_usd", "pnl_usd"]) }
                                VStack(alignment: .trailing, spacing: 1) {
                                    if let bp {
                                        Text(String(format: "%+.2f bp", bp))
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                                            .foregroundStyle(bp > 0 ? LoopPalette.success : (bp < 0 ? LoopPalette.error : Color.primary))
                                    } else {
                                        Text("—")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    if let usd {
                                        Text(usd >= 0 ? String(format: "+$%.0f", usd) : String(format: "-$%.0f", abs(usd)))
                                            .font(.system(size: 10, design: .monospaced).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 86, alignment: .trailing)
                                .padding(.horizontal, 6)
                            }

                            Text(row.fills.map { "\($0)" } ?? "—")
                                .font(.system(size: 11.5, design: .monospaced).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .trailing)
                                .padding(.horizontal, 6)

                            Group {
                                if let gate = row.advisoryGate {
                                    gateBadge(gate, compact: true)
                                } else {
                                    Text("—")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(width: 64, alignment: .center)
                            .padding(.horizontal, 6)
                        }
                        .padding(.vertical, 7)
                        .background(row.isBest ? LoopPalette.success.opacity(0.05) : Color.clear)

                        Divider().opacity(0.25)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )
        }
    }

    private func parallelLanesSection(_ lanes: [ManagedJobLane]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PARALLEL LANES")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .tracking(0.4)

            VStack(spacing: 6) {
                ForEach(lanes.prefix(6)) { lane in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(laneColor(lane.state))
                                .frame(width: 6, height: 6)
                            Text(lane.label)
                                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            if let progressText = lane.progressText {
                                Text(progressText)
                                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let fraction = lane.fraction {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.07))
                                    Capsule()
                                        .fill(laneColor(lane.state))
                                        .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.primary.opacity(0.03))
                    )
                }
            }
        }
    }

    private func equityCurveSection(_ points: [Double], anomalies: [ManagedJobAnomaly]) -> some View {
        let isPositive = (points.last ?? 0) >= (points.first ?? 0)
        let strokeColor = isPositive ? LoopPalette.success : LoopPalette.error
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("EQUITY CURVE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                if let last = points.last {
                    Text(String(format: "%+.2f bp", last))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(strokeColor)
                }
            }

            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { idx, val in
                    AreaMark(x: .value("Step", idx), y: .value("PnL", val))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [strokeColor.opacity(0.22), strokeColor.opacity(0.01)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    LineMark(x: .value("Step", idx), y: .value("PnL", val))
                        .foregroundStyle(strokeColor)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 76)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.025))
            )

            if !anomalies.isEmpty {
                anomalyStrip(anomalies)
            }
        }
    }

    private func anomalyStrip(_ anomalies: [ManagedJobAnomaly]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(anomalies) { item in
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text(item.label)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(LoopPalette.warning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(LoopPalette.warning.opacity(0.12)))
                }
            }
        }
    }

    private func footerArtifactsAndLogs(_ exp: ManagedJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !exp.expectedArtifacts.isEmpty {
                    let okCount = exp.expectedArtifacts.filter(\.ok).count
                    Label("\(okCount)/\(exp.expectedArtifacts.count) artifacts", systemImage: "doc.zipper")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !exp.logTail.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            showLogTail.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showLogTail ? "Hide Log" : "Log Tail")
                            Image(systemName: showLogTail ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(LoopPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if showLogTail && !exp.logTail.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(exp.logPreviewLines(maxLines: 8).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .padding(10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
    }

    private func gateBadge(_ gate: ManagedJobAdvisoryGate, compact: Bool = false) -> some View {
        let color: Color = {
            switch gate.status {
            case "PASS": return LoopPalette.success
            case "MARGINAL": return LoopPalette.warning
            default: return LoopPalette.error
            }
        }()
        return Text(compact ? gate.status : gate.summary)
            .font(.system(size: compact ? 9.5 : 10.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, compact ? 6 : 8)
            .padding(.vertical, compact ? 2.5 : 3)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private func statusDot(_ status: ManagedJobStatus) -> some View {
        let color: Color = {
            switch status {
            case .running, .starting: return LoopPalette.accent
            case .completed: return LoopPalette.success
            case .failed: return LoopPalette.error
            case .cancelled, .unknown: return LoopPalette.unknown
            }
        }()
        return Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private func kpiColor(_ polarity: ManagedJobKPIPolarity) -> Color {
        switch polarity {
        case .positive: return LoopPalette.success
        case .negative: return LoopPalette.error
        case .neutral: return Color.primary
        }
    }

    private func laneColor(_ state: ManagedJobLaneState) -> Color {
        switch state {
        case .running: return LoopPalette.accent
        case .done: return LoopPalette.success
        case .failed: return LoopPalette.error
        case .queued, .cancelled, .idle: return Color.secondary.opacity(0.5)
        }
    }

    private var cardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground).opacity(0.55)
        #else
        LoopPalette.surface
        #endif
    }
}

// MARK: - Loop macOS-Style `loop-job` Card

struct RemoteManagedJobCardView: View {
    let job: ManagedJob
    @State private var showLogs = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)

                Text("LOOP-JOB")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text(job.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer()

                if let elapsed = job.elapsedText {
                    Text(elapsed)
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                metaTag(job.status.label, color: statusColor)
                if let cpu = job.cpuText { metaTag("CPU \(cpu)", color: .secondary) }
                if let rss = job.rssText { metaTag(rss, color: .secondary) }
                if let exit = job.exitCode {
                    metaTag("exit \(exit)", color: exit == 0 ? LoopPalette.success : LoopPalette.error)
                }
                Spacer()
                if !job.logTail.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { showLogs.toggle() }
                    } label: {
                        Text(showLogs ? "Hide" : "Logs")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(LoopPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let fraction = job.progressFraction, job.isActive {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(LoopPalette.accent)
                            .frame(width: max(5, geo.size.width * CGFloat(fraction)))
                    }
                }
                .frame(height: 4)
            }

            if showLogs && !job.logTail.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(job.logPreviewLines(maxLines: 6).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .padding(8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        )
    }

    private func metaTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
    }

    private var statusColor: Color {
        switch job.status {
        case .running, .starting: return LoopPalette.accent
        case .completed: return LoopPalette.success
        case .failed: return LoopPalette.error
        case .cancelled, .unknown: return LoopPalette.unknown
        }
    }
}
