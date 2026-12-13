import SwiftUI

/// Collapsible LAN & paired-devices section embedded inside `SSHSettingsView`.
/// Keeps SSH hosts as the primary workflow while preserving local-node and LAN pairing controls.
struct PairedDevicesSectionView: View {
    @ObservedObject var monitor: MonitorStore
    @ObservedObject var devices: DeviceConnectionStore
    @ObservedObject var nodeService: NodeServiceController
    @Binding var expanded: Bool
    @Binding var pairing: NearbyDevice?
    @Binding var forgetting: NearbyDevice?
    @Binding var pin: String

    private var summaryBadge: String {
        if let linked = monitor.linkedDeviceName, !linked.isEmpty {
            return linked
        }
        let pairedCount = devices.paired.count
        let nearbyCount = devices.nearby.count
        if pairedCount > 0 {
            return "\(pairedCount) 台已配对"
        }
        if nearbyCount > 0 {
            return "\(nearbyCount) 台可发现"
        }
        return nodeService.state.label
    }

    var body: some View {
        LinearSettingsSection("局域网与配对设备") {
            HStack(spacing: 8) {
                if expanded {
                    LinearPillButton(
                        title: devices.scanning ? "扫描中…" : "扫描",
                        systemImage: "arrow.clockwise",
                        disabled: devices.scanning || devices.busyDeviceID != nil
                    ) {
                        Task { await devices.scan() }
                    }
                }
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(summaryBadge)
                            .font(DS.Font.mono(10.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        } content: {
            if !expanded {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        expanded = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        LinearRowIcon(systemImage: "desktopcomputer")
                        Text("本机节点与局域网配对")
                            .interfaceFont(size: 13, weight: .medium)
                            .foregroundStyle(DS.Palette.textPrimary)
                        Spacer(minLength: 10)
                        Text(summaryBadge)
                            .font(DS.Font.mono(11))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
            } else {
                if let error = devices.error, pairing == nil {
                    Text(error)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.error)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                }

                localNodeRow

                if monitor.linkedDeviceID != nil {
                    LinearSettingsDivider(inset: 54)
                    LinearSettingsRow(
                        title: monitor.linkedDeviceName ?? "已连接设备",
                        icon: "link",
                        meta: monitor.runtimeStatus.connection
                    ) {
                        LinearPillButton(title: "断开") {
                            monitor.disconnectPairedDevice()
                        }
                    }
                }

                if !devices.paired.isEmpty {
                    ForEach(devices.paired) { device in
                        LinearSettingsDivider(inset: 54)
                        deviceRow(device)
                    }
                }

                if !devices.nearby.isEmpty {
                    ForEach(devices.nearby) { device in
                        LinearSettingsDivider(inset: 54)
                        deviceRow(device)
                    }
                }

                if devices.paired.isEmpty && devices.nearby.isEmpty {
                    LinearSettingsDivider(inset: 54)
                    Text("暂无已配对或局域网发现的设备")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
            }
        }
    }

    private var isManualModeOnly: Bool {
        monitor.linkedDeviceID == nil && !monitor.endpointText.isEmpty
    }

    private var localNodeRow: some View {
        let suppressedInManual: Bool = {
            guard isManualModeOnly else { return false }
            switch nodeService.state {
            case .requiresApproval(_), .failed(_), .notInstalled, .disabled: return true
            default: return false
            }
        }()

        let badgeColor: Color = {
            if suppressedInManual { return DS.Palette.textTertiary }
            switch nodeService.state {
            case .running: return DS.Palette.success
            case .degraded(_): return DS.Palette.warning
            case .failed(_), .requiresApproval(_): return DS.Palette.error
            default: return DS.Palette.textTertiary
            }
        }()

        return LinearSettingsRow(
            title: "此 Mac · Loop 节点服务",
            icon: "desktopcomputer",
            statusColor: suppressedInManual ? nil : badgeColor,
            badge: suppressedInManual ? "手动连接模式" : nodeService.state.label,
            badgeColor: badgeColor
        ) {
            if !suppressedInManual {
                switch nodeService.state {
                case .running:
                    LinearPillButton(title: "停用") { nodeService.disable() }
                case .degraded(_):
                    LinearPillButton(title: "刷新") { nodeService.refresh() }
                case .requiresApproval(_), .failed(_), .disabled, .notInstalled:
                    LinearPillButton(title: nodeService.state == .notInstalled ? "启用" : "重试", style: .primary) {
                        nodeService.installAndEnable()
                    }
                case .starting:
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    private func deviceRow(_ device: NearbyDevice) -> some View {
        LinearSettingsRow(
            title: device.displayName,
            icon: "laptopcomputer",
            meta: deviceStatus(device),
            statusColor: device.identityMismatch ? DS.Palette.error : (device.online ? DS.Palette.success : DS.Palette.textTertiary),
            badgeColor: device.identityMismatch ? DS.Palette.error : DS.Palette.textTertiary
        ) {
            HStack(spacing: 8) {
                if devices.busyDeviceID == device.id {
                    ProgressView().controlSize(.small)
                } else if monitor.linkedDeviceID == device.id {
                    Text("当前连接")
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.success)
                } else {
                    LinearPillButton(
                        title: device.paired ? "连接" : "配对",
                        style: device.paired ? .secondary : .primary,
                        disabled: !device.online || device.identityMismatch || devices.busyDeviceID != nil || (!device.paired && !devices.backendReady)
                    ) {
                        devices.clearError()
                        if device.paired {
                            devices.connect(device, monitor: monitor)
                        } else {
                            pin = ""
                            pairing = device
                        }
                    }
                }

                if device.paired {
                    LinearIconButton(
                        systemImage: "trash",
                        destructive: true,
                        disabled: devices.busyDeviceID != nil,
                        help: "移除配对"
                    ) {
                        forgetting = device
                    }
                }
            }
        }
    }

    private func deviceStatus(_ device: NearbyDevice) -> String {
        if device.identityMismatch { return "设备身份已变更" }
        if devices.busyDeviceID == device.id { return devices.phase ?? "连接中…" }
        if monitor.linkedDeviceID == device.id { return monitor.runtimeStatus.connection }
        return device.online ? (device.paired ? "在线" : "可配对") : "离线"
    }
}

struct PairDeviceModalView: View {
    let device: NearbyDevice
    @ObservedObject var monitor: MonitorStore
    @ObservedObject var devices: DeviceConnectionStore
    @Binding var pin: String
    let onClose: () -> Void

    private var alreadyPaired: Bool {
        devices.paired.contains { $0.id == device.id }
    }

    private var busy: Bool {
        devices.busyDeviceID != nil
    }

    var body: some View {
        LinearSettingsModal(
            title: "\(alreadyPaired ? "连接" : "配对") \(device.displayName)",
            width: 400,
            onClose: onClose
        ) {
            if !alreadyPaired {
                LinearModalCard {
                    LinearModalFieldRow(label: "配对码") {
                        LinearInlineSecureField(placeholder: "4 位数字", text: $pin, width: 140) {
                            connectDevice()
                        }
                        .disabled(busy)
                        .onChange(of: pin) { _, value in
                            pin = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                        }
                    }
                }
            }

            if let phase = devices.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).scaleEffect(0.75)
                    Text(phase)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
            }

            if let error = devices.error {
                Text(error)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }
        } footerTrailing: {
            LinearPillButton(title: "取消", action: onClose)
            LinearPillButton(
                title: alreadyPaired ? "连接" : "确认配对",
                style: .primary,
                disabled: (!alreadyPaired && pin.count != 4) || busy
            ) {
                connectDevice()
            }
        }
    }

    private func connectDevice() {
        guard (alreadyPaired || pin.count == 4), devices.busyDeviceID == nil else { return }
        devices.connect(device, pin: alreadyPaired ? nil : pin, monitor: monitor)
        pin = ""
    }
}

struct ForgetDeviceModalView: View {
    let device: NearbyDevice
    @ObservedObject var monitor: MonitorStore
    @ObservedObject var devices: DeviceConnectionStore
    let onClose: () -> Void

    var body: some View {
        LinearSettingsModal(
            title: "移除 \(device.displayName)？",
            width: 380,
            onClose: onClose
        ) {
            EmptyView()
        } footerTrailing: {
            LinearPillButton(title: "取消", action: onClose)
            LinearPillButton(title: "移除配对", style: .destructive) {
                let target = device
                onClose()
                Task { await devices.forget(target, monitor: monitor) }
            }
        }
    }
}
