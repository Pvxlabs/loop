import AppKit
import SwiftUI

/// 5-Stage Closed-Loop Flywheel Console.
///
/// Strict Linear aesthetic: flat surfaces, 1px hairline borders, tabular figures,
/// progressive disclosure per stage instead of dumping every table at once.
struct FlywheelDashboardView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var flywheel = FlywheelStore.shared

    @State private var copiedText: String?
    @State private var confirmStopColab = false
    @State private var confirmTriggerInner = false
    @State private var expandedArmID: String?
    @State private var showReportExcerpt = false
    @State private var expandedExpRef: String?
    @State private var selectedExpTagFilter: String? = nil
    @State private var selectedCompareRefs: [String] = []

    @State private var showRejectComposer = false
    @State private var rejectArmTarget: String?
    @State private var lessonCategory: String = "FALSIFIED"
    @State private var lessonInput: String = ""
    @State private var selectedFailureFilter: String?

    @State private var quickLessonText: String = ""
    @State private var quickLessonCategory: String = "FALSIFIED"

    // Stage 02 DataPrep Trigger & Schedule Draft State
    @State private var prepUseCustomDate = false
    @State private var prepCustomDateUTC = ""
    @State private var prepDatasetIDOverride = ""
    @State private var prepSymbolsText = ""
    @State private var prepIncludeParquet = true
    @State private var prepIncludeTape = true
    @State private var prepThreads = 16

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

    private var strategyTasks: [ObservedTask] {
        store.allTasks
            .filter { task in
                let p = task.projectText.lowercased()
                return p.contains("orion") || p.contains("replay") || p.contains("toxshield") || p.contains("strategy")
            }
            .prefix(12)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            Divider().overlay(DS.Palette.divider)

            if let banner = flywheel.actionBanner {
                actionBannerStrip(banner)
                Divider().overlay(DS.Palette.divider)
            }

            flywheelStageRail

            Divider().overlay(DS.Palette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch flywheel.activeStage {
                    case .sense:
                        stage01SenseAndCruiseView
                    case .dataprep:
                        stage02DataPrepView
                    case .experiment:
                        stage03ExperimentView
                    case .verdict:
                        stage04VerdictView
                    case .distill:
                        stage05DistillView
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
        }
        .onDisappear {
            flywheel.stopPolling()
        }
        .onChange(of: flywheel.dataPrep?.dailySchedule) { _, newSchedule in
            syncScheduleDraftIfNeeded(newSchedule)
        }
        .alert("释放 Colab GPU 运行时？", isPresented: $confirmStopColab) {
            Button("立即释放", role: .destructive) {
                Task { await flywheel.stopColabRuntimes(sshAlias: p620Alias) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(p620Alias) 执行 colab stop --all，终止所有活跃的云端 GPU 会话以停止扣费。")
        }
        .alert("立即运行内环重训流水线？", isPresented: $confirmTriggerInner) {
            Button("启动内环") {
                Task { await flywheel.triggerInnerLoop(sshAlias: p620Alias) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(p620Alias) 后台启动 systemd 内环服务（只读同步东京实盘 → 构建数据集 → Colab GPU 训练 → Gate 1-3 擂台评估，结束后自动执行 colab stop --all）。")
        }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)

            domainSwitcher

            if flywheel.activeDomain == .strategyDev {
                strategyStatusPill
            } else {
                toxshieldStatusControls
            }

            Spacer(minLength: 8)

            if let copiedText {
                Text("已复制 \(copiedText)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.success)
            }

            if flywheel.activeDomain == .toxshield {
                headerActionButton(
                    title: "同步实盘",
                    icon: "arrow.down.circle",
                    spinning: flywheel.isSyncingLive
                ) {
                    Task { await flywheel.syncLiveFeedback(sshAlias: p620Alias) }
                }

                headerActionButton(
                    title: "运行内环",
                    icon: "play.circle",
                    spinning: flywheel.isTriggeringInner
                ) {
                    confirmTriggerInner = true
                }

                headerPrimaryButton(
                    title: "外环自进化",
                    icon: "sparkles",
                    spinning: flywheel.isStartingCampaign
                ) {
                    Task {
                        if let taskRef = await flywheel.startOuterCampaign(
                            sshAlias: p620Alias,
                            focusMode: selectedFailureFilter,
                            monitor: store
                        ) {
                            openTaskIfAvailable(taskRef)
                        }
                    }
                }
            }

            headerActionButton(
                title: "刷新",
                icon: "arrow.clockwise",
                spinning: flywheel.isLoading || flywheel.isLoadingDataPrep || flywheel.isLoadingExperiments || flywheel.isProbingColab
            ) {
                Task {
                    async let a: Void = flywheel.refreshDataPrep(sshAlias: p620Alias)
                    async let e: Void = flywheel.refreshStrategyExperiments(sshAlias: p620Alias)
                    async let b: Void = flywheel.refresh(sshAlias: p620Alias)
                    async let c: Void = store.refreshCruise()
                    async let d: Void = flywheel.probeColab(sshAlias: p620Alias)
                    _ = await (a, e, b, c, d)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private var domainSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(FlywheelDomain.allCases) { domain in
                let selected = flywheel.activeDomain == domain
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        flywheel.activeDomain = domain
                    }
                } label: {
                    Text(domain.displayName)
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

    @ViewBuilder
    private var strategyStatusPill: some View {
        if let dp = flywheel.dataPrep {
            let running = dp.activeRun != nil
            let dotColor: Color = running
                ? DS.Palette.running
                : (dp.dailySchedule.timerActive ? DS.Palette.success : DS.Palette.textTertiary)
            let label: String = {
                if let run = dp.activeRun {
                    return "PREP RUNNING · \(run.currentStep ?? "stage")"
                }
                if dp.dailySchedule.timerActive {
                    return "DAILY \(dp.dailySchedule.utcTime) UTC · ARMED"
                }
                if let d = dp.coldSync.latestUTCDate {
                    return "COLD \(d) \(dp.coldSync.latestUTCHour ?? "")Z"
                }
                return dp.hostReady ? "P620 READY" : "P620 CHECK"
            }()

            HStack(spacing: 5) {
                Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                Text(label)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
    }

    @ViewBuilder
    private var toxshieldStatusControls: some View {
        if let sched = flywheel.snapshot?.scheduler {
            let active = sched.serviceRunning || sched.lockHeld
            let color: Color = active ? DS.Palette.running : (sched.timerEnabled ? DS.Palette.success : DS.Palette.textTertiary)
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 5, height: 5)
                Text(active ? "INNER RUNNING" : "00:25 UTC · \(sched.countdownText)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
        }

        if let runs = flywheel.snapshot?.runs, !runs.isEmpty {
            Menu {
                ForEach(runs) { r in
                    Button {
                        flywheel.selectRun(r.runID)
                    } label: {
                        HStack {
                            Text("\(r.runID) · \(r.winnerArm ?? r.verdict)")
                            if r.runID == flywheel.selectedRun?.runID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(flywheel.selectedRun?.runID ?? "选择批次")
                        .font(DS.Font.mono(10, weight: .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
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

    // MARK: - 5-Stage Closed-Loop Flow Rail

    private var flywheelStageRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Array(FlywheelStage.allCases.enumerated()), id: \.element.id) { idx, stage in
                    stageNodeCard(stage)
                    if idx < FlywheelStage.allCases.count - 1 {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary.opacity(0.75))
                    }
                }
            }

            // Closed-loop feedback arc indicator
            HStack(spacing: 6) {
                Image(systemName: "arrow.uturn.left")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent.opacity(0.85))
                Text("闭环反哺链路：05 沉淀与反哺（已证伪禁区 · 有效规律 · 实盘漂移）→ 自动注入 01 感知与巡航，驱动下一轮实验")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.38)))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 11)
        .background(DS.Palette.surface)
    }

    private func stageNodeCard(_ stage: FlywheelStage) -> some View {
        let selected = flywheel.activeStage == stage
        let badge = stageBadge(for: stage)

        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                flywheel.activeStage = stage
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(stage.indexBadge)
                        .font(DS.Font.mono(9, weight: .bold))
                        .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)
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

                Text(stage.subtitle)
                    .font(DS.Font.mono(8.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? DS.Palette.accent.opacity(0.08) : DS.Palette.surfaceSecondary.opacity(0.42))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? DS.Palette.accent.opacity(0.65) : DS.Palette.border, lineWidth: selected ? 1.25 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func stageBadge(for stage: FlywheelStage) -> (text: String, color: Color) {
        switch stage {
        case .sense:
            if !store.cruiseRunningCapsules.isEmpty {
                return ("巡航中", DS.Palette.running)
            }
            let cnt = pendingCruiseProposals.count
            return cnt > 0 ? ("\(cnt) 提案", DS.Palette.accent) : ("待命", DS.Palette.textTertiary)

        case .dataprep:
            if flywheel.activeDomain == .strategyDev {
                if flywheel.dataPrep?.activeRun != nil {
                    return ("RUNNING", DS.Palette.running)
                }
                let sealed = flywheel.dataPrep?.datasets.filter(\.sealed).count ?? 0
                return sealed > 0 ? ("\(sealed) Sealed", DS.Palette.success) : ("未就绪", DS.Palette.textTertiary)
            } else {
                let rds = flywheel.snapshot?.liveChampion.roundsTotal ?? 0
                return rds > 0 ? ("\(rds) rds", DS.Palette.success) : ("同步", DS.Palette.textTertiary)
            }

        case .experiment:
            if flywheel.activeDomain == .strategyDev {
                let running = strategyTasks.filter { store.status(of: $0) == .running }.count
                return running > 0 ? ("\(running) 运行", DS.Palette.running) : ("\(strategyTasks.count) 记录", DS.Palette.textSecondary)
            } else {
                let bc = flywheel.snapshot?.badCases.count ?? 0
                return bc > 0 ? ("\(bc) 靶点", DS.Palette.warning) : ("IDLE", DS.Palette.textTertiary)
            }

        case .verdict:
            if flywheel.activeDomain == .strategyDev {
                let tapeCount = flywheel.dataPrep?.datasets.filter(\.hasTape).count ?? 0
                return tapeCount > 0 ? ("\(tapeCount) Tape", DS.Palette.success) : ("OOS 门禁", DS.Palette.textSecondary)
            } else {
                let v = flywheel.selectedRun?.verdict ?? "IDLE"
                return (v, verdictColor(v))
            }

        case .distill:
            let count = flywheel.snapshot?.memory.count ?? 0
            return count > 0 ? ("\(count) 规律", DS.Palette.accent) : ("共享记忆", DS.Palette.textSecondary)
        }
    }

    // MARK: - Stage 01 · 感知与巡航 (Sense & Cruise)

    private var stage01SenseAndCruiseView: some View {
        let isCruising = !store.cruiseRunningCapsules.isEmpty
        let targetCapsule = flywheel.activeDomain == .strategyDev ? "strategy-dev" : "auto"
        let proposals = pendingCruiseProposals

        return VStack(alignment: .leading, spacing: 14) {
            // Cruise 2.0 Multi-Lane Control Strip (Linear zero-subtitle density)
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    sectionHeader("CRUISE 2.0 · 自动巡航")
                    let modeBadge: String = {
                        guard store.cruiseConfig.autoIdleEnabled else { return "MANUAL" }
                        switch store.cruiseConfig.frequency.lowercased() {
                        case "continuous": return "CONTINUOUS 15M"
                        case "hourly": return "HOURLY"
                        case "daily": return "DAILY"
                        default: return "IDLE AUTO"
                        }
                    }()
                    Text(modeBadge)
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(store.cruiseConfig.autoIdleEnabled ? DS.Palette.success : DS.Palette.textTertiary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill((store.cruiseConfig.autoIdleEnabled ? DS.Palette.success : DS.Palette.textTertiary).opacity(0.12)))

                    let latestTelemetry = store.cruiseLastRuns.values
                        .sorted { $0.ranAt > $1.ranAt }
                        .compactMap { $0.lanes?.compactMetricsText }
                        .first
                    if let latestTelemetry {
                        Text(latestTelemetry)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                    }
                }

                Spacer(minLength: 10)

                HStack(spacing: 6) {
                    Menu {
                        Button("强制全车道 (All)") {
                            Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "auto") }
                        }
                        Divider()
                        Button("记忆自愈 (Hygiene)") {
                            Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "hygiene") }
                        }
                        Button("技能反刍 (Rumination)") {
                            Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "rumination") }
                        }
                        Button("演进提案 (Proposal)") {
                            Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "proposal") }
                        }
                    } label: {
                        Text("车道")
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(isCruising)

                    headerPrimaryButton(
                        title: isCruising ? "巡航中…" : "立即巡航",
                        icon: "radar",
                        spinning: isCruising
                    ) {
                        Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "auto") }
                    }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            // Pending Proposals List
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    sectionHeader("PENDING PROPOSALS · 待决策提案")
                    Text("\(proposals.count)")
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.accent)
                    Spacer()
                }

                if proposals.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text("当前无待审巡航提案 — 点击右上「立即巡航」可主动触发一次内/外循环扫描。")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                        Spacer()
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
                } else {
                    VStack(spacing: 8) {
                        ForEach(proposals) { prop in
                            cruiseProposalCard(prop)
                        }
                    }
                }
            }

            if flywheel.activeDomain == .toxshield, let snap = flywheel.snapshot {
                badCasesSection(snap: snap)
            }
        }
    }

    private func cruiseProposalCard(_ proposal: CruiseProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(proposal.title)
                    .interfaceFont(size: 12.5, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(2)

                Spacer(minLength: 8)

                Text(proposal.displayType)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.12)))

                Text(proposal.capsuleId)
                    .font(DS.Font.mono(8.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            }

            Text(proposal.displayImpact)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                if let url = proposal.validSourceURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 9.5, weight: .medium))
                            Text("来源：\(proposal.displaySourceLabel)")
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DS.Palette.accent)
                    }
                    .buttonStyle(.plain)
                    .help(url.absoluteString)
                }

                Spacer(minLength: 8)

                Button("忽略") {
                    Task { await store.decideCruiseProposal(id: proposal.id, decision: "dismiss") }
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .medium))
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))

                let isLearning = store.learningProposalID == proposal.id
                Button {
                    Task { _ = await store.learnSkillFromCruiseProposal(proposal, sshAlias: p620Alias) }
                } label: {
                    HStack(spacing: 4) {
                        if isLearning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        Text(isLearning ? "学习中…" : "学成技能")
                    }
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .medium))
                .foregroundStyle(DS.Palette.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 0.8))
                .disabled(isLearning)

                Button {
                    _ = GeminiReviewHandoff.sendToGemini(proposal)
                    copiedText = "提案 → Gemini"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        if copiedText == "提案 → Gemini" { copiedText = nil }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Gemini 审查")
                    }
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .medium))
                .foregroundStyle(DS.Palette.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 0.8))
                .help("复制提案上下文并切到 Gemini（⌘V 粘贴审查）")

                Button("采纳并进入实验") {
                    adoptCruiseProposal(proposal)
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.accent))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func adoptCruiseProposal(_ proposal: CruiseProposal) {
        let draft = store.stageAdoptedCruiseProposal(proposal)
        _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
        workspace.openNewChat(placement: .currentPane)
        Task {
            await store.decideCruiseProposal(id: proposal.id, decision: "adopt")
        }
    }

    // MARK: - Stage 02 · 数据预处理 (Data Prep: stage → gaps → convert → qa → seal → HFTTAPE)

    @ViewBuilder
    private var stage02DataPrepView: some View {
        if flywheel.activeDomain == .toxshield {
            if let snap = flywheel.snapshot {
                liveRollupAndDriftStrip(live: snap.liveChampion)
                if let run = flywheel.selectedRun {
                    pipelineStrip(run: run)
                }
                HStack(spacing: 8) {
                    Text("策略底层行情底座与 Strategy Dev 共享 P620 `/hot/orion-data/` 预处理流水线。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                    Button("切换至 Strategy Dev 数据预处理 →") {
                        flywheel.activeDomain = .strategyDev
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.4)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                toxshieldEmptyOrError
            }
        } else {
            strategyDataPrepWorkbench
        }
    }

    private var strategyDataPrepWorkbench: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let err = flywheel.dataPrepError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.warning)
                    Text(err)
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                    Button("重试") {
                        Task { await flywheel.refreshDataPrep(sshAlias: p620Alias) }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.warning.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.warning.opacity(0.3), lineWidth: 1))
            }

            // 1. Cold Sync Watermark + Daily UTC Schedule
            HStack(alignment: .top, spacing: 12) {
                coldSyncCard
                dailyScheduleCard
            }

            // 2. One-click Trigger Panel
            dataPrepTriggerPanel

            // 3. Live 6-Stage Pipeline Progress (active run or latest run)
            if let run = flywheel.dataPrep?.activeRun ?? flywheel.dataPrep?.recentRuns.first {
                dataPrepRunProgressCard(run: run, isActive: flywheel.dataPrep?.activeRun?.runID == run.runID)
            }

            // 4. Sealed Hot Datasets Ledger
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

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("COLD ARCHIVE WATERMARK")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                Text(badgeText)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(badgeColor.opacity(0.12)))
            }

            let watermark: String = {
                if let d = cold?.latestUTCDate {
                    if let h = cold?.latestUTCHour {
                        return "\(d)  \(h):00 UTC"
                    }
                    return d
                }
                return flywheel.isLoadingDataPrep ? "探测中…" : "—"
            }()

            Text(watermark)
                .font(DS.Font.mono(13.5, weight: .semibold))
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
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                binaryBadge(name: "orion-mkt-recorder", present: flywheel.dataPrep?.recorderBin != nil)
                binaryBadge(name: "hft-replay", present: flywheel.dataPrep?.replayBin != nil)
                Spacer()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.48)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func binaryBadge(name: String, present: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(present ? DS.Palette.success : DS.Palette.warning)
                .frame(width: 5, height: 5)
            Text(name)
                .font(DS.Font.mono(8.5))
                .foregroundStyle(DS.Palette.textSecondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 0.8))
    }

    private var dailyScheduleCard: some View {
        let sched = flywheel.dataPrep?.dailySchedule
        let active = sched?.timerActive == true

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("DAILY UTC INCREMENTAL TIMER")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                Text(active ? "ACTIVE · \(sched?.utcTime ?? schedUTCTime) UTC" : "PAUSED")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(active ? DS.Palette.success : DS.Palette.textTertiary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill((active ? DS.Palette.success : DS.Palette.textTertiary).opacity(0.12)))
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
                        .multilineTextAlignment(.center)
                        .frame(width: 46)
                    Text("UTC")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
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
                    .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.surface))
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
                    HStack(spacing: 4) {
                        if flywheel.isSavingSchedule {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        }
                        Text("保存定时")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.accent.opacity(0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(DS.Palette.accent.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(flywheel.isSavingSchedule)
            }

            if let next = sched?.nextTriggerUTC {
                Text("下次触发：\(shortTimestamp(next))")
                    .font(DS.Font.mono(8.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.48)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var dataPrepTriggerPanel: some View {
        let isBusy = flywheel.isTriggeringDataPrep || flywheel.dataPrep?.activeRun != nil

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                sectionHeader("ONE-CLICK PIPELINE TRIGGER · 7 阶段增量预处理")
                Text("Stage → Gaps → Parquet → QA → Seal → HFTTAPE → 合并与淘汰")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
            }

            HStack(spacing: 8) {
                // Window Mode Switcher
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
                        .padding(.horizontal, 7)
                        .frame(width: 96, height: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                }

                TextField("Dataset ID（留空默认 canonical）", text: $prepDatasetIDOverride)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(9.5))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 150, maxWidth: 210, minHeight: 24, maxHeight: 24)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

                TextField("品种过滤（留空全量，如 BTC,ETH）", text: $prepSymbolsText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(9.5))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 130, maxWidth: 190, minHeight: 24, maxHeight: 24)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

                compactCheckbox(label: "Parquet", isOn: $prepIncludeParquet)
                compactCheckbox(label: "HFTTAPE", isOn: $prepIncludeTape)

                Spacer(minLength: 4)

                Button {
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
                } label: {
                    HStack(spacing: 5) {
                        if isBusy {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        Text(flywheel.dataPrep?.activeRun != nil ? "流水线运行中" : "一键预处理")
                            .font(DS.Font.mono(10, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isBusy ? DS.Palette.accent.opacity(0.55) : DS.Palette.accent))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func dataPrepRunProgressCard(run: DataPrepRun, isActive: Bool) -> some View {
        let statusColor = runStateColor(run.status)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 6.5, height: 6.5)
                Text(isActive ? "LIVE PIPELINE PROGRESS" : "LATEST PIPELINE RUN")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text(run.datasetID)
                    .font(DS.Font.mono(11, weight: .semibold))
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("\(String(run.startUTC.prefix(10))) → \(String(run.endUTC.prefix(10)))")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
                if !run.symbols.isEmpty {
                    Text(run.symbols.joined(separator: ","))
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 4)
                Text(formatDuration(Int(run.elapsedSecs)))
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                Text(run.status.uppercased())
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(statusColor.opacity(0.12)))
            }

            HStack(spacing: 8) {
                ForEach(run.steps) { step in
                    let sColor = runStateColor(step.status)
                    let running = step.status.lowercased() == "running"
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            if running {
                                ProgressView().controlSize(.mini).scaleEffect(0.55)
                            } else {
                                Circle().fill(sColor).frame(width: 5.5, height: 5.5)
                            }
                            Text(step.label)
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            if let sec = step.elapsedSecs {
                                Text(formatDuration(Int(sec)))
                                    .font(DS.Font.mono(8.5))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }
                        }
                        Text(step.error ?? step.detail ?? stepStatusLabel(step.status))
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(step.error != nil ? DS.Palette.error : DS.Palette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(running ? 0.8 : 0.4)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(running ? DS.Palette.running : DS.Palette.border, lineWidth: 1))
                }
            }

            if let err = run.error, !err.isEmpty {
                Text("错误详情：\(err)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.error)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(isActive ? DS.Palette.running.opacity(0.6) : DS.Palette.border, lineWidth: 1))
    }

    private var hotDatasetsLedgerSection: some View {
        let datasets = flywheel.dataPrep?.datasets ?? []

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("SEALED HOT DATASETS · /hot/orion-data/")
                Text("已封装就绪的本地热数据与 HFTTAPE 回放磁带缓存")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Text("\(datasets.count)")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if datasets.isEmpty {
                HStack(spacing: 8) {
                    Text(flywheel.isLoadingDataPrep ? "正在扫描 P620 热数据集…" : "暂无热数据集 — 点击上方「一键预处理」即可生成首个 Sealed + HFTTAPE 数据集。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("DATASET").frame(maxWidth: .infinity, alignment: .leading)
                        Text("ARTIFACTS").frame(width: 215, alignment: .leading)
                        Text("FILES").frame(width: 58, alignment: .trailing)
                        Text("ROWS").frame(width: 82, alignment: .trailing)
                        Text("SIZE").frame(width: 68, alignment: .trailing)
                        Text("STATUS").frame(width: 70, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 12)
                    .frame(height: 27)
                    .background(DS.Palette.surfaceSecondary.opacity(0.7))

                    Divider().overlay(DS.Palette.divider)

                    ForEach(datasets.prefix(20)) { ds in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(ds.datasetID)
                                    .font(DS.Font.mono(10.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                                if let s = ds.windowStartUTC, let e = ds.windowEndUTC {
                                    Text("\(String(s.prefix(10))) → \(String(e.prefix(10)))")
                                        .font(DS.Font.mono(8.5))
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            HStack(spacing: 4) {
                                artifactTag("RAW", active: ds.hasRaw)
                                artifactTag("PARQUET", active: ds.hasParquet)
                                artifactTag("TAPE", active: ds.hasTape, accent: DS.Palette.accent)
                                artifactTag("QA", active: ds.hasQA)
                                artifactTag("GAPS", active: ds.hasGaps)
                            }
                            .frame(width: 215, alignment: .leading)

                            Text(ds.files.map { "\($0)" } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 58, alignment: .trailing)

                            Text(ds.rows.map { formatCompactCount($0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 82, alignment: .trailing)

                            Text(ds.bytes.map { formatBytes($0) } ?? "—")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 68, alignment: .trailing)

                            let sColor = ds.sealed ? DS.Palette.success : DS.Palette.warning
                            Text(ds.sealed ? "SEALED" : "PARTIAL")
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(sColor)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(sColor.opacity(0.12)))
                                .frame(width: 70, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)

                        if ds.id != datasets.prefix(20).last?.id {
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

    private func artifactTag(_ label: String, active: Bool, accent: Color = DS.Palette.success) -> some View {
        Text(label)
            .font(DS.Font.mono(8, weight: .semibold))
            .foregroundStyle(active ? accent : DS.Palette.textTertiary.opacity(0.55))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 3.5).fill(active ? accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.5)))
    }

    // MARK: - Stage 03 · 假说与实验 (Hypothesize & Run)

    @ViewBuilder
    private var stage03ExperimentView: some View {
        if flywheel.activeDomain == .toxshield {
            if let snap = flywheel.snapshot {
                badCasesSection(snap: snap)
                campaignsSection(campaigns: snap.campaigns)
                experimentLedgerSection(exps: snap.experiments)
            } else {
                toxshieldEmptyOrError
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        sectionHeader("HYPOTHESIZE & RUN · 策略实验台账与会话")
                        Text("所有通过 loop-exp run 启动的回测、扫描与 OOS 实验会自动汇入此台账，支持跨实验对比与一键定标。")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    Spacer()
                    headerPrimaryButton(title: "发起策略实验", icon: "plus.bubble") {
                        workspace.openNewChat(placement: .currentPane)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))

                strategyExpLedgerSection

                if strategyTasks.isEmpty {
                    Text("暂无关联策略研发会话 — 可在 Stage 01 采纳巡航提案，或点击右上「发起策略实验」。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
                } else {
                    VStack(spacing: 0) {
                        ForEach(strategyTasks) { task in
                            let st = store.status(of: task)
                            let stColor: Color = {
                                switch st {
                                case .running: return DS.Palette.running
                                case .completed: return DS.Palette.success
                                case .failed, .blocked: return DS.Palette.error
                                default: return DS.Palette.textTertiary
                                }
                            }()
                            HStack(spacing: 10) {
                                Circle().fill(stColor).frame(width: 6, height: 6)
                                Text(store.threadTitle(for: task))
                                    .font(DS.Font.mono(10.5, weight: .medium))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(task.projectText)
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                                Text(task.hostText)
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Button("打开会话") {
                                    workspace.open(task: task, store: store, placement: .currentPane)
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.accent)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            if task.id != strategyTasks.last?.id {
                                Divider().overlay(DS.Palette.divider.opacity(0.6))
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    // MARK: - Stage 04 · 门禁与裁决 (Verify & Verdict)

    @ViewBuilder
    private var stage04VerdictView: some View {
        if flywheel.activeDomain == .toxshield {
            if let snap = flywheel.snapshot {
                kpiStrip(snap: snap, run: flywheel.selectedRun)
                if let run = flywheel.selectedRun {
                    pipelineStrip(run: run)
                    arenaSection(run: run, live: snap.liveChampion)
                }
            } else {
                toxshieldEmptyOrError
            }
        } else {
            let sealedWithTape = flywheel.dataPrep?.datasets.filter { $0.sealed && $0.hasTape } ?? []
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader("STRATEGY VERIFICATION GATES · 严格晋升门禁")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 10)], spacing: 10) {
                        kpiCard(
                            label: "GATE 1 · TAPE & DATA INTEGRITY",
                            value: "\(sealedWithTape.count) 个就绪",
                            subline: "已封装 _SEALED + HFTTAPE 回放磁带缓存",
                            accent: sealedWithTape.isEmpty ? DS.Palette.warning : DS.Palette.success,
                            badge: sealedWithTape.isEmpty ? "NEED PREP" : "READY"
                        )
                        kpiCard(
                            label: "GATE 2 · STRICT OOS REPLAY",
                            value: "1.2ms / 2.5ms",
                            subline: "多延迟敏感性 + 零未来函数逐笔撮合校验",
                            accent: DS.Palette.accent,
                            badge: "CONTRACT"
                        )
                        kpiCard(
                            label: "GATE 3 · LIVE ALIGNMENT",
                            value: flywheel.snapshot?.liveChampion.drift.state ?? "MONITORING",
                            subline: flywheel.snapshot?.liveChampion.drift.summary ?? "对齐实盘与回测净值基点差",
                            accent: driftColor(flywheel.snapshot?.liveChampion.drift.state ?? "HEALTHY"),
                            badge: "LIVE REF"
                        )
                    }
                }

                if let snap = flywheel.snapshot, let run = flywheel.selectedRun {
                    arenaSection(run: run, live: snap.liveChampion)
                }
            }
        }
    }

    // MARK: - Stage 05 · 沉淀与反哺 (Promote & Distill)

    @ViewBuilder
    private var stage05DistillView: some View {
        let capsule = store.capsules.first { $0.id == "strategy-dev" }
        VStack(alignment: .leading, spacing: 14) {
            if flywheel.activeDomain == .strategyDev, let cap = capsule {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        sectionHeader("STRATEGY-DEV CAPSULE · 领域知识沉淀")
                        Spacer()
                        Button("前往 Memory 完整视图 →") {
                            workspace.openMemory(placement: .currentPane)
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.accent)
                    }
                    Text(cap.description)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    HStack(spacing: 6) {
                        ForEach(cap.repos, id: \.self) { repo in
                            Text(repo)
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 0.8))
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            }

            if let snap = flywheel.snapshot {
                memorySection(items: snap.memory, currentRunID: flywheel.selectedRun?.runID)
            } else {
                toxshieldEmptyOrError
            }
        }
    }

    @ViewBuilder
    private var toxshieldEmptyOrError: some View {
        if let error = flywheel.errorMessage, flywheel.snapshot == nil {
            errorState(error)
        } else if flywheel.snapshot == nil && flywheel.isLoading {
            loadingState
        } else {
            Text("暂无 ToxShield 飞轮快照数据")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .padding(20)
        }
    }

    // MARK: - Preserved ToxShield Components

    private func headerActionButton(title: String,
                                    icon: String,
                                    spinning: Bool = false,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon).font(.system(size: 10.5, weight: .medium))
                }
                Text(title).font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(spinning)
    }

    private func headerPrimaryButton(title: String,
                                     icon: String,
                                     spinning: Bool = false,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon).font(.system(size: 10.5, weight: .semibold))
                }
                Text(title).font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.accent))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(spinning)
    }

    private func modeChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DS.Font.mono(9.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? DS.Palette.surface : Color.clear))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func compactCheckbox(label: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: 10.5))
                    .foregroundStyle(isOn.wrappedValue ? DS.Palette.accent : DS.Palette.textTertiary)
                Text(label)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.surfaceSecondary.opacity(0.6)))
            .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(DS.Palette.border, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func kpiStrip(snap: FlywheelSnapshot, run: FlywheelRun?) -> some View {
        let live = snap.liveChampion
        let post = live.postDeploy.rounds > 0 ? live.postDeploy : live.latestDay
        let drift = live.drift
        let winnerRow = run?.winnerRow

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 205), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            kpiCard(
                label: "LIVE CHAMPION",
                value: live.arm,
                subline: String(format: "%@ · $%+.3f (%+.2f bp) · %d rds / %d stops",
                                live.postDeploy.rounds > 0 ? "上线后" : live.latestDay.windowLabel,
                                post.netPnlUSD, post.meanNetBp, post.rounds, post.stops),
                accent: DS.Palette.success,
                badge: "LIVE"
            )

            kpiCard(
                label: "LIVE ↔ REPLAY DRIFT",
                value: String(format: "%+.2f bp vs %+.2f bp", drift.liveNetBps, drift.replayNetBps),
                subline: "特征快照 \(live.toxSnapshotsTotal) 条 · Maker 平仓 \(String(format: "%.0f%%", post.makerExitPct))",
                accent: driftColor(drift.state),
                badge: "\(drift.state) (\(String(format: "%+.2f", drift.deltaBps)) bp)"
            )

            kpiCard(
                label: "ARENA CHALLENGER",
                value: run?.winnerArm ?? "Pending",
                subline: {
                    if let w = winnerRow {
                        let deltaTxt = run?.deltaVsLiveUSD.map { String(format: "vs LIVE %+.4f$", $0) } ?? ""
                        return String(format: "OOS $%.4f (%+.2f bp) %@", w.meanOOSNetUSD, w.meanOOSNetBps, deltaTxt)
                    }
                    return "等待评估结果"
                }(),
                accent: verdictColor(run?.verdict ?? "PENDING"),
                badge: run?.verdict ?? "IDLE"
            )

            colabSentinelCard(run: run)
        }
    }

    private func kpiCard(label: String, value: String, subline: String, accent: Color, badge: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(label)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                Text(badge)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.12)))
                    .lineLimit(1)
            }
            Text(value)
                .font(DS.Font.mono(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(subline)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func colabSentinelCard(run: FlywheelRun?) -> some View {
        let liveCU = flywheel.colabSentinel?.balanceCU ?? run?.colabUsage?.balanceAfterCU
        let active = flywheel.colabSentinel?.activeAssignments ?? run?.colabUsage?.finalActiveAssignments
        let leaking = (active ?? 0) > 0
        let accent: Color = leaking ? DS.Palette.error : DS.Palette.success

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("COLAB GPU")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                if leaking {
                    Button {
                        confirmStopColab = true
                    } label: {
                        Text(flywheel.isStoppingColab ? "STOPPING" : "STOP (\(active ?? 0))")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.error)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(active == nil ? "PROBING" : "0 ACTIVE")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(active == nil ? DS.Palette.textTertiary : accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill((active == nil ? DS.Palette.textTertiary : accent).opacity(0.12)))
                }
            }
            Text(liveCU.map { String(format: "%.2f CU", $0) } ?? "—")
                .font(DS.Font.mono(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
            Text(run?.colabUsage?.cuDelta.map { String(format: "单轮消耗 %.2f CU · %@", $0, run?.colabUsage?.sessionShape ?? "L4") } ?? "退出自动执行 colab stop --all")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(leaking ? DS.Palette.error.opacity(0.45) : DS.Palette.border, lineWidth: 1))
    }

    private func liveRollupAndDriftStrip(live: FlywheelLiveChampion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(driftColor(live.drift.state)).frame(width: 6, height: 6)
                Text(live.versionLabel)
                    .font(DS.Font.mono(10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("·").foregroundStyle(DS.Palette.textTertiary)
                Text(live.drift.summary)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                ForEach(live.modelSHAs.keys.sorted(), id: \.self) { sym in
                    if let sha = live.modelSHAs[sym] {
                        Button {
                            copyValue(sha, label: "LIVE \(sym)")
                        } label: {
                            Text("\(sym):\(sha.prefix(7))")
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !live.dailyRollups.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(live.dailyRollups.prefix(6)) { day in
                            HStack(spacing: 6) {
                                Text(String(day.date.suffix(5)))
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                Text(String(format: "$%+.2f", day.netPnlUSD))
                                    .font(DS.Font.mono(9.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(day.netPnlUSD >= 0 ? DS.Palette.success : DS.Palette.warning)
                                Text(String(format: "%+.1fbp", day.meanNetBp))
                                    .font(DS.Font.mono(9))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textSecondary)
                                Text("\(day.rounds)r/\(day.stops)s")
                                    .font(DS.Font.mono(8.5))
                                    .monospacedDigit()
                                    .foregroundStyle(day.stops == 0 ? DS.Palette.success : DS.Palette.textTertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func pipelineStrip(run: FlywheelRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("INNER PIPELINE")
                if let ts = run.updatedAtUTC {
                    Text(ts).font(DS.Font.mono(9.5)).foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer()
                if run.gate1TotalCount > 0 {
                    let g1OK = run.gate1PassCount == run.gate1TotalCount
                    Text("GATE 1 GOLDEN \(run.gate1PassCount)/\(run.gate1TotalCount)")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(g1OK ? DS.Palette.success : DS.Palette.error)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill((g1OK ? DS.Palette.success : DS.Palette.error).opacity(0.12)))
                }
            }

            HStack(spacing: 8) {
                ForEach(run.steps) { step in
                    let color = runStateColor(step.state)
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(step.label)
                            .font(DS.Font.mono(10, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let sec = step.elapsedSec {
                            Text(step.reused ? "cached" : formatDuration(Int(sec)))
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.Palette.surfaceSecondary.opacity(0.4)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(step.state.lowercased() == "running" ? DS.Palette.running : DS.Palette.border, lineWidth: 1))
                }
            }
        }
    }

    private func arenaSection(run: FlywheelRun, live: FlywheelLiveChampion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("CHAMPION VS CHALLENGERS ARENA")
                Text("\(run.oosWindowLabel) · \(run.multidayWindowLabel) · 点击任意行查看分品种拆解")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                if run.reportExcerpt != nil {
                    Button {
                        showReportExcerpt.toggle()
                    } label: {
                        Text(showReportExcerpt ? "收起报告摘要" : "查看归因摘要")
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if run.arms.isEmpty {
                Text("当前批次尚无擂台回测结果")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.35)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("ARM").frame(maxWidth: .infinity, alignment: .leading)
                        Text("1.2ms OOS").frame(width: 82, alignment: .trailing)
                        Text("2.5ms OOS").frame(width: 82, alignment: .trailing)
                        Text("4D MEAN").frame(width: 82, alignment: .trailing)
                        Text("MEAN bps").frame(width: 74, alignment: .trailing)
                        Text("RESCUED").frame(width: 90, alignment: .trailing)
                        Text("ROLE").frame(width: 74, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(DS.Palette.surfaceSecondary.opacity(0.7))

                    Divider().overlay(DS.Palette.divider)

                    ForEach(run.arms) { row in
                        arenaArmRowView(row: row, run: run)
                        if row.id != run.arms.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }

                    if let winner = run.winnerRow, !winner.isLiveChampion {
                        Divider().overlay(DS.Palette.divider)
                        promotionGateFooter(run: run, winner: winner)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if showReportExcerpt, let excerpt = run.reportExcerpt {
                Text(excerpt)
                    .font(DS.Font.mono(10))
                    .foregroundStyle(DS.Palette.codeLogText)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
        }
    }

    private func arenaArmRowView(row: FlywheelArmRow, run: FlywheelRun) -> some View {
        let isExpanded = expandedArmID == "\(run.runID):\(row.arm)"
        let rColor = roleColor(row.role)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(row.isWinner ? DS.Palette.success : (row.isLiveChampion ? DS.Palette.accent : DS.Palette.border))
                        .frame(width: 5.5, height: 5.5)
                    Text(row.arm)
                        .font(DS.Font.mono(10.5, weight: (row.isWinner || row.isLiveChampion) ? .semibold : .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(row.net12ms.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.net12ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                    .frame(width: 82, alignment: .trailing)

                Text(row.net25ms.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.net25ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                    .frame(width: 82, alignment: .trailing)

                Text(row.multidayMeanNetUSD.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.multidayMeanNetUSD ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                    .frame(width: 82, alignment: .trailing)

                Text(String(format: "%+.3f", row.meanOOSNetBps))
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(row.meanOOSNetBps >= 0 ? DS.Palette.success : DS.Palette.warning)
                    .frame(width: 74, alignment: .trailing)

                Text(row.rescuedSummaryText)
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 90, alignment: .trailing)

                Text(row.role)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(rColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(rColor.opacity(0.12)))
                    .frame(width: 74, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(row.isWinner ? DS.Palette.success.opacity(0.04) : (row.isLiveChampion ? DS.Palette.accent.opacity(0.035) : Color.clear))
            .contentShape(Rectangle())
            .onTapGesture {
                let key = "\(run.runID):\(row.arm)"
                expandedArmID = (expandedArmID == key) ? nil : key
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 16) {
                        ForEach(row.perSymbol) { sym in
                            HStack(spacing: 6) {
                                Text(sym.symbol)
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                Text("1.2ms \(sym.net12ms.map { String(format: "$%+.4f", $0) } ?? "—")")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle((sym.net12ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                                Text("2.5ms \(sym.net25ms.map { String(format: "$%+.4f", $0) } ?? "—")")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle((sym.net25ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                                if let mk = sym.makerPct {
                                    Text(String(format: "Maker %.1f%%", mk))
                                        .font(DS.Font.mono(9))
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                if let st = sym.stops12ms {
                                    Text("\(st) stops")
                                        .font(DS.Font.mono(9))
                                        .foregroundStyle(st == 0 ? DS.Palette.success : DS.Palette.warning)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                        }
                        if let dd = row.maxDDUSD {
                            Text(String(format: "MaxDD $%.3f", dd))
                                .font(DS.Font.mono(9.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        Spacer()
                    }

                    if row.isWinner && !run.featureGains.isEmpty {
                        ForEach(run.featureGains.keys.sorted(), id: \.self) { sym in
                            if let feats = run.featureGains[sym] {
                                Text("Top Features (\(sym)): \(feats.joined(separator: " · "))")
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(DS.Palette.surfaceSecondary.opacity(0.35))
            }
        }
    }

    private func promotionGateFooter(run: FlywheelRun, winner: FlywheelArmRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("PROMOTION GATE")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)

                ForEach(run.winnerSHAs.keys.sorted(), id: \.self) { sym in
                    if let sha = run.winnerSHAs[sym] {
                        Button {
                            copyValue(sha, label: "\(sym) SHA")
                        } label: {
                            HStack(spacing: 4) {
                                Text(sym).font(DS.Font.mono(9, weight: .semibold)).foregroundStyle(DS.Palette.textSecondary)
                                Text(String(sha.prefix(10))).font(DS.Font.mono(9)).foregroundStyle(DS.Palette.textTertiary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    rejectArmTarget = winner.arm
                    lessonCategory = "FALSIFIED"
                    showRejectComposer.toggle()
                } label: {
                    Text("驳回并记入禁区")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.warning)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.warning.opacity(0.10)))
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        if let taskRef = await flywheel.launchPromotionPreflightTask(
                            sshAlias: p620Alias,
                            run: run,
                            arm: winner,
                            monitor: store
                        ) {
                            openTaskIfAvailable(taskRef)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.shield").font(.system(size: 10, weight: .semibold))
                        Text("发起晋升预检").font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.success))
                }
                .buttonStyle(.plain)
            }

            if showRejectComposer {
                HStack(spacing: 8) {
                    Text("驳回原因 / 禁区规则:")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                    TextField("例如：SKHYNIX 2.5ms 延迟下仍为负收益，需单独拆分品种阈值后再晋升", text: $lessonInput)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Font.mono(10.5))
                    Button("写入记忆") {
                        let note = lessonInput
                        lessonInput = ""
                        showRejectComposer = false
                        Task {
                            _ = await flywheel.recordLesson(
                                sshAlias: p620Alias,
                                category: "FALSIFIED",
                                text: note,
                                arm: rejectArmTarget ?? winner.arm,
                                runID: run.runID
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                    .disabled(lessonInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DS.Palette.surfaceSecondary.opacity(0.25))
    }

    private func badCasesSection(snap: FlywheelSnapshot) -> some View {
        let filteredCases = snap.badCases.filter { bc in
            guard let f = selectedFailureFilter else { return true }
            return bc.failureMode == f
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("AUTO-MINED LIVE BAD CASES")
                Text("优先展示当前线上模型部署后的残余大额逆向切片（<= -15bp 或止损）")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                if selectedFailureFilter != nil {
                    Button("显示全部") { selectedFailureFilter = nil }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                }
            }

            if !snap.failureModes.isEmpty {
                HStack(spacing: 8) {
                    ForEach(snap.failureModes) { fm in
                        let selected = selectedFailureFilter == fm.mode
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fm.label)
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                                Text("\(fm.events) 次事件 / \(fm.rounds) 轮 · \(String(format: "$%.3f", fm.lossUSD))")
                                    .font(DS.Font.mono(9))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.warning)
                            }
                            Spacer(minLength: 4)
                            Button {
                                Task {
                                    if let taskRef = await flywheel.startOuterCampaign(
                                        sshAlias: p620Alias,
                                        focusMode: fm.mode,
                                        monitor: store
                                    ) {
                                        openTaskIfAvailable(taskRef)
                                    }
                                }
                            } label: {
                                Text("定向进化 ↗")
                                    .font(DS.Font.mono(8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(selected ? DS.Palette.accent.opacity(0.08) : DS.Palette.surfaceSecondary.opacity(0.45)))
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(selected ? DS.Palette.accent : DS.Palette.border, lineWidth: 1))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedFailureFilter = selected ? nil : fm.mode
                        }
                    }
                }
            }

            if filteredCases.isEmpty {
                Text("当前筛选条件下无实盘止损或重度逆向切片")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(filteredCases.prefix(8)) { bc in
                        HStack(spacing: 8) {
                            if bc.isPostDeploy {
                                Text("LIVE v2")
                                    .font(DS.Font.mono(8, weight: .semibold))
                                    .foregroundStyle(DS.Palette.accent)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1.5)
                                    .background(RoundedRectangle(cornerRadius: 3.5).fill(DS.Palette.accent.opacity(0.14)))
                            } else {
                                Text(String(bc.date.suffix(5)))
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }

                            Text(String(bc.utcTime.prefix(8)))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 60, alignment: .leading)

                            Text("\(bc.symbol) \(bc.side)")
                                .font(DS.Font.mono(10, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(width: 108, alignment: .leading)

                            Text(String(format: "%.1fs · %dr", bc.holdSec, bc.roundsCount))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 72, alignment: .trailing)

                            Text(String(format: "$%.3f (%.1fbp)", bc.netPnlUSD, bc.worstNetBp))
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.error)
                                .frame(width: 122, alignment: .trailing)

                            Text(bc.diagnosis)
                                .font(DS.Font.meta)
                                .foregroundStyle(DS.Palette.textSecondary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 6)

                            if let rescued = bc.rescuedByV3 {
                                Text(rescued ? "V3 RESCUED" : "UNSOLVED")
                                    .font(DS.Font.mono(8, weight: .semibold))
                                    .foregroundStyle(rescued ? DS.Palette.success : DS.Palette.warning)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4)
                                        .fill((rescued ? DS.Palette.success : DS.Palette.warning).opacity(0.12)))
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 31)

                        if bc.id != filteredCases.prefix(8).last?.id {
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

    private func campaignsSection(campaigns: [FlywheelCampaign]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("OUTER-LOOP SELF-EVOLUTION CAMPAIGNS")
                Text("Git Worktree 隔离实验臂 · Researcher + 独立只读 Critic 证伪漏斗")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Text("\(campaigns.count)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if campaigns.isEmpty {
                HStack(spacing: 10) {
                    Text("尚未启动外环 Campaign — 点击顶部「外环自进化」或任意亏损靶点的「定向进化 ↗」即可开启多轮结构探索。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    ForEach(campaigns) { cmp in
                        let sColor = campaignStateColor(cmp.state)
                        HStack(spacing: 10) {
                            Circle().fill(sColor).frame(width: 6, height: 6)

                            Text(cmp.title)
                                .font(DS.Font.mono(10.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)

                            Text("R\(cmp.currentRound)/\(cmp.maxRounds) · S\(cmp.currentStage)")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)

                            if let m = cmp.bestMetric {
                                Text(String(format: "best %.4f", m))
                                    .font(DS.Font.mono(9.5, weight: .medium))
                                    .foregroundStyle(DS.Palette.success)
                            }

                            Spacer()

                            if let tRef = cmp.activeTaskRef ?? cmp.criticTaskRef {
                                Button("打开会话") {
                                    openTaskIfAvailable(tRef)
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .foregroundStyle(DS.Palette.accent)
                            }

                            if cmp.state == "AWAITING_APPROVAL" {
                                Button("批准") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "approve",
                                            campaignRef: cmp.campaignRef
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.success)

                                Button("驳回") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "reject",
                                            campaignRef: cmp.campaignRef,
                                            note: "人工审核未达晋升标准"
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.warning)
                            } else if cmp.state == "RUNNING" {
                                Button("取消") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "cancel",
                                            campaignRef: cmp.campaignRef
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.error)
                            }

                            Text(cmp.state)
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(sColor)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(sColor.opacity(0.12)))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 34)

                        if cmp.id != campaigns.last?.id {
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

    private func memorySection(items: [FlywheelMemoryItem], currentRunID: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("LEARNED PRIORS & FALSIFIED DEAD-ENDS")
                Text("每次外环自动注入 · 防止重复尝试已证伪方向")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Text("\(items.count)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            HStack(spacing: 8) {
                Menu {
                    Button("禁区 / 已证伪 (FALSIFIED)") { quickLessonCategory = "FALSIFIED" }
                    Button("有效规律 (VERIFIED)") { quickLessonCategory = "VERIFIED" }
                    Button("待验证假设 (HYPOTHESIS)") { quickLessonCategory = "HYPOTHESIS" }
                } label: {
                    let cColor = memoryCategoryColor(quickLessonCategory)
                    HStack(spacing: 4) {
                        Text(quickLessonCategory)
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(cColor)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(cColor)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(cColor.opacity(0.12)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                TextField("添加经验或证伪禁区（回车直接写入 P620 共享记忆，下一轮 Campaign 自动生效）…", text: $quickLessonText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(10.5))
                    .onSubmit {
                        submitQuickLesson(runID: currentRunID)
                    }

                Button("沉淀") {
                    submitQuickLesson(runID: currentRunID)
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)
                .disabled(quickLessonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || flywheel.isRecordingLesson)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.border, lineWidth: 1))

            if !items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(items.prefix(8)) { item in
                        let cColor = memoryCategoryColor(item.category)
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.category)
                                .font(DS.Font.mono(8, weight: .semibold))
                                .foregroundStyle(cColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 3.5).fill(cColor.opacity(0.12)))
                                .frame(width: 74, alignment: .leading)

                            Text(item.text)
                                .font(DS.Font.mono(10))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Text(String(item.timestamp.prefix(10)))
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)

                        if item.id != items.prefix(8).last?.id {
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

    private func submitQuickLesson(runID: String?) {
        let text = quickLessonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let cat = quickLessonCategory
        quickLessonText = ""
        Task {
            _ = await flywheel.recordLesson(
                sshAlias: p620Alias,
                category: cat,
                text: text,
                arm: nil,
                runID: runID
            )
        }
    }

    private var strategyExpLedgerSection: some View {
        let allExps = flywheel.strategyExperiments
        let tags = Array(Set(allExps.compactMap(\.strategyTag).filter { !$0.isEmpty })).sorted()
        let filtered = allExps.filter { exp in
            guard let filter = selectedExpTagFilter else { return true }
            return exp.strategyTag?.lowercased() == filter.lowercased()
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("LOOP-EXP EXPERIMENT LEDGER")
                Text("P620 · 结构化回测与实验台账")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)

                if selectedCompareRefs.count == 2 {
                    Button {
                        let a = selectedCompareRefs[0]
                        let b = selectedCompareRefs[1]
                        Task { await flywheel.compareStrategyExperiments(sshAlias: p620Alias, refA: a, refB: b) }
                    } label: {
                        HStack(spacing: 4) {
                            if flywheel.isComparingExperiments {
                                ProgressView().controlSize(.mini).scaleEffect(0.65)
                            } else {
                                Image(systemName: "arrow.left.arrow.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                            }
                            Text("对比选中 (2)")
                                .font(DS.Font.mono(9, weight: .semibold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 4.5).fill(DS.Palette.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(flywheel.isComparingExperiments)
                }

                if !selectedCompareRefs.isEmpty {
                    Button("清空选择") {
                        selectedCompareRefs = []
                        flywheel.experimentComparison = nil
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                }

                Text("\(filtered.count)")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        modeChip(title: "ALL", selected: selectedExpTagFilter == nil) {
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

            if let cmp = flywheel.experimentComparison {
                strategyExpComparePanel(cmp)
            }

            if filtered.isEmpty {
                HStack(spacing: 8) {
                    Text(flywheel.isLoadingExperiments
                         ? "正在加载 P620 loop-exp 实验台账…"
                         : "暂无实验记录 — 使用 loop-exp run 启动回测后会自动出现在此台账中。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    ForEach(filtered.prefix(20)) { exp in
                        strategyExpRowView(exp)
                        if exp.id != filtered.prefix(20).last?.id {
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

    private func strategyExpRowView(_ exp: StrategyExperimentRow) -> some View {
        let isExpanded = expandedExpRef == exp.expRef
        let isSelected = selectedCompareRefs.contains(exp.expRef)
        let vColor = verdictColor(exp.verdict)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if let idx = selectedCompareRefs.firstIndex(of: exp.expRef) {
                        selectedCompareRefs.remove(at: idx)
                    } else {
                        if selectedCompareRefs.count >= 2 {
                            selectedCompareRefs.removeFirst()
                        }
                        selectedCompareRefs.append(exp.expRef)
                    }
                } label: {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? DS.Palette.accent : DS.Palette.textTertiary)
                }
                .buttonStyle(.plain)

                Circle().fill(runStateColor(exp.state)).frame(width: 5.5, height: 5.5)

                Text(exp.name)
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)

                if let tag = exp.strategyTag, !tag.isEmpty {
                    Text("#\(tag)")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.running)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 3.5).fill(DS.Palette.running.opacity(0.10)))
                }

                if let sha = exp.gitSHA {
                    Text(String(sha.prefix(7)) + (exp.gitDirty == true ? "*" : ""))
                        .font(DS.Font.mono(8.5))
                        .foregroundStyle(exp.gitDirty == true ? DS.Palette.warning : DS.Palette.textTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surfaceSecondary))
                }

                Spacer(minLength: 4)

                ForEach(exp.topMetrics.prefix(3)) { kv in
                    HStack(spacing: 3) {
                        Text(kv.key).font(DS.Font.mono(8)).foregroundStyle(DS.Palette.textTertiary)
                        Text(kv.value).font(DS.Font.mono(9, weight: .medium)).monospacedDigit().foregroundStyle(DS.Palette.textPrimary)
                    }
                }

                if let dur = exp.durationSeconds {
                    Text(formatDuration(dur))
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 44, alignment: .trailing)
                }

                Text(exp.verdict)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(vColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(vColor.opacity(0.12)))
                    .frame(width: 68, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedExpRef = isExpanded ? nil : exp.expRef
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if let hyp = exp.hypothesis, !hyp.isEmpty {
                        Text("假说：\(hyp)")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    if let note = exp.verdictNote, !note.isEmpty {
                        Text("备注：\(note)")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    HStack(spacing: 8) {
                        Text("定标：")
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        ForEach(["PASS", "MARGINAL", "NO_GO"], id: \.self) { v in
                            let c = verdictColor(v)
                            Button(v) {
                                Task {
                                    await flywheel.annotateStrategyExperiment(
                                        sshAlias: p620Alias,
                                        expRef: exp.expRef,
                                        verdict: v
                                    )
                                }
                            }
                            .buttonStyle(.plain)
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(c)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(c.opacity(0.12)))
                            .disabled(flywheel.isAnnotatingExperiment)
                        }

                        Spacer(minLength: 8)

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
                }
                .padding(.leading, 22)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
                    .foregroundStyle(cmp.gitSame ? DS.Palette.success : DS.Palette.warning)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 3.5).fill((cmp.gitSame ? DS.Palette.success : DS.Palette.warning).opacity(0.12)))
                Spacer()
                Button {
                    flywheel.experimentComparison = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .buttonStyle(.plain)
            }

            if cmp.metricsDelta.isEmpty {
                Text("两次实验暂无可对比的数值指标。")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
            } else {
                VStack(spacing: 3) {
                    ForEach(cmp.metricsDelta.prefix(10)) { row in
                        HStack(spacing: 8) {
                            Text(row.metric)
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(row.a.map { StrategyExperimentRow.formatMetric(key: row.metric, value: $0) } ?? "—")
                                .font(DS.Font.mono(9))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                                .frame(width: 78, alignment: .trailing)
                            Text(row.b.map { StrategyExperimentRow.formatMetric(key: row.metric, value: $0) } ?? "—")
                                .font(DS.Font.mono(9, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(width: 78, alignment: .trailing)
                            let d = row.delta ?? 0
                            let dColor: Color = d > 0 ? DS.Palette.success : (d < 0 ? DS.Palette.error : DS.Palette.textTertiary)
                            Text(row.delta.map { String(format: "%+.3f", $0) } ?? "—")
                                .font(DS.Font.mono(9, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(dColor)
                                .frame(width: 74, alignment: .trailing)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.accent.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.accent.opacity(0.32), lineWidth: 1))
    }

    private func experimentLedgerSection(exps: [FlywheelExperiment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("EXPERIMENT LEDGER")
                Text("loop-exp · #toxshield-flywheel")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
                Text("\(exps.count)")
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if exps.isEmpty {
                Text("暂无实验记录")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(exps.prefix(10)) { exp in
                        experimentRow(exp)
                        if exp.id != exps.prefix(10).last?.id {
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

    private func experimentRow(_ exp: FlywheelExperiment) -> some View {
        let isExpanded = expandedExpRef == exp.expRef
        let vColor = verdictColor(exp.verdict)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(runStateColor(exp.state)).frame(width: 5.5, height: 5.5)

                Text(exp.name)
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)

                Text(String(exp.expRef.prefix(12)))
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)

                if let sha = exp.gitSHA {
                    Text(String(sha.prefix(7)))
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surfaceSecondary))
                }

                Spacer(minLength: 4)

                ForEach(exp.metricsSummary.prefix(3)) { kv in
                    HStack(spacing: 3) {
                        Text(kv.key).font(DS.Font.mono(8.5)).foregroundStyle(DS.Palette.textTertiary)
                        Text(kv.value).font(DS.Font.mono(9.5, weight: .medium)).monospacedDigit().foregroundStyle(DS.Palette.textPrimary)
                    }
                }

                if let dur = exp.durationSeconds {
                    Text(formatDuration(dur))
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 48, alignment: .trailing)
                }

                Text(exp.verdict)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(vColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(vColor.opacity(0.12)))
                    .frame(width: 72, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedExpRef = isExpanded ? nil : exp.expRef
            }

            if isExpanded {
                HStack(spacing: 8) {
                    if let note = exp.verdictNote, !note.isEmpty {
                        Text(note).font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary).lineLimit(3)
                    }
                    Spacer(minLength: 8)
                    Button("复制 ID") {
                        copyValue(exp.expRef, label: String(exp.expRef.prefix(12)))
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.accent)

                    if let taskRef = exp.taskRef {
                        Button("打开会话") {
                            openTaskIfAvailable(taskRef)
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Helpers

    private func syncScheduleDraftIfNeeded(_ sched: DataPrepSchedule?) {
        guard let sched, !schedInitialized else { return }
        schedEnabled = sched.enabled
        schedUTCTime = sched.utcTime
        schedIncludeParquet = sched.includeParquet
        schedIncludeTape = sched.includeTape
        schedSymbolsText = sched.symbols.joined(separator: ",")
        schedInitialized = true
    }

    private func defaultYesterdayUTCString() -> String {
        let cal = Calendar(identifier: .gregorian)
        var utcCal = cal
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
        if trimmed.count > 24 {
            return String(trimmed.prefix(24))
        }
        return trimmed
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

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.mono(9.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(DS.Palette.textTertiary)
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

    private var loadingState: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView().controlSize(.small)
            Text("正在连接 \(p620Alias)…")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 18))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            headerActionButton(title: "重试", icon: "arrow.clockwise") {
                Task { await flywheel.refresh(sshAlias: p620Alias) }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 240)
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

    private func driftColor(_ state: String) -> Color {
        switch state.uppercased() {
        case "HEALTHY": return DS.Palette.success
        case "WARMING_UP": return DS.Palette.accent
        case "WATCH": return DS.Palette.warning
        case "DRIFT_ALERT", "DEGRADED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func roleColor(_ role: String) -> Color {
        switch role.uppercased() {
        case "WINNER": return DS.Palette.success
        case "LIVE": return DS.Palette.accent
        case "ELIGIBLE": return DS.Palette.running
        case "V1 BASE": return DS.Palette.textSecondary
        default: return DS.Palette.textTertiary
        }
    }

    private func campaignStateColor(_ state: String) -> Color {
        switch state.uppercased() {
        case "RUNNING": return DS.Palette.running
        case "AWAITING_APPROVAL": return DS.Palette.warning
        case "PROMOTED", "COMPLETED": return DS.Palette.success
        case "STOPPED_NOGO", "FAILED", "CANCELLED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func memoryCategoryColor(_ cat: String) -> Color {
        switch cat.uppercased() {
        case "VERIFIED": return DS.Palette.success
        case "FALSIFIED": return DS.Palette.error
        case "HYPOTHESIS": return DS.Palette.accent
        default: return DS.Palette.textSecondary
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
        case "PASS", "PROMOTE", "CANDIDATE_READY": return DS.Palette.success
        case "MARGINAL", "CANDIDATE_IMPROVED_HOLD": return DS.Palette.warning
        case "NO_GO", "FAIL", "FAILED": return DS.Palette.error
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
