import Foundation
import LoopCore
import Observation
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#endif

public enum RemoteNotificationRoute: Equatable, Sendable {
    case task(String)
    case cruise
}

/// iOS notification coordinator combining:
/// 1. In-app Liquid Glass foreground banner toasts (instant tap-to-open).
/// 2. Native `UNUserNotificationCenter` local notifications & app badge count.
@MainActor
@Observable
public final class RemoteNotificationManager: NSObject {
    public var preferences: LoopNotificationPreferences {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save(to: defaults)
            if preferences.enabled && authorizationStatus == .notDetermined {
                Task { await requestAuthorization() }
            }
        }
    }

    public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    public var activeBanner: LoopNotificationEvent?
    public var pendingRoute: RemoteNotificationRoute?
    public private(set) var lastTestFeedback: String?

    private let defaults: UserDefaults
    private var tracker = LoopNotificationTracker()
    private var started = false
    private var bannerDismissTask: Task<Void, Never>?
    private var lastSyncedBadge: Int = -1

    private var supportsSystemCenter: Bool {
        #if os(iOS)
        return true
        #else
        return Bundle.main.bundleURL.pathExtension == "app"
            && !(Bundle.main.bundleIdentifier ?? "").isEmpty
        #endif
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preferences = LoopNotificationPreferences.load(from: defaults)
        super.init()
    }

    public func start() {
        guard !started else { return }
        started = true
        guard supportsSystemCenter else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task {
            await refreshAuthorizationStatus()
            if preferences.enabled && authorizationStatus == .notDetermined {
                await requestAuthorization()
            }
        }
    }

    public func refreshAuthorizationStatus() async {
        guard supportsSystemCenter else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    @discardableResult
    public func requestAuthorization() async -> Bool {
        guard supportsSystemCenter else { return false }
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

    public func openSystemSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    public func resetTracker() {
        tracker.reset()
        dismissBanner()
    }

    public func processTasks(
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

    public func processCruiseProposals(_ proposals: [CruiseProposal]) {
        let events = tracker.ingestCruiseProposals(
            proposals,
            preferences: preferences
        )
        deliver(events)
    }

    public func syncBadgeCount(_ count: Int) {
        let clamped = max(0, count)
        guard clamped != lastSyncedBadge else { return }
        lastSyncedBadge = clamped
        guard supportsSystemCenter else { return }
        guard preferences.enabled else {
            UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
            return
        }
        UNUserNotificationCenter.current().setBadgeCount(clamped) { _ in }
    }

    public func dismissBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        activeBanner = nil
    }

    public func activateBanner(_ event: LoopNotificationEvent) {
        dismissBanner()
        if let ref = event.taskRef, !ref.isEmpty {
            pendingRoute = .task(ref)
        } else if event.kind == .cruiseProposal {
            pendingRoute = .cruise
        }
    }

    public func consumePendingRoute() -> RemoteNotificationRoute? {
        guard let route = pendingRoute else { return nil }
        pendingRoute = nil
        return route
    }

    public func sendTestNotification() {
        let event = LoopNotificationEvent(
            id: "test:\(UUID().uuidString)",
            kind: .waitingInput,
            title: "Loop 通知测试",
            subtitle: "本地与前台通知已就绪",
            body: "任务等待输入、完成、失败及 Cruise 新提案将实时提醒。",
            taskRef: nil,
            proposalId: nil,
            nodeLabel: nil
        )
        presentForegroundBanner(event)
        Task {
            if authorizationStatus == .notDetermined {
                _ = await requestAuthorization()
            } else {
                await refreshAuthorizationStatus()
            }
            if authorizationStatus == .authorized || authorizationStatus == .provisional {
                scheduleLocalNotification(event, isTest: true)
                lastTestFeedback = "已发送测试通知"
            } else {
                lastTestFeedback = "已预览前台通知（系统通知未授权）"
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            lastTestFeedback = nil
        }
    }

    private func deliver(_ events: [LoopNotificationEvent]) {
        guard !events.isEmpty, preferences.enabled else { return }
        // Surface the highest-priority event as an in-app Liquid Glass banner immediately.
        if let primary = events.first {
            presentForegroundBanner(primary)
        }
        guard supportsSystemCenter else { return }
        for event in events {
            scheduleLocalNotification(event, isTest: false)
        }
    }

    private func presentForegroundBanner(_ event: LoopNotificationEvent) {
        bannerDismissTask?.cancel()
        withAnimation(RemoteMotion.snappy) {
            activeBanner = event
        }
        #if os(iOS)
        if event.isHighPriority {
            RemoteHaptics.mediumImpact()
        } else {
            RemoteHaptics.lightImpact()
        }
        #endif
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(RemoteMotion.snappy) {
                if self?.activeBanner?.id == event.id {
                    self?.activeBanner = nil
                }
            }
        }
    }

    private func scheduleLocalNotification(_ event: LoopNotificationEvent, isTest: Bool) {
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
        if isTest { userInfo["isTest"] = true }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: event.id,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

extension RemoteNotificationManager: UNUserNotificationCenterDelegate {
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // While foregrounded, the in-app Liquid Glass banner handles visual presentation;
        // keep notification center list + optional sound without double-banner clutter.
        let playSound = LoopNotificationPreferences.load().playSound
        var options: UNNotificationPresentationOptions = [.list]
        if playSound { options.insert(.sound) }
        completionHandler(options)
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let kind = info["kind"] as? String ?? ""
        let taskRef = info["taskRef"] as? String
        let isTest = (info["isTest"] as? Bool) == true

        Task { @MainActor [weak self] in
            if !isTest {
                if let taskRef, !taskRef.isEmpty {
                    self?.pendingRoute = .task(taskRef)
                } else if kind == LoopNotificationKind.cruiseProposal.rawValue {
                    self?.pendingRoute = .cruise
                }
            }
            completionHandler()
        }
    }
}

// MARK: - Foreground Liquid Glass Banner

public struct RemoteNotificationBannerView: View {
    let event: LoopNotificationEvent
    let onTap: () -> Void
    let onDismiss: () -> Void

    @State private var dragOffsetY: CGFloat = 0

    private var accentColor: Color {
        switch event.kind {
        case .waitingInput: return LoopPalette.warning
        case .taskFailed: return LoopPalette.error
        case .taskCompleted: return LoopPalette.success
        case .cruiseProposal: return LoopPalette.accent
        }
    }

    public var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: event.kind.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 28, height: 28)
                    .background(accentColor.opacity(0.14), in: Circle())

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    if let subtitle = event.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                            .lineLimit(1)
                    }
                    Text(event.body)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: 420, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        #else
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        #endif
        .shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 6)
        .offset(y: min(0, dragOffsetY))
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    if value.translation.height < 0 {
                        dragOffsetY = value.translation.height
                    }
                }
                .onEnded { value in
                    if value.translation.height < -28 {
                        onDismiss()
                    } else {
                        withAnimation(RemoteMotion.snappy) {
                            dragOffsetY = 0
                        }
                    }
                }
        )
        .padding(.horizontal, 16)
    }
}

// MARK: - iOS Notification Settings Sheet

public struct RemoteNotificationSettingsSheet: View {
    @Bindable var notifications: RemoteNotificationManager
    @Environment(\.dismiss) private var dismiss

    public init(notifications: RemoteNotificationManager) {
        self.notifications = notifications
    }

    private var permissionLabel: String {
        switch notifications.authorizationStatus {
        case .authorized, .provisional: return "已授权"
        case .denied: return "已关闭"
        case .notDetermined: return "未授权"
        @unknown default: return "未知"
        }
    }

    private var permissionColor: Color {
        switch notifications.authorizationStatus {
        case .authorized, .provisional: return LoopPalette.success
        case .denied: return LoopPalette.error
        case .notDetermined: return LoopPalette.warning
        @unknown default: return .secondary
        }
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Label("系统通知权限", systemImage: "bell.badge")
                        Spacer()
                        Text(permissionLabel)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(permissionColor)
                    }

                    if notifications.authorizationStatus == .notDetermined {
                        Button("开启系统通知权限") {
                            Task { await notifications.requestAuthorization() }
                        }
                    } else if notifications.authorizationStatus == .denied {
                        Button("前往系统设置开启") {
                            notifications.openSystemSettings()
                        }
                    }

                    Toggle("启用通知", isOn: $notifications.preferences.enabled)
                    Toggle("提示音", isOn: $notifications.preferences.playSound)
                        .disabled(!notifications.preferences.enabled)
                }

                Section("事件") {
                    Toggle("等待输入 / 审批", isOn: $notifications.preferences.waitingInput)
                    Toggle("任务失败", isOn: $notifications.preferences.taskFailed)
                    Toggle("任务完成", isOn: $notifications.preferences.taskCompleted)
                    Toggle("Cruise 新提案", isOn: $notifications.preferences.cruiseProposal)
                }
                .disabled(!notifications.preferences.enabled)

                Section {
                    Button {
                        notifications.sendTestNotification()
                    } label: {
                        HStack {
                            Label("发送测试通知", systemImage: "bell")
                            Spacer()
                            if let feedback = notifications.lastTestFeedback {
                                Text(feedback)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("通知")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await notifications.refreshAuthorizationStatus()
            }
        }
    }
}
