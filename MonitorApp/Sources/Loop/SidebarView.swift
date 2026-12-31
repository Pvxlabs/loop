import AppKit
import SwiftUI

/// The single merged Linear-style sidebar.
///
/// Layout rules for this column:
/// - deterministic `VStack` (not lazy) so a row never gets re-hosted across groups;
/// - every `ForEach` identity carries its group prefix, because the same conversation can
///   legitimately appear under Running, Recent and Workspace at the same time;
/// - fixed row geometry (28pt, 16pt icon slot, fixed paddings) with selection expressed
///   only as a background fill — no font-weight or trailing-label changes;
/// - all disclosures and selection changes run in a no-animation transaction.
struct SidebarView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore

    @FocusState private var searchFocused: Bool
    @State private var editingRowID: String?
    @State private var editingDraft: String = ""

    init(store: MonitorStore, workspace: WorkspaceStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
    }

    var body: some View {
        Group {
            if workspace.isSettingsMode {
                settingsSidebar
            } else {
                threadsSidebar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.canvas)
        .captureGeometry("sidebar")
        .onChange(of: workspace.searchVisible) { visible in
            if visible {
                DispatchQueue.main.async { searchFocused = true }
            } else {
                workspace.searchText = ""
                searchFocused = false
            }
        }
    }

    // MARK: - Linear-style Settings Mode Sidebar

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withoutAnimation { workspace.exitSettings() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text("返回应用")
                        .interfaceFont(size: 13, weight: .medium)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .padding(.top, 8)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    settingsGroup("执行与指令", items: [.instructions, .supervisor, .keys])
                    settingsGroup("节点与网络", items: [.connection, .ssh])
                    settingsGroup("偏好设置", items: [.appearance, .shortcuts])
                }
                .padding(.horizontal, 6)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            .focusEffectDisabledIfAvailable()
        }
    }

    private func settingsGroup(_ title: String, items: [SettingsSection]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.horizontal, 8)
                .frame(height: 24, alignment: .leading)

            ForEach(items) { item in
                SidebarNavRow(
                    system: item.symbol,
                    title: item.title,
                    selected: workspace.activeSettingsSection == item
                ) {
                    withoutAnimation { workspace.enterSettings(section: item) }
                }
            }
        }
    }

    // MARK: - Threads Mode Sidebar

    private var threadsSidebar: some View {
        let all = workspace.sidebarThreads(store: store).filter(matchesSearch)
        let running = WorkspaceStore.sortedByActivity(all.filter(\.isRunning))
        let recent = WorkspaceStore.sortedByActivity(all.filter { !$0.isRunning })
        let groups = workspace.projectGroups(from: all)
        let visibleRecent = Array(recent.prefix(workspace.recentLimit))

        let runningRows = running.map { SidebarRow(id: "running::\($0.id)", thread: $0) }
        let recentRows = visibleRecent.map { SidebarRow(id: "recent::\($0.id)", thread: $0) }
        let projectSections = groups.map {
            SidebarProjectSection(id: "project-header::\($0.id)", project: $0)
        }
        let focusedIdentity = workspace.focusedThreadIdentity(store: store)

        return VStack(spacing: 0) {
            header
            if workspace.searchVisible {
                searchBar
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        newChatRow
                            .id("nav::new-chat")
                        flywheelRow
                            .id("nav::flywheel")
                        memoryRow
                            .id("nav::memory")
                        cruiseRow
                            .id("nav::cruise")
                        archivedRow
                            .id("nav::archived")
                    }

                    if !runningRows.isEmpty {
                        groupGap
                        runningSection(runningRows, focusedIdentity: focusedIdentity)
                            .id("section::running")
                    }

                    if !recent.isEmpty {
                        groupGap
                        recentSection(count: recent.count,
                                      rows: recentRows,
                                      focusedIdentity: focusedIdentity)
                            .id("section::recent")
                    }

                    if !projectSections.isEmpty {
                        groupGap
                        workspaceSection(projectSections, focusedIdentity: focusedIdentity)
                            .id("section::workspace")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
            .focusEffectDisabledIfAvailable()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .strokeBorder(DS.Palette.textPrimary, lineWidth: 2.5)
                .frame(width: 17, height: 17)
            Text("Loop")
                .interfaceFont(size: 20, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.Palette.textTertiary)
            TextField("搜索会话…", text: $workspace.searchText)
                .textFieldStyle(.plain)
                .font(DS.Font.meta)
                .focused($searchFocused)
            if !workspace.searchText.isEmpty {
                Button {
                    workspace.searchText = ""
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
        .frame(height: DS.Metric.sidebarRowHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }


    // MARK: - Quick entry

    private var newChatRow: some View {
        SidebarNavRow(
            system: "plus",
            title: "Loop",
            selected: workspace.isFocusedPaneNewChat
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                workspace.openNewChat(placement: flags.contains(.option) ? .rightSplit : .currentPane)
            }
        }
    }

    private var flywheelRow: some View {
        SidebarNavRow(
            system: "arrow.triangle.2.circlepath",
            title: "Flywheel",
            selected: workspace.isFocusedPaneFlywheel
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                workspace.openFlywheel(placement: flags.contains(.option) ? .rightSplit : .currentPane)
            }
        }
    }

    private var memoryRow: some View {
        SidebarNavRow(
            system: "brain",
            title: "Memory",
            selected: workspace.isFocusedPaneMemory
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                if flags.contains(.command) {
                    workspace.openMemory(placement: .newTab)
                } else if flags.contains(.option) {
                    workspace.openMemory(placement: .rightSplit)
                } else {
                    workspace.openMemory(placement: .currentPane)
                }
            }
        }
        .contextMenu {
            Button("在当前窗格打开") {
                withoutAnimation { workspace.openMemory(placement: .currentPane) }
            }
            Button("在右侧分屏打开") {
                withoutAnimation { workspace.openMemory(placement: .rightSplit) }
            }
            Button("在新标签页打开") {
                withoutAnimation { workspace.openMemory(placement: .newTab) }
            }
        }
    }

    private var pendingCruiseCount: Int {
        store.cruiseProposals.reduce(into: 0) { count, proposal in
            if proposal.status.lowercased() == "pending" {
                count += 1
            }
        }
    }

    private var cruiseRow: some View {
        SidebarNavRow(
            system: "safari",
            title: "Cruise",
            selected: workspace.isFocusedPaneCruise,
            badgeCount: pendingCruiseCount
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                if flags.contains(.command) {
                    workspace.openCruise(placement: .newTab)
                } else if flags.contains(.option) {
                    workspace.openCruise(placement: .rightSplit)
                } else {
                    workspace.openCruise(placement: .currentPane)
                }
            }
        }
        .contextMenu {
            Button("在当前窗格打开") {
                withoutAnimation { workspace.openCruise(placement: .currentPane) }
            }
            Button("在右侧分屏打开") {
                withoutAnimation { workspace.openCruise(placement: .rightSplit) }
            }
            Button("在新标签页打开") {
                withoutAnimation { workspace.openCruise(placement: .newTab) }
            }
        }
    }

    private var archivedRow: some View {
        SidebarNavRow(
            system: "archivebox",
            title: "Archived",
            selected: workspace.isFocusedPaneArchives
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                workspace.openArchives(placement: flags.contains(.option) ? .rightSplit : .currentPane)
            }
        }
    }

    private var groupGap: some View {
        Color.clear.frame(height: 14)
    }

    // MARK: - Running

    private func runningSection(_ rows: [SidebarRow],
                                focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Running")
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.horizontal, 8)
                .frame(height: 24, alignment: .leading)

            ForEach(rows) { row in
                threadRow(row, indent: 8, focusedIdentity: focusedIdentity)
            }
        }
    }

    // MARK: - Recent

    private func recentSection(count: Int,
                               rows: [SidebarRow],
                               focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            disclosureHeader("Recent", collapsed: workspace.recentCollapsed) {
                withoutAnimation { workspace.toggleRecent() }
            }

            if !workspace.recentCollapsed {
                ForEach(rows) { row in
                    threadRow(row, indent: 8, focusedIdentity: focusedIdentity)
                }
                if count > rows.count {
                    Button("Load more") {
                        withoutAnimation { workspace.loadMoreRecent() }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.leading, 24)
                    .frame(height: 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .help("显示更多最近会话")
                }
            }
        }
    }

    // MARK: - Workspace projects

    private func workspaceSection(_ sections: [SidebarProjectSection],
                                  focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            disclosureHeader("Workspace", collapsed: workspace.workspaceCollapsed) {
                withoutAnimation { workspace.toggleWorkspace() }
            }

            if !workspace.workspaceCollapsed {
                ForEach(sections) { section in
                    SidebarProjectRow(
                        project: section.project,
                        expanded: workspace.isProjectExpanded(section.project.id)
                    ) {
                        withoutAnimation { workspace.toggleProject(section.project.id) }
                    }

                    if workspace.isProjectExpanded(section.project.id) {
                        ForEach(section.project.threads.map {
                            SidebarRow(id: "project::\(section.project.id)::\($0.id)", thread: $0)
                        }) { row in
                            threadRow(row, indent: 16, focusedIdentity: focusedIdentity)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Shared rows

    private func disclosureHeader(_ title: String,
                                  collapsed: Bool,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Text(title)
                    .font(DS.Font.sectionLabel)
                    .foregroundStyle(DS.Palette.textTertiary)
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func threadRow(_ row: SidebarRow,
                           indent: CGFloat,
                           focusedIdentity: String?) -> some View {
        let thread = row.thread
        return SidebarThreadRow(
            thread: thread,
            indent: indent,
            selected: focusedIdentity == thread.id,
            canArchive: store.canArchive(thread.task),
            isEditing: editingRowID == row.id,
            editingDraft: $editingDraft,
            onOpen: { open(thread) },
            onOpenPane: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .currentPane)
                }
            },
            onOpenRight: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .rightSplit)
                }
            },
            onOpenTab: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .newTab)
                }
            },
            onBeginRename: {
                withoutAnimation {
                    editingRowID = row.id
                    editingDraft = thread.title
                }
            },
            onCommitRename: {
                let draft = editingDraft
                withoutAnimation {
                    editingRowID = nil
                    editingDraft = ""
                    store.renameThread(for: thread.task, to: draft)
                }
            },
            onCancelRename: {
                withoutAnimation {
                    editingRowID = nil
                    editingDraft = ""
                }
            },
            onArchive: {
                withoutAnimation { store.archiveLocally(thread.task) }
            }
        )
    }

    // MARK: - Routing

    private func open(_ thread: WorkspaceSidebarThread) {
        let flags = NSEvent.modifierFlags
        withoutAnimation {
            if flags.contains(.command) {
                workspace.open(task: thread.task, store: store, placement: .newTab)
            } else if flags.contains(.option) {
                workspace.open(task: thread.task, store: store, placement: .rightSplit)
            } else {
                workspace.open(task: thread.task, store: store, placement: .currentPane)
            }
        }
    }

    /// Sidebar interactions must not interpolate row positions. Even if an ambient
    /// animation exists, this transaction forces an immediate, drift-free switch.
    private func withoutAnimation(_ action: () -> Void) {
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) { action() }
    }

    private func matchesSearch(_ thread: WorkspaceSidebarThread) -> Bool {
        let query = workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let haystack = [thread.title, thread.task.taskRef, thread.project, thread.task.hostText]
            .joined(separator: " ")
            .lowercased()
        return haystack.contains(query.lowercased())
    }
}

// MARK: - Identity wrappers

/// Group-prefixed identities: the same conversation may appear in several groups, so a
/// bare thread id would let SwiftUI move one row between groups during disclosure changes.
private struct SidebarRow: Identifiable {
    let id: String
    let thread: WorkspaceSidebarThread
}

private struct SidebarProjectSection: Identifiable {
    let id: String
    let project: WorkspaceProjectGroup
}

// MARK: - Rows

private struct SidebarNavRow: View {
    let system: String
    let title: String
    let selected: Bool
    var badgeCount: Int = 0
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: system)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .frame(width: 16, height: 16)
                Text(title)
                    .interfaceFont(size: 12.5)
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(DS.Font.mono(10.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(height: DS.Metric.sidebarRowHeight)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? DS.Palette.selection : (hovering ? DS.Palette.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(title)
    }
}

private struct SidebarProjectRow: View {
    let project: WorkspaceProjectGroup
    let expanded: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(DS.Palette.surfaceSecondary)
                    .frame(width: 16, height: 16)
                    .overlay(
                        Image(systemName: "folder")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                    )
                Text(project.name)
                    .interfaceFont(size: 12.5)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: DS.Metric.sidebarRowHeight)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(hovering ? DS.Palette.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(project.id)
    }
}

private struct SidebarThreadRow: View {
    let thread: WorkspaceSidebarThread
    let indent: CGFloat
    let selected: Bool
    let canArchive: Bool
    let isEditing: Bool
    @Binding var editingDraft: String
    let onOpen: () -> Void
    let onOpenPane: () -> Void
    let onOpenRight: () -> Void
    let onOpenTab: () -> Void
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onArchive: () -> Void

    @State private var hovering = false
    @State private var archiveHovering = false
    @State private var confirmHovering = false
    @FocusState private var renameFieldFocused: Bool

    var body: some View {
        HStack(spacing: 2) {
            if isEditing {
                HStack(spacing: 6) {
                    StatusGlyphView(glyph: thread.status.glyph,
                                    color: thread.status.color,
                                    size: 10)
                        .frame(width: 16, height: 16)
                    TextField("", text: $editingDraft)
                        .textFieldStyle(.plain)
                        .interfaceFont(size: 12.5)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .focused($renameFieldFocused)
                        .onSubmit(onCommitRename)
                        .onExitCommand(perform: onCancelRename)
                }
                .padding(.leading, indent)
                .padding(.trailing, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: DS.Metric.sidebarRowHeight)

                Button(action: onCommitRename) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(confirmHovering ? Color.green : Color.green.opacity(0.88))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { confirmHovering = $0 }
                .padding(.trailing, 4)
                .help("保存标题")
                .accessibilityLabel("保存标题")
            } else {
                Button(action: onOpen) {
                    HStack(spacing: 6) {
                        StatusGlyphView(glyph: thread.status.glyph,
                                        color: thread.status.color,
                                        size: 10)
                            .frame(width: 16, height: 16)
                        Text(thread.title)
                            .interfaceFont(size: 12.5)
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, indent)
                    .padding(.trailing, canArchive ? 2 : 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: DS.Metric.sidebarRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)

                if canArchive {
                    if hovering {
                        Button(action: onArchive) {
                            Image(systemName: "archivebox")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(archiveHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                .frame(width: 20, height: 20)
                                .background(RoundedRectangle(cornerRadius: 4)
                                    .fill(archiveHovering ? DS.Palette.surfaceSecondary : Color.clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { archiveHovering = $0 }
                        .padding(.trailing, 4)
                        .help("归档会话")
                        .accessibilityLabel("归档会话")
                    } else {
                        Color.clear
                            .frame(width: 20, height: 20)
                            .padding(.trailing, 4)
                    }
                }
            }
        }
        .frame(height: DS.Metric.sidebarRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isEditing ? DS.Palette.selection : (selected ? DS.Palette.selection : (hovering ? DS.Palette.hover : Color.clear)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isEditing ? DS.Palette.accent.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .background(
            Group {
                if isEditing {
                    InlineRenameOutsideClickMonitor(onCancel: onCancelRename)
                }
            }
        )
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if !inside {
                archiveHovering = false
                confirmHovering = false
            }
        }
        .onChange(of: isEditing) { editing in
            if editing {
                DispatchQueue.main.async { renameFieldFocused = true }
            } else {
                renameFieldFocused = false
                confirmHovering = false
            }
        }
        .help("\(thread.title)\n\(thread.task.projectText) · \(thread.task.hostText) · \(thread.task.providerDisplayName)")
        .contextMenu {
            Button("在当前窗格打开", action: onOpenPane)
            Button("在右侧分屏打开", action: onOpenRight)
            Button("在新标签页打开", action: onOpenTab)
            Divider()
            Button("编辑标题", action: onBeginRename)
            if canArchive {
                Divider()
                Button("归档会话", action: onArchive)
            }
        }
        .accessibilityLabel("\(thread.status.label), \(thread.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Monitors clicks outside the active inline-rename row (and Escape key)
/// so clicking any blank area cancels editing immediately without saving.
private struct InlineRenameOutsideClickMonitor: NSViewRepresentable {
    let onCancel: () -> Void

    func makeNSView(context: Context) -> OutsideClickTrackerView {
        let view = OutsideClickTrackerView()
        view.onCancel = onCancel
        return view
    }

    func updateNSView(_ nsView: OutsideClickTrackerView, context: Context) {
        nsView.onCancel = onCancel
    }

    final class OutsideClickTrackerView: NSView {
        var onCancel: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitor()
            } else {
                removeMonitor()
            }
        }

        deinit {
            removeMonitor()
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if event.type == .keyDown {
                    if event.keyCode == 53 {
                        DispatchQueue.main.async { self.onCancel?() }
                        return nil
                    }
                    return event
                }
                if event.window != window {
                    DispatchQueue.main.async { self.onCancel?() }
                    return event
                }
                let point = self.convert(event.locationInWindow, from: nil)
                if !self.bounds.contains(point) {
                    DispatchQueue.main.async { self.onCancel?() }
                }
                return event
            }
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}


