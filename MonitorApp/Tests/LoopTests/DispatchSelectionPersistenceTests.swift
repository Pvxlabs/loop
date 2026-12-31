import XCTest
@testable import Loop

@MainActor
final class DispatchSelectionPersistenceTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.pvxlabs.loop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testSelectedCLISurvivesRestartWithStaleLocalCLIsCache() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Simulate stale probe cache that only recorded ["claude"] before agy was installed.
        defaults.set(["claude"], forKey: "monitor.dispatch.localCLIs.v1")

        let first = DispatchStore(defaults: defaults)
        first.selectedCLI = "agy"
        first.setSelectedModelID("gemini-4-helium", for: "agy")
        first.setSelectedEffort(.xhigh, for: "agy")

        // Relaunch store from same UserDefaults.
        let reloaded = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCLI, "agy")
        XCTAssertEqual(reloaded.selectedModelID(for: "agy"), "gemini-4-helium")
        XCTAssertEqual(reloaded.selectedEffort(for: "agy"), .xhigh)
    }

    func testSelectingModelForProviderRemembersProviderAsLastCLI() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DispatchStore(defaults: defaults)
        XCTAssertEqual(store.selectedCLI, "pi")

        // Changing model inside an existing agy conversation should remember agy for next + Loop.
        store.setSelectedModelID("gemini-4-helium", for: "agy")
        XCTAssertEqual(store.selectedCLI, "agy")

        let reloaded = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCLI, "agy")
        XCTAssertEqual(reloaded.selectedModelID(for: "agy"), "gemini-4-helium")
    }

    func testSwitchingTargetDoesNotResetSavedCLI() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["claude"], forKey: "monitor.dispatch.localCLIs.v1")
        let store = DispatchStore(defaults: defaults)
        store.selectedCLI = "agy"
        store.setSelectedModelID("gemini-4-helium", for: "agy")

        store.selectedTarget = .ssh(alias: "p620")
        XCTAssertEqual(store.selectedCLI, "agy")
        store.selectedTarget = .local
        XCTAssertEqual(store.selectedCLI, "agy")

        store.selectedCLI = "pi"
        store.setSelectedModelID("opencode-go/deepseek-v4.1-flash", for: "pi")
        store.selectedTarget = .ssh(alias: "p620")
        XCTAssertEqual(store.selectedCLI, "pi")
        XCTAssertEqual(store.selectedModelID(for: "pi"), "opencode-go/deepseek-v4.1-flash")
        store.selectedTarget = .local
        XCTAssertEqual(store.selectedCLI, "pi")
    }

    private func makeTask(
        ref: String,
        provider: String,
        resolvedModel: String?,
        logicalModel: String? = nil,
        reasoning: String? = nil
    ) -> ObservedTask {
        ObservedTask(
            schemaVersion: "v1",
            taskRef: ref,
            executionRef: "exe_\(ref)",
            project: "/work/dev/orion-hft",
            title: "orion-hft「根治内存」",
            host: "p620",
            state: "COMPLETED",
            stage: "DONE",
            executionState: "COMPLETED",
            executionStage: "DONE",
            model: ModelIdentity(logical: logicalModel ?? provider, resolved: resolvedModel),
            reasoning: reasoning,
            currentActivity: CurrentActivity(kind: "done", label: "Completed", observedAt: nil),
            blocker: nil,
            timestamps: TaskTimestamps(
                createdAt: "2026-12-10T00:39:36Z",
                updatedAt: "2026-12-10T00:45:00Z",
                lastProgressAt: "2026-12-10T00:45:00Z",
                startedAt: "2026-12-10T00:39:37Z",
                completedAt: "2026-12-10T00:45:00Z",
                observedAt: "2026-12-10T00:45:01Z"
            ),
            elapsedSeconds: 320,
            codexRunning: false,
            retryRequired: false,
            mutationBoundary: MutationBoundary(
                observerReadOnly: true,
                allowedActions: [],
                executionOperationClasses: nil,
                executionSurface: "tmux",
                authorityStatus: "ok"
            ),
            routing: Routing(
                host: RouteComponent(identifier: "p620", status: "ok"),
                surface: RouteComponent(identifier: "tmux", status: "ok"),
                provider: RouteComponent(identifier: provider, status: "ok"),
                transport: RouteComponent(identifier: "ssh", status: "ok")
            ),
            phases: [],
            progressPercent: 100,
            progressBasis: "done",
            recentEvents: EventPage(
                schemaVersion: nil,
                taskRef: ref,
                observedAt: nil,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "complete"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: nil,
            artifacts: [],
            artifactsStatus: "none",
            menuState: "completed"
        )
    }

    func testTaskModelResolutionMatchesCarbonHydrogenAndCLIDefault() {
        let carbon = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-carbon",
            logicalModel: "agy",
            reasoning: "high"
        )
        XCTAssertEqual(carbon.preset.id, "gemini-4-carbon")
        XCTAssertEqual(carbon.preset.compactBadge, "4 Carbon")
        XCTAssertEqual(carbon.effort, .high)

        let carbonSuffixed = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-carbon-high",
            logicalModel: "agy",
            reasoning: nil
        )
        XCTAssertEqual(carbonSuffixed.preset.id, "gemini-4-carbon")
        XCTAssertEqual(carbonSuffixed.effort, .high)

        let helium = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-helium-high",
            logicalModel: "agy",
            reasoning: "high"
        )
        XCTAssertEqual(helium.preset.id, "gemini-4-helium")
        XCTAssertEqual(helium.preset.compactBadge, "4 Helium")
        XCTAssertEqual(helium.effort, .high)

        let claudeDefault = CLIModelPreset.resolveForTask(
            provider: "claude",
            resolvedModel: "claude",
            logicalModel: "claude",
            reasoning: nil
        )
        XCTAssertEqual(claudeDefault.preset.id, "")
        XCTAssertEqual(claudeDefault.preset.compactBadge, "Claude")
        XCTAssertNil(claudeDefault.effort)
    }

    func testFollowUpInheritsTaskModelAndIsolatesPerThreadOverrides() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DispatchStore(defaults: defaults)
        // Global default for agy is 4 Carbon high; pi defaults to DeepSeek V4.1 Flash per routing-policy.json.
        CLIModelPreset.applyRoutingPolicy(.defaultPolicy)
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-carbon")
        XCTAssertEqual(store.selectedModelID(for: "pi"), "opencode-go/deepseek-v4.1-flash")

        let neonTask = makeTask(
            ref: "tsk_neon_1",
            provider: "agy",
            resolvedModel: "gemini-4-neon",
            reasoning: "high"
        )
        let threadID = "thread_neon_1"

        // Composer reflects the task's actual Neon High model instead of global 4 Carbon.
        XCTAssertEqual(store.effectiveModelPreset(for: neonTask, threadIdentity: threadID).compactBadge, "4 Neon")
        XCTAssertEqual(store.effectiveEffort(for: neonTask, threadIdentity: threadID), .high)

        // Follow-up inherits Neon High instead of silently switching to 4 Carbon.
        let inherited = store.resolvedFollowUpDispatchConfig(for: neonTask, threadIdentity: threadID)
        XCTAssertEqual(inherited.model, "gemini-4-neon-high")
        XCTAssertEqual(inherited.effort, "high")

        // Explicit per-thread override only changes that thread and never mutates global default.
        store.setThreadModelID("gemini-4-helium", for: neonTask, threadIdentity: threadID)
        store.setThreadEffort(.xhigh, for: neonTask, threadIdentity: threadID)
        let overridden = store.resolvedFollowUpDispatchConfig(for: neonTask, threadIdentity: threadID)
        XCTAssertEqual(overridden.model, "gemini-4-helium-xhigh")
        XCTAssertEqual(overridden.effort, "xhigh")
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-carbon")

        // Reset restores the task's original Neon High model.
        store.resetThreadOverride(for: threadID)
        XCTAssertEqual(store.effectiveModelPreset(for: neonTask, threadIdentity: threadID).compactBadge, "4 Neon")
        XCTAssertEqual(store.effectiveEffort(for: neonTask, threadIdentity: threadID), .high)
    }

    func testClaudeRemovedFromSelectorAndPiIncludesDeepSeekV41Flash() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let options = CLIProviderOption.options(from: ["claude", "agy", "pi"])
        XCTAssertEqual(options.map(\.id), ["pi", "agy"])

        let piPresets = CLIModelPreset.allPresets(for: "pi")
        let deepseek = piPresets.first(where: { $0.id == "opencode-go/deepseek-v4.1-flash" })
        XCTAssertNotNil(deepseek)
        XCTAssertEqual(deepseek?.label, "DeepSeek V4.1 Flash")

        let resolvedBare = CLIModelPreset.resolveForTask(
            provider: "pi",
            resolvedModel: "deepseek-v4.1-flash",
            logicalModel: "pi",
            reasoning: nil
        )
        XCTAssertEqual(resolvedBare.preset.id, "opencode-go/deepseek-v4.1-flash")
        XCTAssertEqual(resolvedBare.preset.compactBadge, "DS V4.1")

        // Saved legacy "claude" selection migrates cleanly to "pi".
        defaults.set("claude", forKey: "monitor.dispatch.selectedCLI.v1")
        let migrated = DispatchStore(defaults: defaults)
        XCTAssertEqual(migrated.selectedCLI, "pi")
    }

    func testSelectedCapsuleIDPersistsAndDefaultsToAuto() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DispatchStore(defaults: defaults)
        XCTAssertEqual(store.selectedCapsuleID, "auto")

        store.selectedCapsuleID = "strategy-dev"
        let reloaded = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCapsuleID, "strategy-dev")

        reloaded.selectedCapsuleID = "none"
        let reloadedNone = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloadedNone.selectedCapsuleID, "none")
    }

    func testCapsuleListPageDecodesSnakeCaseJSONAndStripsActiveCapsulePrefix() throws {
        let json = """
        {
          "schema_version": "1",
          "items": [
            {
              "id": "strategy-dev",
              "name": "策略研发",
              "icon": "chart.line.uptrend.xyaxis",
              "origin": "builtin",
              "description": "量化策略研究",
              "repos": ["ORION", "orion-microfm"],
              "memory_projects": ["orion", "orion-hft"],
              "mcps": ["orion-hft"],
              "skills_and_runbooks": ["零样本防过拟合门禁"],
              "routing_hint": "优先高推理档位",
              "keywords": ["orion", "alpha"],
              "use_count": 7,
              "updated_at": "2026-12-11T00:00:00Z"
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(CapsuleListPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.schemaVersion, "1")
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items[0].id, "strategy-dev")
        XCTAssertEqual(page.items[0].origin, .builtin)
        XCTAssertEqual(page.items[0].memoryProjects, ["orion", "orion-hft"])
        XCTAssertEqual(page.items[0].useCount, 7)

        let wrappedPrompt = """
        [Active Memory Capsule: 策略研发]
        - Capsule: strategy-dev (builtin)

        [Loop Runtime Capabilities]
        - spine

        [User Task]
        回测 leadmm 滑点
        """
        XCTAssertEqual(
            ChatTranscriptBuilder.stripInjectedLoopPromptPrefix(wrappedPrompt),
            "回测 leadmm 滑点"
        )
    }

    func testRoutingPolicyHotReloadFiltersPresetsAndMigratesDisallowedSelections() throws {
        defer { CLIModelPreset.applyRoutingPolicy(.defaultPolicy) }
        CLIModelPreset.applyRoutingPolicy(.defaultPolicy)

        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Default policy restricts Pi strictly to OpenCode Go DeepSeek V4.1 Flash (+ CLI default "").
        let piIDs = Set(CLIModelPreset.allPresets(for: "pi").map(\.id))
        XCTAssertEqual(piIDs, ["opencode-go/deepseek-v4.1-flash", ""])
        XCTAssertFalse(piIDs.contains("gemini-4-neon"))
        XCTAssertFalse(piIDs.contains("gemini-4-hydrogen"))

        let agyIDs = Set(CLIModelPreset.allPresets(for: "agy").map(\.id))
        XCTAssertTrue(agyIDs.contains("gemini-4-helium"))
        XCTAssertTrue(agyIDs.contains("gemini-4-neon"))
        XCTAssertTrue(agyIDs.contains("gemini-4-carbon"))
        XCTAssertTrue(agyIDs.contains("claude-opus-5-5"))
        XCTAssertFalse(agyIDs.contains("gemini-4-hydrogen"))

        // Legacy persisted pi=gemini-4-neon auto-migrates to opencode-go/deepseek-v4.1-flash.
        let legacyModels = try JSONEncoder().encode(["pi": "gemini-4-neon", "agy": "gemini-4-helium"])
        defaults.set(legacyModels, forKey: "monitor.dispatch.selectedModelsByCLI.v2")
        let store = DispatchStore(defaults: defaults)
        XCTAssertEqual(store.selectedModelID(for: "pi"), "opencode-go/deepseek-v4.1-flash")
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-helium")

        // Hot-reloading a policy from /v1/routing/policy JSON dynamically adds new models & blocks retired ones.
        var custom = RoutingPolicy.defaultPolicy
        custom.quotaThresholds.opencode5hL0MinPct = 18.0
        custom.quotaThresholds.opencode5hL2MinPct = 32.0
        custom.providers["agy"]?.allowedModels = ["gemini-4-carbon", "gemini-4-xenon"]

        let encoded = try JSONEncoder().encode(custom)
        let snakeDecoder = JSONDecoder()
        snakeDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let roundtripped = try snakeDecoder.decode(RoutingPolicy.self, from: encoded)
        XCTAssertEqual(roundtripped.quotaThresholds.opencode5hL0MinPct, 18.0)
        XCTAssertEqual(roundtripped.quotaThresholds.opencode5hL2MinPct, 32.0)

        CLIModelPreset.applyRoutingPolicy(roundtripped)
        let hotAgyIDs = Set(CLIModelPreset.allPresets(for: "agy").map(\.id))
        XCTAssertTrue(hotAgyIDs.contains("gemini-4-xenon"))
        XCTAssertFalse(hotAgyIDs.contains("gemini-4-helium"))
        // Active selection for disallowed helium falls back cleanly to provider default (gemini-4-carbon).
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-carbon")
    }

    private func makeLifecycleTurn(
        ref: String,
        state: String,
        executionRef: String?,
        parentTaskId: String? = nil,
        continueSession: Bool? = true,
        createdAt: String = "2026-12-31T10:00:00Z",
        startedAt: String? = "2026-12-31T10:00:01Z",
        completedAt: String? = nil
    ) -> ObservedTask {
        ObservedTask(
            schemaVersion: "1",
            taskRef: ref,
            executionRef: executionRef,
            project: "/Users/tinzleung/github/loop",
            title: "测试轮次 \(ref)",
            host: "imac",
            state: state,
            stage: state == "QUEUED" ? "SUBMITTED" : (completedAt != nil ? "DONE" : "RUNNING"),
            executionState: state,
            executionStage: state == "QUEUED" ? "SUBMITTED" : (completedAt != nil ? "DONE" : "RUNNING"),
            model: ModelIdentity(logical: "agy", resolved: "gemini-4-neon-high"),
            reasoning: "high",
            currentActivity: CurrentActivity(kind: "work", label: state, observedAt: nil),
            blocker: nil,
            timestamps: TaskTimestamps(
                createdAt: createdAt,
                updatedAt: createdAt,
                lastProgressAt: startedAt,
                startedAt: startedAt,
                completedAt: completedAt,
                observedAt: createdAt
            ),
            elapsedSeconds: 5,
            codexRunning: state == "RUNNING",
            retryRequired: false,
            mutationBoundary: MutationBoundary(
                observerReadOnly: true,
                allowedActions: [],
                executionOperationClasses: nil,
                executionSurface: "tmux",
                authorityStatus: "ok"
            ),
            routing: Routing(
                host: RouteComponent(identifier: "imac", status: "ok"),
                surface: RouteComponent(identifier: "tmux", status: "ok"),
                provider: RouteComponent(identifier: "agy", status: "ok"),
                transport: RouteComponent(identifier: "local", status: "ok")
            ),
            phases: [],
            progressPercent: state == "COMPLETED" ? 100 : 40,
            progressBasis: "live",
            recentEvents: EventPage(
                schemaVersion: "1",
                taskRef: ref,
                observedAt: nil,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "complete"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: nil,
            artifacts: [],
            artifactsStatus: "none",
            menuState: state.lowercased(),
            parentTaskId: parentTaskId,
            continueSession: continueSession
        )
    }

    func testMidFlightSubmitArgumentsAndThreadTurnPartitioning() {
        let queuedArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/Users/tinzleung/github/loop",
            provider: "agy",
            model: "gemini-4-neon-high",
            effort: "high",
            prompt: "按顺序补充单测",
            title: "补充单测",
            project: "loop",
            parentTaskID: "tsk_111111111111111111111111",
            continueSession: true,
            steer: false
        )
        XCTAssertEqual(queuedArgs["continue_session"] as? Bool, true)
        XCTAssertNil(queuedArgs["steer"])

        let steerArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/Users/tinzleung/github/loop",
            provider: "agy",
            model: "gemini-4-neon-high",
            effort: "high",
            prompt: "马上纠偏端口为 3005",
            title: "纠偏端口",
            project: "loop",
            parentTaskID: "tsk_111111111111111111111111",
            continueSession: true,
            steer: true
        )
        XCTAssertEqual(steerArgs["continue_session"] as? Bool, true)
        XCTAssertEqual(steerArgs["steer"] as? Bool, true)

        let t0 = makeLifecycleTurn(
            ref: "tsk_0",
            state: "COMPLETED",
            executionRef: "exe_0",
            continueSession: false,
            createdAt: "2026-12-31T09:58:00Z",
            startedAt: "2026-12-31T09:58:01Z",
            completedAt: "2026-12-31T09:59:00Z"
        )
        let t1Running = makeLifecycleTurn(
            ref: "tsk_1",
            state: "RUNNING",
            executionRef: "exe_1",
            parentTaskId: "tsk_0",
            createdAt: "2026-12-31T10:00:00Z",
            startedAt: "2026-12-31T10:00:01Z"
        )
        let t2QueuedCancelled = makeLifecycleTurn(
            ref: "tsk_2_cancelled",
            state: "CANCELLED",
            executionRef: nil,
            parentTaskId: "tsk_1",
            createdAt: "2026-12-31T10:00:30Z",
            startedAt: nil,
            completedAt: "2026-12-31T10:00:40Z"
        )
        let t3Queued = makeLifecycleTurn(
            ref: "tsk_3",
            state: "QUEUED",
            executionRef: nil,
            parentTaskId: "tsk_1",
            createdAt: "2026-12-31T10:01:00Z",
            startedAt: nil
        )
        let t4Queued = makeLifecycleTurn(
            ref: "tsk_4",
            state: "QUEUED",
            executionRef: nil,
            parentTaskId: "tsk_3",
            createdAt: "2026-12-31T10:01:30Z",
            startedAt: nil
        )

        let runningTurns = [t0, t1Running, t2QueuedCancelled, t3Queued, t4Queued]
        let partitionWhileRunning = MonitorStore.partitionTurns(runningTurns, fallback: t4Queued)
        XCTAssertEqual(partitionWhileRunning.primaryTurn.taskRef, "tsk_1")
        XCTAssertEqual(partitionWhileRunning.queuedBehindActive.map(\.taskRef), ["tsk_3", "tsk_4"])
        XCTAssertEqual(ActivityView.visibleTranscriptTurns(from: runningTurns).map(\.taskRef), ["tsk_0", "tsk_1"])

        let t1SteeredDone = makeLifecycleTurn(
            ref: "tsk_1",
            state: "CANCELLED",
            executionRef: "exe_1",
            parentTaskId: "tsk_0",
            createdAt: "2026-12-31T10:00:00Z",
            startedAt: "2026-12-31T10:00:01Z",
            completedAt: "2026-12-31T10:02:00Z"
        )
        let postSteerTurns = [t0, t1SteeredDone, t2QueuedCancelled, t3Queued, t4Queued]
        let partitionAfterSteer = MonitorStore.partitionTurns(postSteerTurns, fallback: t4Queued)
        XCTAssertEqual(partitionAfterSteer.primaryTurn.taskRef, "tsk_3")
        XCTAssertEqual(partitionAfterSteer.queuedBehindActive.map(\.taskRef), ["tsk_4"])
        XCTAssertEqual(
            ActivityView.visibleTranscriptTurns(from: postSteerTurns).map(\.taskRef),
            ["tsk_0", "tsk_1", "tsk_3"]
        )
    }
}
