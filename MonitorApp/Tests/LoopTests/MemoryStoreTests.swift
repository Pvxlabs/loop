import Combine
import XCTest
@testable import Loop

final class MemoryStoreTests: XCTestCase {
    func testParsesActiveAndTombstoneMarkdownEntries() {
        let sample = """
        # Loop Decisions & Pitfalls · loop

        <!-- loop-mem:id=abc123def456 ts=2026-12-09T23:56:57.105Z updated_at=2026-12-10T01:00:00.000Z host=imac task=tsk_100 bucket=decisions -->
        - **[2026-12-09 · imac]** Use deterministic VStack instead of variable-height LazyVStack.

        <!-- loop-mem:id=deadbeef0001 ts=2026-12-08T10:00:00.000Z updated_at=2026-12-10T02:00:00.000Z host=p620 task=- bucket=decisions deleted=1 -->
        - **[2026-12-08 · p620]** Retired draft rule.
        """

        let items = MemoryMarkdownCodec.parseMarkdownDocument(
            sample,
            project: "loop",
            bucket: .decisions,
            isArchived: false,
            relativePath: "projects/loop/decisions.md",
            localFilePath: "/tmp/projects/loop/decisions.md"
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "abc123def456")
        XCTAssertEqual(items[0].host, "imac")
        XCTAssertEqual(items[0].project, "loop")
        XCTAssertEqual(items[0].bucket, .decisions)
        XCTAssertEqual(items[0].taskRef, "tsk_100")
        XCTAssertFalse(items[0].deleted)
        XCTAssertEqual(items[0].text, "Use deterministic VStack instead of variable-height LazyVStack.")

        XCTAssertEqual(items[1].id, "deadbeef0001")
        XCTAssertTrue(items[1].deleted)
        XCTAssertNil(items[1].taskRef)
        XCTAssertEqual(items[1].text, "Retired draft rule.")
    }

    func testInfersProjectBucketAndArchiveFromRelativePath() {
        let globalDoc = MemoryMarkdownCodec.inferProjectAndBucket(fromRelativePath: "global/decisions.md")
        XCTAssertEqual(globalDoc.project, "global")
        XCTAssertEqual(globalDoc.bucket, .decisions)
        XCTAssertFalse(globalDoc.isArchived)

        let projectArchive = MemoryMarkdownCodec.inferProjectAndBucket(fromRelativePath: "projects/orion-hft/archive/research.md")
        XCTAssertEqual(projectArchive.project, "orion-hft")
        XCTAssertEqual(projectArchive.bucket, .research)
        XCTAssertTrue(projectArchive.isArchived)

        XCTAssertFalse(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("../escape.md"))
        XCTAssertFalse(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("/abs/path.md"))
        XCTAssertTrue(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("projects/loop/decisions.md"))
    }

    func testDetectsThreeNodeHostIdentities() {
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: "air", hostname: "iMac.local"), "air")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "MacBook-Air.local"), "air")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "Tinz-iMac.local"), "imac")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "thinkstation-p620"), "p620")
    }

    func testChecksAndIdempotentlyRepairsInstructionMounts() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-mount-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        try "# Existing AGENTS\nKeep rules intact.\n".write(
            to: tempHome.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )

        let before = MemoryInstructionMountService.checkMounts(homeDirectory: tempHome)
        XCTAssertEqual(before.map(\.filename), ["AGENTS.md"])
        XCTAssertEqual(before.first?.state, .missingReference)

        let repaired = try MemoryInstructionMountService.repairMounts(homeDirectory: tempHome)
        XCTAssertTrue(repaired.allSatisfy { $0.state == .mounted })
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.appendingPathComponent("CLAUDE.md").path))

        let agentsContent = try String(contentsOf: tempHome.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertTrue(agentsContent.contains("# Existing AGENTS"))
        XCTAssertTrue(agentsContent.contains("~/.local/share/loop/memory/"))

        // Idempotent second repair must not duplicate the managed block.
        _ = try MemoryInstructionMountService.repairMounts(homeDirectory: tempHome)
        let afterSecond = try String(contentsOf: tempHome.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertEqual(afterSecond.components(separatedBy: MemoryInstructionMountService.startMarker).count - 1, 1)
    }

    func testRendersLocalPromptPreviewMatchingRustRulesAndBudget() {
        let entries = [
            MemoryEntryItem(
                id: "g_old",
                timestamp: "2026-12-08T10:00:00.000Z",
                updatedAt: "2026-12-08T10:00:00.000Z",
                host: "p620",
                project: "global",
                bucket: .decisions,
                taskRef: nil,
                text: "Always verify SSH batch mode.",
                deleted: false,
                isArchived: false,
                relativePath: "global/decisions.md",
                localFilePath: "/tmp/global/decisions.md"
            ),
            MemoryEntryItem(
                id: "loop_match",
                timestamp: "2026-12-09T12:00:00.000Z",
                updatedAt: "2026-12-09T12:00:00.000Z",
                host: "imac",
                project: "loop",
                bucket: .decisions,
                taskRef: nil,
                text: "Use deterministic VStack for MemoryView rows.",
                deleted: false,
                isArchived: false,
                relativePath: "projects/loop/decisions.md",
                localFilePath: "/tmp/projects/loop/decisions.md"
            ),
            MemoryEntryItem(
                id: "loop_other",
                timestamp: "2026-12-10T01:00:00.000Z",
                updatedAt: "2026-12-10T01:00:00.000Z",
                host: "air",
                project: "loop",
                bucket: .research,
                taskRef: nil,
                text: "Swift local preview renders without subprocess.",
                deleted: false,
                isArchived: false,
                relativePath: "projects/loop/research.md",
                localFilePath: "/tmp/projects/loop/research.md"
            ),
            MemoryEntryItem(
                id: "tradox_only",
                timestamp: "2026-12-10T09:00:00.000Z",
                updatedAt: "2026-12-10T09:00:00.000Z",
                host: "p620",
                project: "tradox",
                bucket: .research,
                taskRef: nil,
                text: "Unrelated tradox entry must not enter loop scope.",
                deleted: false,
                isArchived: false,
                relativePath: "projects/tradox/research.md",
                localFilePath: "/tmp/projects/tradox/research.md"
            ),
            MemoryEntryItem(
                id: "deleted_loop",
                timestamp: "2026-12-10T10:00:00.000Z",
                updatedAt: "2026-12-10T10:00:00.000Z",
                host: "imac",
                project: "loop",
                bucket: .decisions,
                taskRef: nil,
                text: "Deleted tombstone should never render.",
                deleted: true,
                isArchived: false,
                relativePath: "projects/loop/decisions.md",
                localFilePath: "/tmp/projects/loop/decisions.md"
            ),
            MemoryEntryItem(
                id: "archived_loop",
                timestamp: "2026-12-10T11:00:00.000Z",
                updatedAt: "2026-12-10T11:00:00.000Z",
                host: "imac",
                project: "loop",
                bucket: .decisions,
                taskRef: nil,
                text: "Archived entry should not render.",
                deleted: false,
                isArchived: true,
                relativePath: "projects/loop/archive/decisions.md",
                localFilePath: "/tmp/projects/loop/archive/decisions.md"
            )
        ]

        // Full budget: loop entries + global only, keyword "VStack" boosts loop_match above loop_other.
        let full = MemoryMarkdownCodec.renderPromptPreview(
            entries: entries,
            scope: .project("loop"),
            query: "fix the VStack",
            maxChars: MemoryMarkdownCodec.defaultMaxPromptChars
        )
        XCTAssertEqual(full.maxChars, 3200)
        XCTAssertEqual(full.maxActiveEntries, 64)
        XCTAssertEqual(MemoryMarkdownCodec.maxV2IndexItems, 8)
        XCTAssertEqual(full.activeCount, 3)
        XCTAssertEqual(full.includedIDs, ["loop_match", "loop_other", "g_old"])
        XCTAssertEqual(full.truncatedCount, 0)
        XCTAssertTrue(full.renderedText.hasPrefix("[Loop Shared Memory — cross-host decisions & research]\n"))
        XCTAssertTrue(full.renderedText.contains("- [2026-12-09 · imac · loop/decisions] Use deterministic VStack for MemoryView rows."))
        XCTAssertTrue(full.renderedText.contains("- [2026-12-08 · p620 · global] Always verify SSH batch mode."))
        XCTAssertFalse(full.renderedText.contains("tradox"))
        XCTAssertFalse(full.renderedText.contains("Deleted tombstone"))
        XCTAssertFalse(full.renderedText.contains("Archived entry"))
        XCTAssertEqual(full.usedChars, full.renderedText.unicodeScalars.count)

        // Tight budget truncates lowest-ranked entries cleanly.
        let firstLine = "- [2026-12-09 · imac · loop/decisions] Use deterministic VStack for MemoryView rows."
        let oneEntryBudget = MemoryMarkdownCodec.promptHeader.unicodeScalars.count + 1 + firstLine.unicodeScalars.count
        let tight = MemoryMarkdownCodec.renderPromptPreview(
            entries: entries,
            scope: .project("loop"),
            query: "VStack",
            maxChars: oneEntryBudget
        )
        XCTAssertEqual(tight.includedIDs, ["loop_match"])
        XCTAssertEqual(tight.truncatedIDs, ["loop_other", "g_old"])
        XCTAssertEqual(tight.truncatedCount, 2)
        XCTAssertLessThanOrEqual(tight.usedChars, oneEntryBudget)

        // Budget smaller than header returns empty renderedText and truncates all active entries.
        let zeroBudget = MemoryMarkdownCodec.renderPromptPreview(
            entries: entries,
            scope: .project("loop"),
            query: "VStack",
            maxChars: 20
        )
        XCTAssertEqual(zeroBudget.renderedText, "")
        XCTAssertEqual(zeroBudget.usedChars, 0)
        XCTAssertEqual(zeroBudget.includedIDs, [])
        XCTAssertEqual(zeroBudget.truncatedCount, 3)
    }

    @MainActor
    func testSyncAndMutationsSilentlyFallbackToSSHOnUnknownSubcommand() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-fallback-\(UUID().uuidString)", isDirectory: true)
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-home-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: tempHome)
        }

        final class MockHubState: @unchecked Sendable {
            private let lock = NSLock()
            var localCalls: [[String]] = []
            var sshCommands: [String] = []
            var remoteText = "Initial mirrored rule"
            var deleted = false

            func recordLocal(_ args: [String]) {
                lock.lock(); defer { lock.unlock() }
                localCalls.append(args)
            }

            func recordSSH(_ cmd: String) {
                lock.lock(); defer { lock.unlock() }
                sshCommands.append(cmd)
                if cmd.contains("memory-write") {
                    remoteText = "Written via SSH fallback"
                    deleted = false
                } else if cmd.contains("memory-edit") {
                    remoteText = "Edited via SSH fallback"
                } else if cmd.contains("memory-delete") {
                    deleted = true
                } else if cmd.contains("memory-restore") {
                    deleted = false
                }
            }

            func mergedJSON() -> String {
                let delAttr = deleted ? " deleted=1" : ""
                let md = """
                # Loop Decisions & Pitfalls · global

                <!-- loop-mem:id=entry_1 ts=2026-12-10T01:00:00.000Z updated_at=2026-12-10T02:00:00.000Z host=air task=- bucket=decisions\(delAttr) -->
                - **[2026-12-10 · air]** \(remoteText)
                """
                let payload = ["global/decisions.md": md]
                let data = try! JSONEncoder().encode(payload)
                return String(data: data, encoding: .utf8)!
            }
        }

        let hub = MockHubState()
        let store = MemoryStore(
            memoryRoot: tempRoot,
            homeDirectory: tempHome,
            localNodeLabel: "air",
            localBinaryResolver: { "/fake/old/loop-supervisor" },
            processRunner: { executable, arguments, _ in
                if executable == "/fake/old/loop-supervisor" {
                    hub.recordLocal(arguments)
                    let sub = arguments.first ?? ""
                    return (1, "", "UNKNOWN_SUBCOMMAND:\(sub)")
                }
                if executable == "/usr/bin/ssh" {
                    let remoteCmd = arguments.last ?? ""
                    hub.recordSSH(remoteCmd)
                    if remoteCmd.contains("memory-merge-stdin") {
                        return (0, hub.mergedJSON(), "")
                    }
                    return (0, "{}", "")
                }
                return (1, "", "unexpected executable \(executable)")
            }
        )

        // 1. Sync falls back silently on UNKNOWN_SUBCOMMAND:memory-sync and renders prompt preview locally.
        await store.syncNow(sshAlias: "p620", scope: .all, query: "")
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.usingSSHRelayFallback)
        XCTAssertFalse(store.isUsingLocalKernel)
        XCTAssertNotNil(store.lastSyncDate)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.text, "Initial mirrored rule")
        XCTAssertEqual(store.promptPreview?.includedIDs, ["entry_1"])

        // 2. Write falls back on UNKNOWN_SUBCOMMAND:memory-write.
        let wrote = await store.writeEntry(
            project: nil,
            bucket: .decisions,
            text: "Written via SSH fallback",
            sshAlias: "p620",
            activeScope: .all,
            query: ""
        )
        XCTAssertTrue(wrote)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.entries.first?.text, "Written via SSH fallback")

        // 3. Edit falls back on UNKNOWN_SUBCOMMAND:memory-edit.
        let entry = try XCTUnwrap(store.entries.first)
        let edited = await store.editEntry(
            entry,
            newText: "Edited via SSH fallback",
            sshAlias: "p620",
            activeScope: .all,
            query: ""
        )
        XCTAssertTrue(edited)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.entries.first?.text, "Edited via SSH fallback")

        // 4. Delete falls back on UNKNOWN_SUBCOMMAND:memory-delete and triggers Undo toast.
        let deleted = await store.deleteEntry(entry, sshAlias: "p620", activeScope: .all, query: "")
        XCTAssertTrue(deleted)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.entries.first?.deleted == true)
        XCTAssertEqual(store.promptPreview?.activeCount, 0)
        XCTAssertNotNil(store.pendingUndoEntry)

        // 5. Restore falls back on UNKNOWN_SUBCOMMAND:memory-restore and clears Undo toast.
        let tombstone = try XCTUnwrap(store.entries.first)
        let restored = await store.restoreEntry(tombstone, sshAlias: "p620", activeScope: .all, query: "")
        XCTAssertTrue(restored)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.entries.first?.deleted ?? true)
        XCTAssertNil(store.pendingUndoEntry)

        // Never shells out for memory-prompt-preview.
        XCTAssertFalse(hub.localCalls.contains { $0.first == "memory-prompt-preview" })
        XCTAssertFalse(hub.sshCommands.contains { $0.contains("memory-prompt-preview") })
    }

    @MainActor
    func testPollingFailureDoesNotClearAndReemitErrorMessage() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-err-\(UUID().uuidString)", isDirectory: true)
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-home-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: tempHome)
        }

        let store = MemoryStore(
            memoryRoot: tempRoot,
            homeDirectory: tempHome,
            localNodeLabel: "air",
            localBinaryResolver: { nil },
            processRunner: { _, _, _ in
                (255, "", "ssh: connect to host p620 port 22: Operation timed out")
            }
        )

        var emissions: [String?] = []
        let cancellable = store.$errorMessage
            .dropFirst()
            .sink { emissions.append($0) }
        defer { cancellable.cancel() }

        await store.syncNow(sshAlias: "p620", scope: .all, query: "", silent: false)
        await store.syncNow(sshAlias: "p620", scope: .all, query: "", silent: true)

        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(emissions.contains(where: { $0 == nil }), "errorMessage must never be cleared before poll finishes")
    }

    @MainActor
    func testV2MarkerParsingSoftInvalidationAndProgressiveCapsuleIndexPreview() async throws {
        let encodedSummary = "SQLite%20WAL%20%E4%B8%B2%E8%A1%8C%E4%BA%8B%E5%8A%A1%E9%94%81"
        let sample = """
        # Loop Decisions · loop

        <!-- loop-mem:id=v2active0001 ts=2026-12-19T01:00:00.000Z updated_at=2026-12-19T02:00:00.000Z host=imac task=tsk_901 bucket=decisions summary=\(encodedSummary) paths=kernel/src/engine/store.rs,MonitorApp/Sources/Loop/** utility=4 exposures=5 expansions=3 -->
        - **[2026-12-19 · imac]** Use IMMEDIATE transactions and 5000ms busy_timeout in store.rs to serialize concurrent writes.

        <!-- loop-mem:id=v2stale00002 ts=2026-12-18T01:00:00.000Z updated_at=2026-12-19T02:05:00.000Z host=p620 task=- bucket=research utility=-1 exposures=21 expansions=0 invalidated_at=2026-12-19T02:05:00.000Z superseded_by=v2active0001 -->
        - **[2026-12-18 · p620]** Superseded draft note that was soft-invalidated.
        """

        let parsed = MemoryMarkdownCodec.parseMarkdownDocument(
            sample,
            project: "loop",
            bucket: .decisions,
            isArchived: false,
            relativePath: "projects/loop/decisions.md",
            localFilePath: "/tmp/projects/loop/decisions.md"
        )
        XCTAssertEqual(parsed.count, 2)

        let active = parsed[0]
        XCTAssertTrue(active.isActive)
        XCTAssertFalse(active.isInvalidated)
        XCTAssertEqual(active.summary, "SQLite WAL 串行事务锁")
        XCTAssertEqual(active.paths, ["kernel/src/engine/store.rs", "MonitorApp/Sources/Loop/**"])
        XCTAssertEqual(active.utility, 4)
        XCTAssertEqual(active.exposures, 5)
        XCTAssertEqual(active.expansions, 3)
        XCTAssertEqual(active.utilityBadgeText, "★+4")
        XCTAssertEqual(active.primaryPathLabel, "kernel/src/engine/store.rs +1")

        let stale = parsed[1]
        XCTAssertTrue(stale.isInvalidated)
        XCTAssertFalse(stale.isActive)
        XCTAssertEqual(stale.supersededBy, "v2active0001")

        let capsule = MemoryCapsule(
            id: "loop-dev",
            name: "Loop 研发",
            icon: "cpu",
            origin: .builtin,
            description: "Loop Rust kernel & SwiftUI",
            repos: ["loop"],
            memoryProjects: ["loop"],
            mcps: ["Loop"],
            learnedSkills: [
                CapsuleSkill(
                    id: "always-wal",
                    title: "WAL 锁纪律",
                    body: "并发写统一走 IMMEDIATE 事务",
                    paths: [],
                    alwaysOn: true,
                    hits: 3,
                    utilityScore: 5
                ),
                CapsuleSkill(
                    id: "swiftui-only",
                    title: "MemoryView VStack 规范",
                    body: "使用确定性 VStack 避免高度抖动",
                    paths: ["MonitorApp/Sources/Loop/**"],
                    alwaysOn: false,
                    hits: 2,
                    utilityScore: 2
                )
            ],
            ledger: CapsuleLedger(
                capsuleId: "loop-dev",
                activeGoal: "完成记忆胶囊 V2 四阶段改造",
                verifiedArtifacts: ["kernel/src/engine/cruise.rs"],
                openBlockers: [],
                nextStep: "跑通全量单测",
                lastTaskRef: "tsk_901"
            )
        )

        let preview = MemoryMarkdownCodec.renderCapsulePromptPreview(
            entries: parsed,
            capsule: capsule,
            query: "审计 store.rs 事务"
        )
        XCTAssertEqual(preview.globalChars, 0, "Global Iron Rules retired in V2")
        XCTAssertEqual(preview.maxChars, 900)
        XCTAssertEqual(preview.activeCount, 1, "Soft-invalidated entry must be excluded from active index")
        XCTAssertEqual(preview.includedIDs, ["v2active0001"])
        XCTAssertTrue(preview.renderedText.contains("[Loop Memory Index — progressive disclosure]"))
        XCTAssertTrue(preview.renderedText.contains("[m:v2active0001 | loop/decisions | ★+4] SQLite WAL 串行事务锁"))
        XCTAssertTrue(preview.renderedText.contains("Handoff Ledger (ledger:loop-dev): Goal: 完成记忆胶囊 V2 四阶段改造"))
        XCTAssertTrue(preview.renderedText.contains("[s:swiftui-only | skill | MonitorApp/Sources/Loop/**] MemoryView VStack 规范"))
        XCTAssertFalse(preview.renderedText.contains("v2stale00002"))
        XCTAssertLessThan(preview.usedChars, 2_300)

        // Verify softInvalidateEntry dispatches memory-invalidate --id <id> --by <reason>
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-inv-\(UUID().uuidString)", isDirectory: true)
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-home-inv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: tempHome)
        }

        final class ArgBox: @unchecked Sendable {
            var recorded: [[String]] = []
        }
        let box = ArgBox()
        let store = MemoryStore(
            memoryRoot: tempRoot,
            homeDirectory: tempHome,
            localNodeLabel: "imac",
            localBinaryResolver: { "/fake/loop-supervisor" },
            processRunner: { _, args, _ in
                box.recorded.append(args)
                return (0, "{}", "")
            }
        )
        let ok = await store.softInvalidateEntry(
            active,
            reason: "manual:ui",
            sshAlias: "p620",
            activeScope: .all,
            query: ""
        )
        XCTAssertTrue(ok)
        XCTAssertTrue(box.recorded.contains(["memory-invalidate", "--id", "v2active0001", "--by", "manual:ui", "--peer", "p620"]))
    }

    @MainActor
    func testScanEntriesSkipsArchiveDirectoriesByDefaultAndPrecomputesAggregates() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-archive-skip-\(UUID().uuidString)", isDirectory: true)
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-home-archive-skip-\(UUID().uuidString)", isDirectory: true)
        let globalDir = tempRoot.appendingPathComponent("global", isDirectory: true)
        let loopDir = tempRoot.appendingPathComponent("projects/loop", isDirectory: true)
        let archiveDir = loopDir.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: tempHome)
        }

        try """
        <!-- loop-mem:id=g_active_1 ts=2026-12-20T01:00:00.000Z updated_at=2026-12-20T01:00:00.000Z host=p620 task=- bucket=decisions -->
        - **[2026-12-20 · p620]** Global SSH BatchMode rule.
        """.write(to: globalDir.appendingPathComponent("decisions.md"), atomically: true, encoding: .utf8)

        try """
        <!-- loop-mem:id=l_active_1 ts=2026-12-21T01:00:00.000Z updated_at=2026-12-21T02:00:00.000Z host=imac task=tsk_55 bucket=decisions summary=Async%20MemoryStore -->
        - **[2026-12-21 · imac]** Keep MemoryStore disk scan off MainActor.
        """.write(to: loopDir.appendingPathComponent("decisions.md"), atomically: true, encoding: .utf8)

        try """
        <!-- loop-mem:id=l_archived_old ts=2026-11-01T01:00:00.000Z updated_at=2026-11-01T01:00:00.000Z host=air task=- bucket=research -->
        - **[2026-11-01 · air]** Archived historical note.
        """.write(to: archiveDir.appendingPathComponent("research.md"), atomically: true, encoding: .utf8)

        let activeOnly = MemoryMarkdownCodec.scanEntries(root: tempRoot)
        XCTAssertEqual(Set(activeOnly.map(\.id)), ["g_active_1", "l_active_1"])

        let withArchive = MemoryMarkdownCodec.scanEntries(root: tempRoot, includeArchived: true)
        XCTAssertEqual(Set(withArchive.map(\.id)), ["g_active_1", "l_active_1", "l_archived_old"])

        let store = MemoryStore(
            memoryRoot: tempRoot,
            homeDirectory: tempHome,
            localNodeLabel: "imac",
            localBinaryResolver: { "/fake/loop-supervisor" },
            processRunner: { _, _, _ in (0, "{}", "") }
        )
        XCTAssertEqual(store.entries.count, 0, "MemoryStore init must not synchronously scan disk on MainActor")

        await store.reloadFromDiskAsync(scope: .all, query: "")
        XCTAssertEqual(store.entriesRevision, 1)
        XCTAssertEqual(store.totalActiveCount, 2)
        XCTAssertEqual(store.globalActiveCount, 1)
        XCTAssertEqual(store.projectsWithActiveCounts.map(\.name), ["loop"])
        XCTAssertEqual(store.projectsWithActiveCounts.first?.count, 1)
        XCTAssertEqual(store.meshNodeStatuses.first(where: { $0.node == "imac" })?.entryCount, 1)
        XCTAssertTrue(store.entries.first(where: { $0.id == "l_active_1" })?.searchHaystack.contains("async memorystore") == true)
    }

    @MainActor
    func testCapsuleCruiseStoreIsolatesDomainObserversFromMonitorTaskPolling() {
        let monitorSuite = "loop.monitor.iso.test.\(UUID().uuidString)"
        let monitorDefaults = UserDefaults(suiteName: monitorSuite)!
        let monitor = MonitorStore(defaults: monitorDefaults)
        var domainEmissions = 0
        var monitorEmissions = 0
        let c1 = monitor.domainStore.objectWillChange.sink { _ in domainEmissions += 1 }
        let c2 = monitor.objectWillChange.sink { _ in monitorEmissions += 1 }
        defer {
            c1.cancel()
            c2.cancel()
            monitorDefaults.removePersistentDomain(forName: monitorSuite)
        }

        // High-frequency task polling updates MonitorStore without waking CapsuleCruiseStore observers.
        monitor.searchText = "probe"
        XCTAssertGreaterThan(monitorEmissions, 0)
        XCTAssertEqual(domainEmissions, 0)

        // Domain mutations wake both CapsuleCruiseStore and MonitorStore pass-through observers.
        let prevMonitorEmissions = monitorEmissions
        monitor.clearStagedCruiseDraft()
        XCTAssertEqual(domainEmissions, 1)
        XCTAssertGreaterThan(monitorEmissions, prevMonitorEmissions)

        // Chrome-style Cmd+1..9 tab switching.
        let suiteName = "loop.tab.shortcut.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let workspace = WorkspaceStore(defaults: defaults)
        workspace.newTab()
        workspace.newTab()
        XCTAssertEqual(workspace.tabs.count, 3)
        workspace.selectTabByShortcutIndex(1)
        XCTAssertEqual(workspace.activeTabID, workspace.tabs[0].id)
        workspace.selectTabByShortcutIndex(2)
        XCTAssertEqual(workspace.activeTabID, workspace.tabs[1].id)
        workspace.selectTabByShortcutIndex(9)
        XCTAssertEqual(workspace.activeTabID, workspace.tabs[2].id)
    }
}
