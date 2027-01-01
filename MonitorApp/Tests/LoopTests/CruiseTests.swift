import Foundation
import XCTest
@testable import Loop

final class CruiseTests: XCTestCase {
    func testCruiseSnapshotDecodesSnakeCaseKernelPayload() throws {
        let json = """
        {
          "schema_version": "1",
          "config": {
            "auto_idle_enabled": true,
            "frequency": "hourly",
            "idle_threshold_minutes": 60,
            "max_proposals_per_run": 5
          },
          "proposals": [
            {
              "id": "crp_abc123",
              "capsule_id": "strategy-dev",
              "capsule_name": "策略研发",
              "title": "ORION Stage 4 跨标的微秒延迟基线",
              "why_now": "当前主线卡在跨标的延迟抖动诊断",
              "action_prompt": "只读检查 ORION Stage 4 延迟采样日志",
              "demo_hint": "loop-job run 50ms 延迟直方图",
              "status": "pending",
              "created_at": "2026-12-11T03:00:00Z",
              "decided_at": null,
              "dismiss_reason": null
            }
          ],
          "last_runs": {
            "strategy-dev": {
              "ran_at": "2026-12-11T03:00:00Z",
              "status": "ok",
              "summary": "生成 1 条演进建议",
              "proposal_count": 1
            }
          }
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snap = try decoder.decode(CruiseStateSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snap.schemaVersion, "1")
        XCTAssertTrue(snap.config.autoIdleEnabled)
        XCTAssertEqual(snap.config.frequency, "hourly")
        XCTAssertEqual(snap.config.idleThresholdMinutes, 60)
        XCTAssertEqual(snap.config.maxProposalsPerRun, 2) // clamped to 1...2

        XCTAssertEqual(snap.proposals.count, 1)
        let prop = snap.proposals[0]
        XCTAssertEqual(prop.id, "crp_abc123")
        XCTAssertEqual(prop.capsuleId, "strategy-dev")
        XCTAssertEqual(prop.capsuleName, "策略研发")
        XCTAssertEqual(prop.demoHint, "loop-job run 50ms 延迟直方图")
        XCTAssertEqual(prop.status, "pending")

        let run = snap.lastRuns["strategy-dev"]
        XCTAssertNotNil(run)
        XCTAssertEqual(run?.status, "ok")
        XCTAssertEqual(run?.proposalCount, 1)
    }

    func testCruiseConfigDefaultsAndSnakeCaseEncoding() throws {
        let def = CruiseConfig.defaultConfig
        XCTAssertFalse(def.autoIdleEnabled)
        XCTAssertEqual(def.frequency, "manual")
        XCTAssertEqual(def.idleThresholdMinutes, 30)
        XCTAssertEqual(def.maxProposalsPerRun, 2)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(def)
        let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(dict?["auto_idle_enabled"] as? Bool, false)
        XCTAssertEqual(dict?["frequency"] as? String, "manual")
        XCTAssertEqual(dict?["idle_threshold_minutes"] as? Int, 30)
        XCTAssertEqual(dict?["max_proposals_per_run"] as? Int, 2)
    }

    func testMemoryCapsuleDecodesWithAndWithoutPreferenceSignals() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let legacyJSON = """
        {
          "id": "loop-dev",
          "name": "Loop 开发",
          "icon": "arrow.triangle.2.circlepath",
          "origin": "builtin",
          "description": "LOOP 引擎",
          "repos": ["loop"],
          "memory_projects": ["loop"],
          "mcps": ["loop"],
          "use_count": 3,
          "updated_at": "2026-12-11T00:00:00Z"
        }
        """
        let legacy = try decoder.decode(MemoryCapsule.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.preferenceSignals, CapsulePreferences())

        let withPrefsJSON = """
        {
          "id": "loop-dev",
          "name": "Loop 开发",
          "icon": "arrow.triangle.2.circlepath",
          "origin": "builtin",
          "description": "LOOP 引擎",
          "preference_signals": {
            "liked": ["极简卡片"],
            "disliked": ["冗余弹窗"]
          }
        }
        """
        let withPrefs = try decoder.decode(MemoryCapsule.self, from: Data(withPrefsJSON.utf8))
        XCTAssertEqual(withPrefs.preferenceSignals.liked, ["极简卡片"])
        XCTAssertEqual(withPrefs.preferenceSignals.disliked, ["冗余弹窗"])
    }

    @MainActor
    func testAutoPendingCruiseProposalsAndActivationToggle() async throws {
        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy))
        XCTAssertFalse(store.isCruiseActiveOrRunning)
        XCTAssertTrue(store.pendingCruiseProposals(for: "auto").isEmpty)

        let json = """
        {
          "schema_version": "1",
          "config": {
            "auto_idle_enabled": false,
            "frequency": "manual",
            "idle_threshold_minutes": 30,
            "max_proposals_per_run": 2
          },
          "proposals": [
            {
              "id": "crp_1",
              "capsule_id": "loop-dev",
              "capsule_name": "Loop 开发",
              "title": "极简 Safari 巡航状态校验",
              "why_now": "Auto 模式下应展示所有待决策提案",
              "action_prompt": "检查 Cruise 同步",
              "status": "pending",
              "created_at": "2026-12-11T04:00:00Z"
            },
            {
              "id": "crp_2",
              "capsule_id": "strategy-dev",
              "capsule_name": "策略研发",
              "title": "忽略的已处理提案",
              "why_now": "不应出现",
              "action_prompt": "ignore",
              "status": "dismissed",
              "created_at": "2026-12-11T03:00:00Z"
            }
          ],
          "last_runs": {}
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snap = try decoder.decode(CruiseStateSnapshot.self, from: Data(json.utf8))

        store.applyCruiseSnapshotForTesting(snap)

        XCTAssertEqual(store.pendingCruiseProposals(for: "auto").map(\.id), ["crp_1"])
        XCTAssertEqual(store.pendingCruiseProposals(for: "").map(\.id), ["crp_1"])
        XCTAssertEqual(store.pendingCruiseProposals(for: "loop-dev").map(\.id), ["crp_1"])
        XCTAssertTrue(store.pendingCruiseProposals(for: "strategy-dev").isEmpty)

        store.toggleCruiseActivation(capsuleID: "auto")
        XCTAssertTrue(store.cruiseActivated)
        XCTAssertTrue(store.isCruiseActiveOrRunning)

        store.toggleCruiseActivation(capsuleID: "auto")
        XCTAssertFalse(store.cruiseActivated)
        XCTAssertFalse(store.isCruiseActiveOrRunning)
    }

    @MainActor
    func testAdoptCruiseProposalBindsCapsuleAndProjectUntilSubmitCompletes() {
        let suite = "com.pvxlabs.loop.cruise.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy), defaults: defaults)
        let dispatch = DispatchStore(defaults: defaults)
        dispatch.localWorkspaceRoot = "/tmp/nonexistent-root-\(UUID().uuidString)"
        dispatch.localProjects = ["/tmp/fake/loop", "/tmp/fake/ORION"]
        let p620Profile = SSHHostProfile(
            alias: "p620",
            hostname: "p620.local",
            recentProjects: ["/work/dev/ORION", "/home/pvxlabs/dev/loop"]
        )
        if let idx = dispatch.hosts.firstIndex(where: { $0.alias.caseInsensitiveCompare("p620") == .orderedSame }) {
            dispatch.hosts[idx] = p620Profile
        } else {
            dispatch.hosts.append(p620Profile)
        }
        dispatch.selectedTarget = .local

        let proposal = CruiseProposal(
            id: "crp_strat_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION 回测滑点基线",
            whyNow: "验证胶囊与项目绑定",
            actionPrompt: "检查 ORION 回测滑点统计"
        )
        let draft = store.makeAdoptedCruiseDraft(for: proposal)
        let applied = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)

        XCTAssertEqual(applied.capsuleID, "strategy-dev")
        XCTAssertEqual(applied.workspace, "/tmp/fake/ORION")
        XCTAssertEqual(dispatch.selectedCapsuleID, "strategy-dev")
        XCTAssertEqual(dispatch.selectedProject, "/tmp/fake/ORION")

        let binding = dispatch.currentNewTaskSubmissionBinding()
        let args = DispatchClient.makeSubmitTaskArguments(
            workspace: binding.workspace,
            provider: "claude",
            prompt: proposal.actionPrompt,
            title: nil,
            project: binding.projectName,
            parentTaskID: nil,
            continueSession: false,
            capsuleID: binding.capsuleID
        )
        XCTAssertEqual(args["capsule_id"] as? String, "strategy-dev")
        XCTAssertEqual(args["workspace"] as? String, "/tmp/fake/ORION")
        XCTAssertEqual(args["project"] as? String, "ORION")

        dispatch.selectedTarget = .ssh(alias: "p620")
        let sshApplied = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
        XCTAssertEqual(sshApplied.capsuleID, "strategy-dev")
        XCTAssertEqual(sshApplied.workspace, "/work/dev/ORION")
        XCTAssertEqual(dispatch.selectedCapsuleID, "strategy-dev")
        XCTAssertEqual(dispatch.selectedProject, "/work/dev/ORION")

        dispatch.resetNewTaskSubmissionBinding()
        XCTAssertEqual(dispatch.selectedCapsuleID, "auto")
        XCTAssertEqual(dispatch.selectedProject, "")

        let unmatchedProposal = CruiseProposal(
            id: "crp_infra_1",
            capsuleId: "infra-ops",
            capsuleName: "数据与运维",
            title: "节点磁盘巡检",
            whyNow: "无本地路径匹配时不应清空 capsuleId",
            actionPrompt: "巡检 infra 存储状态"
        )
        let unmatchedDraft = store.makeAdoptedCruiseDraft(for: unmatchedProposal)
        let unmatchedApplied = dispatch.applyAdoptedCruiseDraft(unmatchedDraft, capsules: store.capsules)
        XCTAssertEqual(unmatchedApplied.capsuleID, "infra-ops")
        XCTAssertEqual(unmatchedApplied.workspace, "")
        XCTAssertEqual(dispatch.selectedCapsuleID, "infra-ops")
        XCTAssertEqual(dispatch.selectedProject, "")
    }

    @MainActor
    func testNewTaskAppearResetGuardRespectsStagedBoundAndRestoredDrafts() {
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: true,
                hasBoundAdoptedDraft: false,
                restoredDraft: nil
            )
        )
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: true,
                restoredDraft: nil
            )
        )
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: ComposerDraftRestore(
                    text: "retry prompt",
                    capsuleID: "loop-dev",
                    workspace: "/Users/tinzleung/github/loop"
                )
            )
        )
        XCTAssertTrue(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: nil
            )
        )
        XCTAssertTrue(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: ComposerDraftRestore(
                    text: "plain prompt",
                    capsuleID: "auto",
                    workspace: ""
                )
            )
        )
    }

    @MainActor
    func testInspectorAdoptStagesDraftWithPromptCapsuleAndRepoHintsOnce() {
        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy))
        let proposal = CruiseProposal(
            id: "crp_inspector_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION Stage 4 采样",
            whyNow: "需要进入 +Loop 确认参数后发送",
            actionPrompt: "检查 ORION Stage 4 采样频率"
        )

        let staged = store.stageAdoptedCruiseProposal(proposal)
        XCTAssertEqual(store.stagedCruiseDraft?.id, staged.id)
        XCTAssertEqual(staged.proposalID, "crp_inspector_1")
        XCTAssertEqual(staged.capsuleID, "strategy-dev")
        XCTAssertEqual(staged.actionPrompt, "检查 ORION Stage 4 采样频率")
        XCTAssertTrue(staged.repoHints.contains("ORION"))

        let consumed = store.consumeStagedCruiseDraft()
        XCTAssertEqual(consumed, staged)
        XCTAssertNil(store.stagedCruiseDraft)
        XCTAssertNil(store.consumeStagedCruiseDraft())
    }

    func testCruiseProposalDisplayTypeAndImpactWithLegacyFallback() throws {
        let json = """
        {
          "id": "crp_typed_1",
          "capsule_id": "loop-dev",
          "capsule_name": "Loop 开发",
          "title": "收敛巡航提案展示样式",
          "proposal_type": "体验打磨",
          "impact": "用圆形光球与三要素展开说明替代原始提示词，降低决策心智负担",
          "why_now": "当前提案卡片信息密度过高",
          "action_prompt": "raw internal prompt should never be shown as impact",
          "status": "pending",
          "created_at": "2026-12-11T11:40:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let typed = try decoder.decode(CruiseProposal.self, from: Data(json.utf8))
        XCTAssertEqual(typed.displayType, "体验打磨")
        XCTAssertEqual(typed.displayImpact, "用圆形光球与三要素展开说明替代原始提示词，降低决策心智负担")

        let legacy = CruiseProposal(
            id: "crp_legacy_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION 回测滑点基线",
            whyNow: "当前回测缺少跨标的滑点对比基线",
            actionPrompt: "DO NOT SHOW THIS PROMPT"
        )
        XCTAssertEqual(legacy.displayType, "策略验证")
        XCTAssertEqual(legacy.displayImpact, "当前回测缺少跨标的滑点对比基线")
        XCTAssertNotEqual(legacy.displayImpact, legacy.actionPrompt)
    }

    func testGeminiReviewHandoffPromptFormattingAndShortcutResolution() {
        let withSource = CruiseProposal(
            id: "crp_rev_1",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "收敛巡航提案审查流",
            proposalType: "体验打磨",
            impact: "一键复制上下文并切到 Gemini 复核",
            whyNow: "避免误采纳未经核实的提案",
            actionPrompt: "只读核查 ComposerView.swift 中的提案按钮布局",
            sourceUrl: "https://modelcontextprotocol.io/specification",
            sourceLabel: "MCP Spec"
        )
        let prompt = GeminiReviewHandoff.formatReviewPrompt(for: withSource)
        XCTAssertTrue(prompt.contains("收敛巡航提案审查流"))
        XCTAssertTrue(prompt.contains("`loop-dev`"))
        XCTAssertTrue(prompt.contains("`crp_rev_1`"))
        XCTAssertTrue(prompt.contains("体验打磨"))
        XCTAssertTrue(prompt.contains("一键复制上下文并切到 Gemini 复核"))
        XCTAssertTrue(prompt.contains("[MCP Spec](https://modelcontextprotocol.io/specification)"))
        XCTAssertTrue(prompt.contains("只读核查 ComposerView.swift 中的提案按钮布局"))

        let withoutSource = CruiseProposal(
            id: "crp_rev_2",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "验证滑点基线",
            whyNow: "补充实证基线",
            actionPrompt: "只读检查回测日志"
        )
        let promptNoSource = GeminiReviewHandoff.formatReviewPrompt(for: withoutSource)
        XCTAssertFalse(promptNoSource.contains("外部来源"))

        XCTAssertNil(GeminiReviewHandoff.resolveShortcutName(nil))
        XCTAssertNil(GeminiReviewHandoff.resolveShortcutName("   \n  "))
        XCTAssertEqual(
            GeminiReviewHandoff.resolveShortcutName("  打开 Gemini 审查对话  "),
            "打开 Gemini 审查对话"
        )
    }

    func testGeminiReviewHandoffShortcutPayloadEncoding() throws {
        let proposal = CruiseProposal(
            id: "crp_json_1",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "结构化 JSON 路由",
            proposalType: "架构演进",
            impact: "按 capsule_id 分流到专属 Gemini 审查对话",
            whyNow: "避免每次审查都新建孤立对话",
            actionPrompt: "核查 GeminiReviewHandoff.swift 中的 JSON 传参逻辑",
            sourceUrl: "https://modelcontextprotocol.io/specification",
            sourceLabel: "MCP Spec"
        )

        let payload = GeminiReviewHandoff.makeShortcutPayload(for: proposal, autoSend: false)
        let data = try GeminiReviewHandoff.encodeShortcutPayload(payload)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(dict["schema_version"] as? Int, 1)
        XCTAssertEqual(dict["kind"] as? String, "cruise_proposal")
        XCTAssertEqual(dict["id"] as? String, "crp_json_1")
        XCTAssertEqual(dict["capsule_id"] as? String, "loop-dev")
        XCTAssertEqual(dict["capsule_name"] as? String, "Loop 开发")
        XCTAssertEqual(dict["proposal_type"] as? String, "架构演进")
        XCTAssertEqual(dict["title"] as? String, "结构化 JSON 路由")
        XCTAssertEqual(dict["source_url"] as? String, "https://modelcontextprotocol.io/specification")
        XCTAssertEqual(dict["source_label"] as? String, "MCP Spec")
        XCTAssertEqual(dict["target_mode"] as? String, "task")
        XCTAssertEqual(dict["target_chat"] as? String, "")
        XCTAssertEqual(dict["auto_send"] as? Bool, false)
        XCTAssertTrue((dict["prompt"] as? String)?.contains("结构化 JSON 路由") == true)
    }

    func testTaskCallbackPayloadIncludesTargetChatAndAutoSend() throws {
        let payload = GeminiReviewHandoff.makeTaskCallbackPayload(
            taskRef: "tsk_cb_123",
            title: "修复回调路由",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            targetChat: "Loop-Dev 双向回调联调",
            prompt: "任务已完成",
            autoSend: true
        )
        let data = try GeminiReviewHandoff.encodeShortcutPayload(payload)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(dict["kind"] as? String, "task_callback")
        XCTAssertEqual(dict["id"] as? String, "tsk_cb_123")
        // capsule_id is intentionally blank on task_callback so unbound tasks
        // fall through to AskGeminiIntent (current chat) instead of Cruise review chats.
        XCTAssertEqual(dict["capsule_id"] as? String, "")
        XCTAssertEqual(dict["capsule_name"] as? String, "Loop 开发")
        XCTAssertEqual(dict["target_chat"] as? String, "Loop-Dev 双向回调联调")
        XCTAssertEqual(dict["auto_send"] as? Bool, true)
    }

    @MainActor
    func testAutoCallbackStorePersistenceAndOneShotDeduplication() {
        let suiteName = "loop.tests.autocallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ConversationTurnStore(defaults: defaults)
        XCTAssertFalse(store.isAutoCallbackEnabled(for: "thread_a"))
        XCTAssertTrue(store.toggleAutoCallback(for: "thread_a"))
        XCTAssertTrue(store.isAutoCallbackEnabled(for: "thread_a"))

        XCTAssertFalse(store.hasFiredAutoCallback(for: "tsk_1"))
        store.markAutoCallbackFired(for: "tsk_1")
        XCTAssertTrue(store.hasFiredAutoCallback(for: "tsk_1"))

        let reloaded = ConversationTurnStore(defaults: defaults)
        XCTAssertTrue(reloaded.isAutoCallbackEnabled(for: "thread_a"))
        XCTAssertTrue(reloaded.hasFiredAutoCallback(for: "tsk_1"))
    }

    func testConfiguredShortcutNameDefaultsToStandardAndSupportsOptOut() {
        let suiteName = "loop.tests.shortcut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(
            GeminiReviewHandoff.configuredShortcutName(defaults: defaults),
            "打开 Gemini 审查对话"
        )

        defaults.set("自定义 Gemini 路由", forKey: GeminiReviewHandoff.shortcutNameKey)
        XCTAssertEqual(
            GeminiReviewHandoff.configuredShortcutName(defaults: defaults),
            "自定义 Gemini 路由"
        )

        defaults.set("none", forKey: GeminiReviewHandoff.shortcutNameKey)
        XCTAssertNil(GeminiReviewHandoff.configuredShortcutName(defaults: defaults))

        defaults.set("   ", forKey: GeminiReviewHandoff.shortcutNameKey)
        XCTAssertNil(GeminiReviewHandoff.configuredShortcutName(defaults: defaults))
    }

    @MainActor
    func testObservedTaskWithEventsAndWithJobsPreserveCapsuleAndCallbackMetadata() throws {
        let base = try XCTUnwrap(SyntheticTasks.all().first)
        let sample = ObservedTask(
            schemaVersion: base.schemaVersion,
            taskRef: base.taskRef,
            executionRef: base.executionRef,
            project: base.project,
            title: base.title,
            host: base.host,
            state: base.state,
            stage: base.stage,
            executionState: base.executionState,
            executionStage: base.executionStage,
            model: base.model,
            reasoning: base.reasoning,
            currentActivity: base.currentActivity,
            blocker: base.blocker,
            timestamps: base.timestamps,
            elapsedSeconds: base.elapsedSeconds,
            codexRunning: base.codexRunning,
            retryRequired: base.retryRequired,
            mutationBoundary: base.mutationBoundary,
            routing: base.routing,
            phases: base.phases,
            progressPercent: base.progressPercent,
            progressBasis: base.progressBasis,
            recentEvents: base.recentEvents,
            hostOperations: base.hostOperations,
            hostOperationsHasMore: base.hostOperationsHasMore,
            finalResult: base.finalResult,
            artifacts: base.artifacts,
            artifactsStatus: base.artifactsStatus,
            menuState: base.menuState,
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            callbackChat: "Loop-Dev 双向回调联调",
            readOnly: true
        )
        let afterEvents = sample.withEvents([], coverage: "FULL", hasMore: false)
        XCTAssertEqual(afterEvents.capsuleId, "loop-dev")
        XCTAssertEqual(afterEvents.capsuleName, "Loop 开发")
        XCTAssertEqual(afterEvents.callbackChat, "Loop-Dev 双向回调联调")
        XCTAssertEqual(afterEvents.readOnly, true)

        let afterJobs = afterEvents.withJobs([])
        XCTAssertEqual(afterJobs.capsuleId, "loop-dev")
        XCTAssertEqual(afterJobs.capsuleName, "Loop 开发")
        XCTAssertEqual(afterJobs.callbackChat, "Loop-Dev 双向回调联调")
        XCTAssertEqual(afterJobs.readOnly, true)
    }

    func testCruiseV2LaneTelemetryCapsuleLedgerAndContinuousFrequencyDecode() throws {
        let raw = """
        {
          "schema_version": "1",
          "config": {
            "auto_idle_enabled": true,
            "frequency": "continuous",
            "idle_threshold_minutes": 15,
            "max_proposals_per_run": 2
          },
          "proposals": [],
          "last_runs": {
            "loop-dev": {
              "ran_at": "2026-12-19T09:00:00Z",
              "status": "ok",
              "summary": "完成三车道自愈与反刍",
              "proposal_count": 1,
              "lanes": {
                "lane_mode": "all",
                "hygiene_healed": 3,
                "hygiene_invalidated": 1,
                "rumination_skills_updated": 2,
                "rumination_guardrails_added": 1,
                "ledger_refreshed": true,
                "quota_remaining_pct": 81.5
              }
            }
          }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snap = try decoder.decode(CruiseStateSnapshot.self, from: raw)
        XCTAssertEqual(snap.config.frequency, "continuous")
        XCTAssertEqual(snap.config.idleThresholdMinutes, 15)

        let run = try XCTUnwrap(snap.lastRuns["loop-dev"])
        let lanes = try XCTUnwrap(run.lanes)
        XCTAssertEqual(lanes.laneMode, "all")
        XCTAssertEqual(lanes.hygieneHealed, 3)
        XCTAssertEqual(lanes.hygieneInvalidated, 1)
        XCTAssertEqual(lanes.ruminationSkillsUpdated, 2)
        XCTAssertEqual(lanes.ruminationGuardrailsAdded, 1)
        XCTAssertTrue(lanes.ledgerRefreshed)
        XCTAssertEqual(lanes.quotaRemainingPct, 81.5)
        XCTAssertEqual(lanes.compactMetricsText, "自愈 3 · 软失效 1 · 技能 +2 · 护栏 +1 · 台账✓")

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let reqData = try encoder.encode(CruiseRunRequest(capsuleId: "loop-dev", lane: "hygiene"))
        let reqObj = try XCTUnwrap(JSONSerialization.jsonObject(with: reqData) as? [String: String])
        XCTAssertEqual(reqObj["capsule_id"], "loop-dev")
        XCTAssertEqual(reqObj["lane"], "hygiene")
    }

    @MainActor
    func testCruiseReadOnlyProposalDecodingBindingAndRollback() throws {
        let legacyOpsJSON = """
        {
          "id": "crp_ro_legacy",
          "capsule_id": "infra-ops",
          "capsule_name": "数据与运维",
          "title": "巡检 P620 /hot 分区",
          "proposal_type": "运维巡检",
          "why_now": "例行检查",
          "action_prompt": "检查 /hot 容量与 manifest.json",
          "status": "pending",
          "created_at": "2026-12-20T01:00:00Z"
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decodedLegacy = try decoder.decode(CruiseProposal.self, from: legacyOpsJSON)
        XCTAssertTrue(decodedLegacy.readOnly)

        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "架构演进",
                actionPrompt: "审计 router.rs 升级梯分支，不要改代码，输出对照清单"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "全程只读，不要执行 git commit"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "不修改文件、不提交代码，仅输出诊断结论"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "架构演进",
                actionPrompt: "禁止修改任何文件，核对升级梯精确匹配"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "\(CruiseProposal.readOnlyMarker)\n检查最近一次 git commit 并输出审计摘要"
            )
        )
        XCTAssertFalse(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "修复配置解析分支，完成后执行 git commit"
            )
        )

        let suite = "com.pvxlabs.loop.cruise.readonly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy), defaults: defaults)
        let dispatch = DispatchStore(defaults: defaults)
        dispatch.localWorkspaceRoot = "/tmp/nonexistent-root-\(UUID().uuidString)"
        dispatch.localProjects = ["/tmp/fake/loop"]
        dispatch.selectedTarget = .local
        XCTAssertFalse(dispatch.readOnlyMode)
        XCTAssertFalse(dispatch.effectiveNewTaskReadOnly)

        let roProposal = CruiseProposal(
            id: "crp_ro_audit",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "只读排查升级梯路由",
            proposalType: "架构演进",
            whyNow: "消除子串歧义",
            actionPrompt: "全程只读排查 router.rs 升级梯逻辑，不要修改任何文件"
        )
        XCTAssertTrue(roProposal.readOnly)

        let draft = store.makeAdoptedCruiseDraft(for: roProposal)
        XCTAssertTrue(draft.readOnly)

        let applied = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
        XCTAssertEqual(applied.capsuleID, "loop-dev")
        XCTAssertEqual(applied.workspace, "/tmp/fake/loop")
        XCTAssertTrue(applied.readOnly)
        XCTAssertTrue(dispatch.boundAdoptedDraftReadOnly)
        XCTAssertTrue(dispatch.effectiveNewTaskReadOnly)

        // Capture binding at top of submission and verify wire arguments include `read_only: true`.
        let topCaptured = dispatch.currentNewTaskSubmissionBinding()
        let effectiveReadOnly = dispatch.readOnlyMode || topCaptured.readOnly
        let submitArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: topCaptured.workspace,
            provider: "agy",
            prompt: draft.actionPrompt,
            title: nil,
            project: topCaptured.projectName,
            parentTaskID: nil,
            continueSession: false,
            capsuleID: topCaptured.capsuleID,
            readOnly: effectiveReadOnly,
            isolation: effectiveReadOnly ? nil : dispatch.isolationMode.rawValue
        )
        XCTAssertEqual(submitArgs["read_only"] as? Bool, true)
        XCTAssertNil(submitArgs["isolation"])

        // Simulate submission failure rollback after reset: full binding + readOnly lock are restored.
        dispatch.resetNewTaskSubmissionBinding()
        XCTAssertFalse(dispatch.boundAdoptedDraftReadOnly)
        XCTAssertFalse(dispatch.effectiveNewTaskReadOnly)

        dispatch.restoreNewTaskSubmissionBinding(topCaptured)
        XCTAssertEqual(dispatch.selectedCapsuleID, "loop-dev")
        XCTAssertEqual(dispatch.selectedProject, "/tmp/fake/loop")
        XCTAssertTrue(dispatch.boundAdoptedDraftReadOnly)
        XCTAssertTrue(dispatch.effectiveNewTaskReadOnly)

        let restorePayload = ComposerDraftRestore(
            text: draft.actionPrompt,
            capsuleID: topCaptured.capsuleID,
            workspace: topCaptured.workspace,
            readOnly: topCaptured.readOnly
        )
        XCTAssertTrue(restorePayload.hasExplicitBinding)
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: restorePayload
            )
        )
    }

    @MainActor
    func testWorkspaceCruiseRoutingSupportsCurrentPaneSplitAndNewTab() {
        let suite = "com.pvxlabs.loop.cruise.workspace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy), defaults: defaults)
        let workspace = WorkspaceStore(defaults: defaults)

        XCTAssertFalse(workspace.isFocusedPaneCruise)
        workspace.openCruise(placement: .currentPane)
        XCTAssertTrue(workspace.isFocusedPaneCruise)
        XCTAssertEqual(workspace.threadTitle(for: .cruise, store: store), "Cruise")

        // Clearing reader selection must never displace an open Cruise pane.
        workspace.followSelection(store: store)
        XCTAssertTrue(workspace.isFocusedPaneCruise)

        workspace.openNewChat(placement: .currentPane)
        XCTAssertFalse(workspace.isFocusedPaneCruise)
        workspace.openCruise(placement: .rightSplit)
        XCTAssertTrue(workspace.activeTabHasSplit)
        XCTAssertEqual(workspace.activeTab.right?.target, .cruise)
        XCTAssertTrue(workspace.isFocusedPaneCruise)

        let previousCount = workspace.tabs.count
        workspace.openCruise(placement: .newTab)
        XCTAssertEqual(workspace.tabs.count, previousCount + 1)
        XCTAssertEqual(workspace.activeTab.left.target, .cruise)
        XCTAssertTrue(workspace.isFocusedPaneCruise)
    }

    func testBatchGeminiReviewHandoffFormatsAllProposalsAndRoutesCapsules() throws {
        let p1 = CruiseProposal(
            id: "crp_b1",
            capsuleId: "terminal",
            capsuleName: "terminal",
            title: "核查localStorage无兜底调用",
            proposalType: "缺陷修复",
            impact: "避免隐私模式抛 SecurityError",
            whyNow: "刚加固水合持久化",
            actionPrompt: "只读核查 OverviewLiveSignalsRail.tsx"
        )
        let p2 = CruiseProposal(
            id: "crp_b2",
            capsuleId: "sniped",
            capsuleName: "SNIPED",
            title: "重连退避须待首帧再清零",
            proposalType: "缺陷修复",
            impact: "避免 500ms 恒定重连风暴",
            whyNow: "刚补握手超时",
            actionPrompt: "只读分析 arena-ws.ts 退避序列",
            sourceUrl: "https://modelcontextprotocol.io/specification",
            sourceLabel: "MCP Spec"
        )

        let multiPayload = GeminiReviewHandoff.makeBatchShortcutPayload(for: [p1, p2], autoSend: true)
        let multiData = try GeminiReviewHandoff.encodeShortcutPayload(multiPayload)
        let multiDict = try XCTUnwrap(JSONSerialization.jsonObject(with: multiData) as? [String: Any])

        XCTAssertEqual(multiDict["kind"] as? String, "cruise_proposal")
        XCTAssertEqual(multiDict["id"] as? String, "crp_b1,crp_b2")
        // Multi-capsule batches leave capsule_id blank so Shortcut routes directly to Gemini Desktop
        // rather than misrouting cross-repo proposals into one single-capsule review chat.
        XCTAssertEqual(multiDict["capsule_id"] as? String, "")
        XCTAssertEqual(multiDict["capsule_name"] as? String, "全部待审提案")
        XCTAssertEqual(multiDict["auto_send"] as? Bool, true)

        let prompt = multiPayload.prompt
        XCTAssertTrue(prompt.contains("### 1. 核查localStorage无兜底调用"))
        XCTAssertTrue(prompt.contains("### 2. 重连退避须待首帧再清零"))
        XCTAssertTrue(prompt.contains("`crp_b1`"))
        XCTAssertTrue(prompt.contains("`crp_b2`"))
        XCTAssertTrue(prompt.contains("[MCP Spec](https://modelcontextprotocol.io/specification)"))
        XCTAssertTrue(prompt.contains("只读核查 OverviewLiveSignalsRail.tsx"))
        XCTAssertTrue(prompt.contains("只读分析 arena-ws.ts 退避序列"))

        // Single-capsule multi-item batch preserves shared capsule_id.
        let p3 = CruiseProposal(
            id: "crp_b3",
            capsuleId: "terminal",
            capsuleName: "terminal",
            title: "引用脚本失联静默回退核查",
            proposalType: "缺陷修复",
            impact: "避免运行旧内联快照",
            whyNow: "0009 刚上线",
            actionPrompt: "只读检查 store.rs"
        )
        let sameCapPayload = GeminiReviewHandoff.makeBatchShortcutPayload(for: [p1, p3], autoSend: false)
        XCTAssertEqual(sameCapPayload.capsuleId, "terminal")
        XCTAssertEqual(sameCapPayload.capsuleName, "terminal")
        XCTAssertEqual(sameCapPayload.autoSend, false)
    }

    @MainActor
    func testRunningSectionOrdersByStartTimeDescendingIgnoresProgressTicksAndBumpsOnNewPrompt() throws {
        let suite = "com.pvxlabs.loop.running.order.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let turnStore = ConversationTurnStore(defaults: defaults)
        let base = try XCTUnwrap(SyntheticTasks.all().first)

        func makeTurn(
            ref: String,
            createdAt: String,
            startedAt: String?,
            lastProgressAt: String?,
            state: String = "RUNNING"
        ) -> ObservedTask {
            ObservedTask(
                schemaVersion: base.schemaVersion,
                taskRef: ref,
                executionRef: "exe_\(ref)",
                project: "/Users/tinzleung/github/loop",
                title: ref,
                host: "imac",
                state: state,
                stage: "IMPLEMENTATION",
                executionState: state,
                executionStage: "IMPLEMENTATION",
                model: base.model,
                reasoning: base.reasoning,
                currentActivity: base.currentActivity,
                blocker: nil,
                timestamps: TaskTimestamps(
                    createdAt: createdAt,
                    updatedAt: lastProgressAt ?? startedAt ?? createdAt,
                    lastProgressAt: lastProgressAt,
                    startedAt: startedAt,
                    completedAt: nil,
                    observedAt: lastProgressAt ?? startedAt ?? createdAt
                ),
                elapsedSeconds: 30,
                codexRunning: true,
                retryRequired: false,
                mutationBoundary: base.mutationBoundary,
                routing: base.routing,
                phases: base.phases,
                progressPercent: nil,
                progressBasis: "live",
                recentEvents: base.recentEvents,
                hostOperations: [],
                hostOperationsHasMore: false,
                finalResult: nil,
                artifacts: [],
                artifactsStatus: "none",
                menuState: state.lowercased()
            )
        }

        // Earlier task (started at 08:00) emits fresh progress at 08:09, while newer task started at 08:05
        // only progressed at 08:06. Running order MUST stay [newer, older] and never flicker on progress ticks.
        let olderTask = makeTurn(
            ref: "tsk_older",
            createdAt: "2027-01-01T08:00:00Z",
            startedAt: "2027-01-01T08:00:02Z",
            lastProgressAt: "2027-01-01T08:09:50Z"
        )
        let newerTask = makeTurn(
            ref: "tsk_newer",
            createdAt: "2027-01-01T08:05:00Z",
            startedAt: "2027-01-01T08:05:01Z",
            lastProgressAt: "2027-01-01T08:06:00Z"
        )

        let olderStart = MonitorStore.computeRunningOrderDate(
            threadID: "task:tsk_older",
            turns: [olderTask],
            turnStore: turnStore
        )
        let newerStart = MonitorStore.computeRunningOrderDate(
            threadID: "task:tsk_newer",
            turns: [newerTask],
            turnStore: turnStore
        )

        let rowOlder = WorkspaceSidebarThread(
            id: "task:tsk_older",
            task: olderTask,
            title: "早期任务",
            status: .running,
            lastActivity: olderTask.lastProgressDate,
            runningOrderDate: olderStart,
            project: olderTask.projectText
        )
        let rowNewer = WorkspaceSidebarThread(
            id: "task:tsk_newer",
            task: newerTask,
            title: "较新任务",
            status: .running,
            lastActivity: newerTask.lastProgressDate,
            runningOrderDate: newerStart,
            project: newerTask.projectText
        )

        let initialRunning = WorkspaceStore.sortedForRunning([rowOlder, rowNewer])
        XCTAssertEqual(initialRunning.map(\.id), ["task:tsk_newer", "task:tsk_older"])

        // When the older task receives a new follow-up / queued prompt at 08:12, it moves back to the very top.
        let followUpOnOlder = makeTurn(
            ref: "tsk_older_turn2",
            createdAt: "2027-01-01T08:12:00Z",
            startedAt: nil,
            lastProgressAt: nil,
            state: "QUEUED"
        )
        let bumpedOlderDate = MonitorStore.computeRunningOrderDate(
            threadID: "task:tsk_older",
            turns: [olderTask, followUpOnOlder],
            turnStore: turnStore
        )
        var bumpedRowOlder = rowOlder
        bumpedRowOlder.runningOrderDate = bumpedOlderDate

        let afterFollowUp = WorkspaceStore.sortedForRunning([bumpedRowOlder, rowNewer])
        XCTAssertEqual(afterFollowUp.map(\.id), ["task:tsk_older", "task:tsk_newer"])

        // Direct in-turn user reply (`sendInput` / optimistic follow-up) also bumps thread to the top immediately.
        let replyAt = try XCTUnwrap(TimestampParser.date(from: "2027-01-01T08:15:00Z"))
        turnStore.recordThreadPromptActivity(threadIdentity: "task:tsk_newer", at: replyAt)
        let bumpedNewerDate = MonitorStore.computeRunningOrderDate(
            threadID: "task:tsk_newer",
            turns: [newerTask],
            turnStore: turnStore
        )
        var bumpedRowNewer = rowNewer
        bumpedRowNewer.runningOrderDate = bumpedNewerDate

        let afterReply = WorkspaceStore.sortedForRunning([bumpedRowOlder, bumpedRowNewer])
        XCTAssertEqual(afterReply.map(\.id), ["task:tsk_newer", "task:tsk_older"])
    }
}
