import AppKit
import SwiftUI

/// Rolling Strategy & Foundation-Model Flywheel Console (V3 Pure-Rust Control Plane).
///
/// Embodies the 7–9 day production loop (3–5d Live Attribution → 2d Base Training →
/// 2d Execution Physics & Blind OOS Gate → 0444 Ratchet Promotion / V2 Tombstone Rotation)
/// with a top persistent collapsible bar for the daily 7-stage DataPrep heartbeat.
struct FlywheelDashboardView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var flywheel = FlywheelStore.shared

    @State private var copiedText: String?
    @State private var confirmStopColab = false

    // Cycle Drafts (synced from active_cycle)
    @State private var draftSyncedCycleKey: String = ""
    @State private var bottleneckDraft: String = ""
    @State private var trainDatesDraft: Set<String> = []
    @State private var blindDateDraft: String = ""
    @State private var trainingModeDraft: FlywheelTrainingMode = .warmBackbone
    @State private var candidateRunDraft: String = ""
    @State private var execNoteDraft: String = ""
    @State private var promotedAnchorDraft: String = ""
    @State private var promoteNoteDraft: String = ""
    @State private var falsifyReasonDraft: String = ""

    // Experiment Ledger & Cruise UI State
    @State private var expandedExpRef: String?
    @State private var selectedExpTagFilter: String?
    @State private var selectedCompareRefs: [String] = []
    @State private var showCruiseDrawer: Bool = false

    // Routine DataPrep Trigger & Schedule Draft State (P620 20-core default)
    @State private var prepUseCustomDate = false
    @State private var prepCustomDateUTC = ""
    @State private var prepDatasetIDOverride = ""
    @State private var prepSymbolsText = ""
    @State private var prepIncludeParquet = true
    @State private var prepIncludeTape = true
    @State private var prepThreads = 20

    @State private var schedEnabled = false
    @State private var schedUTCTime = "00:35"
    @State private var schedIncludeParquet = true
    @State private var schedIncludeTape = true
    @State private var schedSymbolsText = ""
    @State private var schedInitialized = false

    private var p620Alias: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    private var pendingCruiseProposals: [CruiseProposal] {
        store.cruiseProposals.filter { $0.status.lowercased() == "pending" }
    }

    private var linkedCycleTasks: [ObservedTask] {
        let refs = Set(flywheel.cycleSnapshot?.activeCycle.linkedTaskRefs ?? [])
        if !refs.isEmpty {
            let matched = store.allTasks.filter { refs.contains($0.taskRef) }
            if !matched.isEmpty { return Array(matched.prefix(10)) }
        }
        return store.allTasks
            .filter { task in
                let p = task.projectText.lowercased()
                return p.contains("orion") || p.contains("microfm") || p.contains("replay")
            }
            .prefix(8)
            .map { $0 }
    }

    private var sortedDraftTrainDates: [String] {
        trainDatesDraft.sorted()
    }

    private var splitIsDisjoint: Bool {
        FlywheelStore.validateDisjointSplit(
            trainDates: sortedDraftTrainDates,
            blindOOSDate: blindDateDraft
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            Divider().overlay(DS.Palette.divider)

            if let banner = flywheel.actionBanner {
                actionBannerStrip(banner)
                Divider().overlay(DS.Palette.divider)
            }

            routineDataPrepCollapsibleBar

            Divider().overlay(DS.Palette.divider)

            flywheelStageRail

            Divider().overlay(DS.Palette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let err = flywheel.cycleError {
                        cycleErrorBanner(err)
                    }

                    switch flywheel.activeStage {
                    case .liveMonitor:
                        stage01LiveMonitorView
                    case .baseTraining:
                        stage02BaseTrainingView
                    case .execGate:
                        stage03ExecGateView
                    case .ratchetDecision:
                        stage04RatchetDecisionView
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 30)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            flywheel.startPolling(sshAlias: p620Alias)
            Task { await store.refreshCruise() }
            syncScheduleDraftIfNeeded(flywheel.dataPrep?.dailySchedule)
            syncCycleDraftsIfNeeded(flywheel.cycleSnapshot)
        }
        .onDisappear {
            flywheel.stopPolling()
        }
        .onChange(of: flywheel.dataPrep?.dailySchedule) { _, newSchedule in
            syncScheduleDraftIfNeeded(newSchedule)
        }
        .onChange(of: flywheel.cycleSnapshot) { _, newSnap in
            syncCycleDraftsIfNeeded(newSnap)
        }
        .alert("释放 Colab GPU 运行时？", isPresented: $confirmStopColab) {
            Button("立即释放", role: .destructive) {
                Task { await flywheel.stopColabRuntimes(sshAlias: p620Alias) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(p620Alias) 执行 colab stop --all，终止所有活跃云端 GPU 会话。")
        }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)

            strategySwitcher

            activeCycleMetaPill

            goldenAnchorTopPill

            Spacer(minLength: 8)

            if let copiedText {
                Text("已复制 \(copiedText)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.success)
            }

            colabSentinelPill

            headerActionButton(
                title: "刷新",
                icon: "arrow.clockwise",
                spinning: flywheel.isLoadingCycle || flywheel.isLoadingDataPrep || flywheel.isLoadingExperiments || flywheel.isProbingColab
            ) {
                Task {
                    async let a: Void = flywheel.refreshCycleState(sshAlias: p620Alias)
                    async let b: Void = flywheel.refreshDataPrep(sshAlias: p620Alias)
                    async let c: Void = flywheel.refreshStrategyExperiments(sshAlias: p620Alias)
                    async let d: Void = flywheel.probeColab(sshAlias: p620Alias)
                    async let e: Void = store.refreshCruise()
                    _ = await (a, b, c, d, e)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private var strategySwitcher: some View {
        HStack(spacing: 2) {
            ForEach(flywheel.fallbackStrategies) { slot in
                let selected = flywheel.selectedStrategyID == slot.strategyID
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        flywheel.selectStrategy(slot.strategyID, sshAlias: p620Alias)
                    }
                } label: {
                    Text(slot.displayName)
                        .font(DS.Font.mono(10, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(selected ? DS.Palette.surface : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6.5, style: .continuous).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var activeCycleMetaPill: some View {
        let cycleNum = flywheel.cycleSnapshot?.activeCycle.cycleNumber ?? 1
        let coreLabel = flywheel.currentStrategySlot.coreLabel
        let running = flywheel.cycleSnapshot?.liveTelemetry.activeDeployment?.running == true
        let dotColor: Color = running ? DS.Palette.success : DS.Palette.accent

        return HStack(spacing: 5) {
            Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
            Text(String(format: "CYCLE #%02d · %@", cycleNum, coreLabel))
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private var goldenAnchorTopPill: some View {
        if let anchor = flywheel.cycleSnapshot?.goldenAnchor {
            let locked = anchor.immutable0444 && anchor.coldVaultPresent
            let color: Color = locked ? DS.Palette.success : DS.Palette.warning
            Button {
                copyValue(anchor.archiveID, label: "黄金锚点 ID")
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: anchor.immutable0444 ? "lock.shield.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(color)
                    Text(anchor.archiveID)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                    Text(anchor.immutable0444 ? "0444" : "RW")
                        .font(DS.Font.mono(8.5, weight: .bold))
                        .foregroundStyle(color)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("点击复制当前黄金锚点 ID（\(anchor.hotVaultDir)）")
        }
    }

    @ViewBuilder
    private var colabSentinelPill: some View {
        if let colab = flywheel.colabSentinel {
            let leaking = colab.isLeaking
            let dotColor: Color = leaking ? DS.Palette.warning : DS.Palette.success
            let cuText = colab.balanceCU.map { String(format: "%.1f CU", $0) } ?? "COLAB"
            let stateText = leaking ? "\(colab.activeAssignments ?? 1) GPU ACTIVE" : "IDLE"

            Button {
                if leaking {
                    confirmStopColab = true
                } else {
                    Task { await flywheel.probeColab(sshAlias: p620Alias) }
                }
            } label: {
                HStack(spacing: 5) {
                    Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                    Text("\(cuText) · \(stateText)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(leaking ? DS.Palette.warning : DS.Palette.textSecondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(leaking ? DS.Palette.warning.opacity(0.1) : DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(leaking ? DS.Palette.warning.opacity(0.45) : DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(leaking ? "点击释放所有活跃 Colab GPU 会话" : "点击刷新 Colab 计算单元余额")
        }
    }

    private func actionBannerStrip(_ banner: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(DS.Palette.accent).frame(width: 5.5, height: 5.5)
            Text(banner)
                .font(DS.Font.mono(10.5, weight: .medium))
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer()
            Button {
                flywheel.actionBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 7)
        .background(DS.Palette.accent.opacity(0.08))
    }

    // MARK: - Top Collapsible Routine DataPrep Heartbeat Bar

    private var routineDataPrepCollapsibleBar: some View {
        let dp = flywheel.dataPrep
        let activeRun = dp?.activeRun
        let isRunning = activeRun != nil || flywheel.isTriggeringDataPrep
        let coldText: String = {
            if let d = dp?.coldSync.latestUTCDate {
                if let h = dp?.coldSync.latestUTCHour { return "COLD \(d) \(h):00Z" }
                return "COLD \(d)"
            }
            return "COLD —"
        }()
        let timerText: String = {
            if let run = activeRun {
                return "RUNNING · \(run.currentStep ?? "stage") (\(formatDuration(Int(run.elapsedSecs))))"
            }
            if dp?.dailySchedule.timerActive == true {
                return "DAILY \(dp?.dailySchedule.utcTime ?? "00:35") UTC · ARMED"
            }
            return "TIMER PAUSED"
        }()
        let canonicalSummary: String = {
            if let ds = dp?.datasets.first(where: { $0.datasetID == "canonical" }) ?? dp?.datasets.first {
                let rows = ds.rows.map { formatCompactCount($0) } ?? "—"
                let size = ds.bytes.map { formatBytes($0) } ?? "—"
                return "\(ds.datasetID) · \(rows) rows · \(size)"
            }
            return "canonical"
        }()
        let sealedCount = dp?.datasets.filter(\.sealed).count ?? 0

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        flywheel.isDataPrepExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: flywheel.isDataPrepExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 11)

                        Text("ROUTINE DATAPREP")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(DS.Palette.textSecondary)

                        inlineMetaPill(
                            text: coldText,
                            dotColor: dp?.coldSync.timerEnabled == true ? DS.Palette.success : DS.Palette.textTertiary
                        )

                        inlineMetaPill(
                            text: timerText,
                            dotColor: activeRun != nil ? DS.Palette.running : (dp?.dailySchedule.timerActive == true ? DS.Palette.success : DS.Palette.textTertiary)
                        )

                        Text(canonicalSummary)
                            .font(DS.Font.mono(9.5))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)

                        if sealedCount > 0 {
                            statusBadge("SEALED", color: DS.Palette.success)
                        }

                        Spacer(minLength: 6)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        await flywheel.triggerDataPrepRun(
                            sshAlias: p620Alias,
                            dateUTC: "yesterday",
                            datasetID: nil,
                            symbols: [],
                            includeParquet: true,
                            includeTape: true,
                            threads: 20
                        )
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        Text(activeRun != nil ? "预处理中" : "一键预处理")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(isRunning ? DS.Palette.textSecondary : DS.Palette.accent)
                    .padding(.horizontal, 9)
                    .frame(height: 23)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.accent.opacity(isRunning ? 0.06 : 0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.accent.opacity(0.32), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(isRunning)
            }
            .padding(.horizontal, 24)
            .frame(height: 38)
            .background(DS.Palette.surfaceSecondary.opacity(0.32))

            if flywheel.isDataPrepExpanded {
                Divider().overlay(DS.Palette.divider)
                routineDataPrepExpandedWorkbench
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(DS.Palette.surfaceSecondary.opacity(0.18))
            }
        }
    }

    // MARK: - 4-Stage Rolling Cycle Rail

    private var flywheelStageRail: some View {
        HStack(spacing: 6) {
            ForEach(Array(FlywheelStage.allCases.enumerated()), id: \.element.id) { idx, stage in
                stageNodeCard(stage)
                if idx < FlywheelStage.allCases.count - 1 {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary.opacity(0.7))
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(DS.Palette.surface)
    }

    private func stageNodeCard(_ stage: FlywheelStage) -> some View {
        let selected = flywheel.activeStage == stage
        let isCycleCurrent = flywheel.cycleSnapshot?.activeCycle.parsedStage == stage
        let badge = stageBadge(for: stage)

        return Button {
            withAnimation(.snappy(duration: 0.16)) {
                flywheel.activeStage = stage
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(stage.indexBadge)
                        .font(DS.Font.mono(9, weight: .bold))
                        .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)

                    if isCycleCurrent {
                        Text("CURRENT")
                            .font(DS.Font.mono(7.5, weight: .bold))
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.accent.opacity(0.14)))
                    }

                    Spacer(minLength: 2)

                    HStack(spacing: 4) {
                        Circle().fill(badge.color).frame(width: 5, height: 5)
                        Text(badge.text)
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(badge.color)
                            .lineLimit(1)
                    }
                }

                Text(stage.title)
                    .interfaceFont(size: 12, weight: selected ? .semibold : .medium)
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)

                Text(stage.cadenceLabel)
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? DS.Palette.accent.opacity(0.08) : DS.Palette.surfaceSecondary.opacity(0.4))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? DS.Palette.accent.opacity(0.68) : DS.Palette.border, lineWidth: selected ? 1.25 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func stageBadge(for stage: FlywheelStage) -> (text: String, color: Color) {
        let snap = flywheel.cycleSnapshot
        switch stage {
        case .liveMonitor:
            if let dep = snap?.liveTelemetry.activeDeployment {
                if let net = dep.netPnlUSDT {
                    let text = formatSignedUSD(net)
                    return (text, net >= 0 ? DS.Palette.success : DS.Palette.warning)
                }
                return (dep.running ? "LIVE" : "IDLE", dep.running ? DS.Palette.success : DS.Palette.textTertiary)
            }
            let days = snap?.liveTelemetry.newSealedDates.count ?? 0
            return days > 0 ? ("\(days)d Sealed", DS.Palette.success) : ("待采样", DS.Palette.textTertiary)

        case .baseTraining:
            let trainCount = sortedDraftTrainDates.count
            if !splitIsDisjoint {
                return ("OVERLAP", DS.Palette.error)
            }
            if !blindDateDraft.isEmpty {
                return ("+\(trainCount)d | OOS 1d", DS.Palette.success)
            }
            return ("待锁切分", DS.Palette.warning)

        case .execGate:
            guard let cand = snap?.selectedCandidate else {
                return ("待绑定", DS.Palette.textTertiary)
            }
            var passed = 0
            if cand.parityGate?.passed == true && cand.parityGate?.fastCore0ULP == true { passed += 1 }
            if cand.parityGate?.latencyWithinBudget == true { passed += 1 }
            if cand.qcalCalibrated { passed += 1 }
            if splitIsDisjoint && !blindDateDraft.isEmpty { passed += 1 }
            if snap?.activeCycle.opusAuditPassed == true { passed += 1 }
            let color: Color = passed == 5 ? DS.Palette.success : (passed >= 3 ? DS.Palette.accent : DS.Palette.warning)
            return ("\(passed)/5 Gates", color)

        case .ratchetDecision:
            let recentCount = snap?.recentCycles.count ?? 0
            if recentCount > 0 {
                return ("\(recentCount) 已归档", DS.Palette.accent)
            }
            return ("0444 棘轮", DS.Palette.textSecondary)
        }
    }

    private func cycleErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.mono(10))
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer()
            Button("重试") {
                Task { await flywheel.refreshCycleState(sshAlias: p620Alias) }
            }
            .buttonStyle(.plain)
            .font(DS.Font.mono(9.5, weight: .semibold))
            .foregroundStyle(DS.Palette.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.warning.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.warning.opacity(0.32), lineWidth: 1))
    }

    // MARK: - Stage 01 · 实盘监控归因 (3–5d Live Monitoring & Attribution)

    private var stage01LiveMonitorView: some View {
        let telemetry = flywheel.cycleSnapshot?.liveTelemetry

        return VStack(alignment: .leading, spacing: 14) {
            liveDeploymentStrip(dep: telemetry?.activeDeployment)

            HStack(alignment: .top, spacing: 12) {
                dailyReconcileTableCard(rollups: telemetry?.dailyRollups ?? [])
                symbolAttributionCard(
                    contributors: telemetry?.topContributors ?? [],
                    bleeders: telemetry?.topBleeders ?? []
                )
            }

            bottleneckAndSplitGateCard(telemetry: telemetry)
        }
    }

    private func liveDeploymentStrip(dep: LiveDeploymentSummary?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionHeader("ACTIVE TOKYO DEPLOYMENT · \(flywheel.currentStrategySlot.systemdUnit)")
                if let dep {
                    statusBadge(dep.running ? "RUNNING" : "STOPPED", color: dep.running ? DS.Palette.success : DS.Palette.warning)
                    Text(dep.deployID)
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                } else {
                    statusBadge(flywheel.isLoadingCycle ? "PROBING" : "NO AUDIT RECORD", color: DS.Palette.textTertiary)
                }
                Spacer()
                if let sha = dep?.binarySHA256 {
                    Button {
                        copyValue(sha, label: "Binary SHA")
                    } label: {
                        Text("BIN \(sha.prefix(10))")
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                kpiCell(
                    label: "DURATION",
                    value: dep.map { String(format: "%.1fh", $0.durationHours) } ?? "—"
                )
                kpiCell(
                    label: "FILLS / NOTIONAL",
                    value: dep.map { "\($0.fills) · $\(formatCompactDecimal($0.notionalUSDT))" } ?? "—"
                )
                kpiCell(
                    label: "GROSS PNL",
                    value: dep?.grossPnlUSDT.map { formatSignedUSD($0) } ?? "—",
                    tone: pnlColor(dep?.grossPnlUSDT)
                )
                kpiCell(
                    label: "MAKER REBATE",
                    value: dep?.netFeeRebateUSDT.map { formatSignedUSD($0) } ?? "—",
                    tone: pnlColor(dep?.netFeeRebateUSDT)
                )
                kpiCell(
                    label: "NET PNL",
                    value: dep?.netPnlUSDT.map { formatSignedUSD($0) } ?? "—",
                    tone: pnlColor(dep?.netPnlUSDT)
                )
                kpiCell(
                    label: "MAKER RATIO",
                    value: dep?.makerRatio.map { String(format: "%.2f%%", $0 * 100.0) } ?? "—"
                )
                kpiCell(
                    label: "MAX DD / 429",
                    value: dep.map {
                        let dd = $0.maxDrawdownUSDT.map { String(format: "$%.2f", $0) } ?? "—"
                        return "\(dd) · \($0.http429Count)"
                    } ?? "—",
                    tone: (dep?.http429Count ?? 0) > 0 ? DS.Palette.warning : DS.Palette.textPrimary
                )
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func dailyReconcileTableCard(rollups: [LiveDailyRollup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("DAILY RECONCILE & CANONICAL SEAL")
                Spacer()
                Text("\(rollups.count)d")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if rollups.isEmpty {
                emptyBox("暂无近期对账记录")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("UTC DATE").frame(width: 82, alignment: .leading)
                        Text("FILLS").frame(width: 48, alignment: .trailing)
                        Text("GROSS").frame(width: 62, alignment: .trailing)
                        Text("REBATE").frame(width: 62, alignment: .trailing)
                        Text("NET").frame(width: 64, alignment: .trailing)
                        Text("EQUITY Δ").frame(width: 64, alignment: .trailing)
                        Spacer(minLength: 4)
                        Text("TAPE").frame(width: 54, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                    .background(DS.Palette.surfaceSecondary.opacity(0.65))

                    Divider().overlay(DS.Palette.divider)

                    ForEach(rollups) { row in
                        HStack(spacing: 6) {
                            Text(row.date)
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(width: 82, alignment: .leading)

                            Text("\(row.fillsCount)")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 48, alignment: .trailing)

                            Text(formatSignedUSD(row.fillsGross))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(row.fillsGross))
                                .frame(width: 62, alignment: .trailing)

                            Text(formatSignedUSD(row.netRebateUSDT))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(row.netRebateUSDT))
                                .frame(width: 62, alignment: .trailing)

                            Text(formatSignedUSD(row.fillsNet))
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(row.fillsNet))
                                .frame(width: 64, alignment: .trailing)

                            Text(row.equityDelta.map { formatSignedUSD($0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(row.equityDelta))
                                .frame(width: 64, alignment: .trailing)

                            Spacer(minLength: 4)

                            statusBadge(
                                row.sealedInCanonical ? "SEALED" : "OPEN",
                                color: row.sealedInCanonical ? DS.Palette.success : DS.Palette.textTertiary
                            )
                            .frame(width: 54, alignment: .trailing)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 29)

                        if row.id != rollups.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func symbolAttributionCard(
        contributors: [LiveSymbolAttribution],
        bleeders: [LiveSymbolAttribution]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("SYMBOL ATTRIBUTION · TOP & BLEEDERS")
                Spacer()
            }

            if contributors.isEmpty && bleeders.isEmpty {
                emptyBox("暂无品种级成交归因")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("SYMBOL").frame(width: 68, alignment: .leading)
                        Text("FILLS").frame(width: 44, alignment: .trailing)
                        Text("MAKER").frame(width: 52, alignment: .trailing)
                        Text("EXP").frame(width: 62, alignment: .trailing)
                        Text("MAX DD").frame(width: 54, alignment: .trailing)
                        Spacer(minLength: 4)
                        Text("NET PNL").frame(width: 66, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                    .background(DS.Palette.surfaceSecondary.opacity(0.65))

                    Divider().overlay(DS.Palette.divider)

                    let combined = contributors + bleeders
                    ForEach(Array(combined.enumerated()), id: \.offset) { idx, sym in
                        HStack(spacing: 6) {
                            Text(sym.symbol)
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(width: 68, alignment: .leading)

                            Text("\(sym.fills)")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 44, alignment: .trailing)

                            Text(String(format: "%.1f%%", sym.makerRatio * 100.0))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 52, alignment: .trailing)

                            Text(String(format: "%+.2fbp", sym.expectancyBps))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(sym.expectancyBps))
                                .frame(width: 62, alignment: .trailing)

                            Text(String(format: "$%.2f", sym.maxDrawdownUSDT))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 54, alignment: .trailing)

                            Spacer(minLength: 4)

                            Text(formatSignedUSD(sym.netPnlUSDT))
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(sym.netPnlUSDT))
                                .frame(width: 66, alignment: .trailing)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 29)

                        if idx < combined.count - 1 {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func bottleneckAndSplitGateCard(telemetry: LiveStrategyTelemetry?) -> some View {
        let recTrain = telemetry?.recommendedTrainDeltaDates ?? []
        let recBlind = telemetry?.recommendedBlindOOSDate ?? ""

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionHeader("CYCLE BOTTLENECK DIAGNOSIS & HOLD-OUT LOCK")
                if !blindDateDraft.isEmpty {
                    statusBadge("BLIND OOS \(blindDateDraft)", color: splitIsDisjoint ? DS.Palette.success : DS.Palette.error)
                }
                if !sortedDraftTrainDates.isEmpty {
                    statusBadge("TRAIN +\(sortedDraftTrainDates.count)d", color: DS.Palette.accent)
                }
                Spacer()
                if !recBlind.isEmpty && (blindDateDraft.isEmpty || trainDatesDraft.isEmpty) {
                    Button("填充推荐切分") {
                        blindDateDraft = recBlind
                        trainDatesDraft = Set(recTrain.filter { $0 != recBlind })
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                }
            }

            TextField(
                "记录本轮 3–5 天实盘暴露的核心微结构瓶颈（如美股开盘 13:30 UTC 同步扫单逆向选择、特定品种改单队列损耗）…",
                text: $bottleneckDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(DS.Font.mono(10.5))
            .lineLimit(2...4)
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))

            HStack(spacing: 8) {
                headerActionButton(
                    title: "保存归因",
                    icon: "checkmark",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "save_diagnosis",
                            bottleneckSummary: bottleneckDraft,
                            trainDeltaDates: sortedDraftTrainDates,
                            blindOOSDate: blindDateDraft,
                            bannerOnSuccess: "已保存本轮实盘归因与切分"
                        )
                    }
                }

                headerActionButton(
                    title: "派发只读微结构归因",
                    icon: "waveform.path.ecg",
                    spinning: flywheel.isDispatchingTask
                ) {
                    Task {
                        if let taskRef = await flywheel.launchLiveAttributionTask(
                            sshAlias: p620Alias,
                            bottleneckDraft: bottleneckDraft,
                            monitor: store
                        ) {
                            openTaskIfAvailable(taskRef)
                        }
                    }
                }

                Spacer()

                headerPrimaryButton(
                    title: "锁定切分并进入 02 底座训练",
                    icon: "arrow.right.circle.fill",
                    spinning: flywheel.isMutatingCycle
                ) {
                    let finalBlind = blindDateDraft.isEmpty ? recBlind : blindDateDraft
                    let finalTrain = sortedDraftTrainDates.isEmpty
                        ? recTrain.filter { $0 != finalBlind }
                        : sortedDraftTrainDates
                    blindDateDraft = finalBlind
                    trainDatesDraft = Set(finalTrain)
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "lock_and_advance",
                            stage: .baseTraining,
                            bottleneckSummary: bottleneckDraft,
                            trainDeltaDates: finalTrain,
                            blindOOSDate: finalBlind,
                            bannerOnSuccess: "已锁定盲测日 \(finalBlind)，进入 02 交易底座训练"
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Stage 02 · 交易底座训练 (2d Anti-Overfitting Foundation Model Training)

    private var stage02BaseTrainingView: some View {
        let sealedDates = flywheel.cycleSnapshot?.liveTelemetry.sealedCanonicalDates ?? []
        let hub = flywheel.cycleSnapshot?.microfmHub

        return VStack(alignment: .leading, spacing: 14) {
            antiLeakageSplitCard(sealedDates: sealedDates)

            trainingModeAndDispatchCard(hub: hub)

            HStack(alignment: .top, spacing: 12) {
                microfmDatasetsCard(datasets: hub?.datasets ?? [])
                microfmCandidatesCard(candidates: hub?.candidates ?? [])
            }
        }
    }

    private func antiLeakageSplitCard(sealedDates: [String]) -> some View {
        let recTrain = flywheel.cycleSnapshot?.liveTelemetry.recommendedTrainDeltaDates ?? []
        let recBlind = flywheel.cycleSnapshot?.liveTelemetry.recommendedBlindOOSDate ?? ""
        let holdoutLocked = (flywheel.cycleSnapshot?.activeCycle.parsedStage ?? .liveMonitor) != .liveMonitor

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionHeader("ANTI-OVERFITTING DATA FIREWALL · 增量训练池 vs 前向盲测日")
                if holdoutLocked {
                    statusBadge("HOLDOUT LOCKED", color: DS.Palette.accent)
                }
                if !splitIsDisjoint {
                    statusBadge("FORWARD VIOLATION", color: DS.Palette.error)
                } else if !blindDateDraft.isEmpty {
                    statusBadge("FIREWALL CLEAN · 严格前向零重叠", color: DS.Palette.success)
                } else {
                    statusBadge("BLIND OOS REQUIRED", color: DS.Palette.warning)
                }
                Spacer()
                if holdoutLocked {
                    Button("回退至 01 解锁重选") {
                        Task {
                            _ = await flywheel.mutateCycle(
                                sshAlias: p620Alias,
                                action: "set_stage",
                                stage: .liveMonitor,
                                bannerOnSuccess: "已回退至 01 实盘监控归因，可重新调整日期切分"
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                } else if !recBlind.isEmpty {
                    Button("重置为推荐切分") {
                        blindDateDraft = recBlind
                        trainDatesDraft = Set(recTrain.filter { $0 < recBlind })
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                }
            }

            if sealedDates.isEmpty {
                emptyBox("尚未扫描到 /hot/orion-data/canonical/meta/*/_SEALED 日期")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("BLIND OOS (1d)")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 104, alignment: .leading)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(sealedDates.suffix(10), id: \.self) { day in
                                    let isBlind = blindDateDraft == day
                                    Button {
                                        guard !holdoutLocked else { return }
                                        blindDateDraft = day
                                        trainDatesDraft = trainDatesDraft.filter { $0 < day }
                                    } label: {
                                        Text(String(day.suffix(5)))
                                            .font(DS.Font.mono(9.5, weight: isBlind ? .bold : .medium))
                                            .monospacedDigit()
                                            .foregroundStyle(isBlind ? Color.white : DS.Palette.textSecondary)
                                            .padding(.horizontal, 8)
                                            .frame(height: 23)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4.5)
                                                    .fill(isBlind ? DS.Palette.success : DS.Palette.surfaceSecondary)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(holdoutLocked)
                                }
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Text("TRAIN DELTA")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 104, alignment: .leading)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(sealedDates.suffix(10), id: \.self) { day in
                                    let blockedByBlind = !blindDateDraft.isEmpty && day >= blindDateDraft
                                    let isDisabled = holdoutLocked || blockedByBlind
                                    let isTrain = trainDatesDraft.contains(day)
                                    Button {
                                        guard !isDisabled else { return }
                                        if isTrain {
                                            trainDatesDraft.remove(day)
                                        } else {
                                            trainDatesDraft.insert(day)
                                        }
                                    } label: {
                                        Text(String(day.suffix(5)))
                                            .font(DS.Font.mono(9.5, weight: isTrain ? .bold : .medium))
                                            .monospacedDigit()
                                            .foregroundStyle(
                                                isDisabled && !isTrain
                                                    ? DS.Palette.textTertiary.opacity(0.4)
                                                    : (isTrain ? Color.white : DS.Palette.textSecondary)
                                            )
                                            .padding(.horizontal, 8)
                                            .frame(height: 23)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4.5)
                                                    .fill(isTrain ? DS.Palette.accent : DS.Palette.surfaceSecondary)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isDisabled)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func trainingModeAndDispatchCard(hub: MicroFmHubStatus?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                sectionHeader("ORION-MICROFM TRAINING CONTRACT")
                if let charter = hub?.charterID {
                    statusBadge(charter, color: DS.Palette.accent)
                }
                if hub?.unseenFirewallClean == true {
                    statusBadge("UNSEEN-18 CLEAN", color: DS.Palette.success)
                }
                Spacer()

                HStack(spacing: 2) {
                    ForEach(FlywheelTrainingMode.allCases) { mode in
                        let selected = trainingModeDraft == mode
                        Button {
                            trainingModeDraft = mode
                        } label: {
                            Text(mode.displayName)
                                .font(DS.Font.mono(9.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                .padding(.horizontal, 8)
                                .frame(height: 23)
                                .background(
                                    RoundedRectangle(cornerRadius: 4.5)
                                        .fill(selected ? DS.Palette.surface : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
            }

            HStack(spacing: 8) {
                headerActionButton(
                    title: "保存训练契约",
                    icon: "checkmark",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "update",
                            trainDeltaDates: sortedDraftTrainDates,
                            blindOOSDate: blindDateDraft,
                            trainingMode: trainingModeDraft,
                            candidateRunID: candidateRunDraft.isEmpty ? nil : candidateRunDraft,
                            bannerOnSuccess: "已更新底座训练契约"
                        )
                    }
                }

                headerActionButton(
                    title: "启动 P620 20核提取 + Colab 训练",
                    icon: "cpu",
                    spinning: flywheel.isDispatchingTask
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "update",
                            trainDeltaDates: sortedDraftTrainDates,
                            blindOOSDate: blindDateDraft,
                            trainingMode: trainingModeDraft
                        )
                        if let taskRef = await flywheel.launchBaseModelTrainingTask(
                            sshAlias: p620Alias,
                            trainDates: sortedDraftTrainDates,
                            blindOOSDate: blindDateDraft,
                            mode: trainingModeDraft,
                            bottleneckSummary: bottleneckDraft,
                            monitor: store
                        ) {
                            openTaskIfAvailable(taskRef)
                        }
                    }
                }

                Spacer()

                headerPrimaryButton(
                    title: "锁定候选并进入 03 执行门禁",
                    icon: "arrow.right.circle.fill",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "lock_and_advance",
                            stage: .execGate,
                            trainDeltaDates: sortedDraftTrainDates,
                            blindOOSDate: blindDateDraft,
                            trainingMode: trainingModeDraft,
                            candidateRunID: candidateRunDraft.isEmpty ? nil : candidateRunDraft,
                            bannerOnSuccess: "已进入 03 执行门禁检验"
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func microfmDatasetsCard(datasets: [MicroFmDatasetSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader("MICROFM FEATURE SHARDS")
                Spacer()
                Text("\(datasets.count)")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if datasets.isEmpty {
                emptyBox("未检出 datasets/* 清单")
            } else {
                VStack(spacing: 0) {
                    ForEach(datasets) { ds in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ds.datasetID)
                                    .font(DS.Font.mono(10, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                let shardsText = ds.totalShards.map { "\($0) shards" } ?? "—"
                                let framesText = ds.totalFrames.map { "\(formatCompactCount($0)) frames" } ?? ""
                                let sizeText = ds.compressedGiB.map { String(format: "%.2f GiB", $0) } ?? ""
                                Text([shardsText, framesText, sizeText].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(DS.Font.mono(8.5))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textSecondary)
                            }
                            Spacer()
                            statusBadge(
                                ds.robustStatsLocked0444 ? "STATS 0444" : "STATS RW",
                                color: ds.robustStatsLocked0444 ? DS.Palette.success : DS.Palette.warning
                            )
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)

                        if ds.id != datasets.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func microfmCandidatesCard(candidates: [MicroFmCandidateRun]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader("CANDIDATE RUNS · /hot/orion-research/orion-microfm/runs")
                Spacer()
                Text("\(candidates.count)")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if candidates.isEmpty {
                emptyBox("暂无候选 .omfm 运行批次")
            } else {
                VStack(spacing: 0) {
                    ForEach(candidates) { cand in
                        let isBound = (candidateRunDraft.isEmpty ? flywheel.cycleSnapshot?.selectedCandidate?.runID : candidateRunDraft) == cand.runID
                        Button {
                            candidateRunDraft = cand.runID
                            Task {
                                _ = await flywheel.mutateCycle(
                                    sshAlias: p620Alias,
                                    action: "bind_candidate",
                                    candidateRunID: cand.runID,
                                    bannerOnSuccess: "已绑定候选批次 \(cand.runID)"
                                )
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isBound ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(isBound ? DS.Palette.accent : DS.Palette.textTertiary)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(cand.runID)
                                            .font(DS.Font.mono(10, weight: .semibold))
                                            .foregroundStyle(DS.Palette.textPrimary)
                                            .lineLimit(1)
                                        Text(cand.modeLabel)
                                            .font(DS.Font.mono(8.5))
                                            .foregroundStyle(DS.Palette.textTertiary)
                                    }
                                    let shaShort = cand.omfmSHA256.map { "SHA \($0.prefix(10))" } ?? "NO .OMFM"
                                    let paramText = cand.nHotParams.map { "\($0) params" } ?? ""
                                    let stepText = cand.bestStep.map { "step \($0)" } ?? ""
                                    Text([shaShort, paramText, stepText].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(DS.Font.mono(8.5))
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.textSecondary)
                                }

                                Spacer()

                                if cand.parityGate?.passed == true {
                                    statusBadge("0-ULP", color: DS.Palette.success)
                                }
                                if cand.qcalCalibrated {
                                    statusBadge("QCAL", color: DS.Palette.accent)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7.5)
                            .background(isBound ? DS.Palette.accent.opacity(0.06) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if cand.id != candidates.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - Stage 03 · 执行门禁检验 (2d Execution Physics & Forward Blind OOS Arena)

    private var stage03ExecGateView: some View {
        let cand = flywheel.cycleSnapshot?.selectedCandidate
        let opusPassed = flywheel.cycleSnapshot?.activeCycle.opusAuditPassed == true

        return VStack(alignment: .leading, spacing: 14) {
            executionPhysicsGatesStrip(cand: cand, opusPassed: opusPassed)

            arenaHeadToHeadSection(cand: cand)

            execInspectionAndAdvanceCard(cand: cand)

            strategyExpLedgerSection
        }
    }

    private func executionPhysicsGatesStrip(cand: MicroFmCandidateRun?, opusPassed: Bool) -> some View {
        let parity = cand?.parityGate
        let parityOK = parity?.passed == true && parity?.fastCore0ULP == true
        let latOK = parity?.latencyWithinBudget == true && (parity?.zeroAllocPassed ?? false)
        let qcalOK = cand?.qcalCalibrated == true
        let oosOK = splitIsDisjoint && !blindDateDraft.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionHeader("EXECUTION PHYSICS & HETEROGENEOUS AUDIT GATES")
                if let cand {
                    Text(cand.runID)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textPrimary)
                }
                Spacer()
                if let cand {
                    headerActionButton(
                        title: "派发 Opus 5.5 切片审计",
                        icon: "magnifyingglass.circle",
                        spinning: flywheel.isDispatchingTask
                    ) {
                        Task {
                            if let taskRef = await flywheel.launchOpusSliceAuditTask(
                                sshAlias: p620Alias,
                                candidateRunID: cand.runID,
                                monitor: store
                            ) {
                                openTaskIfAvailable(taskRef)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                gateStatusTile(
                    title: "01 · 0-ULP AVX2 PARITY",
                    passed: parityOK,
                    detail: parity?.maxAbsDiff.map { String(format: "max_diff %.2e", $0) } ?? "待生成 parity_report"
                )
                gateStatusTile(
                    title: "02 · HOTPATH P99 <= 15us",
                    passed: latOK,
                    detail: parity?.p99Us.map { String(format: "P99 %.2fus · 0-alloc", $0) } ?? "待测延迟与堆分配"
                )
                gateStatusTile(
                    title: "03 · RE-QCAL EXPOSURE",
                    passed: qcalOK,
                    detail: cand?.qcalFile ?? "待校验敞口分母对齐"
                )
                gateStatusTile(
                    title: "04 · BLIND OOS FIREWALL",
                    passed: oosOK,
                    detail: blindDateDraft.isEmpty ? "未锁盲测日" : "OOS \(blindDateDraft) 零重叠"
                )

                Button {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "update",
                            opusAuditPassed: !opusPassed,
                            bannerOnSuccess: !opusPassed ? "已标记 Claude Opus 5.5 审计 READY (P0=0, P1=0)" : "已重置 Opus 5.5 审计状态"
                        )
                    }
                } label: {
                    gateStatusTile(
                        title: "05 · OPUS 5.5 AUDIT",
                        passed: opusPassed,
                        detail: opusPassed ? "READY (P0=0, P1=0)" : "点击切换就绪签章"
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func gateStatusTile(title: String, passed: Bool, detail: String) -> some View {
        let color: Color = passed ? DS.Palette.success : DS.Palette.warning
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text(passed ? "PASS" : "CHECK")
                    .font(DS.Font.mono(8, weight: .bold))
                    .foregroundStyle(color)
            }
            Text(detail)
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color.opacity(0.28), lineWidth: 1))
    }

    private func arenaHeadToHeadSection(cand: MicroFmCandidateRun?) -> some View {
        let arms = cand?.arenaArms ?? []

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("DUAL-LATENCY APPLES-TO-APPLES ARENA · 1.2ms / 2.5ms")
                if let d = cand?.evalDate {
                    statusBadge("DATE \(d)", color: DS.Palette.accent)
                }
                if let n = cand?.evalNSymbols {
                    Text("\(n) syms · \(cand?.evalMatcherMode ?? "passive_realistic")")
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer()
                if let cand {
                    headerActionButton(
                        title: "发起双延迟盲测对拍",
                        icon: "bolt.horizontal.circle",
                        spinning: flywheel.isDispatchingTask
                    ) {
                        Task {
                            if let taskRef = await flywheel.launchExecArenaTask(
                                sshAlias: p620Alias,
                                candidateRunID: cand.runID,
                                blindOOSDate: blindDateDraft,
                                monitor: store
                            ) {
                                openTaskIfAvailable(taskRef)
                            }
                        }
                    }
                }
            }

            if arms.isEmpty {
                emptyBox("当前候选批次暂无 eval_*_summary.json 同场对拍结果")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("ARM").frame(maxWidth: .infinity, alignment: .leading)
                        Text("1.2ms NET").frame(width: 96, alignment: .trailing)
                        Text("2.5ms NET").frame(width: 96, alignment: .trailing)
                        Text("MAKER VOL (Δ)").frame(width: 112, alignment: .trailing)
                        Text("1s MARKOUT").frame(width: 74, alignment: .trailing)
                        Text("US-OPEN").frame(width: 70, alignment: .trailing)
                        Text("MAX DD").frame(width: 62, alignment: .trailing)
                        Text("WS_MOD").frame(width: 64, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(DS.Palette.surfaceSecondary.opacity(0.65))

                    Divider().overlay(DS.Palette.divider)

                    ForEach(arms) { arm in
                        HStack(spacing: 6) {
                            HStack(spacing: 6) {
                                statusBadge(
                                    arm.isBaseline ? "ANCHOR" : "CAND",
                                    color: arm.isBaseline ? DS.Palette.textSecondary : DS.Palette.accent
                                )
                                Text(arm.armName)
                                    .font(DS.Font.mono(10, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text(formatNetAndBps(usd: arm.net12msUSD, bps: arm.net12msBps))
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(arm.net12msUSD))
                                .frame(width: 96, alignment: .trailing)

                            Text(formatNetAndBps(usd: arm.net25msUSD, bps: arm.net25msBps))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(arm.net25msUSD))
                                .frame(width: 96, alignment: .trailing)

                            let volStr: String = {
                                let base = arm.makerVol12msUSD.map { "$\(formatCompactDecimal($0))" } ?? "—"
                                if let d = arm.volDeltaVsArm0Pct, !arm.isBaseline {
                                    return "\(base) (\(String(format: "%+.1f%%", d)))"
                                }
                                return base
                            }()
                            Text(volStr)
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(arm.makerVolumeHealthy ? DS.Palette.textSecondary : DS.Palette.error)
                                .frame(width: 112, alignment: .trailing)

                            Text(arm.markout1sBps.map { String(format: "%+.2fbp", $0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(arm.markout1sBps))
                                .frame(width: 74, alignment: .trailing)

                            Text(arm.usOpenNetBps.map { String(format: "%+.2fbp", $0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(pnlColor(arm.usOpenNetBps))
                                .frame(width: 70, alignment: .trailing)

                            Text(arm.maxDDUSD.map { String(format: "$%.2f", $0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 62, alignment: .trailing)

                            Text(arm.wsModifyOps.map { formatCompactCount($0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                                .frame(width: 64, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 31)

                        if arm.id != arms.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func execInspectionAndAdvanceCard(cand: MicroFmCandidateRun?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionHeader("EXECUTION SIDE-EFFECT INSPECTION · ws_modify & Post-Only")

            TextField(
                "记录执行侧核验结论（ws_modify 队列重置损耗、Post-Only 拒单边界、敞口分母对齐与盲测成交量保持率）…",
                text: $execNoteDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(DS.Font.mono(10.5))
            .lineLimit(2...3)
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))

            HStack(spacing: 8) {
                headerActionButton(
                    title: "保存检验记录",
                    icon: "checkmark",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "update",
                            candidateRunID: cand?.runID,
                            execNote: execNoteDraft,
                            bannerOnSuccess: "已保存执行门禁检验记录"
                        )
                    }
                }

                Spacer()

                headerPrimaryButton(
                    title: "进入 04 晋升锁存轮转",
                    icon: "arrow.right.circle.fill",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        _ = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "advance_stage",
                            stage: .ratchetDecision,
                            candidateRunID: cand?.runID,
                            execNote: execNoteDraft,
                            bannerOnSuccess: "已进入 04 晋升锁存轮转"
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Stage 04 · 晋升锁存轮转 (0444 Golden Ratchet Promotion or V2 Tombstone)

    private var stage04RatchetDecisionView: some View {
        let anchor = flywheel.cycleSnapshot?.goldenAnchor
        let cand = flywheel.cycleSnapshot?.selectedCandidate
        let recent = flywheel.cycleSnapshot?.recentCycles ?? []

        return VStack(alignment: .leading, spacing: 14) {
            goldenAnchorVaultCard(anchor: anchor)

            HStack(alignment: .top, spacing: 12) {
                promoteRatchetCard(cand: cand)
                falsifyTombstoneCard(cand: cand)
            }

            linkedTasksAndHistorySection(recent: recent)

            cruiseCompactDrawer
        }
    }

    private func goldenAnchorVaultCard(anchor: GoldenAnchorInfo?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                sectionHeader("IMMUTABLE GOLDEN ANCHOR VAULT")
                if let anchor {
                    statusBadge(anchor.immutable0444 ? "0444 LOCKED" : "WRITABLE", color: anchor.immutable0444 ? DS.Palette.success : DS.Palette.warning)
                    statusBadge(anchor.coldVaultPresent ? "HOT + COLD TAR.ZST" : "HOT ONLY", color: anchor.coldVaultPresent ? DS.Palette.success : DS.Palette.warning)
                }
                Spacer()
                if let hftHead = anchor?.orionHftHead {
                    Text("orion-hft \(hftHead.prefix(8))")
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                if let mlHead = anchor?.orionMicrofmHead {
                    Text("microfm \(mlHead.prefix(8))")
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }

            if let anchor {
                HStack(spacing: 10) {
                    Text(anchor.archiveID)
                        .font(DS.Font.mono(12, weight: .semibold))
                        .foregroundStyle(DS.Palette.textPrimary)
                    Text(anchor.hotVaultDir)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if let unit = anchor.liveTokyoUnit {
                        Text(unit)
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                    }
                }

                if !anchor.authoritativeSHA256.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(anchor.authoritativeSHA256.sorted(by: { $0.key < $1.key }).prefix(4), id: \.key) { key, sha in
                            Button {
                                copyValue(sha, label: key)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(key)
                                        .font(DS.Font.mono(8.5, weight: .medium))
                                        .foregroundStyle(DS.Palette.textSecondary)
                                        .lineLimit(1)
                                    Text(String(sha.prefix(10)))
                                        .font(DS.Font.mono(8.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.accent)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.surfaceSecondary))
                                .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(DS.Palette.border, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                emptyBox("当前策略槽位尚未检出 GOLDEN_ANCHOR_MANIFEST.json")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func promoteRatchetCard(cand: MicroFmCandidateRun?) -> some View {
        let nextCycle = (flywheel.cycleSnapshot?.activeCycle.cycleNumber ?? 1) + 1

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Circle().fill(DS.Palette.success).frame(width: 6, height: 6)
                sectionHeader("PATH A · 棘轮晋升与双盘 0444 封存")
                Spacer()
            }

            TextField(
                "新黄金锚点目录名（可选，如 \(flywheel.currentStrategySlot.goldenPrefix)v2.2-v0.5-...）",
                text: $promotedAnchorDraft
            )
            .textFieldStyle(.plain)
            .font(DS.Font.mono(9.5))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

            TextField(
                "晋升摘记（如盲测 1.2/2.5ms 净收益与回撤改善幅度、3–5 天实盘观察窗口重点）…",
                text: $promoteNoteDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(DS.Font.mono(9.5))
            .lineLimit(2...3)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

            HStack(spacing: 8) {
                if let cand {
                    headerActionButton(
                        title: "派发 0444 封存与切换预检",
                        icon: "shield.checkered",
                        spinning: flywheel.isDispatchingTask
                    ) {
                        Task {
                            if let taskRef = await flywheel.launchPromotionVaultPreflightTask(
                                sshAlias: p620Alias,
                                candidateRunID: cand.runID,
                                monitor: store
                            ) {
                                openTaskIfAvailable(taskRef)
                            }
                        }
                    }
                }

                Spacer()

                headerPrimaryButton(
                    title: String(format: "确认晋升 → Cycle #%02d", nextCycle),
                    icon: "checkmark.seal.fill",
                    spinning: flywheel.isMutatingCycle
                ) {
                    Task {
                        let ok = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "close_cycle",
                            candidateRunID: cand?.runID,
                            outcome: "PROMOTED",
                            outcomeNote: promoteNoteDraft.isEmpty ? nil : promoteNoteDraft,
                            promotedAnchorID: promotedAnchorDraft.isEmpty ? nil : promotedAnchorDraft,
                            bannerOnSuccess: String(format: "已完成棘轮晋升并开启 Cycle #%02d（进入 3–5 天实盘验证期）", nextCycle)
                        )
                        if ok {
                            promotedAnchorDraft = ""
                            promoteNoteDraft = ""
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func falsifyTombstoneCard(cand: MicroFmCandidateRun?) -> some View {
        let nextCycle = (flywheel.cycleSnapshot?.activeCycle.cycleNumber ?? 1) + 1

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Circle().fill(DS.Palette.error).frame(width: 6, height: 6)
                sectionHeader("PATH B · 证伪沉淀 [FALSIFIED] 墓碑并轮转")
                Spacer()
            }

            TextField(
                "必填败因（如：盲测日 Maker Volume 跌 -42% 或 2.5ms 延迟下净收益未击败黄金锚点）— 自动写入 Loop V2 durable 墓碑…",
                text: $falsifyReasonDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(DS.Font.mono(9.5))
            .lineLimit(3...4)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

            HStack {
                Text("保持线上黄金实盘不动")
                    .font(DS.Font.mono(8.5))
                    .foregroundStyle(DS.Palette.textTertiary)

                Spacer()

                Button {
                    Task {
                        let ok = await flywheel.mutateCycle(
                            sshAlias: p620Alias,
                            action: "close_cycle",
                            candidateRunID: cand?.runID,
                            outcome: "FALSIFIED",
                            outcomeNote: falsifyReasonDraft,
                            bannerOnSuccess: String(format: "已写入 [FALSIFIED] 持久墓碑并轮转至 Cycle #%02d", nextCycle)
                        )
                        if ok {
                            falsifyReasonDraft = ""
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "archivebox.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(String(format: "写入墓碑 → Cycle #%02d", nextCycle))
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.error)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.error.opacity(0.11)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.error.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(flywheel.isMutatingCycle)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func linkedTasksAndHistorySection(recent: [FlywheelCycleRecord]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("CYCLE SESSIONS")
                    Spacer()
                    Text("\(linkedCycleTasks.count)")
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }

                if linkedCycleTasks.isEmpty {
                    emptyBox("暂无关联研发会话")
                } else {
                    VStack(spacing: 0) {
                        ForEach(linkedCycleTasks) { task in
                            let st = store.status(of: task)
                            let stColor: Color = {
                                switch st {
                                case .running: return DS.Palette.running
                                case .completed: return DS.Palette.success
                                case .failed, .blocked: return DS.Palette.error
                                default: return DS.Palette.textTertiary
                                }
                            }()
                            HStack(spacing: 8) {
                                Circle().fill(stColor).frame(width: 5.5, height: 5.5)
                                Text(store.threadTitle(for: task))
                                    .font(DS.Font.mono(10, weight: .medium))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(task.projectText)
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Button("打开") {
                                    workspace.open(task: task, store: store, placement: .currentPane)
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.accent)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)

                            if task.id != linkedCycleTasks.last?.id {
                                Divider().overlay(DS.Palette.divider.opacity(0.6))
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("RECENT CYCLES LEDGER")
                    Spacer()
                    Text("\(recent.count)")
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }

                if recent.isEmpty {
                    emptyBox("尚无已结项历史周期")
                } else {
                    VStack(spacing: 0) {
                        ForEach(recent.prefix(10)) { cyc in
                            let isPromoted = cyc.outcome == "PROMOTED"
                            HStack(spacing: 8) {
                                Text(String(format: "#%02d", cyc.cycleNumber))
                                    .font(DS.Font.mono(9.5, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textPrimary)

                                statusBadge(
                                    cyc.outcome,
                                    color: isPromoted ? DS.Palette.success : DS.Palette.error
                                )

                                Text(cyc.candidateRunID ?? cyc.anchorArchiveID ?? "—")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle(DS.Palette.textSecondary)
                                    .lineLimit(1)

                                Spacer()

                                if let blind = cyc.blindOOSDate {
                                    Text("OOS \(blind.suffix(5))")
                                        .font(DS.Font.mono(8.5))
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                if let tomb = cyc.tombstoneMemoryID {
                                    Text("m:\(tomb.prefix(8))")
                                        .font(DS.Font.mono(8.5))
                                        .foregroundStyle(DS.Palette.error)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)

                            if cyc.id != recent.prefix(10).last?.id {
                                Divider().overlay(DS.Palette.divider.opacity(0.6))
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Compact Cruise 2.0 Discovery Drawer

    private var cruiseCompactDrawer: some View {
        let isCruising = !store.cruiseRunningCapsules.isEmpty
        let proposals = pendingCruiseProposals

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        showCruiseDrawer.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showCruiseDrawer ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(DS.Palette.textTertiary)
                        sectionHeader("CRUISE 2.0 · 记忆蒸馏与外环提案")
                        statusBadge("\(proposals.count) PENDING", color: proposals.isEmpty ? DS.Palette.textTertiary : DS.Palette.accent)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                headerActionButton(
                    title: isCruising ? "巡航中…" : "触发巡航",
                    icon: "radar",
                    spinning: isCruising
                ) {
                    Task { await store.triggerCruiseRun(capsuleID: "strategy-dev", lane: "auto") }
                }
            }

            if showCruiseDrawer || !proposals.isEmpty {
                if proposals.isEmpty {
                    Text("当前无待审提案")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(proposals) { prop in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(prop.title)
                                        .interfaceFont(size: 12, weight: .semibold)
                                        .foregroundStyle(DS.Palette.textPrimary)
                                        .lineLimit(1)
                                    Text(prop.displayImpact)
                                        .font(DS.Font.meta)
                                        .foregroundStyle(DS.Palette.textSecondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Button("忽略") {
                                    Task { await store.decideCruiseProposal(id: prop.id, decision: "dismiss") }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .medium))
                                .foregroundStyle(DS.Palette.textTertiary)

                                Button("采纳") {
                                    let draft = store.stageAdoptedCruiseProposal(prop)
                                    _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
                                    workspace.openNewChat(placement: .currentPane)
                                    Task { await store.decideCruiseProposal(id: prop.id, decision: "adopt") }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.accent)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.4)))
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Cross-Strategy loop-exp Ledger

    private var strategyExpLedgerSection: some View {
        let allExps = flywheel.strategyExperiments
        let tags = Array(Set(allExps.compactMap { $0.strategyTag }.filter { !$0.isEmpty })).sorted()
        let filtered: [StrategyExperimentRow] = {
            guard let tag = selectedExpTagFilter else { return allExps }
            return allExps.filter { $0.strategyTag == tag }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("LOOP-EXP LEDGER · 实验台账")

                if !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            modeChip(title: "ALL (\(allExps.count))", selected: selectedExpTagFilter == nil) {
                                selectedExpTagFilter = nil
                            }
                            ForEach(tags, id: \.self) { tag in
                                modeChip(title: "#\(tag)", selected: selectedExpTagFilter == tag) {
                                    selectedExpTagFilter = (selectedExpTagFilter == tag) ? nil : tag
                                }
                            }
                        }
                    }
                }

                Spacer(minLength: 6)

                if selectedCompareRefs.count == 2 {
                    Button {
                        let a = selectedCompareRefs[0]
                        let b = selectedCompareRefs[1]
                        Task { await flywheel.compareStrategyExperiments(sshAlias: p620Alias, refA: a, refB: b) }
                    } label: {
                        Text(flywheel.isComparingExperiments ? "对比中…" : "对比所选 (2)")
                            .font(DS.Font.mono(9, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(flywheel.isComparingExperiments)

                    Button("清除") {
                        selectedCompareRefs.removeAll()
                        flywheel.experimentComparison = nil
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                }
            }

            if let cmp = flywheel.experimentComparison {
                strategyExpComparePanel(cmp)
            }

            if filtered.isEmpty {
                emptyBox("暂无 loop-exp 实验记录")
            } else {
                VStack(spacing: 0) {
                    ForEach(filtered.prefix(12)) { exp in
                        strategyExpRow(exp)
                        if exp.id != filtered.prefix(12).last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func strategyExpRow(_ exp: StrategyExperimentRow) -> some View {
        let isExpanded = expandedExpRef == exp.expRef
        let isPicked = selectedCompareRefs.contains(exp.expRef)
        let vColor = verdictColor(exp.verdict)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if isPicked {
                        selectedCompareRefs.removeAll { $0 == exp.expRef }
                    } else {
                        if selectedCompareRefs.count >= 2 { selectedCompareRefs.removeFirst() }
                        selectedCompareRefs.append(exp.expRef)
                    }
                } label: {
                    Image(systemName: isPicked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isPicked ? DS.Palette.accent : DS.Palette.textTertiary)
                }
                .buttonStyle(.plain)

                Circle().fill(runStateColor(exp.state)).frame(width: 5.5, height: 5.5)

                Text(exp.name)
                    .font(DS.Font.mono(10, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)

                if let tag = exp.strategyTag, !tag.isEmpty {
                    Text("#\(tag)")
                        .font(DS.Font.mono(8.5))
                        .foregroundStyle(DS.Palette.accent)
                }

                Spacer(minLength: 4)

                ForEach(exp.topMetrics) { kv in
                    HStack(spacing: 3) {
                        Text(kv.key.split(separator: ".").last.map(String.init) ?? kv.key)
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text(kv.value)
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textPrimary)
                    }
                }

                if let dur = exp.durationSeconds {
                    Text(formatDuration(dur))
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 44, alignment: .trailing)
                }

                statusBadge(exp.verdict, color: vColor)
                    .frame(width: 68, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedExpRef = isExpanded ? nil : exp.expRef
            }

            if isExpanded {
                HStack(spacing: 6) {
                    ForEach(["PASS", "MARGINAL", "NO_GO"], id: \.self) { v in
                        let c = verdictColor(v)
                        Button(v) {
                            Task { await flywheel.annotateStrategyExperiment(sshAlias: p620Alias, expRef: exp.expRef, verdict: v) }
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(c)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(c.opacity(0.12)))
                        .disabled(flywheel.isAnnotatingExperiment)
                    }

                    if let note = exp.verdictNote, !note.isEmpty {
                        Text(note)
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button("复制 ID") {
                        copyValue(exp.expRef, label: String(exp.expRef.prefix(12)))
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9, weight: .medium))
                    .foregroundStyle(DS.Palette.accent)

                    if let taskRef = exp.taskRef {
                        Button("打开会话") {
                            openTaskIfAvailable(taskRef)
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
    }

    private func strategyExpComparePanel(_ cmp: StrategyExperimentCompare) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("COMPARE")
                    .font(DS.Font.mono(8.5, weight: .bold))
                    .foregroundStyle(DS.Palette.accent)
                Text("\(cmp.a.name) vs \(cmp.b.name)")
                    .font(DS.Font.mono(10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textPrimary)
                Text(cmp.gitSame ? "same commit" : "different commit")
                    .font(DS.Font.mono(8.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Button {
                    flywheel.experimentComparison = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 12) {
                ForEach(cmp.metricsDelta.prefix(6)) { d in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.metric)
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        let deltaText = d.delta.map { String(format: "%+.3f", $0) } ?? "—"
                        Text(deltaText)
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(pnlColor(d.delta))
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.accent.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.accent.opacity(0.32), lineWidth: 1))
    }

    // MARK: - Expanded Routine DataPrep Workbench

    private var routineDataPrepExpandedWorkbench: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let err = flywheel.dataPrepError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.warning)
                    Text(err)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                    Button("重试") {
                        Task { await flywheel.refreshDataPrep(sshAlias: p620Alias) }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.warning.opacity(0.08)))
            }

            HStack(alignment: .top, spacing: 12) {
                coldSyncCard
                dailyScheduleCard
            }

            dataPrepTriggerPanel

            if let run = flywheel.dataPrep?.activeRun ?? flywheel.dataPrep?.recentRuns.first {
                dataPrepRunProgressCard(run: run, isActive: flywheel.dataPrep?.activeRun?.runID == run.runID)
            }

            hotDatasetsLedgerSection
        }
    }

    private var coldSyncCard: some View {
        let cold = flywheel.dataPrep?.coldSync
        let ready = cold?.coldRootExists == true
        let badgeColor: Color = (cold?.serviceRunning == true)
            ? DS.Palette.running
            : (cold?.timerEnabled == true ? DS.Palette.success : DS.Palette.textTertiary)
        let badgeText: String = (cold?.serviceRunning == true)
            ? "SYNCING"
            : (cold?.timerEnabled == true ? "TIMER ON" : (ready ? "READY" : "OFFLINE"))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionHeader("COLD ARCHIVE WATERMARK")
                Spacer(minLength: 4)
                statusBadge(badgeText, color: badgeColor)
            }

            let watermark: String = {
                if let d = cold?.latestUTCDate {
                    if let h = cold?.latestUTCHour { return "\(d)  \(h):00 UTC" }
                    return d
                }
                return flywheel.isLoadingDataPrep ? "探测中…" : "—"
            }()

            Text(watermark)
                .font(DS.Font.mono(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)

            HStack(spacing: 8) {
                Text(cold?.coldRoot ?? "/cold/orion-market-data/v2-multi-venue")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let next = cold?.nextSyncUTC {
                    Text("下次同步 \(shortTimestamp(next))")
                        .font(DS.Font.mono(8.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                }
            }

            HStack(spacing: 8) {
                binaryBadge(name: "orion-mkt-recorder", present: flywheel.dataPrep?.recorderBin != nil)
                binaryBadge(name: "hft-replay", present: flywheel.dataPrep?.replayBin != nil)
                Spacer()
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func binaryBadge(name: String, present: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(present ? DS.Palette.success : DS.Palette.warning).frame(width: 5, height: 5)
            Text(name)
                .font(DS.Font.mono(8.5))
                .foregroundStyle(DS.Palette.textSecondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
    }

    private var dailyScheduleCard: some View {
        let sched = flywheel.dataPrep?.dailySchedule
        let active = sched?.timerActive == true

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionHeader("DAILY UTC INCREMENTAL TIMER")
                Spacer(minLength: 4)
                statusBadge(
                    active ? "ACTIVE · \(sched?.utcTime ?? schedUTCTime) UTC" : "PAUSED",
                    color: active ? DS.Palette.success : DS.Palette.textTertiary
                )
            }

            HStack(spacing: 8) {
                Toggle("每日自动对前一日 UTC 执行", isOn: $schedEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textPrimary)

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    TextField("00:35", text: $schedUTCTime)
                        .textFieldStyle(.plain)
                        .font(DS.Font.mono(10.5, weight: .semibold))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .frame(width: 46)
                    Text("UTC")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.horizontal, 7)
                .frame(height: 23)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
            }

            HStack(spacing: 8) {
                compactCheckbox(label: "Parquet", isOn: $schedIncludeParquet)
                compactCheckbox(label: "HFTTAPE", isOn: $schedIncludeTape)

                TextField("全部品种（可选如 BTC,ETH）", text: $schedSymbolsText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(9.5))
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(DS.Palette.border, lineWidth: 1))

                Button {
                    let syms = schedSymbolsText
                        .split(separator: ",")
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    Task {
                        await flywheel.saveDataPrepSchedule(
                            sshAlias: p620Alias,
                            enabled: schedEnabled,
                            utcTime: schedUTCTime,
                            includeParquet: schedIncludeParquet,
                            includeTape: schedIncludeTape,
                            symbols: syms
                        )
                    }
                } label: {
                    Text("保存定时")
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.accent.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .disabled(flywheel.isSavingSchedule)
            }

            if let next = sched?.nextTriggerUTC {
                Text("下次触发：\(shortTimestamp(next))")
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var dataPrepTriggerPanel: some View {
        let isBusy = flywheel.isTriggeringDataPrep || flywheel.dataPrep?.activeRun != nil

        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                modeChip(title: "前一日 UTC 增量", selected: !prepUseCustomDate) {
                    prepUseCustomDate = false
                }
                modeChip(title: "指定 UTC 日期", selected: prepUseCustomDate) {
                    prepUseCustomDate = true
                    if prepCustomDateUTC.isEmpty {
                        prepCustomDateUTC = flywheel.dataPrep?.coldSync.latestUTCDate ?? defaultYesterdayUTCString()
                    }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(DS.Palette.border, lineWidth: 1))

            if prepUseCustomDate {
                TextField("YYYY-MM-DD", text: $prepCustomDateUTC)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(10))
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .frame(width: 96, height: 24)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
            }

            TextField("Dataset ID（默认 canonical）", text: $prepDatasetIDOverride)
                .textFieldStyle(.plain)
                .font(DS.Font.mono(9.5))
                .padding(.horizontal, 7)
                .frame(minWidth: 140, maxWidth: 190, minHeight: 24, maxHeight: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

            TextField("品种过滤（留空全量）", text: $prepSymbolsText)
                .textFieldStyle(.plain)
                .font(DS.Font.mono(9.5))
                .padding(.horizontal, 7)
                .frame(minWidth: 120, maxWidth: 170, minHeight: 24, maxHeight: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

            compactCheckbox(label: "Parquet", isOn: $prepIncludeParquet)
            compactCheckbox(label: "HFTTAPE", isOn: $prepIncludeTape)

            Spacer(minLength: 4)

            headerPrimaryButton(
                title: flywheel.dataPrep?.activeRun != nil ? "流水线运行中" : "执行 7 阶段预处理",
                icon: "play.fill",
                spinning: isBusy
            ) {
                let syms = prepSymbolsText
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let dateArg = prepUseCustomDate ? prepCustomDateUTC.trimmingCharacters(in: .whitespacesAndNewlines) : "yesterday"
                Task {
                    await flywheel.triggerDataPrepRun(
                        sshAlias: p620Alias,
                        dateUTC: dateArg,
                        datasetID: prepDatasetIDOverride.isEmpty ? nil : prepDatasetIDOverride,
                        symbols: syms,
                        includeParquet: prepIncludeParquet,
                        includeTape: prepIncludeTape,
                        threads: prepThreads
                    )
                }
            }
            .disabled(isBusy)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func dataPrepRunProgressCard(run: DataPrepRun, isActive: Bool) -> some View {
        let statusColor = runStateColor(run.status)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 6, height: 6)
                sectionHeader(isActive ? "LIVE PIPELINE PROGRESS" : "LATEST PIPELINE RUN")
                Text(run.datasetID)
                    .font(DS.Font.mono(10.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("\(String(run.startUTC.prefix(10))) → \(String(run.endUTC.prefix(10)))")
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 4)
                Text(formatDuration(Int(run.elapsedSecs)))
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                statusBadge(run.status.uppercased(), color: statusColor)
            }

            HStack(spacing: 6) {
                ForEach(run.steps) { step in
                    let sColor = runStateColor(step.status)
                    let running = step.status.lowercased() == "running"
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle().fill(sColor).frame(width: 5, height: 5)
                            Text(step.label)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            if let sec = step.elapsedSecs {
                                Text(formatDuration(Int(sec)))
                                    .font(DS.Font.mono(8))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }
                        }
                        Text(step.error ?? step.detail ?? stepStatusLabel(step.status))
                            .font(DS.Font.mono(8))
                            .foregroundStyle(step.error != nil ? DS.Palette.error : DS.Palette.textTertiary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary.opacity(running ? 0.8 : 0.4)))
                    .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(running ? DS.Palette.running : DS.Palette.border, lineWidth: 1))
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var hotDatasetsLedgerSection: some View {
        let datasets = flywheel.dataPrep?.datasets ?? []

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeader("SEALED HOT DATASETS · /hot/orion-data")
                Spacer()
                Text("\(datasets.count)")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if !datasets.isEmpty {
                VStack(spacing: 0) {
                    ForEach(datasets.prefix(8)) { ds in
                        HStack(spacing: 8) {
                            Text(ds.datasetID)
                                .font(DS.Font.mono(10, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            HStack(spacing: 4) {
                                artifactTag("RAW", active: ds.hasRaw)
                                artifactTag("PARQUET", active: ds.hasParquet)
                                artifactTag("TAPE", active: ds.hasTape, accent: DS.Palette.accent)
                                artifactTag("QA", active: ds.hasQA)
                                artifactTag("GAPS", active: ds.hasGaps)
                            }

                            Text(ds.files.map { "\($0) files" } ?? "—")
                                .font(DS.Font.mono(9))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 82, alignment: .trailing)

                            Text(ds.rows.map { formatCompactCount($0) } ?? "—")
                                .font(DS.Font.mono(9))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 68, alignment: .trailing)

                            Text(ds.bytes.map { formatBytes($0) } ?? "—")
                                .font(DS.Font.mono(9))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 68, alignment: .trailing)

                            statusBadge(ds.sealed ? "SEALED" : "PARTIAL", color: ds.sealed ? DS.Palette.success : DS.Palette.warning)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 29)

                        if ds.id != datasets.prefix(8).last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    // MARK: - Shared UI Atoms & Formatters

    private func kpiCell(label: String, value: String, tone: Color = DS.Palette.textPrimary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(DS.Font.mono(8, weight: .semibold))
                .foregroundStyle(DS.Palette.textTertiary)
                .lineLimit(1)
            Text(value)
                .font(DS.Font.mono(11.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(tone)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.42)))
    }

    private func inlineMetaPill(text: String, dotColor: Color) -> some View {
        HStack(spacing: 4.5) {
            Circle().fill(dotColor).frame(width: 5, height: 5)
            Text(text)
                .font(DS.Font.mono(9, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(DS.Palette.border, lineWidth: 0.8))
    }

    private func statusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(DS.Font.mono(8, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.12)))
    }

    private func artifactTag(_ label: String, active: Bool, accent: Color = DS.Palette.success) -> some View {
        Text(label)
            .font(DS.Font.mono(8, weight: .semibold))
            .foregroundStyle(active ? accent : DS.Palette.textTertiary.opacity(0.55))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 3.5).fill(active ? accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.5)))
    }

    private func emptyBox(_ label: String) -> some View {
        HStack {
            Text(label)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func headerActionButton(
        title: String,
        icon: String,
        spinning: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.68)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(title)
                    .font(DS.Font.mono(9.5, weight: .medium))
            }
            .foregroundStyle(DS.Palette.textPrimary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(spinning)
    }

    private func headerPrimaryButton(
        title: String,
        icon: String,
        spinning: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.68)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(title)
                    .font(DS.Font.mono(9.5, weight: .semibold))
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(spinning ? DS.Palette.accent.opacity(0.6) : DS.Palette.accent))
        }
        .buttonStyle(.plain)
        .disabled(spinning)
    }

    private func modeChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DS.Font.mono(9, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .padding(.horizontal, 7.5)
                .frame(height: 21)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(selected ? DS.Palette.surface : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func compactCheckbox(label: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOn.wrappedValue ? DS.Palette.accent : DS.Palette.textTertiary)
                Text(label)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.mono(9, weight: .semibold))
            .tracking(0.7)
            .foregroundStyle(DS.Palette.textTertiary)
    }

    // MARK: - Sync & Helpers

    private func syncCycleDraftsIfNeeded(_ snap: FlywheelCycleSnapshot?) {
        guard let snap else { return }
        let cyc = snap.activeCycle
        let key = "\(cyc.strategyID):\(cyc.cycleID)"
        guard draftSyncedCycleKey != key else { return }
        draftSyncedCycleKey = key
        bottleneckDraft = cyc.bottleneckSummary
        let blind = cyc.blindOOSDate ?? snap.liveTelemetry.recommendedBlindOOSDate ?? ""
        blindDateDraft = blind
        let rawTrain = cyc.trainDeltaDates.isEmpty ? snap.liveTelemetry.recommendedTrainDeltaDates : cyc.trainDeltaDates
        trainDatesDraft = Set(rawTrain.filter { $0 != blind })
        trainingModeDraft = cyc.parsedTrainingMode
        candidateRunDraft = cyc.candidateRunID ?? snap.microfmHub.candidates.first?.runID ?? ""
        execNoteDraft = cyc.execNote
    }

    private func syncScheduleDraftIfNeeded(_ sched: DataPrepSchedule?) {
        guard let sched, !schedInitialized else { return }
        schedEnabled = sched.enabled
        schedUTCTime = sched.utcTime
        schedIncludeParquet = sched.includeParquet
        schedIncludeTape = sched.includeTape
        schedSymbolsText = sched.symbols.joined(separator: ",")
        schedInitialized = true
    }

    private func openTaskIfAvailable(_ taskRef: String) {
        if let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
            workspace.open(task: task, store: store, placement: .currentPane)
        } else {
            store.beginSelection(taskRef)
            Task { @MainActor in
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    store.wakePolling()
                    await store.refresh()
                    if let found = store.allTasks.first(where: { $0.taskRef == taskRef }) {
                        workspace.open(task: found, store: store, placement: .currentPane)
                        break
                    }
                }
            }
        }
    }

    private func copyValue(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        copiedText = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedText == label { copiedText = nil }
        }
    }

    private func pnlColor(_ value: Double?) -> Color {
        guard let value else { return DS.Palette.textSecondary }
        if value > 0 { return DS.Palette.success }
        if value < 0 { return DS.Palette.error }
        return DS.Palette.textSecondary
    }

    private func formatSignedUSD(_ value: Double) -> String {
        value >= 0
            ? String(format: "+$%.2f", value)
            : String(format: "-$%.2f", abs(value))
    }

    private func formatNetAndBps(usd: Double?, bps: Double?) -> String {
        switch (usd, bps) {
        case let (u?, b?):
            return "\(formatSignedUSD(u)) (\(String(format: "%+.1fbp", b)))"
        case let (u?, nil):
            return formatSignedUSD(u)
        case let (nil, b?):
            return String(format: "%+.2fbp", b)
        case (nil, nil):
            return "—"
        }
    }

    private func formatCompactDecimal(_ value: Double) -> String {
        if abs(value) >= 1_000_000 {
            return String(format: "%.2fM", value / 1_000_000)
        } else if abs(value) >= 1_000 {
            return String(format: "%.1fK", value / 1_000)
        }
        return String(format: "%.1f", value)
    }

    private func formatCompactCount(_ value: UInt64) -> String {
        if value >= 1_000_000_000 {
            return String(format: "%.2fB", Double(value) / 1_000_000_000)
        } else if value >= 1_000_000 {
            return String(format: "%.2fM", Double(value) / 1_000_000)
        } else if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 {
            return String(format: "%.2f GB", b / 1_073_741_824)
        } else if b >= 1_048_576 {
            return String(format: "%.1f MB", b / 1_048_576)
        } else if b >= 1_024 {
            return String(format: "%.0f KB", b / 1_024)
        }
        return "\(bytes) B"
    }

    private func defaultYesterdayUTCString() -> String {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let yesterday = utcCal.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        let fmt = DateFormatter()
        fmt.calendar = utcCal
        fmt.timeZone = utcCal.timeZone
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: yesterday)
    }

    private func shortTimestamp(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 24 ? String(trimmed.prefix(24)) : trimmed
    }

    private func stepStatusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "pending": return "等待中"
        case "running": return "执行中…"
        case "done", "completed": return "已完成"
        case "skipped": return "已跳过"
        case "failed", "error": return "失败"
        default: return status
        }
    }

    private func runStateColor(_ state: String) -> Color {
        switch state.lowercased() {
        case "running": return DS.Palette.running
        case "done", "completed": return DS.Palette.success
        case "failed", "error": return DS.Palette.error
        default: return DS.Palette.textTertiary
        }
    }

    private func verdictColor(_ verdict: String) -> Color {
        switch verdict.uppercased() {
        case "PASS", "PROMOTE", "PROMOTED", "CANDIDATE_READY": return DS.Palette.success
        case "MARGINAL", "CANDIDATE_IMPROVED_HOLD": return DS.Palette.warning
        case "NO_GO", "FAIL", "FAILED", "FALSIFIED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60
        let s = seconds % 60
        return "\(m)m\(s)s"
    }
}
