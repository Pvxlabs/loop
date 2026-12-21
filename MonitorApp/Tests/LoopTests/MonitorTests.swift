import Foundation
import XCTest
@testable import Loop

private func responseObject(_ name: String) throws -> [String: Any] {
    let file = try XCTUnwrap(Bundle.module.url(forResource: "api-examples", withExtension: "json"))
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    XCTAssertEqual(root["synthetic_fixture"] as? Bool, true)
    let examples = try XCTUnwrap(root["examples"] as? [[String: Any]])
    let record = try XCTUnwrap(examples.first { $0["name"] as? String == name })
    return try XCTUnwrap(record["response"] as? [String: Any])
}

private func example<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: responseObject(name)))
}

final class MonitorModelTests: XCTestCase {
    func testWireExamplesAndStateSafety() throws {
        let health = try example("health", as: ObserverHealth.self)
        XCTAssertEqual(health.authorityLiveness, "UNKNOWN")
        let active = try example("active", as: TaskPage.self)
        XCTAssertEqual(active.items.first?.displayState, .running)
        XCTAssertNil(active.items.first?.progressPercent)
        XCTAssertEqual(active.items.first?.progressBasis, "NO_PERSISTED_DENOMINATOR")
        let passed = try example("pass_detail", as: ObservedTask.self)
        XCTAssertEqual(passed.displayState, .passed)
        XCTAssertEqual(passed.finalResult?.executionRef, passed.executionRef)
        let blocked = try example("blocked_detail", as: ObservedTask.self)
        XCTAssertEqual(blocked.displayState, .blocked) // A historical PASS does not override BLOCKED.
        let unknown = try example("unknown_detail", as: ObservedTask.self)
        XCTAssertEqual(unknown.displayState, .unknown)
        let events = try example("events", as: EventPage.self)
        XCTAssertEqual(events.coverage, "PARTIAL")
        XCTAssertEqual(events.items.count, 2)
    }

    func testFailedCancelledAndMismatchedExecutionNeverPass() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var record = try responseObject("pass_detail")
        record["state"] = "FAILED"
        var task = try decoder.decode(ObservedTask.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertEqual(task.displayState, .blocked)
        record["state"] = "CANCELLED"
        task = try decoder.decode(ObservedTask.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertEqual(task.displayState, .idle)
        record["state"] = "COMPLETED"
        var result = try XCTUnwrap(record["final_result"] as? [String: Any])
        result["execution_ref"] = "different_execution"
        record["final_result"] = result
        task = try decoder.decode(ObservedTask.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertEqual(task.displayState, .idle)
    }

    func testInvalidEndpointIsRejected() {
        for value in ["http://example.test", "https://user@example.test", "https://example.test/path",
                      "https://example.test/?q=sample", "https://example.com:18789"] {
            XCTAssertThrowsError(try ObserverClient(baseURL: URL(string: value)!))
        }
    }

    func testTailnetEndpointIsAcceptedOnTheEnginePort() throws {
        let tailnet = try XCTUnwrap(URL(string: "https://workstation-p620.tail691100.ts.net:18789"))
        XCTAssertTrue(ObserverEndpointPolicy.validates(tailnet))
        XCTAssertNoThrow(try ObserverClient(baseURL: tailnet,
                                            candidateCredential: String(repeating: "x", count: 48)))
        XCTAssertTrue(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "https://p620.example.ts.net"))))
        XCTAssertTrue(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "https://127.0.0.1:18789"))))
        XCTAssertTrue(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "https://p620:18789"))))
        XCTAssertTrue(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "http://127.0.0.1:18788"))))
        XCTAssertFalse(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "http://workstation-p620.tail691100.ts.net:18789"))))
        XCTAssertFalse(ObserverEndpointPolicy.validates(
            try XCTUnwrap(URL(string: "https://example.com:18789"))))
    }
}

private final class StubProtocol: URLProtocol {
    static var status = 200
    static var payload = Data()
    static var observedMethod: String?
    static var observedAuthorization: String?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.observedMethod = request.httpMethod
        Self.observedAuthorization = request.value(forHTTPHeaderField: "Authorization")
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class MonitorClientTests: XCTestCase {
    private func client() throws -> ObserverClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: configuration)
        return try ObserverClient(baseURL: URL(string: "https://observer.example.test")!,
                                  session: session, credential: { String(repeating: "x", count: 32) })
    }

    func testGetOnlyAndAuthorization() async throws {
        let health: ObserverHealth = try example("health", as: ObserverHealth.self)
        StubProtocol.status = 200
        StubProtocol.payload = try JSONEncoder.observerWire.encode(health)
        let value = try await client().health()
        XCTAssertEqual(value.schemaVersion, "1")
        XCTAssertEqual(StubProtocol.observedMethod, "GET")
        XCTAssertEqual(StubProtocol.observedAuthorization, "Bearer " + String(repeating: "x", count: 32))
    }

    func testHTTPFailureAndResponseBound() async throws {
        let service = try client()
        StubProtocol.status = 401
        StubProtocol.payload = Data()
        do { _ = try await service.health(); XCTFail("Expected 401") }
        catch MonitorError.server(401) { }
        StubProtocol.status = 200
        StubProtocol.payload = Data(repeating: 65, count: 2 * 1024 * 1024 + 1)
        do { _ = try await service.health(); XCTFail("Expected response bound") }
        catch MonitorError.invalidResponse { }
    }
}

private extension JSONEncoder {
    static var observerWire: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

private actor FixtureService: ObserverServing {
    let healthValue: ObserverHealth
    let taskValue: ObservedTask
    let eventValue: EventPage
    init() throws {
        healthValue = try example("health", as: ObserverHealth.self)
        taskValue = try example("pass_detail", as: ObservedTask.self)
        eventValue = try example("events", as: EventPage.self)
    }
    func health() async throws -> ObserverHealth { healthValue }
    func tasks(active: Bool, offset: Int) async throws -> TaskPage {
        let page: TaskPage = try example("active", as: TaskPage.self)
        // One item on both pages is enough to exercise deduplication and selection.
        return page
    }
    func task(_ ref: String) async throws -> ObservedTask { taskValue }
    func events(_ ref: String, after: String?) async throws -> EventPage { eventValue }
}

final class MonitorStoreTests: XCTestCase {
    private let fixtureNow = Date()

    private func recentTimestamp(secondsAgo: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: fixtureNow.addingTimeInterval(-secondsAgo))
    }

    private func snapshot(state: String, execution: String = "exec_snapshot",
                          observed: String = "2026-10-01T05:40:00Z", pass: Bool = false) throws -> ObservedTask {
        let original = try example("pass_detail", as: ObservedTask.self)
        let encoded = try JSONEncoder.observerWire.encode(original)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        record["execution_ref"] = execution
        record["state"] = state
        record["execution_state"] = state
        record["stage"] = state
        record["execution_stage"] = state
        record["codex_running"] = true // Stale liveness must not outrank completion.
        if pass {
            var result = try XCTUnwrap(record["final_result"] as? [String: Any])
            result["execution_ref"] = execution
            record["final_result"] = result
        } else { record["final_result"] = NSNull() }
        var timestamps = try XCTUnwrap(record["timestamps"] as? [String: Any])
        // Keep the synthetic snapshot inside the default one-day filter. The
        // test changes observation time to exercise merge ordering; leaving the
        // fixture's original September progress timestamp would hide the row
        // before status/count assertions run.
        timestamps["last_progress_at"] = observed
        timestamps["updated_at"] = observed
        timestamps["observed_at"] = observed
        timestamps["completed_at"] = state == "COMPLETED" ? observed : NSNull()
        record["timestamps"] = timestamps
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ObservedTask.self, from: JSONSerialization.data(withJSONObject: record))
    }

    @MainActor
    func testNewBlockedDetailRefreshesTheSameExecutionRow() async throws {
        let row = try snapshot(state: "FAILED")
        let detail = try snapshot(state: "BLOCKED", observed: "2026-10-01T05:41:00Z")
        let store = MonitorStore(service: SnapshotService(row: row, detail: detail))
        await store.refresh()
        XCTAssertEqual(store.active.first?.monitorStatus, .failed)
        await store.select(row.taskRef)
        XCTAssertEqual(store.selected?.monitorStatus, .blocked)
        XCTAssertEqual(store.active.first?.monitorStatus, .blocked)
        XCTAssertTrue(try XCTUnwrap(store.active.first).rowTail(status: .blocked).hasPrefix("Blocked "))
    }

    @MainActor
    func testOldOrDifferentExecutionDetailCannotOverwriteNewerRow() async throws {
        let row = try snapshot(state: "CODEX_RUNNING")
        for detail in [
            try snapshot(state: "BLOCKED", execution: "exec_older"),
            try snapshot(state: "BLOCKED", observed: "2026-10-01T05:39:00Z")
        ] {
            let store = MonitorStore(service: SnapshotService(row: row, detail: detail))
            await store.refresh()
            await store.select(row.taskRef)
            XCTAssertEqual(store.active.first?.monitorStatus, .running)
            XCTAssertEqual(store.active.first?.executionRef, row.executionRef)
        }
    }

    @MainActor
    func testRefreshAndEventDeduplication() async throws {
        let service = try FixtureService()
        let store = MonitorStore(service: service)
        await store.refresh()
        XCTAssertEqual(store.connection, .connected)
        XCTAssertEqual(store.active.count, 1)
        await store.select(store.active[0].taskRef)
        XCTAssertEqual(store.selected?.displayState, .passed)
        XCTAssertEqual(store.events.count, 2)
        await store.loadMoreEvents()
        XCTAssertEqual(store.events.count, 2)
        XCTAssertEqual(store.eventCoverage, "PARTIAL")
    }

    @MainActor
    func testCompletedRecentSnapshotWinsOverOlderActiveSnapshotForSameExecution() async throws {
        let running = try snapshot(state: "CODEX_RUNNING", observed: recentTimestamp(secondsAgo: 136))
        let completed = try snapshot(state: "COMPLETED", observed: recentTimestamp(secondsAgo: 120))
        let store = MonitorStore(service: OverlappingPagesService(active: running, recent: completed))

        await store.refresh()

        XCTAssertEqual(store.allTasks.count, 1)
        XCTAssertEqual(store.allTasks.first?.monitorStatus, .completed)
        XCTAssertEqual(store.counts[.completed], 1)
        XCTAssertEqual(store.counts[.active], 0)
    }

    @MainActor
    func testTerminalDetailAlignsRowAndSurvivesRefreshAndDeselection() async throws {
        // The terminal detail is the freshest snapshot for this execution:
        // `updatedAt` is authoritative, so it must win over the older RUNNING
        // list row and survive refresh/deselection.
        let row = try snapshot(state: "CODEX_RUNNING", observed: recentTimestamp(secondsAgo: 30))
        let detail = try snapshot(state: "COMPLETED", observed: recentTimestamp(secondsAgo: 10), pass: true)
        let store = MonitorStore(service: SnapshotService(row: row, detail: detail))
        await store.refresh()
        await store.select(row.taskRef, executionRef: row.executionRef)
        for _ in 0..<2 {
            let resolved = try XCTUnwrap(store.allTasks.first)
            XCTAssertEqual(resolved.monitorStatus, .completed)
            XCTAssertEqual(resolved.displayState, .passed)
            XCTAssertEqual(resolved.stage, "COMPLETED")
            XCTAssertEqual(resolved.durationText, detail.durationText)
            XCTAssertEqual(store.selected?.durationText, detail.durationText)
            XCTAssertEqual(store.selectedStatus, .completed)
            XCTAssertEqual(store.counts[.active], 0)
            XCTAssertEqual(store.counts[.completed], 1)
            await store.refresh()
        }
        store.clearSelection()
        await store.refresh()
        XCTAssertEqual(store.allTasks.first?.monitorStatus, .completed)
        await store.select(row.taskRef, executionRef: row.executionRef)
        XCTAssertEqual(store.selected?.displayState, .passed)
    }

    @MainActor
    func testOlderRunningGetCannotRollBackANewerTerminalInEitherPageOrder() async throws {
        // A later GET can still carry a stale RUNNING snapshot. Its older
        // `updatedAt` must lose to the newer terminal state, in either page
        // order. (A RUNNING snapshot with a *newer* `updatedAt` does win — see
        // `testCompletedRecentSnapshotWinsOverOlderActiveSnapshotForSameExecution`.)
        let running = try snapshot(state: "CODEX_RUNNING", observed: recentTimestamp(secondsAgo: 30))
        for state in ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"] {
            let terminal = try snapshot(state: state, observed: recentTimestamp(secondsAgo: 10))
            for (active, recent) in [(running, terminal), (terminal, running)] {
                let store = MonitorStore(service: OverlappingPagesService(active: active, recent: recent))
                await store.refresh()
                XCTAssertEqual(store.allTasks.count, 1)
                XCTAssertEqual(store.allTasks.first?.monitorStatus, terminal.monitorStatus)
                await store.select(terminal.taskRef, executionRef: terminal.executionRef)
                XCTAssertEqual(store.selectedStatus, terminal.monitorStatus)
            }
        }
    }

    @MainActor
    func testOlderDetailUsesSameNewerSnapshotAsList() async throws {
        let row = try snapshot(state: "CODEX_RUNNING", observed: recentTimestamp(secondsAgo: 10))
        let detail = try snapshot(state: "BLOCKED", observed: recentTimestamp(secondsAgo: 30))
        let store = MonitorStore(service: SnapshotService(row: row, detail: detail))
        await store.refresh()
        await store.select(row.taskRef, executionRef: row.executionRef)
        XCTAssertEqual(store.selectedStatus, .running)
        XCTAssertEqual(store.selected?.stage, store.allTasks.first?.stage)
        XCTAssertEqual(store.selected?.durationText, store.allTasks.first?.durationText)
    }

    @MainActor
    func testNewExecutionRemainsDistinctFromHistoricalExecutionForSameTask() async throws {
        let old = try snapshot(state: "COMPLETED", execution: "exec_old", observed: recentTimestamp(secondsAgo: 596))
        let current = try snapshot(state: "CODEX_RUNNING", execution: "exec_new", observed: recentTimestamp(secondsAgo: 120))
        let store = MonitorStore(service: OverlappingPagesService(active: current, recent: old))

        await store.refresh()

        XCTAssertEqual(store.allTasks.map(\.executionRef), ["exec_new", "exec_old"] as [String?])
        XCTAssertEqual(store.allTasks.map(\.monitorStatus), [.running, .completed])
        XCTAssertEqual(store.sidebarSnapshot.map(\.task.executionRef), ["exec_new"] as [String?])
        XCTAssertEqual(store.counts[.active], 1)
        XCTAssertEqual(store.counts[.completed], 0)
    }

    @MainActor
    func testNewerRunningSnapshotBeatsOlderTerminalRecentSnapshot() async throws {
        // Same execution identity: the 30s recent cache still holds the old
        // COMPLETED snapshot while the 2s active page already reports RUNNING
        // with a newer `updatedAt`. The live snapshot must win.
        let running = try snapshot(state: "CODEX_RUNNING", observed: recentTimestamp(secondsAgo: 5))
        let completed = try snapshot(state: "COMPLETED", observed: recentTimestamp(secondsAgo: 40))
        let store = MonitorStore(service: OverlappingPagesService(active: running, recent: completed))

        await store.refresh()

        XCTAssertEqual(store.allTasks.count, 1)
        XCTAssertEqual(store.allTasks.first?.monitorStatus, .running)
        XCTAssertEqual(store.counts[.active], 1)
        XCTAssertEqual(store.counts[.completed], 0)
    }

    @MainActor
    func testRetriedAttemptRepresentsRunningInsteadOfOlderFailedAttempt() async throws {
        let failed = try snapshot(state: "FAILED", execution: "exec_1",
                                  observed: recentTimestamp(secondsAgo: 600))
        let running = try snapshot(state: "CODEX_RUNNING", execution: "exec_2",
                                   observed: recentTimestamp(secondsAgo: 5))
        let store = MonitorStore(service: OverlappingPagesService(active: running, recent: failed))

        await store.refresh()

        let thread = try XCTUnwrap(store.sidebarSnapshot.first)
        XCTAssertEqual(thread.task.executionRef, "exec_2")
        XCTAssertEqual(thread.task.monitorStatus, .running,
                       "the failed attempt must not shadow the running retry")
    }

    @MainActor
    func testHistoricalSelectionKeepsExactSnapshotWhenDetailEndpointReturnsCurrentExecution() async throws {
        let old = try snapshot(state: "COMPLETED", execution: "exec_old", observed: recentTimestamp(secondsAgo: 596))
        let current = try snapshot(state: "CODEX_RUNNING", execution: "exec_new", observed: recentTimestamp(secondsAgo: 120))
        let store = MonitorStore(service: OverlappingPagesService(active: current, recent: old))

        await store.refresh()
        await store.select(old.taskRef, executionRef: old.executionRef)

        XCTAssertEqual(store.selected?.executionRef, "exec_old")
        XCTAssertTrue(store.selectedDetailIncomplete)
        XCTAssertEqual(store.errorCategory, "Exact historical execution detail unavailable")
    }

    private func makeThreadTask(
        ref: String,
        execution: String,
        state: String,
        parentTaskId: String? = nil,
        continueSession: Bool? = nil,
        tmuxSession: String? = nil,
        createdAt: String,
        observedAt: String
    ) throws -> ObservedTask {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var record = try responseObject("pass_detail")
        record["task_ref"] = ref
        record["execution_ref"] = execution
        record["state"] = state
        record["execution_state"] = state
        record["stage"] = state == "CANCELLED" ? "CANCELLED" : (state == "CODEX_RUNNING" ? "RUNNING" : "COMPLETED")
        record["codex_running"] = (state == "CODEX_RUNNING")
        if let parentTaskId {
            record["parent_task_id"] = parentTaskId
        } else {
            record.removeValue(forKey: "parent_task_id")
        }
        if let continueSession {
            record["continue_session"] = continueSession
        } else {
            record.removeValue(forKey: "continue_session")
        }
        if let tmuxSession {
            record["tmux_session"] = tmuxSession
        } else {
            record.removeValue(forKey: "tmux_session")
        }
        var timestamps = try XCTUnwrap(record["timestamps"] as? [String: Any])
        timestamps["created_at"] = createdAt
        timestamps["updated_at"] = observedAt
        timestamps["observed_at"] = observedAt
        record["timestamps"] = timestamps
        return try decoder.decode(ObservedTask.self, from: JSONSerialization.data(withJSONObject: record))
    }

    @MainActor
    func testDetachedChildWithParentTaskIdAndContinueSessionFalseStaysSeparateThread() async throws {
        let parent = try makeThreadTask(
            ref: "tsk_8ff84cd8a467c956dcf2921a",
            execution: "exec_carbon_1",
            state: "CODEX_RUNNING",
            parentTaskId: nil,
            continueSession: false,
            tmuxSession: "loop-8ff84cd8a467",
            createdAt: recentTimestamp(secondsAgo: 120),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        let child = try makeThreadTask(
            ref: "tsk_0cf69fbaee86c8f8eaaef533",
            execution: "exec_opus_1",
            state: "CANCELLED",
            parentTaskId: parent.taskRef,
            continueSession: false,
            tmuxSession: "loop-0cf69fbaee86",
            createdAt: recentTimestamp(secondsAgo: 60),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        XCTAssertEqual(child.parentTaskId, parent.taskRef)
        XCTAssertEqual(child.continueSession, false)

        let store = MonitorStore(service: MultiTaskListService(active: [parent], recent: [parent, child]))
        await store.refresh()

        XCTAssertEqual(store.conversationTurns(for: parent).map(\.taskRef), [parent.taskRef])
        XCTAssertEqual(store.conversationTurns(for: child).map(\.taskRef), [child.taskRef])
    }

    @MainActor
    func testContinuedChildWithParentTaskIdAndContinueSessionTrueMergesIntoOneThread() async throws {
        let parent = try makeThreadTask(
            ref: "tsk_turn_root_1",
            execution: "exec_turn_1",
            state: "COMPLETED",
            parentTaskId: nil,
            continueSession: false,
            tmuxSession: "loop-turn-root",
            createdAt: recentTimestamp(secondsAgo: 180),
            observedAt: recentTimestamp(secondsAgo: 5)
        )
        let child = try makeThreadTask(
            ref: "tsk_turn_followup_2",
            execution: "exec_turn_2",
            state: "CODEX_RUNNING",
            parentTaskId: parent.taskRef,
            continueSession: true,
            tmuxSession: "loop-turn-followup",
            createdAt: recentTimestamp(secondsAgo: 30),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        let store = MonitorStore(service: MultiTaskListService(active: [child], recent: [parent, child]))
        await store.refresh()

        XCTAssertEqual(store.conversationTurns(for: parent).map(\.taskRef), [parent.taskRef, child.taskRef])
        XCTAssertEqual(store.conversationTurns(for: child).map(\.taskRef), [parent.taskRef, child.taskRef])
    }

    @MainActor
    func testLegacyChildWithoutContinueSessionAndDistinctTmuxSessionStaysSeparateThread() async throws {
        let parent = try makeThreadTask(
            ref: "tsk_legacy_parent_1",
            execution: "exec_legacy_1",
            state: "CODEX_RUNNING",
            parentTaskId: nil,
            continueSession: nil,
            tmuxSession: "loop-legacy-parent",
            createdAt: recentTimestamp(secondsAgo: 120),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        let child = try makeThreadTask(
            ref: "tsk_legacy_child_2",
            execution: "exec_legacy_2",
            state: "CANCELLED",
            parentTaskId: parent.taskRef,
            continueSession: nil,
            tmuxSession: "loop-legacy-child",
            createdAt: recentTimestamp(secondsAgo: 60),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        let store = MonitorStore(service: MultiTaskListService(active: [parent], recent: [parent, child]))
        await store.refresh()

        XCTAssertEqual(store.conversationTurns(for: parent).map(\.taskRef), [parent.taskRef])
        XCTAssertEqual(store.conversationTurns(for: child).map(\.taskRef), [child.taskRef])
    }

    @MainActor
    func testSameHostAndTmuxSessionMergesIntoOneThread() async throws {
        let turn1 = try makeThreadTask(
            ref: "tsk_shared_tmux_1",
            execution: "exec_shared_1",
            state: "COMPLETED",
            parentTaskId: nil,
            continueSession: false,
            tmuxSession: "loop-shared-session",
            createdAt: recentTimestamp(secondsAgo: 180),
            observedAt: recentTimestamp(secondsAgo: 5)
        )
        let turn2 = try makeThreadTask(
            ref: "tsk_shared_tmux_2",
            execution: "exec_shared_2",
            state: "CODEX_RUNNING",
            parentTaskId: nil,
            continueSession: false,
            tmuxSession: "loop-shared-session",
            createdAt: recentTimestamp(secondsAgo: 30),
            observedAt: recentTimestamp(secondsAgo: 2)
        )
        let store = MonitorStore(service: MultiTaskListService(active: [turn2], recent: [turn1, turn2]))
        await store.refresh()

        XCTAssertEqual(store.conversationTurns(for: turn1).map(\.taskRef), [turn1.taskRef, turn2.taskRef])
        XCTAssertEqual(store.conversationTurns(for: turn2).map(\.taskRef), [turn1.taskRef, turn2.taskRef])
    }
}

private actor MultiTaskListService: ObserverServing {
    let activeRows: [ObservedTask]
    let recentRows: [ObservedTask]

    init(active: [ObservedTask], recent: [ObservedTask]) {
        activeRows = active
        recentRows = recent
    }

    func health() async throws -> ObserverHealth { try example("health", as: ObserverHealth.self) }

    func tasks(active: Bool, offset: Int) async throws -> TaskPage {
        let items = active ? activeRows : recentRows
        let observed = items.first?.timestamps.observedAt ?? "2026-12-21T00:00:00Z"
        return TaskPage(schemaVersion: "1", observedAt: observed, items: items, nextOffset: nil, hasMore: false)
    }

    func task(_ ref: String) async throws -> ObservedTask {
        if let found = (activeRows + recentRows).first(where: { $0.taskRef == ref }) {
            return found
        }
        return try example("pass_detail", as: ObservedTask.self)
    }

    func events(_ ref: String, after: String?) async throws -> EventPage {
        if let found = (activeRows + recentRows).first(where: { $0.taskRef == ref }) {
            return found.recentEvents
        }
        return try example("events", as: EventPage.self)
    }
}

private actor SnapshotService: ObserverServing {
    let row: ObservedTask
    let detail: ObservedTask
    init(row: ObservedTask, detail: ObservedTask) { self.row = row; self.detail = detail }
    func health() async throws -> ObserverHealth { try example("health", as: ObserverHealth.self) }
    func tasks(active: Bool, offset: Int) async throws -> TaskPage {
        TaskPage(schemaVersion: "1", observedAt: row.timestamps.observedAt,
                 items: active ? [row] : [], nextOffset: nil, hasMore: false)
    }
    func task(_ ref: String) async throws -> ObservedTask { detail }
    func events(_ ref: String, after: String?) async throws -> EventPage { detail.recentEvents }
}

private actor OverlappingPagesService: ObserverServing {
    let activeRow: ObservedTask
    let recentRow: ObservedTask

    init(active: ObservedTask, recent: ObservedTask) {
        activeRow = active
        recentRow = recent
    }

    func health() async throws -> ObserverHealth { try example("health", as: ObserverHealth.self) }

    func tasks(active: Bool, offset: Int) async throws -> TaskPage {
        TaskPage(schemaVersion: "1", observedAt: active ? activeRow.timestamps.observedAt : recentRow.timestamps.observedAt,
                 items: [active ? activeRow : recentRow], nextOffset: nil, hasMore: false)
    }

    func task(_ ref: String) async throws -> ObservedTask { activeRow }
    func events(_ ref: String, after: String?) async throws -> EventPage { activeRow.recentEvents }
}
