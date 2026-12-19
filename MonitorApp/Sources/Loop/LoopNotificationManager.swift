import AppKit
import Foundation
import LoopCore
import UserNotifications

extension Notification.Name {
    static let loopOpenNotificationTarget = Notification.Name("com.pvxlabs.loop.openNotificationTarget")
}

/// macOS native notification coordinator backed by `UNUserNotificationCenter` and shared `LoopNotificationTracker`.
///
/// Guards `UNUserNotificationCenter.current()` behind `.app` bundle detection so `swift test`
/// and raw CLI invocations never crash with `NSInternalInconsistencyException`.
@MainActor
final class LoopNotificationManager: NSObject, ObservableObject {
    static let shared = LoopNotificationManager()

    @Published var preferences: LoopNotificationPreferences {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save(to: defaults)
            if preferences.enabled && authorizationStatus == .notDetermined {
                Task { await requestAuthorization() }
            }
        }
    }

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastTestFeedback: String?

    /// Returns the `taskRef` currently visible in the focused Loop pane, used for smart suppression.
    var activeTaskRefProvider: (() -> String?)?

    private let defaults: UserDefaults
    private var tracker = LoopNotificationTracker()
    private var started = false

    private var supportsUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && !(Bundle.main.bundleIdentifier ?? "").isEmpty
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preferences = LoopNotificationPreferences.load(from: defaults)
        super.init()
    }

    func start() {
        guard !started else { return }
        started = true
        guard supportsUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task {
            await refreshAuthorizationStatus()
            if preferences.enabled && authorizationStatus == .notDetermined {
                await requestAuthorization()
            }
        }
    }

    func refreshAuthorizationStatus() async {
        guard supportsUserNotifications else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        guard supportsUserNotifications else { return false }
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            return granted
        } catch {
            await refreshAuthorizationStatus()
            return false
        }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func resetTracker() {
        tracker.reset()
    }

    func processTasks(
        _ tasks: [ObservedTask],
        titleResolver: ((ObservedTask) -> String)? = nil
    ) {
        let events = tracker.ingestTasks(
            tasks,
            preferences: preferences,
            titleResolver: titleResolver
        )
        deliver(events)
    }

    func processCruiseProposals(_ proposals: [CruiseProposal]) {
        let events = tracker.ingestCruiseProposals(
            proposals,
            preferences: preferences
        )
        deliver(events)
    }

    func sendTestNotification() {
        guard supportsUserNotifications else {
            lastTestFeedback = "仅在 Loop.app 打包运行时支持系统通知"
            return
        }
        Task {
            if authorizationStatus == .notDetermined {
                _ = await requestAuthorization()
            } else {
                await refreshAuthorizationStatus()
            }
            guard authorizationStatus == .authorized || authorizationStatus == .provisional else {
                lastTestFeedback = "未授权系统通知，请在系统设置中开启"
                return
            }
            let event = LoopNotificationEvent(
                id: "test:\(UUID().uuidString)",
                kind: .waitingInput,
                title: "Loop 通知测试",
                subtitle: "桌面通知已就绪",
                body: "任务等待输入、完成、失败及 Cruise 新提案将实时提醒。",
                taskRef: nil,
                proposalId: nil,
                nodeLabel: nil
            )
            scheduleLocalNotification(event, force: true)
            lastTestFeedback = "已发送测试通知"
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if self?.lastTestFeedback == "已发送测试通知" {
                    self?.lastTestFeedback = nil
                }
            }
        }
    }

    private func deliver(_ events: [LoopNotificationEvent]) {
        guard !events.isEmpty, supportsUserNotifications else { return }
        guard preferences.enabled else { return }
        for event in events {
            if shouldSuppress(event) { continue }
            scheduleLocalNotification(event, force: false)
        }
    }

    private func shouldSuppress(_ event: LoopNotificationEvent) -> Bool {
        guard preferences.onlyWhenInactive else { return false }
        guard NSApp.isActive else { return false }
        if let ref = event.taskRef, let focused = activeTaskRefProvider?(), focused == ref {
            return true
        }
        return false
    }

    private func scheduleLocalNotification(_ event: LoopNotificationEvent, force: Bool) {
        let content = UNMutableNotificationContent()
        content.title = event.title
        if let subtitle = event.subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = event.body
        if preferences.playSound {
            content.sound = .default
        }
        content.interruptionLevel = event.isHighPriority ? .timeSensitive : .active
        if let taskRef = event.taskRef {
            content.threadIdentifier = "task:\(taskRef)"
        } else if event.kind == .cruiseProposal {
            content.threadIdentifier = "cruise"
        }

        var userInfo: [AnyHashable: Any] = ["kind": event.kind.rawValue]
        if let taskRef = event.taskRef { userInfo["taskRef"] = taskRef }
        if let proposalId = event.proposalId { userInfo["proposalId"] = proposalId }
        if force { userInfo["isTest"] = true }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: event.id,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

extension LoopNotificationManager: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let playSound = LoopNotificationPreferences.load().playSound
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if playSound { options.insert(.sound) }
        completionHandler(options)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let kind = info["kind"] as? String ?? ""
        let taskRef = info["taskRef"] as? String
        let proposalId = info["proposalId"] as? String
        let isTest = (info["isTest"] as? Bool) == true

        Task { @MainActor in
            if !isTest {
                var payload: [String: String] = ["kind": kind]
                if let taskRef { payload["taskRef"] = taskRef }
                if let proposalId { payload["proposalId"] = proposalId }
                NotificationCenter.default.post(
                    name: .loopOpenNotificationTarget,
                    object: nil,
                    userInfo: payload
                )
            }
            completionHandler()
        }
    }
}
