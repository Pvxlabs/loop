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
        XCTAssertEqual(full.maxActiveEntries, 160)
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
}
