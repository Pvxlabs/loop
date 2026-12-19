import LoopCore
import SwiftUI

/// Native iOS 26 / 27 Proactive Cruise control & auto-loop launcher sheet,
/// triggered from the prominent Loop ring button on the bottom tab bar.
public struct RemoteCruiseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore
    private let onAdoptedTask: (() -> Void)?

    @State private var selectedCapsuleId: String = "auto"

    public init(
        store: RemoteHubStore,
        onAdoptedTask: (() -> Void)? = nil
    ) {
        self.store = store
        self.onAdoptedTask = onAdoptedTask
    }

    private var autoEnabledBinding: Binding<Bool> {
        Binding(
            get: { store.cruiseConfig.autoIdleEnabled },
            set: { newValue in
                RemoteHaptics.lightImpact()
                var updated = store.cruiseConfig
                updated.autoIdleEnabled = newValue
                if newValue && updated.frequency.lowercased() == "manual" {
                    updated.frequency = "hourly"
                }
                Task { await store.updateCruiseConfig(updated) }
            }
        )
    }

    private var frequencyBinding: Binding<String> {
        Binding(
            get: { store.cruiseConfig.frequency },
            set: { newValue in
                RemoteHaptics.lightImpact()
                var updated = store.cruiseConfig
                updated.frequency = newValue
                Task { await store.updateCruiseConfig(updated) }
            }
        )
    }

    public var body: some View {
        NavigationStack {
            List {
                // Hero Status & One-Tap Launch Card
                Section {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(store.isCruiseActive ? LoopPalette.accent.opacity(0.14) : Color.primary.opacity(0.06))
                                    .frame(width: 44, height: 44)
                                LoopRingGlyph(
                                    size: 20,
                                    color: store.isCruiseActive ? LoopPalette.accent : .primary
                                )
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("Proactive Cruise")
                                        .font(.system(size: 17, weight: .semibold))
                                    statusPill
                                }
                                Text(statusDescription)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let err = store.cruiseError, !err.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(LoopPalette.error)
                                Text(err)
                                    .font(.footnote)
                                    .foregroundStyle(LoopPalette.error)
                            }
                        }

                        GlassEffectContainer(spacing: 10) {
                            HStack(spacing: 10) {
                                Button {
                                    RemoteHaptics.lightImpact()
                                    store.toggleAutoCruise(capsuleId: selectedCapsuleId)
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.isCruiseRunning {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Image(systemName: store.isCruiseActive ? "stop.fill" : "play.fill")
                                                .font(.system(size: 13, weight: .semibold))
                                        }
                                        Text(store.isCruiseActive ? "停止自动循环" : "启动巡航循环")
                                            .font(.system(size: 15, weight: .semibold))
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.glassProminent)
                                .tint(store.isCruiseActive ? LoopPalette.warning : LoopPalette.accent)

                                Button {
                                    RemoteHaptics.lightImpact()
                                    Task { await store.runCruise(capsuleId: selectedCapsuleId) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 13, weight: .semibold))
                                        Text("巡航一次")
                                            .font(.system(size: 14, weight: .medium))
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.glass)
                                .disabled(store.isCruiseRunning)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(RemoteSemanticSurface.canvas)
                }

                // Scope & Schedule Controls
                Section("自动循环设置") {
                    Picker("巡航范围", selection: $selectedCapsuleId) {
                        Text("全部记忆体 (Auto)").tag("auto")
                        ForEach(store.capsules) { capsule in
                            Text(capsule.name).tag(capsule.id)
                        }
                    }

                    Toggle("空闲自动巡航", isOn: autoEnabledBinding)

                    Picker("巡航频率", selection: frequencyBinding) {
                        Text("手动").tag("manual")
                        Text("持续 (15m)").tag("continuous")
                        Text("每小时").tag("hourly")
                        Text("每日").tag("daily")
                    }
                }

                // Pending Proposals
                let pending = store.pendingCruiseProposals
                Section(pending.isEmpty ? "待处理提案" : "待处理提案 · \(pending.count)") {
                    if pending.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(.tertiary)
                            Text("当前暂无待处理巡航提案")
                                .font(.system(size: 14.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        ForEach(pending) { proposal in
                            RemoteCruiseProposalCard(
                                proposal: proposal,
                                onAdopt: {
                                    RemoteHaptics.success()
                                    store.adoptCruiseProposal(proposal)
                                    onAdoptedTask?()
                                    dismiss()
                                },
                                onDismiss: {
                                    RemoteHaptics.lightImpact()
                                    Task {
                                        await store.decideCruiseProposal(id: proposal.id, decision: "dismiss")
                                    }
                                }
                            )
                        }
                    }
                }

                // Recent Cruise Runs
                if !store.cruiseLastRuns.isEmpty {
                    Section("最近巡航记录") {
                        ForEach(store.cruiseLastRuns.keys.sorted(), id: \.self) { key in
                            if let run = store.cruiseLastRuns[key] {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(capsuleDisplayName(for: key))
                                            .font(.system(size: 14, weight: .medium))
                                        Spacer()
                                        if let date = TimestampParser.date(from: run.ranAt) {
                                            Text(RelativeTime.ago(since: date))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if !run.summary.isEmpty {
                                        Text(run.summary)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            #endif
            .scrollContentBackground(.hidden)
            .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
            .navigationTitle("Cruise")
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
            .refreshable {
                await store.refreshNow()
            }
        }
    }

    private var statusPill: some View {
        let active = store.isCruiseActive
        let text = store.isCruiseRunning ? "巡航中" : (active ? "自动循环中" : "已暂停")
        let tint = store.isCruiseRunning ? LoopPalette.accent : (active ? LoopPalette.success : Color.secondary)
        return Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(tint.opacity(0.12)))
    }

    private var statusDescription: String {
        if store.isCruiseRunning {
            return "正在扫描记忆体与仓库状态，生成可执行提案…"
        }
        if store.cruiseConfig.autoIdleEnabled {
            let freqLabel: String = {
                switch store.cruiseConfig.frequency.lowercased() {
                case "continuous": return "每 15 分钟持续"
                case "hourly": return "每小时"
                case "daily": return "每日"
                default: return "空闲时"
                }
            }()
            return "\(freqLabel)自动巡航，发现问题后推送提案到 Inbox"
        }
        return "空闲时自动扫描记忆体、策略与节点状态并生成提案"
    }

    private func capsuleDisplayName(for id: String) -> String {
        if id == "auto" { return "全部记忆体" }
        return store.capsules.first(where: { $0.id == id })?.name ?? id
    }
}

/// Reusable card for a Proactive Cruise proposal (used in both `Inbox` and `RemoteCruiseSheet`).
struct RemoteCruiseProposalCard: View {
    let proposal: CruiseProposal
    let onAdopt: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(proposal.displayType)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LoopPalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(LoopPalette.accent.opacity(0.12)))

                if !proposal.capsuleName.isEmpty {
                    Text(proposal.capsuleName)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if let date = TimestampParser.date(from: proposal.createdAt) {
                    Text(RelativeTime.ago(since: date))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            Text(proposal.title)
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Text(proposal.displayImpact)
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if let sourceURL = proposal.validSourceURL {
                Link(destination: sourceURL) {
                    Label(proposal.displaySourceLabel, systemImage: "arrow.up.right.square")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(LoopPalette.accent)
                }
            }

            HStack(spacing: 10) {
                Button(action: onAdopt) {
                    Label("采纳并执行", systemImage: "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(LoopPalette.accent.opacity(0.14)))
                        .foregroundStyle(LoopPalette.accent)
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Text("忽略")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 6)
    }
}
