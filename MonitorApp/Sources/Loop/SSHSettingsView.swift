import SwiftUI

struct SSHSettingsView: View {
    @ObservedObject var monitor: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @StateObject private var devices = DeviceConnectionStore()
    @StateObject private var nodeService = NodeServiceController()

    @State private var modalOpen = false
    @State private var editingID: String?
    @State private var alias = ""
    @State private var hostname = ""
    @State private var user = ""
    @State private var portText = "22"
    @State private var identityFile = "~/.ssh/id_ed25519"
    @State private var workspaceRoot = "/work/dev"
    @State private var writeToSSHConfig = true
    @State private var modalError: String?

    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var lastProbe: HostProbeResult?

    @State private var devicesExpanded = false
    @State private var pairing: NearbyDevice?
    @State private var forgetting: NearbyDevice?
    @State private var pin = ""

    var body: some View {
        LinearSettingsPage(title: "SSH 与设备") {
            HStack(spacing: 8) {
                LinearPillButton(title: "同步配置", systemImage: "arrow.clockwise") {
                    dispatch.mergeDiscoveredSSHConfig()
                    feedbackIsError = false
                    feedback = "已同步 ~/.ssh/config"
                }
                LinearPillButton(title: "新增主机", systemImage: "plus", style: .primary) {
                    resetForm()
                    modalOpen = true
                }
            }
        } content: {
            if let feedback {
                Text(feedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(feedbackIsError ? DS.Palette.error : DS.Palette.success)
            }

            LinearSettingsSection("已配置") {
                if dispatch.hosts.isEmpty {
                    HStack(spacing: 12) {
                        Text("暂无 SSH 主机")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textTertiary)
                        Spacer()
                        LinearPillButton(title: "新增主机", systemImage: "plus") {
                            resetForm()
                            modalOpen = true
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                } else {
                    ForEach(Array(dispatch.hosts.enumerated()), id: \.element.id) { idx, host in
                        if idx > 0 { LinearSettingsDivider(inset: 54) }
                        SSHHostListRow(
                            host: host,
                            statusColor: statusColor(for: host),
                            isProbing: dispatch.probingHostID == host.id,
                            onProbe: {
                                Task {
                                    let res = await dispatch.probeHost(host)
                                    lastProbe = res
                                    feedbackIsError = !res.sshReachable
                                    feedback = res.sshReachable ? "\(host.alias) 连通正常" : res.detail
                                }
                            },
                            onManage: {
                                loadIntoForm(host)
                                modalOpen = true
                            }
                        )
                    }
                }
            }

            if let probe = lastProbe {
                LinearSettingsSection("最近检测") {
                    HStack(spacing: 14) {
                        probeBadge("SSH", ok: probe.sshReachable)
                        probeBadge("Engine", ok: probe.mcpReady && probe.engineReady)
                        probeBadge("tmux", ok: probe.tmuxReady)
                        probeBadge(
                            probe.availableCLIs.isEmpty
                                ? "CLI"
                                : probe.availableCLIs.map(CLIProviderOption.displayName(for:)).joined(separator: " / "),
                            ok: !probe.availableCLIs.isEmpty
                        )
                        Spacer(minLength: 0)
                        if !probe.projects.isEmpty {
                            Text("\(probe.projects.count) 个仓库")
                                .font(DS.Font.mono(10.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 46)
                }
            }

            PairedDevicesSectionView(
                monitor: monitor,
                devices: devices,
                nodeService: nodeService,
                expanded: $devicesExpanded,
                pairing: $pairing,
                forgetting: $forgetting,
                pin: $pin
            )
        }
        .linearModal(isPresented: $modalOpen, onDismiss: { resetForm() }) {
            hostEditorModal
        }
        .linearModal(item: $pairing, onDismiss: {
            pin = ""
            devices.cancel()
        }) { device in
            PairDeviceModalView(
                device: device,
                monitor: monitor,
                devices: devices,
                pin: $pin,
                onClose: {
                    pin = ""
                    devices.cancel()
                    pairing = nil
                }
            )
        }
        .linearModal(item: $forgetting) { device in
            ForgetDeviceModalView(
                device: device,
                monitor: monitor,
                devices: devices,
                onClose: { forgetting = nil }
            )
        }
        .onChange(of: devices.connectedDeviceID) { _, id in
            if let device = pairing, id == device.id {
                pin = ""
                pairing = nil
            }
        }
        .task {
            if monitor.linkedDeviceID != nil {
                devicesExpanded = true
            }
            nodeService.refresh()
            await devices.scan()
        }
        .task(id: devicesExpanded) {
            guard devicesExpanded else { return }
            while !Task.isCancelled {
                nodeService.refresh()
                await devices.scan()
                try? await Task.sleep(nanoseconds: 8_000_000_000)
            }
        }
    }

    private var hostEditorModal: some View {
        let isEditing = editingID != nil
        let isAliasEmpty = alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return LinearSettingsModal(
            title: isEditing ? alias : "新增 SSH 主机",
            width: 470,
            onClose: {
                modalOpen = false
                resetForm()
            }
        ) {
            if !isEditing {
                HStack {
                    Spacer()
                    LinearPillButton(title: "P620 模板") {
                        fillP620Template()
                    }
                }
            }

            LinearModalCard {
                LinearModalFieldRow(label: "别名") {
                    LinearInlineField(placeholder: "p620", text: $alias, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "主机地址") {
                    LinearInlineField(placeholder: "workstation-p620.tail691100.ts.net", text: $hostname, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "用户名与端口") {
                    HStack(spacing: 8) {
                        LinearInlineField(placeholder: "默认用户", text: $user, mono: true, width: 176)
                        LinearInlineField(placeholder: "22", text: $portText, mono: true, width: 72)
                    }
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "私钥路径") {
                    LinearInlineField(placeholder: "~/.ssh/id_ed25519", text: $identityFile, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "项目根目录") {
                    LinearInlineField(placeholder: "/work/dev", text: $workspaceRoot, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "写入 ~/.ssh/config") {
                    Toggle("写入 ~/.ssh/config", isOn: $writeToSSHConfig)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                }
            }

            if let modalError {
                Text(modalError)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }
        } footerLeading: {
            if let editingID {
                LinearPillButton(title: "删除", style: .destructive) {
                    dispatch.removeHost(id: editingID)
                    feedbackIsError = false
                    feedback = "已移除 \(alias)"
                    modalOpen = false
                    resetForm()
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") {
                modalOpen = false
                resetForm()
            }
            LinearPillButton(title: "保存", disabled: isAliasEmpty) {
                saveOnly()
            }
            LinearPillButton(
                title: "保存并检测",
                style: .primary,
                disabled: isAliasEmpty || dispatch.probingHostID != nil
            ) {
                saveAndProbe()
            }
        }
    }

    private func probeBadge(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(ok ? DS.Palette.success : DS.Palette.error)
            Text(title)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
        }
    }

    private func statusColor(for host: SSHHostProfile) -> Color {
        guard let reachable = host.isReachable else { return DS.Palette.unknown }
        return reachable ? DS.Palette.success : DS.Palette.error
    }

    private func loadIntoForm(_ host: SSHHostProfile) {
        editingID = host.id
        alias = host.alias
        hostname = host.hostname
        user = host.user
        portText = "\(host.port)"
        identityFile = host.identityFile
        workspaceRoot = host.workspaceRoot
        modalError = nil
    }

    private func fillP620Template() {
        editingID = nil
        alias = "p620"
        hostname = "workstation-p620.tail691100.ts.net"
        user = NSUserName()
        portText = "22"
        identityFile = "~/.ssh/id_ed25519"
        workspaceRoot = "/work/dev"
        writeToSSHConfig = true
        modalError = nil
    }

    private func resetForm() {
        editingID = nil
        alias = ""
        hostname = ""
        user = ""
        portText = "22"
        identityFile = "~/.ssh/id_ed25519"
        workspaceRoot = "/work/dev"
        modalError = nil
    }

    private func buildProfile() -> SSHHostProfile {
        SSHHostProfile(
            id: editingID ?? "ssh:\(alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())",
            alias: alias,
            hostname: hostname,
            user: user,
            port: Int(portText.trimmingCharacters(in: .whitespaces)) ?? 22,
            identityFile: identityFile,
            workspaceRoot: workspaceRoot
        )
    }

    private func saveOnly() {
        let profile = buildProfile()
        do {
            try dispatch.saveHost(profile, writeToSSHConfig: writeToSSHConfig)
            feedbackIsError = false
            feedback = "已保存 \(profile.alias)"
            modalOpen = false
            resetForm()
        } catch {
            modalError = error.localizedDescription
        }
    }

    private func saveAndProbe() {
        let profile = buildProfile()
        do {
            try dispatch.saveHost(profile, writeToSSHConfig: writeToSSHConfig)
            dispatch.selectedTarget = .ssh(alias: profile.alias)
            feedbackIsError = false
            feedback = "正在检测 \(profile.alias)…"
            modalOpen = false
            resetForm()
            Task {
                let res = await dispatch.probeHost(profile)
                lastProbe = res
                feedbackIsError = !res.sshReachable
                feedback = res.sshReachable ? "\(profile.alias) 连通正常" : res.detail
            }
        } catch {
            modalError = error.localizedDescription
        }
    }
}

private struct SSHHostListRow: View {
    let host: SSHHostProfile
    let statusColor: Color
    let isProbing: Bool
    let onProbe: () -> Void
    let onManage: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: onManage) {
                HStack(alignment: .center, spacing: 12) {
                    LinearRowIcon(systemImage: "server.rack", hovered: hovering)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                        Text(host.alias)
                            .interfaceFont(size: 13, weight: .medium)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        if !host.availableCLIs.isEmpty {
                            Text(host.availableCLIs.map(CLIProviderOption.displayName(for:)).joined(separator: " / "))
                                .font(DS.Font.mono(10))
                                .foregroundStyle(DS.Palette.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 10)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            HStack(spacing: 10) {
                LinearPillButton(title: isProbing ? "检测中…" : "检测", disabled: isProbing) {
                    onProbe()
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering ? DS.Palette.textSecondary : DS.Palette.textTertiary)
                    .onTapGesture { onManage() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 50)
        .background(Color.primary.opacity(hovering ? 0.035 : 0))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}
