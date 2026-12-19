import Foundation

/// High-signal notification categories shared across macOS `Loop` and iOS `LoopRemote`.
public enum LoopNotificationKind: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case waitingInput
    case taskFailed
    case taskCompleted
    case cruiseProposal

    public var id: String { rawValue }

    public var isHighPriority: Bool {
        self == .waitingInput || self == .taskFailed
    }

    public var badgeTitle: String {
        switch self {
        case .waitingInput: return "需要输入"
        case .taskFailed: return "任务失败"
        case .taskCompleted: return "任务完成"
        case .cruiseProposal: return "Cruise 新提案"
        }
    }

    public var symbolName: String {
        switch self {
        case .waitingInput: return "exclamationmark.bubble.fill"
        case .taskFailed: return "xmark.circle.fill"
        case .taskCompleted: return "checkmark.circle.fill"
        case .cruiseProposal: return "sparkles"
        }
    }
}

/// Persisted user notification preferences (shared wire/storage schema for macOS & iOS).
public struct LoopNotificationPreferences: Codable, Equatable, Sendable {
    public static let storageKey = "loop.notifications.preferences.v1"

    public var enabled: Bool
    public var waitingInput: Bool
    public var taskFailed: Bool
    public var taskCompleted: Bool
    public var cruiseProposal: Bool
    public var playSound: Bool
    /// When true on macOS, suppress banners while Loop is frontmost and already focused on the same task.
    public var onlyWhenInactive: Bool

    public init(
        enabled: Bool = true,
        waitingInput: Bool = true,
        taskFailed: Bool = true,
        taskCompleted: Bool = true,
        cruiseProposal: Bool = true,
        playSound: Bool = true,
        onlyWhenInactive: Bool = true
    ) {
        self.enabled = enabled
        self.waitingInput = waitingInput
        self.taskFailed = taskFailed
        self.taskCompleted = taskCompleted
        self.cruiseProposal = cruiseProposal
        self.playSound = playSound
        self.onlyWhenInactive = onlyWhenInactive
    }

    public static let `default` = LoopNotificationPreferences()

    public func allows(_ kind: LoopNotificationKind) -> Bool {
        guard enabled else { return false }
        switch kind {
        case .waitingInput: return waitingInput
        case .taskFailed: return taskFailed
        case .taskCompleted: return taskCompleted
        case .cruiseProposal: return cruiseProposal
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> LoopNotificationPreferences {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(LoopNotificationPreferences.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// Normalized notification payload produced by `LoopNotificationTracker`.
public struct LoopNotificationEvent: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: LoopNotificationKind
    public let title: String
    public let subtitle: String?
    public let body: String
    public let taskRef: String?
    public let proposalId: String?
    public let nodeLabel: String?
    public let createdAt: Date

    public init(
        id: String,
        kind: LoopNotificationKind,
        title: String,
        subtitle: String? = nil,
        body: String,
        taskRef: String? = nil,
        proposalId: String? = nil,
        nodeLabel: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.taskRef = taskRef
        self.proposalId = proposalId
        self.nodeLabel = nodeLabel
        self.createdAt = createdAt
    }

    public var isHighPriority: Bool { kind.isHighPriority }
}

/// Pure, deterministic state-transition detector for task and Cruise notifications.
///
/// Cold-start invariant: the first snapshot after launch or `reset()` primes the baseline
/// without emitting historical notifications. Subsequent snapshots emit deduplicated events
/// only when a task transitions into a notifiable state or a new pending Cruise proposal arrives.
public struct LoopNotificationTracker: Sendable {
    private var hasPrimedTasks = false
    private var hasPrimedCruise = false
    private var lastStatusByTaskRef: [String: RemoteTaskStatus] = [:]
    private var seenProposalIDs: Set<String> = []
    private var emittedKeys: Set<String> = []
    private var emittedKeyOrder: [String] = []
    private let maxEmittedKeys: Int

    public init(maxEmittedKeys: Int = 500) {
        self.maxEmittedKeys = max(64, maxEmittedKeys)
    }

    public mutating func reset() {
        hasPrimedTasks = false
        hasPrimedCruise = false
        lastStatusByTaskRef.removeAll()
        seenProposalIDs.removeAll()
        emittedKeys.removeAll()
        emittedKeyOrder.removeAll()
    }

    /// Evaluates a fresh snapshot of tasks and returns newly triggered notification events.
    public mutating func ingestTasks(
        _ tasks: [ObservedTask],
        preferences: LoopNotificationPreferences,
        titleResolver: ((ObservedTask) -> String)? = nil,
        now: Date = Date()
    ) -> [LoopNotificationEvent] {
        // Deduplicate by taskRef, preferring live or freshest snapshot.
        var byRef: [String: ObservedTask] = [:]
        for task in tasks {
            guard !task.taskRef.hasPrefix("tsk_pending_") else { continue }
            if let existing = byRef[task.taskRef] {
                if task.isRemoteLiveTurn && !existing.isRemoteLiveTurn {
                    byRef[task.taskRef] = task
                } else if task.isRemoteLiveTurn == existing.isRemoteLiveTurn,
                          (task.remoteUpdatedDate ?? .distantPast) > (existing.remoteUpdatedDate ?? .distantPast) {
                    byRef[task.taskRef] = task
                }
            } else {
                byRef[task.taskRef] = task
            }
        }

        if !hasPrimedTasks {
            for (ref, task) in byRef {
                lastStatusByTaskRef[ref] = task.remoteStatus
            }
            hasPrimedTasks = true
            return []
        }

        var emitted: [LoopNotificationEvent] = []

        for (ref, task) in byRef {
            let newStatus = task.remoteStatus
            let prevStatus = lastStatusByTaskRef[ref]
            lastStatusByTaskRef[ref] = newStatus

            guard prevStatus != newStatus else { continue }

            let kind: LoopNotificationKind?
            switch newStatus {
            case .waitingInput, .blocked:
                let wasWaiting = prevStatus == .waitingInput || prevStatus == .blocked
                kind = wasWaiting ? nil : .waitingInput
            case .failed:
                // Emit when transitioning from a live/non-failed state, or when a brand-new failed task appears after baseline.
                kind = (prevStatus != .failed) ? .taskFailed : nil
            case .completed:
                // Only notify completion when we actually observed the task in a live/waiting state prior to completion.
                if let prevStatus, prevStatus == .running || prevStatus == .waitingInput || prevStatus == .blocked {
                    kind = .taskCompleted
                } else {
                    kind = nil
                }
            case .running, .cancelled, .unknown:
                kind = nil
            }

            guard let kind, preferences.allows(kind) else { continue }
            let dedupKey = "task:\(ref):\(task.executionRef ?? ""):\(kind.rawValue)"
            guard recordEmittedKey(dedupKey) else { continue }

            let node = task.normalizedNodeID
            let nodeSuffix = (node.isEmpty || node == "unknown") ? "" : " · \(node)"
            let resolvedTitle = (titleResolver?(task) ?? task.remoteDisplayTitle)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = resolvedTitle.isEmpty ? task.taskRef : resolvedTitle

            let event = LoopNotificationEvent(
                id: dedupKey,
                kind: kind,
                title: "\(kind.badgeTitle)\(nodeSuffix)",
                subtitle: displayTitle,
                body: Self.taskBody(for: task, kind: kind),
                taskRef: task.taskRef,
                proposalId: nil,
                nodeLabel: node == "unknown" ? nil : node,
                createdAt: now
            )
            emitted.append(event)
        }

        // Prioritize high-priority alerts first so banners surface waiting/failed before completions.
        emitted.sort { lhs, rhs in
            if lhs.isHighPriority != rhs.isHighPriority { return lhs.isHighPriority }
            return lhs.id < rhs.id
        }
        return emitted
    }

    /// Evaluates a fresh Cruise proposal list and returns events for newly arrived pending proposals.
    public mutating func ingestCruiseProposals(
        _ proposals: [CruiseProposal],
        preferences: LoopNotificationPreferences,
        now: Date = Date()
    ) -> [LoopNotificationEvent] {
        if !hasPrimedCruise {
            for prop in proposals {
                seenProposalIDs.insert(prop.id)
            }
            hasPrimedCruise = true
            return []
        }

        var emitted: [LoopNotificationEvent] = []
        for prop in proposals {
            let isNew = seenProposalIDs.insert(prop.id).inserted
            guard isNew else { continue }
            guard prop.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "pending" else {
                continue
            }
            guard preferences.allows(.cruiseProposal) else { continue }
            let dedupKey = "cruise:\(prop.id)"
            guard recordEmittedKey(dedupKey) else { continue }

            let capsuleLabel = prop.capsuleName.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = capsuleLabel.isEmpty ? "Cruise 新提案" : "Cruise 新提案 · \(capsuleLabel)"
            let impact = prop.displayImpact.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = impact.isEmpty ? prop.whyNow.trimmingCharacters(in: .whitespacesAndNewlines) : impact

            emitted.append(LoopNotificationEvent(
                id: dedupKey,
                kind: .cruiseProposal,
                title: title,
                subtitle: prop.title,
                body: Self.clip(body.isEmpty ? "点击查看并决定是否采纳" : body, limit: 120),
                taskRef: nil,
                proposalId: prop.id,
                nodeLabel: nil,
                createdAt: now
            ))
        }
        return emitted
    }

    private mutating func recordEmittedKey(_ key: String) -> Bool {
        guard emittedKeys.insert(key).inserted else { return false }
        emittedKeyOrder.append(key)
        if emittedKeyOrder.count > maxEmittedKeys {
            let overflow = emittedKeyOrder.count - maxEmittedKeys
            for old in emittedKeyOrder.prefix(overflow) {
                emittedKeys.remove(old)
            }
            emittedKeyOrder.removeFirst(overflow)
        }
        return true
    }

    private static func taskBody(for task: ObservedTask, kind: LoopNotificationKind) -> String {
        switch kind {
        case .waitingInput:
            if let prompt = task.pendingQuestion?.effectiveQuestions.first?.question,
               !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clip(prompt, limit: 120)
            }
            if let blocker = task.blocker?.message, !blocker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clip(blocker, limit: 120)
            }
            return "任务正在等待你的确认或输入"
        case .taskFailed:
            if let blocker = task.blocker?.message, !blocker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clip(blocker, limit: 120)
            }
            if let summary = task.finalResult?.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clip(summary, limit: 120)
            }
            return "执行异常中断，点击查看详情"
        case .taskCompleted:
            if let summary = task.finalResult?.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clip(summary, limit: 120)
            }
            return "已完成执行，点击查看结果"
        case .cruiseProposal:
            return "有新的自动巡航提案"
        }
    }

    private static func clip(_ raw: String, limit: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(max(1, limit - 1))) + "…"
    }
}
