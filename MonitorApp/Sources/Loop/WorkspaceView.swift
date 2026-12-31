import AppKit
import SwiftUI

// MARK: - Workspace tab strip

/// Chrome-style tab strip living in the window header, top-aligned flush with the
/// toolbar active buttons and seamlessly merging its active tab into the canvas below.
struct WorkspaceTabStrip: View {
    struct Layout: Equatable {
        static let maxTabWidth: CGFloat = 210
        static let minTabWidth: CGFloat = 112
        static let overlap: CGFloat = 8

        let tabWidth: CGFloat
        let stripWidth: CGFloat
        let needsScroll: Bool
    }

    static let tabHeight: CGFloat = 35
    static let dragActivationThreshold: CGFloat = 3.5
    static let slotSwapHysteresis: CGFloat = 0.54

    static func tabStride(tabWidth: CGFloat) -> CGFloat {
        max(1, tabWidth - Layout.overlap)
    }

    static func totalRowWidth(tabCount: Int, tabWidth: CGFloat) -> CGFloat {
        guard tabCount > 0 else { return 0 }
        return CGFloat(tabCount) * tabWidth - CGFloat(max(0, tabCount - 1)) * Layout.overlap
    }

    static func tabFrame(at index: Int, tabWidth: CGFloat, height: CGFloat = tabHeight) -> CGRect {
        CGRect(x: CGFloat(index) * tabStride(tabWidth: tabWidth), y: 0, width: tabWidth, height: height)
    }

    /// Flipped (`y = 0` at top) hit rect for a tab's `×` close button (`20x20pt` target around `16x16pt` circle).
    static func closeButtonHitRect(forTabFrame frame: CGRect, compact: Bool, isActive: Bool) -> CGRect {
        let trailingPad: CGFloat = compact ? 11 : 14
        let bottomPad: CGFloat = isActive ? 1 : 3
        let centerX = frame.maxX - trailingPad - 8
        let centerY = (frame.height - bottomPad) / 2
        return CGRect(x: centerX - 10, y: centerY - 10, width: 20, height: 20)
    }

    /// Hit-tests tabs respecting visual Z-order (`active` > `hovered` > back-to-front) inside `8pt` overlap zones.
    static func hitTestTabIndex(
        at point: CGPoint,
        tabIDs: [UUID],
        activeTabID: UUID,
        hoveredTabID: UUID?,
        tabWidth: CGFloat,
        height: CGFloat = tabHeight
    ) -> Int? {
        guard !tabIDs.isEmpty, point.y >= 0, point.y <= height else { return nil }
        var orderedIndices: [Int] = []
        orderedIndices.reserveCapacity(tabIDs.count)
        if let activeIdx = tabIDs.firstIndex(of: activeTabID) {
            orderedIndices.append(activeIdx)
        }
        if let hoveredTabID,
           hoveredTabID != activeTabID,
           let hoveredIdx = tabIDs.firstIndex(of: hoveredTabID) {
            orderedIndices.append(hoveredIdx)
        }
        for idx in tabIDs.indices.reversed() where !orderedIndices.contains(idx) {
            orderedIndices.append(idx)
        }
        for idx in orderedIndices {
            if tabFrame(at: idx, tabWidth: tabWidth, height: height).contains(point) {
                return idx
            }
        }
        return nil
    }

    /// Clamped absolute leading-X coordinate inside the tab row for a dragged tab.
    static func clampedTabX(
        initialSlot: Int,
        rawDeltaX: CGFloat,
        tabCount: Int,
        tabWidth: CGFloat
    ) -> CGFloat {
        guard tabCount > 1 else { return 0 }
        let stride = tabStride(tabWidth: tabWidth)
        let initialX = CGFloat(initialSlot) * stride
        let maxX = CGFloat(tabCount - 1) * stride
        return min(max(initialX + rawDeltaX, 0), maxX)
    }

    /// Computes the Chrome-style clamped target slot and zero-jump cursor-locked residual `offset(x:)`.
    static func targetSlotForDrag(
        initialSlot: Int,
        currentSlot: Int,
        rawDeltaX: CGFloat,
        tabCount: Int,
        tabWidth: CGFloat
    ) -> (slot: Int, residualOffsetX: CGFloat) {
        guard tabCount > 1 else { return (0, 0) }
        let stride = tabStride(tabWidth: tabWidth)
        let minDX = -CGFloat(initialSlot) * stride
        let maxDX = CGFloat(tabCount - 1 - initialSlot) * stride
        let clampedDX = min(max(rawDeltaX, minDX), maxDX)
        let virtualSlot = CGFloat(initialSlot) + clampedDX / stride

        var slot = min(max(currentSlot, 0), tabCount - 1)
        while slot < tabCount - 1 && virtualSlot > CGFloat(slot) + slotSwapHysteresis {
            slot += 1
        }
        while slot > 0 && virtualSlot < CGFloat(slot) - slotSwapHysteresis {
            slot -= 1
        }
        let residual = clampedDX - CGFloat(slot - initialSlot) * stride
        return (slot, residual)
    }

    static func computeLayout(tabCount: Int, availableWidth: CGFloat) -> Layout {
        let clampedAvailable = max(0, floor(availableWidth))
        guard tabCount > 0 else {
            return Layout(tabWidth: Layout.maxTabWidth, stripWidth: 0, needsScroll: false)
        }
        let overlapTotal = CGFloat(max(0, tabCount - 1)) * Layout.overlap
        guard clampedAvailable > 0 else {
            let fallbackContent = CGFloat(tabCount) * Layout.maxTabWidth - overlapTotal
            return Layout(tabWidth: Layout.maxTabWidth, stripWidth: fallbackContent, needsScroll: false)
        }

        let fitted = floor((clampedAvailable + overlapTotal) / CGFloat(tabCount))
        if fitted >= Layout.maxTabWidth {
            let width = CGFloat(tabCount) * Layout.maxTabWidth - overlapTotal
            return Layout(tabWidth: Layout.maxTabWidth, stripWidth: width, needsScroll: false)
        } else if fitted >= Layout.minTabWidth {
            let width = CGFloat(tabCount) * fitted - overlapTotal
            return Layout(tabWidth: fitted, stripWidth: min(clampedAvailable, width), needsScroll: false)
        } else {
            return Layout(tabWidth: Layout.minTabWidth, stripWidth: clampedAvailable, needsScroll: true)
        }
    }

    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    let layout: Layout
    let flushLeadingEdge: Bool
    let webPreviewTitleRevision: UInt64
    @State private var hoveredTabID: UUID?
    @State private var closeHoveredTabID: UUID?
    @State private var draggedTabID: UUID?
    @State private var draggedTabX: CGFloat = 0

    init(
        store: MonitorStore,
        workspace: WorkspaceStore,
        layout: Layout? = nil,
        flushLeadingEdge: Bool = true,
        webPreviewTitleRevision: UInt64 = 0
    ) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
        self.layout = layout ?? Self.computeLayout(tabCount: workspace.tabs.count, availableWidth: .greatestFiniteMagnitude)
        self.flushLeadingEdge = flushLeadingEdge
        self.webPreviewTitleRevision = webPreviewTitleRevision
    }

    var body: some View {
        Group {
            if layout.needsScroll {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        tabRow
                    }
                    .frame(width: layout.stripWidth)
                    .onAppear {
                        proxy.scrollTo(workspace.activeTabID, anchor: .trailing)
                    }
                    .onChange(of: workspace.activeTabID) { _, activeID in
                        guard draggedTabID == nil else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(activeID, anchor: .center)
                        }
                    }
                    .onChange(of: workspace.tabs.count) { _, _ in
                        guard draggedTabID == nil else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(workspace.activeTabID, anchor: .trailing)
                        }
                    }
                }
            } else {
                tabRow
                    .frame(width: layout.stripWidth, alignment: .leading)
            }
        }
        .captureGeometry("list")
    }

    private func canCloseTab(_ tab: WorkspaceTab, totalCount: Int) -> Bool {
        totalCount > 1 || !tab.left.target.isNewChat || tab.hasSplit
    }

    private func syncFirstTabLeadingLiftState(tabs: [WorkspaceTab], draggedID: UUID?, tabX: CGFloat) {
        let lifted = flushLeadingEdge &&
            draggedID != nil &&
            tabs.first?.id == draggedID &&
            tabX > 0.5
        if workspace.isFirstTabDraggedOffLeadingEdge != lifted {
            workspace.isFirstTabDraggedOffLeadingEdge = lifted
        }
    }

    private var tabRow: some View {
        _ = webPreviewTitleRevision
        let tabs = workspace.tabs
        let stride = Self.tabStride(tabWidth: layout.tabWidth)
        let rowWidth = Self.totalRowWidth(tabCount: tabs.count, tabWidth: layout.tabWidth)
        let tabSnapshots: [TabDragItemSnapshot] = tabs.map { tab in
            TabDragItemSnapshot(
                id: tab.id,
                title: workspace.tabTitle(tab, store: store),
                isActive: tab.id == workspace.activeTabID,
                canClose: canCloseTab(tab, totalCount: tabs.count)
            )
        }

        return ZStack(alignment: .topLeading) {
            // ScrollViewReader anchor frames when needsScroll is true (>10 tabs)
            HStack(spacing: -Layout.overlap) {
                ForEach(tabs) { tab in
                    Color.clear
                        .frame(width: layout.tabWidth, height: 1)
                        .id(tab.id)
                }
            }
            .allowsHitTesting(false)

            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                let slotX = CGFloat(index) * stride
                let isActive = tab.id == workspace.activeTabID
                let isDraggingThis = tab.id == draggedTabID
                let chipX = isDraggingThis ? draggedTabX : slotX
                let isLiftedFromSlot = isDraggingThis && abs(draggedTabX - slotX) > 0.5
                let isHovered = draggedTabID == nil && tab.id == hoveredTabID
                let isCloseHovered = draggedTabID == nil && tab.id == closeHoveredTabID
                let isFlushFirst = index == 0 && flushLeadingEdge && !(isDraggingThis && draggedTabX > 0.5)
                let nextTab = index + 1 < tabs.count ? tabs[index + 1] : nil
                let showTrailingDivider: Bool = {
                    guard let next = nextTab else { return false }
                    if isActive || isHovered || isDraggingThis { return false }
                    if next.id == workspace.activeTabID || next.id == hoveredTabID || next.id == draggedTabID {
                        return false
                    }
                    return true
                }()

                WorkspaceTabChip(
                    title: workspace.tabTitle(tab, store: store),
                    width: layout.tabWidth,
                    isActive: isActive,
                    isHovered: isHovered,
                    isCloseHovered: isCloseHovered,
                    isFlushFirst: isFlushFirst,
                    isDragging: isLiftedFromSlot,
                    hasSplit: tab.hasSplit,
                    canClose: canCloseTab(tab, totalCount: tabs.count),
                    showTrailingDivider: showTrailingDivider
                )
                .offset(x: chipX)
                .transaction { tx in
                    if isDraggingThis {
                        tx.disablesAnimations = true
                        tx.animation = nil
                    }
                }
                .zIndex(isDraggingThis ? 10 : (isActive ? 2 : (isHovered ? 1 : 0)))
            }
        }
        .frame(width: rowWidth, height: Self.tabHeight, alignment: .topLeading)
        .overlay {
            WorkspaceTabDragOverlay(
                tabs: tabSnapshots,
                activeTabID: workspace.activeTabID,
                tabWidth: layout.tabWidth,
                onHoverChanged: { nextHovered, nextCloseHovered in
                    if hoveredTabID != nextHovered { hoveredTabID = nextHovered }
                    if closeHoveredTabID != nextCloseHovered { closeHoveredTabID = nextCloseHovered }
                },
                onSelectTab: { id in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        workspace.selectTabAndSyncSettings(id)
                    }
                },
                onCloseTab: { id in
                    if hoveredTabID == id { hoveredTabID = nil }
                    if closeHoveredTabID == id { closeHoveredTabID = nil }
                    workspace.closeTab(id)
                },
                onDragPositionChanged: { id, tabX in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        draggedTabID = id
                        draggedTabX = tabX
                        syncFirstTabLeadingLiftState(tabs: workspace.tabs, draggedID: id, tabX: tabX)
                    }
                },
                onMoveTab: { id, targetSlot, tabX in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        draggedTabID = id
                        draggedTabX = tabX
                    }
                    withAnimation(.snappy(duration: 0.18, extraBounce: 0)) {
                        workspace.moveTab(id: id, toIndex: targetSlot)
                    }
                    withTransaction(tx) {
                        syncFirstTabLeadingLiftState(tabs: workspace.tabs, draggedID: id, tabX: tabX)
                    }
                },
                onDragEnded: {
                    withAnimation(.snappy(duration: 0.15, extraBounce: 0)) {
                        draggedTabID = nil
                        workspace.isFirstTabDraggedOffLeadingEdge = false
                    }
                }
            )
            .frame(width: rowWidth, height: Self.tabHeight)
        }
    }
}

/// Chrome-inspired tab silhouette: rounded top corners (`topRadius`) + outward concave
/// bottom fillets (`bottomRadius`) that merge smoothly into the workspace canvas below.
/// When `hasLeftConcaveFillet` is `false` (first tab flush with the canvas left edge),
/// the left side drops straight down so the tab and canvas form one symmetrical outer edge.
struct ChromeTabShape: Shape {
    var topRadius: CGFloat = 9
    var bottomRadius: CGFloat = 8
    var hasLeftConcaveFillet: Bool = true

    func path(in rect: CGRect) -> Path {
        let br = min(bottomRadius, rect.width / 4, rect.height / 2)
        let leftInset: CGFloat = hasLeftConcaveFillet ? br : 0
        let tr = min(topRadius, (rect.width - leftInset - br) / 2, rect.height - br)

        var path = Path()
        if hasLeftConcaveFillet {
            // Start at bottom-left wing tip
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            // Concave bottom-left fillet curving up into left side
            path.addArc(
                center: CGPoint(x: rect.minX, y: rect.maxY - br),
                radius: br,
                startAngle: .degrees(90),
                endAngle: .degrees(0),
                clockwise: true
            )
            // Left vertical edge up to top-left corner
            path.addLine(to: CGPoint(x: rect.minX + br, y: rect.minY + tr))
            // Top-left rounded corner
            path.addArc(
                center: CGPoint(x: rect.minX + br + tr, y: rect.minY + tr),
                radius: tr,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
        } else {
            // Straight flush left edge meeting the workspace canvas seamlessly
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tr))
            path.addArc(
                center: CGPoint(x: rect.minX + tr, y: rect.minY + tr),
                radius: tr,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
        }
        // Top edge
        path.addLine(to: CGPoint(x: rect.maxX - br - tr, y: rect.minY))
        // Top-right rounded corner
        path.addArc(
            center: CGPoint(x: rect.maxX - br - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(270),
            endAngle: .degrees(0),
            clockwise: false
        )
        // Right vertical edge down to bottom-right fillet
        path.addLine(to: CGPoint(x: rect.maxX - br, y: rect.maxY - br))
        // Concave bottom-right fillet curving out to bottom-right wing tip
        path.addArc(
            center: CGPoint(x: rect.maxX, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(180),
            endAngle: .degrees(90),
            clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

/// Open-bottom outline tracing only the top, sides, and concave fillets of `ChromeTabShape`
/// so the active tab joins the canvas surface without a horizontal seam line.
struct ChromeTabOutlineShape: Shape {
    var topRadius: CGFloat = 9
    var bottomRadius: CGFloat = 8
    var hasLeftConcaveFillet: Bool = true
    var leadingStrokeInset: CGFloat = 0
    var leadingBottomExtension: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let br = min(bottomRadius, rect.width / 4, rect.height / 2)
        let leftInset: CGFloat = hasLeftConcaveFillet ? br : leadingStrokeInset
        let tr = min(topRadius, (rect.width - leftInset - br) / 2, rect.height - br)

        var path = Path()
        if hasLeftConcaveFillet {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addArc(
                center: CGPoint(x: rect.minX, y: rect.maxY - br),
                radius: br,
                startAngle: .degrees(90),
                endAngle: .degrees(0),
                clockwise: true
            )
            path.addLine(to: CGPoint(x: rect.minX + br, y: rect.minY + tr))
            path.addArc(
                center: CGPoint(x: rect.minX + br + tr, y: rect.minY + tr),
                radius: tr,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
        } else {
            let leftX = rect.minX + leadingStrokeInset
            path.move(to: CGPoint(x: leftX, y: rect.maxY + leadingBottomExtension))
            path.addLine(to: CGPoint(x: leftX, y: rect.minY + tr))
            path.addArc(
                center: CGPoint(x: leftX + tr, y: rect.minY + tr),
                radius: tr,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX - br - tr, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - br - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(270),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - br, y: rect.maxY - br))
        path.addArc(
            center: CGPoint(x: rect.maxX, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(180),
            endAngle: .degrees(90),
            clockwise: true
        )
        return path
    }
}

struct TabDragItemSnapshot: Equatable {
    let id: UUID
    let title: String
    let isActive: Bool
    let canClose: Bool
}

/// Dedicated AppKit event surface covering the tab row (`mouseDownCanMoveWindow == false`).
/// Guarantees clicking or dragging on ANY tab never initiates an `NSWindow` titlebar drag,
/// while implementing 120Hz cursor-locked Chrome horizontal tab reordering, immediate
/// mouse-down tab activation, close-button click/cancel tracking, and middle-click close.
struct WorkspaceTabDragOverlay: NSViewRepresentable {
    let tabs: [TabDragItemSnapshot]
    let activeTabID: UUID
    let tabWidth: CGFloat
    let onHoverChanged: (UUID?, UUID?) -> Void
    let onSelectTab: (UUID) -> Void
    let onCloseTab: (UUID) -> Void
    let onDragPositionChanged: (UUID, CGFloat) -> Void
    let onMoveTab: (UUID, Int, CGFloat) -> Void
    let onDragEnded: () -> Void

    func makeNSView(context: Context) -> StripTabDragNSView {
        let view = StripTabDragNSView()
        applyProps(to: view)
        return view
    }

    func updateNSView(_ nsView: StripTabDragNSView, context: Context) {
        applyProps(to: nsView)
    }

    private func applyProps(to view: StripTabDragNSView) {
        view.tabs = tabs
        view.activeTabID = activeTabID
        view.tabWidth = tabWidth
        view.onHoverChanged = onHoverChanged
        view.onSelectTab = onSelectTab
        view.onCloseTab = onCloseTab
        view.onDragPositionChanged = onDragPositionChanged
        view.onMoveTab = onMoveTab
        view.onDragEnded = onDragEnded
        view.reconcileActiveDragIfNeeded()
    }
}

final class StripTabDragNSView: NSView {
    var tabs: [TabDragItemSnapshot] = []
    var activeTabID: UUID = UUID()
    var tabWidth: CGFloat = WorkspaceTabStrip.Layout.maxTabWidth
    var onHoverChanged: ((UUID?, UUID?) -> Void)?
    var onSelectTab: ((UUID) -> Void)?
    var onCloseTab: ((UUID) -> Void)?
    var onDragPositionChanged: ((UUID, CGFloat) -> Void)?
    var onMoveTab: ((UUID, Int, CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    private var trackingArea: NSTrackingArea?
    private var currentHoveredTabID: UUID?
    private var currentCloseHoveredTabID: UUID?

    // Active interaction state
    private var pressingCloseTabID: UUID?
    private var draggedTabID: UUID?
    private var dragStartLocalX: CGFloat = 0
    private var dragInitialSlot: Int = 0
    private var dragCurrentSlot: Int = 0
    private var hasExceededThreshold = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func reconcileActiveDragIfNeeded() {
        if let activeDrag = draggedTabID, !tabs.contains(where: { $0.id == activeDrag }) {
            let wasDragging = hasExceededThreshold
            draggedTabID = nil
            hasExceededThreshold = false
            if wasDragging {
                let endCallback = onDragEnded
                DispatchQueue.main.async { endCallback?() }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect,
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func resolveHit(at localPoint: CGPoint) -> (index: Int, tab: TabDragItemSnapshot, onCloseButton: Bool)? {
        let ids = tabs.map(\.id)
        guard let idx = WorkspaceTabStrip.hitTestTabIndex(
            at: localPoint,
            tabIDs: ids,
            activeTabID: activeTabID,
            hoveredTabID: currentHoveredTabID,
            tabWidth: tabWidth,
            height: bounds.height > 0 ? bounds.height : WorkspaceTabStrip.tabHeight
        ) else {
            return nil
        }
        let tab = tabs[idx]
        let showingClose = (tab.isActive || currentHoveredTabID == tab.id || pressingCloseTabID == tab.id) && tab.canClose
        if showingClose {
            let frame = WorkspaceTabStrip.tabFrame(
                at: idx,
                tabWidth: tabWidth,
                height: bounds.height > 0 ? bounds.height : WorkspaceTabStrip.tabHeight
            )
            let closeRect = WorkspaceTabStrip.closeButtonHitRect(
                forTabFrame: frame,
                compact: tabWidth < 160,
                isActive: tab.isActive
            )
            if closeRect.contains(localPoint) {
                return (idx, tab, true)
            }
        }
        return (idx, tab, false)
    }

    private func updateHover(with event: NSEvent) {
        guard draggedTabID == nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = resolveHit(at: pt) {
            let closeID: UUID? = hit.onCloseButton ? hit.tab.id : nil
            publishHover(tabID: hit.tab.id, closeID: closeID, tooltip: hit.onCloseButton ? "关闭标签页" : hit.tab.title)
        } else {
            publishHover(tabID: nil, closeID: nil, tooltip: nil)
        }
    }

    private func publishHover(tabID: UUID?, closeID: UUID?, tooltip: String?) {
        if toolTip != tooltip {
            toolTip = tooltip
        }
        if currentHoveredTabID != tabID || currentCloseHoveredTabID != closeID {
            currentHoveredTabID = tabID
            currentCloseHoveredTabID = closeID
            onHoverChanged?(tabID, closeID)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard draggedTabID == nil, pressingCloseTabID == nil else { return }
        publishHover(tabID: nil, closeID: nil, tooltip: nil)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let hit = resolveHit(at: pt) else { return }

        if hit.onCloseButton {
            pressingCloseTabID = hit.tab.id
            publishHover(tabID: hit.tab.id, closeID: hit.tab.id, tooltip: "关闭标签页")
            return
        }

        pressingCloseTabID = nil
        // Chrome activates a tab immediately on mouse-down so dragging always moves the active tab.
        if hit.tab.id != activeTabID {
            activeTabID = hit.tab.id
            onSelectTab?(hit.tab.id)
        }
        draggedTabID = hit.tab.id
        dragStartLocalX = convert(event.locationInWindow, from: nil).x
        dragInitialSlot = hit.index
        dragCurrentSlot = hit.index
        hasExceededThreshold = false
    }

    override func mouseDragged(with event: NSEvent) {
        if let closeID = pressingCloseTabID {
            let pt = convert(event.locationInWindow, from: nil)
            if let idx = tabs.firstIndex(where: { $0.id == closeID }) {
                let frame = WorkspaceTabStrip.tabFrame(
                    at: idx,
                    tabWidth: tabWidth,
                    height: bounds.height > 0 ? bounds.height : WorkspaceTabStrip.tabHeight
                )
                let closeRect = WorkspaceTabStrip.closeButtonHitRect(
                    forTabFrame: frame,
                    compact: tabWidth < 160,
                    isActive: tabs[idx].isActive
                )
                let stillInside = closeRect.contains(pt)
                publishHover(tabID: stillInside ? closeID : nil, closeID: stillInside ? closeID : nil, tooltip: nil)
            }
            return
        }

        guard let tabID = draggedTabID else { return }
        guard tabs.count > 1 else { return }

        let currentLocalX = convert(event.locationInWindow, from: nil).x
        let rawDX = currentLocalX - dragStartLocalX
        if !hasExceededThreshold {
            guard abs(rawDX) >= WorkspaceTabStrip.dragActivationThreshold else { return }
            hasExceededThreshold = true
            publishHover(tabID: nil, closeID: nil, tooltip: nil)
        }

        let tabX = WorkspaceTabStrip.clampedTabX(
            initialSlot: dragInitialSlot,
            rawDeltaX: rawDX,
            tabCount: tabs.count,
            tabWidth: tabWidth
        )
        let computed = WorkspaceTabStrip.targetSlotForDrag(
            initialSlot: dragInitialSlot,
            currentSlot: dragCurrentSlot,
            rawDeltaX: rawDX,
            tabCount: tabs.count,
            tabWidth: tabWidth
        )
        if computed.slot != dragCurrentSlot {
            dragCurrentSlot = computed.slot
            onMoveTab?(tabID, computed.slot, tabX)
        } else {
            onDragPositionChanged?(tabID, tabX)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let closeID = pressingCloseTabID {
            pressingCloseTabID = nil
            let pt = convert(event.locationInWindow, from: nil)
            if let idx = tabs.firstIndex(where: { $0.id == closeID }) {
                let frame = WorkspaceTabStrip.tabFrame(
                    at: idx,
                    tabWidth: tabWidth,
                    height: bounds.height > 0 ? bounds.height : WorkspaceTabStrip.tabHeight
                )
                let closeRect = WorkspaceTabStrip.closeButtonHitRect(
                    forTabFrame: frame,
                    compact: tabWidth < 160,
                    isActive: tabs[idx].isActive
                )
                if closeRect.contains(pt) {
                    onCloseTab?(closeID)
                    return
                }
            }
            updateHover(with: event)
            return
        }

        let wasDragging = hasExceededThreshold && draggedTabID != nil
        draggedTabID = nil
        hasExceededThreshold = false
        if wasDragging {
            onDragEnded?()
        }
        updateHover(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        // Chrome desktop middle-click closes the clicked tab when closable.
        if event.buttonNumber == 2 {
            let pt = convert(event.locationInWindow, from: nil)
            if let hit = resolveHit(at: pt), hit.tab.canClose {
                onCloseTab?(hit.tab.id)
                return
            }
        }
        super.otherMouseUp(with: event)
    }
}

private struct WorkspaceTabChip: View {
    let title: String
    let width: CGFloat
    let isActive: Bool
    let isHovered: Bool
    let isCloseHovered: Bool
    let isFlushFirst: Bool
    let isDragging: Bool
    let hasSplit: Bool
    let canClose: Bool
    let showTrailingDivider: Bool

    @Environment(\.displayScale) private var displayScale

    private static let tabHeight: CGFloat = WorkspaceTabStrip.tabHeight
    private var hairlineWidth: CGFloat { 1 / max(displayScale, 1) }

    var body: some View {
        let showingClose = (isActive || isHovered) && canClose && !isDragging
        let compact = width < 160
        // Keep horizontal padding invariant across hover / close-button visibility so the
        // title never shifts or jitters when the close button fades in on hover.
        let trailingPad: CGFloat = compact ? 28 : 30
        let leadingPad: CGFloat = isFlushFirst ? (compact ? 22 : 24) : trailingPad
        let tabTopRadius: CGFloat = isFlushFirst ? DS.Metric.workspaceCanvasRadius : 9

        ZStack {
            if isActive {
                ChromeTabShape(
                    topRadius: tabTopRadius,
                    bottomRadius: 8,
                    hasLeftConcaveFillet: !isFlushFirst
                )
                .fill(DS.Palette.surface)
                .padding(.bottom, -1)
                .shadow(color: .black.opacity(isDragging ? 0.14 : 0), radius: isDragging ? 5 : 0, y: 1)
                ChromeTabOutlineShape(
                    topRadius: tabTopRadius,
                    bottomRadius: 8,
                    hasLeftConcaveFillet: !isFlushFirst,
                    leadingStrokeInset: isFlushFirst ? hairlineWidth / 2 : 0,
                    leadingBottomExtension: isFlushFirst ? 1 : 0
                )
                .stroke(DS.Palette.border, lineWidth: hairlineWidth)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .padding(.leading, isFlushFirst ? 2 : 9)
                    .padding(.trailing, 9)
                    .padding(.top, 1)
                    .padding(.bottom, 5)
            }

            HStack(spacing: 5) {
                if hasSplit {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Text(title)
                    .interfaceFont(size: 12.5, weight: isActive ? .medium : .regular)
                    .foregroundStyle(isActive ? DS.Palette.textPrimary : (isHovered ? DS.Palette.textPrimary : DS.Palette.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, leadingPad)
            .padding(.trailing, trailingPad)
            .padding(.bottom, isActive ? 1 : 3)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .overlay(alignment: .trailing) {
            if showingClose {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(isCloseHovered ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .frame(width: 16, height: 16)
                    .background(
                        Circle()
                            .fill(isCloseHovered ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .padding(.trailing, compact ? 11 : 14)
                    .padding(.bottom, isActive ? 1 : 3)
            } else if showTrailingDivider {
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 15)
                    .padding(.trailing, 4)
                    .padding(.bottom, 3)
            }
        }
        .frame(width: width, height: Self.tabHeight)
        .allowsHitTesting(false)
    }
}

// MARK: - Canvas

/// Floating rounded workspace card holding one or two independent panes.
struct WorkspaceCanvasView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    let flushLeadingTab: Bool
    @Environment(\.displayScale) private var displayScale

    init(store: MonitorStore, workspace: WorkspaceStore, flushLeadingTab: Bool = true) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
        self.flushLeadingTab = flushLeadingTab
    }

    private static let splitCoordinateSpace = "workspace.split.canvas"

    @State private var liveSplitFraction: CGFloat? = nil
    @State private var isDraggingSplit = false

    private var tab: WorkspaceTab { workspace.activeTab }
    private var borderWidth: CGFloat { 1 / max(displayScale, 1) }
    private var effectiveSplitFraction: CGFloat { liveSplitFraction ?? workspace.splitFraction }
    private var firstTabFlushActive: Bool {
        flushLeadingTab && workspace.tabs.first?.id == workspace.activeTabID && !workspace.isFirstTabDraggedOffLeadingEdge
    }
    private var canvasShape: PanelShape {
        PanelShape(
            radius: DS.Metric.workspaceCanvasRadius,
            corners: firstTabFlushActive
                ? [.topRight, .bottomLeft, .bottomRight]
                : [.topLeft, .topRight, .bottomLeft, .bottomRight]
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let widths = paneWidths(total: proxy.size.width)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    WorkspacePaneView(store: store,
                                      workspace: workspace,
                                      side: .left,
                                      pane: tab.left,
                                      isFocused: tab.focusedSide == .left,
                                      isSplit: tab.hasSplit,
                                      paneHeight: proxy.size.height)
                        .frame(width: widths.left)
                        .clipped()
                        .id(tab.left.id)

                    if let right = tab.right {
                        Rectangle()
                            .fill(DS.Palette.border)
                            .frame(width: 1)

                        WorkspacePaneView(store: store,
                                          workspace: workspace,
                                          side: .right,
                                          pane: right,
                                          isFocused: tab.focusedSide == .right,
                                          isSplit: true,
                                          paneHeight: proxy.size.height)
                            .frame(width: widths.right)
                            .clipped()
                            .id(right.id)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
                .allowsHitTesting(!isDraggingSplit)

                if tab.right != nil {
                    SplitHandleView(
                        committedFraction: $workspace.splitFraction,
                        liveFraction: $liveSplitFraction,
                        isDragging: $isDraggingSplit,
                        totalWidth: max(1, proxy.size.width - 1),
                        coordinateSpaceName: Self.splitCoordinateSpace
                    )
                    .frame(width: DS.Metric.splitHandleHitWidth, height: proxy.size.height)
                    .offset(x: widths.left + 0.5 - DS.Metric.splitHandleHitWidth / 2)
                }
            }
            .coordinateSpace(name: Self.splitCoordinateSpace)
        }
        .onChange(of: workspace.splitFraction) { _, _ in
            if !isDraggingSplit { liveSplitFraction = nil }
        }
        .onChange(of: tab.hasSplit) { _, hasSplit in
            if !hasSplit {
                liveSplitFraction = nil
                isDraggingSplit = false
            }
        }
        .background(DS.Palette.surface)
        .clipShape(canvasShape)
        .overlay(canvasShape.strokeBorder(DS.Palette.border, lineWidth: borderWidth))
        .padding(.trailing, DS.Metric.workspaceCanvasInset)
        .padding(.bottom, DS.Metric.workspaceCanvasInset)
        .captureGeometry("inspector")
    }

    private func paneWidths(total: CGFloat) -> (left: CGFloat, right: CGFloat) {
        guard tab.right != nil else { return (max(0, total), 0) }
        let available = max(0, total - 1)
        let fraction = min(DS.Metric.splitFractionMax,
                           max(DS.Metric.splitFractionMin, effectiveSplitFraction))
        let left = round(available * fraction)
        return (left, max(0, available - left))
    }
}

// MARK: - Split handle (zero-width layout impact, centered overlay hit zone)

struct SplitHandleView: View {
    @Binding var committedFraction: CGFloat
    @Binding var liveFraction: CGFloat?
    @Binding var isDragging: Bool
    let totalWidth: CGFloat
    let coordinateSpaceName: String

    @State private var dragStart: CGFloat?
    @State private var hovering = false

    static func clampedFraction(start: CGFloat, translationX: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let delta = totalWidth > 0 ? translationX / totalWidth : 0
        return min(DS.Metric.splitFractionMax, max(DS.Metric.splitFractionMin, start + delta))
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill((hovering || isDragging) ? DS.Palette.accent.opacity(0.75) : Color.clear)
                .frame(width: 1.5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside || isDragging { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpaceName))
                .onChanged { value in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        let start = dragStart ?? (liveFraction ?? committedFraction)
                        if dragStart == nil { dragStart = start }
                        if !isDragging { isDragging = true }
                        liveFraction = Self.clampedFraction(
                            start: start,
                            translationX: value.translation.width,
                            totalWidth: totalWidth
                        )
                    }
                    NSCursor.resizeLeftRight.set()
                }
                .onEnded { _ in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        if let finalFraction = liveFraction {
                            committedFraction = finalFraction
                        }
                        liveFraction = nil
                        dragStart = nil
                        isDragging = false
                    }
                    if hovering { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
                }
        )
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { _ in
                var tx = Transaction()
                tx.disablesAnimations = true
                tx.animation = nil
                withTransaction(tx) {
                    liveFraction = nil
                    dragStart = nil
                    isDragging = false
                    committedFraction = 0.5
                }
            }
        )
        .accessibilityLabel("调整左右分屏比例")
        .help("拖拽调整比例 · 双击恢复 50:50")
    }
}

// MARK: - Pane

/// One independently-scrolling conversation pane. It resolves its own task from the
/// reader store, so two panes never share `MonitorStore.selected` or a single composer.
struct WorkspacePaneView: View {
    @ObservedObject var store: MonitorStore
    let workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @EnvironmentObject private var webPreview: WebPreviewStore
    @ObservedObject private var turnMetaStore = ConversationTurnStore.shared

    let side: PaneSide
    let pane: WorkspacePane
    let isFocused: Bool
    let isSplit: Bool
    let paneHeight: CGFloat

    @State private var infoOpen = false
    @State private var handoffFlash = false
    @State private var selectedExperimentRefByThread: [String: String] = [:]

    init(store: MonitorStore,
         workspace: WorkspaceStore,
         side: PaneSide,
         pane: WorkspacePane,
         isFocused: Bool,
         isSplit: Bool,
         paneHeight: CGFloat = 720) {
        _store = ObservedObject(wrappedValue: store)
        self.workspace = workspace
        self.side = side
        self.pane = pane
        self.isFocused = isFocused
        self.isSplit = isSplit
        self.paneHeight = paneHeight
    }

    @State private var geminiHovering = false

    private var isDimmed: Bool {
        isSplit && !isFocused && !pane.target.isWebPreview
    }

    private var paneSurface: Color {
        isDimmed ? DS.Palette.inactivePaneSurface : DS.Palette.surface
    }

    private var resolvedTask: ObservedTask? {
        workspace.resolve(target: pane.target, store: store)
    }

    var body: some View {
        ZStack(alignment: .top) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .environment(\.isWorkspacePaneDimmed, isDimmed)
                .environment(
                    \.activateWorkspacePane,
                    WorkspacePaneActivator(
                        paneID: pane.id,
                        isFocused: isFocused,
                        action: { focusWithoutAnimation() }
                    )
                )

            if resolvedTask == nil && !pane.target.isWebPreview && isSplit {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    GlassEffectContainer(spacing: 8) {
                        frostedControlPill {
                            splitControlButtons
                        }
                    }
                }
                .padding(.top, 10)
                .padding(.trailing, 14)
                .opacity(isDimmed ? 0.78 : 1.0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(paneSurface)
        .clipped()
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { _ in focusWithoutAnimation() })
    }

    private func focusWithoutAnimation() {
        guard !isFocused else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        tx.animation = nil
        withTransaction(tx) {
            workspace.focus(side)
        }
    }

    // MARK: Floating top-right unified frosted controls (Codex Desktop style)

    private func frostedControlPill<Buttons: View>(@ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(spacing: 2) {
            buttons()
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
    }

    private func summaryControlButton(latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        return PaneFloatingIconButton(
            systemName: "list.bullet",
            iconSize: 12,
            active: infoOpen,
            help: "记忆体与调用上下文"
        ) {
            focusWithoutAnimation()
            infoOpen.toggle()
        }
        .nativeFloatingPopover(isPresented: $infoOpen, preferredEdge: .minY) {
            TaskSummaryPopoverView(
                store: store,
                latest: latest,
                turns: turns,
                onCopy: { copyToPasteboard($0) }
            )
        }
    }

    private func autoCallbackToggleButton(threadID: String) -> some View {
        let enabled = turnMetaStore.isAutoCallbackEnabled(for: threadID)
        return PaneFloatingIconButton(
            systemName: enabled ? "arrow.uturn.backward.circle.fill" : "arrow.uturn.backward.circle",
            iconSize: 12,
            active: enabled,
            help: enabled ? "已开启：完成后自动回调 Gemini" : "完成后自动回调 Gemini"
        ) {
            focusWithoutAnimation()
            turnMetaStore.toggleAutoCallback(for: threadID)
        }
    }

    private func topControlCluster(latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        let root = turns.first ?? latest
        let threadID = store.threadIdentity(for: latest)

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if let originTitle = turnMetaStore.effectiveGeminiOrigin(for: threadID, turns: turns) {
                    geminiButton(latest: latest, root: root, threadID: threadID,
                                 turns: turns, originTitle: originTitle,
                                 embedded: false)
                }

                frostedControlPill {
                    autoCallbackToggleButton(threadID: threadID)
                    summaryControlButton(latest: latest)
                    splitControlButtons
                }
            }
        }
        .opacity(isDimmed ? 0.78 : 1.0)
    }

    @ViewBuilder
    private func integratedTrailingControls(latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        let root = turns.first ?? latest
        let threadID = store.threadIdentity(for: latest)

        if let originTitle = turnMetaStore.effectiveGeminiOrigin(for: threadID, turns: turns) {
            geminiButton(latest: latest, root: root, threadID: threadID,
                         turns: turns, originTitle: originTitle,
                         embedded: true)
        }
        autoCallbackToggleButton(threadID: threadID)
        summaryControlButton(latest: latest)
        splitControlButtons
    }

    @ViewBuilder
    private var splitControlButtons: some View {
        if isSplit {
            PaneFloatingIconButton(
                systemName: "arrow.left.arrow.right",
                iconSize: 11.5,
                help: "切换左右分屏"
            ) {
                var tx = Transaction()
                tx.disablesAnimations = true
                tx.animation = nil
                withTransaction(tx) { workspace.swapPanes() }
            }
            PaneFloatingIconButton(
                systemName: "xmark",
                iconSize: 11,
                help: "关闭此分屏"
            ) {
                var tx = Transaction()
                tx.disablesAnimations = true
                tx.animation = nil
                withTransaction(tx) { workspace.closeSplit(side: side) }
            }
        }
    }

    private func geminiButton(latest: ObservedTask,
                              root: ObservedTask,
                              threadID: String,
                              turns: [ObservedTask],
                              originTitle: String,
                              embedded: Bool) -> some View {
        Button {
            GeminiDesktopBridge.handoff(rootTitle: root.titleText,
                                        latestTurn: latest,
                                        threadIdentity: threadID,
                                        turnCount: turns.count,
                                        turns: turns)
            handoffFlash = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                handoffFlash = false
            }
        } label: {
            let size: CGFloat = embedded ? 26 : 32
            let baseLabel = Image(systemName: handoffFlash ? "checkmark" : "sparkles")
                .font(.system(size: embedded ? 11.5 : 12.5, weight: .medium))
                .foregroundStyle(handoffFlash ? DS.Palette.success : DS.Palette.accent)
                .shadow(color: (handoffFlash ? DS.Palette.success : DS.Palette.accent).opacity(0.4), radius: 4, y: 0)
                .frame(width: size, height: size)
                .background(
                    Circle().fill(
                        (handoffFlash ? DS.Palette.success : DS.Palette.accent)
                            .opacity(geminiHovering ? 0.22 : 0.14)
                    )
                )
                .contentShape(Circle())

            if embedded {
                baseLabel
            } else {
                baseLabel
                    .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .onHover { geminiHovering = $0 }
        .help("自动回推已就绪 · 源头：\(originTitle)（点击可手动回推）")
        .accessibilityLabel("自动回推已就绪")
    }

    // MARK: Content

    private var siblingWebPreviewPaneID: UUID? {
        guard isSplit else { return nil }
        let sibling = (side == .left) ? workspace.activeTab.right : workspace.activeTab.left
        guard let sibling, sibling.target.isWebPreview else { return nil }
        return sibling.id
    }

    @ViewBuilder
    private var content: some View {
        if pane.target.isNewChat {
            let previewPaneID = siblingWebPreviewPaneID
            NewPaneChatView(
                store: store,
                workspace: workspace,
                siblingWebPreviewPaneID: previewPaneID,
                onCreated: { ref in
                    if let previewPaneID {
                        webPreview.bindTask(ref, to: previewPaneID)
                    }
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        workspace.openCreatedTask(ref, side: side, store: store)
                    }
                }
            )
            .saturation(isDimmed ? 0.35 : 1.0)
            .opacity(isDimmed ? 0.50 : 1.0)
        } else if pane.target.isFlywheel {
            FlywheelDashboardView(store: store, workspace: workspace)
                .saturation(isDimmed ? 0.35 : 1.0)
                .opacity(isDimmed ? 0.50 : 1.0)
        } else if pane.target.isMemory {
            MemoryView(store: store, workspace: workspace)
                .saturation(isDimmed ? 0.35 : 1.0)
                .opacity(isDimmed ? 0.50 : 1.0)
        } else if pane.target.isCruise {
            CruiseView(store: store, workspace: workspace)
                .saturation(isDimmed ? 0.35 : 1.0)
                .opacity(isDimmed ? 0.50 : 1.0)
        } else if pane.target.isArchives {
            ArchivedPaneView(store: store)
                .saturation(isDimmed ? 0.35 : 1.0)
                .opacity(isDimmed ? 0.50 : 1.0)
        } else if pane.target.isWebPreview {
            let siblingHasComposer: Bool = {
                guard isSplit else { return false }
                let sibling = (side == .left) ? workspace.activeTab.right : workspace.activeTab.left
                guard let siblingTarget = sibling?.target else { return false }
                return siblingTarget.isNewChat || siblingTarget.taskRef != nil
            }()
            WebPreviewView(
                store: store,
                workspace: workspace,
                paneID: pane.id,
                side: side,
                isSplit: isSplit,
                siblingHasComposer: siblingHasComposer,
                onFocusPane: { focusWithoutAnimation() }
            )
        } else if let section = pane.target.settingsSection {
            InlineSettingsPaneView(store: store, workspace: workspace, section: section)
                .saturation(isDimmed ? 0.35 : 1.0)
                .opacity(isDimmed ? 0.50 : 1.0)
        } else if let latest = resolvedTask {
            conversation(latest)
        } else {
            pendingContent
                .opacity(isDimmed ? 0.50 : 1.0)
        }
    }

    private func conversation(_ latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        let threadID = store.threadIdentity(for: latest)
        let threadJobs: [ManagedJob] = {
            var byRef: [String: ManagedJob] = [:]
            var order: [String] = []
            for turn in turns {
                for job in turn.jobs {
                    if byRef[job.jobRef] == nil {
                        order.append(job.jobRef)
                    }
                    byRef[job.jobRef] = job
                }
            }
            return order.compactMap { byRef[$0] }
        }()

        let visiblePanelJobs = threadJobs.filter(\.shouldDisplayInPanel)
        let hasRuntimeBar = !visiblePanelJobs.isEmpty
        let hasStandaloneBlocker = latest.blocker != nil && !hasRuntimeBar
        let selectedExperimentRefBinding = Binding<String?>(
            get: { selectedExperimentRefByThread[threadID] },
            set: { newValue in
                if let newValue {
                    selectedExperimentRefByThread[threadID] = newValue
                } else {
                    selectedExperimentRefByThread.removeValue(forKey: threadID)
                }
            }
        )
        let cancelJobAction: @MainActor (ManagedJob) async -> String? = { job in
            let target = dispatch.targetForTask(latest)
            let message = await ManagedJobCancellation.cancel(job, on: target)
            await store.refresh()
            return message
        }
        let annotateVerdictAction: @MainActor (ManagedJob, String) async -> String? = { job, verdict in
            let target = dispatch.targetForTask(latest)
            let message = await ManagedJobVerdictAnnotation.annotate(job, verdict: verdict, on: target)
            await store.refresh()
            return message
        }

        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                if let blocker = latest.blocker {
                    if hasRuntimeBar {
                        BlockerPanelView(task: latest, status: latest.monitorStatus, blocker: blocker)
                            .saturation(isDimmed ? 0.35 : 1.0)
                            .opacity(isDimmed ? 0.50 : 1.0)
                            .padding(.leading, 16)
                            .padding(.trailing, 14)
                            .padding(.top, 50)
                            .padding(.bottom, 4)
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            BlockerPanelView(task: latest, status: latest.monitorStatus, blocker: blocker)
                                .saturation(isDimmed ? 0.35 : 1.0)
                                .opacity(isDimmed ? 0.50 : 1.0)
                                .frame(maxWidth: .infinity)

                            topControlCluster(latest: latest)
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 14)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                    }
                }

                if let id = latest.observationId {
                    ObservationActivityView(observationID: id, service: store.observationService)
                        .id(store.activitySource + id)
                } else {
                    ActivityView(
                        turns: turns,
                        threadIdentity: threadID,
                        service: store.activityService,
                        turnMetaRevision: turnMetaStore.revision,
                        pendingFollowUp: turnMetaStore.pendingFollowUp,
                        onAnswerQuestion: { task, input in
                            let target = ConversationTurnStore.shared.resolveTarget(for: task)
                            _ = try await DispatchClient.sendInput(target: target, taskRef: task.taskRef, input: input)
                            store.wakePolling()
                            await store.refresh()
                        },
                        onSendFollowUp: { turn, answer in
                            if let ref = await dispatch.submitFollowUpReference(
                                task: turn,
                                threadIdentity: threadID,
                                prompt: answer,
                                monitor: store
                            ) {
                                workspace.openCreatedTask(ref, side: side, store: store)
                            }
                        },
                        onRetryTurn: { turn in
                            Task {
                                if let ref = await dispatch.retryTurn(turn, threadIdentity: threadID, monitor: store) {
                                    workspace.openCreatedTask(ref, side: side, store: store)
                                }
                            }
                        },
                        jobs: threadJobs,
                        selectedExperimentRef: selectedExperimentRefBinding,
                        onCancelJob: cancelJobAction,
                        onAnnotateVerdict: annotateVerdictAction
                    )
                    .equatable()
                    .id(store.activitySource + "::" + threadID)
                }

                let previewPaneID = siblingWebPreviewPaneID
                PaneComposerView(
                    store: store,
                    targetTask: latest,
                    explicitWebTabID: previewPaneID,
                    entrySurface: previewPaneID.map { .designPreview(paneID: $0, isSplit: true) } ?? .standardConversation,
                    onTaskCreated: { ref in
                        if let previewPaneID {
                            webPreview.bindTask(ref, to: previewPaneID)
                        }
                        workspace.openCreatedTask(ref, side: side, store: store)
                    },
                    onFocus: { workspace.focus(side) }
                )
                .id(threadID)
            }

            if hasRuntimeBar {
                let turnPrompts = turns.compactMap { turnMetaStore.prompt(for: $0.taskRef) }
                let runtimeTaskTitle = ManagedJobsPanelView<EmptyView>.compactRuntimeTitle(
                    prompts: turnPrompts,
                    fallbackTitle: turns.first?.title ?? latest.title
                )
                GlassEffectContainer(spacing: 8) {
                    ManagedJobsPanelView(
                        jobs: threadJobs,
                        turns: turns,
                        taskTitle: runtimeTaskTitle,
                        maxExpandedHeight: ManagedJobsPanelView<EmptyView>.clampedExpandedHeight(forPaneHeight: paneHeight),
                        onCancel: cancelJobAction,
                        onAnnotateVerdict: annotateVerdictAction,
                        compactTelemetryOnly: true
                    ) {
                        integratedTrailingControls(latest: latest)
                    }
                }
                .saturation(isDimmed ? 0.55 : 1.0)
                .opacity(isDimmed ? 0.78 : 1.0)
                .padding(.top, 10)
                .padding(.horizontal, 14)
                .zIndex(10)
            } else if !hasStandaloneBlocker {
                topControlCluster(latest: latest)
                    .padding(.top, 10)
                    .padding(.trailing, 14)
            }
        }
    }

    @ViewBuilder
    private var pendingContent: some View {
        if let ref = pane.target.taskRef,
           let prompt = turnMetaStore.prompt(for: ref) {
            let providerID = dispatch.selectedCLI.lowercased()
            let providerName = CLIProviderOption.displayName(for: providerID)
            let sentAt = turnMetaStore.entries[ref]?.createdAt.flatMap(TimestampParser.date(from:)) ?? Date()
            VStack(spacing: 0) {
                LaunchingConversationStreamView(
                    prompt: prompt,
                    sentAt: sentAt,
                    providerDisplayName: providerName
                )
                LaunchingBottomComposerPill(
                    dispatch: dispatch,
                    providerID: providerID,
                    providerDisplayName: providerName
                )
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("任务已提交，等待 Observer 返回该会话…")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                Button("刷新") {
                    Task { await store.refresh() }
                }
                .buttonStyle(.plain)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.accent)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func copyToPasteboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

// MARK: - New chat pane

private struct NewChatLaunchState: Equatable {
    let prompt: String
    let sentAt: Date
    let providerID: String
    let providerDisplayName: String
}

private struct NewPaneChatView: View {
    @ObservedObject var store: MonitorStore
    let workspace: WorkspaceStore
    var siblingWebPreviewPaneID: UUID? = nil
    @EnvironmentObject private var dispatch: DispatchStore
    @EnvironmentObject private var webPreview: WebPreviewStore
    let onCreated: (String) -> Void

    @Namespace private var launchNS
    @State private var launching: NewChatLaunchState? = nil
    @State private var restoredDraft: ComposerDraftRestore? = nil

    var body: some View {
        VStack(spacing: 0) {
            if let launch = launching {
                LaunchingConversationStreamView(
                    prompt: launch.prompt,
                    sentAt: launch.sentAt,
                    providerDisplayName: launch.providerDisplayName
                )
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 44)),
                        removal: .opacity
                    )
                )

                LaunchingBottomComposerPill(
                    dispatch: dispatch,
                    providerID: launch.providerID,
                    providerDisplayName: launch.providerDisplayName
                )
                .matchedGeometryEffect(id: "new-chat-composer", in: launchNS)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
            } else {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)

                    VStack(spacing: 24) {
                        VStack(spacing: 6) {
                            Text("Loop")
                                .interfaceFont(size: 20, weight: .semibold)
                                .foregroundStyle(DS.Palette.textPrimary)
                            Text("Round and round.")
                                .font(DS.Font.meta)
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))

                        TaskComposerCard(
                            store: store,
                            mode: .newTask,
                            onTaskCreated: onCreated,
                            onSubmitNewTask: { prompt, attachments in
                                beginInPlaceLaunch(
                                    PreparedNewTaskSubmission(
                                        finalPrompt: prompt,
                                        finalAttachments: attachments,
                                        rawDraftText: WebPreviewPromptFormatter.cleanUserPrompt(from: prompt),
                                        rawDraftAttachments: attachments,
                                        submittedBinding: dispatch.currentNewTaskSubmissionBinding(),
                                        webTabID: siblingWebPreviewPaneID,
                                        consumedPinIDs: [],
                                        consumedConsoleErrorIDs: []
                                    )
                                )
                            },
                            onSubmitPreparedNewTask: { prepared in
                                beginInPlaceLaunch(prepared)
                            },
                            restoredDraft: restoredDraft,
                            entrySurface: siblingWebPreviewPaneID.map { .designPreview(paneID: $0, isSplit: true) } ?? .standardConversation
                        )
                        .matchedGeometryEffect(id: "new-chat-composer", in: launchNS)
                        .frame(maxWidth: 580)
                    }
                    .frame(maxWidth: 580)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity)

                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await dispatch.probeSelectedTargetIfNeeded()
        }
    }

    private func beginInPlaceLaunch(_ prepared: PreparedNewTaskSubmission) {
        let trimmedPrompt = prepared.finalPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = WebPreviewPromptFormatter.cleanUserPrompt(from: trimmedPrompt)
        let basePrompt = cleanText.isEmpty ? "请查看并处理以下附件：" : cleanText
        let displayPrompt = ComposerAttachment.composeDisplayPrompt(
            text: basePrompt,
            attachments: prepared.finalAttachments
        )
        let providerID = dispatch.selectedCLI.lowercased()
        let providerName = CLIProviderOption.displayName(for: providerID)
        let startedAt = Date()
        let submittedBinding = prepared.submittedBinding

        restoredDraft = nil
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            launching = NewChatLaunchState(
                prompt: displayPrompt,
                sentAt: startedAt,
                providerID: providerID,
                providerDisplayName: providerName
            )
        }

        Task {
            let created = await dispatch.submitNewTaskReference(
                prompt: prepared.finalPrompt,
                attachments: prepared.finalAttachments,
                binding: submittedBinding,
                monitor: store
            )
            if let created {
                if let webTabID = prepared.webTabID, prepared.hasWebContext {
                    webPreview.consumeSubmittedContext(
                        for: webTabID,
                        consumedPinIDs: prepared.consumedPinIDs,
                        consumedConsoleErrorIDs: prepared.consumedConsoleErrorIDs
                    )
                }
                dispatch.resetNewTaskSubmissionBinding(matching: submittedBinding)
                let elapsed = Date().timeIntervalSince(startedAt)
                let remaining = max(0, 0.30 - elapsed)
                if remaining > 0.01 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                onCreated(created)
            } else {
                dispatch.restoreNewTaskSubmissionBindingIfUnchangedOrDefault(submittedBinding)
                restoredDraft = ComposerDraftRestore(
                    text: prepared.rawDraftText,
                    attachments: prepared.rawDraftAttachments,
                    capsuleID: submittedBinding.capsuleID,
                    workspace: submittedBinding.workspace,
                    readOnly: submittedBinding.readOnly
                )
                withAnimation(.spring(response: 0.32, dampingFraction: 0.90)) {
                    launching = nil
                }
            }
        }
    }
}

/// Matches `ActivityView`'s exact top-left reading column geometry so the handoff from
/// `+ Loop` in-place launch to the live conversation stream is pixel-seamless.
private struct LaunchingConversationStreamView: View {
    let prompt: String
    let sentAt: Date
    let providerDisplayName: String

    var body: some View {
        GeometryReader { viewport in
            let paneWidth = max(220, viewport.size.width)
            let horizontalPadding: CGFloat = paneWidth < 640 ? 20 : 32
            let contentWidth = max(
                160,
                min(ActivityMarkdownView.readingWidth, floor(paneWidth - horizontalPadding * 2))
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    UserMessageBubbleView(
                        text: prompt,
                        date: sentAt,
                        maxContainerWidth: contentWidth
                    )
                    .frame(width: contentWidth, alignment: .leading)

                    HStack(spacing: 7) {
                        BrailleSpinnerView()
                        Text("Waiting for \(providerDisplayName)...")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 2)
                    .padding(.top, 2)
                    .frame(width: contentWidth, alignment: .leading)
                }
                .frame(width: contentWidth, alignment: .leading)
                .padding(.horizontal, horizontalPadding)
                .padding(.top, 44)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Pure SwiftUI mirror of `PaneComposerView`'s bottom pill so the spring glide from
/// centered `+ Loop` card to bottom task composer stays locked at 120fps.
private struct LaunchingBottomComposerPill: View {
    @ObservedObject var dispatch: DispatchStore
    let providerID: String
    let providerDisplayName: String

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            ComposerAttachButton(compact: true) {}
                .disabled(true)
                .opacity(0.65)

            Text("回复 \(providerDisplayName)…")
                .font(.system(size: 13.5))
                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                .padding(.leading, 7)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)

            ModelEffortSelectorButton(
                dispatch: dispatch,
                fixedProvider: providerID,
                compact: true
            )
            .disabled(true)

            ZStack {
                Circle()
                    .fill(DS.Palette.surface)
                    .frame(width: 26, height: 26)
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(DS.Palette.surfaceSecondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1)
        )
    }
}

// MARK: - Archived conversations pane

private struct ArchivedPaneView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        let archives = Array(store.currentArchives.reversed())

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "archivebox")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                Text("Archived")
                    .interfaceFont(size: 16, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("\(archives.count)")
                    .font(DS.Font.meta)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 12)

            if archives.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text("暂无已归档会话")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(archives) { entry in
                            ArchivedListRow(
                                entry: entry,
                                restore: { store.restoreLocalArchive(entry.id) },
                                delete: { store.deleteLocalArchive(entry.id) }
                            )
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ArchivedListRow: View {
    let entry: LocalArchiveEntry
    let restore: () -> Void
    let delete: () -> Void
    @State private var hovering = false
    @State private var restoreHovering = false
    @State private var deleteHovering = false

    var body: some View {
        HStack(spacing: 12) {
            Text(entry.title)
                .interfaceFont(size: 13)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Button(action: restore) {
                    Image(systemName: "arrow.uturn.backward")
                        .interfaceFont(size: 12)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .foregroundStyle(restoreHovering ? DS.Palette.accent : DS.Palette.textSecondary)
                .onHover { restoreHovering = $0 }
                .help("恢复到会话列表")
                .accessibilityLabel("恢复 \(entry.title)")

                Button(action: delete) {
                    Image(systemName: "trash")
                        .interfaceFont(size: 12)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .foregroundStyle(deleteHovering ? DS.Palette.error : DS.Palette.textTertiary)
                .onHover { deleteHovering = $0 }
                .help("删除归档记录")
                .accessibilityLabel("删除 \(entry.title)")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(hovering ? DS.Palette.hover : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(entry.title)
    }
}

private struct PaneFloatingIconButton: View {
    let systemName: String
    var iconSize: CGFloat = 12
    var active: Bool = false
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(active || hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(active ? 0.12 : (hovering ? 0.08 : 0)))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}


