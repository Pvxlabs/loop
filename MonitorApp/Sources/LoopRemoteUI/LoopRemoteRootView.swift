import LoopCore
import SwiftUI

/// Root navigation shell for `LoopRemote` (iOS).
public struct LoopRemoteRootView: View {
    @Bindable var store: RemoteHubStore
    @State private var showComposer = false
    @State private var showPairing = false

    public init(store: RemoteHubStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                LoopPalette.canvas.ignoresSafeArea()

                if !store.isPaired {
                    unpairedPlaceholder
                } else {
                    taskListContent
                }
            }
            .navigationTitle("Loop")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    pairingToolbarButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    composeToolbarButton
                }
                #else
                ToolbarItem(placement: .navigation) {
                    pairingToolbarButton
                }
                ToolbarItem(placement: .primaryAction) {
                    composeToolbarButton
                }
                #endif
            }
            .sheet(isPresented: $showComposer) {
                RemoteComposerSheet(store: store)
            }
            .sheet(isPresented: $showPairing) {
                RemotePairingSheet(store: store)
            }
            .task {
                if store.isPaired {
                    store.startPolling()
                }
            }
        }
    }

    private var pairingToolbarButton: some View {
        Button {
            showPairing = true
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(connectionDotColor)
                    .frame(width: 8, height: 8)
                Text(connectionBadgeText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(LoopPalette.textSecondary)
            }
        }
    }

    private var composeToolbarButton: some View {
        Button {
            showComposer = true
        } label: {
            Image(systemName: "plus")
                .fontWeight(.semibold)
        }
        .disabled(!store.isPaired)
    }

    private var connectionDotColor: Color {
        switch store.connectionState {
        case .connected: return LoopPalette.success
        case .connecting: return LoopPalette.stale
        case .degraded: return LoopPalette.error
        case .unpaired: return LoopPalette.unknown
        }
    }

    private var connectionBadgeText: String {
        switch store.connectionState {
        case .connected:
            if let snap = store.nodesSnapshot {
                return "\(snap.onlineCount)/\(snap.nodes.count) online"
            }
            return "Connected"
        case .connecting: return "Connecting"
        case .degraded: return "Offline"
        case .unpaired: return "Pair Hub"
        }
    }

    private var unpairedPlaceholder: some View {
        VStack(spacing: 16) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(LoopPalette.accent)
            Text("Connect to Loop Hub")
                .font(.headline)
                .foregroundStyle(LoopPalette.textPrimary)
            Button("Pair P620 Hub") {
                showPairing = true
            }
            .buttonStyle(.borderedProminent)
            .tint(LoopPalette.accent)
        }
        .padding(24)
    }

    private var taskListContent: some View {
        List {
            Section {
                nodeFilterBar
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if !store.attentionTasks.isEmpty {
                Section("Attention") {
                    ForEach(store.attentionTasks) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            RemoteTaskRow(task: task)
                        }
                        .listRowBackground(LoopPalette.surface)
                    }
                }
            }

            if !store.liveTasks.isEmpty {
                Section("Active") {
                    ForEach(store.liveTasks) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            RemoteTaskRow(task: task)
                        }
                        .listRowBackground(LoopPalette.surface)
                    }
                }
            }

            Section("Recent") {
                if store.completedTasks.isEmpty && store.liveTasks.isEmpty && store.attentionTasks.isEmpty {
                    Text("No tasks")
                        .font(.subheadline)
                        .foregroundStyle(LoopPalette.textTertiary)
                        .listRowBackground(LoopPalette.surface)
                } else {
                    ForEach(store.completedTasks.prefix(40)) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            RemoteTaskRow(task: task)
                        }
                        .listRowBackground(LoopPalette.surface)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable {
            await store.refreshNow()
        }
    }

    private var nodeFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                nodeChip(
                    id: "all",
                    label: "All",
                    online: (store.nodesSnapshot?.onlineCount ?? 0) > 0,
                    count: store.nodesSnapshot?.totalActiveCount ?? store.activeTasks.count
                )
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    nodeChip(
                        id: node.displayName,
                        label: node.displayName,
                        online: node.online,
                        count: node.activeCount
                    )
                }
            }
        }
    }

    private func nodeChip(id: String, label: String, online: Bool, count: Int) -> some View {
        let selected = store.selectedNode == id
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                store.selectedNode = id
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(online ? LoopPalette.success : LoopPalette.unknown)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption.weight(.medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(selected ? LoopPalette.accent : LoopPalette.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(selected ? LoopPalette.selection : LoopPalette.surface)
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? LoopPalette.accent.opacity(0.6) : LoopPalette.border, lineWidth: 1)
            )
            .foregroundStyle(selected ? LoopPalette.textPrimary : LoopPalette.textSecondary)
        }
        .buttonStyle(.plain)
    }
}

private struct RemoteTaskRow: View {
    let task: ObservedTask

    var body: some View {
        let status = task.remoteStatus
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: status.symbolName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(status.color)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(task.remoteDisplayTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LoopPalette.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Text(task.normalizedNodeID)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(LoopPalette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(LoopPalette.textSecondary)

                    Text(ProviderDisplay.name(for: task.routing.provider.identifier ?? task.routing.surface.identifier))
                        .font(.caption2)
                        .foregroundStyle(LoopPalette.textTertiary)

                    Spacer(minLength: 4)

                    Text(RelativeTime.ago(since: task.remoteUpdatedDate))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(status.needsAttention ? status.color : LoopPalette.textTertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
