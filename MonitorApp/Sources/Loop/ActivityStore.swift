import Foundation

@MainActor
final class ActivitySyncStatus: ObservableObject {
    @Published var lastFetch: Date?
}

@MainActor
final class ActivityStore: ObservableObject {
    /// Rendering window. A ten-hour session can hold thousands of events; only
    /// the latest page is shown, and live appends keep this many rows. Older
    /// feedback is fetched on demand and expands the window up to
    /// `maximumVisibleWindow`.
    static let liveWindowLimit = 600
    static let maximumVisibleWindow = 1000
    static let maximumRetainedMessages = 1000
    static let maximumRetainedBytes = 16 * 1024 * 1024
    static let olderLoadBatchTarget = 600
    static let maxOlderPagesPerClick = 16

    private struct CachedSnapshot {
        weak var service: AnyObject?
        let retained: [ActivityMessage]
        let cursor: String?
        let olderCursor: String?
    }

    private static var snapshotCache: [String: CachedSnapshot] = [:]
    private static var snapshotCacheOrder: [String] = []
    private static let maxCachedSnapshots = 64

    /// Visible transcript slice. This is what SwiftUI renders, so it is bounded
    /// independently of how much text the store keeps for budget accounting.
    @Published private(set) var messages: [ActivityMessage] = []
    @Published private(set) var notice: String?
    let syncStatus = ActivitySyncStatus()
    @Published private(set) var olderCursor: String?
    @Published private(set) var loading = false
    @Published private(set) var reachedLimit = false
    @Published private(set) var hasCompletedInitialLoad = false
    private(set) var cursor: String?
    private let taskRef: String
    private let executionRef: String
    private let service: (any ActivityServing)?
    private let cacheKey: String?
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var terminal: Bool
    private var terminalPollsRemaining: Int
    private var terminalTailIncomplete = false
    private var lastRefreshSucceeded = false
    private var generation = 0
    private var requestInFlight = false
    private var sseCooldownUntil: Date = .distantPast
    /// Merged, revision-deduplicated messages. Never published directly: the
    /// transcript only observes `messages`.
    private var retained: [ActivityMessage] = []
    private var visibleLimit = ActivityStore.liveWindowLimit

    private static func referenceIdentity(for service: (any ActivityServing)?) -> AnyObject? {
        guard let service, Swift.type(of: service) is AnyObject.Type else {
            return nil
        }
        return service as AnyObject
    }

    private static func liveCachedSnapshot(forKey key: String, service: AnyObject) -> CachedSnapshot? {
        guard let cached = snapshotCache[key] else { return nil }
        guard cached.service === service else {
            snapshotCache.removeValue(forKey: key)
            snapshotCacheOrder.removeAll { $0 == key }
            return nil
        }
        return cached
    }

    /// Returns cached retained messages for a turn when already loaded by `ActivityView`.
    static func cachedMessages(
        taskRef: String,
        executionRef: String?,
        service: (any ActivityServing)?
    ) -> [ActivityMessage] {
        guard let serviceObj = referenceIdentity(for: service),
              let exec = executionRef?.trimmingCharacters(in: .whitespacesAndNewlines),
              !exec.isEmpty else {
            return []
        }
        let key = "\(ObjectIdentifier(serviceObj))::\(taskRef)::\(exec)"
        return liveCachedSnapshot(forKey: key, service: serviceObj)?.retained ?? []
    }

    init(taskRef: String, executionRef: String, service: (any ActivityServing)?, terminal: Bool = false,
         sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.service = service
        self.sleep = sleep
        self.terminal = terminal
        terminalPollsRemaining = terminal ? 3 : 0

        if let serviceObj = Self.referenceIdentity(for: service), !executionRef.isEmpty {
            let key = "\(ObjectIdentifier(serviceObj))::\(taskRef)::\(executionRef)"
            self.cacheKey = key
            if let cached = Self.liveCachedSnapshot(forKey: key, service: serviceObj) {
                self.retained = cached.retained
                self.messages = Self.visibleWindow(from: cached.retained, limit: visibleLimit, terminal: terminal)
                self.cursor = cached.cursor
                self.olderCursor = cached.olderCursor
                self.hasCompletedInitialLoad = true
            }
        } else {
            self.cacheKey = nil
            if executionRef.isEmpty || service == nil {
                self.hasCompletedInitialLoad = true
            }
        }
    }

    func updateTerminal(_ value: Bool) {
        guard terminal != value else { return }
        terminal = value
        terminalPollsRemaining = value ? 3 : 0
        terminalTailIncomplete = false
        if !value, notice == "Final activity is still being indexed; retrying in the background." {
            notice = nil
        }
        if value && !retained.isEmpty {
            let pruned = Self.pruneSupersededExecutionMessages(retained, terminal: true)
            if pruned.count != retained.count {
                replaceRetained(pruned)
                persistSnapshotToCache()
            }
        }
    }

    private static func pruneSupersededExecutionMessages(
        _ ordered: [ActivityMessage],
        terminal: Bool
    ) -> [ActivityMessage] {
        let hasResult = ordered.contains { $0.kind.lowercased() == "result" }
        if terminal || hasResult {
            return ordered.filter { !ChatTranscriptBuilder.isEphemeralExecutionMessage($0, includePlan: true) }
        }
        guard let maxProseOrdinal = ordered
            .filter({ ChatTranscriptBuilder.isAssistantProseMessage($0) })
            .map(\.ordinal)
            .max() else {
            return ordered
        }
        return ordered.filter { item in
            if item.ordinal < maxProseOrdinal,
               ChatTranscriptBuilder.isEphemeralExecutionMessage(item, includePlan: false) {
                return false
            }
            return true
        }
    }

    func run() async {
        generation += 1
        let runGeneration = generation
        var needsInitialRefresh = true
        while !Task.isCancelled && runGeneration == generation {
            if needsInitialRefresh || terminal || executionRef.isEmpty || Date() < sseCooldownUntil {
                await refresh()
                needsInitialRefresh = false
                guard runGeneration == generation else { return }
                if terminal && hasTerminalMessage { return }
                if terminal && lastRefreshSucceeded && terminalPollsRemaining > 0 {
                    terminalPollsRemaining -= 1
                    if terminalPollsRemaining == 0 {
                        terminalTailIncomplete = true
                        notice = "Final activity is still being indexed; retrying in the background."
                    }
                }
            }
            if !terminal && !hasTerminalMessage && !executionRef.isEmpty && Date() >= sseCooldownUntil,
               let stream = await service?.activityStream(taskRef, execution: executionRef, after: cursor) {
                do {
                    for try await page in stream {
                        guard !Task.isCancelled && runGeneration == generation else { return }
                        try accept(page, older: false, initial: cursor == nil && retained.isEmpty)
                        lastRefreshSucceeded = page.availability == "AVAILABLE"
                        if terminal && hasTerminalMessage { return }
                    }
                    guard !Task.isCancelled && runGeneration == generation else { return }
                    if terminal && hasTerminalMessage { return }
                    do { try await sleep(150_000_000) } catch { return }
                    continue
                } catch {
                    guard !Task.isCancelled && runGeneration == generation else { return }
                    if case MonitorError.server(409) = error {
                        resetWindow(); cursor = nil; olderCursor = nil
                        notice = "Activity changed. Reloading the current execution…"
                        needsInitialRefresh = true
                        continue
                    }
                    // Silently fall back to HTTP polling during transient SSE errors or older servers.
                    sseCooldownUntil = Date().addingTimeInterval(5)
                    needsInitialRefresh = true
                }
            }
            do {
                let delay: UInt64 = terminal ?
                    (terminalTailIncomplete ? 10_000_000_000 : 600_000_000) :
                    (notice == nil ? 750_000_000 : 10_000_000_000)
                try await sleep(delay)
            }
            catch { return }
            needsInitialRefresh = true
        }
    }

    func stop() { generation += 1 }

    var canLoadEarlier: Bool {
        guard !reachedLimit else { return false }
        if olderCursor != nil && service != nil { return true }
        return messages.count < retained.count && visibleLimit < Self.maximumVisibleWindow
    }

    func refresh(older: Bool = false) async {
        guard !requestInFlight else { return }
        guard !older || !reachedLimit else { return }
        if older && olderCursor == nil {
            if messages.count < retained.count && visibleLimit < Self.maximumVisibleWindow {
                visibleLimit = min(Self.maximumVisibleWindow, retained.count)
                replaceRetained(retained)
            }
            return
        }
        guard !executionRef.isEmpty else {
            hasCompletedInitialLoad = true
            notice = "No exact execution is available for this task."
            return
        }
        guard let service else {
            hasCompletedInitialLoad = true
            notice = "Execution feedback is unavailable for this source."
            return
        }
        guard !older || olderCursor != nil else { return }
        let token = generation
        let wasInitial = cursor == nil && retained.isEmpty
        lastRefreshSucceeded = false
        requestInFlight = true
        // Background delta polls should not invalidate the transcript twice per request.
        let showLoading = wasInitial || older
        if showLoading { loading = true }
        defer {
            requestInFlight = false
            if showLoading { loading = false }
            if !hasCompletedInitialLoad { hasCompletedInitialLoad = true }
        }
        do {
            if older {
                var pagesLoaded = 0
                let startCount = retained.count
                while let beforeCursor = olderCursor,
                      !reachedLimit,
                      pagesLoaded < Self.maxOlderPagesPerClick,
                      (retained.count - startCount) < Self.olderLoadBatchTarget {
                    let previousCursor = beforeCursor
                    let page = try await service.activity(
                        taskRef, execution: executionRef, after: nil, before: beforeCursor
                    )
                    guard !Task.isCancelled, token == generation else { return }
                    try accept(page, older: true, initial: false)
                    lastRefreshSucceeded = page.availability == "AVAILABLE"
                    pagesLoaded += 1
                    if page.items.isEmpty || olderCursor == previousCursor {
                        if olderCursor == previousCursor { olderCursor = nil }
                        break
                    }
                }
                if !reachedLimit, visibleLimit < min(Self.maximumVisibleWindow, retained.count) {
                    visibleLimit = min(Self.maximumVisibleWindow, retained.count)
                    replaceRetained(retained)
                }
            } else {
                let page = try await service.activity(
                    taskRef, execution: executionRef, after: cursor, before: nil
                )
                guard !Task.isCancelled, token == generation else { return }
                try accept(page, older: false, initial: wasInitial)
                lastRefreshSucceeded = page.availability == "AVAILABLE"
            }
        } catch {
            guard !Task.isCancelled, token == generation else { return }
            if case MonitorError.server(409) = error {
                // Do not leave old messages visible after an identity/source reset.
                resetWindow(); cursor = nil; olderCursor = nil
                notice = "Activity changed. Reloading the current execution…"
            } else if case MonitorError.server(404) = error {
                notice = "Activity is unavailable on this Observer version."
            } else if case MonitorError.server(401) = error {
                notice = "Observer authorization is required."
            } else {
                notice = "Updates interrupted. Showing the last received activity."
            }
        }
    }

    func accept(_ page: ActivityPage, older: Bool = false, initial: Bool = false) throws {
        guard page.schemaVersion == "1", page.taskRef == taskRef, page.executionRef == executionRef,
              page.source == "CODEX_NATIVE_HISTORY" else { throw MonitorError.incompatibleSchema }
        guard page.availability == "AVAILABLE" else {
            resetWindow(); cursor = nil; olderCursor = nil
            if !hasCompletedInitialLoad { hasCompletedInitialLoad = true }
            notice = Self.unavailableText(page.reason)
            return
        }
        if !page.items.isEmpty {
            var merged = Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0) })
            for item in page.items where item.revision >= (merged[item.id]?.revision ?? -1) {
                merged[item.id] = item
            }
            let rawOrdered = merged.values.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
            let ordered = Self.pruneSupersededExecutionMessages(rawOrdered, terminal: terminal)
            let overMessageLimit = ordered.count > Self.maximumRetainedMessages
            let byteCount = ordered.reduce(into: 0) { $0 += $1.text.utf8.count }
            let overByteLimit = byteCount > Self.maximumRetainedBytes
            guard !overMessageLimit, !overByteLimit else {
                reachedLimit = true
                if olderCursor != nil { olderCursor = nil }
                if !hasCompletedInitialLoad { hasCompletedInitialLoad = true }
                notice = overMessageLimit
                    ? "1,000 messages loaded. Earlier feedback is capped; live final results remain available."
                    : "Activity reached its 16 MB display limit. Earlier feedback is capped; live final results remain available."
                let results = ordered.filter { $0.kind.lowercased() == "result" }
                if !results.isEmpty {
                    visibleLimit = Self.liveWindowLimit
                    replaceRetained(results)
                }
                return
            }
            // An explicit "Load earlier" expands the window; live appends never
            // grow it beyond the bounded maximum.
            if older {
                visibleLimit = min(Self.maximumVisibleWindow,
                                   max(visibleLimit, ordered.count))
            }
            replaceRetained(ordered)
        }
        if !older { cursor = page.nextCursor }
        if (older || initial) && olderCursor != page.olderCursor { olderCursor = page.olderCursor }
        // `@Published` notifies on every assignment, even to an equal value. An
        // empty background delta must leave the transcript untouched, so only
        // publish the initial-load transition once.
        if !hasCompletedInitialLoad { hasCompletedInitialLoad = true }
        persistSnapshotToCache()
        if hasTerminalMessage {
            terminalTailIncomplete = false
            if notice != nil { notice = nil }
        } else if !terminalTailIncomplete, notice != nil {
            notice = nil
        }
        syncStatus.lastFetch = TimestampParser.date(from: page.observedAt) ?? Date()
    }

    private func persistSnapshotToCache() {
        guard let key = cacheKey,
              let serviceObj = Self.referenceIdentity(for: service),
              !retained.isEmpty else { return }
        let deadKeys = Self.snapshotCache.compactMap { entryKey, snapshot in
            snapshot.service == nil ? entryKey : nil
        }
        if !deadKeys.isEmpty {
            let deadSet = Set(deadKeys)
            for deadKey in deadKeys {
                Self.snapshotCache.removeValue(forKey: deadKey)
            }
            Self.snapshotCacheOrder.removeAll { deadSet.contains($0) }
        }
        if Self.snapshotCache[key] == nil {
            Self.snapshotCacheOrder.append(key)
            if Self.snapshotCacheOrder.count > Self.maxCachedSnapshots {
                let evicted = Self.snapshotCacheOrder.removeFirst()
                Self.snapshotCache.removeValue(forKey: evicted)
            }
        }
        Self.snapshotCache[key] = CachedSnapshot(
            service: serviceObj,
            retained: retained,
            cursor: cursor,
            olderCursor: olderCursor
        )
    }

    private static func visibleWindow(
        from ordered: [ActivityMessage],
        limit: Int,
        terminal: Bool
    ) -> [ActivityMessage] {
        var visible = Array(ordered.suffix(limit))
        if !terminal,
           !ordered.contains(where: { $0.kind.lowercased() == "result" }),
           ordered.count > visible.count,
           !visible.contains(where: ChatTranscriptBuilder.isPlanMessage),
           let latestPlan = ordered.last(where: ChatTranscriptBuilder.isPlanMessage) {
            if visible.count >= limit, limit > 1 {
                visible.removeFirst()
            }
            visible.insert(latestPlan, at: 0)
        }
        return visible
    }

    /// Publishes only the visible tail. Equality is checked against the last
    /// published slice, so an unchanged delta poll never invalidates SwiftUI.
    private func replaceRetained(_ values: [ActivityMessage]) {
        let ordered = values.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        retained = ordered
        let visible = Self.visibleWindow(from: ordered, limit: visibleLimit, terminal: terminal)
        if visible != messages { messages = visible }
    }

    private func resetWindow() {
        visibleLimit = Self.liveWindowLimit
        replaceRetained([])
        if let key = cacheKey {
            Self.snapshotCache.removeValue(forKey: key)
            Self.snapshotCacheOrder.removeAll { $0 == key }
        }
    }

    private var hasTerminalMessage: Bool {
        retained.contains { item in
            if item.kind.lowercased() == "result" { return true }
            if item.itemType == "result" || item.itemType == "error" { return true }
            switch item.eventKind {
            case "provider.result",
                 "provider.error",
                 "provider.interrupted",
                 "provider.stalled",
                 "provider.tmux.unavailable":
                return true
            default:
                return false
            }
        }
    }

    private static func unavailableText(_ reason: String?) -> String {
        switch reason {
        case "EXACT_TURN_UNAVAILABLE": return "No provider turn is linked to this execution yet."
        case "NATIVE_HISTORY_MODE_UNSUPPORTED": return "This task uses a history format that Activity does not yet support."
        case "NATIVE_HOST_UNAVAILABLE": return "Execution feedback is unavailable on this host."
        case "PROVIDER_UNSUPPORTED": return "Execution feedback is unavailable for this provider."
        case "NATIVE_TURN_UNAVAILABLE": return "Waiting for this execution’s feedback to appear in the native history."
        default: return "Execution feedback is currently unavailable. Tool activity and results are shown when available."
        }
    }
}
