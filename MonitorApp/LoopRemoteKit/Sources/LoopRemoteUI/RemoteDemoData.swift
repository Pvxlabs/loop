import Foundation
import LoopCore

/// Realistic multi-node synthetic fixtures for previewing `LoopRemote` without a live Hub,
/// including `loop-exp` experiment telemetry, `loop-job` ops jobs, and Markdown tables.
enum RemoteDemoData {
    static func nodesSnapshot(activeCount: Int = 5) -> RemoteNodesSnapshot {
        let now = ISO8601DateFormatter().string(from: Date())
        let p620Active = max(1, activeCount - 2)
        let imacActive = activeCount >= 2 ? 1 : 0
        let airActive = activeCount >= 4 ? 1 : 0
        return RemoteNodesSnapshot(
            observedAt: now,
            onlineCount: 3,
            offlineCount: 0,
            totalActiveCount: activeCount,
            totalQueuedCount: 0,
            nodes: [
                RemoteNodeSummary(
                    node: "p620",
                    host: "workstation-p620",
                    online: true,
                    activeCount: p620Active,
                    queuedCount: 0,
                    maxConcurrent: 4,
                    observedAt: now,
                    error: nil
                ),
                RemoteNodeSummary(
                    node: "imac",
                    host: "imac",
                    online: true,
                    activeCount: imacActive,
                    queuedCount: 0,
                    maxConcurrent: 4,
                    observedAt: now,
                    error: nil
                ),
                RemoteNodeSummary(
                    node: "air",
                    host: "air",
                    online: true,
                    activeCount: airActive,
                    queuedCount: 0,
                    maxConcurrent: 4,
                    observedAt: now,
                    error: nil
                ),
            ]
        )
    }

    static func initialTasks() -> (active: [ObservedTask], recent: [ObservedTask]) {
        let now = Date()
        let isoNow = ISO8601DateFormatter().string(from: now)

        // Rich `loop-exp` experiment job for LP-1814
        let v114ExpJob = ManagedJob(
            jobRef: "exp_v114_ablation",
            name: "LeadMM v114 2.5ms 消融矩阵",
            command: "loop-exp run --suite leadmm_v114 --latencies 1.2ms,2.5ms --workers 48",
            state: "COMPLETED",
            pid: 48219,
            exitCode: 0,
            cpuPct: 3840.0,
            rssBytes: 24_800_000_000,
            ioReadBps: 842_000_000,
            ioWriteBps: 118_000_000,
            elapsedSeconds: 412,
            params: .object([
                "kind": .string("experiment"),
                "git_sha": .string("9724a5e9"),
                "strategy_tag": .string("leadmm-v114"),
            ]),
            progress: .object([
                "done": .number(6),
                "total": .number(6),
                "active_workers": .number(48),
                "max_workers": .number(48),
                "lanes": .array([
                    laneObj(id: "b0-12", label: "B0_Control @1.2ms", bp: 0.94, usd: 412, fills: 5120, gate: "PASS"),
                    laneObj(id: "b0-25", label: "B0_Control @2.5ms", bp: 0.61, usd: 268, fills: 4812, gate: "MARGINAL"),
                    laneObj(id: "b1-12", label: "B1_QueueGuard @1.2ms", bp: 1.28, usd: 540, fills: 4650, gate: "PASS"),
                    laneObj(id: "b1-25", label: "B1_QueueGuard @2.5ms", bp: 0.98, usd: 406, fills: 4410, gate: "PASS"),
                    laneObj(id: "b2-12", label: "B2_ToxShield @1.2ms", bp: 1.76, usd: 695, fills: 4390, gate: "PASS"),
                    laneObj(id: "b2-25", label: "B2_ToxShield @2.5ms", bp: 1.42, usd: 574, fills: 4138, gate: "PASS"),
                ]),
            ]),
            metrics: .object([
                "net_bp": .number(1.42),
                "net_usd": .number(574.20),
                "maker_pct": .number(94.6),
                "fills": .number(4138),
                "boot_p05": .number(0.74),
                "best_arm": .string("B2_ToxShield"),
                "gates": .object([
                    "status": .string("PASS"),
                    "passed": .number(5),
                    "failed": .number(0),
                ]),
                "equity_curve": .array([
                    .number(0.0), .number(0.18), .number(0.31), .number(0.24),
                    .number(0.52), .number(0.68), .number(0.61), .number(0.89),
                    .number(1.04), .number(0.97), .number(1.18), .number(1.31),
                    .number(1.27), .number(1.42),
                ]),
                "anomalies": .array([
                    .object([
                        "label": .string("Fills -14% vs B0_Control"),
                        "severity": .string("warn"),
                    ]),
                ]),
            ]),
            expectedArtifacts: [
                ManagedJobArtifact(path: "/lab/exp/v114/summary.parquet", exists: true, bytes: 18_420_000, ok: true),
                ManagedJobArtifact(path: "/lab/exp/v114/markout.json", exists: true, bytes: 412_000, ok: true),
            ],
            logTail: """
            [12:10:04] ✓ cargo test --release --test markout_ablation (18 passed)
            [12:10:19] arm=B0_Control   @2.5ms  net_bp=+0.61  fills=4,812  boot_p05=+0.18
            [12:10:31] arm=B1_QueueGuard @2.5ms net_bp=+0.98  fills=4,410  boot_p05=+0.49
            [12:10:42] arm=B2_ToxShield @2.5ms  net_bp=+1.42  fills=4,138  boot_p05=+0.74
            [12:10:55] ✓ All 5 Stage-2 advisory gates PASSED
            """,
            updatedAt: isoNow
        )

        let oosOpsJob = ManagedJob(
            jobRef: "job_oos_parquet",
            name: "14d Parquet 盘口快照预热",
            command: "orion-data warmup --days 14 --symbols 59",
            state: "COMPLETED",
            pid: 47912,
            exitCode: 0,
            cpuPct: 620.0,
            rssBytes: 4_200_000_000,
            ioReadBps: 1_240_000_000,
            ioWriteBps: 42_000_000,
            elapsedSeconds: 86,
            logTail: """
            [12:04:11] Warming /hot/parquet/2026-12 (59 symbols)
            [12:05:37] ✓ 59/59 symbols page-cached (1.24 GB/s)
            """,
            updatedAt: isoNow
        )

        let waitingP620 = makeTask(
            taskRef: "LP-1814",
            title: "LeadMM v114 2.5ms 盘口逆向选择消融验收",
            host: "workstation-p620",
            provider: "claude",
            state: "ACTIVE",
            stage: "WAITING_INPUT",
            activity: "Waiting for operator decision on Stage-2 arm promotion",
            updatedAt: now.addingTimeInterval(-95),
            progressPercent: 78,
            blocker: Blocker(
                code: "STAGE_2_GATE",
                message: "B2_ToxShield 在 2.5ms 下 `net_bp` 达到 **+1.42 bp**（`boot_p05` +0.74 bp），但成交量下降 14%，请选择下一步推进方案。"
            ),
            pendingQuestion: PendingQuestion(
                question: "B2_ToxShield 已跑完 2.5ms 验证，是否直接推进全币种 OOS 复测？",
                header: "Stage-2 Gate",
                options: [
                    PendingQuestionOption(
                        label: "推进全币种 OOS 复测 (Recommended)",
                        description: "保留当前阈值，在 P620 48 核跑完 14 天 OOS 验证"
                    ),
                    PendingQuestionOption(
                        label: "微调 ToxShield 阈值重跑 2.5ms",
                        description: "将拒单阈值放宽 15% 以恢复成交量"
                    ),
                    PendingQuestionOption(
                        label: "暂停并导出诊断报告",
                        description: "仅保留当前日志与 Markout 拆解"
                    ),
                ]
            ),
            summary: """
            ### 2.5ms Markout 拆解对比

            | Arm | @1.2ms | @2.5ms | Fills | Boot P05 | Gate |
            | --- | --- | --- | --- | --- | --- |
            | B0_Control | +0.94 bp | +0.61 bp | 4,812 | +0.18 bp | MARGINAL |
            | B1_QueueGuard | +1.28 bp | +0.98 bp | 4,410 | +0.49 bp | PASS |
            | B2_ToxShield | +1.76 bp | +1.42 bp | 4,138 | +0.74 bp | PASS |

            - **逆向选择改善**：B2_ToxShield 将 500ms markout 损耗压低 `-0.68 bp`，尾部回撤显著收敛。
            """,
            jobs: [v114ExpJob, oosOpsJob]
        )

        let waitingImac = makeTask(
            taskRef: "LP-1815",
            title: "LoopRemote Tailscale Serve 端口 18789 证书轮换确认",
            host: "imac",
            provider: "codex",
            state: "ACTIVE",
            stage: "WAITING_INPUT",
            activity: "Awaiting confirmation before reloading tailscale serve",
            updatedAt: now.addingTimeInterval(-260),
            progressPercent: 90,
            blocker: Blocker(
                code: "APPROVAL_REQUIRED",
                message: "检测到 P620 存在 1 个运行中任务，是否延后至空闲窗口执行 reload？"
            ),
            pendingQuestion: PendingQuestion(
                question: "何时执行 P620 Tailscale Serve 配置重载？",
                header: "Deployment Window",
                options: [
                    PendingQuestionOption(
                        label: "等待当前任务完成后自动重载 (Recommended)",
                        description: "零中断，不打断运行中的回测进程"
                    ),
                    PendingQuestionOption(
                        label: "保持现状，稍后手动触发",
                        description: "仅保存配置变更，不重启服务"
                    ),
                ]
            )
        )

        // Live running `loop-exp` with parallel lanes for LP-1812
        let microFmExpJob = ManagedJob(
            jobRef: "exp_microfm_v3_avx2",
            name: "MicroFM-v3 AVX2 数值对拍",
            command: "loop-exp run --suite microfm_v3_parity --threads 32",
            state: "RUNNING",
            pid: 51024,
            cpuPct: 2940.0,
            rssBytes: 16_400_000_000,
            ioReadBps: 520_000_000,
            ioWriteBps: 88_000_000,
            elapsedSeconds: 184,
            etaSeconds: 98,
            params: .object(["kind": .string("experiment"), "git_sha": .string("f0ca288")]),
            progress: .object([
                "done": .number(38),
                "total": .number(59),
                "active_workers": .number(32),
                "max_workers": .number(48),
                "lanes": .array([
                    .object(["id": .string("w0"), "group": .string("symbol"), "label": .string("BTCUSDT · fp32 vs AVX2"), "state": .string("done"), "done": .number(100), "total": .number(100)]),
                    .object(["id": .string("w1"), "group": .string("symbol"), "label": .string("ETHUSDT · fp32 vs AVX2"), "state": .string("done"), "done": .number(100), "total": .number(100)]),
                    .object(["id": .string("w2"), "group": .string("symbol"), "label": .string("SOLUSDT · fp32 vs AVX2"), "state": .string("running"), "done": .number(72), "total": .number(100)]),
                    .object(["id": .string("w3"), "group": .string("symbol"), "label": .string("XRPUSDT · fp32 vs AVX2"), "state": .string("running"), "done": .number(48), "total": .number(100)]),
                ]),
            ]),
            metrics: .object([
                "max_abs_err": .string("4.2e-6"),
                "p99_us": .string("11.8 us"),
                "symbols_ok": .number(38),
            ]),
            logTail: """
            [12:18:02] BTCUSDT max_abs_err=3.1e-6 p99=11.4us PASS
            [12:18:14] ETHUSDT max_abs_err=3.8e-6 p99=11.6us PASS
            [12:18:29] SOLUSDT 72/100 batches verified...
            """,
            updatedAt: isoNow
        )

        let runningP620 = makeTask(
            taskRef: "LP-1812",
            title: "MicroFM-v3 特征因果归一化对拍与 AVX2 导出",
            host: "workstation-p620",
            provider: "codex",
            state: "ACTIVE",
            stage: "RUNNING",
            activity: "Comparing PyTorch fp32 vs Rust AVX2 inference (<1e-5)",
            updatedAt: now.addingTimeInterval(-12),
            progressPercent: 64,
            jobs: [microFmExpJob]
        )

        let runningImac = makeTask(
            taskRef: "LP-1813",
            title: "LoopRemote iOS 客户端 Linear 级交互与视觉重构",
            host: "imac",
            provider: "pi",
            state: "ACTIVE",
            stage: "RUNNING",
            activity: "Building LoopRemote.app for iPhone 15 Pro Max",
            updatedAt: now.addingTimeInterval(-4),
            progressPercent: 82
        )

        let runningAir = makeTask(
            taskRef: "LP-1811",
            title: "REGIME-X 4 交易所 OI 与资金费率 IC 审计脚本复核",
            host: "air",
            provider: "agy",
            state: "ACTIVE",
            stage: "RUNNING",
            activity: "Validating cross-venue alignment across 59 symbols",
            updatedAt: now.addingTimeInterval(-48),
            progressPercent: 41
        )

        let doneAir = makeTask(
            taskRef: "LP-1809",
            title: "三节点 Tailscale Serve TLS 连通性巡检",
            host: "air",
            provider: "agy",
            state: "COMPLETED",
            stage: "COMPLETED",
            activity: "All 3 nodes reachable over tailnet HTTPS",
            updatedAt: now.addingTimeInterval(-1420),
            progressPercent: 100,
            summary: """
            | Node | Endpoint | RTT | Status |
            | --- | --- | --- | --- |
            | p620 | :18789 HTTPS | 4.2 ms | PASS |
            | imac | Tailnet Relay | 12.6 ms | PASS |
            | air | Tailnet Relay | 16.8 ms | PASS |

            三节点联邦心跳全部正常，零丢包。
            """
        )

        let doneP620 = makeTask(
            taskRef: "LP-1806",
            title: "Parquet 录波缺口扫描与 /hot 分区水位回收",
            host: "workstation-p620",
            provider: "claude",
            state: "COMPLETED",
            stage: "COMPLETED",
            activity: "Reclaimed 84.2 GB on /hot",
            updatedAt: now.addingTimeInterval(-5400),
            progressPercent: 100,
            summary: "已完成近 7 天 59 标的录波完整性体检，零缺口；归档冷数据至 `/cold` 后 `/hot` 使用率降至 **58%**。"
        )

        let doneImac = makeTask(
            taskRef: "LP-1802",
            title: "LoopCore 跨平台模型抽取与 258 项单元测试回归",
            host: "imac",
            provider: "claude",
            state: "COMPLETED",
            stage: "COMPLETED",
            activity: "258/258 tests passed in 0.01s",
            updatedAt: now.addingTimeInterval(-11200),
            progressPercent: 100,
            summary: "已完成 `LoopCore` 与 `LoopRemoteUI` 双端解耦，`source-policy` 校验通过。"
        )

        return (
            active: [waitingP620, waitingImac, runningP620, runningImac, runningAir],
            recent: [doneAir, doneP620, doneImac]
        )
    }

    static func sampleCruiseSnapshot() -> CruiseStateSnapshot {
        let iso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-900))
        return CruiseStateSnapshot(
            schemaVersion: "1",
            config: CruiseConfig(
                autoIdleEnabled: true,
                frequency: "hourly",
                idleThresholdMinutes: 30,
                maxProposalsPerRun: 2
            ),
            proposals: [
                CruiseProposal(
                    id: "prop_demo_1",
                    capsuleId: "strategy-dev",
                    capsuleName: "策略研发",
                    title: "复测 LeadMM v114 2.5ms 盘口逆向选择 OOS 窗口",
                    proposalType: "策略验证",
                    impact: "当前 B2_ToxShield 在 2.5ms 下 net_bp 达 +1.42 bp，建议自动补跑 14 天 OOS 盲测以锁定 Q4 门禁。",
                    whyNow: "Stage-2 消融刚通过全部 5 项门禁，P620 当前空闲算力充足。",
                    actionPrompt: "在 P620 上对 LeadMM v114 B2_ToxShield 执行 14 天全币种 OOS 盲测并输出 Q4 门禁报告。",
                    status: "pending",
                    createdAt: iso
                ),
                CruiseProposal(
                    id: "prop_demo_2",
                    capsuleId: "infra-ops",
                    capsuleName: "数据与运维",
                    title: "清理 /hot 过期 Parquet 缓存并校验三节点同步水位",
                    proposalType: "运维巡检",
                    impact: "预计可回收 42 GB NVMe 空间，确保夜间录波与多核回测零 I/O 抖动。",
                    whyNow: "/hot 分区过去 48 小时写入量上升，接近警戒水位。",
                    actionPrompt: "扫描 P620 /hot 分区冷数据并安全归档至 /cold，随后核查三节点引擎心跳与内存水位。",
                    status: "pending",
                    createdAt: iso
                ),
            ],
            lastRuns: [
                "auto": CruiseRunStatus(
                    ranAt: iso,
                    status: "ok",
                    summary: "扫描 3 个记忆体，生成 2 条高优先级提案",
                    proposalCount: 2
                ),
            ]
        )
    }

    private static func laneObj(
        id: String,
        label: String,
        bp: Double,
        usd: Double,
        fills: Int,
        gate: String
    ) -> JSONValue {
        .object([
            "id": .string(id),
            "group": .string("arm"),
            "label": .string(label),
            "state": .string("done"),
            "done": .number(100),
            "total": .number(100),
            "metrics": .object([
                "net_bp": .number(bp),
                "net_usd": .number(usd),
                "fills": .number(Double(fills)),
                "gate": .string(gate),
            ]),
        ])
    }

    static func samplePane(for taskRef: String) -> RemotePaneSnapshot {
        let content = """
        [loop-engine] session=\(taskRef) mode=tmux
        [12:10:04] ✓ cargo test --release --test markout_ablation (18 passed)
        [12:10:19] arm=B0_Control   @2.5ms  net_bp=+0.61  fills=4,812  boot_p05=+0.18
        [12:10:42] arm=B2_ToxShield @2.5ms  net_bp=+1.42  fills=4,138  boot_p05=+0.74
        [12:11:02] ▸ Waiting for operator input (Stage-2 Gate)...
        """
        return RemotePaneSnapshot(
            taskRef: taskRef,
            session: "loop-\(taskRef)",
            alive: true,
            paneCurrentCommand: "claude",
            captured: content,
            lines: 6,
            node: "p620"
        )
    }

    static func sampleActivity(for taskRef: String, executionRef: String) -> RemoteActivityPage {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return RemoteActivityPage(
            taskRef: taskRef,
            executionRef: executionRef,
            observedAt: ISO8601DateFormatter().string(from: Date()),
            availability: "AVAILABLE",
            items: [
                RemoteActivityMessage(
                    id: "m1",
                    ordinal: 1,
                    timestampMs: nowMs - 45_000,
                    kind: "user",
                    text: "排查并修复三处标度与单边撤单缺陷，跑完回归单测",
                    role: "user",
                    itemType: "message"
                ),
                RemoteActivityMessage(
                    id: "m2",
                    ordinal: 2,
                    timestampMs: nowMs - 38_000,
                    kind: "feedback",
                    text: "**Plan** · 2/3 steps\n- [x] 核对盘口标度归一化与撤单状态机\n- [/] 运行 AVX2 与撮合回归测试\n- [ ] 输出对拍验收报告",
                    itemType: "tool_call"
                ),
                RemoteActivityMessage(
                    id: "m3",
                    ordinal: 3,
                    timestampMs: nowMs - 25_000,
                    kind: "feedback",
                    text: "Read src/quote_engine.rs",
                    itemType: "tool_call",
                    toolName: "view_file"
                ),
                RemoteActivityMessage(
                    id: "m4",
                    ordinal: 4,
                    timestampMs: nowMs - 14_000,
                    kind: "feedback",
                    text: "**Tool result**\n\n> raw output hidden",
                    itemType: "tool_result"
                ),
                RemoteActivityMessage(
                    id: "m5",
                    ordinal: 5,
                    timestampMs: nowMs - 6_000,
                    kind: "feedback",
                    text: "Ran cargo test --release --lib",
                    itemType: "tool_call",
                    toolName: "bash"
                ),
            ],
            nextCursor: "demo_cursor_5",
            hasMore: false
        )
    }

    static func makeTask(
        taskRef: String,
        title: String,
        host: String,
        provider: String,
        state: String,
        stage: String,
        activity: String,
        updatedAt: Date,
        progressPercent: Double? = nil,
        blocker: Blocker? = nil,
        pendingQuestion: PendingQuestion? = nil,
        summary: String? = nil,
        jobs: [ManagedJob] = []
    ) -> ObservedTask {
        let iso = ISO8601DateFormatter().string(from: updatedAt)
        let finalResult: FinalResult? = summary.map {
            FinalResult(
                executionRef: "exe_\(taskRef)",
                status: state,
                summary: $0,
                validation: nil,
                blockers: nil,
                nextState: nil,
                receivedAt: iso,
                changedFiles: nil,
                textTruncated: false,
                redaction: "none"
            )
        }
        return ObservedTask(
            schemaVersion: "1",
            taskRef: taskRef,
            executionRef: "exe_\(taskRef)",
            project: "loop",
            title: title,
            host: host,
            state: state,
            stage: stage,
            executionState: state,
            executionStage: stage,
            model: ModelIdentity(logical: provider, resolved: provider),
            reasoning: "high",
            currentActivity: CurrentActivity(kind: stage.lowercased(), label: activity, observedAt: iso),
            blocker: blocker,
            timestamps: TaskTimestamps(
                createdAt: iso,
                updatedAt: iso,
                lastProgressAt: iso,
                startedAt: iso,
                completedAt: state == "COMPLETED" ? iso : nil,
                observedAt: iso
            ),
            elapsedSeconds: 412,
            codexRunning: state == "ACTIVE",
            retryRequired: false,
            mutationBoundary: MutationBoundary(
                observerReadOnly: false,
                allowedActions: ["send_input", "cancel"],
                executionOperationClasses: nil,
                executionSurface: "tmux",
                authorityStatus: "ok"
            ),
            routing: Routing(
                host: RouteComponent(identifier: host, status: "resolved"),
                surface: RouteComponent(identifier: "tmux", status: "resolved"),
                provider: RouteComponent(identifier: provider, status: "resolved"),
                transport: RouteComponent(identifier: "https", status: "resolved")
            ),
            phases: [],
            progressPercent: progressPercent,
            progressBasis: "reported",
            recentEvents: EventPage(
                schemaVersion: nil,
                taskRef: taskRef,
                observedAt: iso,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "recent"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: finalResult,
            artifacts: [],
            artifactsStatus: "none",
            menuState: state.lowercased(),
            pendingQuestion: pendingQuestion,
            jobs: jobs
        )
    }
}
