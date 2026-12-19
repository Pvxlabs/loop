import SwiftUI

/// Linear-style Settings page for Supervisor runtime controls (launch bar display,
/// proactive background cruise, and local daemon MCP surface).
struct SupervisorSettingsView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var supervisor: SupervisorStore

    private let cruiseFrequencies: [(label: String, value: String)] = [
        ("仅手动", "manual"),
        ("持续 15m", "continuous"),
        ("每小时", "hourly"),
        ("每日", "daily"),
    ]

    private let cruiseThresholds: [Int] = [15, 30, 60, 120]
    private let l0QuotaThresholds: [Int] = [10, 15, 20, 25]
    private let l2QuotaThresholds: [Int] = [15, 25, 35, 50]

    var body: some View {
        LinearSettingsPage(title: "Supervisor") {
            // MARK: - Composer Bar Usage Display
            LinearSettingsSection("启动栏") {
                LinearSettingsRow(
                    title: "+ Loop 顶部横条",
                    icon: "chart.bar"
                ) {
                    Menu {
                        ForEach(SupervisorStore.UsagePlan.allCases) { plan in
                            Button {
                                supervisor.featuredUsagePlan = plan
                            } label: {
                                if supervisor.featuredUsagePlan == plan {
                                    Label(plan.displayName, systemImage: "checkmark")
                                } else {
                                    Text(plan.displayName)
                                }
                            }
                        }
                    } label: {
                        LinearMenuLabel(title: supervisor.featuredUsagePlan.displayName)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }

            // MARK: - Hot-Reloadable Model Routing Policy (`/v1/routing/policy`)
            LinearSettingsSection("模型路由") {
                LinearSettingsRow(
                    title: "L0 5h 回退水位",
                    icon: "gauge.with.dots.needle.bottom.0percent"
                ) {
                    HStack(spacing: 4) {
                        ForEach(l0QuotaThresholds, id: \.self) { pct in
                            LinearChoicePill(
                                title: "\(pct)%",
                                selected: Int(store.routingPolicy.quotaThresholds.opencode5hL0MinPct.rounded()) == pct
                            ) {
                                var next = store.routingPolicy
                                next.quotaThresholds.opencode5hL0MinPct = Double(pct)
                                Task { await store.updateRoutingPolicy(next) }
                            }
                        }
                    }
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(
                    title: "L2 5h 回退水位",
                    icon: "gauge.with.dots.needle.33percent"
                ) {
                    HStack(spacing: 4) {
                        ForEach(l2QuotaThresholds, id: \.self) { pct in
                            LinearChoicePill(
                                title: "\(pct)%",
                                selected: Int(store.routingPolicy.quotaThresholds.opencode5hL2MinPct.rounded()) == pct
                            ) {
                                var next = store.routingPolicy
                                next.quotaThresholds.opencode5hL2MinPct = Double(pct)
                                Task { await store.updateRoutingPolicy(next) }
                            }
                        }
                    }
                }

                LinearSettingsDivider(inset: 54)

                agyTierRow(
                    title: "L1 日常编码",
                    icon: "bolt",
                    currentModel: store.routingPolicy.tiers.l1Default.model
                ) { chosenID in
                    var next = store.routingPolicy
                    next.tiers.l1Default = makeAgyTarget(baseID: chosenID, effort: "medium")
                    next.tiers.l1Bugfix = makeAgyTarget(baseID: chosenID, effort: "high")
                    next.tiers.l0Fallback = makeAgyTarget(baseID: chosenID, effort: "medium")
                    Task { await store.updateRoutingPolicy(next) }
                }

                LinearSettingsDivider(inset: 54)

                agyTierRow(
                    title: "L2 策略研究",
                    icon: "chart.xyaxis.line",
                    currentModel: store.routingPolicy.tiers.l2Research.model
                ) { chosenID in
                    var next = store.routingPolicy
                    next.tiers.l2Research = makeAgyTarget(baseID: chosenID, effort: "high")
                    next.tiers.l2EngFallback = makeAgyTarget(baseID: chosenID, effort: "high")
                    Task { await store.updateRoutingPolicy(next) }
                }

                LinearSettingsDivider(inset: 54)

                agyTierRow(
                    title: "L3 深度推理",
                    icon: "cpu",
                    currentModel: store.routingPolicy.tiers.l3Primary.model
                ) { chosenID in
                    var next = store.routingPolicy
                    next.tiers.l3Primary = makeAgyTarget(baseID: chosenID, effort: "high")
                    Task { await store.updateRoutingPolicy(next) }
                }

                LinearSettingsDivider(inset: 54)

                agyTierRow(
                    title: "只读精准审计",
                    icon: "checkmark.shield",
                    currentModel: store.routingPolicy.auditPolicy.model
                ) { chosenID in
                    var next = store.routingPolicy
                    let target = makeAgyTarget(baseID: chosenID, effort: "high")
                    next.auditPolicy.provider = "agy"
                    next.auditPolicy.model = target.wireModel ?? target.model
                    next.auditPolicy.effort = target.effort
                    Task { await store.updateRoutingPolicy(next) }
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(
                    title: "策略配置",
                    icon: "slider.horizontal.3",
                    meta: "~/.local/share/loop/routing-policy.json",
                    monoMeta: true
                ) {
                    LinearPillButton(title: "热重载") {
                        Task { await store.refreshRoutingPolicy() }
                    }
                }
            }

            // MARK: - Proactive Cruise
            LinearSettingsSection("后台巡航") {
                LinearSettingsRow(
                    title: "空闲静默启动",
                    icon: "safari"
                ) {
                    Toggle("空闲静默启动", isOn: Binding(
                        get: { store.cruiseConfig.autoIdleEnabled },
                        set: { enabled in
                            var next = store.cruiseConfig
                            next.autoIdleEnabled = enabled
                            Task { await store.updateCruiseConfig(next) }
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(
                    title: "巡航频率",
                    icon: "clock.arrow.circlepath"
                ) {
                    HStack(spacing: 4) {
                        ForEach(cruiseFrequencies, id: \.value) { item in
                            LinearChoicePill(
                                title: item.label,
                                selected: store.cruiseConfig.frequency == item.value
                            ) {
                                var next = store.cruiseConfig
                                next.frequency = item.value
                                Task { await store.updateCruiseConfig(next) }
                            }
                        }
                    }
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(
                    title: "空闲阈值",
                    icon: "hourglass"
                ) {
                    HStack(spacing: 4) {
                        ForEach(cruiseThresholds, id: \.self) { minutes in
                            LinearChoicePill(
                                title: "\(minutes)m",
                                selected: store.cruiseConfig.idleThresholdMinutes == minutes
                            ) {
                                var next = store.cruiseConfig
                                next.idleThresholdMinutes = minutes
                                Task { await store.updateCruiseConfig(next) }
                            }
                        }
                    }
                }
            }

            // MARK: - Local Daemon / MCP Info
            LinearSettingsSection("本地守护") {
                LinearSettingsRow(
                    title: "MCP 工具",
                    icon: "wrench.and.screwdriver",
                    meta: "loop_supervisor_triage · loop_supervisor_run · loop_supervisor_supervise · loop_supervisor_usage",
                    monoMeta: true,
                    wrapMeta: true
                ) {
                    EmptyView()
                }
            }
        }
        .task {
            await store.refreshRoutingPolicy()
            await store.refreshCruise()
        }
    }

    private var selectableAgyPresets: [CLIModelPreset] {
        CLIModelPreset.allPresets(for: "agy").filter { !$0.id.isEmpty }
    }

    private func makeAgyTarget(baseID: String, effort: String) -> RoutingTierTarget {
        let clean = RoutingPolicy.stripAgyEffortSuffix(baseID)
        if clean.lowercased().contains("orchestrator") {
            return RoutingTierTarget(provider: "agy", model: clean, effort: nil, wireModel: clean)
        }
        return RoutingTierTarget(provider: "agy", model: clean, effort: effort, wireModel: "\(clean)-\(effort)")
    }

    private func agyTierRow(
        title: String,
        icon: String,
        currentModel: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        let currentBase = RoutingPolicy.stripAgyEffortSuffix(currentModel)
        let resolved = CLIModelPreset.resolvePreset(for: "agy", modelID: currentBase)
        return LinearSettingsRow(title: title, icon: icon) {
            Menu {
                ForEach(selectableAgyPresets) { preset in
                    Button {
                        onSelect(preset.id)
                    } label: {
                        if preset.id.caseInsensitiveCompare(currentBase) == .orderedSame {
                            Label(preset.shortBadge, systemImage: "checkmark")
                        } else {
                            Text(preset.shortBadge)
                        }
                    }
                }
            } label: {
                LinearMenuLabel(title: resolved.shortBadge)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

/// Linear-style Settings page for API Keys, provider connectivity, token budgets, and live CLI quotas.
/// All API key edits, connectivity tests, deletions, and budget adjustments happen inside unified
/// `LinearSettingsModal` dialogs so the main list stays calm and uncluttered.
struct KeysSettingsView: View {
    private enum ActiveModal: Identifiable {
        case jevKey
        case jevBudget
        case opencodeKey

        var id: String {
            switch self {
            case .jevKey: return "jevKey"
            case .jevBudget: return "jevBudget"
            case .opencodeKey: return "opencodeKey"
            }
        }
    }

    private enum BudgetChoice: Equatable {
        case preset(UInt64)
        case custom
    }

    @EnvironmentObject var supervisor: SupervisorStore

    @State private var activeModal: ActiveModal?
    @State private var keyInput = ""
    @State private var modalFeedback: String?
    @State private var modalFeedbackIsError = false
    @State private var testingInModal = false

    @State private var budgetChoice: BudgetChoice = .preset(10_000_000)
    @State private var customBudgetInput = ""

    @State private var notice: String?
    @State private var noticeIsError = false

    private let budgetPresets: [(label: String, value: UInt64)] = [
        ("5M", 5_000_000),
        ("10M", 10_000_000),
        ("50M", 50_000_000),
    ]

    var body: some View {
        LinearSettingsPage(title: "API Keys") {
            HStack(spacing: 8) {
                if let notice {
                    Text(notice)
                        .font(DS.Font.meta)
                        .foregroundStyle(noticeIsError ? DS.Palette.error : DS.Palette.success)
                }
                LinearIconButton(
                    systemImage: "arrow.clockwise",
                    disabled: supervisor.isRefreshing,
                    help: "刷新用量与连通状态"
                ) {
                    Task { await supervisor.refreshUsage(forceAgy: true) }
                }
            }
        } content: {
            // MARK: - Antigravity CLI (agy) Quota
            LinearSettingsSection("Agy · CLI Quota") {
                LinearSettingsRow(
                    title: "Antigravity CLI",
                    icon: "terminal",
                    meta: agyStatusMeta,
                    monoMeta: true,
                    statusColor: statusColor(configured: supervisor.agyConfigured, online: supervisor.agyOnline)
                ) {
                    Text(agyStatusBadge)
                        .font(DS.Font.mono(11))
                        .foregroundStyle(statusColor(configured: supervisor.agyConfigured, online: supervisor.agyOnline))
                }

                if let quota = supervisor.agyQuota {
                    LinearSettingsDivider(inset: 54)
                    VStack(spacing: 10) {
                        ForEach(quota.groups) { group in
                            ForEach(group.buckets) { bucket in
                                agyBucketRow(groupName: group.name, bucket: bucket)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }

            // MARK: - TypeSafe AI JEV (System 1)
            LinearSettingsSection("JEV · System 1") {
                LinearSettingsActionRow(
                    title: "API Key",
                    icon: "key",
                    statusColor: statusColor(configured: supervisor.hasJevKey, online: supervisor.jevOnline),
                    trailingValue: statusBadge(configured: supervisor.hasJevKey, online: supervisor.jevOnline),
                    trailingColor: statusColor(configured: supervisor.hasJevKey, online: supervisor.jevOnline)
                ) {
                    openKeyModal(.jevKey)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsActionRow(
                    title: "本月 Token 预算",
                    icon: "gauge.with.dots.needle.33percent",
                    trailingValue: "已用 \(SupervisorStore.formatTokenCount(supervisor.jevMeter.totalTokens)) / \(SupervisorStore.formatTokenCount(supervisor.jevMonthlyBudget)) · \(supervisor.jevMeter.calls) 次 · 剩余 \(Int(supervisor.jevRemainingPercent.rounded()))%",
                    trailingColor: DS.Palette.textSecondary,
                    monoTrailing: true
                ) {
                    openBudgetModal()
                }
            }

            // MARK: - OpenCode Go DeepSeek (System 2)
            LinearSettingsSection("OpenCode Go · System 2") {
                LinearSettingsActionRow(
                    title: "API Key",
                    icon: "key",
                    statusColor: statusColor(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline),
                    trailingValue: statusBadge(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline),
                    trailingColor: statusColor(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline)
                ) {
                    openKeyModal(.opencodeKey)
                }

                if let quota = supervisor.opencodeQuota {
                    LinearSettingsDivider(inset: 54)
                    VStack(spacing: 10) {
                        if let rolling = quota.rolling {
                            quotaDetailRow(label: "5h 滚动窗口", window: rolling)
                        }
                        if let weekly = quota.weekly {
                            quotaDetailRow(label: "周度额度", window: weekly)
                        }
                        if let monthly = quota.monthly {
                            quotaDetailRow(label: "月度套餐余量", window: monthly)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }

            // MARK: - Credential File
            LinearSettingsSection("凭据存储") {
                LinearSettingsRow(
                    title: "凭据文件",
                    icon: "lock.doc",
                    meta: supervisor.envFilePath,
                    monoMeta: true
                ) {
                    Text("chmod 600")
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.success)
                }
            }
        }
        .linearModal(item: $activeModal) { modal in
            switch modal {
            case .jevKey:
                apiKeyModal(
                    title: "JEV API Key",
                    placeholder: supervisor.hasJevKey ? "输入新 Key 覆盖…" : "apikey_…",
                    isConfigured: supervisor.hasJevKey,
                    maskedKey: supervisor.jevKeyMask,
                    online: supervisor.jevOnline,
                    onSave: saveJev,
                    onTest: testJev,
                    onDelete: deleteJev
                )
            case .opencodeKey:
                apiKeyModal(
                    title: "OpenCode Go API Key",
                    placeholder: supervisor.hasOpenCodeKey ? "输入新 Key 覆盖…" : "oc_sk_…",
                    isConfigured: supervisor.hasOpenCodeKey,
                    maskedKey: supervisor.opencodeKeyMask,
                    online: supervisor.opencodeOnline,
                    onSave: saveOpenCode,
                    onTest: testOpenCode,
                    onDelete: deleteOpenCode
                )
            case .jevBudget:
                jevBudgetModal
            }
        }
        .task {
            supervisor.loadFromDisk()
            await supervisor.refreshUsage(forceAgy: false)
        }
    }

    // MARK: - Unified Modals

    private func apiKeyModal(
        title: String,
        placeholder: String,
        isConfigured: Bool,
        maskedKey: String?,
        online: Bool?,
        onSave: @escaping () -> Void,
        onTest: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        LinearSettingsModal(
            title: title,
            width: 440,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                if isConfigured, let maskedKey {
                    LinearModalFieldRow(label: "当前凭据", hint: maskedKey) {
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(statusColor(configured: true, online: online))
                                    .frame(width: 6, height: 6)
                                Text(statusBadge(configured: true, online: online))
                                    .font(DS.Font.mono(10.5))
                                    .foregroundStyle(statusColor(configured: true, online: online))
                            }
                            LinearPillButton(
                                title: testingInModal ? "测试中…" : "测试",
                                disabled: testingInModal
                            ) {
                                onTest()
                            }
                        }
                    }
                    LinearSettingsDivider(inset: 14)
                }

                LinearModalStackedField(label: isConfigured ? "新 Key" : "API Key") {
                    LinearInlineSecureField(
                        placeholder: placeholder,
                        text: $keyInput,
                        width: nil,
                        onSubmit: onSave
                    )
                }
            }

            if let modalFeedback {
                Text(modalFeedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(modalFeedbackIsError ? DS.Palette.error : DS.Palette.success)
            }
        } footerLeading: {
            if isConfigured {
                LinearPillButton(title: "删除", style: .destructive, disabled: testingInModal) {
                    onDelete()
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "保存",
                style: .primary,
                disabled: keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testingInModal
            ) {
                onSave()
            }
        }
    }

    private var jevBudgetModal: some View {
        let resolvedBudget: UInt64? = {
            switch budgetChoice {
            case .preset(let val): return val
            case .custom:
                return UInt64(customBudgetInput.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }()

        return LinearSettingsModal(
            title: "月度 Token 预算",
            width: 430,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalFieldRow(label: "额度") {
                    HStack(spacing: 4) {
                        ForEach(budgetPresets, id: \.value) { preset in
                            LinearChoicePill(
                                title: preset.label,
                                selected: budgetChoice == .preset(preset.value)
                            ) {
                                budgetChoice = .preset(preset.value)
                                modalFeedback = nil
                            }
                        }
                        LinearChoicePill(
                            title: "自定义",
                            selected: budgetChoice == .custom
                        ) {
                            budgetChoice = .custom
                            if customBudgetInput.isEmpty {
                                customBudgetInput = "\(supervisor.jevMonthlyBudget)"
                            }
                            modalFeedback = nil
                        }
                    }
                }

                if budgetChoice == .custom {
                    LinearSettingsDivider(inset: 14)
                    LinearModalFieldRow(label: "Tokens") {
                        LinearInlineField(
                            placeholder: "\(SupervisorStore.defaultJevBudget)",
                            text: $customBudgetInput,
                            mono: true,
                            width: 170,
                            onSubmit: {
                                if let val = resolvedBudget { saveBudget(val) }
                            }
                        )
                    }
                }
            }

            if let modalFeedback {
                Text(modalFeedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(modalFeedbackIsError ? DS.Palette.error : DS.Palette.success)
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "应用",
                style: .primary,
                disabled: resolvedBudget == nil || (resolvedBudget ?? 0) == 0
            ) {
                if let val = resolvedBudget {
                    saveBudget(val)
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private func openKeyModal(_ modal: ActiveModal) {
        keyInput = ""
        modalFeedback = nil
        modalFeedbackIsError = false
        testingInModal = false
        activeModal = modal
    }

    private func openBudgetModal() {
        modalFeedback = nil
        modalFeedbackIsError = false
        let current = supervisor.jevMonthlyBudget
        if let matched = budgetPresets.first(where: { $0.value == current }) {
            budgetChoice = .preset(matched.value)
            customBudgetInput = ""
        } else {
            budgetChoice = .custom
            customBudgetInput = "\(current)"
        }
        activeModal = .jevBudget
    }

    private var agyStatusMeta: String {
        if let quota = supervisor.agyQuota {
            if let account = quota.account, !account.isEmpty {
                return "\(quota.sourceLabel) · \(account)"
            }
            return quota.sourceLabel
        }
        return supervisor.agyStatusMessage ?? "通过 agy usage / /usage 查询"
    }

    private var agyStatusBadge: String {
        if supervisor.agyOnline == true { return "在线" }
        if let msg = supervisor.agyStatusMessage, msg.contains("未登录") { return "未登录" }
        if let msg = supervisor.agyStatusMessage, msg.contains("未检测") { return "未安装" }
        if supervisor.agyOnline == false { return "异常" }
        return "查询中"
    }

    private func agyBucketRow(groupName: String, bucket: SupervisorStore.AgyQuotaBucket) -> some View {
        let shortGroup = groupName.lowercased().contains("gemini") ? "Gemini" : "Claude & GPT"
        let windowLabel = bucket.window == "5h" ? "5h 滚动窗口" : "周度额度"
        let remaining = bucket.remainingPercent
        let resetSuffix = bucket.refreshHint.map { " · \($0) 后刷新" } ?? ""
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(shortGroup) · \(windowLabel)")
                    .interfaceFont(size: 12, weight: .medium)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer()
                Text("剩余 \(Int(remaining.rounded()))%\(resetSuffix)")
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            UsageProgressTrack(remainingPercent: remaining, tint: barColor(remaining: remaining))
                .frame(height: 5)
        }
    }

    private func quotaDetailRow(label: String, window: SupervisorStore.QuotaWindow) -> some View {
        let remaining = window.remainingPercent
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .interfaceFont(size: 12, weight: .medium)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer()
                Text("剩余 \(Int(remaining.rounded()))% · 已用 \(Int(window.usedPercent.rounded()))%")
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            UsageProgressTrack(remainingPercent: remaining, tint: barColor(remaining: remaining))
                .frame(height: 5)
        }
    }

    private func statusBadge(configured: Bool, online: Bool?) -> String {
        if !configured { return "未配置" }
        switch online {
        case .some(true): return "在线"
        case .some(false): return "异常"
        case .none: return "已配置"
        }
    }

    private func statusColor(configured: Bool, online: Bool?) -> Color {
        if !configured { return DS.Palette.textTertiary }
        switch online {
        case .some(true): return DS.Palette.success
        case .some(false): return DS.Palette.error
        case .none: return DS.Palette.stale
        }
    }

    private func barColor(remaining: Double) -> Color {
        if remaining <= 15 { return DS.Palette.error }
        if remaining <= 35 { return DS.Palette.stale }
        return DS.Palette.success
    }

    private func saveJev() {
        do {
            try supervisor.saveJevKey(keyInput)
            keyInput = ""
            noticeIsError = false
            notice = "JEV API Key 已保存"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteJev() {
        do {
            try supervisor.deleteJevKey()
            noticeIsError = false
            notice = "已删除 JEV API Key"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testJev() {
        testingInModal = true
        modalFeedback = nil
        Task {
            let res = await supervisor.testJevConnection()
            testingInModal = false
            switch res {
            case .success(let msg):
                modalFeedbackIsError = false
                modalFeedback = msg
            case .failure(let err):
                modalFeedbackIsError = true
                modalFeedback = err.localizedDescription
            }
        }
    }

    private func saveOpenCode() {
        do {
            try supervisor.saveOpenCodeKey(keyInput)
            keyInput = ""
            noticeIsError = false
            notice = "OpenCode Go API Key 已保存"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteOpenCode() {
        do {
            try supervisor.deleteOpenCodeKey()
            noticeIsError = false
            notice = "已删除 OpenCode Go API Key"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testOpenCode() {
        testingInModal = true
        modalFeedback = nil
        Task {
            let res = await supervisor.testOpenCodeConnection()
            testingInModal = false
            switch res {
            case .success(let msg):
                modalFeedbackIsError = false
                modalFeedback = msg
            case .failure(let err):
                modalFeedbackIsError = true
                modalFeedback = err.localizedDescription
            }
        }
    }

    private func saveBudget(_ val: UInt64) {
        do {
            try supervisor.saveJevMonthlyBudget(val)
            noticeIsError = false
            notice = "JEV 月度预算已更新为 \(SupervisorStore.formatTokenCount(val))"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "更新失败：\(error.localizedDescription)"
        }
    }
}

/// Reusable slim Linear-style progress track showing remaining quota.
struct UsageProgressTrack: View {
    let remainingPercent: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let fraction = CGFloat(max(0, min(1, remainingPercent / 100.0)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DS.Palette.border)
                Capsule()
                    .fill(tint)
                    .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
            }
        }
    }
}
