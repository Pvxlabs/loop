import Combine
import Foundation
import SwiftUI

// MARK: - Workspace model

/// Which half of a split workspace a pane occupies.
enum PaneSide: String, Hashable, CaseIterable {
    case left, right

    var title: String { self == .left ? "左侧" : "右侧" }
}

/// Settings sections rendered inline in the main workspace canvas (Linear style).
enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case instructions = "Instructions"
    case supervisor = "Supervisor"
    case keys = "Keys"
    case connection = "Connection"
    case ssh = "SSH"
    case notifications = "Notifications"
    case appearance = "Appearance"
    case shortcuts = "Shortcuts"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .instructions: return "个性指令"
        case .supervisor: return "Supervisor"
        case .keys: return "API Keys"
        case .connection: return "节点与连接"
        case .ssh: return "SSH 与设备"
        case .notifications: return "通知"
        case .appearance: return "外观与字体"
        case .shortcuts: return "快捷键"
        }
    }

    var symbol: String {
        switch self {
        case .instructions: return "doc.text"
        case .supervisor: return "cpu"
        case .keys: return "key"
        case .connection: return "bolt.horizontal"
        case .ssh: return "terminal"
        case .notifications: return "bell"
        case .appearance: return "circle.lefthalf.filled"
        case .shortcuts: return "keyboard"
        }
    }
}

/// What one workspace pane shows. A conversation is identified by its thread, not by
/// the single execution that happened to be observed when it was opened.
enum PaneTarget: Equatable, Hashable {
    case newChat
    case flywheel
    case memory
    case cruise
    case archives
    case webPreview
    case settings(SettingsSection)
    case thread(taskRef: String, executionRef: String?)

    var isNewChat: Bool {
        if case .newChat = self { return true }
        return false
    }

    var isFlywheel: Bool {
        if case .flywheel = self { return true }
        return false
    }

    var isMemory: Bool {
        if case .memory = self { return true }
        return false
    }

    var isCruise: Bool {
        if case .cruise = self { return true }
        return false
    }

    var isArchives: Bool {
        if case .archives = self { return true }
        return false
    }

    var isWebPreview: Bool {
        if case .webPreview = self { return true }
        return false
    }

    var isSettings: Bool {
        if case .settings = self { return true }
        return false
    }

    var settingsSection: SettingsSection? {
        if case .settings(let section) = self { return section }
        return nil
    }

    var taskRef: String? {
        if case .thread(let ref, _) = self { return ref }
        return nil
    }
}

/// Where a sidebar selection should land.
enum PanePlacement {
    /// The focused pane of the active tab (plain click).
    case currentPane
    /// The right-hand split (Option-click); splits the tab if needed.
    case rightSplit
    /// A new workspace tab (Command-click).
    case newTab
}

struct WorkspacePane: Identifiable, Equatable {
    let id: UUID
    var target: PaneTarget

    init(id: UUID = UUID(), target: PaneTarget) {
        self.id = id
        self.target = target
    }
}

struct WorkspaceTab: Identifiable, Equatable {
    let id: UUID
    var left: WorkspacePane
    var right: WorkspacePane?
    var focusedSide: PaneSide

    init(id: UUID = UUID(),
         left: WorkspacePane,
         right: WorkspacePane? = nil,
         focusedSide: PaneSide = .left) {
        self.id = id
        self.left = left
        self.right = right
        self.focusedSide = focusedSide
    }

    var hasSplit: Bool { right != nil }
}

// MARK: - Sidebar presentation

struct WorkspaceSidebarThread: Identifiable {
    let id: String
    let task: ObservedTask
    let title: String
    let status: MonitorStatus
    let lastActivity: Date?
    var runningOrderDate: Date? = nil
    let project: String

    /// The sidebar's Running section follows the same definition as the header status:
    /// an executing conversation, never an idle native session.
    var isRunning: Bool { status == .running && task.stage != "IDLE" }
}

struct WorkspaceProjectGroup: Identifiable {
    let id: String
    let name: String
    let threads: [WorkspaceSidebarThread]

    var runningCount: Int { threads.filter(\.isRunning).count }
}

/// Compact relative time for the sidebar ("2m", "1h", "2d").
enum WorkspaceRelativeTime {
    static func short(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }
}

// MARK: - Workspace store

/// Owns the multi-tab / split-pane shell: tabs, pane targets, focus, split ratio,
/// sidebar overlay policy and the persisted project disclosure state.
///
/// `MonitorStore` stays the single source of task data and selection history; this store
/// only decides where each conversation is presented. Panes resolve their own task from
/// the reader store, so the two split halves never share `MonitorStore.selected`.
@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var tabs: [WorkspaceTab]
    @Published private(set) var activeTabID: UUID
    @Published var splitFraction: CGFloat = 0.5
    @Published private(set) var sidebarVisible = true
    @Published private(set) var autoCollapsedForSplit = false
    @Published private(set) var windowWidth: CGFloat = 1440
    @Published var searchVisible = false
    @Published var searchText = ""
    @Published private(set) var recentCollapsed = false
    @Published private(set) var workspaceCollapsed = false
    @Published private(set) var recentLimit = 10
    @Published private(set) var expandedProjects: Set<String>
    /// True while the leading tab (index 0) is actively dragged away from `x == 0`,
    /// allowing the canvas top-left corner to round smoothly instead of leaving a sharp notch.
    @Published var isFirstTabDraggedOffLeadingEdge = false
    /// When true, the left sidebar switches into Linear-style Settings navigation.
    @Published private(set) var isSettingsMode = false
    @Published private(set) var activeSettingsSection: SettingsSection = .instructions
    private var targetBeforeSettings: PaneTarget?

    private let defaults: UserDefaults
    private static let expandedProjectsKey = "monitor.workspace.expandedProjects.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.expandedProjects = Set(defaults.stringArray(forKey: Self.expandedProjectsKey) ?? [String]())
        let first = WorkspaceTab(left: WorkspacePane(target: .newChat))
        self.tabs = [first]
        self.activeTabID = first.id
    }

    // MARK: Derived state

    var activeTab: WorkspaceTab {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    var activeTabHasSplit: Bool { activeTab.right != nil }

    var isNarrowWindow: Bool { windowWidth < DS.Metric.splitAutoCollapseWidth }

    /// Narrow window + split: the sidebar floats above the canvas instead of shrinking it.
    var usesOverlaySidebar: Bool { sidebarVisible && activeTabHasSplit && isNarrowWindow }

    var focusedTarget: PaneTarget {
        let tab = activeTab
        if tab.focusedSide == .right, let right = tab.right { return right.target }
        return tab.left.target
    }

    var isFocusedPaneNewChat: Bool { focusedTarget.isNewChat }
    var isFocusedPaneFlywheel: Bool { focusedTarget.isFlywheel }
    var isFocusedPaneMemory: Bool { focusedTarget.isMemory }
    var isFocusedPaneCruise: Bool { focusedTarget.isCruise }
    var isFocusedPaneArchives: Bool { focusedTarget.isArchives }
    var isFocusedPaneWebPreview: Bool { focusedTarget.isWebPreview }

    var isRightPaneWebPreview: Bool {
        activeTab.right?.target.isWebPreview == true
    }

    var activeTabHasWebPreview: Bool {
        activeTab.left.target.isWebPreview || activeTab.right?.target.isWebPreview == true
    }

    var isActiveTabDesignPreview: Bool {
        activeTab.left.target.isWebPreview && activeTab.right == nil
    }

    var openWebPreviewPaneIDs: Set<UUID> {
        var ids = Set<UUID>()
        for tab in tabs {
            if tab.left.target.isWebPreview {
                ids.insert(tab.left.id)
            }
            if let right = tab.right, right.target.isWebPreview {
                ids.insert(right.id)
            }
        }
        if isSettingsMode, targetBeforeSettings?.isWebPreview == true {
            let tab = activeTab
            if tab.focusedSide == .right, let right = tab.right {
                ids.insert(right.id)
            } else {
                ids.insert(tab.left.id)
            }
        }
        return ids
    }

    // MARK: Window layout

    func updateWindowWidth(_ width: CGFloat) {
        guard width > 1, abs(width - windowWidth) >= 0.5 else { return }
        windowWidth = width
        reconcileSidebarForLayout()
    }

    /// Wide screens keep sidebar + both panes. Narrow screens collapse the sidebar when
    /// a split opens and restore it when the split closes or the window widens again.
    private func reconcileSidebarForLayout() {
        let narrowSplit = isNarrowWindow && activeTabHasSplit
        if narrowSplit && sidebarVisible {
            sidebarVisible = false
            autoCollapsedForSplit = true
        } else if !narrowSplit && autoCollapsedForSplit {
            sidebarVisible = true
            autoCollapsedForSplit = false
        }
    }

    func toggleSidebar() {
        sidebarVisible.toggle()
        // A manual choice always wins over the automatic collapse policy.
        autoCollapsedForSplit = false
    }

    func dismissOverlaySidebar() {
        sidebarVisible = false
        autoCollapsedForSplit = false
    }

    // MARK: Pane routing

    func open(task: ObservedTask, store: MonitorStore, placement: PanePlacement) {
        let target = PaneTarget.thread(taskRef: task.taskRef, executionRef: task.executionRef)
        store.beginSelection(task.taskRef, executionRef: task.executionRef)

        switch placement {
        case .currentPane:
            if isActiveTabDesignPreview {
                let identity = store.threadIdentity(for: task)
                if let existingTabIdx = tabs.firstIndex(where: { candidate in
                    if let l = resolve(target: candidate.left.target, store: store),
                       store.threadIdentity(for: l) == identity {
                        return true
                    }
                    if let rPane = candidate.right,
                       let r = resolve(target: rPane.target, store: store),
                       store.threadIdentity(for: r) == identity {
                        return true
                    }
                    return false
                }) {
                    var matchedTab = tabs[existingTabIdx]
                    _ = focusIfAlreadyOpen(task, store: store, in: &matchedTab)
                    tabs[existingTabIdx] = matchedTab
                    activeTabID = matchedTab.id
                } else {
                    let newWorkspaceTab = WorkspaceTab(left: WorkspacePane(target: target), focusedSide: .left)
                    tabs.append(newWorkspaceTab)
                    activeTabID = newWorkspaceTab.id
                }
                reconcileSidebarForLayout()
                return
            }
            updateActiveTab { tab in
                if self.focusIfAlreadyOpen(task, store: store, in: &tab) { return }
                self.setFocusedPane(&tab, target: target)
            }
        case .rightSplit:
            updateActiveTab { tab in
                if self.focusIfAlreadyOpen(task, store: store, in: &tab) { return }
                if tab.right == nil {
                    tab.right = WorkspacePane(target: target)
                } else {
                    tab.right?.target = target
                }
                tab.focusedSide = .right
            }
        case .newTab:
            let tab = WorkspaceTab(left: WorkspacePane(target: target), focusedSide: .left)
            tabs.append(tab)
            activeTabID = tab.id
        }
        reconcileSidebarForLayout()
    }

    func openNewChat(placement: PanePlacement) {
        isSettingsMode = false
        openSystemTarget(.newChat, placement: placement)
    }

    func openFlywheel(placement: PanePlacement) {
        isSettingsMode = false
        openSystemTarget(.flywheel, placement: placement)
    }

    func openMemory(placement: PanePlacement) {
        isSettingsMode = false
        openSystemTarget(.memory, placement: placement)
    }

    func openCruise(placement: PanePlacement) {
        isSettingsMode = false
        openSystemTarget(.cruise, placement: placement)
    }

    func openArchives(placement: PanePlacement) {
        isSettingsMode = false
        openSystemTarget(.archives, placement: placement)
    }

    func openWebPreview(placement: PanePlacement = .rightSplit) {
        isSettingsMode = false
        openSystemTarget(.webPreview, placement: placement)
    }

    /// Opens a dedicated full-canvas single-pane `.webPreview` workspace tab (Design Preview Mode).
    @discardableResult
    func openDesignPreviewTab() -> UUID {
        if isSettingsMode {
            isSettingsMode = false
        }
        let pane = WorkspacePane(target: .webPreview)
        let tab = WorkspaceTab(left: pane, right: nil, focusedSide: .left)
        tabs.append(tab)
        activeTabID = tab.id
        reconcileSidebarForLayout()
        return pane.id
    }

    /// Splits an active single-pane Design Preview tab so the bound conversation appears on the left
    /// while the existing `.webPreview` pane (preserving its UUID and live WKWebView) moves to the right.
    func splitDesignPreviewWithConversation(taskRef: String) {
        updateActiveTab { tab in
            guard tab.left.target.isWebPreview, tab.right == nil else { return }
            let previewPane = tab.left
            tab.left = WorkspacePane(target: .thread(taskRef: taskRef, executionRef: nil))
            tab.right = previewPane
            tab.focusedSide = .right
        }
        reconcileSidebarForLayout()
    }

    /// Toggles the `.webPreview` pane in the active workspace tab symmetrically (closing it whether
    /// it currently sits on the right or was swapped to the left, and never duplicating `.webPreview`).
    func toggleWebPreview() {
        if isSettingsMode {
            isSettingsMode = false
        }
        updateActiveTab { tab in
            if tab.right?.target.isWebPreview == true {
                tab.right = nil
                tab.focusedSide = .left
            } else if tab.left.target.isWebPreview {
                if let right = tab.right {
                    tab.left = right
                    tab.right = nil
                    tab.focusedSide = .left
                } else {
                    tab.left = WorkspacePane(target: .newChat)
                    tab.focusedSide = .left
                }
            } else {
                if tab.right == nil {
                    tab.right = WorkspacePane(target: .webPreview)
                } else {
                    tab.right?.target = .webPreview
                }
                tab.focusedSide = .right
            }
        }
        reconcileSidebarForLayout()
    }

    func enterSettings(section: SettingsSection? = nil) {
        let targetSection = section ?? activeSettingsSection
        activeSettingsSection = targetSection
        if !isSettingsMode {
            targetBeforeSettings = focusedTarget.isSettings ? .newChat : focusedTarget
            isSettingsMode = true
        }
        if !sidebarVisible {
            sidebarVisible = true
        }
        updateActiveTab { tab in
            self.setFocusedPane(&tab, target: .settings(targetSection))
        }
        reconcileSidebarForLayout()
    }

    func exitSettings() {
        guard isSettingsMode else { return }
        isSettingsMode = false
        let restored = targetBeforeSettings ?? .newChat
        targetBeforeSettings = nil
        if focusedTarget.isSettings {
            updateActiveTab { tab in
                self.setFocusedPane(&tab, target: restored)
            }
        }
        reconcileSidebarForLayout()
    }

    func selectTabAndSyncSettings(_ id: UUID) {
        selectTab(id)
        if let section = focusedTarget.settingsSection {
            isSettingsMode = true
            activeSettingsSection = section
        } else if isSettingsMode {
            isSettingsMode = false
        }
    }

    private func openSystemTarget(_ target: PaneTarget, placement: PanePlacement) {
        switch placement {
        case .currentPane:
            if !target.isWebPreview && !target.isSettings && isActiveTabDesignPreview {
                if let existing = tabs.first(where: { !$0.hasSplit && $0.left.target == target }) {
                    activeTabID = existing.id
                } else {
                    let tab = WorkspaceTab(left: WorkspacePane(target: target), focusedSide: .left)
                    tabs.append(tab)
                    activeTabID = tab.id
                }
                reconcileSidebarForLayout()
                return
            }
            updateActiveTab { tab in
                if target.isWebPreview {
                    if tab.left.target.isWebPreview {
                        tab.focusedSide = .left
                        return
                    }
                    if tab.right?.target.isWebPreview == true {
                        tab.focusedSide = .right
                        return
                    }
                }
                self.setFocusedPane(&tab, target: target)
            }
        case .rightSplit:
            updateActiveTab { tab in
                if target.isWebPreview && tab.left.target.isWebPreview {
                    tab.focusedSide = .left
                    return
                }
                if tab.right == nil {
                    tab.right = WorkspacePane(target: target)
                } else {
                    tab.right?.target = target
                }
                tab.focusedSide = .right
            }
        case .newTab:
            let tab = WorkspaceTab(left: WorkspacePane(target: target), focusedSide: .left)
            tabs.append(tab)
            activeTabID = tab.id
        }
        reconcileSidebarForLayout()
    }

    /// Called by a pane composer after a new task / follow-up turn was accepted.
    func openCreatedTask(_ taskRef: String, side: PaneSide, store: MonitorStore) {
        let target = PaneTarget.thread(taskRef: taskRef, executionRef: nil)
        updateActiveTab { tab in
            if side == .right, tab.right != nil {
                tab.right?.target = target
                tab.focusedSide = .right
            } else {
                tab.left.target = target
                tab.focusedSide = .left
            }
        }
        reconcileSidebarForLayout()
    }

    func focus(_ side: PaneSide) {
        updateActiveTab { tab in
            if side == .right, tab.right == nil { return }
            tab.focusedSide = side
        }
    }

    // MARK: Tabs

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
        reconcileSidebarForLayout()
    }

    /// Chrome-style `⌘1..⌘9` tab selection: `1..8` selects the corresponding 1-based tab index
    /// when within bounds; `9` always selects the rightmost tab.
    func selectTabByShortcutIndex(_ shortcutNumber: Int) {
        guard !tabs.isEmpty, (1...9).contains(shortcutNumber) else { return }
        if shortcutNumber == 9 {
            selectTabAndSyncSettings(tabs[tabs.count - 1].id)
            return
        }
        let targetIdx = shortcutNumber - 1
        guard targetIdx < tabs.count else { return }
        selectTabAndSyncSettings(tabs[targetIdx].id)
    }

    /// Reorders `id` to `targetIndex` atomically in a single `@Published` assignment
    /// so observers never see an intermediate array with the dragged tab temporarily removed.
    func moveTab(id: UUID, toIndex targetIndex: Int) {
        guard tabs.count > 1,
              let fromIndex = tabs.firstIndex(where: { $0.id == id }) else { return }
        let clamped = Swift.max(0, Swift.min(tabs.count - 1, targetIndex))
        guard fromIndex != clamped else { return }
        var reordered = tabs
        let moved = reordered.remove(at: fromIndex)
        reordered.insert(moved, at: clamped)
        tabs = reordered
    }

    func newTab() {
        let tab = WorkspaceTab(left: WorkspacePane(target: .newChat), focusedSide: .left)
        tabs.append(tab)
        activeTabID = tab.id
        reconcileSidebarForLayout()
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs.count == 1 {
            // Closing the last tab resets the workspace instead of leaving it empty.
            var tab = tabs[0]
            tab.left = WorkspacePane(target: .newChat)
            tab.right = nil
            tab.focusedSide = .left
            tabs[0] = tab
            reconcileSidebarForLayout()
            return
        }
        tabs.remove(at: index)
        if activeTabID == id {
            activeTabID = tabs[Swift.min(index, tabs.count - 1)].id
        }
        reconcileSidebarForLayout()
    }

    // MARK: Split controls

    func toggleSplit() {
        updateActiveTab { tab in
            if tab.right != nil {
                tab.right = nil
                tab.focusedSide = .left
            } else {
                tab.right = WorkspacePane(target: .newChat)
                tab.focusedSide = .right
            }
        }
        reconcileSidebarForLayout()
    }

    func openSplit() {
        updateActiveTab { tab in
            if tab.right == nil { tab.right = WorkspacePane(target: .newChat) }
            tab.focusedSide = .right
        }
        reconcileSidebarForLayout()
    }

    func closeSplit(side: PaneSide) {
        updateActiveTab { tab in
            guard tab.right != nil else { return }
            switch side {
            case .right:
                tab.right = nil
            case .left:
                // Closing the left pane promotes the right pane; the workspace never
                // leaves an empty hole where the split used to be.
                tab.left = tab.right ?? tab.left
                tab.right = nil
            }
            tab.focusedSide = .left
        }
        reconcileSidebarForLayout()
    }

    func swapPanes() {
        updateActiveTab { tab in
            guard let right = tab.right else { return }
            let left = tab.left
            tab.left = right
            tab.right = left
            tab.focusedSide = tab.focusedSide == .left ? .right : .left
        }
    }

    // MARK: Disclosure

    func toggleRecent() { recentCollapsed.toggle() }

    func toggleWorkspace() { workspaceCollapsed.toggle() }

    func loadMoreRecent() {
        recentLimit = Swift.min(recentLimit + 10, 200)
    }

    // MARK: Project disclosure (persisted)

    func isProjectExpanded(_ id: String) -> Bool { expandedProjects.contains(id) }

    func toggleProject(_ id: String) {
        if expandedProjects.contains(id) {
            expandedProjects.remove(id)
        } else {
            expandedProjects.insert(id)
        }
        defaults.set(Array(expandedProjects).sorted(), forKey: Self.expandedProjectsKey)
    }

    // MARK: Task resolution

    /// Resolves a pane target to the thread's latest observed turn.
    /// If `ref` is a freshly submitted follow-up turn not yet present in `store.allTasks`,
    /// walks `parentTaskID` so the pane keeps rendering the existing conversation seamlessly.
    func resolve(target: PaneTarget, store: MonitorStore) -> ObservedTask? {
        guard case .thread(let ref, let executionRef) = target else { return nil }
        let tasks = store.allTasks
        let exact = tasks.first {
            $0.taskRef == ref && (executionRef == nil || $0.executionRef == executionRef)
        }
        if let base = exact ?? tasks.first(where: { $0.taskRef == ref }) {
            return store.threadTurnPartition(for: base).primaryTurn
        }
        var cursor: String? = ConversationTurnStore.shared.continueSession(for: ref) == false
            ? nil
            : ConversationTurnStore.shared.parentTaskID(for: ref)
        var hops = 0
        while let parentRef = cursor, hops < 8 {
            if let parentBase = tasks.first(where: { $0.taskRef == parentRef }) {
                return store.threadTurnPartition(for: parentBase).primaryTurn
            }
            cursor = ConversationTurnStore.shared.continueSession(for: parentRef) == false
                ? nil
                : ConversationTurnStore.shared.parentTaskID(for: parentRef)
            hops += 1
        }
        return nil
    }

    func threadTitle(for target: PaneTarget, store: MonitorStore) -> String {
        switch target {
        case .newChat: return "Start a Loop"
        case .flywheel: return "Flywheel"
        case .memory: return "Memory"
        case .cruise: return "Cruise"
        case .archives: return "Archived"
        case .webPreview: return "Preview"
        case .settings(let section): return "Settings › \(section.title)"
        case .thread(let taskRef, _):
            if let task = resolve(target: target, store: store) {
                return store.threadTitle(for: task)
            }
            if let prompt = ConversationTurnStore.shared.prompt(for: taskRef),
               let distilled = TaskTitleFormatter.distill(prompt) {
                return distilled
            }
            return "加载中…"
        }
    }

    func paneTitle(_ pane: WorkspacePane, store: MonitorStore) -> String {
        if pane.target.isWebPreview,
           let webTab = WebPreviewStore.current?.tabs.first(where: { $0.id == pane.id }) {
            let trimmed = webTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
            if let host = webTab.resolvedURL?.host, !host.isEmpty {
                if let port = webTab.resolvedURL?.port {
                    return "\(host):\(port)"
                }
                return host
            }
        }
        return threadTitle(for: pane.target, store: store)
    }

    func tabTitle(_ tab: WorkspaceTab, store: MonitorStore) -> String {
        let left = paneTitle(tab.left, store: store)
        guard let right = tab.right else { return left }
        return "\(left) · \(paneTitle(right, store: store))"
    }

    /// Thread identity currently shown by the focused pane, resolved once per sidebar render.
    func focusedThreadIdentity(store: MonitorStore) -> String? {
        guard let task = resolve(target: focusedTarget, store: store) else { return nil }
        return store.threadIdentity(for: task)
    }

    // MARK: Sidebar data

    func sidebarThreads(store: MonitorStore) -> [WorkspaceSidebarThread] {
        store.sidebarSnapshot.map { row -> WorkspaceSidebarThread in
            let status = store.status(of: row.task)
            let fallbackStart = row.task.startedDate
                ?? TimestampParser.date(from: row.task.timestamps.createdAt)
            return WorkspaceSidebarThread(
                id: row.id,
                task: row.task,
                title: row.title,
                status: status,
                // Business time only. `observedAt` changes on every selection refresh and
                // must never participate in sidebar ordering.
                lastActivity: row.task.lastProgressDate ?? fallbackStart,
                runningOrderDate: row.runningOrderDate ?? fallbackStart,
                project: row.task.projectText
            )
        }
    }

    /// Running section ordering: descending by start time (older tasks stay below),
    /// advancing only when the user sends a new prompt to an existing thread — never
    /// jumping around on background `lastProgressAt` ticks.
    static func sortedForRunning(_ threads: [WorkspaceSidebarThread]) -> [WorkspaceSidebarThread] {
        threads.sorted { lhs, rhs in
            let left = lhs.runningOrderDate
                ?? lhs.task.startedDate
                ?? TimestampParser.date(from: lhs.task.timestamps.createdAt)
                ?? .distantPast
            let right = rhs.runningOrderDate
                ?? rhs.task.startedDate
                ?? TimestampParser.date(from: rhs.task.timestamps.createdAt)
                ?? .distantPast
            if left != right { return left > right }
            return lhs.id < rhs.id
        }
    }

    /// Newest business activity first, with the stable thread identity as the tie-breaker.
    /// Selection reads, refreshes and grouping rebuilds can therefore never reorder rows.
    static func sortedByActivity(_ threads: [WorkspaceSidebarThread]) -> [WorkspaceSidebarThread] {
        threads.sorted { lhs, rhs in
            let left = lhs.lastActivity ?? .distantPast
            let right = rhs.lastActivity ?? .distantPast
            if left != right { return left > right }
            return lhs.id < rhs.id
        }
    }

    func projectGroups(from threads: [WorkspaceSidebarThread]) -> [WorkspaceProjectGroup] {
        Dictionary(grouping: threads, by: { $0.project })
            .map { key, value in
                WorkspaceProjectGroup(
                    id: key,
                    name: key == "unassigned" ? "未分配" : (key as NSString).lastPathComponent,
                    threads: Self.sortedByActivity(value)
                )
            }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order == .orderedSame { return lhs.id < rhs.id }
                return order == .orderedAscending
            }
    }

    // MARK: Selection synchronisation

    /// Called by the shell when `MonitorStore.selectedRef` changes outside the sidebar
    /// (back/forward, menu bar, capture harness). The focused pane follows that history.
    func followSelection(store: MonitorStore) {
        syncFromSelection(store.selectedRef, store: store)
    }

    /// Mirrors the reader's selection into the focused pane. Thread identity is compared
    /// first so a selection change never replaces a pane that already shows that thread.
    private func syncFromSelection(_ ref: String?, store: MonitorStore) {
        if isActiveTabDesignPreview { return }
        guard let ref else {
            if focusedTarget.isNewChat || focusedTarget.isFlywheel || focusedTarget.isMemory || focusedTarget.isCruise || focusedTarget.isArchives || focusedTarget.isWebPreview || focusedTarget.isSettings { return }
            setFocusedTarget(.newChat)
            return
        }
        let tasks = store.allTasks
        let task = tasks.first {
            $0.taskRef == ref && (store.selectedExecutionRef == nil || $0.executionRef == store.selectedExecutionRef)
        } ?? tasks.first(where: { $0.taskRef == ref })

        guard let task else {
            // The page may not have arrived yet; target the reference and let the pane
            // resolve it as soon as the refresh lands.
            setFocusedTarget(.thread(taskRef: ref, executionRef: store.selectedExecutionRef))
            return
        }

        let identity = store.threadIdentity(for: task)
        var matched = false
        updateActiveTab { tab in
            if let right = tab.right,
               let other = self.resolve(target: right.target, store: store),
               store.threadIdentity(for: other) == identity {
                tab.focusedSide = .right
                matched = true
                return
            }
            if let other = self.resolve(target: tab.left.target, store: store),
               store.threadIdentity(for: other) == identity {
                tab.focusedSide = .left
                matched = true
            }
        }
        if !matched {
            setFocusedTarget(.thread(taskRef: task.taskRef, executionRef: task.executionRef))
        }
    }

    // MARK: Mutations

    private func updateActiveTab(_ body: (inout WorkspaceTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        var tab = tabs[index]
        body(&tab)
        tabs[index] = tab
    }

    private func setFocusedTarget(_ target: PaneTarget) {
        updateActiveTab { tab in
            self.setFocusedPane(&tab, target: target)
        }
    }

    private func setFocusedPane(_ tab: inout WorkspaceTab, target: PaneTarget) {
        if !target.isWebPreview {
            if tab.focusedSide == .right,
               tab.right?.target.isWebPreview == true,
               !tab.left.target.isWebPreview {
                tab.left.target = target
                tab.focusedSide = .left
                return
            }
            if tab.focusedSide == .left,
               tab.left.target.isWebPreview,
               let right = tab.right,
               !right.target.isWebPreview {
                tab.right?.target = target
                tab.focusedSide = .right
                return
            }
        }
        if tab.focusedSide == .right, tab.right != nil {
            tab.right?.target = target
        } else {
            tab.left.target = target
        }
    }

    private func focusIfAlreadyOpen(_ task: ObservedTask,
                                    store: MonitorStore,
                                    in tab: inout WorkspaceTab) -> Bool {
        let identity = store.threadIdentity(for: task)
        if let right = tab.right,
           let other = resolve(target: right.target, store: store),
           store.threadIdentity(for: other) == identity {
            tab.focusedSide = .right
            return true
        }
        if let other = resolve(target: tab.left.target, store: store),
           store.threadIdentity(for: other) == identity {
            tab.focusedSide = .left
            return true
        }
        return false
    }
}
