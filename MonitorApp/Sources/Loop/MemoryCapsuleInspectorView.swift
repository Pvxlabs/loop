import AppKit
import SwiftUI

struct MemoryCapsuleInspectorView: View {
    let store: MonitorStore
    @ObservedObject private var domainStore: CapsuleCruiseStore
    @ObservedObject var memoryStore: MemoryStore

    let selection: MemoryGraphSelection
    let sshAlias: String
    let activeScope: MemoryScope
    let searchText: String
    let onSelectCapsule: (String) -> Void
    let onAdoptProposal: (CruiseProposal) -> Void
    let onOpenTask: (String) -> Void
    let onCopyText: (String, String) -> Void
    let onClose: () -> Void

    init(
        store: MonitorStore,
        memoryStore: MemoryStore,
        selection: MemoryGraphSelection,
        sshAlias: String,
        activeScope: MemoryScope,
        searchText: String,
        onSelectCapsule: @escaping (String) -> Void,
        onAdoptProposal: @escaping (CruiseProposal) -> Void,
        onOpenTask: @escaping (String) -> Void,
        onCopyText: @escaping (String, String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        _domainStore = ObservedObject(wrappedValue: store.domainStore)
        _memoryStore = ObservedObject(wrappedValue: memoryStore)
        self.selection = selection
        self.sshAlias = sshAlias
        self.activeScope = activeScope
        self.searchText = searchText
        self.onSelectCapsule = onSelectCapsule
        self.onAdoptProposal = onAdoptProposal
        self.onOpenTask = onOpenTask
        self.onCopyText = onCopyText
        self.onClose = onClose
    }

    @State private var draftID = ""
    @State private var draftName = ""
    @State private var draftIcon = "sparkles"
    @State private var draftOrigin: MemoryCapsule.Origin = .custom
    @State private var draftDescription = ""
    @State private var draftRepos: [String] = []
    @State private var draftMemoryProjects: [String] = []
    @State private var draftMcps: [String] = []
    @State private var draftSkills: [String] = []
    @State private var draftKeywords: [String] = []
    @State private var draftExternalSources: [ExternalSourceSpec] = []
    @State private var showAddSourceForm = false
    @State private var newSourceKind = "atom_rss"
    @State private var newSourceLabel = ""
    @State private var newSourceTarget = ""
    @State private var draftRoutingHint = ""
    @State private var draftLiked: [String] = []
    @State private var draftDisliked: [String] = []
    @State private var draftUseCount: UInt64 = 0
    @State private var confirmDelete = false
    @State private var savedToast = false

    @State private var isEditingEntry = false
    @State private var entryDraftText = ""

    private static let iconOptions = [
        "sparkles",
        "brain",
        "chart.line.uptrend.xyaxis",
        "arrow.triangle.2.circlepath",
        "server.rack",
        "cpu",
        "terminal",
        "doc.text",
        "folder",
        "globe",
    ]

    private var selectedCapsule: MemoryCapsule? {
        guard case .capsule(let id) = selection else { return nil }
        return store.capsules.first { $0.id == id }
    }

    private var selectedEntry: MemoryEntryItem? {
        guard case .entry(let id) = selection else { return nil }
        return memoryStore.entries.first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch selection {
            case .capsule:
                if let capsule = selectedCapsule {
                    capsuleInspectorContent(capsule: capsule, isNew: false)
                } else {
                    missingTargetState(title: "未找到记忆体")
                }
            case .newCapsule:
                capsuleInspectorContent(capsule: nil, isNew: true)
            case .entry:
                if let entry = selectedEntry {
                    entryInspectorContent(entry: entry)
                } else {
                    missingTargetState(title: "未找到记忆条目")
                }
            case .repo(let repoName, let capsuleIDs):
                repoInspectorContent(repoName: repoName, capsuleIDs: capsuleIDs)
            case .tool(let nodeID):
                toolInspectorContent(nodeID: nodeID)
            }
        }
        .frame(width: 332)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 14, x: 0, y: 6)
        .onAppear { syncDraftFromSelection() }
        .onChange(of: selection) { syncDraftFromSelection() }
    }

    // MARK: - Capsule Inspector & Editor

    @ViewBuilder
    private func capsuleInspectorContent(capsule: MemoryCapsule?, isNew: Bool) -> some View {
        capsuleHeader(capsule: capsule, isNew: isNew)
        Divider().overlay(DS.Palette.divider)

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let err = store.capsuleError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(DS.Palette.warning)
                        Text(err)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.warning.opacity(0.10)))
                }

                if !isNew, let capsule {
                    let pending = store.cruiseProposals.filter {
                        $0.capsuleId == capsule.id && $0.status.lowercased() == "pending"
                    }
                    if !pending.isEmpty {
                        pendingProposalsSection(pending)
                    }

                    if let ledger = capsule.ledger,
                       !ledger.activeGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        capsuleLedgerSection(ledger: ledger)
                    }
                    repoFactsSection(capsule: capsule)
                    injectionBudgetSection(capsule: capsule)
                }

                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("简介与路由提示")
                    TextField("领域描述…", text: $draftDescription, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(2...4)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.75)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))

                    TextField("模型路由提示（可选）…", text: $draftRoutingHint, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1...3)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.75)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
                }

                CapsuleTagEditor(
                    title: "REPOS",
                    placeholder: "添加仓库（如 loop / ORION）",
                    items: $draftRepos,
                    tint: DS.Palette.success
                )
                CapsuleTagEditor(
                    title: "MEMORY PROJECTS",
                    placeholder: "添加记忆项目白名单",
                    items: $draftMemoryProjects,
                    tint: DS.Palette.accent
                )
                CapsuleTagEditor(
                    title: "MCPS",
                    placeholder: "添加 MCP 服务名",
                    items: $draftMcps,
                    tint: DS.Palette.textSecondary
                )
                CapsuleTagEditor(
                    title: "SKILLS & RUNBOOKS",
                    placeholder: "添加 Skill 或 Runbook",
                    items: $draftSkills,
                    tint: DS.Palette.synthetic
                )
                CapsuleTagEditor(
                    title: "KEYWORDS",
                    placeholder: "添加自动匹配关键词",
                    items: $draftKeywords,
                    tint: DS.Palette.warning
                )

                externalSourcesSection

                if !draftLiked.isEmpty || !draftDisliked.isEmpty {
                    preferenceSignalsSection
                }
            }
            .padding(14)
        }

        Divider().overlay(DS.Palette.divider)
        capsuleFooter(capsule: capsule, isNew: isNew)
    }

    private func capsuleHeader(capsule: MemoryCapsule?, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(Self.iconOptions, id: \.self) { symbol in
                        Button {
                            draftIcon = symbol
                        } label: {
                            Label(symbol, systemImage: symbol)
                        }
                    }
                } label: {
                    Image(systemName: validatedSymbol(draftIcon))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(originColor(draftOrigin))
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(originColor(draftOrigin).opacity(0.14)))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(originColor(draftOrigin).opacity(0.35), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                TextField(isNew ? "新记忆体名称…" : "记忆体名称", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(DS.Font.rowTitle)
                    .foregroundStyle(DS.Palette.textPrimary)

                Spacer(minLength: 4)

                if !isNew, let capsule {
                    let isCruising = store.cruiseRunningCapsules.contains(capsule.id)
                    if isCruising {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.68)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.7)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
                    } else {
                        Menu {
                            Button("全车道巡航 (Auto)") {
                                Task { await store.triggerCruiseRun(capsuleID: capsule.id, lane: "all") }
                            }
                            Divider()
                            Button("记忆自愈 (Hygiene)") {
                                Task { await store.triggerCruiseRun(capsuleID: capsule.id, lane: "hygiene") }
                            }
                            Button("技能反刍 (Rumination)") {
                                Task { await store.triggerCruiseRun(capsuleID: capsule.id, lane: "rumination") }
                            }
                            Button("演进提案 (Proposal)") {
                                Task { await store.triggerCruiseRun(capsuleID: capsule.id, lane: "proposal") }
                            }
                        } label: {
                            Image(systemName: "safari")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 24, height: 24)
                                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.7)))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Cruise 2.0 多车道定向巡航")
                    }
                }

                closeButton
            }

            HStack(spacing: 6) {
                if !isNew {
                    Text(draftID)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                } else {
                    Text("NEW CAPSULE")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .foregroundStyle(DS.Palette.accent)
                }

                originBadge(draftOrigin)

                if !isNew && draftOrigin == .auto, let capsule {
                    Button {
                        Task { await promoteAutoCapsule(capsule) }
                    } label: {
                        Text("转正")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(DS.Palette.accent.opacity(0.14)))
                            .overlay(Capsule().strokeBorder(DS.Palette.accent.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("将自动孵化的记忆体转为 Custom 永久记忆体")
                }

                Spacer()

                if !isNew && draftUseCount > 0 {
                    Text("\(draftUseCount) 次调用")
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func pendingProposalsSection(_ proposals: [CruiseProposal]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("巡航提案 · \(proposals.count)")
            ForEach(proposals) { prop in
                InspectorCruiseProposalRow(
                    proposal: prop,
                    isLearning: store.learningProposalID == prop.id,
                    onAdopt: { onAdoptProposal(prop) },
                    onLearnSkill: {
                        Task { _ = await store.learnSkillFromCruiseProposal(prop, sshAlias: sshAlias) }
                    },
                    onDismiss: {
                        Task { await store.decideCruiseProposal(id: prop.id, decision: "dismiss") }
                    }
                )
            }
        }
    }

    private func repoFactsSection(capsule: MemoryCapsule) -> some View {
        let items: [RepoFactsStatus] = capsule.repoFacts.isEmpty
            ? capsule.repos.map { RepoFactsStatus(repo: $0) }
            : capsule.repoFacts

        return Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("关联仓库 & FACTS.MD")
                    ForEach(items) { item in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(item.exists ? DS.Palette.success : DS.Palette.unknown)
                                .frame(width: 6, height: 6)
                            Text(item.repo)
                                .font(DS.Font.mono(10.5, weight: .medium))
                                .foregroundStyle(DS.Palette.textPrimary)
                            Spacer(minLength: 4)
                            if item.exists {
                                Text("\(item.lineCount) 行")
                                    .font(DS.Font.mono(9.5))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.success)
                            } else {
                                Text("未发现 FACTS.md")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.6)))
                        .help(item.path ?? item.repo)
                    }
                }
            }
        }
    }

    private func capsuleLedgerSection(ledger: CapsuleLedger) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionLabel("交接台账")
                Spacer()
                if let taskRef = ledger.lastTaskRef, !taskRef.isEmpty {
                    Button {
                        onOpenTask(taskRef)
                    } label: {
                        Text(taskRef)
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(ledger.activeGoal)
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(2)

                if !ledger.openBlockers.isEmpty {
                    ForEach(ledger.openBlockers, id: \.self) { blocker in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Circle().fill(DS.Palette.warning).frame(width: 4.5, height: 4.5)
                            Text(blocker)
                                .font(DS.Font.mono(9.5))
                                .foregroundStyle(DS.Palette.warning)
                                .lineLimit(2)
                        }
                    }
                }

                if let next = ledger.nextStep, !next.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                        Text(next)
                            .font(DS.Font.mono(9.5))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(2)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.6)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
    }

    private func injectionBudgetSection(capsule: MemoryCapsule) -> some View {
        let preview = MemoryMarkdownCodec.renderCapsulePromptPreview(
            entries: memoryStore.entries,
            capsule: capsule,
            query: searchText
        )
        let targetProject = capsule.memoryProjects.first {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("global") != .orderedSame
        } ?? "global"

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionLabel("注入预算")
                Spacer()
                Button {
                    Task {
                        await memoryStore.consolidateMemory(
                            project: targetProject,
                            sshAlias: sshAlias,
                            activeScope: activeScope,
                            query: searchText
                        )
                    }
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isConsolidating {
                            ProgressView().controlSize(.mini).scaleEffect(0.62)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        Text(memoryStore.isConsolidating ? "整理中…" : "蒸馏整理")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(memoryStore.isConsolidating)
                .help("使用 DeepSeek Flash 合并冗余记忆并归档过期条目")
            }

            VStack(alignment: .leading, spacing: 5) {
                budgetRow(label: "L1 索引", used: preview.memoryChars, cap: preview.maxChars, note: "\(preview.includedIDs.count)/\(preview.activeCount) 条")
                HStack {
                    Text("L0 核心")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Spacer()
                    Text("\(preview.capsuleHeaderChars) · 总计 \(preview.usedChars) chars")
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                if let lastRun = store.cruiseLastRuns[capsule.id],
                   let laneSummary = lastRun.lanes?.compactMetricsText {
                    HStack {
                        Text("Cruise 2.0")
                            .font(DS.Font.mono(9.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Spacer()
                        Text(laneSummary)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.accent)
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.6)))

            if let msg = memoryStore.lastConsolidateMessage, !msg.isEmpty {
                Text(msg)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(2)
            }
        }
    }

    private func budgetRow(label: String, used: Int, cap: Int, note: String) -> some View {
        let ratio = min(1.0, Double(used) / Double(max(1, cap)))
        let barColor: Color = ratio >= 0.85 ? DS.Palette.warning : DS.Palette.accent
        return HStack(spacing: 8) {
            Text(label)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 48, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.Palette.border)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(used > 0 ? 3 : 0, geo.size.width * ratio))
                }
            }
            .frame(height: 3.5)
            Text("\(formatCompactChars(used))/\(formatCompactChars(cap)) · \(note)")
                .font(DS.Font.mono(9))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .fixedSize()
        }
    }

    private func formatCompactChars(_ count: Int) -> String {
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }

    private var preferenceSignalsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("偏好信号")
            if !draftLiked.isEmpty {
                preferenceChipList(title: "Liked", items: $draftLiked, tint: DS.Palette.success)
            }
            if !draftDisliked.isEmpty {
                preferenceChipList(title: "Disliked", items: $draftDisliked, tint: DS.Palette.warning)
            }
        }
    }

    private func preferenceChipList(title: String, items: Binding<[String]>, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DS.Font.mono(9, weight: .medium))
                .foregroundStyle(DS.Palette.textTertiary)
            FlowWrapLayout(spacing: 5) {
                ForEach(Array(items.wrappedValue.enumerated()), id: \.offset) { idx, val in
                    HStack(spacing: 4) {
                        Circle().fill(tint).frame(width: 4.5, height: 4.5)
                        Text(val)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        Button {
                            items.wrappedValue.remove(at: idx)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(tint.opacity(0.10)))
                    .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.8))
                }
            }
        }
    }

    private func capsuleFooter(capsule: MemoryCapsule?, isNew: Bool) -> some View {
        HStack(spacing: 8) {
            if !isNew, let capsule, capsule.origin != .builtin {
                if confirmDelete {
                    Button("确认删除") {
                        Task {
                            if await store.deleteCapsule(id: capsule.id) {
                                onClose()
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.error)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.error.opacity(0.14)))

                    Button("取消") {
                        confirmDelete = false
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                } else {
                    Button {
                        confirmDelete = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(DS.Palette.error.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.error.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("删除记忆体")
                }
            }

            Spacer()

            if savedToast {
                Text("已保存")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.success)
            }

            let canSave = !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.isMutatingCapsule
            Button {
                Task { await saveCapsuleDraft(existing: capsule, isNew: isNew) }
            } label: {
                HStack(spacing: 5) {
                    if store.isMutatingCapsule {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    }
                    Text(isNew ? "创建记忆体" : "保存更改")
                        .font(DS.Font.metaEmphasis)
                }
                .foregroundStyle(canSave ? Color.white : DS.Palette.textTertiary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(canSave ? DS.Palette.accent : DS.Palette.surfaceSecondary))
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Memory Entry Inspector

    private func entryInspectorContent(entry: MemoryEntryItem) -> some View {
        let bucketColor = entry.bucket == .decisions ? DS.Palette.accent : Color(nsColor: NSColor(name: nil) { app in
            app.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(srgbRed: 0.30, green: 0.72, blue: 0.67, alpha: 1.0)
                : NSColor(srgbRed: 0.16, green: 0.61, blue: 0.56, alpha: 1.0)
        })
        return Group {
            HStack(spacing: 8) {
                Circle().fill(bucketColor).frame(width: 8, height: 8)
                Text(entry.bucket.title)
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                Text(entry.scopeLabel)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(DS.Palette.surfaceSecondary))
                Spacer()
                closeButton
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(DS.Palette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isEditingEntry {
                        TextEditor(text: $entryDraftText)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .frame(minHeight: 110)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surface.opacity(0.85)))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.accent.opacity(0.6), lineWidth: 1))
                    } else {
                        Text(entry.text)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surface.opacity(0.65)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        sectionLabel("元数据")
                        metaRow("ID", entry.id)
                        metaRow("节点", entry.host)
                        metaRow("效用", entry.utility > 0 ? "★+\(entry.utility)" : (entry.utility < 0 ? "★\(entry.utility)" : "0"))
                        if entry.expansions > 0 || entry.exposures > 0 {
                            metaRow("展开 / 曝光", "\(entry.expansions) / \(entry.exposures)")
                        }
                        if !entry.paths.isEmpty {
                            metaRow("路径作用域", entry.paths.joined(separator: ", "))
                        }
                        if entry.isInvalidated {
                            metaRow("软失效", entry.supersededBy ?? entry.invalidatedAt ?? "已失效")
                        }
                        metaRow("时间", entry.shortDay)
                        metaRow("更新", entry.effectiveUpdatedAt)
                        if let taskRef = entry.taskRef {
                            HStack {
                                Text("关联任务")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Spacer()
                                Button {
                                    onOpenTask(taskRef)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(taskRef)
                                            .font(DS.Font.mono(10, weight: .semibold))
                                        Image(systemName: "arrow.up.right.square")
                                            .font(.system(size: 9.5))
                                    }
                                    .foregroundStyle(DS.Palette.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(14)
            }

            Divider().overlay(DS.Palette.divider)

            HStack(spacing: 8) {
                if isEditingEntry {
                    Button("保存") {
                        let text = entryDraftText
                        Task {
                            let ok = await memoryStore.editEntry(
                                entry,
                                newText: text,
                                sshAlias: sshAlias,
                                activeScope: activeScope,
                                query: searchText
                            )
                            if ok { isEditingEntry = false }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.accent))

                    Button("取消") {
                        isEditingEntry = false
                        entryDraftText = entry.text
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                } else {
                    Button {
                        entryDraftText = entry.text
                        isEditingEntry = true
                    } label: {
                        Label("编辑", systemImage: "pencil")
                            .font(DS.Font.metaEmphasis)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(DS.Palette.textPrimary)

                    Button {
                        onCopyText(entry.text, entry.id)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(DS.Font.meta)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(DS.Palette.textSecondary)

                    Button {
                        Task {
                            if entry.isInvalidated {
                                _ = await memoryStore.restoreEntry(
                                    entry,
                                    sshAlias: sshAlias,
                                    activeScope: activeScope,
                                    query: searchText
                                )
                            } else {
                                let ok = await memoryStore.softInvalidateEntry(
                                    entry,
                                    reason: "manual",
                                    sshAlias: sshAlias,
                                    activeScope: activeScope,
                                    query: searchText
                                )
                                if ok { onClose() }
                            }
                        }
                    } label: {
                        Label(
                            entry.isInvalidated ? "恢复" : "软失效",
                            systemImage: entry.isInvalidated ? "arrow.uturn.backward" : "archivebox"
                        )
                        .font(DS.Font.meta)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(entry.isInvalidated ? DS.Palette.accent : DS.Palette.warning)

                    Spacer()

                    Button {
                        Task {
                            let ok = await memoryStore.deleteEntry(
                                entry,
                                sshAlias: sshAlias,
                                activeScope: activeScope,
                                query: searchText
                            )
                            if ok { onClose() }
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(DS.Palette.error)
                            .frame(width: 26, height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.error.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Repo & Tool Inspectors

    private func repoInspectorContent(repoName: String, capsuleIDs: [String]) -> some View {
        let matchedFacts = store.capsules
            .flatMap(\.repoFacts)
            .first { $0.repo.caseInsensitiveCompare(repoName) == .orderedSame }

        return Group {
            HStack(spacing: 8) {
                Circle()
                    .fill(matchedFacts?.exists == true ? DS.Palette.success : DS.Palette.unknown)
                    .frame(width: 8, height: 8)
                Text(repoName)
                    .font(DS.Font.rowTitle)
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer()
                closeButton
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(DS.Palette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionLabel("FACTS.MD 状态")
                        metaRow("存在", matchedFacts?.exists == true ? "是" : "未找到")
                        if let facts = matchedFacts, facts.exists {
                            metaRow("行数", "\(facts.lineCount) 行")
                            if let upd = facts.updatedAt {
                                metaRow("更新", upd)
                            }
                        }
                        if let path = matchedFacts?.path {
                            Text(path)
                                .font(DS.Font.mono(9.5))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.65)))

                            HStack(spacing: 8) {
                                Button("复制路径") {
                                    onCopyText(path, "路径")
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .foregroundStyle(DS.Palette.accent)

                                if FileManager.default.fileExists(atPath: path) {
                                    Button("在 Finder 中显示") {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                                    }
                                    .buttonStyle(.plain)
                                    .font(DS.Font.mono(9.5, weight: .medium))
                                    .foregroundStyle(DS.Palette.textSecondary)
                                }
                            }
                        }
                    }

                    owningCapsulesSection(capsuleIDs: capsuleIDs)
                }
                .padding(14)
            }
        }
    }

    private func toolInspectorContent(nodeID: String) -> some View {
        let isMCP = nodeID.hasPrefix("mcp:")
        let key = nodeID.replacingOccurrences(of: "mcp:", with: "").replacingOccurrences(of: "skill:", with: "")
        let matchingCapsules = store.capsules.filter { cap in
            if isMCP {
                return cap.mcps.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }
            } else {
                return cap.skillsAndRunbooks.contains {
                    TaskSummaryContext.shortSkillTitle(from: $0).lowercased() == key
                }
            }
        }
        let displayTitle: String = {
            if isMCP {
                return matchingCapsules.flatMap(\.mcps).first { $0.lowercased() == key } ?? key
            } else {
                return matchingCapsules.flatMap(\.skillsAndRunbooks)
                    .map(TaskSummaryContext.shortSkillTitle(from:))
                    .first { $0.lowercased() == key } ?? key
            }
        }()
        let fullDescriptions: [String] = isMCP
            ? ["通过 Capsule MCP 白名单挂载到任务上下文的 MCP 服务。"]
            : matchingCapsules.flatMap(\.skillsAndRunbooks).filter {
                TaskSummaryContext.shortSkillTitle(from: $0).lowercased() == key
            }

        return Group {
            HStack(spacing: 8) {
                Text(isMCP ? "MCP" : "SKILL")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(isMCP ? DS.Palette.textSecondary : DS.Palette.synthetic)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill((isMCP ? DS.Palette.textSecondary : DS.Palette.synthetic).opacity(0.14)))
                Text(displayTitle)
                    .font(DS.Font.rowTitle)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                closeButton
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(DS.Palette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionLabel("工具说明")
                        ForEach(Array(Set(fullDescriptions)).sorted(), id: \.self) { desc in
                            Text(desc)
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Palette.textSecondary)
                                .textSelection(.enabled)
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surface.opacity(0.65)))
                        }
                    }

                    owningCapsulesSection(capsuleIDs: matchingCapsules.map(\.id))
                }
                .padding(14)
            }
        }
    }

    private func owningCapsulesSection(capsuleIDs: [String]) -> some View {
        let caps = store.capsules.filter { capsuleIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 6) {
            sectionLabel("所属记忆体")
            FlowWrapLayout(spacing: 6) {
                ForEach(caps) { cap in
                    Button {
                        onSelectCapsule(cap.id)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: validatedSymbol(cap.icon))
                                .font(.system(size: 10, weight: .semibold))
                            Text(cap.name)
                                .font(DS.Font.metaEmphasis)
                        }
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(DS.Palette.accent.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
        }
    }

    // MARK: - Helpers & Draft Actions

    private func missingTargetState(title: String) -> some View {
        VStack(spacing: 10) {
            HStack {
                Spacer()
                closeButton
            }
            Spacer()
            Text(title)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer()
        }
        .padding(14)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DS.Palette.textSecondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(DS.Palette.surfaceSecondary.opacity(0.7)))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(DS.Font.mono(9, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(DS.Palette.textTertiary)
    }

    private func metaRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
            Spacer()
            Text(value)
                .font(DS.Font.mono(10))
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
    }

    private func originColor(_ origin: MemoryCapsule.Origin) -> Color {
        switch origin {
        case .builtin: return DS.Palette.accent
        case .auto: return DS.Palette.warning
        case .custom: return DS.Palette.synthetic
        }
    }

    private func originBadge(_ origin: MemoryCapsule.Origin) -> some View {
        let label: String = {
            switch origin {
            case .builtin: return "Builtin"
            case .auto: return "Auto"
            case .custom: return "Custom"
            }
        }()
        let color = originColor(origin)
        return Text(label)
            .font(DS.Font.mono(9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private func validatedSymbol(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil else {
            return "sparkles"
        }
        return trimmed
    }

    private var externalSourcesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionLabel("外循环信源 · \(draftExternalSources.count)")
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        showAddSourceForm.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: showAddSourceForm ? "minus" : "plus")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(showAddSourceForm ? "收起" : "添加")
                            .font(DS.Font.mono(9.5, weight: .medium))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(DS.Palette.accent.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            if draftExternalSources.isEmpty && !showAddSourceForm {
                Text("暂无配置信源，保存后立即生效")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
            } else {
                VStack(spacing: 4) {
                    ForEach(Array(draftExternalSources.enumerated()), id: \.element.id) { idx, src in
                        HStack(spacing: 6) {
                            Button {
                                draftExternalSources[idx].enabled.toggle()
                            } label: {
                                Circle()
                                    .fill(src.enabled ? DS.Palette.success : DS.Palette.unknown)
                                    .frame(width: 6.5, height: 6.5)
                                    .padding(3)
                            }
                            .buttonStyle(.plain)
                            .help(src.enabled ? "点击停用" : "点击启用")

                            Text(externalSourceKindBadge(src.kind))
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(DS.Palette.surfaceSecondary))

                            VStack(alignment: .leading, spacing: 1) {
                                Text(src.label.isEmpty ? src.id : src.label)
                                    .font(DS.Font.metaEmphasis)
                                    .foregroundStyle(src.enabled ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                    .lineLimit(1)
                                Text(src.target)
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                draftExternalSources.remove(at: idx)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                            .help("移除该信源")
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.6)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border.opacity(0.7), lineWidth: 0.8))
                    }
                }
            }

            if showAddSourceForm {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach([("atom_rss", "RSS"), ("github_commits", "GitHub"), ("arxiv", "arXiv")], id: \.0) { kind, title in
                            Button {
                                newSourceKind = kind
                            } label: {
                                Text(title)
                                    .font(DS.Font.mono(9.5, weight: newSourceKind == kind ? .semibold : .medium))
                                    .foregroundStyle(newSourceKind == kind ? DS.Palette.accent : DS.Palette.textSecondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(newSourceKind == kind ? DS.Palette.accent.opacity(0.14) : DS.Palette.surfaceSecondary))
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                    }

                    TextField("名称（如 Simon Willison Blog）", text: $newSourceLabel)
                        .textFieldStyle(.plain)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 25)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface.opacity(0.85)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))

                    TextField(externalSourceTargetPlaceholder(newSourceKind), text: $newSourceTarget)
                        .textFieldStyle(.plain)
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 25)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface.opacity(0.85)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                        .onSubmit { appendExternalSource() }

                    HStack {
                        Spacer()
                        let canAdd = !newSourceTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button("添加信源") {
                            appendExternalSource()
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(canAdd ? DS.Palette.accent : DS.Palette.textTertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(canAdd ? DS.Palette.accent.opacity(0.14) : DS.Palette.surfaceSecondary))
                        .disabled(!canAdd)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surface.opacity(0.75)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
        }
    }

    private func externalSourceKindBadge(_ kind: String) -> String {
        switch kind.lowercased() {
        case "github_commits": return "GitHub"
        case "arxiv": return "arXiv"
        default: return "RSS"
        }
    }

    private func externalSourceTargetPlaceholder(_ kind: String) -> String {
        switch kind {
        case "github_commits": return "owner/repo（如 tokio-rs/tokio）"
        case "arxiv": return "arXiv 检索式（如 cat:q-fin.TR）"
        default: return "Atom / RSS URL（https://…）"
        }
    }

    private func appendExternalSource() {
        let target = newSourceTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let label = newSourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = label.isEmpty ? target : label
        let slugBase = (label.isEmpty ? target : label)
            .lowercased()
            .map { $0.isLetter || $0.isNumber ? String($0) : "-" }
            .joined()
            .split(separator: "-")
            .joined(separator: "-")
        let rawID = String(slugBase.prefix(32))
        let finalID = rawID.isEmpty ? "src-\(draftExternalSources.count + 1)" : rawID
        if !draftExternalSources.contains(where: { $0.id == finalID || $0.target.caseInsensitiveCompare(target) == .orderedSame }) {
            draftExternalSources.append(
                ExternalSourceSpec(
                    id: finalID,
                    label: resolvedLabel,
                    kind: newSourceKind,
                    target: target,
                    enabled: true,
                    maxItems: 3
                )
            )
        }
        newSourceLabel = ""
        newSourceTarget = ""
        showAddSourceForm = false
    }

    private func syncDraftFromSelection() {
        confirmDelete = false
        savedToast = false
        isEditingEntry = false
        showAddSourceForm = false
        newSourceLabel = ""
        newSourceTarget = ""

        switch selection {
        case .capsule:
            if let cap = selectedCapsule {
                draftID = cap.id
                draftName = cap.name
                draftIcon = cap.icon
                draftOrigin = cap.origin
                draftDescription = cap.description
                draftRepos = cap.repos
                draftMemoryProjects = cap.memoryProjects
                draftMcps = cap.mcps
                draftSkills = cap.skillsAndRunbooks
                draftKeywords = cap.keywords
                draftExternalSources = cap.externalSources
                draftRoutingHint = cap.routingHint
                draftLiked = cap.preferenceSignals.liked
                draftDisliked = cap.preferenceSignals.disliked
                draftUseCount = cap.useCount
            }
        case .newCapsule:
            draftID = ""
            draftName = ""
            draftIcon = "sparkles"
            draftOrigin = .custom
            draftDescription = ""
            draftRepos = []
            draftMemoryProjects = []
            draftMcps = []
            draftSkills = []
            draftKeywords = []
            draftExternalSources = []
            draftRoutingHint = ""
            draftLiked = []
            draftDisliked = []
            draftUseCount = 0
        case .entry:
            if let entry = selectedEntry {
                entryDraftText = entry.text
            }
        case .repo, .tool:
            break
        }
    }

    private func promoteAutoCapsule(_ capsule: MemoryCapsule) async {
        draftOrigin = .custom
        await saveCapsuleDraft(existing: capsule, isNew: false, overrideOrigin: .custom)
    }

    private func saveCapsuleDraft(
        existing: MemoryCapsule?,
        isNew: Bool,
        overrideOrigin: MemoryCapsule.Origin? = nil
    ) async {
        let payload = MemoryCapsule(
            id: isNew ? "" : (existing?.id ?? draftID),
            name: draftName.trimmingCharacters(in: .whitespacesAndNewlines),
            icon: draftIcon,
            origin: overrideOrigin ?? (isNew ? .custom : draftOrigin),
            description: draftDescription.trimmingCharacters(in: .whitespacesAndNewlines),
            repos: draftRepos,
            memoryProjects: draftMemoryProjects,
            mcps: draftMcps,
            skillsAndRunbooks: draftSkills,
            learnedSkills: existing?.learnedSkills ?? [],
            externalSources: draftExternalSources,
            routingHint: draftRoutingHint.trimmingCharacters(in: .whitespacesAndNewlines),
            keywords: draftKeywords,
            useCount: draftUseCount,
            updatedAt: existing?.updatedAt ?? "",
            preferenceSignals: CapsulePreferences(liked: draftLiked, disliked: draftDisliked)
        )
        let ok = await store.upsertCapsule(payload)
        if ok {
            if isNew {
                let targetName = payload.name
                if let created = store.capsules.first(where: { $0.name.caseInsensitiveCompare(targetName) == .orderedSame }) {
                    onSelectCapsule(created.id)
                }
            }
            savedToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                savedToast = false
            }
        }
    }
}

// MARK: - Inline Tag Editor & Flow Layout

private struct CapsuleTagEditor: View {
    let title: String
    let placeholder: String
    @Binding var items: [String]
    let tint: Color

    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(DS.Font.mono(9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DS.Palette.textTertiary)

            if !items.isEmpty {
                FlowWrapLayout(spacing: 5) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                        HStack(spacing: 4) {
                            Text(item)
                                .font(DS.Font.mono(10))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)
                            Button {
                                items.remove(at: idx)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(tint.opacity(0.11)))
                        .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.8))
                    }
                }
            }

            HStack(spacing: 6) {
                TextField(placeholder, text: $input)
                    .textFieldStyle(.plain)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .onSubmit { appendInput() }
                Button {
                    appendInput()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DS.Palette.textTertiary : DS.Palette.accent)
                }
                .buttonStyle(.plain)
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface.opacity(0.75)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
    }

    private func appendInput() {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !items.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            items.append(trimmed)
        }
        input = ""
    }
}

private struct FlowWrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 280
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct InspectorCruiseProposalRow: View {
    let proposal: CruiseProposal
    let isLearning: Bool
    let onAdopt: () -> Void
    let onLearnSkill: () -> Void
    let onDismiss: () -> Void

    @State private var expanded = false
    @State private var hovering = false
    @State private var sentToGemini = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    GizaOrbBackground(warmVariant: true, isSelected: expanded, isHovering: hovering)
                        .frame(width: 18, height: 18)

                    Text(proposal.title)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(expanded ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { hovering = $0 }

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Divider().overlay(DS.Palette.divider)

                    detailRow(label: "标题") {
                        Text(proposal.title)
                            .font(DS.Font.metaEmphasis)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    detailRow(label: "类型") {
                        Text(proposal.displayType)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(DS.Palette.surfaceSecondary))
                    }

                    detailRow(label: "影响") {
                        Text(proposal.displayImpact)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let url = proposal.validSourceURL {
                        detailRow(label: "来源") {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(proposal.displaySourceLabel)
                                        .font(DS.Font.mono(9.5, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 8, weight: .semibold))
                                }
                                .foregroundStyle(DS.Palette.accent)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .onHover { inside in
                                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                            }
                            .help(url.absoluteString)
                        }
                    }

                    HStack(spacing: 6) {
                        Spacer()
                        Button("忽略", action: onDismiss)
                            .buttonStyle(.plain)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(DS.Palette.surfaceSecondary))

                        Button(action: onLearnSkill) {
                            HStack(spacing: 3) {
                                if isLearning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.7)
                                } else {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 8.5, weight: .semibold))
                                }
                                Text(isLearning ? "学习中…" : "学成技能")
                            }
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(DS.Palette.surfaceSecondary))
                        .overlay(Capsule().strokeBorder(DS.Palette.border, lineWidth: 0.8))
                        .disabled(isLearning)

                        Button {
                            _ = GeminiReviewHandoff.sendToGemini(proposal)
                            withAnimation(.snappy(duration: 0.18)) {
                                sentToGemini = true
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    sentToGemini = false
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: sentToGemini ? "checkmark" : "arrow.up.forward.app")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(sentToGemini ? "已复制" : "Gemini")
                            }
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(sentToGemini ? DS.Palette.success : DS.Palette.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(sentToGemini ? DS.Palette.success.opacity(0.12) : DS.Palette.surfaceSecondary))
                        .overlay(Capsule().strokeBorder(sentToGemini ? DS.Palette.success.opacity(0.32) : DS.Palette.border, lineWidth: 0.8))
                        .help("复制提案并切到 Gemini 审查（⌘V 粘贴）")

                        Button("采纳", action: onAdopt)
                            .buttonStyle(.plain)
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(DS.Palette.accent.opacity(0.14)))
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 9)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DS.Palette.surface.opacity(hovering || expanded ? 0.85 : 0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1)
        )
    }

    private func detailRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 26, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
