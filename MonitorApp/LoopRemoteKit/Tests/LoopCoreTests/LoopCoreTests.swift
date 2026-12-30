import Foundation
import XCTest
@testable import LoopCore

private final class MockRemoteURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class LoopCoreTests: XCTestCase {
    private let fixtureValue = String(repeating: "a", count: 36)

    private func makeURL(scheme: String, host: String, port: Int?) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = port
        return comps.url!
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockRemoteURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testPairingPayloadParsesURIAndJSONAndRejectsPublicHTTP() {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        var comps = URLComponents()
        comps.scheme = "loop-remote"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "endpoint", value: hubURL.absoluteString),
            URLQueryItem(name: "token", value: fixtureValue),
            URLQueryItem(name: "label", value: "Hub")
        ]
        let parsedURI = RemotePairingPayload.parse(comps.url!.absoluteString)
        XCTAssertEqual(parsedURI?.endpoint, hubURL.absoluteString)
        XCTAssertEqual(parsedURI?.token, fixtureValue)
        XCTAssertEqual(parsedURI?.label, "Hub")

        let jsonObj: [String: String] = ["endpoint": hubURL.absoluteString, "token": "Bearer " + fixtureValue]
        let jsonData = try! JSONSerialization.data(withJSONObject: jsonObj)
        let parsedJSON = RemotePairingPayload.parse(String(data: jsonData, encoding: .utf8)!)
        XCTAssertEqual(parsedJSON?.token, fixtureValue)

        let badURL = makeURL(scheme: "http", host: "public.invalid", port: 18789)
        var bad = URLComponents()
        bad.scheme = "loop-remote"
        bad.host = "pair"
        bad.queryItems = [
            URLQueryItem(name: "endpoint", value: badURL.absoluteString),
            URLQueryItem(name: "token", value: fixtureValue)
        ]
        XCTAssertNil(RemotePairingPayload.parse(bad.url!.absoluteString))
    }

    func testEndpointPolicyAllowsTailnetAndLoopbackRejectsPublicNon443() {
        XCTAssertTrue(RemoteEndpointPolicy.validates(makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)))
        XCTAssertTrue(RemoteEndpointPolicy.validates(makeURL(scheme: "http", host: "127.0.0.1", port: 18788)))
        XCTAssertFalse(RemoteEndpointPolicy.validates(makeURL(scheme: "http", host: "hub.local.ts.net", port: 18789)))
        XCTAssertFalse(RemoteEndpointPolicy.validates(makeURL(scheme: "https", host: "public.invalid", port: 18789)))
    }

    func testRemoteHubClientNodesSubmitPaneInputAndCancel() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        MockRemoteURLProtocol.handler = { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.fixtureValue)
            let url = req.url!
            let path = url.path

            func ok(_ body: String) -> (HTTPURLResponse, Data) {
                (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }

            switch (req.httpMethod ?? "GET", path) {
            case ("GET", "/v1/nodes"):
                return ok("""
                {
                  "local_node": "p620",
                  "online_count": 3,
                  "offline_count": 0,
                  "total_active_count": 1,
                  "total_queued_count": 0,
                  "nodes": {
                    "p620": {"node": "p620", "host": "workstation-p620", "online": true, "active_count": 1, "queued_count": 0, "max_concurrent": 4, "active_workspaces": ["/work/dev/loop"], "providers": []},
                    "imac": {"node": "imac", "host": "imac", "online": true, "active_count": 0, "queued_count": 0, "max_concurrent": 4, "active_workspaces": [], "providers": []},
                    "air": {"node": "air", "host": "air", "online": true, "active_count": 0, "queued_count": 0, "max_concurrent": 4, "active_workspaces": [], "providers": []}
                  }
                }
                """)
            case ("POST", "/v1/tasks"):
                return ok(#"{"task_ref":"tsk_ios_1","state":"QUEUED","node":"imac"}"#)
            case ("GET", "/v1/tasks/tsk_ios_1/pane"):
                return ok(#"{"task_ref":"tsk_ios_1","alive":true,"captured":"running tests...\nPASS"}"#)
            case ("POST", "/v1/tasks/tsk_ios_1/input"):
                return ok(#"{"task_ref":"tsk_ios_1","sent":true,"state":"RUNNING"}"#)
            case ("POST", "/v1/tasks/tsk_ios_1/cancel"):
                return ok(#"{"task_ref":"tsk_ios_1","state":"CANCELLED","cancel_requested":true}"#)
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"error":"NOT_FOUND"}"#.utf8)
                )
            }
        }

        let nodes = try await client.nodes()
        XCTAssertEqual(nodes.onlineCount, 3)
        XCTAssertEqual(nodes.nodes.map(\.displayName), ["p620", "imac", "air"])

        let submitted = try await client.submitTask(RemoteSubmitTaskRequest(prompt: "check", node: "imac", readOnly: true))
        XCTAssertEqual(submitted.taskRef, "tsk_ios_1")

        let pane = try await client.pane("tsk_ios_1", lines: 60)
        XCTAssertEqual(pane.alive, true)
        XCTAssertEqual(pane.captured, "running tests...\nPASS")

        let inputResp = try await client.sendInput(taskRef: "tsk_ios_1", input: "A")
        XCTAssertEqual(inputResp.sent, true)

        let cancelResp = try await client.cancelTask(taskRef: "tsk_ios_1")
        XCTAssertEqual(cancelResp.state, "CANCELLED")
        XCTAssertTrue(cancelResp.cancelRequested)
    }

    func testRemoteHubClientMapsErrorStatusCodes() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        MockRemoteURLProtocol.handler = { req in
            (
                HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"error":"TASK_NOT_WAITING"}"#.utf8)
            )
        }

        do {
            _ = try await client.sendInput(taskRef: "tsk_42", input: "1")
            XCTFail("Expected conflict error")
        } catch let err as RemoteClientError {
            XCTAssertEqual(err, .conflict("TASK_NOT_WAITING"))
        }
    }

    func testPollingPolicyCadenceAndFreshness() {
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: false), 2)
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: false, lowPowerMode: false), 15)
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: true), 15)
        XCTAssertEqual(MonitorPollingPolicy.freshnessLimit(hasActiveTasks: true, lowPowerMode: false), 10)
    }

    func testTranscriptBuilderStripsToolResultNoiseAndCoalescesSteps() {
        let messages: [RemoteActivityMessage] = [
            RemoteActivityMessage(
                id: "1",
                ordinal: 1,
                kind: "feedback",
                text: "[Loop Shared Memory]\n...\n[User Task]\n修复三处标度与单边撤单缺陷",
                role: "user",
                itemType: "message"
            ),
            RemoteActivityMessage(
                id: "2",
                ordinal: 2,
                kind: "feedback",
                text: "**Plan** · 1/2 steps\n- [x] 检查撤单状态机\n- [/] 运行回归测试",
                itemType: "tool_call"
            ),
            RemoteActivityMessage(
                id: "3",
                ordinal: 3,
                kind: "feedback",
                text: "Read kernel/src/quote.rs",
                itemType: "tool_call",
                toolName: "view_file"
            ),
            RemoteActivityMessage(
                id: "4",
                ordinal: 4,
                kind: "feedback",
                text: "**Tool result**\n\n> 200 lines of raw file dump",
                itemType: "tool_result"
            ),
            RemoteActivityMessage(
                id: "5",
                ordinal: 5,
                kind: "feedback",
                text: "Read kernel/src/cancel.rs",
                itemType: "tool_call",
                toolName: "view_file"
            ),
            RemoteActivityMessage(
                id: "6",
                ordinal: 6,
                kind: "feedback",
                text: "**Tool error**\n\n> Command exited with code 1",
                itemType: "tool_result",
                isError: true
            ),
            RemoteActivityMessage(
                id: "6b",
                ordinal: 7,
                kind: "feedback",
                text: "<SYSTEM_MESSAGE>Command exited with code 1</SYSTEM_MESSAGE>",
                itemType: "status",
                isError: true
            ),
            RemoteActivityMessage(
                id: "7",
                ordinal: 8,
                kind: "result",
                text: "**Result · COMPLETED**\n\n已完成三处标度归一化与撤单修复。",
                itemType: "result"
            ),
        ]

        let snap = RemoteTranscriptBuilder.build(from: messages, isTerminal: true)
        XCTAssertEqual(snap.userPrompts, ["修复三处标度与单边撤单缺陷"])
        XCTAssertEqual(snap.planSteps.count, 2)
        XCTAssertEqual(snap.planSteps.map(\.state), [.completed, .completed])
        XCTAssertEqual(snap.executionFeed.count, 1)
        XCTAssertEqual(snap.executionFeed[0].label, "Explored 2 files")
        XCTAssertFalse(snap.executionFeed.contains(where: { $0.label.lowercased().contains("tool result") || $0.label.lowercased().contains("tool error") }))
        XCTAssertEqual(snap.assistantEntries.count, 1)
        XCTAssertEqual(snap.assistantEntries[0].markdown, "已完成三处标度归一化与撤单修复。")

        // When a failed task already presents a blocker card, suppress duplicate provider error noise in EXECUTION.
        let blockedSnap = RemoteTranscriptBuilder.build(
            from: [
                RemoteActivityMessage(
                    id: "err_1",
                    ordinal: 1,
                    kind: "error",
                    text: "Provider error · PROVIDER_START_TIMEOUT",
                    itemType: "error",
                    isError: true
                )
            ],
            isTerminal: true,
            hasBlocker: true
        )
        XCTAssertTrue(blockedSnap.executionFeed.isEmpty)

        // Truncated `[Upstream Task Context: ...]` wrapper whose `[Your Task]` tail was cut off
        // must not leak raw system boilerplate into `userPrompts`.
        let truncatedUpstreamSnap = RemoteTranscriptBuilder.build(
            from: [
                RemoteActivityMessage(
                    id: "up_1",
                    ordinal: 1,
                    kind: "prompt",
                    text: "[Upstream Task Context: tsk_54bf0336ee9d127843c20aec]\nstatus: COMPLETED\nresult: ...",
                    truncated: true,
                    role: "user",
                    itemType: "message"
                )
            ],
            isTerminal: false
        )
        XCTAssertTrue(truncatedUpstreamSnap.userPrompts.isEmpty)
    }

    func testRemoteHubClientArchivesAndActivityRoutes() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        MockRemoteURLProtocol.handler = { req in
            let url = req.url!
            func ok(_ body: String) -> (HTTPURLResponse, Data) {
                (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(body.utf8)
                )
            }
            switch (req.httpMethod ?? "GET", url.path) {
            case ("GET", "/v1/archives"):
                return ok(#"{"schema_version":"1","items":[{"task_ref":"tsk_a","execution_ref":"exe_a","title":"Archived A","archived_at":"2026-12-13T00:00:00Z"}]}"#)
            case ("POST", "/v1/archives"):
                return ok(#"{"schema_version":"1","items":[{"task_ref":"tsk_a","execution_ref":"exe_a","title":"Archived A","archived_at":"2026-12-13T00:00:00Z"},{"task_ref":"tsk_b","execution_ref":null,"title":"Archived B","archived_at":"2026-12-13T01:00:00Z"}]}"#)
            case ("DELETE", "/v1/archives/tsk_b"):
                return ok(#"{"schema_version":"1","items":[{"task_ref":"tsk_a","execution_ref":"exe_a","title":"Archived A","archived_at":"2026-12-13T00:00:00Z"}]}"#)
            case ("GET", "/v1/tasks/tsk_live/activity"):
                return ok(#"{"schema_version":"1","task_ref":"tsk_live","execution_ref":"exe_1","availability":"AVAILABLE","items":[{"id":"m1","ordinal":1,"revision":1,"kind":"feedback","text":"Ran cargo test","truncated":false}],"next_cursor":"cur_1","has_more":false}"#)
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"error":"NOT_FOUND"}"#.utf8)
                )
            }
        }

        let listed = try await client.archives()
        XCTAssertEqual(listed.items.map(\.taskRef), ["tsk_a"])

        let added = try await client.archiveTasks([
            RemoteArchiveEntry(taskRef: "tsk_b", executionRef: nil, title: "Archived B", archivedAt: "2026-12-13T01:00:00Z")
        ])
        XCTAssertEqual(added.items.count, 2)

        let restored = try await client.unarchiveTask("tsk_b")
        XCTAssertEqual(restored.items.map(\.taskRef), ["tsk_a"])

        let act = try await client.activity("tsk_live", executionRef: "exe_1")
        XCTAssertEqual(act.items.count, 1)
        XCTAssertEqual(act.nextCursor, "cur_1")
    }

    // MARK: - Notification Engine Tests

    private func makeTask(
        ref: String,
        title: String,
        host: String = "workstation-p620",
        state: String,
        stage: String,
        summary: String? = nil,
        blocker: String? = nil
    ) -> ObservedTask {
        let now = "2026-12-18T11:00:00Z"
        return ObservedTask(
            schemaVersion: "1",
            taskRef: ref,
            executionRef: "exe_1",
            project: "loop",
            title: title,
            host: host,
            state: state,
            stage: stage,
            executionState: state,
            executionStage: stage,
            model: ModelIdentity(logical: "agy", resolved: "gemini-4-neon-high"),
            reasoning: nil,
            currentActivity: CurrentActivity(kind: "status", label: stage, observedAt: now),
            blocker: blocker.map { Blocker(code: "input", message: $0) },
            timestamps: TaskTimestamps(
                createdAt: now,
                updatedAt: now,
                lastProgressAt: now,
                startedAt: now,
                completedAt: nil,
                observedAt: now
            ),
            elapsedSeconds: 12,
            codexRunning: state == "RUNNING",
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
                provider: RouteComponent(identifier: "agy", status: "resolved"),
                transport: RouteComponent(identifier: "https", status: "resolved")
            ),
            phases: [],
            progressPercent: nil,
            progressBasis: "reported",
            recentEvents: EventPage(
                schemaVersion: nil,
                taskRef: ref,
                observedAt: now,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "recent"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: summary.map { text in
                FinalResult(
                    executionRef: "exe_1",
                    status: state,
                    summary: text,
                    validation: nil,
                    blockers: nil,
                    nextState: nil,
                    receivedAt: now,
                    changedFiles: nil,
                    textTruncated: false,
                    redaction: "none"
                )
            },
            artifacts: [],
            artifactsStatus: "none",
            menuState: state.lowercased(),
            parentTaskId: nil,
            jobs: [],
            readOnly: false
        )
    }

    func testNotificationTrackerPrimesBaselineAndEmitsTransitions() {
        var tracker = LoopNotificationTracker()
        let prefs = LoopNotificationPreferences.default

        let initial = [
            makeTask(ref: "tsk_run1", title: "Alpha Build", state: "RUNNING", stage: "RUNNING"),
            makeTask(ref: "tsk_run2", title: "Beta Audit", state: "RUNNING", stage: "RUNNING"),
            makeTask(ref: "tsk_run3", title: "Gamma Test", state: "RUNNING", stage: "RUNNING"),
            makeTask(ref: "tsk_old_done", title: "Old Done", state: "COMPLETED", stage: "COMPLETED"),
            makeTask(ref: "tsk_pending_abc", title: "Pending", state: "WAITING_INPUT", stage: "WAITING_INPUT")
        ]
        // Cold-start baseline emits zero notifications.
        XCTAssertTrue(tracker.ingestTasks(initial, preferences: prefs).isEmpty)

        // Transition tasks into waitingInput, failed, and completed.
        let next = [
            makeTask(ref: "tsk_run1", title: "Alpha Build", state: "WAITING_INPUT", stage: "WAITING_INPUT", blocker: "需要确认部署目标"),
            makeTask(ref: "tsk_run2", title: "Beta Audit", state: "FAILED", stage: "FAILED", blocker: "cargo test 失败"),
            makeTask(ref: "tsk_run3", title: "Gamma Test", state: "COMPLETED", stage: "COMPLETED", summary: "42 tests passed"),
            makeTask(ref: "tsk_old_done", title: "Old Done", state: "COMPLETED", stage: "COMPLETED"),
            makeTask(ref: "tsk_pending_abc", title: "Pending", state: "FAILED", stage: "FAILED")
        ]
        let emitted = tracker.ingestTasks(next, preferences: prefs)
        XCTAssertEqual(emitted.count, 3)
        // High priority events (waitingInput / taskFailed) sort before taskCompleted.
        XCTAssertTrue(emitted[0].isHighPriority)
        XCTAssertTrue(emitted[1].isHighPriority)
        XCTAssertEqual(emitted[2].kind, .taskCompleted)
        XCTAssertEqual(emitted[2].taskRef, "tsk_run3")
        XCTAssertEqual(emitted[2].body, "42 tests passed")

        let waiting = emitted.first { $0.kind == .waitingInput }
        XCTAssertEqual(waiting?.title, "需要输入 · p620")
        XCTAssertEqual(waiting?.subtitle, "Alpha Build")
        XCTAssertEqual(waiting?.body, "需要确认部署目标")

        // Identical subsequent snapshot emits zero duplicates.
        XCTAssertTrue(tracker.ingestTasks(next, preferences: prefs).isEmpty)
    }

    func testNotificationTrackerCruiseProposalsAndPreferences() {
        var tracker = LoopNotificationTracker()
        let baseProposal = CruiseProposal(
            id: "crp_1",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "既有提案",
            proposalType: "体验优化",
            impact: "基线提案不应触发提醒",
            whyNow: "基线",
            actionPrompt: "check",
            demoHint: nil,
            sourceUrl: nil,
            sourceLabel: nil,
            status: "pending",
            createdAt: "2026-12-18T10:00:00Z",
            decidedAt: nil,
            dismissReason: nil
        )
        XCTAssertTrue(tracker.ingestCruiseProposals([baseProposal], preferences: .default).isEmpty)

        let newPending = CruiseProposal(
            id: "crp_2",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "新增桌面通知",
            proposalType: "体验优化",
            impact: "任务状态变化时即时提醒",
            whyNow: "高优先级",
            actionPrompt: "implement",
            demoHint: nil,
            sourceUrl: nil,
            sourceLabel: nil,
            status: "pending",
            createdAt: "2026-12-18T11:00:00Z",
            decidedAt: nil,
            dismissReason: nil
        )
        let newDismissed = CruiseProposal(
            id: "crp_3",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发",
            title: "已忽略提案",
            proposalType: nil,
            impact: nil,
            whyNow: "忽略",
            actionPrompt: "noop",
            demoHint: nil,
            sourceUrl: nil,
            sourceLabel: nil,
            status: "dismissed",
            createdAt: "2026-12-18T11:01:00Z",
            decidedAt: "2026-12-18T11:02:00Z",
            dismissReason: nil
        )

        var disabledCruisePrefs = LoopNotificationPreferences.default
        disabledCruisePrefs.cruiseProposal = false
        XCTAssertTrue(tracker.ingestCruiseProposals([baseProposal, newPending, newDismissed], preferences: disabledCruisePrefs).isEmpty)

        // Reset and re-verify with cruiseProposal enabled.
        tracker.reset()
        XCTAssertTrue(tracker.ingestCruiseProposals([baseProposal], preferences: .default).isEmpty)
        let events = tracker.ingestCruiseProposals([baseProposal, newPending, newDismissed], preferences: .default)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].kind, .cruiseProposal)
        XCTAssertEqual(events[0].proposalId, "crp_2")
        XCTAssertEqual(events[0].title, "Cruise 新提案 · Loop 开发")
        XCTAssertEqual(events[0].subtitle, "新增桌面通知")
    }

    func testCruiseProposalInferReadOnlyFailsClosedOnReadOnlyMarkers() throws {
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "全程只读，不要执行 git commit"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "不修改文件、不提交代码"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "架构演进",
                actionPrompt: "禁止修改任何文件"
            )
        )
        XCTAssertTrue(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "\(CruiseProposal.readOnlyMarker)\n核查最近 git commit 与提交代码历史"
            )
        )
        XCTAssertFalse(
            CruiseProposal.inferReadOnly(
                proposalType: "缺陷修复",
                actionPrompt: "收敛补丁并执行 git commit"
            )
        )

        // Even if an older server payload explicitly serialized `"read_only": false`,
        // decoding fails closed to `true` when read-only markers are present.
        let payload = """
        {
          "id": "crp_neg_git_commit",
          "capsule_id": "loop-dev",
          "capsule_name": "Loop 开发",
          "title": "只读复核",
          "proposal_type": "架构演进",
          "why_now": "复核边界",
          "action_prompt": "全程只读，不要执行 git commit",
          "read_only": false,
          "status": "pending",
          "created_at": "2026-12-20T02:00:00Z"
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(CruiseProposal.self, from: payload)
        XCTAssertTrue(decoded.readOnly)
    }

    func testStructuredOptionParserCachesPositiveAndNegativeResultsDeterministically() {
        let choiceMarkdown = """
        请确认发布方案：
        - A (推荐): 仅更新 iOS 客户端连接与缓存层
        - B: 同步重启全部节点守护进程
        """
        let first = StructuredOptionParser.parse(choiceMarkdown)
        let second = StructuredOptionParser.parse(choiceMarkdown)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first?.options.count, 2)

        let plainSummary = "已完成 42 项单元测试回归验证，所有指标符合门禁要求。"
        XCTAssertNil(StructuredOptionParser.parse(plainSummary))
        XCTAssertNil(StructuredOptionParser.parse(plainSummary))
    }

    func testRemoteHubClientIdentifierFastPathRejectsInvalidCharacters() async throws {
        let hubURL = makeURL(scheme: "https", host: "hub.local.ts.net", port: 18789)
        let session = makeMockSession()
        let client = try RemoteHubClient(baseURL: hubURL, bearerToken: fixtureValue, session: session)

        for bad in ["", "../etc/passwd", "tsk space", "tsk/1", String(repeating: "x", count: 129)] {
            do {
                _ = try await client.task(bad)
                XCTFail("Expected badRequest for \(bad)")
            } catch let err as RemoteClientError {
                XCTAssertEqual(err, .badRequest("INVALID_IDENTIFIER"))
            }
        }
    }
}
