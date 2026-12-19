import AppKit
import SwiftUI

/// Linear-style inline settings surface rendered directly inside `WorkspaceCanvasView`.
/// No popup window, no bottom status band, and no inline input clutter inside list rows.
struct InlineSettingsPaneView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    let section: SettingsSection

    var body: some View {
        Group {
            switch section {
            case .instructions:
                AgentInstructionsSettingsView(store: store)
            case .supervisor:
                SupervisorSettingsView(store: store)
            case .keys:
                KeysSettingsView()
            case .connection:
                ConnectionSettingsView(store: store)
            case .ssh:
                SSHSettingsView(monitor: store)
            case .notifications:
                NotificationsSettingsView()
            case .appearance:
                AppearanceSettingsView(store: store)
            case .shortcuts:
                ShortcutSettingsView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
    }
}

private struct NotificationsSettingsView: View {
    @ObservedObject private var manager = LoopNotificationManager.shared

    private var authLabel: String {
        switch manager.authorizationStatus {
        case .authorized, .provisional: return "已授权"
        case .denied: return "已关闭"
        case .notDetermined: return "未授权"
        @unknown default: return "未知"
        }
    }

    private var authColor: Color {
        switch manager.authorizationStatus {
        case .authorized, .provisional: return DS.Palette.success
        case .denied: return DS.Palette.error
        case .notDetermined: return DS.Palette.stale
        @unknown default: return DS.Palette.textTertiary
        }
    }

    var body: some View {
        LinearSettingsPage(title: "通知") {
            HStack(spacing: 8) {
                if let feedback = manager.lastTestFeedback {
                    Text(feedback)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                if manager.authorizationStatus == .denied {
                    LinearPillButton(title: "系统设置", systemImage: "gearshape") {
                        manager.openSystemNotificationSettings()
                    }
                } else if manager.authorizationStatus == .notDetermined {
                    LinearPillButton(title: "开启权限", style: .primary) {
                        Task { await manager.requestAuthorization() }
                    }
                }
                LinearPillButton(title: "测试通知", systemImage: "bell") {
                    manager.sendTestNotification()
                }
            }
        } content: {
            LinearSettingsSection("通用") {
                LinearSettingsRow(
                    title: "桌面通知",
                    icon: "bell.badge",
                    statusColor: authColor,
                    badge: authLabel,
                    badgeColor: authColor
                ) {
                    Toggle("桌面通知", isOn: $manager.preferences.enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "提示音", icon: "speaker.wave.2") {
                    Toggle("提示音", isOn: $manager.preferences.playSound)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "正在查看当前任务时静默", icon: "eye.slash") {
                    Toggle("正在查看当前任务时静默", isOn: $manager.preferences.onlyWhenInactive)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }
            }

            LinearSettingsSection("事件") {
                LinearSettingsRow(title: "等待输入 / 审批", icon: "exclamationmark.bubble", statusColor: DS.Palette.warning) {
                    Toggle("等待输入 / 审批", isOn: $manager.preferences.waitingInput)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "任务失败", icon: "xmark.circle", statusColor: DS.Palette.error) {
                    Toggle("任务失败", isOn: $manager.preferences.taskFailed)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "任务完成", icon: "checkmark.circle", statusColor: DS.Palette.success) {
                    Toggle("任务完成", isOn: $manager.preferences.taskCompleted)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "Cruise 新提案", icon: "sparkles", statusColor: DS.Palette.accent) {
                    Toggle("Cruise 新提案", isOn: $manager.preferences.cruiseProposal)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                        .disabled(!manager.preferences.enabled)
                }
            }
        }
        .task {
            await manager.refreshAuthorizationStatus()
        }
    }
}

// MARK: - Linear Settings UI Kit

struct LinearSettingsPage<HeaderTrailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content

    init(title: String,
         @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .center, spacing: 14) {
                    Text(title)
                        .interfaceFont(size: 22, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    Spacer(minLength: 12)
                    headerTrailing()
                }
                content()
            }
            .padding(.horizontal, 44)
            .padding(.top, 38)
            .padding(.bottom, 48)
            .frame(maxWidth: 700, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

extension LinearSettingsPage where HeaderTrailing == EmptyView {
    init(title: String,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, headerTrailing: { EmptyView() }, content: content)
    }
}

struct LinearSettingsSection<HeaderTrailing: View, Content: View>: View {
    let title: String?
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil,
         @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if title != nil || HeaderTrailing.self != EmptyView.self {
                HStack(alignment: .center, spacing: 10) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .interfaceFont(size: 13, weight: .medium)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    Spacer(minLength: 8)
                    headerTrailing()
                }
                .padding(.horizontal, 2)
            }

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(DS.Palette.surfaceSecondary)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1))
        }
    }
}

extension LinearSettingsSection where HeaderTrailing == EmptyView {
    init(_ title: String? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title, headerTrailing: { EmptyView() }, content: content)
    }
}

struct LinearSettingsDivider: View {
    var inset: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(DS.Palette.divider)
            .frame(height: 1)
            .padding(.leading, inset)
    }
}

struct LinearRowIcon: View {
    let systemImage: String
    var hovered: Bool = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(hovered ? DS.Palette.textPrimary : DS.Palette.textSecondary)
            .frame(width: 26, height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.06 : 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1)
            )
    }
}

struct LinearSettingsRow<Trailing: View>: View {
    let title: String
    var icon: String? = nil
    var meta: String? = nil
    var monoMeta: Bool = false
    var wrapMeta: Bool = false
    var statusColor: Color? = nil
    var badge: String? = nil
    var badgeColor: Color = DS.Palette.textTertiary
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon {
                LinearRowIcon(systemImage: icon)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let statusColor {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                    }
                    Text(title)
                        .interfaceFont(size: 13, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(DS.Font.mono(10))
                            .foregroundStyle(badgeColor)
                    }
                }
                if let meta, !meta.isEmpty {
                    Text(meta)
                        .font(monoMeta ? DS.Font.mono(11) : DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit((monoMeta && !wrapMeta) ? 1 : 2)
                        .truncationMode((monoMeta && !wrapMeta) ? .middle : .tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 14)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 50)
    }
}

/// Full-row interactive Linear settings row with leading icon badge, hover lift, trailing value, and chevron.
struct LinearSettingsActionRow: View {
    let title: String
    var icon: String? = nil
    var meta: String? = nil
    var monoMeta: Bool = false
    var statusColor: Color? = nil
    var trailingValue: String? = nil
    var trailingColor: Color = DS.Palette.textSecondary
    var monoTrailing: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                if let icon {
                    LinearRowIcon(systemImage: icon, hovered: hovering)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if let statusColor {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(title)
                            .interfaceFont(size: 13, weight: .medium)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                    }
                    if let meta, !meta.isEmpty {
                        Text(meta)
                            .font(monoMeta ? DS.Font.mono(11) : DS.Font.meta)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(monoMeta ? .middle : .tail)
                    }
                }
                Spacer(minLength: 14)
                HStack(spacing: 8) {
                    if let trailingValue, !trailingValue.isEmpty {
                        Text(trailingValue)
                            .font(monoTrailing ? DS.Font.mono(11.5) : InterfaceFont(size: 12, weight: .medium))
                            .foregroundStyle(trailingColor)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(hovering ? DS.Palette.textSecondary : DS.Palette.textTertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 50)
            .background(Color.primary.opacity(hovering ? 0.035 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: - Unified Linear Modal Dialog System

/// Reusable Linear-style modal dialog matching Linear's dark centered settings modals:
/// dimmed backdrop, 14pt elevated card, 1px hairline border, title/subtitle + close header,
/// grouped inner rounded containers, and consistent left/right footer action bar.
struct LinearSettingsModal<BodyContent: View, FooterLeading: View, FooterTrailing: View>: View {
    let title: String
    var width: CGFloat = 440
    let onClose: () -> Void
    @ViewBuilder let bodyContent: () -> BodyContent
    @ViewBuilder let footerLeading: () -> FooterLeading
    @ViewBuilder let footerTrailing: () -> FooterTrailing

    @State private var closeHovered = false

    init(title: String,
         width: CGFloat = 440,
         onClose: @escaping () -> Void,
         @ViewBuilder body: @escaping () -> BodyContent,
         @ViewBuilder footerLeading: @escaping () -> FooterLeading,
         @ViewBuilder footerTrailing: @escaping () -> FooterTrailing) {
        self.title = title
        self.width = width
        self.onClose = onClose
        self.bodyContent = body
        self.footerLeading = footerLeading
        self.footerTrailing = footerTrailing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .interfaceFont(size: 15, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(closeHovered ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(closeHovered ? Color.primary.opacity(0.06) : Color.clear))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .keyboardShortcut(.cancelAction)
                .onHover { closeHovered = $0 }
            }

            VStack(alignment: .leading, spacing: 12) {
                bodyContent()
            }

            HStack(alignment: .center, spacing: 8) {
                footerLeading()
                Spacer(minLength: 8)
                footerTrailing()
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: width)
        .loopPopoverGlassSurface(cornerRadius: DS.Glass.cornerRadius)
    }
}

extension LinearSettingsModal where FooterLeading == EmptyView {
    init(title: String,
         width: CGFloat = 440,
         onClose: @escaping () -> Void,
         @ViewBuilder body: @escaping () -> BodyContent,
         @ViewBuilder footerTrailing: @escaping () -> FooterTrailing) {
        self.init(
            title: title,
            width: width,
            onClose: onClose,
            body: body,
            footerLeading: { EmptyView() },
            footerTrailing: footerTrailing
        )
    }
}

/// Flat transparent field group inside a `LinearSettingsModal` — inherits the modal's
/// single unified translucent light-gray frosted-glass surface with no nested card box.
struct LinearModalCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
    }
}

/// Horizontal label + control row inside `LinearModalCard`.
struct LinearModalFieldRow<Control: View>: View {
    let label: String
    var hint: String? = nil
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                if let hint, !hint.isEmpty {
                    Text(hint)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            Spacer(minLength: 10)
            control()
        }
        .padding(.vertical, 10)
        .frame(minHeight: 42)
    }
}

/// Vertical label + full-width input block inside `LinearModalCard`.
struct LinearModalStackedField<Control: View>: View {
    let label: String
    var trailingNote: String? = nil
    var trailingColor: Color = DS.Palette.textTertiary
    @ViewBuilder let control: () -> Control

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(label)
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer(minLength: 8)
                if let trailingNote, !trailingNote.isEmpty {
                    Text(trailingNote)
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(trailingColor)
                }
            }
            control()
        }
        .padding(.vertical, 10)
    }
}

/// Selectable pill button used inside modals (e.g. preset budget amounts, echoing Linear's `$50 / $75 / Other`).
struct LinearChoicePill: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    Capsule()
                        .fill(selected ? Color.primary.opacity(0.08) : (hovering ? Color.primary.opacity(0.04) : Color.clear))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(selected ? DS.Palette.border : Color.clear, lineWidth: 1)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private struct LinearModalOverlayModifier<ModalContent: View>: ViewModifier {
    let isPresented: Bool
    let onDismiss: () -> Void
    @ViewBuilder let modalContent: () -> ModalContent

    func body(content: Content) -> some View {
        ZStack {
            content
            if isPresented {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss() }
                    .transition(.opacity)

                modalContent()
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: isPresented)
    }
}

extension View {
    func linearModal<ModalContent: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> ModalContent
    ) -> some View {
        modifier(LinearModalOverlayModifier(
            isPresented: isPresented.wrappedValue,
            onDismiss: {
                isPresented.wrappedValue = false
                onDismiss?()
            },
            modalContent: content
        ))
    }

    func linearModal<Item: Identifiable, ModalContent: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> ModalContent
    ) -> some View {
        modifier(LinearModalOverlayModifier(
            isPresented: item.wrappedValue != nil,
            onDismiss: {
                item.wrappedValue = nil
                onDismiss?()
            },
            modalContent: {
                if let current = item.wrappedValue {
                    content(current)
                }
            }
        ))
    }
}

struct LinearPillButton: View {
    enum Style { case secondary, primary, destructive }

    let title: String
    var systemImage: String? = nil
    var style: Style = .secondary
    var minWidth: CGFloat? = nil
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovering = false

    private var foreground: Color {
        switch style {
        case .primary: return .white
        case .secondary: return DS.Palette.textPrimary
        case .destructive: return DS.Palette.error
        }
    }

    private var background: Color {
        switch style {
        case .primary:
            return hovering ? DS.Palette.accent.opacity(0.9) : DS.Palette.accent
        case .secondary:
            return hovering ? Color.primary.opacity(0.09) : DS.Palette.surface.opacity(0.65)
        case .destructive:
            return hovering ? DS.Palette.error.opacity(0.14) : DS.Palette.surface.opacity(0.65)
        }
    }

    private var border: Color {
        switch style {
        case .primary: return DS.Palette.accent.opacity(0.4)
        case .secondary: return DS.Palette.border
        case .destructive: return hovering ? DS.Palette.error.opacity(0.35) : DS.Palette.border
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(title)
                    .interfaceFont(size: 12, weight: .medium)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .frame(minWidth: minWidth, minHeight: 28, maxHeight: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(background))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct LinearIconButton: View {
    let systemImage: String
    var destructive: Bool = false
    var disabled: Bool = false
    var help: String = ""
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(destructive
                                 ? (hovering ? DS.Palette.error : DS.Palette.textTertiary)
                                 : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? (destructive ? DS.Palette.error.opacity(0.12) : Color.primary.opacity(0.06)) : DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

struct LinearMenuLabel: View {
    let title: String
    var systemImage: String? = nil

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            Text(title)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(DS.Palette.textTertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(hovering ? Color.primary.opacity(0.06) : DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct LinearInlineField: View {
    let placeholder: String
    @Binding var text: String
    var mono: Bool = false
    var width: CGFloat? = 240
    var height: CGFloat = 30
    var onSubmit: (() -> Void)? = nil

    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(mono ? DS.Font.mono(11.5) : InterfaceFont(size: 12.5))
            .foregroundStyle(DS.Palette.textPrimary)
            .focused($focused)
            .onSubmit { onSubmit?() }
            .padding(.horizontal, 10)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface.opacity(0.72)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(focused ? DS.Palette.accent.opacity(0.75) : DS.Palette.border.opacity(0.8), lineWidth: 1))
    }
}

/// AppKit-backed single-line secure field that avoids SwiftUI's macOS `SecureField`
/// field-editor coordinate bug inside `ScrollView` (where bullets paint over the row above).
private struct NativeSecureTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    var onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.textColor = NSColor.labelColor
        field.placeholderString = placeholder
        field.stringValue = text
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ nsView: NSSecureTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeSecureTextField

        init(_ parent: NativeSecureTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if !parent.isFocused {
                DispatchQueue.main.async { self.parent.isFocused = true }
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            if parent.isFocused {
                DispatchQueue.main.async { self.parent.isFocused = false }
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit?()
                return true
            }
            return false
        }
    }
}

struct LinearInlineSecureField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat? = 220
    var height: CGFloat = 30
    var onSubmit: (() -> Void)? = nil

    @State private var focused = false

    var body: some View {
        NativeSecureTextField(
            placeholder: placeholder,
            text: $text,
            isFocused: $focused,
            onSubmit: onSubmit
        )
        .frame(height: 17)
        .padding(.horizontal, 10)
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(focused ? DS.Palette.accent.opacity(0.75) : DS.Palette.border.opacity(0.8), lineWidth: 1))
        .clipped()
    }
}

struct LinearStepperControl: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var unit: String = "pt"

    var body: some View {
        HStack(spacing: 0) {
            stepButton(symbol: "minus", enabled: value - step >= range.lowerBound) {
                value = max(range.lowerBound, value - step)
            }
            Rectangle()
                .fill(DS.Palette.border)
                .frame(width: 1, height: 16)
            Text("\(Int(value.rounded())) \(unit)")
                .font(DS.Font.mono(11.5))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .frame(width: 54)
            Rectangle()
                .fill(DS.Palette.border)
                .frame(width: 1, height: 16)
            stepButton(symbol: "plus", enabled: value + step <= range.upperBound) {
                value = min(range.upperBound, value + step)
            }
        }
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func stepButton(symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(enabled ? DS.Palette.textSecondary : DS.Palette.textTertiary.opacity(0.45))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!enabled)
    }
}

// MARK: - 1. AGENTS.md & CLAUDE.md Manager

private struct AgentInstructionsSettingsView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @AppStorage("monitor.instructions.selectedTarget.v1") private var savedTargetRaw = ""

    @State private var selectedTarget: ExecutionTarget = .local
    @State private var docs: [AgentInstructionDoc] = []
    @State private var isLoading = false
    @State private var loadError: String?

    @State private var editingDoc: AgentInstructionDoc?
    @State private var editorContent = ""
    @State private var originalContent = ""
    @State private var isLoadingFile = false
    @State private var isSaving = false
    @State private var editorNotice: String?
    @State private var editorNoticeIsError = false

    @State private var newDocModalOpen = false
    @State private var newDocPath = ""

    private var inferredPrimaryTarget: ExecutionTarget? {
        let alias = ObserverHostChannel.inferredSSHHost(
            for: store.manualEndpoint,
            account: store.credentialAccount
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { return nil }
        let lower = alias.lowercased()
        if lower == "local" || lower == "localhost" || lower == "127.0.0.1" {
            return .local
        }
        if let matched = dispatch.hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
            return .ssh(alias: matched.alias)
        }
        return .ssh(alias: alias)
    }

    private var availableTargets: [ExecutionTarget] {
        var list: [ExecutionTarget] = []
        if let primary = inferredPrimaryTarget, primary.isSSH, !list.contains(primary) {
            list.append(primary)
        }
        for host in dispatch.hosts {
            let t = ExecutionTarget.ssh(alias: host.alias)
            if !list.contains(t) { list.append(t) }
        }
        if selectedTarget.isSSH && !list.contains(selectedTarget) {
            list.append(selectedTarget)
        }
        list.append(.local)
        return list
    }

    private func resolveInitialTarget() -> ExecutionTarget {
        if savedTargetRaw == "local" {
            return .local
        }
        if savedTargetRaw.hasPrefix("ssh:") {
            let alias = String(savedTargetRaw.dropFirst(4))
            if let matched = dispatch.hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
                return .ssh(alias: matched.alias)
            }
            if let primary = inferredPrimaryTarget, case .ssh(let pAlias) = primary,
               pAlias.caseInsensitiveCompare(alias) == .orderedSame {
                return primary
            }
        }
        if let primary = inferredPrimaryTarget {
            return primary
        }
        switch dispatch.selectedTarget {
        case .local:
            return .local
        case .ssh(let alias):
            if let host = dispatch.hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }),
               host.isReachable != false {
                return .ssh(alias: host.alias)
            }
        }
        if let reachable = dispatch.hosts.first(where: { $0.isReachable == true }) {
            return .ssh(alias: reachable.alias)
        }
        return .local
    }

    private func persistTarget(_ target: ExecutionTarget) {
        switch target {
        case .local:
            savedTargetRaw = "local"
        case .ssh(let alias):
            savedTargetRaw = "ssh:\(alias)"
        }
    }

    private var globalDocs: [AgentInstructionDoc] {
        docs.filter { $0.scope == .global }
    }

    private var projectDocs: [AgentInstructionDoc] {
        docs.filter {
            if case .project = $0.scope { return true }
            return false
        }
    }

    private var workspaceRootForTarget: String {
        switch selectedTarget {
        case .local:
            return dispatch.localWorkspaceRoot
        case .ssh(let alias):
            return dispatch.hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame })?.workspaceRoot
                ?? "/work/dev"
        }
    }

    private var recentProjectsForTarget: [String] {
        switch selectedTarget {
        case .local:
            return dispatch.localProjects
        case .ssh(let alias):
            return dispatch.hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame })?.recentProjects
                ?? []
        }
    }

    var body: some View {
        if let doc = editingDoc {
            editorView(doc: doc)
        } else {
            listView
        }
    }

    private var listView: some View {
        LinearSettingsPage(title: "个性指令") {
            HStack(spacing: 8) {
                Menu {
                    ForEach(availableTargets, id: \.self) { target in
                        Button {
                            selectedTarget = target
                            persistTarget(target)
                            Task { await loadDocs() }
                        } label: {
                            Label(target.displayName,
                                  systemImage: target.isSSH ? "network" : "laptopcomputer")
                        }
                    }
                } label: {
                    LinearMenuLabel(
                        title: selectedTarget.displayName,
                        systemImage: selectedTarget.isSSH ? "network" : "laptopcomputer"
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                LinearPillButton(title: "打开路径", systemImage: "plus") {
                    newDocPath = workspaceRootForTarget.isEmpty
                        ? "~/AGENTS.md"
                        : "\(workspaceRootForTarget)/AGENTS.md"
                    newDocModalOpen = true
                }

                LinearIconButton(systemImage: "arrow.clockwise", disabled: isLoading, help: "刷新") {
                    Task { await loadDocs() }
                }
            }
        } content: {
            if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(loadError)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.error)
                    if selectedTarget.isSSH {
                        HStack(spacing: 8) {
                            if let primary = inferredPrimaryTarget, primary != selectedTarget {
                                LinearPillButton(title: "切换到 \(primary.displayName)") {
                                    selectedTarget = primary
                                    persistTarget(primary)
                                    Task { await loadDocs() }
                                }
                            }
                            LinearPillButton(title: "切换到本机") {
                                selectedTarget = .local
                                persistTarget(.local)
                                Task { await loadDocs() }
                            }
                        }
                    }
                }
            }

            if isLoading && docs.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).scaleEffect(0.75)
                    Text("正在扫描 \(selectedTarget.displayName)…")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.vertical, 8)
            } else {
                if !globalDocs.isEmpty {
                    LinearSettingsSection("全局指令") {
                        ForEach(Array(globalDocs.enumerated()), id: \.element.id) { idx, doc in
                            if idx > 0 { LinearSettingsDivider(inset: 54) }
                            LinearSettingsActionRow(
                                title: doc.name,
                                icon: doc.exists ? "doc.text" : "doc.badge.plus",
                                trailingValue: doc.exists ? doc.sizeLabel : "新建",
                                trailingColor: doc.exists ? DS.Palette.textTertiary : DS.Palette.stale,
                                monoTrailing: doc.exists
                            ) {
                                openEditor(for: doc)
                            }
                        }
                    }
                }

                LinearSettingsSection("工作区仓库") {
                    if projectDocs.isEmpty {
                        Text("暂无仓库指令文档")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(Array(projectDocs.enumerated()), id: \.element.id) { idx, doc in
                            if idx > 0 { LinearSettingsDivider(inset: 54) }
                            LinearSettingsActionRow(
                                title: "\(doc.subtitle) · \(doc.name)",
                                icon: doc.exists ? "doc.plaintext" : "doc.badge.plus",
                                trailingValue: doc.exists ? doc.sizeLabel : "新建",
                                trailingColor: doc.exists ? DS.Palette.textTertiary : DS.Palette.stale,
                                monoTrailing: doc.exists
                            ) {
                                openEditor(for: doc)
                            }
                        }
                    }
                }
            }
        }
        .linearModal(isPresented: $newDocModalOpen) {
            LinearSettingsModal(
                title: "打开路径",
                onClose: { newDocModalOpen = false }
            ) {
                LinearModalCard {
                    LinearModalStackedField(label: "文件路径", trailingNote: selectedTarget.displayName) {
                        LinearInlineField(
                            placeholder: "~/AGENTS.md 或 /work/dev/repo/AGENTS.md",
                            text: $newDocPath,
                            mono: true,
                            width: nil,
                            onSubmit: { openCustomPath() }
                        )
                    }
                }
            } footerTrailing: {
                LinearPillButton(title: "取消") { newDocModalOpen = false }
                LinearPillButton(
                    title: "打开",
                    style: .primary,
                    disabled: newDocPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    openCustomPath()
                }
            }
        }
        .task {
            selectedTarget = resolveInitialTarget()
            await loadDocs()
        }
    }

    // MARK: - Full-bleed Markdown Editor (no bottom bar)

    private func editorView(doc: AgentInstructionDoc) -> some View {
        let isDirty = editorContent != originalContent

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    editingDoc = nil
                    editorNotice = nil
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回")
                            .interfaceFont(size: 12.5, weight: .medium)
                    }
                    .foregroundStyle(DS.Palette.textSecondary)
                }
                .buttonStyle(.plain)
                .focusable(false)

                Rectangle()
                    .fill(DS.Palette.divider)
                    .frame(width: 1, height: 14)

                HStack(spacing: 8) {
                    Text(doc.scope == .global ? doc.name : "\(doc.subtitle) / \(doc.name)")
                        .interfaceFont(size: 13.5, weight: .semibold)
                        .foregroundStyle(DS.Palette.textPrimary)

                    Text(selectedTarget.displayName)
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))

                    Text(doc.path)
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isDirty {
                        Circle()
                            .fill(DS.Palette.accent)
                            .frame(width: 6, height: 6)
                    }
                }

                Spacer(minLength: 12)

                if let editorNotice {
                    Text(editorNotice)
                        .font(DS.Font.micro)
                        .foregroundStyle(editorNoticeIsError ? DS.Palette.error : DS.Palette.success)
                }

                LinearPillButton(title: "重载", disabled: isLoadingFile || isSaving) {
                    Task { await reloadEditingDoc(doc) }
                }

                LinearPillButton(
                    title: isSaving ? "保存中…" : "保存",
                    style: .primary,
                    disabled: isLoadingFile || isSaving || !isDirty
                ) {
                    Task { await saveEditingDoc(doc) }
                }
                .keyboardShortcut("s", modifiers: .command)
            }
            .padding(.horizontal, 24)
            .frame(height: 50)

            LinearSettingsDivider()

            if isLoadingFile {
                VStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $editorContent)
                    .font(DS.Font.mono(12.5))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(DS.Palette.surface)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func loadDocs() async {
        isLoading = true
        loadError = nil
        let target = selectedTarget
        let result = await AgentInstructionsService.discover(
            target: target,
            workspaceRoot: workspaceRootForTarget,
            recentProjects: recentProjectsForTarget
        )
        isLoading = false
        switch result {
        case .success(let items):
            docs = items
        case .failure(let err):
            docs = []
            loadError = err.localizedDescription
        }
    }

    private func openCustomPath() {
        let path = newDocPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let name = (path as NSString).lastPathComponent
        let customDoc = AgentInstructionDoc(
            name: name.isEmpty ? "AGENTS.md" : name,
            subtitle: "自定义",
            path: path,
            scope: .global,
            exists: true,
            byteCount: 0,
            modifiedAt: nil
        )
        newDocModalOpen = false
        openEditor(for: customDoc)
    }

    private func openEditor(for doc: AgentInstructionDoc) {
        editingDoc = doc
        editorContent = ""
        originalContent = ""
        editorNotice = nil
        Task { await reloadEditingDoc(doc) }
    }

    private func reloadEditingDoc(_ doc: AgentInstructionDoc) async {
        isLoadingFile = true
        editorNotice = nil
        let result = await AgentInstructionsService.read(target: selectedTarget, path: doc.path)
        isLoadingFile = false
        switch result {
        case .success(let content):
            editorContent = content
            originalContent = content
        case .failure(let err):
            editorNoticeIsError = true
            editorNotice = err.localizedDescription
        }
    }

    private func saveEditingDoc(_ doc: AgentInstructionDoc) async {
        isSaving = true
        editorNotice = nil
        let result = await AgentInstructionsService.write(target: selectedTarget, path: doc.path, content: editorContent)
        isSaving = false
        switch result {
        case .success:
            originalContent = editorContent
            editorNoticeIsError = false
            editorNotice = "已保存"
            Task { await loadDocs() }
        case .failure(let err):
            editorNoticeIsError = true
            editorNotice = err.localizedDescription
        }
    }
}

// MARK: - 2. Connection & Nodes

private struct ConnectionSettingsView: View {
    private enum ActiveModal: Identifiable {
        case editEndpoint
        case editHostChannel
        case addNode
        case editTmux
        case editGeminiShortcut

        var id: String {
            switch self {
            case .editEndpoint: return "editEndpoint"
            case .editHostChannel: return "editHostChannel"
            case .addNode: return "addNode"
            case .editTmux: return "editTmux"
            case .editGeminiShortcut: return "editGeminiShortcut"
            }
        }
    }

    @ObservedObject var store: MonitorStore

    @AppStorage(TmuxSessionAccess.templateKey) private var tmuxTemplate = TmuxSessionAccess.defaultTemplate
    @AppStorage(GeminiReviewHandoff.shortcutNameKey) private var geminiShortcutName = ""
    @State private var activeModal: ActiveModal?
    @State private var modalError: String?

    @State private var endpointDraft = ""
    @State private var sshHostDraft = ""
    @State private var tmuxDraft = ""
    @State private var geminiShortcutDraft = ""

    @State private var nodeLabel = ""
    @State private var nodeEndpoint = ""
    @State private var nodeSSHHost = ""

    @State private var status: String?
    @State private var statusIsError = false

    private var savedHostChannel: String {
        ObserverHostChannel.savedSSHHost(for: store.credentialAccount)
    }

    private var effectiveHostChannel: String {
        let saved = savedHostChannel
        return saved.isEmpty
            ? ObserverHostChannel.inferredSSHHost(for: store.manualEndpoint, account: store.credentialAccount)
            : saved
    }

    var body: some View {
        LinearSettingsPage(title: "节点与连接") {
            if let status {
                Text(status)
                    .font(DS.Font.meta)
                    .foregroundStyle(statusIsError ? DS.Palette.error : DS.Palette.success)
            }
        } content: {
            LinearSettingsSection("主节点") {
                HStack(spacing: 12) {
                    LinearRowIcon(systemImage: "dot.radiowaves.left.and.right")
                    HStack(spacing: 8) {
                        StatusGlyphView(glyph: statusGlyph, color: statusColor, size: 11)
                        Text(store.linkedDeviceName ?? "Observer")
                            .interfaceFont(size: 13, weight: .medium)
                            .foregroundStyle(DS.Palette.textPrimary)
                        Text(statusText)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                    }
                    Spacer(minLength: 8)
                    if let authority = store.health?.authority {
                        Text(authority)
                            .font(DS.Font.mono(10.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 50)

                LinearSettingsDivider(inset: 54)

                LinearSettingsActionRow(
                    title: "服务地址",
                    icon: "globe",
                    meta: store.manualEndpoint.isEmpty ? "未配置" : store.manualEndpoint,
                    monoMeta: !store.manualEndpoint.isEmpty
                ) {
                    endpointDraft = store.manualEndpoint
                    modalError = nil
                    activeModal = .editEndpoint
                }

                LinearSettingsDivider(inset: 54)

                LinearSettingsActionRow(
                    title: "主机通道",
                    icon: "network",
                    meta: effectiveHostChannel.isEmpty ? "自动推断" : effectiveHostChannel,
                    monoMeta: !effectiveHostChannel.isEmpty,
                    trailingValue: effectiveHostChannel == "local" ? "本机直连" : "SSH 免 Token",
                    trailingColor: DS.Palette.success
                ) {
                    sshHostDraft = savedHostChannel.isEmpty ? effectiveHostChannel : savedHostChannel
                    modalError = nil
                    activeModal = .editHostChannel
                }
            }

            LinearSettingsSection("附加节点") {
                LinearPillButton(title: "添加节点", systemImage: "plus") {
                    nodeLabel = ""
                    nodeEndpoint = ""
                    nodeSSHHost = ""
                    modalError = nil
                    activeModal = .addNode
                }
            } content: {
                if store.additionalNodes.isEmpty {
                    Text("暂无附加节点")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 15)
                } else {
                    ForEach(Array(store.additionalNodes.enumerated()), id: \.element.id) { idx, node in
                        if idx > 0 { LinearSettingsDivider(inset: 54) }
                        LinearSettingsRow(title: node.label, icon: "server.rack", meta: node.endpoint, monoMeta: true) {
                            LinearIconButton(systemImage: "trash", destructive: true, help: "移除节点") {
                                store.removeAdditionalNode(id: node.id)
                                statusIsError = false
                                status = "已移除 \(node.label)"
                            }
                        }
                    }
                }
            }

            LinearSettingsSection("终端") {
                LinearSettingsActionRow(
                    title: "tmux 启动命令",
                    icon: "terminal",
                    meta: tmuxTemplate,
                    monoMeta: true,
                    trailingValue: tmuxTemplate != TmuxSessionAccess.defaultTemplate ? "已自定义" : nil,
                    trailingColor: DS.Palette.accent
                ) {
                    tmuxDraft = tmuxTemplate
                    modalError = nil
                    activeModal = .editTmux
                }
            }

            LinearSettingsSection("外部协作") {
                LinearSettingsActionRow(
                    title: "Gemini 审查快捷指令",
                    icon: "sparkles",
                    meta: geminiShortcutName.isEmpty ? "默认直接切到 Gemini.app" : geminiShortcutName,
                    monoMeta: !geminiShortcutName.isEmpty,
                    trailingValue: geminiShortcutName.isEmpty ? nil : "已配置",
                    trailingColor: DS.Palette.accent
                ) {
                    geminiShortcutDraft = geminiShortcutName
                    modalError = nil
                    activeModal = .editGeminiShortcut
                }
            }
        }
        .linearModal(item: $activeModal) { modal in
            switch modal {
            case .editEndpoint:
                editEndpointModal
            case .editHostChannel:
                editHostChannelModal
            case .addNode:
                addNodeModal
            case .editTmux:
                editTmuxModal
            case .editGeminiShortcut:
                editGeminiShortcutModal
            }
        }
    }

    private var editEndpointModal: some View {
        LinearSettingsModal(
            title: "服务地址",
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalStackedField(label: "HTTPS 地址") {
                    LinearInlineField(
                        placeholder: "https://observer.example.ts.net",
                        text: $endpointDraft,
                        mono: true,
                        width: nil,
                        onSubmit: { saveEndpoint() }
                    )
                }
            }
            if let modalError {
                Text(modalError)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "保存",
                style: .primary,
                disabled: endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                saveEndpoint()
            }
        }
    }

    private var editHostChannelModal: some View {
        LinearSettingsModal(
            title: "主机通道",
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalStackedField(
                    label: "SSH 主机别名",
                    trailingNote: effectiveHostChannel == "local" ? "本机直连" : "SSH 免 Token",
                    trailingColor: DS.Palette.success
                ) {
                    LinearInlineField(
                        placeholder: "p620 或 local",
                        text: $sshHostDraft,
                        mono: true,
                        width: nil,
                        onSubmit: { saveHostChannel() }
                    )
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(title: "应用", style: .primary) {
                saveHostChannel()
            }
        }
    }

    private var addNodeModal: some View {
        LinearSettingsModal(
            title: "添加节点",
            width: 460,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalFieldRow(label: "节点名称") {
                    LinearInlineField(placeholder: "imac", text: $nodeLabel, mono: true, width: 250)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "服务地址") {
                    LinearInlineField(placeholder: "https://node.example.ts.net", text: $nodeEndpoint, mono: true, width: 250)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "主机通道") {
                    LinearInlineField(placeholder: "imac", text: $nodeSSHHost, mono: true, width: 250, onSubmit: { addAdditionalNode() })
                }
            }
            if let modalError {
                Text(modalError)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "添加",
                style: .primary,
                disabled: nodeLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || nodeEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                addAdditionalNode()
            }
        }
    }

    private var editTmuxModal: some View {
        LinearSettingsModal(
            title: "tmux 启动命令",
            width: 480,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalStackedField(label: "命令模板") {
                    LinearInlineField(
                        placeholder: TmuxSessionAccess.defaultTemplate,
                        text: $tmuxDraft,
                        mono: true,
                        width: nil,
                        onSubmit: { saveTmux() }
                    )
                }
            }
        } footerLeading: {
            if tmuxDraft != TmuxSessionAccess.defaultTemplate {
                LinearPillButton(title: "恢复默认") {
                    tmuxDraft = TmuxSessionAccess.defaultTemplate
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "保存",
                style: .primary,
                disabled: tmuxDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                saveTmux()
            }
        }
    }

    private var editGeminiShortcutModal: some View {
        LinearSettingsModal(
            title: "Gemini 审查快捷指令",
            width: 460,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalStackedField(label: "macOS 快捷指令名称") {
                    LinearInlineField(
                        placeholder: "留空则默认切到 Gemini.app",
                        text: $geminiShortcutDraft,
                        mono: false,
                        width: nil,
                        onSubmit: { saveGeminiShortcut() }
                    )
                }
            }
        } footerLeading: {
            if !geminiShortcutDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LinearPillButton(title: "恢复默认") {
                    geminiShortcutDraft = ""
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(title: "保存", style: .primary) {
                saveGeminiShortcut()
            }
        }
    }

    private var statusGlyph: StatusGlyph {
        switch store.connection7 {
        case .connected: return .circleCheck
        case .degraded: return .triangle
        case .offline: return .squareCross
        }
    }

    private var statusColor: Color {
        switch store.connection7 {
        case .connected: return DS.Palette.success
        case .degraded: return DS.Palette.stale
        case .offline: return DS.Palette.error
        }
    }

    private var statusText: String {
        switch store.connection7 {
        case .connected: return "已连接 · \(store.syncText)"
        case .degraded: return "降级 · \(store.syncText)"
        case .offline: return store.connectivityNote ?? "离线"
        }
    }

    private func saveEndpoint() {
        do {
            try store.configure(endpoint: endpointDraft)
            statusIsError = false
            status = "服务地址已保存"
            activeModal = nil
        } catch {
            modalError = "请输入有效的 HTTPS 地址"
        }
    }

    private func saveHostChannel() {
        let trimmed = sshHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        store.configureHostChannel(trimmed)
        statusIsError = false
        status = "主机通道已应用"
        activeModal = nil
    }

    private func addAdditionalNode() {
        do {
            try store.addAdditionalNode(label: nodeLabel, endpoint: nodeEndpoint, token: nodeSSHHost)
            statusIsError = false
            status = "节点 \(nodeLabel) 已添加"
            activeModal = nil
        } catch MonitorError.credentialUnavailable {
            modalError = "主机通道配置失败"
        } catch {
            modalError = "请输入有效的 HTTPS 地址"
        }
    }

    private func saveTmux() {
        let trimmed = tmuxDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        tmuxTemplate = trimmed
        statusIsError = false
        status = "tmux 启动命令已保存"
        activeModal = nil
    }

    private func saveGeminiShortcut() {
        let trimmed = geminiShortcutDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        geminiShortcutName = trimmed
        statusIsError = false
        status = trimmed.isEmpty ? "已恢复默认切到 Gemini.app" : "Gemini 快捷指令已保存"
        activeModal = nil
    }
}

// MARK: - 3. Appearance & Typography

private struct AppearanceSettingsView: View {
    @ObservedObject var store: MonitorStore
    var preferences = TypographyPreferences()

    var body: some View {
        LinearSettingsPage(title: "外观与字体") {
            LinearPillButton(title: "恢复默认") {
                preferences.reset()
            }
        } content: {
            TextSettingsView()

            LinearSettingsSection("调试") {
                LinearSettingsRow(title: "模拟数据", icon: "ladybug") {
                    Toggle("模拟数据", isOn: Binding(
                        get: { store.syntheticScenario != nil },
                        set: { enabled in
                            if enabled {
                                store.useSynthetic(store.syntheticScenario ?? .running)
                            } else {
                                store.useLiveObserver()
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .tint(DS.Palette.accent)
                }

                if let activeScenario = store.syntheticScenario {
                    LinearSettingsDivider(inset: 54)
                    LinearSettingsRow(title: "模拟场景", icon: "theatermasks") {
                        Menu {
                            ForEach(SyntheticScenario.allCases) { scenario in
                                Button(scenario.label) {
                                    store.useSynthetic(scenario)
                                }
                            }
                        } label: {
                            LinearMenuLabel(title: activeScenario.label)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }
            }
        }
    }
}

// MARK: - 4. Shortcuts

private struct ShortcutSettingsView: View {
    private let rows: [(String, String)] = [
        ("新建标签页", "⌘T"),
        ("左右分屏", "⌘D"),
        ("收起 / 展开侧边栏", "⌘\\"),
        ("搜索会话", "⌘F"),
        ("刷新", "⌘R"),
        ("设置 / 返回应用", "⌘,"),
        ("切换会话", "↑ ↓"),
        ("退出当前模式", "Esc"),
    ]

    var body: some View {
        LinearSettingsPage(title: "快捷键") {
            LinearSettingsSection {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 {
                        LinearSettingsDivider(inset: 16)
                    }
                    ShortcutRow(label: rows[index].0, key: rows[index].1)
                }
            }
        }
    }
}

private struct ShortcutRow: View {
    let label: String
    let key: String
    @State private var hovering = false

    var body: some View {
        HStack {
            Text(label)
                .interfaceFont(size: 13, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer()
            Kbd(text: key)
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .background(Color.primary.opacity(hovering ? 0.03 : 0))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}
