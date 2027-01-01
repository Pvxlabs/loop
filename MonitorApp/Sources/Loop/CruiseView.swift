import AppKit
import SwiftUI

/// Dedicated Linear-style Cruise 2.0 proposal & lane telemetry console.
struct CruiseView: View {
    enum SectionTab: String, CaseIterable, Identifiable {
        case pending
        case history
        case runs

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pending: return "待审"
            case .history: return "历史"
            case .runs: return "巡航动态"
            }
        }
    }

    enum HistoryFilter: String, CaseIterable, Identifiable {
        case all
        case adopted
        case dismissed

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .adopted: return "已采纳"
            case .dismissed: return "已忽略"
            }
        }
    }

    let store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @ObservedObject private var domainStore: CapsuleCruiseStore
    @EnvironmentObject private var dispatch: DispatchStore

    init(store: MonitorStore, workspace: WorkspaceStore) {
        self.store = store
        _workspace = ObservedObject(wrappedValue: workspace)
        _domainStore = ObservedObject(wrappedValue: store.domainStore)
    }

    @State private var activeTab: SectionTab = .pending
    @State private var selectedCapsuleID: String? = nil
    @State private var historyFilter: HistoryFilter = .all
    @State private var searchQuery: String = ""
    @State private var expandedProposalIDs: Set<String> = []
    @State private var batchHandoffFeedback: String? = nil
    @State private var sentProposalIDs: Set<String> = []
    @State private var copiedProposalID: String? = nil
    @State private var isRefreshing: Bool = false

    private var p620Alias: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    private var allPendingProposals: [CruiseProposal] {
        store.cruiseProposals.filter { $0.status.lowercased() == "pending" }
    }

    private var allDecidedProposals: [CruiseProposal] {
        store.cruiseProposals.filter { $0.status.lowercased() != "pending" }
    }

    private var capsuleOptions: [(id: String, name: String, pendingCount: Int)] {
        var nameByID: [String: String] = [:]
        var pendingByID: [String: Int] = [:]
        var seenIDs = Set<String>()

        for cap in store.capsules {
            let cleanID = cap.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { continue }
            seenIDs.insert(cleanID)
            nameByID[cleanID] = cap.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanID : cap.name
        }

        for proposal in store.cruiseProposals {
            let cleanID = proposal.capsuleId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { continue }
            seenIDs.insert(cleanID)
            if nameByID[cleanID] == nil {
                let fallback = proposal.capsuleName.trimmingCharacters(in: .whitespacesAndNewlines)
                nameByID[cleanID] = fallback.isEmpty ? cleanID : fallback
            }
            if proposal.status.lowercased() == "pending" {
                pendingByID[cleanID, default: 0] += 1
            }
        }

        for runKey in store.cruiseLastRuns.keys {
            let cleanID = runKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { continue }
            seenIDs.insert(cleanID)
            if nameByID[cleanID] == nil {
                nameByID[cleanID] = cleanID
            }
        }

        return seenIDs.map { id in
            (id: id, name: nameByID[id] ?? id, pendingCount: pendingByID[id] ?? 0)
        }
        .sorted { lhs, rhs in
            if lhs.pendingCount != rhs.pendingCount {
                return lhs.pendingCount > rhs.pendingCount
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private var filteredPendingProposals: [CruiseProposal] {
        allPendingProposals.filter(matchesFilters)
    }

    private var filteredHistoryProposals: [CruiseProposal] {
        allDecidedProposals.filter { proposal in
            let status = proposal.status.lowercased()
            switch historyFilter {
            case .all:
                break
            case .adopted:
                if status != "adopted" { return false }
            case .dismissed:
                if status != "dismissed" { return false }
            }
            return matchesFilters(proposal)
        }
    }

    private var filteredRunEntries: [(capsuleID: String, capsuleName: String, run: CruiseRunStatus?)] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let options = capsuleOptions
        return options.compactMap { item in
            if let selectedCapsuleID, item.id != selectedCapsuleID {
                return nil
            }
            let run = store.cruiseLastRuns[item.id]
            if run == nil && !store.capsules.contains(where: { $0.id == item.id }) {
                return nil
            }
            if !query.isEmpty {
                let haystack = [item.id, item.name, run?.summary ?? "", run?.status ?? ""]
                    .joined(separator: " ")
                    .lowercased()
                if !haystack.contains(query) {
                    return nil
                }
            }
            return (capsuleID: item.id, capsuleName: item.name, run: run)
        }
    }

    private func matchesFilters(_ proposal: CruiseProposal) -> Bool {
        if let selectedCapsuleID, proposal.capsuleId != selectedCapsuleID {
            return false
        }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        let haystack = [
            proposal.title,
            proposal.id,
            proposal.capsuleId,
            proposal.capsuleName,
            proposal.displayType,
            proposal.displayImpact,
            proposal.actionPrompt,
            proposal.dismissReason ?? "",
        ]
        .joined(separator: " ")
        .lowercased()
        return haystack.contains(query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            Divider().overlay(DS.Palette.divider)

            filterBar

            Divider().overlay(DS.Palette.divider)

            if let err = store.cruiseError {
                errorStrip(err)
                Divider().overlay(DS.Palette.divider)
            }

            if let skillBanner = store.cruiseSkillFeedback {
                feedbackStrip(skillBanner, color: DS.Palette.accent)
                Divider().overlay(DS.Palette.divider)
            }

            switch activeTab {
            case .pending:
                pendingCanvas
            case .history:
                historyCanvas
            case .runs:
                runsCanvas
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .task {
            await store.refreshCapsules()
            await store.refreshCruise()
        }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        let isCruising = !store.cruiseRunningCapsules.isEmpty
        let batchTargets = filteredPendingProposals

        return HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "safari")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                Text("Cruise")
                    .interfaceFont(size: 15, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }

            tabSwitcher

            runtimeStatusPill

            Spacer(minLength: 8)

            if let batchHandoffFeedback {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(batchHandoffFeedback)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                }
                .foregroundStyle(DS.Palette.success)
                .transition(.opacity)
            }

            secondaryActionButton(
                title: isCruising ? "巡航中…" : "触发巡航",
                icon: "safari",
                spinning: isCruising
            ) {
                let targetCapsule = selectedCapsuleID ?? "auto"
                Task { await store.triggerCruiseRun(capsuleID: targetCapsule, lane: "auto") }
            }
            .disabled(isCruising)

            Button {
                guard !isRefreshing else { return }
                isRefreshing = true
                Task {
                    async let c: Void = store.refreshCapsules()
                    async let r: Void = store.refreshCruise()
                    _ = await (c, r)
                    isRefreshing = false
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                    .animation(
                        isRefreshing ? .linear(duration: 0.75).repeatForever(autoreverses: false) : .default,
                        value: isRefreshing
                    )
                    .frame(width: 26, height: 24)
                    .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("刷新巡航状态")

            batchGeminiButton(proposals: batchTargets)
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private var tabSwitcher: some View {
        let pendingCount = allPendingProposals.count

        return HStack(spacing: 2) {
            ForEach(SectionTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    withAnimation(.snappy(duration: 0.15)) {
                        activeTab = tab
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.title)
                            .font(DS.Font.metaEmphasis)
                        if tab == .pending && pendingCount > 0 {
                            Text("\(pendingCount)")
                                .font(DS.Font.mono(9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)
                        }
                    }
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(selected ? DS.Palette.surface : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
    }

    private var runtimeStatusPill: some View {
        let isRunning = !store.cruiseRunningCapsules.isEmpty
        let autoEnabled = store.cruiseConfig.autoIdleEnabled || store.cruiseActivated
        let dotColor: Color = isRunning
            ? DS.Palette.running
            : (autoEnabled ? DS.Palette.success : DS.Palette.textTertiary)
        let freqText = store.cruiseConfig.frequency.uppercased()
        let labelText: String = {
            if isRunning {
                return "RUNNING · \(store.cruiseRunningCapsules.sorted().joined(separator: ","))"
            }
            if autoEnabled {
                return "AUTO · \(freqText) · \(store.cruiseConfig.idleThresholdMinutes)M"
            }
            return "MANUAL"
        }()

        return Button {
            store.toggleCruiseActivation(capsuleID: selectedCapsuleID ?? "auto")
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
                Text(labelText)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(DS.Palette.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(autoEnabled ? "点击暂停后台自动巡航" : "点击启用后台自动巡航")
    }

    private func batchGeminiButton(proposals: [CruiseProposal]) -> some View {
        let enabled = !proposals.isEmpty
        return Button {
            guard enabled else { return }
            _ = GeminiReviewHandoff.sendBatchToGemini(proposals)
            let count = proposals.count
            withAnimation(.easeOut(duration: 0.14)) {
                batchHandoffFeedback = "已移交 \(count) 条"
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_400_000_000)
                withAnimation(.easeOut(duration: 0.16)) {
                    batchHandoffFeedback = nil
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("一键交由 Gemini 处理")
                    .interfaceFont(size: 11.5, weight: .semibold)
                if enabled {
                    Text("\(proposals.count)")
                        .font(DS.Font.mono(9.5, weight: .bold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
            }
            .foregroundStyle(enabled ? Color.white : DS.Palette.textTertiary)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(enabled ? DS.Palette.accent : DS.Palette.surfaceSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(enabled ? DS.Palette.accent.opacity(0.9) : DS.Palette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!enabled)
        .help(
            enabled
                ? "将当前 \(proposals.count) 条待审提案一次性发送给 Gemini 审查与闭环处理（按住 ⌥ 点击仅粘贴不自动发送）"
                : "当前无待审提案"
        )
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        let totalPending = allPendingProposals.count

        return HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    capsuleChip(
                        title: "全部",
                        count: totalPending,
                        selected: selectedCapsuleID == nil
                    ) {
                        withAnimation(.snappy(duration: 0.14)) {
                            selectedCapsuleID = nil
                        }
                    }

                    ForEach(capsuleOptions, id: \.id) { option in
                        capsuleChip(
                            title: option.id,
                            count: option.pendingCount,
                            selected: selectedCapsuleID == option.id
                        ) {
                            withAnimation(.snappy(duration: 0.14)) {
                                selectedCapsuleID = selectedCapsuleID == option.id ? nil : option.id
                            }
                        }
                    }
                }
            }

            if activeTab == .history {
                HStack(spacing: 2) {
                    ForEach(HistoryFilter.allCases) { filter in
                        let selected = historyFilter == filter
                        Button {
                            withAnimation(.snappy(duration: 0.14)) {
                                historyFilter = filter
                            }
                        } label: {
                            Text(filter.title)
                                .font(DS.Font.mono(9.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(selected ? DS.Palette.surface : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(DS.Palette.textTertiary)
                TextField("筛选…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textPrimary)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 176, height: 24)
            .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .padding(.horizontal, 24)
        .frame(height: 38)
        .background(DS.Palette.surfaceSecondary.opacity(0.24))
    }

    private func capsuleChip(
        title: String,
        count: Int,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(DS.Font.mono(10, weight: selected ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)
                }
            }
            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(selected ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(selected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Pending Proposals Canvas

    private var pendingCanvas: some View {
        let items = filteredPendingProposals

        return Group {
            if items.isEmpty {
                emptyState(
                    symbol: "safari",
                    title: selectedCapsuleID != nil || !searchQuery.isEmpty ? "无匹配待审提案" : "暂无待审巡航提案",
                    actionTitle: !store.cruiseRunningCapsules.isEmpty ? nil : "触发巡航"
                ) {
                    Task {
                        await store.triggerCruiseRun(capsuleID: selectedCapsuleID ?? "auto", lane: "auto")
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(items) { proposal in
                            proposalCard(proposal, isPending: true)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                }
            }
        }
    }

    // MARK: - History Canvas

    private var historyCanvas: some View {
        let items = filteredHistoryProposals

        return Group {
            if items.isEmpty {
                emptyState(
                    symbol: "clock.arrow.circlepath",
                    title: "暂无历史提案记录",
                    actionTitle: nil,
                    action: {}
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(items) { proposal in
                            proposalCard(proposal, isPending: false)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                }
            }
        }
    }

    // MARK: - Lane Telemetry & Per-Capsule Runs Canvas

    private var runsCanvas: some View {
        let entries = filteredRunEntries

        return Group {
            if entries.isEmpty {
                emptyState(
                    symbol: "waveform.path.ecg",
                    title: "暂无胶囊巡航记录",
                    actionTitle: nil,
                    action: {}
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(entries, id: \.capsuleID) { entry in
                            capsuleRunRow(
                                capsuleID: entry.capsuleID,
                                capsuleName: entry.capsuleName,
                                run: entry.run
                            )
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                }
            }
        }
    }

    // MARK: - Proposal Card

    private func proposalCard(_ proposal: CruiseProposal, isPending: Bool) -> some View {
        let expanded = expandedProposalIDs.contains(proposal.id)
        let isLearning = store.learningProposalID == proposal.id
        let sentSingle = sentProposalIDs.contains(proposal.id)
        let copiedSingle = copiedProposalID == proposal.id
        let createdDate = TimestampParser.date(from: proposal.createdAt)
        let decidedDate = proposal.decidedAt.flatMap(TimestampParser.date(from:))
        let relativeTime = WorkspaceRelativeTime.short(since: isPending ? createdDate : (decidedDate ?? createdDate))

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                if !isPending {
                    decisionBadge(for: proposal.status)
                }

                badgePill(proposal.displayType, tint: typeColor(for: proposal.displayType))

                monoBadge(proposal.capsuleId)

                if proposal.readOnly {
                    monoBadge("只读")
                }

                if let url = proposal.validSourceURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        HStack(spacing: 3) {
                            Text(proposal.displaySourceLabel)
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(DS.Palette.accent)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(url.absoluteString)
                }

                Spacer(minLength: 8)

                if !relativeTime.isEmpty {
                    Text(relativeTime)
                        .font(DS.Font.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(proposal.title)
                        .interfaceFont(size: 13.5, weight: .semibold)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(proposal.displayImpact)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textBody)
                        .lineLimit(expanded ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)

                    if !isPending,
                       let reason = proposal.dismissReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !reason.isEmpty {
                        HStack(spacing: 5) {
                            Text("结论")
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.textTertiary)
                            Text(reason)
                                .font(DS.Font.meta)
                                .foregroundStyle(DS.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                actionCluster(
                    proposal: proposal,
                    isPending: isPending,
                    isLearning: isLearning,
                    sentSingle: sentSingle
                )
            }

            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.15)) {
                        if expanded {
                            expandedProposalIDs.remove(proposal.id)
                        } else {
                            expandedProposalIDs.insert(proposal.id)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(expanded ? "收起指令" : "查看执行指令")
                            .font(DS.Font.mono(9.5, weight: .medium))
                    }
                    .foregroundStyle(DS.Palette.textTertiary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)

                if expanded {
                    Button {
                        copyPrompt(proposal)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedSingle ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(copiedSingle ? "已复制" : "复制指令")
                                .font(DS.Font.mono(9.5, weight: .medium))
                        }
                        .foregroundStyle(copiedSingle ? DS.Palette.success : DS.Palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                Spacer()
            }

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    let trimmedWhy = proposal.whyNow.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedWhy.isEmpty && trimmedWhy != proposal.displayImpact {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("触发时机")
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.textTertiary)
                            Text(trimmedWhy)
                                .font(DS.Font.meta)
                                .foregroundStyle(DS.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let hint = proposal.demoHint?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !hint.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("最小验证")
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.textTertiary)
                            Text(hint)
                                .font(DS.Font.mono(10))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    let promptText = proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !promptText.isEmpty {
                        Text(promptText)
                            .font(DS.Font.mono(10.5))
                            .foregroundStyle(DS.Palette.codeLogText)
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.65)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private func actionCluster(
        proposal: CruiseProposal,
        isPending: Bool,
        isLearning: Bool,
        sentSingle: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if isPending {
                rowButton(
                    title: "忽略",
                    icon: nil,
                    foreground: DS.Palette.textTertiary,
                    background: DS.Palette.surfaceSecondary,
                    border: DS.Palette.border
                ) {
                    Task { await store.decideCruiseProposal(id: proposal.id, decision: "dismiss") }
                }

                rowButton(
                    title: isLearning ? "学习中…" : "学成技能",
                    icon: isLearning ? nil : "brain",
                    spinning: isLearning,
                    foreground: DS.Palette.textSecondary,
                    background: DS.Palette.surfaceSecondary,
                    border: DS.Palette.border
                ) {
                    Task {
                        _ = await store.learnSkillFromCruiseProposal(proposal, sshAlias: p620Alias)
                    }
                }
                .disabled(store.learningProposalID != nil)
            }

            rowButton(
                title: sentSingle ? "已移交" : "Gemini",
                icon: sentSingle ? "checkmark" : "sparkles",
                foreground: sentSingle ? DS.Palette.success : DS.Palette.textPrimary,
                background: sentSingle ? DS.Palette.success.opacity(0.12) : DS.Palette.surfaceSecondary,
                border: sentSingle ? DS.Palette.success.opacity(0.38) : DS.Palette.border
            ) {
                _ = GeminiReviewHandoff.sendToGemini(proposal)
                sentProposalIDs.insert(proposal.id)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    sentProposalIDs.remove(proposal.id)
                }
            }
            .help("发送此条提案至 Gemini 审查（按住 ⌥ 点击仅粘贴不自动发送）")

            if isPending {
                rowButton(
                    title: "采纳",
                    icon: "arrow.up.right",
                    foreground: DS.Palette.accent,
                    background: DS.Palette.accent.opacity(0.12),
                    border: DS.Palette.accent.opacity(0.38)
                ) {
                    let draft = store.stageAdoptedCruiseProposal(proposal)
                    _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
                    workspace.openNewChat(placement: .currentPane)
                    Task { await store.decideCruiseProposal(id: proposal.id, decision: "adopt") }
                }
            }
        }
        .fixedSize()
    }

    // MARK: - Capsule Run Row

    private func capsuleRunRow(
        capsuleID: String,
        capsuleName: String,
        run: CruiseRunStatus?
    ) -> some View {
        let isRunning = store.cruiseRunningCapsules.contains(capsuleID)
        let ranDate = run.flatMap { TimestampParser.date(from: $0.ranAt) }
        let rel = WorkspaceRelativeTime.short(since: ranDate)

        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(capsuleID)
                        .font(DS.Font.mono(11, weight: .semibold))
                        .foregroundStyle(DS.Palette.textPrimary)
                    if capsuleName != capsuleID {
                        Text(capsuleName)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    if let run {
                        let ok = run.status.lowercased() == "ok"
                        badgePill(
                            run.status.uppercased(),
                            tint: ok ? DS.Palette.success : DS.Palette.textTertiary
                        )
                        if run.proposalCount > 0 {
                            monoBadge("+\(run.proposalCount) 提案")
                        }
                    }
                    if let metrics = run?.lanes?.compactMetricsText {
                        monoBadge(metrics)
                    }
                    if let quota = run?.lanes?.quotaRemainingPct {
                        monoBadge(String(format: "配额 %.0f%%", quota))
                    }
                }

                Text(run?.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                     ? (run?.summary ?? "")
                     : "尚无最近巡航记录")
                    .font(DS.Font.body)
                    .foregroundStyle(run != nil ? DS.Palette.textBody : DS.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if !rel.isEmpty {
                    Text(rel)
                        .font(DS.Font.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }

                rowButton(
                    title: isRunning ? "巡航中…" : "单胶囊巡航",
                    icon: isRunning ? nil : "safari",
                    spinning: isRunning,
                    foreground: DS.Palette.textSecondary,
                    background: DS.Palette.surfaceSecondary,
                    border: DS.Palette.border
                ) {
                    Task { await store.triggerCruiseRun(capsuleID: capsuleID, lane: "auto") }
                }
                .disabled(isRunning)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Primitives

    private func emptyState(
        symbol: String,
        title: String,
        actionTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(DS.Palette.textTertiary)
            Text(title)
                .interfaceFont(size: 13, weight: .medium)
                .foregroundStyle(DS.Palette.textSecondary)
            if let actionTitle {
                secondaryActionButton(title: actionTitle, icon: "safari", spinning: false, action: action)
                    .padding(.top, 2)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.mono(10))
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer()
            Button("刷新") {
                Task { await store.refreshCruise() }
            }
            .buttonStyle(.plain)
            .font(DS.Font.mono(9.5, weight: .semibold))
            .foregroundStyle(DS.Palette.accent)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 7)
        .background(DS.Palette.warning.opacity(0.08))
    }

    private func feedbackStrip(_ message: String, color: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            Text(message)
                .font(DS.Font.metaEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 7)
        .background(color.opacity(0.08))
    }

    private func secondaryActionButton(
        title: String,
        icon: String,
        spinning: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.68)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(title)
                    .font(DS.Font.mono(10, weight: .semibold))
            }
            .foregroundStyle(DS.Palette.textPrimary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5.5).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(DS.Palette.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func rowButton(
        title: String,
        icon: String?,
        spinning: Bool = false,
        foreground: Color,
        background: Color,
        border: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if spinning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(title)
                    .interfaceFont(size: 11, weight: .medium)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(background))
            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).strokeBorder(border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(DS.Font.mono(9, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.12)))
    }

    private func monoBadge(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.mono(9, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func decisionBadge(for status: String) -> some View {
        let lower = status.lowercased()
        if lower == "adopted" {
            return badgePill("已采纳", tint: DS.Palette.success)
        } else if lower == "dismissed" {
            return badgePill("已忽略", tint: DS.Palette.textTertiary)
        }
        return badgePill(status.uppercased(), tint: DS.Palette.textSecondary)
    }

    private func typeColor(for displayType: String) -> Color {
        if displayType.contains("缺陷") { return DS.Palette.warning }
        if displayType.contains("性能") { return DS.Palette.accent }
        if displayType.contains("前沿") { return DS.Palette.synthetic }
        if displayType.contains("策略") { return DS.Palette.success }
        return DS.Palette.textSecondary
    }

    private func copyPrompt(_ proposal: CruiseProposal) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(proposal.actionPrompt, forType: .string)
        copiedProposalID = proposal.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if copiedProposalID == proposal.id {
                copiedProposalID = nil
            }
        }
    }
}
