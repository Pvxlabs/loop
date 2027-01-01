import AppKit
import SwiftUI

enum MemoryCanvasMode: String, CaseIterable, Identifiable, Sendable {
    case graph
    case list
    case skills
    case preview

    var id: String { rawValue }

    var title: String {
        switch self {
        case .graph: return "图谱"
        case .list: return "列表"
        case .skills: return "技能"
        case .preview: return "注入预览"
        }
    }
}

/// Top-level single-canvas Shared Memory dashboard (Linear style).
///
/// Strict layout rules:
/// - Single canvas with zero internal third-column sidebar and zero redundant subtitles.
/// - Deterministic `VStack` inside `ScrollView` (never variable-height `LazyVStack`) per `794d20f`.
/// - Isolated `TimelineView` inside the mesh status capsule so relative timestamps tick without
///   forcing full list recomputation.
@MainActor
private final class MemoryFilterMemoCache {
    struct ListKey: Equatable {
        let revision: UInt64
        let scope: MemoryScope
        let bucket: MemoryBucketFilter
        let last24hOnly: Bool
        let showInvalidated: Bool
        let node: MemoryNodeFilter
        let query: String
        let timeBucket: Int
    }

    struct GraphKey: Equatable {
        let revision: UInt64
        let bucket: MemoryBucketFilter
        let last24hOnly: Bool
        let node: MemoryNodeFilter
        let timeBucket: Int
    }

    var listKey: ListKey?
    var listEntries: [MemoryEntryItem] = []
    var graphKey: GraphKey?
    var graphEntries: [MemoryEntryItem] = []
}

struct MemoryView: View {
    let store: MonitorStore
    @ObservedObject private var domainStore: CapsuleCruiseStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var memoryStore = MemoryStore.shared

    init(store: MonitorStore, workspace: WorkspaceStore) {
        self.store = store
        _domainStore = ObservedObject(wrappedValue: store.domainStore)
        _workspace = ObservedObject(wrappedValue: workspace)
    }

    @State private var filterCache = MemoryFilterMemoCache()
    @State private var selectedScope: MemoryScope = .all
    @State private var bucketFilter: MemoryBucketFilter = .all
    @State private var last24hOnly = false
    @State private var showInvalidated = false
    @State private var nodeFilter: MemoryNodeFilter = .all
    @State private var searchText = ""
    @State private var graphSearchMatchCount = 0
    @State private var canvasMode: MemoryCanvasMode = .graph
    @State private var graphSelection: MemoryGraphSelection?
    @State private var previewCapsuleID: String?
    @State private var skillFilterCapsuleID: String? = nil
    @State private var learnTargetCapsuleID: String = "auto"
    @State private var learnInputText = ""
    @State private var learnAttachmentURL: URL? = nil

    @State private var draftProject: String = "global"
    @State private var draftBucket: MemoryBucket = .decisions
    @State private var draftText = ""
    @State private var customProjectName = ""
    @State private var isAddingCustomProject = false

    @State private var expandedEntryID: String?
    @State private var editingEntryID: String?
    @State private var editingDraft = ""
    @State private var copiedLabel: String?
    @State private var visibleLimit = 120
    @State private var hoveredMenuTargetID: String?
    @State private var openMenuTargetID: String?

    @State private var meshPopoverPresented = false
    @State private var meshAnchorHover = false
    @State private var meshPopoverHover = false
    @State private var meshDismissTask: Task<Void, Never>?
    @State private var cmdNMonitor: Any?

    @FocusState private var searchFocused: Bool
    @FocusState private var composerFocused: Bool

    private var p620Alias: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    private var projectOptionsForComposer: [String] {
        var set = Set(memoryStore.availableProjects)
        for task in store.allTasks {
            let raw = task.projectText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty && raw != "unassigned" {
                let name = (raw as NSString).lastPathComponent
                if !name.isEmpty && name.lowercased() != "global" {
                    set.insert(name)
                }
            }
        }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filteredEntries: [MemoryEntryItem] {
        let now = Date()
        let timeBucket = last24hOnly ? Int(now.timeIntervalSinceReferenceDate / 60.0) : 0
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = MemoryFilterMemoCache.ListKey(
            revision: memoryStore.entriesRevision,
            scope: selectedScope,
            bucket: bucketFilter,
            last24hOnly: last24hOnly,
            showInvalidated: showInvalidated,
            node: nodeFilter,
            query: trimmedQuery,
            timeBucket: timeBucket
        )
        if filterCache.listKey == key {
            return filterCache.listEntries
        }

        let filtered = memoryStore.entries.filter { entry in
            if entry.deleted || entry.isArchived {
                return false
            }
            if !showInvalidated && entry.isInvalidated {
                return false
            }

            switch selectedScope {
            case .all:
                break
            case .global:
                if entry.project != "global" { return false }
            case .project(let name):
                if entry.project != name { return false }
            }

            if let bucket = bucketFilter.bucket, entry.bucket != bucket {
                return false
            }

            if last24hOnly && !entry.isWithin24Hours(now: now) {
                return false
            }

            if nodeFilter != .all && entry.lowercasedHost != nodeFilter.rawValue {
                return false
            }

            if !trimmedQuery.isEmpty && !entry.searchHaystack.contains(trimmedQuery) {
                return false
            }

            return true
        }
        filterCache.listKey = key
        filterCache.listEntries = filtered
        return filtered
    }

    private var filteredEntriesForGraph: [MemoryEntryItem] {
        let now = Date()
        let timeBucket = last24hOnly ? Int(now.timeIntervalSinceReferenceDate / 60.0) : 0
        let key = MemoryFilterMemoCache.GraphKey(
            revision: memoryStore.entriesRevision,
            bucket: bucketFilter,
            last24hOnly: last24hOnly,
            node: nodeFilter,
            timeBucket: timeBucket
        )
        if filterCache.graphKey == key {
            return filterCache.graphEntries
        }

        let filtered = memoryStore.entries.filter { entry in
            if entry.deleted || entry.isArchived || entry.isInvalidated {
                return false
            }
            if let bucket = bucketFilter.bucket, entry.bucket != bucket {
                return false
            }
            if last24hOnly && !entry.isWithin24Hours(now: now) {
                return false
            }
            if nodeFilter != .all && entry.lowercasedHost != nodeFilter.rawValue {
                return false
            }
            return true
        }
        filterCache.graphKey = key
        filterCache.graphEntries = filtered
        return filtered
    }

    private var pendingProposalsByCapsule: [String: Int] {
        var counts: [String: Int] = [:]
        for prop in domainStore.cruiseProposals where prop.status.lowercased() == "pending" {
            counts[prop.capsuleId, default: 0] += 1
        }
        return counts
    }

    private var activePreviewCapsule: MemoryCapsule? {
        if let id = previewCapsuleID,
           let matched = domainStore.capsules.first(where: { $0.id == id }) {
            return matched
        }
        if case .capsule(let id) = graphSelection,
           let matched = domainStore.capsules.first(where: { $0.id == id }) {
            return matched
        }
        return nil
    }

    private var effectivePromptPreview: MemoryPromptPreview? {
        if let capsule = activePreviewCapsule {
            return MemoryMarkdownCodec.renderCapsulePromptPreview(
                entries: memoryStore.entries,
                capsule: capsule,
                query: searchText
            )
        }
        return memoryStore.promptPreview
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                topBar
                Divider().overlay(DS.Palette.divider)
                if canvasMode != .skills {
                    secondaryToolbar
                    Divider().overlay(DS.Palette.divider)
                }

                if let error = memoryStore.errorMessage {
                    errorBanner(error)
                    Divider().overlay(DS.Palette.divider)
                }

                switch canvasMode {
                case .graph:
                    neuralGraphCanvas
                case .list:
                    entriesCanvas
                case .skills:
                    skillsCanvas
                case .preview:
                    promptPreviewCanvas
                }
            }

            if let undoEntry = memoryStore.pendingUndoEntry {
                undoToastBar(entry: undoEntry)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            syncComposerScopeWithSelection()
            installCmdNMonitor()
            memoryStore.startPolling(sshAlias: p620Alias, scope: selectedScope, query: searchText)
            Task {
                await store.refreshCapsules()
                await store.refreshCruise()
            }
        }
        .onDisappear {
            memoryStore.stopPolling()
            meshDismissTask?.cancel()
            removeCmdNMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: .loopFocusMemorySearch)) { _ in
            if canvasMode == .preview {
                canvasMode = .graph
            }
            searchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            if let targetID = hoveredMenuTargetID {
                openMenuTargetID = targetID
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            if openMenuTargetID != nil {
                openMenuTargetID = nil
            }
        }
        .onChange(of: editingEntryID) {
            if editingEntryID != nil {
                openMenuTargetID = nil
            }
        }
        .onChange(of: graphSelection) {
            if case .capsule(let id) = graphSelection {
                previewCapsuleID = id
            }
        }
        .onChange(of: selectedScope) {
            syncComposerScopeWithSelection()
            visibleLimit = 120
            memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
        }
        .onChange(of: searchText) {
            visibleLimit = 120
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                graphSearchMatchCount = 0
            }
            memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
        }
    }

    // MARK: - Top Bar (Single Line)

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "brain")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                Text("Memory")
                    .interfaceFont(size: 15, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }

            modeSegmentedSwitcher

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                if let copied = copiedLabel {
                    Text("已复制 \(copied)")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.success)
                }

                topBarConsolidateMenu

                promptBudgetIndicator

                MemoryMeshStatusCapsule(
                    localNode: memoryStore.localNodeLabel,
                    isUsingLocalKernel: memoryStore.isUsingLocalKernel,
                    lastSyncDate: memoryStore.lastSyncDate,
                    allMountsHealthy: memoryStore.allMountsHealthy,
                    isPresented: $meshPopoverPresented,
                    onHoverChanged: handleAnchorHover,
                    onToggleTap: { meshPopoverPresented.toggle() }
                )
                .nativeFloatingPopover(isPresented: $meshPopoverPresented, preferredEdge: .minY) {
                    meshStatusPopover
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private var modeSegmentedSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(MemoryCanvasMode.allCases) { mode in
                let selected = canvasMode == mode
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        canvasMode = mode
                    }
                    if mode == .preview {
                        memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
                    }
                } label: {
                    Text(mode.title)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(selected ? DS.Palette.surface : Color.clear))
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func scopePill(_ scope: MemoryScope, label: String, count: Int) -> some View {
        let selected = selectedScope == scope
        return Button {
            selectedScope = scope
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .interfaceFont(size: 11.5, weight: selected ? .semibold : .medium)
                    .lineLimit(1)
                Text("\(count)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)
            }
            .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(selected ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.75)))
            .overlay(Capsule().strokeBorder(selected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Secondary Two-Row Toolbar

    private var secondaryToolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            filterToolbarRow
            if canvasMode != .graph {
                scopeCapsulesRow
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }

    private var filterToolbarRow: some View {
        HStack(spacing: 8) {
            // Bucket segmented control
            HStack(spacing: 2) {
                ForEach(MemoryBucketFilter.allCases) { filter in
                    let selected = bucketFilter == filter
                    Button {
                        bucketFilter = filter
                    } label: {
                        HStack(spacing: 4) {
                            if filter == .decisions {
                                Circle().fill(DS.Palette.accent).frame(width: 5, height: 5)
                            } else if filter == .research {
                                Circle().fill(DS.Palette.synthetic).frame(width: 5, height: 5)
                            }
                            Text(filter.title)
                                .font(DS.Font.meta)
                        }
                        .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(selected ? DS.Palette.surface : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            // 24h quick toggle
            Button {
                last24hOnly.toggle()
            } label: {
                Text("24h")
                    .font(DS.Font.mono(10, weight: last24hOnly ? .semibold : .medium))
                    .foregroundStyle(last24hOnly ? DS.Palette.accent : DS.Palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(last24hOnly ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.6)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(last24hOnly ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)

            // Bi-temporal soft-invalidated toggle
            let invCount = memoryStore.invalidatedEntriesCount
            Button {
                showInvalidated.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("已失效")
                    if invCount > 0 {
                        Text("\(invCount)")
                            .monospacedDigit()
                    }
                }
                .font(DS.Font.mono(10, weight: showInvalidated ? .semibold : .medium))
                .foregroundStyle(showInvalidated ? DS.Palette.warning : DS.Palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(showInvalidated ? DS.Palette.warning.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.6)))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(showInvalidated ? DS.Palette.warning.opacity(0.4) : DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("显示双时态软失效历史记忆（不进入 L1 索引注入）")

            // Node filter pills
            HStack(spacing: 2) {
                ForEach(MemoryNodeFilter.allCases) { node in
                    let selected = nodeFilter == node
                    Button {
                        nodeFilter = node
                    } label: {
                        Text(node.title)
                            .font(DS.Font.mono(10, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(selected ? DS.Palette.surface : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            // Search field (⌘F)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(DS.Palette.textTertiary)
                TextField("Search ⌘F", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.meta)
                    .focused($searchFocused)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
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
            .frame(minWidth: 130, idealWidth: 180, maxWidth: 220)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            Spacer(minLength: 4)

            if canvasMode == .graph && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("高亮 \(graphSearchMatchCount) 个节点")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
            }
        }
    }

    private var scopeCapsulesRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                scopePill(.all, label: "All", count: memoryStore.totalActiveCount)
                scopePill(.global, label: "Global", count: memoryStore.globalActiveCount)
                ForEach(memoryStore.projectsWithActiveCounts, id: \.name) { item in
                    scopePill(.project(item.name), label: item.name, count: item.count)
                }
            }
            .padding(.vertical, 1)
        }
    }

    private var topBarConsolidateMenu: some View {
        let currentTarget: String = {
            if let cap = activePreviewCapsule {
                return cap.memoryProjects.first { $0.caseInsensitiveCompare("global") != .orderedSame } ?? "global"
            }
            return selectedScope.cliProjectArgument ?? "global"
        }()
        return Menu {
            Button("蒸馏当前作用域（\(currentTarget)）") {
                Task {
                    await memoryStore.consolidateMemory(
                        project: currentTarget,
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                    await store.refreshCapsules()
                }
            }
            Button("一键蒸馏全部作用域") {
                Task {
                    await memoryStore.consolidateMemory(
                        project: "all",
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                    await store.refreshCapsules()
                }
            }
        } label: {
            HStack(spacing: 5) {
                if memoryStore.isConsolidating {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Palette.accent)
                }
                Text(memoryStore.isConsolidating ? "蒸馏中…" : "蒸馏整理")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(memoryStore.isConsolidating)
        .help("使用 DeepSeek Flash 随时蒸馏合并冗余记忆并同步（零 AGY 配额）")
    }

    private var promptBudgetIndicator: some View {
        let totalActive = memoryStore.totalActiveCount
        let capsuleCount = domainStore.capsules.count

        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                canvasMode = .preview
            }
            memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(DS.Palette.accent.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
                Text("活跃 \(totalActive) 条 · \(capsuleCount) 记忆体")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .help("查看 V2 渐进式披露注入预算（L0 核心 + <=900 字符 L1 索引）与蒸馏整理")
    }

    // MARK: - Main Canvas: Entries List + Quick-Add

    private var entriesCanvas: some View {
        let items = filteredEntries
        let visibleItems = Array(items.prefix(visibleLimit))

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inlineQuickAddBar

                if items.isEmpty {
                    emptyEntriesState
                } else {
                    VStack(spacing: 0) {
                        ForEach(visibleItems) { entry in
                            let menuTargetID = "entry:\(entry.id)"
                            MemoryEntryRow(
                                entry: entry,
                                showScopeBadge: selectedScope == .all,
                                isExpanded: expandedEntryID == entry.id,
                                isEditing: editingEntryID == entry.id,
                                isMenuOpen: openMenuTargetID == menuTargetID,
                                editingDraft: $editingDraft,
                                onMenuHoverChanged: { active in
                                    updateHoveredMenuTarget(id: menuTargetID, active: active)
                                },
                                onToggleExpand: {
                                    expandedEntryID = (expandedEntryID == entry.id) ? nil : entry.id
                                },
                                onStartEdit: {
                                    editingEntryID = entry.id
                                    editingDraft = entry.text
                                },
                                onSaveEdit: {
                                    let textToSave = editingDraft
                                    Task {
                                        let ok = await memoryStore.editEntry(
                                            entry,
                                            newText: textToSave,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                        if ok { editingEntryID = nil }
                                    }
                                },
                                onCancelEdit: {
                                    editingEntryID = nil
                                },
                                onOpenTask: { taskRef in
                                    openTaskRef(taskRef)
                                },
                                onCopy: {
                                    copyValue(entry.text, label: entry.id)
                                },
                                onCopyPath: {
                                    copyValue(entry.localFilePath, label: "路径")
                                },
                                onRevealPath: {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.localFilePath)])
                                },
                                onSoftInvalidate: {
                                    Task {
                                        await memoryStore.softInvalidateEntry(
                                            entry,
                                            reason: "manual",
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                    }
                                },
                                onRestoreInvalidated: {
                                    Task {
                                        await memoryStore.restoreEntry(
                                            entry,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                    }
                                },
                                onDelete: {
                                    Task {
                                        await memoryStore.deleteEntry(
                                            entry,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                    }
                                }
                            )
                            if entry.id != visibleItems.last?.id {
                                Divider().overlay(DS.Palette.divider.opacity(0.7))
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if items.count > visibleItems.count {
                        Button("加载更多（剩余 \(items.count - visibleItems.count) 条）") {
                            visibleLimit += 120
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.top, 2)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, memoryStore.pendingUndoEntry != nil ? 64 : 28)
        }
    }

    private var inlineQuickAddBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    Button("Global") {
                        isAddingCustomProject = false
                        draftProject = "global"
                    }
                    if !projectOptionsForComposer.isEmpty {
                        Divider()
                        ForEach(projectOptionsForComposer, id: \.self) { proj in
                            Button(proj) {
                                isAddingCustomProject = false
                                draftProject = proj
                            }
                        }
                    }
                    Divider()
                    Button("新项目…") {
                        isAddingCustomProject = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isAddingCustomProject ? "新项目" : (draftProject == "global" ? "Global" : draftProject))
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.textPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                HStack(spacing: 2) {
                    ForEach(MemoryBucket.allCases) { b in
                        let selected = draftBucket == b
                        let dotColor = b == .decisions ? DS.Palette.accent : DS.Palette.synthetic
                        Button {
                            draftBucket = b
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                                Text(b.title).font(DS.Font.meta)
                            }
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(selected ? DS.Palette.surface : Color.clear))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

                TextField("写入一条跨节点决策或研究结论…（⌘N 聚焦 · ⌘↵ 落盘并同步）", text: $draftText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .focused($composerFocused)

                let canSubmit = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !memoryStore.isMutating
                Button {
                    submitQuickAdd()
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isMutating {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Text("⌘↵")
                                .font(DS.Font.mono(9.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(canSubmit ? DS.Palette.accent : DS.Palette.textTertiary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(canSubmit ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(canSubmit ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .keyboardShortcut(.return, modifiers: .command)
            }

            if isAddingCustomProject {
                HStack(spacing: 8) {
                    Text("Project")
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                    TextField("输入项目目录名（如 loop / tradox / orion-hft）", text: $customProjectName)
                        .textFieldStyle(.plain)
                        .font(DS.Font.mono(11))
                        .foregroundStyle(DS.Palette.textPrimary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var emptyEntriesState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 18))
                .foregroundStyle(DS.Palette.textTertiary)
            Text("当前筛选条件下暂无记忆条目")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Neural Memory Graph Canvas

    private var neuralGraphCanvas: some View {
        let showsRightInspector: Bool = {
            guard let selection = graphSelection else { return false }
            if case .entry = selection { return false }
            return true
        }()

        return ZStack(alignment: .trailing) {
            MemoryNeuralGraphView(
                capsules: domainStore.capsules,
                entries: filteredEntriesForGraph,
                pendingProposalsByCapsule: pendingProposalsByCapsule,
                cruisingCapsuleIDs: domainStore.cruiseRunningCapsules,
                searchText: searchText,
                lastSyncDate: memoryStore.lastSyncDate,
                selection: $graphSelection,
                onEditEntry: { entry, newText in
                    await memoryStore.editEntry(
                        entry,
                        newText: newText,
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                },
                onDeleteEntry: { entry in
                    await memoryStore.deleteEntry(
                        entry,
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                },
                onOpenTask: { taskRef in
                    openTaskRef(taskRef)
                },
                onCopyText: { value, label in
                    copyValue(value, label: label)
                },
                onSearchMatchCountChanged: { count in
                    if graphSearchMatchCount != count {
                        graphSearchMatchCount = count
                    }
                }
            )

            if showsRightInspector, let selection = graphSelection {
                MemoryCapsuleInspectorView(
                    store: store,
                    memoryStore: memoryStore,
                    selection: selection,
                    sshAlias: p620Alias,
                    activeScope: selectedScope,
                    searchText: searchText,
                    onSelectCapsule: { capID in
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                            graphSelection = .capsule(id: capID)
                        }
                    },
                    onAdoptProposal: { prop in
                        adoptCruiseProposal(prop)
                    },
                    onOpenTask: { taskRef in
                        openTaskRef(taskRef)
                    },
                    onCopyText: { value, label in
                        copyValue(value, label: label)
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.18)) {
                            graphSelection = nil
                        }
                    }
                )
                .padding(.trailing, 14)
                .padding(.vertical, 14)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Skills Canvas

    private var skillsCanvas: some View {
        let capsulesToShow: [MemoryCapsule] = {   
            if let filterID = skillFilterCapsuleID {
                return domainStore.capsules.filter { $0.id == filterID }
            }
            return domainStore.capsules
        }()
        let totalSkills = domainStore.capsules.reduce(0) { $0 + $1.effectiveSkills.count }

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inlineLearnSkillBar

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        skillCapsuleFilterPill(
                            title: "全部",
                            countText: "\(totalSkills)",
                            selected: skillFilterCapsuleID == nil
                        ) {
                            skillFilterCapsuleID = nil
                        }
                        ForEach(domainStore.capsules) { cap in
                            skillCapsuleFilterPill(
                                title: cap.name,
                                countText: "\(cap.effectiveSkills.count)/\(MemoryCapsule.maxSkillsPerCapsule)",
                                selected: skillFilterCapsuleID == cap.id
                            ) {
                                skillFilterCapsuleID = cap.id
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }

                if capsulesToShow.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 18))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text("暂无记忆体技能")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(capsulesToShow) { cap in
                            capsuleSkillsSection(cap)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
    }

    private var inlineLearnSkillBar: some View {
        let targetName: String = {
            if learnTargetCapsuleID == "auto" { return "自动归类" }
            return domainStore.capsules.first(where: { $0.id == learnTargetCapsuleID })?.name ?? "自动归类"
        }()
        let canSubmit = (!learnInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || learnAttachmentURL != nil)
            && !memoryStore.isLearningSkill

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    Button("自动归类") { learnTargetCapsuleID = "auto" }
                    if !domainStore.capsules.isEmpty {
                        Divider()
                        ForEach(domainStore.capsules) { cap in
                            Button(cap.name) { learnTargetCapsuleID = cap.id }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(targetName)
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.textPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                TextField("粘贴经验、https:// 链接，或附带文档让 Loop 学习…", text: $learnInputText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Palette.textPrimary)

                Button {
                    pickSkillAttachment()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(learnAttachmentURL != nil ? DS.Palette.accent : DS.Palette.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(learnAttachmentURL != nil ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(learnAttachmentURL != nil ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("选择本地文档或代码文件")

                Button {
                    submitLearnSkill()
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isLearningSkill {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Text("学习 ⌘↵")
                                .font(DS.Font.mono(9.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(canSubmit ? DS.Palette.accent : DS.Palette.textTertiary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(canSubmit ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(canSubmit ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .keyboardShortcut(.return, modifiers: .command)
            }

            if let fileURL = learnAttachmentURL {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 10))
                        .foregroundStyle(DS.Palette.accent)
                    Text(fileURL.lastPathComponent)
                        .font(DS.Font.mono(10, weight: .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                    Button {
                        learnAttachmentURL = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
            }

            if let msg = memoryStore.lastLearnMessage, !msg.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                    Text(msg)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func skillCapsuleFilterPill(title: String, countText: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .interfaceFont(size: 11.5, weight: selected ? .semibold : .medium)
                    .lineLimit(1)
                Text(countText)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textTertiary)
            }
            .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(selected ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.75)))
            .overlay(Capsule().strokeBorder(selected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func capsuleSkillsSection(_ capsule: MemoryCapsule) -> some View {
        let skills = capsule.effectiveSkills
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(capsule.name)
                    .interfaceFont(size: 12.5, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("\(skills.count)/\(MemoryCapsule.maxSkillsPerCapsule)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(skills.count >= MemoryCapsule.maxSkillsPerCapsule ? DS.Palette.warning : DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(DS.Palette.surfaceSecondary))
                Spacer(minLength: 0)
            }

            if skills.isEmpty {
                Text("暂无沉淀技能")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.25)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    ForEach(skills) { skill in
                        let menuTargetID = "skill:\(capsule.id):\(skill.id)"
                        MemorySkillRow(
                            skill: skill,
                            isMenuOpen: openMenuTargetID == menuTargetID,
                            onMenuHoverChanged: { active in
                                updateHoveredMenuTarget(id: menuTargetID, active: active)
                            },
                            onCopy: {
                                let text = skill.body.isEmpty ? skill.title : "\(skill.title)：\(skill.body)"
                                copyValue(text, label: skill.title)
                            },
                            onDelete: {
                                Task {
                                    let ok = await memoryStore.deleteSkill(
                                        capsuleID: capsule.id,
                                        skillID: skill.id,
                                        sshAlias: p620Alias
                                    )
                                    if ok {
                                        await store.refreshCapsules()
                                    }
                                }
                            }
                        )
                        if skill.id != skills.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.7))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func pickSkillAttachment() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK {
            learnAttachmentURL = panel.url
        }
    }

    private func submitLearnSkill() {
        let text = learnInputText
        let files = learnAttachmentURL.map { [$0] } ?? []
        let targetCap = learnTargetCapsuleID == "auto" ? nil : learnTargetCapsuleID
        Task {
            if let _ = await memoryStore.learnSkill(
                input: text,
                fileURLs: files,
                capsuleID: targetCap,
                workspace: nil,
                sshAlias: p620Alias
            ) {
                learnInputText = ""
                learnAttachmentURL = nil
                await store.refreshCapsules()
            }
        }
    }

    // MARK: - Prompt Preview Canvas

    private var promptPreviewCanvas: some View {
        let preview = effectivePromptPreview
        let selectedCapsule = activePreviewCapsule
        let consolidateTargetProject: String? = {
            if let cap = selectedCapsule {
                return cap.memoryProjects.first { $0.caseInsensitiveCompare("global") != .orderedSame } ?? "global"
            }
            return selectedScope.cliProjectArgument ?? "global"
        }()
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("PROMPT INJECTION PREVIEW")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)

                Text(selectedCapsule?.name ?? selectedScope.title)
                    .font(DS.Font.mono(10, weight: .medium))
                    .foregroundStyle(selectedCapsule != nil ? DS.Palette.accent : DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(selectedCapsule != nil ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))

                if let preview {
                    if selectedCapsule != nil {
                        HStack(spacing: 6) {
                            Text("L1 索引 \(preview.memoryChars)/\(preview.maxChars)")
                            if preview.capsuleHeaderChars > 0 {
                                Text("·").foregroundStyle(DS.Palette.textTertiary)
                                Text("L0 核心 \(preview.capsuleHeaderChars)")
                            }
                            Text("·").foregroundStyle(DS.Palette.textTertiary)
                            Text("总计 \(preview.usedChars) chars")
                        }
                        .font(DS.Font.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                    } else {
                        Text("\(formatCharsK(preview.memoryChars)) / \(formatCharsK(preview.maxChars)) chars · \(preview.includedIDs.count)/\(preview.activeCount) 条入选")
                            .font(DS.Font.mono(10))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textSecondary)
                    }

                    if preview.truncatedCount > 0 {
                        Text("按相关性折算 \(preview.includedIDs.count)/\(preview.activeCount) 条")
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                    }
                }

                Spacer(minLength: 0)

                headerActionButton(
                    title: memoryStore.isConsolidating ? "整理中…" : "蒸馏整理",
                    icon: "sparkles",
                    spinning: memoryStore.isConsolidating
                ) {
                    Task {
                        await memoryStore.consolidateMemory(
                            project: consolidateTargetProject,
                            sshAlias: p620Alias,
                            activeScope: selectedScope,
                            query: searchText
                        )
                    }
                }
                .disabled(memoryStore.isConsolidating)
                .help("调用 DeepSeek Flash 合并冗余记忆并归档过期条目（零 AGY 配额）")

                if let rendered = preview?.renderedText, !rendered.isEmpty {
                    headerActionButton(title: "复制", icon: "doc.on.doc") {
                        copyValue(rendered, label: "Prompt")
                    }
                }

                headerActionButton(
                    title: "刷新",
                    icon: "arrow.clockwise"
                ) {
                    memoryStore.reloadFromDisk(scope: selectedScope, query: searchText)
                }
            }

            if let msg = memoryStore.lastConsolidateMessage, !msg.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                    Text(msg)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.accent.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.accent.opacity(0.2), lineWidth: 1))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    capsulePreviewPill(title: "仅 Shared Memory (\(selectedScope.title))", selected: previewCapsuleID == nil) {
                        previewCapsuleID = nil
                    }
                    ForEach(domainStore.capsules) { cap in
                        capsulePreviewPill(title: cap.name, selected: activePreviewCapsule?.id == cap.id) {
                            previewCapsuleID = cap.id
                        }
                    }
                }
                .padding(.vertical, 1)
            }

            ScrollView {
                let text = preview?.renderedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                Text(text.isEmpty ? "（当前作用域无可注入的活跃记忆）" : text)
                    .font(DS.Font.mono(11.5))
                    .foregroundStyle(text.isEmpty ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func capsulePreviewPill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DS.Font.mono(10, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? DS.Palette.accent : DS.Palette.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Capsule().fill(selected ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                .overlay(Capsule().strokeBorder(selected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Mesh Status Popover

    private var meshStatusPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("MESH SYNC")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text(memoryStore.isUsingLocalKernel ? "Local" : "SSH Relay")
                    .font(DS.Font.mono(9, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 0)
                Button {
                    Task {
                        await memoryStore.syncNow(sshAlias: p620Alias, scope: selectedScope, query: searchText)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isSyncing {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        Text("立即同步")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(memoryStore.isSyncing)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(memoryStore.meshNodeStatuses) { status in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(status.entryCount > 0 || status.isLocal || status.isHub ? DS.Palette.success : DS.Palette.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(status.node)
                            .font(DS.Font.mono(11, weight: .semibold))
                            .foregroundStyle(DS.Palette.textPrimary)
                        if status.isHub {
                            Text("HUB")
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.accent)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.accent.opacity(0.12)))
                        }
                        if status.isLocal {
                            Text("本机")
                                .font(DS.Font.mono(8.5, weight: .medium))
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        Spacer(minLength: 12)
                        Text("\(status.entryCount) 条")
                            .font(DS.Font.mono(10))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textSecondary)
                        Text(WorkspaceRelativeTime.short(since: status.lastActivityDate))
                            .font(DS.Font.mono(9.5))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 28, alignment: .trailing)
                    }
                }
            }

            Divider().overlay(DS.Palette.divider)

            HStack(spacing: 6) {
                Text("INSTRUCTION MOUNTS")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
                if !memoryStore.allMountsHealthy {
                    Button("一键修复") {
                        memoryStore.repairInstructionMounts()
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(memoryStore.mountItems) { mount in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(mount.state == .mounted ? DS.Palette.success : DS.Palette.warning)
                            .frame(width: 6, height: 6)
                        Text("~/\(mount.filename)")
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                        Spacer(minLength: 8)
                        Text(mount.state.label)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(mount.state == .mounted ? DS.Palette.success : DS.Palette.warning)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 268)
        .onHover { inside in
            meshPopoverHover = inside
            updateMeshPopoverHoverState()
        }
    }

    // MARK: - Helpers

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .background(DS.Palette.warning.opacity(0.08))
    }

    private func undoToastBar(entry: MemoryEntryItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "trash")
                .font(.system(size: 11))
                .foregroundStyle(DS.Palette.textSecondary)
            Text("已删除：\(entry.text)")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button("Undo") {
                Task {
                    await memoryStore.restoreEntry(
                        entry,
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                }
            }
            .buttonStyle(.plain)
            .font(DS.Font.metaEmphasis)
            .foregroundStyle(DS.Palette.accent)

            Button {
                memoryStore.dismissUndoBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .loopPopoverGlassSurface(cornerRadius: DS.Glass.cornerRadius)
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
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func submitQuickAdd() {
        let targetProject: String? = {
            if isAddingCustomProject {
                let custom = customProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                return custom.isEmpty ? nil : custom
            }
            return draftProject == "global" ? nil : draftProject
        }()

        let textToWrite = draftText
        Task {
            let ok = await memoryStore.writeEntry(
                project: targetProject,
                bucket: draftBucket,
                text: textToWrite,
                sshAlias: p620Alias,
                activeScope: selectedScope,
                query: searchText
            )
            if ok {
                draftText = ""
                if isAddingCustomProject, let targetProject {
                    isAddingCustomProject = false
                    customProjectName = ""
                    draftProject = targetProject
                }
            }
        }
    }

    private func syncComposerScopeWithSelection() {
        isAddingCustomProject = false
        switch selectedScope {
        case .all, .global:
            draftProject = "global"
        case .project(let name):
            draftProject = name
        }
    }

    private func openTaskRef(_ taskRef: String) {
        if let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
            workspace.open(task: task, store: store, placement: .currentPane)
        } else {
            store.beginSelection(taskRef)
        }
    }

    private func updateHoveredMenuTarget(id: String, active: Bool) {
        if active {
            hoveredMenuTargetID = id
        } else if hoveredMenuTargetID == id {
            hoveredMenuTargetID = nil
        }
    }

    private func adoptCruiseProposal(_ proposal: CruiseProposal) {
        let draft = store.stageAdoptedCruiseProposal(proposal)
        _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: domainStore.capsules)
        workspace.openNewChat(placement: .currentPane)
        Task {
            await store.decideCruiseProposal(id: proposal.id, decision: "adopt")
        }
    }

    private func copyValue(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        copiedLabel = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedLabel == label { copiedLabel = nil }
        }
    }

    private func handleAnchorHover(_ inside: Bool) {
        meshAnchorHover = inside
        if inside {
            meshDismissTask?.cancel()
            meshPopoverPresented = true
        } else {
            updateMeshPopoverHoverState()
        }
    }

    private func updateMeshPopoverHoverState() {
        meshDismissTask?.cancel()
        guard !meshAnchorHover && !meshPopoverHover else { return }
        meshDismissTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            if !meshAnchorHover && !meshPopoverHover {
                meshPopoverPresented = false
            }
        }
    }

    private func focusComposer() {
        canvasMode = .list
        DispatchQueue.main.async {
            composerFocused = true
        }
    }

    private func installCmdNMonitor() {
        guard cmdNMonitor == nil else { return }
        cmdNMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "n",
                  !workspace.isSettingsMode,
                  workspace.isFocusedPaneMemory else {
                return event
            }
            focusComposer()
            return nil
        }
    }

    private func removeCmdNMonitor() {
        if let monitor = cmdNMonitor {
            NSEvent.removeMonitor(monitor)
            cmdNMonitor = nil
        }
    }

    private func formatCharsK(_ count: Int) -> String {
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }
}

// MARK: - Isolated Mesh Status Capsule

private struct MemoryMeshStatusCapsule: View {
    let localNode: String
    let isUsingLocalKernel: Bool
    let lastSyncDate: Date?
    let allMountsHealthy: Bool
    @Binding var isPresented: Bool
    let onHoverChanged: (Bool) -> Void
    let onToggleTap: () -> Void

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 5)) { context in
            let elapsed = lastSyncDate.map { WorkspaceRelativeTime.short(since: $0, now: context.date) } ?? "—"
            let route = localNode == "p620" ? "p620 hub" : "\(localNode)→p620"
            let dotColor: Color = {
                if !allMountsHealthy { return DS.Palette.warning }
                return lastSyncDate == nil ? DS.Palette.textTertiary : DS.Palette.success
            }()

            Button(action: onToggleTap) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text("\(route) · \(elapsed)")
                        .font(DS.Font.mono(10, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover(perform: onHoverChanged)
            .help(isUsingLocalKernel ? "三端同步状态与本机指令挂载" : "Air 轻量 SSH 模式 · 经 P620 Hub 同步")
        }
    }
}

// MARK: - Flat Memory Entry Row

private struct MemoryEntryRow: View {
    let entry: MemoryEntryItem
    let showScopeBadge: Bool
    let isExpanded: Bool
    let isEditing: Bool
    let isMenuOpen: Bool
    @Binding var editingDraft: String

    let onMenuHoverChanged: (Bool) -> Void
    let onToggleExpand: () -> Void
    let onStartEdit: () -> Void
    let onSaveEdit: () -> Void
    let onCancelEdit: () -> Void
    let onOpenTask: (String) -> Void
    let onCopy: () -> Void
    let onCopyPath: () -> Void
    let onRevealPath: () -> Void
    let onSoftInvalidate: () -> Void
    let onRestoreInvalidated: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false
    @State private var menuButtonHovering = false

    private var barColor: Color {
        if entry.isInvalidated {
            return DS.Palette.textTertiary.opacity(0.4)
        }
        if entry.isFalsified {
            return DS.Palette.warning
        }
        return entry.bucket == .decisions ? DS.Palette.accent : DS.Palette.synthetic
    }

    private var showActionMenu: Bool {
        hovering || menuButtonHovering || isMenuOpen
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(barColor)
                .frame(width: 2.5)

            VStack(alignment: .leading, spacing: 6) {
                if isEditing {
                    HStack(spacing: 8) {
                        TextField("编辑记忆内容…", text: $editingDraft)
                            .textFieldStyle(.plain)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textPrimary)
                        Button("保存", action: onSaveEdit)
                            .buttonStyle(.plain)
                            .font(DS.Font.metaEmphasis)
                            .foregroundStyle(DS.Palette.accent)
                            .keyboardShortcut(.return, modifiers: .command)
                        Button("取消", action: onCancelEdit)
                            .buttonStyle(.plain)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(.vertical, 2)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.text)
                            .font(DS.Font.body)
                            .foregroundStyle(entry.isInvalidated ? DS.Palette.textSecondary : DS.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        trailingMetadataAndActionSlot
                    }
                }

                if isExpanded {
                    expandedMetadataStrip
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .opacity(entry.isInvalidated ? 0.76 : 1.0)
        .background((hovering || isMenuOpen) ? DS.Palette.hover : Color.clear)
        .contentShape(Rectangle())
        .onHover {
            hovering = $0
            onMenuHoverChanged($0 || menuButtonHovering)
        }
        .onTapGesture {
            guard !isEditing else { return }
            onToggleExpand()
        }
    }

    private var trailingMetadataAndActionSlot: some View {
        HStack(spacing: 5) {
            if entry.isInvalidated {
                let label: String = {
                    if let sup = entry.supersededBy, !sup.isEmpty {
                        let shortSup = sup.count > 14 ? String(sup.prefix(12)) + "…" : sup
                        return "失效 → \(shortSup)"
                    }
                    return "已失效"
                }()
                Text(label)
                    .font(DS.Font.mono(9, weight: .medium))
                    .foregroundStyle(DS.Palette.warning)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(DS.Palette.warning.opacity(0.11)))
            } else if let utilBadge = entry.utilityBadgeText {
                let positive = entry.utility > 0
                Text(utilBadge)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(positive ? DS.Palette.success : DS.Palette.warning)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill((positive ? DS.Palette.success : DS.Palette.warning).opacity(0.11)))
            }

            if let pathLabel = entry.primaryPathLabel {
                Text(pathLabel)
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 124, alignment: .trailing)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(DS.Palette.surfaceSecondary))
                    .help(entry.paths.joined(separator: ", "))
            }

            if showScopeBadge {
                Text(entry.scopeLabel)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(DS.Palette.surfaceSecondary))
                    .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.7), lineWidth: 0.5))
            }
            Text(entry.host)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
            trailingDateOrMenuSlot
        }
        .fixedSize()
    }

    private var trailingDateOrMenuSlot: some View {
        ZStack(alignment: .trailing) {
            Text(entry.shortDay)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(DS.Palette.textTertiary)
                .opacity(showActionMenu ? 0 : 1)
                .accessibilityHidden(showActionMenu)

            Menu {
                Button(action: onStartEdit) {
                    Label("编辑", systemImage: "pencil")
                }
                if let taskRef = entry.taskRef {
                    Button {
                        onOpenTask(taskRef)
                    } label: {
                        Label("跳转关联任务", systemImage: "arrow.up.right.square")
                    }
                }
                Button(action: onCopy) {
                    Label("复制内容", systemImage: "doc.on.doc")
                }
                Divider()
                if entry.isInvalidated {
                    Button(action: onRestoreInvalidated) {
                        Label("恢复有效", systemImage: "arrow.uturn.backward")
                    }
                } else {
                    Button(action: onSoftInvalidate) {
                        Label("标记软失效", systemImage: "archivebox")
                    }
                }
                Button(role: .destructive, action: onDelete) {
                    Label("永久删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isMenuOpen ? DS.Palette.accent : DS.Palette.textSecondary)
                    .frame(width: 24, height: 20)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isMenuOpen ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(isMenuOpen ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover {
                menuButtonHovering = $0
                onMenuHoverChanged(hovering || $0)
            }
            .opacity(showActionMenu ? 1 : 0)
            .allowsHitTesting(showActionMenu)
            .help("更多操作")
        }
        .frame(width: 72, height: 20, alignment: .trailing)
    }

    private var expandedMetadataStrip: some View {
        HStack(spacing: 10) {
            Text("id: \(entry.id)")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)

            if entry.expansions > 0 || entry.exposures > 0 {
                Text("展开 \(entry.expansions)/\(entry.exposures)")
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
            }

            if let sup = entry.supersededBy, !sup.isEmpty {
                Text("取代源: \(sup)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.warning)
            }

            if !entry.paths.isEmpty {
                Text(entry.paths.joined(separator: ", "))
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let taskRef = entry.taskRef {
                Button {
                    onOpenTask(taskRef)
                } label: {
                    Text("task: \(taskRef)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            Button {
                onRevealPath()
            } label: {
                Text(entry.relativePath)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(entry.localFilePath)

            Spacer(minLength: 0)

            Button("复制路径", action: onCopyPath)
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textSecondary)
                .focusable(false)
        }
        .padding(.top, 2)
    }
}

// MARK: - Flat Memory Skill Row

private struct MemorySkillRow: View {
    let skill: CapsuleSkill
    let isMenuOpen: Bool
    let onMenuHoverChanged: (Bool) -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false
    @State private var menuButtonHovering = false

    private var showActionMenu: Bool {
        hovering || menuButtonHovering || isMenuOpen
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if skill.alwaysOn {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                    }
                    Text(skill.title)
                        .interfaceFont(size: 12.5, weight: .semibold)
                        .foregroundStyle(DS.Palette.textPrimary)
                    if !skill.paths.isEmpty {
                        let pathLabel = skill.paths.count == 1 ? skill.paths[0] : "\(skill.paths[0]) +\(skill.paths.count - 1)"
                        Text(pathLabel)
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(DS.Palette.surfaceSecondary))
                            .help(skill.paths.joined(separator: ", "))
                    }
                    if let hint = skill.sourceHint, !hint.isEmpty {
                        Text(hint)
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if !skill.body.isEmpty {
                    Text(skill.body)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if skill.utilityScore != 0 {
                    let pos = skill.utilityScore > 0
                    Text(pos ? "★+\(skill.utilityScore)" : "★\(skill.utilityScore)")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(pos ? DS.Palette.success : DS.Palette.warning)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill((pos ? DS.Palette.success : DS.Palette.warning).opacity(0.11)))
                }

                Text("\(skill.hits) hits")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(skill.hits > 0 ? DS.Palette.accent : DS.Palette.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(skill.hits > 0 ? DS.Palette.accent.opacity(0.1) : DS.Palette.surfaceSecondary))

                ZStack(alignment: .trailing) {
                    Text(WorkspaceRelativeTime.short(since: skill.lastUsedDate))
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .opacity(showActionMenu ? 0 : 1)

                    Menu {
                        Button(action: onCopy) {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        Divider()
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isMenuOpen ? DS.Palette.accent : DS.Palette.textSecondary)
                            .frame(width: 24, height: 20)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isMenuOpen ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isMenuOpen ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover {
                        menuButtonHovering = $0
                        onMenuHoverChanged(hovering || $0)
                    }
                    .opacity(showActionMenu ? 1 : 0)
                    .allowsHitTesting(showActionMenu)
                }
                .frame(width: 44, height: 20, alignment: .trailing)
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background((hovering || isMenuOpen) ? DS.Palette.hover : Color.clear)
        .contentShape(Rectangle())
        .onHover {
            hovering = $0
            onMenuHoverChanged($0 || menuButtonHovering)
        }
    }
}
