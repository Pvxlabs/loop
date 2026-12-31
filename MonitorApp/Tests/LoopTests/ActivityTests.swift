import XCTest
import Combine
import MarkdownUI
import AppKit
import SwiftUI
@testable import Loop

private func message(_ id: String, _ order: Int64, _ revision: Int64, _ text: String,
                     kind: String = "feedback") -> ActivityMessage {
    ActivityMessage(id: id, ordinal: order, revision: revision, timestampMs: order * 1000,
                    kind: kind, text: text, truncated: false)
}

private func page(_ messages: [ActivityMessage], execution: String = "exec_test",
                  cursor: String = "next", older: String? = nil) -> ActivityPage {
    ActivityPage(schemaVersion: "1", taskRef: "task_test", executionRef: execution,
                 observedAt: "2026-10-02T04:00:00Z", source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE",
                 reason: nil, items: messages, nextCursor: cursor, olderCursor: older, hasMore: older != nil)
}

@MainActor
final class ActivityTests: XCTestCase {
    func testMultilineCodeBlockGrowsToDisplayEveryLine() {
        func height(_ lines: Int) -> CGFloat {
            let text = "```text\n" + (1...lines).map { "Line \($0): evidence" }.joined(separator: "\n") + "\n```"
            let host = NSHostingView(rootView: ActivityMarkdownView(
                text: text, prepared: MarkdownContent(text)).frame(width: 400))
            return host.fittingSize.height
        }
        XCTAssertGreaterThan(height(20) - height(2), 200,
            "Code must grow vertically instead of truncating inside the horizontal scroll view")
    }

    func testToolResultAndErrorCollapseToAOneLineSummary() throws {
        let result = try XCTUnwrap(ToolOutputSummary.parse(
            "**Tool result**\n\n> first line\n> second line"))
        XCTAssertEqual(result.kind, .result)
        XCTAssertEqual(result.preview, "first line")
        XCTAssertEqual(result.lineCount, 2)
        XCTAssertFalse(result.kind.isError)

        let error = try XCTUnwrap(ToolOutputSummary.parse("**Tool error**\n\n> permission denied"))
        XCTAssertEqual(error.kind, .error)
        XCTAssertTrue(error.kind.isError)
        XCTAssertEqual(error.preview, "permission denied")
    }

    func testThinkingAlwaysCollapsesToASingleLineSummary() throws {
        let thinking = try XCTUnwrap(ToolOutputSummary.parse(
            "**Thinking**\n\nreasoning stays visible\nsecond line"))
        XCTAssertEqual(thinking.kind, .thinking)
        XCTAssertEqual(thinking.title, "Thinking")
        XCTAssertEqual(thinking.preview, "reasoning stays visible")
        XCTAssertFalse(thinking.kind.prefersMonospacedBody)
        XCTAssertNil(ToolOutputSummary.parse("Assistant response\nwith several lines\nand detail"))
    }

    func testSmallToolCallsStayExpandedButLargeParametersCollapse() throws {
        XCTAssertNil(ToolOutputSummary.parse("**Tool · Read**\n\n> {\"file_path\":\"/tmp/x\"}"))

        let manyLines = "**Tool · Write**\n\n" +
            (0..<7).map { "line \($0)" }.joined(separator: "\n")
        let byLines = try XCTUnwrap(ToolOutputSummary.parse(manyLines))
        XCTAssertEqual(byLines.kind, .toolCall)
        XCTAssertEqual(byLines.title, "Tool · Write")
        XCTAssertTrue(byLines.kind.prefersMonospacedBody)

        let longParameter = "**Tool · Bash**\n\n" + String(repeating: "x", count: 301)
        XCTAssertEqual(ToolOutputSummary.parse(longParameter)?.kind, .toolCall)
    }

    func testOversizedAssistantBodyCollapsesBeforeMarkdownPreparation() throws {
        let text = String(repeating: "detailed evidence line\n", count: 300)
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(message("long", 1, 1, text)))
        XCTAssertEqual(decoded.toolOutput?.kind, .longText)
        XCTAssertNil(decoded.formattedText,
            "A >4000 byte body must not be parsed into a MarkdownUI tree at decode time")
        XCTAssertLessThanOrEqual(decoded.toolOutput?.preview.count ?? 0,
                                 ActivityContentPolicy.previewCharacterLimit + 1)

        // A wide table is oversized even when the byte count is small.
        let table = "| " + (0..<11).map { "c\($0)" }.joined(separator: " | ") + " |\n" +
                    "| " + (0..<11).map { _ in "---" }.joined(separator: " | ") + " |"
        XCTAssertEqual(ToolOutputSummary.parse(table)?.kind, .longText)
        XCTAssertTrue(ActivityContentPolicy.requiresPreview(table))
    }

    func testOnlyLargeUnlabelledQuotedBlocksCollapse() {
        XCTAssertNil(ToolOutputSummary.parse("> one\n> two"))
        let large = (0..<9).map { "> line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(ToolOutputSummary.parse(large)?.kind, ToolOutputSummary.Kind.output)
        let longLine = "> " + String(repeating: "x", count: 500)
        XCTAssertEqual(ToolOutputSummary.parse(longLine)?.kind, ToolOutputSummary.Kind.output)
    }

    func testDecodedMessagePreparesTheToolSummaryWithoutChangingWireText() throws {
        let original = message("tool", 1, 1, "**Tool result**\n\n> body")
        let data = try JSONEncoder().encode(original)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(wire["toolOutput"])
        XCTAssertEqual(wire["text"] as? String, original.text)
        let decoded = try JSONDecoder().decode(ActivityMessage.self, from: data)
        XCTAssertEqual(decoded.text, original.text)
        XCTAssertEqual(decoded.toolOutput?.preview, "body")
    }

    func testCollapsedToolOutputDoesNotPrepareTheFullMarkdownBody() throws {
        // A collapsed card renders a one-line summary, so decode-time Markdown
        // preparation would parse up to 16 KB that the user never opens.
        let body = String(repeating: "output line with `code` and **bold**\n", count: 400)
        let original = message("large-tool", 1, 1, "**Tool result**\n\n" + body)
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(original))

        XCTAssertNotNil(decoded.toolOutput)
        XCTAssertNil(decoded.formattedText,
            "A collapsed tool return must not build its full Markdown tree before expansion")

        // Ordinary feedback keeps the eager preparation used by the transcript.
        let feedback = message("feedback", 2, 1, "**kept**")
        XCTAssertNotNil(feedback.formattedText)
        XCTAssertNil(feedback.toolOutput)
    }

    func testActivityPageAcceptsOptionalTmuxMetadata() throws {
        let json: [String: Any] = [
            "schema_version": "1", "task_ref": "task_test", "execution_ref": "exec_test",
            "observed_at": "2026-10-02T04:00:00Z", "source": "CODEX_NATIVE_HISTORY",
            "availability": "AVAILABLE", "reason": NSNull(), "items": [],
            "next_cursor": NSNull(), "older_cursor": NSNull(), "has_more": false,
            "execution_mode": "tmux", "tmux_session": "loop-demo"
        ]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(ActivityPage.self,
            from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(page.executionMode, "tmux")
        XCTAssertEqual(page.tmuxSession, "loop-demo")

        var legacy = json
        legacy.removeValue(forKey: "execution_mode")
        legacy.removeValue(forKey: "tmux_session")
        let old = try decoder.decode(ActivityPage.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.executionMode)
        XCTAssertNil(old.tmuxSession)
    }

    func testUnchangedBackgroundPollOnlyPublishesSyncTime() async throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: EmptyDeltaActivityService())
        try store.accept(page([message("a", 1, 1, "existing")]), initial: true)
        var transcriptUpdates = 0
        var syncUpdates = 0
        let transcript = store.objectWillChange.sink { transcriptUpdates += 1 }
        let sync = store.syncStatus.objectWillChange.sink { syncUpdates += 1 }
        await store.refresh()
        XCTAssertEqual(transcriptUpdates, 0, "An empty background delta must not invalidate the scroll tree")
        XCTAssertEqual(syncUpdates, 1, "The sync label must still refresh at the existing frequency")
        XCTAssertEqual(store.messages.first?.text, "existing")
        XCTAssertEqual(store.cursor, "delta")
        // Replayed messages must likewise leave the transcript unchanged.
        try store.accept(page([message("a", 1, 1, "existing")]))
        XCTAssertEqual(transcriptUpdates, 0)
        withExtendedLifetime((transcript, sync)) {}
    }

    func testDecodedMarkdownIsPreparedWithoutChangingWirePayload() throws {
        let original = message("a", 1, 1, "**Bold** and `code`\n下一行")
        let data = try JSONEncoder().encode(original)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(wire["formattedText"])
        XCTAssertEqual(wire["text"] as? String, original.text)
        let decoded = try JSONDecoder().decode(ActivityMessage.self, from: data)
        XCTAssertEqual(decoded, original)
        let prepared = try XCTUnwrap(decoded.formattedText)
        let html = prepared.renderHTML()
        XCTAssertTrue(html.contains("<strong>Bold</strong>"))
        XCTAssertTrue(html.contains("<code>code</code>"))
        XCTAssertTrue(prepared.renderPlainText().contains("下一行"))
    }

    func testFeedbackPreparesParagraphsTablesListsAndCodeBlocks() throws {
        let text = """
        ## 验证结果

        First paragraph with **bold** and `inline code`.

        Second paragraph with [details](https://example.com/details).

        | 处理 | 结果 |
        | --- | --- |
        | 主仓库 | 保留 |

        - 第一项
        - 第二项

        > Recorded evidence

        ---

        ```swift
        if ready {
            run()
        }
        ```
        """
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(message("formatted", 1, 1, text)))
        XCTAssertEqual(decoded.text, text, "Presentation must preserve the received feedback")
        let html = try XCTUnwrap(decoded.formattedText).renderHTML()
        for tag in ["<h2>", "<p>", "<table>", "<ul>", "<blockquote>", "<hr", "<pre>", "<code"] {
            XCTAssertTrue(html.contains(tag), "Missing structural Markdown: \(tag)")
        }
        XCTAssertTrue(html.contains("<a href=\"https://example.com/details\""))
        XCTAssertTrue(html.contains("    run()"), "Code indentation must survive preparation")
        // Compare the native table structure, which is what SwiftUI displays.
        // The library's HTML exporter does not initialize cmark cell spans.
        let table = try XCTUnwrap(message("table", 1, 1,
            "| 处理 | 结果 |\n| --- | --- |\n| 主仓库 | 保留 |").formattedText)
        let expected = MarkdownContent {
            TextTable([["主仓库", "保留"]]) {
                TextTableColumn(title: "处理") { $0[0] }
                TextTableColumn(title: "结果") { $0[1] }
            }
        }
        XCTAssertEqual(table, expected, "Table headings, rows and columns must remain distinct")
    }

    func testMergesRevisionsInCreationOrderAndIgnoresReplay() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("a", 1, 1, "first"), message("b", 2, 2, "second")]), initial: true)
        try store.accept(page([message("a", 1, 4, "updated"), message("c", 3, 3, "third")]))
        try store.accept(page([message("a", 1, 1, "old")]))
        XCTAssertEqual(store.messages.map(\.text), ["updated", "second", "third"])
        XCTAssertEqual(store.messages.map(\.id), ["a", "b", "c"])
    }

    func testOlderPageDoesNotAdvanceLiveCursorOrOverwriteNewerRevision() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("b", 2, 5, "updated")], cursor: "live5", older: "old2"), initial: true)
        try store.accept(page([message("a", 1, 1, "first"), message("b", 2, 2, "stale")],
                              cursor: "unrelated", older: nil), older: true)
        XCTAssertEqual(store.cursor, "live5")
        XCTAssertNil(store.olderCursor)
        XCTAssertEqual(store.messages.map(\.text), ["first", "updated"])
    }

    func testRejectsWrongExecutionWithoutContaminatingCurrentFeed() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("a", 1, 1, "visible")]))
        XCTAssertThrowsError(try store.accept(page([message("x", 2, 2, "wrong task")], execution: "exec_other")))
        XCTAssertEqual(store.messages.map(\.text), ["visible"])
    }

    func testLateResponseIsDiscardedWhenTabCloses() async {
        let service = DelayedActivityService()
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: service)
        let request = Task { await store.refresh() }
        while !(await service.waiting) { await Task.yield() }
        store.stop()
        await service.finish()
        await request.value
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertNil(store.cursor)
    }

    func testScrollObserverPublishesOnlyBottomStateTransitions() {
        var transition = ActivityScrollTransition()

        XCTAssertEqual(transition.update(false), false)
        XCTAssertNil(transition.update(false))
        XCTAssertNil(transition.update(false))
        XCTAssertEqual(transition.update(true), true)
        XCTAssertNil(transition.update(true))
        XCTAssertEqual(transition.update(false), false)
    }

    func testTerminalActivityRunStopsAfterResultTail() async throws {
        let service = TerminalActivityService()
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: service, terminal: true)

        await store.run()

        let requestCount = await service.requestCount
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(store.messages.map(\.kind), ["result"])
    }

    func testTerminalActivityRunStopsOnProviderErrorWithoutIndexingNotice() async throws {
        let errItem = ActivityMessage(
            id: "err-1", ordinal: 1, revision: 1, timestampMs: 1000,
            kind: "feedback", text: "Execution failed", truncated: false,
            role: "system", itemType: "error", eventKind: "provider.error",
            isError: true, ephemeral: false
        )
        let service = ScriptedActivityService(steps: [
            .success(page([errItem]))
        ])
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: service, terminal: true, sleep: { _ in })

        await store.run()

        XCTAssertEqual(store.messages.map(\.id), ["err-1"])
        XCTAssertNil(store.notice, "A terminal provider.error item must satisfy hasTerminalMessage without lingering indexing notice")
    }

    func testTerminalTailRecoversAfterErrorAndLateResult() async {
        let service = ScriptedActivityService(steps: [
            .success(page([message("feedback-1", 1, 1, "开始")])),
            .failure(.temporary),
            .success(page([message("feedback-2", 2, 1, "继续")])),
            .success(page([message("result", 3, 1, "最终报告", kind: "result")]))
        ])
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: service, terminal: true, sleep: { _ in })

        await store.run()

        XCTAssertEqual(store.messages.map(\.kind), ["feedback", "feedback", "result"])
        XCTAssertNil(store.notice)
    }

    func testLiveAppendsKeepABoundedVisibleWindow() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        let initial = (0..<50).map { message("m\($0)", Int64($0), 1, "x") }
        try store.accept(page(initial), initial: true)
        XCTAssertEqual(store.messages.count, 50)

        for batch in 1...14 {
            let start = 50 * batch
            let live = (start..<(start + 50)).map { message("m\($0)", Int64($0), 1, "x") }
            try store.accept(page(live))
        }

        XCTAssertEqual(store.messages.count, ActivityStore.liveWindowLimit)
        XCTAssertEqual(store.messages.first?.id, "m150",
            "Only the newest window stays in the render tree")
        XCTAssertEqual(store.messages.last?.id, "m749")
        XCTAssertTrue(store.canLoadEarlier, "Hidden retained live messages remain expandable locally")
    }

    func testRefreshOlderDrainsMultipleSmallPagesInOneClickAndClearsCursor() async {
        let service = ScriptedActivityService(steps: [
            .success(page((100..<140).map { message("m\($0)", Int64($0), 1, "tail") },
                          cursor: "c140", older: "b100")),
            .success(page((60..<100).map { message("m\($0)", Int64($0), 1, "mid") },
                          cursor: "c100", older: "b60")),
            .success(page((0..<60).map { message("m\($0)", Int64($0), 1, "head") },
                          cursor: "c60", older: nil)),
        ])
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: service)
        await store.refresh()
        XCTAssertEqual(store.messages.count, 40)
        XCTAssertTrue(store.canLoadEarlier)

        await store.refresh(older: true)
        XCTAssertEqual(store.messages.count, 140)
        XCTAssertEqual(store.messages.first?.id, "m0")
        XCTAssertEqual(store.messages.last?.id, "m139")
        XCTAssertNil(store.olderCursor)
        XCTAssertFalse(store.canLoadEarlier)
    }

    func testLoadingOlderExpandsTheWindowWithoutDroppingNewestFeedback() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page((0..<40).map { message("m\($0)", Int64($0), 1, "x") }),
                         initial: true)

        let older = (0..<40).map { message("o\($0)", Int64($0 - 40), 1, "older") }
        try store.accept(page(older, older: "before"), older: true)

        XCTAssertEqual(store.messages.count, 80)
        XCTAssertEqual(store.messages.first?.id, "o0")
        XCTAssertEqual(store.messages.last?.id, "m39")
    }

    func testDisplayBudgetKeepsResultTailReadable() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        let initial = (0..<1000).map { message("m\($0)", Int64($0), 1, "x") }
        try store.accept(page(initial), initial: true)
        try store.accept(page([message("result", 1001, 1, "最终报告", kind: "result")]))

        XCTAssertTrue(store.reachedLimit)
        XCTAssertEqual(store.messages.map(\.kind), ["result"])
        XCTAssertNotNil(store.notice)
    }

    func testTaskPlanParserHandlesStructuredAndTruncatedLegacyPlans() throws {
        let markdownPlan = """
        **Plan** · 1/6 steps
        - [x] 核查治理规范、磁盘容量与冷盘I/O状态
        - [/] 清点XPL与BTC可用日期与7路流结构
        - [ ] 展开XPL与BTC数据至/hot并转Parquet
        - [ ] 执行7路对齐与双时钟微观物理审计
        - [ ] 测算0.8ms反事实先导与逆向markout
        - [ ] 输出Phase 1验收报告并等待拍板
        """
        let plan = try XCTUnwrap(TaskPlanParser.parse(markdownPlan))
        XCTAssertFalse(plan.isPartial)
        XCTAssertEqual(plan.completedCount, 1)
        XCTAssertEqual(plan.totalCount, 6)
        XCTAssertEqual(plan.progressFractionText, "1/6 steps")
        XCTAssertEqual(plan.activeStep?.title, "清点XPL与BTC可用日期与7路流结构")

        let truncatedJSON = """
        **Tool · update_steps**

        > {"steps":[{"status":"completed","title":"前置安全与仓库状态检查"},{"status":"in_progress","title":"安全合入 perf 分支到 main"},{"status":"pending","title":"构建并原子切换…
        """
        let partial = try XCTUnwrap(TaskPlanParser.parse(truncatedJSON))
        XCTAssertTrue(partial.isPartial)
        XCTAssertEqual(partial.steps.count, 2)
        XCTAssertEqual(partial.completedCount, 1)
        XCTAssertEqual(partial.progressFractionText, "1/2+ steps")
        XCTAssertEqual(partial.activeStep?.title, "安全合入 perf 分支到 main")
    }

    func testExecutionFeedCoalescesActionsAndFoldsMiddleSteps() throws {
        let items: [ActivityMessage] = [
            ActivityMessage(id: "t0", ordinal: 1, revision: 1, timestampMs: 100_000, kind: "feedback",
                            text: "**Thinking**\n\nDisk metrics confirm abundant capacity.", truncated: false),
            ActivityMessage(id: "r1", ordinal: 2, revision: 1, timestampMs: 119_800, kind: "feedback",
                            text: "**Read** `AGENTS.md`", truncated: false),
            ActivityMessage(id: "c1", ordinal: 3, revision: 1, timestampMs: 121_000, kind: "feedback",
                            text: "**Ran** df -hT / /work /hot", truncated: false),
            ActivityMessage(id: "c2", ordinal: 4, revision: 1, timestampMs: 122_000, kind: "feedback",
                            text: "**Ran** which orion-mkt-recorder", truncated: false),
            ActivityMessage(id: "r2", ordinal: 5, revision: 1, timestampMs: 123_000, kind: "feedback",
                            text: "**Read** `README.md`", truncated: false),
            ActivityMessage(id: "c3", ordinal: 6, revision: 1, timestampMs: 124_000, kind: "feedback",
                            text: "**Ran** ls -la /hot", truncated: false),
            ActivityMessage(id: "e1", ordinal: 7, revision: 1, timestampMs: 125_000, kind: "feedback",
                            text: "**Edited** `src/lib.rs` · +3/-1 lines", truncated: false),
            ActivityMessage(id: "r3", ordinal: 8, revision: 1, timestampMs: 126_000, kind: "feedback",
                            text: "**Read** `src/dataset.rs`", truncated: false),
            ActivityMessage(id: "c4", ordinal: 9, revision: 1, timestampMs: 127_000, kind: "feedback",
                            text: "**Ran** grep -n fn stage /work/dev/orion-mkt-recorder/src/dataset.rs", truncated: false),
            ActivityMessage(id: "p1", ordinal: 10, revision: 1, timestampMs: 127_500, kind: "feedback",
                            text: "**Plan** · 1/3 steps\n- [x] Step 1\n- [/] Step 2\n- [ ] Step 3", truncated: false)
        ]

        let snapshot = ChatTranscriptBuilder.build(from: items, knownUserPrompt: "审计并展开数据")
        XCTAssertEqual(snapshot.latestPlan?.progressFractionText, "1/3 steps")
        guard let groupEntry = snapshot.entries.last,
              case .executionGroup(let group) = groupEntry else {
            return XCTFail("Expected execution group")
        }

        let rows = group.feedRows
        XCTAssertEqual(rows.count, 8)
        if case .thought(_, let dur, let summary) = rows[0] {
            XCTAssertEqual(dur, "19.8s")
            XCTAssertEqual(summary, "Disk metrics confirm abundant capacity.")
        } else {
            XCTFail("Expected leading thought row")
        }
        if case .action(_, .explore, let verb, let count, let detail, _) = rows[1] {
            XCTAssertEqual(verb, "Explored")
            XCTAssertEqual(count, "1 file")
            XCTAssertEqual(detail, "AGENTS.md")
        } else {
            XCTFail("Expected Explored 1 file row")
        }
        if case .action(_, .command, let verb, let count, let detail, _) = rows[2] {
            XCTAssertEqual(verb, "Ran")
            XCTAssertEqual(count, "2 commands")
            XCTAssertTrue(detail?.contains("df -hT") == true)
        } else {
            XCTFail("Expected coalesced Ran 2 commands row")
        }

        let folded = group.foldedFeed
        XCTAssertEqual(folded.headRows.count, 3)
        XCTAssertEqual(folded.tailRows.count, 2)
        XCTAssertEqual(folded.hiddenSummary, "… 3 more actions (1 read, 1 command, 1 edit) …")
    }

    func testSubsequentAssistantProseEvictsPrecedingRanAndThoughtSteps() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([
            ActivityMessage(id: "p0", ordinal: 1, revision: 1, timestampMs: 100_000, kind: "user",
                            text: "运行回测并汇报", truncated: false),
            ActivityMessage(id: "a1", ordinal: 2, revision: 1, timestampMs: 101_000, kind: "feedback",
                            text: "预处理完成。先验证无缓存路径与基线一致。", truncated: false),
            ActivityMessage(id: "t1", ordinal: 3, revision: 1, timestampMs: 102_000, kind: "feedback",
                            text: "**Thinking**\n\n53.35s vs baseline 93s.", truncated: false),
            ActivityMessage(id: "c1", ordinal: 4, revision: 1, timestampMs: 103_000, kind: "feedback",
                            text: "**Ran** hft-replay --no-cache", truncated: false),
        ]), initial: true)

        let liveSnap = ChatTranscriptBuilder.build(from: store.messages, knownUserPrompt: "运行回测并汇报", isTerminal: false)
        XCTAssertTrue(liveSnap.entries.contains { if case .executionGroup = $0 { return true }; return false })

        try store.accept(page([
            ActivityMessage(id: "a2", ordinal: 5, revision: 1, timestampMs: 110_000, kind: "feedback",
                            text: "无缓存路径逐字段 BIT-IDENTICAL。以下是最终结论。", truncated: false),
        ]))
        XCTAssertEqual(store.messages.map(\.id), ["p0", "a1", "a2"])
        let afterProseSnap = ChatTranscriptBuilder.build(from: store.messages, knownUserPrompt: "运行回测并汇报", isTerminal: false)
        XCTAssertFalse(afterProseSnap.entries.contains { if case .executionGroup = $0 { return true }; return false })
    }

    func testSharedMemoryInlineUserTaskMentionNeverLeaksOrDuplicatesAsAssistant() {
        let corruptedLegacyEcho = """
        [Loop Shared Memory — cross-host decisions & research]
        - [2026-12-10 · p620 · loop/decisions] distill_task_completion: strip '[Loop Shared Memory][User Task]' prefix, set max_tokens=1536

        [Loop Runtime Capabilities]
        - Unified spine

        [User Task]
        Loop「彻底清除 process.title 改写导致的 MCP 幽灵取消卡片」

        ## 目标
        修复幽灵卡
        """
        let known = """
        Loop「彻底清除 process.title 改写导致的 MCP 幽灵取消卡片」

        ## 目标
        修复幽灵卡
        """
        let items: [ActivityMessage] = [
            ActivityMessage(id: "u1", ordinal: 1, revision: 1, timestampMs: 100_000, kind: "feedback",
                            text: corruptedLegacyEcho, truncated: false),
            ActivityMessage(id: "r1", ordinal: 2, revision: 1, timestampMs: 120_000, kind: "result",
                            text: "已完成修复并提交推送。", truncated: false),
        ]
        let snap = ChatTranscriptBuilder.build(from: items, knownUserPrompt: known, isTerminal: true)
        let userEntries = snap.entries.compactMap { entry -> String? in
            if case .user(_, let t, _) = entry { return t }
            return nil
        }
        let assistantEntries = snap.entries.compactMap { entry -> String? in
            if case .assistant(_, let t, _, _, _, _) = entry { return t }
            return nil
        }
        XCTAssertEqual(userEntries.count, 1)
        XCTAssertEqual(assistantEntries, ["已完成修复并提交推送。"])
    }

    func testSnapshotCacheDoesNotLeakAfterServiceDeallocation() async throws {
        var service: ScriptedActivityService? = ScriptedActivityService(steps: [
            .success(page([message("cached-msg", 1, 1, "cached")], execution: "exec_cache_leak"))
        ])
        do {
            let store = ActivityStore(
                taskRef: "task_test",
                executionRef: "exec_cache_leak",
                service: service
            )
            await store.refresh()
            XCTAssertEqual(store.messages.map(\.id), ["cached-msg"])
            XCTAssertEqual(
                ActivityStore.cachedMessages(
                    taskRef: "task_test",
                    executionRef: "exec_cache_leak",
                    service: service
                ).map(\.id),
                ["cached-msg"]
            )
        }
        // Release the first service and verify a new service instance never inherits stale cache
        // even if malloc reuses the freed address.
        service = nil
        let replacement = ScriptedActivityService(steps: [
            .success(page([message("fresh-msg", 1, 1, "fresh")], execution: "exec_cache_leak"))
        ])
        XCTAssertEqual(
            ActivityStore.cachedMessages(
                taskRef: "task_test",
                executionRef: "exec_cache_leak",
                service: replacement
            ),
            []
        )
        let freshStore = ActivityStore(
            taskRef: "task_test",
            executionRef: "exec_cache_leak",
            service: replacement
        )
        XCTAssertTrue(freshStore.messages.isEmpty)
        await freshStore.refresh()
        XCTAssertEqual(freshStore.messages.map(\.id), ["fresh-msg"])
    }
}

private struct EmptyDeltaActivityService: ActivityServing {
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        page([], cursor: "delta")
    }
}

private actor DelayedActivityService: ActivityServing {
    private var continuation: CheckedContinuation<ActivityPage, Never>?
    var waiting: Bool { continuation != nil }
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() {
        continuation?.resume(returning: page([message("a", 1, 1, "late")]))
        continuation = nil
    }
}

private actor TerminalActivityService: ActivityServing {
    private(set) var requestCount = 0

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        requestCount += 1
        return page([message("result", 1, 1, "最终报告", kind: "result")])
    }
}

enum ScriptedActivityError: Error { case temporary }

private actor ScriptedActivityService: ActivityServing {
    enum Step {
        case success(ActivityPage)
        case failure(ScriptedActivityError)
    }

    private var steps: [Step]

    init(steps: [Step]) { self.steps = steps }

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        guard !steps.isEmpty else { return page([]) }
        switch steps.removeFirst() {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }
}


final class StructuredActivityContractTests: XCTestCase {
    func testDecodesStructuredContractFieldsAndProtectsAssistantProseAndTables() throws {
        let json = #"""
        {
          "id": "evt_42",
          "ordinal": 42,
          "revision": 42,
          "timestamp_ms": 1765350000000,
          "kind": "feedback",
          "text": "Thinking about the benchmark:\n\n| Metric | Value |\n|---|---|\n| Latency | 12ms |",
          "truncated": false,
          "role": "assistant",
          "item_type": "message",
          "event_kind": "provider.assistant.message",
          "is_error": false,
          "ephemeral": false
        }
        """#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let msg = try decoder.decode(ActivityMessage.self, from: Data(json.utf8))
        XCTAssertEqual(msg.role, "assistant")
        XCTAssertEqual(msg.itemType, "message")
        XCTAssertEqual(msg.eventKind, "provider.assistant.message")
        XCTAssertEqual(msg.isError, false)
        XCTAssertEqual(msg.ephemeral, false)
        // Explicit assistant prose must never be hijacked into a collapsed thinking/tool card.
        XCTAssertNil(msg.toolOutput)
        XCTAssertTrue(ChatTranscriptBuilder.isAssistantProseMessage(msg))
        XCTAssertFalse(ChatTranscriptBuilder.isEphemeralExecutionMessage(msg, includePlan: true))

        let transcript = ChatTranscriptBuilder.build(from: [msg])
        XCTAssertEqual(transcript.entries.count, 1)
        if case .assistant(_, let text, _, _, _, _) = transcript.entries[0] {
            XCTAssertTrue(text.contains("| Metric | Value |"))
            XCTAssertTrue(text.hasPrefix("Thinking about the benchmark:"))
        } else {
            XCTFail("Expected assistant entry, got \(transcript.entries[0])")
        }
    }

    func testStructuredErrorsAreNeverEvictedWhileReasoningAndToolCallsAreEphemeral() {
        let thinking = ActivityMessage(
            id: "e1", ordinal: 1, revision: 1, timestampMs: 1000,
            kind: "feedback", text: "**Thinking**\n\nChecking...", truncated: false,
            role: "assistant", itemType: "reasoning", eventKind: "provider.assistant.thinking",
            isError: false, ephemeral: true
        )
        let toolCall = ActivityMessage(
            id: "e2", ordinal: 2, revision: 2, timestampMs: 2000,
            kind: "feedback", text: "**Read** `foo.rs`", truncated: false,
            role: "assistant", itemType: "tool_call", eventKind: "provider.assistant.tool_use",
            toolName: "Read", toolUseId: "call_1", isError: false, ephemeral: true
        )
        let toolErr = ActivityMessage(
            id: "e3", ordinal: 3, revision: 3, timestampMs: 3000,
            kind: "feedback", text: "**Tool error**\n\nPermission denied", truncated: false,
            role: "assistant", itemType: "tool_result", eventKind: "provider.user.tool_result",
            toolName: "Bash", toolUseId: "call_2", isError: true, ephemeral: false
        )
        XCTAssertTrue(ChatTranscriptBuilder.isEphemeralExecutionMessage(thinking, includePlan: false))
        XCTAssertTrue(ChatTranscriptBuilder.isEphemeralExecutionMessage(toolCall, includePlan: false))
        XCTAssertFalse(ChatTranscriptBuilder.isEphemeralExecutionMessage(toolErr, includePlan: true))
    }

    func testEmptyExitOneProbesDoNotSpamRedErrorRowsWhileRealErrorsSurfaceCleanly() {
        let messages: [ActivityMessage] = [
            ActivityMessage(
                id: "m1", ordinal: 1, revision: 1, timestampMs: 1000,
                kind: "feedback", text: "**Ran** rg -n \"needle\" kernel/src", truncated: false,
                role: "assistant", itemType: "tool_call", eventKind: "provider.assistant.tool_use",
                toolName: "bash", toolUseId: "c1", isError: false, ephemeral: true
            ),
            // Legacy/cached Pi empty `exit 1` (`isError: true` on wire) must not emit `.error` or break `Ran` coalescing.
            ActivityMessage(
                id: "m2", ordinal: 2, revision: 2, timestampMs: 1500,
                kind: "feedback", text: "**Tool error**\n\n> Command exited with code 1", truncated: false,
                role: "assistant", itemType: "tool_result", eventKind: "provider.user.tool_result",
                toolName: "bash", toolUseId: "c1", isError: true, ephemeral: false
            ),
            ActivityMessage(
                id: "m3", ordinal: 3, revision: 3, timestampMs: 2000,
                kind: "feedback", text: "**Ran** git diff --quiet", truncated: false,
                role: "assistant", itemType: "tool_call", eventKind: "provider.assistant.tool_use",
                toolName: "run_command", toolUseId: "c2", isError: false, ephemeral: true
            ),
            // Legacy Agy empty `exit 1` (`No output from the command.`) must also be treated as benign probe completion.
            ActivityMessage(
                id: "m4", ordinal: 4, revision: 4, timestampMs: 2500,
                kind: "feedback", text: "**Tool error** · exit 1\n\n> Command exited with code 1. (No output from the command.)", truncated: false,
                role: "assistant", itemType: "tool_result", eventKind: "provider.user.tool_result",
                toolName: "run_command", toolUseId: "c2", isError: true, ephemeral: false
            ),
            // Synthetic `<SYSTEM_MESSAGE>` status noise must never render as an error row.
            ActivityMessage(
                id: "m5", ordinal: 5, revision: 5, timestampMs: 2800,
                kind: "feedback", text: "<SYSTEM_MESSAGE>Command exited with code 1</SYSTEM_MESSAGE>", truncated: false,
                role: "system", itemType: "status", eventKind: "provider.system.event",
                isError: true, ephemeral: false
            ),
        ]

        XCTAssertTrue(ChatTranscriptBuilder.isEphemeralExecutionMessage(messages[1], includePlan: false))
        XCTAssertTrue(ChatTranscriptBuilder.isEphemeralExecutionMessage(messages[3], includePlan: false))
        XCTAssertTrue(ChatTranscriptBuilder.isEphemeralExecutionMessage(messages[4], includePlan: false))

        let probeSnapshot = ChatTranscriptBuilder.build(from: messages, knownUserPrompt: "排查调用链", isTerminal: false)
        let groups = probeSnapshot.entries.compactMap { entry -> ExecutionActivityGroup? in
            if case .executionGroup(let g) = entry { return g }
            return nil
        }
        XCTAssertEqual(groups.count, 1)
        let group = groups[0]
        XCTAssertEqual(group.errorCount, 0, "Empty exit 1 probes must not increment errorCount")
        XCTAssertEqual(group.feedRows.count, 1, "Consecutive probe commands must stay coalesced as a single Ran row")
        if case .action(_, let category, let verb, let countLabel, _, let rawCount) = group.feedRows[0] {
            XCTAssertEqual(category, .command)
            XCTAssertEqual(verb, "Ran")
            XCTAssertEqual(countLabel, "2 commands")
            XCTAssertEqual(rawCount, 2)
        } else {
            XCTFail("Expected coalesced command action row")
        }

        // Real errors (`exit 1` with compiler diagnostic + empty `exit 2`) must still surface and coalesce cleanly.
        let realErrorMessages: [ActivityMessage] = [
            ActivityMessage(
                id: "e1", ordinal: 10, revision: 10, timestampMs: 3000,
                kind: "feedback", text: "**Tool error** · exit 1\n\n> Compiling loop-decision-kernel v0.1.0\n> error[E0308]: mismatched types", truncated: false,
                role: "assistant", itemType: "tool_result", eventKind: "provider.user.tool_result",
                toolName: "bash", toolUseId: "c3", isError: true, ephemeral: false
            ),
            ActivityMessage(
                id: "e2", ordinal: 11, revision: 11, timestampMs: 3500,
                kind: "feedback", text: "**Tool error** · exit 2", truncated: false,
                role: "assistant", itemType: "tool_result", eventKind: "provider.user.tool_result",
                toolName: "bash", toolUseId: "c4", isError: true, ephemeral: false
            ),
        ]
        XCTAssertFalse(ChatTranscriptBuilder.isEphemeralExecutionMessage(realErrorMessages[0], includePlan: false))
        XCTAssertFalse(ChatTranscriptBuilder.isEphemeralExecutionMessage(realErrorMessages[1], includePlan: false))

        let errSnapshot = ChatTranscriptBuilder.build(from: realErrorMessages, knownUserPrompt: "编译检查", isTerminal: false)
        let errGroup = errSnapshot.entries.compactMap { entry -> ExecutionActivityGroup? in
            if case .executionGroup(let g) = entry { return g }
            return nil
        }.first
        XCTAssertEqual(errGroup?.errorCount, 2)
        XCTAssertEqual(errGroup?.feedRows.count, 1)
        if let row = errGroup?.feedRows.first,
           case .action(_, let category, let verb, _, let detail, let rawCount) = row {
            XCTAssertEqual(category, .error)
            XCTAssertEqual(verb, "2 errors")
            XCTAssertEqual(rawCount, 2)
            XCTAssertTrue(detail?.contains("error[E0308]: mismatched types") == true, "got detail: \(String(describing: detail))")
            XCTAssertTrue(detail?.contains("bash · exit 2") == true, "got detail: \(String(describing: detail))")
        } else {
            XCTFail("Expected coalesced error row")
        }
    }
}

final class ActivityStreamTests: XCTestCase {
    private actor MockStreamingActivityService: ActivityServing {
        var pollCalls = 0
        var streamCursors: [String?] = []
        let failStream: Bool

        init(failStream: Bool = false) {
            self.failStream = failStream
        }

        func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
            pollCalls += 1
            if pollCalls == 1 {
                return ActivityPage(
                    schemaVersion: "1", taskRef: ref, executionRef: execution, observedAt: "2026-12-10T00:00:00Z",
                    source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE", reason: nil,
                    items: [
                        ActivityMessage(id: "m1", ordinal: 1, revision: 1, timestampMs: 1000,
                                        kind: "feedback", text: "Initial prose", truncated: false)
                    ],
                    nextCursor: "cur_1", olderCursor: nil, hasMore: false
                )
            }
            return ActivityPage(
                schemaVersion: "1", taskRef: ref, executionRef: execution, observedAt: "2026-12-10T00:00:00Z",
                source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE", reason: nil,
                items: [
                    ActivityMessage(id: "m_poll", ordinal: 2, revision: 2, timestampMs: 2000,
                                    kind: "result", text: "Polled fallback result", truncated: false)
                ],
                nextCursor: "cur_poll", olderCursor: nil, hasMore: false
            )
        }

        func activityStream(_ ref: String, execution: String, after: String?) async -> AsyncThrowingStream<ActivityPage, Error>? {
            streamCursors.append(after)
            let attempt = streamCursors.count
            let shouldFail = failStream
            return AsyncThrowingStream { continuation in
                if shouldFail {
                    continuation.finish(throwing: MonitorError.server(503))
                    return
                }
                if attempt == 1 {
                    continuation.yield(ActivityPage(
                        schemaVersion: "1", taskRef: ref, executionRef: execution, observedAt: "2026-12-10T00:00:00Z",
                        source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE", reason: nil,
                        items: [
                            ActivityMessage(id: "m2", ordinal: 2, revision: 2, timestampMs: 2000,
                                            kind: "feedback", text: "Streamed chunk 1", truncated: false)
                        ],
                        nextCursor: "cur_2", olderCursor: nil, hasMore: false
                    ))
                    continuation.finish()
                } else {
                    continuation.yield(ActivityPage(
                        schemaVersion: "1", taskRef: ref, executionRef: execution, observedAt: "2026-12-10T00:00:00Z",
                        source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE", reason: nil,
                        items: [
                            ActivityMessage(id: "m3", ordinal: 3, revision: 3, timestampMs: 3000,
                                            kind: "feedback", text: "Streamed final result", truncated: false)
                        ],
                        nextCursor: "cur_3", olderCursor: nil, hasMore: false
                    ))
                    continuation.finish()
                }
            }
        }
    }

    @MainActor
    func testRunConsumesSSEStreamAndReconnectsWithCursor() async {
        let mock = MockStreamingActivityService(failStream: false)
        let store = ActivityStore(
            taskRef: "tsk_sse_1",
            executionRef: "exe_sse_1",
            service: mock,
            terminal: false,
            sleep: { _ in }
        )
        let runner = Task { await store.run() }
        for _ in 0..<40 {
            if store.messages.contains(where: { $0.id == "m3" }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        store.stop()
        runner.cancel()
        await runner.value

        let cursors = await mock.streamCursors
        let polls = await mock.pollCalls
        XCTAssertEqual(polls, 1, "Initial refresh should run once, then SSE takes over")
        XCTAssertGreaterThanOrEqual(cursors.count, 2)
        XCTAssertEqual(cursors[0], "cur_1")
        XCTAssertEqual(cursors[1], "cur_2")
        XCTAssertTrue(store.messages.contains(where: { $0.text == "Streamed chunk 1" }))
        XCTAssertTrue(store.messages.contains(where: { $0.text == "Streamed final result" }))
    }

    @MainActor
    func testRunFallsBackToPollingWhenSSEThrows() async {
        let mock = MockStreamingActivityService(failStream: true)
        let store = ActivityStore(
            taskRef: "tsk_sse_2",
            executionRef: "exe_sse_2",
            service: mock,
            terminal: false,
            sleep: { _ in }
        )
        let runner = Task { await store.run() }
        for _ in 0..<40 {
            if store.messages.contains(where: { $0.id == "m_poll" }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        store.stop()
        runner.cancel()
        await runner.value

        let polls = await mock.pollCalls
        XCTAssertGreaterThanOrEqual(polls, 2, "SSE error must trigger silent fallback to HTTP polling")
        XCTAssertTrue(store.messages.contains(where: { $0.text == "Polled fallback result" }))
        XCTAssertNil(store.notice, "Silent SSE fallback should not show an error notice when polling succeeds")
    }

    @MainActor
    func testActivityStorePinsLatestPlanPastLiveWindowForRunningTask() throws {
        let store = ActivityStore(taskRef: "task_plan", executionRef: "exec_plan", service: nil, terminal: false)
        var items: [ActivityMessage] = [
            ActivityMessage(
                id: "plan_1",
                ordinal: 1,
                revision: 1,
                timestampMs: 1_700_000_000_000,
                kind: "tool_use",
                text: "**Plan** · 0/2 steps\n- [/] Inspect codebase\n- [ ] Run tests",
                truncated: false,
                role: "assistant",
                itemType: "tool_call",
                eventKind: "provider.assistant.tool_use",
                ephemeral: true
            )
        ]
        for idx in 2...(ActivityStore.liveWindowLimit + 20) {
            items.append(
                ActivityMessage(
                    id: "msg_\(idx)",
                    ordinal: Int64(idx),
                    revision: 1,
                    timestampMs: 1_700_000_000_000 + Int64(idx),
                    kind: "message",
                    text: "Intermediate update \(idx)",
                    truncated: false,
                    role: "assistant",
                    itemType: "message",
                    eventKind: "provider.assistant.message",
                    ephemeral: false
                )
            )
        }
        let page = ActivityPage(
            schemaVersion: "1",
            taskRef: "task_plan",
            executionRef: "exec_plan",
            observedAt: "2026-12-22T00:00:02Z",
            source: "CODEX_NATIVE_HISTORY",
            availability: "AVAILABLE",
            reason: nil,
            items: items,
            nextCursor: "c_next",
            olderCursor: nil,
            hasMore: false
        )
        try store.accept(page, older: false, initial: true)

        XCTAssertEqual(store.messages.count, ActivityStore.liveWindowLimit)
        XCTAssertEqual(store.messages.first?.id, "plan_1")
        let transcript = ChatTranscriptBuilder.build(from: store.messages)
        XCTAssertEqual(transcript.latestPlan?.totalCount, 2)
        XCTAssertEqual(transcript.latestPlan?.activeStep?.title, "Inspect codebase")

        store.updateTerminal(true)
        let terminalTranscript = ChatTranscriptBuilder.build(from: store.messages)
        XCTAssertNil(terminalTranscript.latestPlan)
    }

    func testBenignPosixDiffExitOneIsDemotedFromRedErrorWhilePanicsStayErrors() {
        let diffText = """
        **Tool error** · exit 1

        > --- a/vendor-shadow/pulse-core/src/lib.rs
        > +++ b/crates/hft-backtest/src/lib.rs
        > @@ -10,2 +10,3 @@
        >  pub fn stream_exists() -> bool {
        > -    false
        > +    // error: handled gracefully inside diff hunk
        > +    true
        """
        XCTAssertTrue(ToolOutputSummary.isBenignProbeExitOne(text: diffText, toolName: "run_command"))
        let msg = ActivityMessage(
            id: "evt_diff",
            ordinal: 1,
            revision: 1,
            timestampMs: 1_700_000_000_000,
            kind: "feedback",
            text: diffText,
            truncated: false,
            role: "assistant",
            itemType: "tool_result",
            eventKind: "provider.user.tool_result",
            toolName: "run_command",
            isError: true,
            ephemeral: false
        )
        XCTAssertFalse(msg.isEffectiveError)
        let summary = ToolOutputSummary.parse(diffText)
        XCTAssertEqual(summary?.kind, .result)

        let panicWithDiff = """
        **Tool error** · exit 1

        > thread 'parity' panicked at src/lib.rs:42:5:
        > --- a/expected
        > +++ b/actual
        > @@ -1 +1 @@
        > -1
        > +2
        """
        XCTAssertFalse(ToolOutputSummary.isBenignProbeExitOne(text: panicWithDiff, toolName: "run_command"))
    }

    func testAgyAskQuestionToolCallSurfacesLivePendingQuestionAndClearsOnToolResult() throws {
        let askPayload = """
        **Tool · ask_question**

        > {"questions":[{"is_multi_select":false,"options":["(Recommended) 前后端一起改","仅前端移除该按钮","保留轮换功能但优化展示"],"question":"如何处理 Webhook Key 显示与按钮？"}]}
        """
        let proseMsg = ActivityMessage(
            id: "m_prose",
            ordinal: 1,
            revision: 1,
            timestampMs: 1_700_000_001_000,
            kind: "message",
            text: "请确认你希望采用哪种改法：",
            truncated: false,
            role: "assistant",
            itemType: "message",
            eventKind: "provider.assistant.message",
            ephemeral: false
        )
        let askMsg = ActivityMessage(
            id: "m_ask",
            ordinal: 2,
            revision: 1,
            timestampMs: 1_700_000_002_000,
            kind: "tool_use",
            text: askPayload,
            truncated: false,
            role: "assistant",
            itemType: "tool_call",
            eventKind: "provider.assistant.tool_use",
            toolName: "ask_question",
            toolUseId: "agy_step_34_0",
            ephemeral: true
        )

        let waitingTranscript = ChatTranscriptBuilder.build(
            from: [proseMsg, askMsg],
            knownUserPrompt: "去掉加密按钮",
            isTerminal: false
        )
        let liveQ = try XCTUnwrap(waitingTranscript.livePendingQuestion)
        XCTAssertEqual(liveQ.toolUseId, "agy_step_34_0")
        XCTAssertEqual(liveQ.effectiveQuestions.count, 1)
        XCTAssertEqual(liveQ.effectiveQuestions[0].question, "如何处理 Webhook Key 显示与按钮？")
        XCTAssertEqual(
            liveQ.effectiveQuestions[0].options.map(\.label),
            ["(Recommended) 前后端一起改", "仅前端移除该按钮", "保留轮换功能但优化展示"]
        )
        XCTAssertEqual(waitingTranscript.liveActivityLabel, "等待你的选择…")
        XCTAssertFalse(
            waitingTranscript.entries.contains {
                if case .executionGroup = $0 { return true }
                return false
            },
            "ask_question must not emit a redundant 'Used ask_question' execution group above the choice card"
        )

        let resultMsg = ActivityMessage(
            id: "m_res",
            ordinal: 3,
            revision: 1,
            timestampMs: 1_700_000_005_000,
            kind: "tool_result",
            text: "**Tool result**\n\n> (Recommended) 前后端一起改",
            truncated: false,
            role: "assistant",
            itemType: "tool_result",
            eventKind: "provider.user.tool_result",
            toolName: "ask_question",
            toolUseId: "agy_step_34_0",
            isError: false,
            ephemeral: true
        )
        let answeredTranscript = ChatTranscriptBuilder.build(
            from: [proseMsg, askMsg, resultMsg],
            knownUserPrompt: "去掉加密按钮",
            isTerminal: false
        )
        XCTAssertNil(answeredTranscript.livePendingQuestion)
    }
}

