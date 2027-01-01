import Foundation
import XCTest
@testable import Loop

final class MemoryNeuralGraphTests: XCTestCase {
    func testBuildsFourLayerTopologyWithCrossCapsuleBridgingReposAndTools() {
        let capA = MemoryCapsule(
            id: "strategy-dev",
            name: "策略研发",
            icon: "chart.line.uptrend.xyaxis",
            origin: .builtin,
            description: "量化策略",
            repos: ["ORION"],
            memoryProjects: ["orion", "shared-lab"],
            mcps: ["orion-hft", "loop"],
            skillsAndRunbooks: ["服务器 Runbook：统一走 loop-job"],
            useCount: 8,
            repoFacts: [
                RepoFactsStatus(
                    repo: "ORION",
                    path: "/Users/tinzleung/github/ORION/FACTS.md",
                    exists: true,
                    lineCount: 42,
                    updatedAt: "2026-12-11T01:00:00Z"
                )
            ]
        )

        let capB = MemoryCapsule(
            id: "loop-dev",
            name: "Loop 开发",
            icon: "arrow.triangle.2.circlepath",
            origin: .auto,
            description: "引擎与客户端",
            repos: ["loop"],
            memoryProjects: ["loop", "shared-lab"],
            mcps: ["loop", "github"],
            skillsAndRunbooks: ["ADR-007 纯 Rust 后端：禁止 Python"],
            useCount: 3,
            repoFacts: [
                RepoFactsStatus(
                    repo: "loop",
                    path: "/Users/tinzleung/github/loop/FACTS.md",
                    exists: false,
                    lineCount: 0,
                    updatedAt: nil
                )
            ]
        )

        let entries = [
            MemoryEntryItem(
                id: "e_global",
                timestamp: "2026-12-11T02:00:00Z",
                updatedAt: "2026-12-11T02:00:00Z",
                host: "p620",
                project: "global",
                bucket: .decisions,
                taskRef: nil,
                text: "Global SSH BatchMode rule",
                deleted: false,
                isArchived: false,
                relativePath: "global/decisions.md",
                localFilePath: "/tmp/global/decisions.md"
            ),
            MemoryEntryItem(
                id: "e_bridge",
                timestamp: "2026-12-11T03:00:00Z",
                updatedAt: "2026-12-11T03:00:00Z",
                host: "imac",
                project: "shared-lab",
                bucket: .research,
                taskRef: "tsk_bridge_1",
                text: "Cross-domain telemetry pipeline benchmark",
                deleted: false,
                isArchived: false,
                relativePath: "projects/shared-lab/research.md",
                localFilePath: "/tmp/projects/shared-lab/research.md"
            ),
            MemoryEntryItem(
                id: "e_loop",
                timestamp: "2026-12-11T04:00:00Z",
                updatedAt: "2026-12-11T04:00:00Z",
                host: "imac",
                project: "loop",
                bucket: .decisions,
                taskRef: "tsk_loop_1",
                text: "Canvas uses TimelineView inside Canvas",
                deleted: false,
                isArchived: false,
                relativePath: "projects/loop/decisions.md",
                localFilePath: "/tmp/projects/loop/decisions.md"
            ),
        ]

        let model = MemoryNeuralGraphModel.build(
            capsules: [capA, capB],
            entries: entries,
            pendingProposalsByCapsule: ["strategy-dev": 1],
            cruisingCapsuleIDs: ["loop-dev"],
            showRepos: true,
            showTools: true,
            showEntries: true
        )

        // Default graph omits central Global hub so capsules take center stage
        XCTAssertNil(model.node(for: MemoryNeuralGraphModel.globalHubID))
        XCTAssertNil(model.node(for: "entry:e_global"))

        // Verify capsule hubs & cruise/proposal state
        let stratNode = model.node(for: "capsule:strategy-dev")
        let loopNode = model.node(for: "capsule:loop-dev")
        XCTAssertNotNil(stratNode)
        XCTAssertNotNil(loopNode)
        XCTAssertEqual(stratNode?.pendingProposalCount, 1)
        XCTAssertFalse(stratNode?.isCruising ?? true)
        XCTAssertTrue(loopNode?.isCruising ?? false)
        XCTAssertGreaterThan(stratNode?.baseRadius ?? 0, loopNode?.baseRadius ?? 0)

        // Verify entry synaptic dots stay compact (< 4pt base radius)
        let loopEntry = model.node(for: "entry:e_loop")
        XCTAssertNotNil(loopEntry)
        XCTAssertLessThan(loopEntry?.baseRadius ?? 10, 4.0)

        // Verify cross-capsule bridging entry links to BOTH strategy-dev and loop-dev
        let bridgeNeighbors = model.neighbors(of: "entry:e_bridge")
        XCTAssertEqual(bridgeNeighbors, Set(["capsule:strategy-dev", "capsule:loop-dev"]))

        // Verify optional showGlobal: true brings back peripheral Global hub & entries
        let withGlobal = MemoryNeuralGraphModel.build(
            capsules: [capA, capB],
            entries: entries,
            showGlobal: true
        )
        XCTAssertNotNil(withGlobal.node(for: MemoryNeuralGraphModel.globalHubID))
        XCTAssertEqual(withGlobal.neighbors(of: "entry:e_global"), Set([MemoryNeuralGraphModel.globalHubID]))

        // Verify pinned/dragged capsule stays firmly at its user-placed coordinates
        var mutableModel = model
        let customSpot = CGPoint(x: 320, y: -180)
        mutableModel.pinNode(id: "capsule:strategy-dev", at: customSpot)
        for _ in 0..<25 {
            _ = mutableModel.stepPhysics(pinnedNodeID: nil)
        }
        let afterPos = mutableModel.node(for: "capsule:strategy-dev")?.position
        XCTAssertEqual(afterPos?.x ?? 0, customSpot.x, accuracy: 0.01)
        XCTAssertEqual(afterPos?.y ?? 0, customSpot.y, accuracy: 0.01)

        // Verify 400% max zoom ceiling
        XCTAssertEqual(MemoryNeuralGraphView.maxZoom, 4.0, accuracy: 0.001)

        // Verify Repo FACTS.md anchor nodes
        if case .repo(let orionRepo)? = model.node(for: "repo:orion")?.kind {
            XCTAssertEqual(orionRepo.factsStatus?.exists, true)
            XCTAssertEqual(orionRepo.factsStatus?.lineCount, 42)
            XCTAssertEqual(orionRepo.capsuleIDs, ["strategy-dev"])
        } else {
            XCTFail("Expected repo:orion node")
        }
        if case .repo(let loopRepo)? = model.node(for: "repo:loop")?.kind {
            XCTAssertEqual(loopRepo.factsStatus?.exists, false)
        } else {
            XCTFail("Expected repo:loop node")
        }

        // Verify shared MCP micro-node ("loop") connects to both capsules
        XCTAssertEqual(model.neighbors(of: "mcp:loop"), Set(["capsule:strategy-dev", "capsule:loop-dev"]))
        XCTAssertNotNil(model.node(for: "skill:adr-007 纯 rust 后端"))

        // Verify search highlight matching across capsules, entries, repos, and tools
        XCTAssertTrue(model.matchingNodeIDs(for: "telemetry").contains("entry:e_bridge"))
        XCTAssertTrue(model.matchingNodeIDs(for: "orion").contains("repo:orion"))
        XCTAssertTrue(model.matchingNodeIDs(for: "orion").contains("capsule:strategy-dev"))
        XCTAssertTrue(model.matchingNodeIDs(for: "github").contains("mcp:github"))

        // Verify physics coordinates stay finite and bounded
        for node in model.nodes {
            XCTAssertTrue(node.position.x.isFinite && node.position.y.isFinite)
            XCTAssertLessThan(abs(node.position.x), 2000)
            XCTAssertLessThan(abs(node.position.y), 2000)
        }
    }

    func testMemoryCapsuleRepoFactsDecodingAndUpsertEncoding() throws {
        let json = """
        {
          "id": "loop-dev",
          "name": "Loop 开发",
          "icon": "arrow.triangle.2.circlepath",
          "origin": "builtin",
          "description": "LOOP 引擎",
          "repos": ["loop"],
          "memory_projects": ["loop"],
          "mcps": ["loop"],
          "skills_and_runbooks": ["ADR-007"],
          "routing_hint": "Hydrogen",
          "keywords": ["loop"],
          "use_count": 7,
          "updated_at": "2026-12-11T04:00:00Z",
          "repo_facts": [
            {
              "repo": "loop",
              "path": "/Users/tinzleung/github/loop/FACTS.md",
              "exists": true,
              "line_count": 38,
              "updated_at": "2026-12-11T03:55:00Z"
            }
          ]
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let capsule = try decoder.decode(MemoryCapsule.self, from: Data(json.utf8))
        XCTAssertEqual(capsule.repoFacts.count, 1)
        XCTAssertEqual(capsule.repoFacts[0].repo, "loop")
        XCTAssertTrue(capsule.repoFacts[0].exists)
        XCTAssertEqual(capsule.repoFacts[0].lineCount, 38)
        XCTAssertEqual(capsule.repoFacts[0].path, "/Users/tinzleung/github/loop/FACTS.md")

        // Encoding for POST /v1/capsules omits runtime-only repo_facts while preserving snake_case fields
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let encoded = try encoder.encode(capsule)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(dict["repo_facts"])
        XCTAssertEqual(dict["id"] as? String, "loop-dev")
        XCTAssertEqual(dict["routing_hint"] as? String, "Hydrogen")
        XCTAssertEqual(dict["memory_projects"] as? [String], ["loop"])
    }

    func testCapsuleCombinedPromptPreviewRespectsWhitelistAndIncludesCapsuleBlock() {
        let cap = MemoryCapsule(
            id: "loop-dev",
            name: "Loop 开发",
            icon: "arrow.triangle.2.circlepath",
            origin: .builtin,
            description: "LOOP 引擎与客户端",
            repos: ["loop"],
            memoryProjects: ["loop"],
            mcps: ["loop"],
            skillsAndRunbooks: ["ADR-007：纯 Rust"],
            routingHint: "Hydrogen",
            repoFacts: [
                RepoFactsStatus(repo: "loop", path: "/Users/tinzleung/github/loop/FACTS.md", exists: true, lineCount: 35)
            ]
        )

        let entries = [
            MemoryEntryItem(
                id: "m0",
                timestamp: "2026-12-11T00:30:00Z",
                updatedAt: "2026-12-11T00:30:00Z",
                host: "p620",
                project: "global",
                bucket: .decisions,
                taskRef: nil,
                text: "Global iron rule: use loop-job spine",
                deleted: false,
                isArchived: false,
                relativePath: "global/decisions.md",
                localFilePath: "/tmp/global.md"
            ),
            MemoryEntryItem(
                id: "m1",
                timestamp: "2026-12-11T01:00:00Z",
                updatedAt: "2026-12-11T01:00:00Z",
                host: "imac",
                project: "loop",
                bucket: .decisions,
                taskRef: nil,
                text: "Included loop decision",
                deleted: false,
                isArchived: false,
                relativePath: "projects/loop/decisions.md",
                localFilePath: "/tmp/loop.md"
            ),
            MemoryEntryItem(
                id: "m2",
                timestamp: "2026-12-11T02:00:00Z",
                updatedAt: "2026-12-11T02:00:00Z",
                host: "p620",
                project: "orion",
                bucket: .research,
                taskRef: nil,
                text: "Excluded orion entry",
                deleted: false,
                isArchived: false,
                relativePath: "projects/orion/research.md",
                localFilePath: "/tmp/orion.md"
            ),
        ]

        let preview = MemoryMarkdownCodec.renderCapsulePromptPreview(entries: entries, capsule: cap)
        XCTAssertEqual(preview.globalIncludedCount, 0)
        XCTAssertEqual(preview.globalMaxChars, 0)
        XCTAssertEqual(preview.globalChars, 0)
        XCTAssertEqual(preview.maxChars, MemoryMarkdownCodec.defaultV2IndexMaxChars)
        XCTAssertEqual(preview.includedIDs, ["m1"])
        XCTAssertGreaterThan(preview.memoryChars, 0)
        XCTAssertGreaterThan(preview.capsuleHeaderChars, 0)
        XCTAssertLessThanOrEqual(preview.memoryChars, preview.maxChars)
        XCTAssertFalse(preview.renderedText.contains("[Loop Global Iron Rules — cross-project constraints]"))
        XCTAssertFalse(preview.renderedText.contains("Global iron rule: use loop-job spine"))
        XCTAssertTrue(preview.renderedText.contains("[Loop Memory Index — progressive disclosure]"))
        XCTAssertTrue(preview.renderedText.contains("Included loop decision"))
        XCTAssertFalse(preview.renderedText.contains("Excluded orion entry"))
        XCTAssertTrue(preview.renderedText.contains("[Active Memory Capsule: Loop 开发]"))
        XCTAssertTrue(preview.renderedText.contains("FACTS.md (35 lines)"))
    }

    func testIdlePendingProposalsPauseGraphTimelineAndLiveStatusUpdatesInPlace() {
        XCTAssertFalse(
            MemoryNeuralGraphView.shouldAnimateTimeline(
                cruisingCapsuleIDs: [],
                isSyncPulsing: false
            ),
            "Idle pending Cruise proposals must pause the 30 FPS graph TimelineView at 0 FPS"
        )
        XCTAssertTrue(
            MemoryNeuralGraphView.shouldAnimateTimeline(
                cruisingCapsuleIDs: ["loop-dev"],
                isSyncPulsing: false
            )
        )
        XCTAssertTrue(
            MemoryNeuralGraphView.shouldAnimateTimeline(
                cruisingCapsuleIDs: [],
                isSyncPulsing: true
            )
        )

        let cap = MemoryCapsule(
            id: "loop-dev",
            name: "Loop 开发",
            icon: "cpu",
            origin: .builtin,
            description: "引擎与客户端",
            repos: ["loop"],
            memoryProjects: ["loop"]
        )
        var model = MemoryNeuralGraphModel.build(
            capsules: [cap],
            entries: [],
            pendingProposalsByCapsule: [:],
            cruisingCapsuleIDs: [],
            settleIterations: 12
        )
        let originalPos = model.node(for: "capsule:loop-dev")?.position

        model.updateLiveStatus(
            pendingProposalsByCapsule: ["loop-dev": 3],
            cruisingCapsuleIDs: ["loop-dev"]
        )
        let updated = model.node(for: "capsule:loop-dev")
        XCTAssertEqual(updated?.pendingProposalCount, 3)
        XCTAssertEqual(updated?.isCruising, true)
        XCTAssertEqual(updated?.position, originalPos, "In-place status update must preserve settled layout")
    }
}
