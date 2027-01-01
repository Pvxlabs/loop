import AppKit
import SwiftUI

// MARK: - Pure Neural Memory Graph Model (Testable Topology & Physics)

enum NeuralGraphToolKind: String, Sendable, Equatable {
    case mcp
    case skill
}

struct NeuralRepoNodePayload: Sendable, Equatable {
    let repo: String
    let factsStatus: RepoFactsStatus?
    let capsuleIDs: [String]
}

struct NeuralToolNodePayload: Sendable, Equatable {
    let toolKind: NeuralGraphToolKind
    let name: String
    let fullText: String
    let capsuleIDs: [String]
}

enum NeuralGraphNodeKind: Sendable, Equatable {
    case capsule(MemoryCapsule)
    case globalHub(entryCount: Int)
    case entry(MemoryEntryItem)
    case repo(NeuralRepoNodePayload)
    case tool(NeuralToolNodePayload)
}

enum NeuralGraphEdgeKind: String, Sendable, Equatable {
    case capsuleToEntry
    case capsuleToRepo
    case capsuleToTool
    case hubToEntry
    case hubToCapsule
}

struct NeuralGraphNode: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let kind: NeuralGraphNodeKind
    var position: CGPoint
    var homePosition: CGPoint
    var velocity: CGPoint
    let baseRadius: CGFloat
    let clusterCapsuleID: String?
    var isCruising: Bool
    var pendingProposalCount: Int
    var isPinned: Bool = false

    var isCapsule: Bool {
        if case .capsule = kind { return true }
        return false
    }

    var isEntry: Bool {
        if case .entry = kind { return true }
        return false
    }
}

struct NeuralGraphEdge: Identifiable, Sendable, Equatable {
    let id: String
    let sourceID: String
    let targetID: String
    let kind: NeuralGraphEdgeKind
    let restLength: CGFloat
    let stiffness: CGFloat
    var isBridge: Bool = false
}

struct MemoryNeuralGraphModel: Sendable {
    static let globalHubID = "hub:global"

    var nodes: [NeuralGraphNode]
    var edges: [NeuralGraphEdge]
    var nodeIndexByID: [String: Int]
    var adjacency: [String: Set<String>]
    var drawOrderIndices: [Int] = []
    var baseLabelOrderIndices: [Int] = []

    func node(for id: String) -> NeuralGraphNode? {
        guard let idx = nodeIndexByID[id], idx < nodes.count else { return nil }
        return nodes[idx]
    }

    func neighbors(of id: String) -> Set<String> {
        adjacency[id] ?? []
    }

    func boundingBox() -> CGRect {
        guard let first = nodes.first else { return .zero }
        var minX = first.position.x - first.baseRadius
        var maxX = first.position.x + first.baseRadius
        var minY = first.position.y - first.baseRadius
        var maxY = first.position.y + first.baseRadius
        for node in nodes.dropFirst() {
            let pad = node.baseRadius + (node.isCapsule ? 22 : 8)
            minX = min(minX, node.position.x - pad)
            maxX = max(maxX, node.position.x + pad)
            minY = min(minY, node.position.y - pad)
            maxY = max(maxY, node.position.y + pad)
        }
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    func matchingNodeIDs(for rawQuery: String) -> Set<String> {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        var hits = Set<String>()
        for node in nodes {
            switch node.kind {
            case .capsule(let cap):
                let hay = ([
                    cap.id, cap.name, cap.description, cap.routingHint
                ] + cap.repos + cap.memoryProjects + cap.mcps + cap.skillsAndRunbooks + cap.keywords)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            case .globalHub:
                if "global 通用 共享 枢纽 hub".contains(query) {
                    hits.insert(node.id)
                }
            case .entry(let entry):
                if entry.searchHaystack.contains(query) {
                    hits.insert(node.id)
                }
            case .repo(let payload):
                let hay = ([payload.repo, payload.factsStatus?.path ?? ""] + payload.capsuleIDs)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            case .tool(let payload):
                let hay = ([payload.name, payload.fullText, payload.toolKind.rawValue] + payload.capsuleIDs)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            }
        }
        return hits
    }

    static func build(
        capsules: [MemoryCapsule],
        entries: [MemoryEntryItem],
        pendingProposalsByCapsule: [String: Int] = [:],
        cruisingCapsuleIDs: Set<String> = [],
        pinnedPositions: [String: CGPoint] = [:],
        showRepos: Bool = true,
        showTools: Bool = true,
        showEntries: Bool = true,
        showGlobal: Bool = false,
        maxEntries: Int = 120,
        settleIterations: Int = 48
    ) -> MemoryNeuralGraphModel {
        var nodes: [NeuralGraphNode] = []
        var edges: [NeuralGraphEdge] = []
        var capsulePositions: [String: CGPoint] = [:]
        var capsuleBySanitizedProject: [String: [MemoryCapsule]] = [:]

        let activeEntries = entries.filter { !$0.deleted && !$0.isArchived }

        // 1. Capsule Hubs arranged organically with generous breathing room
        let capCount = capsules.count
        let capsuleRingRadius: CGFloat = capCount <= 1 ? 0 : max(210, 140 + CGFloat(capCount) * 32)
        for (idx, cap) in capsules.enumerated() {
            let angle = -Double.pi / 2.0 + (Double(idx) / Double(max(1, capCount))) * (2.0 * Double.pi)
            let defaultPt = capCount <= 1
                ? CGPoint.zero
                : CGPoint(x: cos(angle) * capsuleRingRadius, y: sin(angle) * capsuleRingRadius)
            let nodeID = "capsule:\(cap.id)"
            let pinnedPt = pinnedPositions[nodeID]
            let pt = pinnedPt ?? defaultPt
            capsulePositions[cap.id] = pt

            for rawProj in cap.memoryProjects {
                let norm = MemoryMarkdownCodec.sanitizeProject(rawProj).lowercased()
                if !norm.isEmpty && norm != "global" {
                    capsuleBySanitizedProject[norm, default: []].append(cap)
                }
                let rawLower = rawProj.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !rawLower.isEmpty && rawLower != "global" && rawLower != norm {
                    capsuleBySanitizedProject[rawLower, default: []].append(cap)
                }
            }

            let radiusScale = min(9.0, log2(Double(cap.useCount) + 1.0) * 2.4)
            let pendingCount = pendingProposalsByCapsule[cap.id] ?? 0
            let isCruising = cruisingCapsuleIDs.contains(cap.id)

            nodes.append(NeuralGraphNode(
                id: nodeID,
                label: cap.name,
                subtitle: cap.origin == .auto ? "Auto" : nil,
                kind: .capsule(cap),
                position: pt,
                homePosition: pt,
                velocity: .zero,
                baseRadius: 22 + CGFloat(radiusScale),
                clusterCapsuleID: cap.id,
                isCruising: isCruising,
                pendingProposalCount: pendingCount,
                isPinned: pinnedPt != nil
            ))
        }

        // Optional peripheral Global hub only when explicitly toggled on
        var globalHubPosition = CGPoint(x: 0, y: capsuleRingRadius + 150)
        if showGlobal {
            if let pinnedGlobal = pinnedPositions[globalHubID] {
                globalHubPosition = pinnedGlobal
            }
            let globalCount = activeEntries.filter { $0.project == "global" }.count
            nodes.append(NeuralGraphNode(
                id: globalHubID,
                label: "通用记忆",
                subtitle: "\(globalCount) 条跨项目记忆",
                kind: .globalHub(entryCount: globalCount),
                position: globalHubPosition,
                homePosition: globalHubPosition,
                velocity: .zero,
                baseRadius: 15,
                clusterCapsuleID: nil,
                isCruising: false,
                pendingProposalCount: 0,
                isPinned: pinnedPositions[globalHubID] != nil
            ))
        }

        // 2. Repo Anchors & FACTS.md status
        if showRepos {
            struct RepoAgg {
                var displayName: String
                var facts: RepoFactsStatus?
                var capsuleIDs: [String] = []
            }
            var reposByKey: [String: RepoAgg] = [:]
            var orderedRepoKeys: [String] = []

            for cap in capsules {
                let factsByLower = Dictionary(
                    cap.repoFacts.map { ($0.repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0) },
                    uniquingKeysWith: { first, second in first.exists ? first : second }
                )
                for rawRepo in cap.repos {
                    let clean = rawRepo.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let key = clean.lowercased()
                    if reposByKey[key] == nil {
                        reposByKey[key] = RepoAgg(displayName: clean, facts: factsByLower[key], capsuleIDs: [cap.id])
                        orderedRepoKeys.append(key)
                    } else {
                        if !reposByKey[key]!.capsuleIDs.contains(cap.id) {
                            reposByKey[key]!.capsuleIDs.append(cap.id)
                        }
                        if reposByKey[key]!.facts?.exists != true, let candidate = factsByLower[key] {
                            reposByKey[key]!.facts = candidate
                        }
                    }
                }
            }

            var perCapsuleRepoIdx: [String: Int] = [:]
            for key in orderedRepoKeys {
                guard let agg = reposByKey[key] else { continue }
                let nodeID = "repo:\(key)"
                let centroid = averagePoint(for: agg.capsuleIDs, lookup: capsulePositions)
                let primaryID = agg.capsuleIDs.first
                let localIdx = primaryID.map { id -> Int in
                    let cur = perCapsuleRepoIdx[id, default: 0]
                    perCapsuleRepoIdx[id] = cur + 1
                    return cur
                } ?? 0

                let isBridge = agg.capsuleIDs.count > 1
                let pos: CGPoint
                if isBridge {
                    pos = jitteredPoint(centroid, seed: key, radius: 26)
                } else {
                    let baseAngle = (centroid == .zero ? -Double.pi * 0.25 : atan2(centroid.y, centroid.x))
                    let outAngle = baseAngle + Double(localIdx) * 0.62 - 0.52
                    pos = CGPoint(x: centroid.x + cos(outAngle) * 92, y: centroid.y + sin(outAngle) * 92)
                }

                nodes.append(NeuralGraphNode(
                    id: nodeID,
                    label: agg.displayName,
                    subtitle: agg.facts.map { $0.exists ? "\($0.lineCount)L" : "无 FACTS" },
                    kind: .repo(NeuralRepoNodePayload(
                        repo: agg.displayName,
                        factsStatus: agg.facts,
                        capsuleIDs: agg.capsuleIDs
                    )),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: 11.0,
                    clusterCapsuleID: isBridge ? nil : primaryID,
                    isCruising: false,
                    pendingProposalCount: 0
                ))

                for capID in agg.capsuleIDs {
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(capID)->\(nodeID)",
                        sourceID: "capsule:\(capID)",
                        targetID: nodeID,
                        kind: .capsuleToRepo,
                        restLength: isBridge ? 128 : 88,
                        stiffness: 0.075,
                        isBridge: isBridge
                    ))
                }
            }
        }

        // 3. Tool Micro-nodes (MCP & Skills)
        if showTools {
            struct ToolAgg {
                let kind: NeuralGraphToolKind
                let name: String
                let fullText: String
                var capsuleIDs: [String]
            }
            var toolsByKey: [String: ToolAgg] = [:]
            var orderedToolKeys: [String] = []

            for cap in capsules {
                for rawMCP in cap.mcps {
                    let clean = rawMCP.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let key = "mcp:\(clean.lowercased())"
                    if toolsByKey[key] == nil {
                        toolsByKey[key] = ToolAgg(kind: .mcp, name: clean, fullText: "MCP Server: \(clean)", capsuleIDs: [cap.id])
                        orderedToolKeys.append(key)
                    } else if !toolsByKey[key]!.capsuleIDs.contains(cap.id) {
                        toolsByKey[key]!.capsuleIDs.append(cap.id)
                    }
                }
                for rawSkill in cap.skillsAndRunbooks {
                    let clean = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let short = TaskSummaryContext.shortSkillTitle(from: clean)
                    let key = "skill:\(short.lowercased())"
                    if toolsByKey[key] == nil {
                        toolsByKey[key] = ToolAgg(kind: .skill, name: short, fullText: clean, capsuleIDs: [cap.id])
                        orderedToolKeys.append(key)
                    } else if !toolsByKey[key]!.capsuleIDs.contains(cap.id) {
                        toolsByKey[key]!.capsuleIDs.append(cap.id)
                    }
                }
            }

            var perCapsuleToolIdx: [String: Int] = [:]
            for key in orderedToolKeys {
                guard let agg = toolsByKey[key] else { continue }
                let centroid = averagePoint(for: agg.capsuleIDs, lookup: capsulePositions)
                let primaryID = agg.capsuleIDs.first
                let localIdx = primaryID.map { id -> Int in
                    let cur = perCapsuleToolIdx[id, default: 0]
                    perCapsuleToolIdx[id] = cur + 1
                    return cur
                } ?? 0

                let isBridge = agg.capsuleIDs.count > 1
                let pos: CGPoint
                if isBridge {
                    pos = jitteredPoint(centroid, seed: key, radius: 34)
                } else {
                    let baseAngle = (centroid == .zero ? Double.pi * 0.5 : atan2(centroid.y, centroid.x) + Double.pi * 0.65)
                    let angle = baseAngle + Double(localIdx) * 0.50
                    let dist: CGFloat = agg.kind == .mcp ? 68 : 80
                    pos = CGPoint(x: centroid.x + cos(angle) * dist, y: centroid.y + sin(angle) * dist)
                }

                nodes.append(NeuralGraphNode(
                    id: key,
                    label: agg.name,
                    subtitle: agg.kind == .mcp ? "MCP" : "Skill",
                    kind: .tool(NeuralToolNodePayload(
                        toolKind: agg.kind,
                        name: agg.name,
                        fullText: agg.fullText,
                        capsuleIDs: agg.capsuleIDs
                    )),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: agg.kind == .mcp ? 7.2 : 6.4,
                    clusterCapsuleID: isBridge ? nil : primaryID,
                    isCruising: false,
                    pendingProposalCount: 0
                ))

                for capID in agg.capsuleIDs {
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(capID)->\(key)",
                        sourceID: "capsule:\(capID)",
                        targetID: key,
                        kind: .capsuleToTool,
                        restLength: isBridge ? 116 : 68,
                        stiffness: 0.085,
                        isBridge: isBridge
                    ))
                }
            }
        }

        // 4. Synaptic Knowledge Nodes (Memory Entries — refined 3.2pt star dots)
        if showEntries {
            let capped = Array(activeEntries.prefix(maxEntries))
            var perClusterEntryIdx: [String: Int] = [:]

            for entry in capped {
                let nodeID = "entry:\(entry.id)"
                let matchedCapsules: [MemoryCapsule] = {
                    guard entry.project != "global" else { return [] }
                    let projKey = entry.project.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let sanitizedKey = MemoryMarkdownCodec.sanitizeProject(entry.project).lowercased()
                    var seen = Set<String>()
                    var list: [MemoryCapsule] = []
                    for cap in (capsuleBySanitizedProject[projKey] ?? []) + (capsuleBySanitizedProject[sanitizedKey] ?? []) {
                        if seen.insert(cap.id).inserted {
                            list.append(cap)
                        }
                    }
                    return list
                }()

                let pos: CGPoint
                let clusterID: String?
                if matchedCapsules.isEmpty {
                    guard showGlobal else { continue }
                    let idx = perClusterEntryIdx[globalHubID, default: 0]
                    perClusterEntryIdx[globalHubID] = idx + 1
                    let angle = Double(idx) * 2.39996
                    let r = 38.0 + sqrt(Double(idx + 1)) * 13.5
                    pos = CGPoint(x: globalHubPosition.x + cos(angle) * r, y: globalHubPosition.y + sin(angle) * r)
                    clusterID = nil
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(globalHubID)->\(entry.id)",
                        sourceID: globalHubID,
                        targetID: nodeID,
                        kind: .hubToEntry,
                        restLength: 64,
                        stiffness: 0.065
                    ))
                } else if matchedCapsules.count == 1, let cap = matchedCapsules.first {
                    let capPos = capsulePositions[cap.id] ?? .zero
                    let idx = perClusterEntryIdx[cap.id, default: 0]
                    perClusterEntryIdx[cap.id] = idx + 1
                    // Organic golden-angle spiral cluster around capsule instead of spiky fan
                    let baseAngle = (capPos == .zero ? 0.0 : atan2(capPos.y, capPos.x))
                    let spiralAngle = baseAngle + Double(idx) * 2.39996
                    let r: CGFloat = 68 + CGFloat(sqrt(Double(idx + 1))) * 16.5
                    pos = CGPoint(x: capPos.x + cos(spiralAngle) * r, y: capPos.y + sin(spiralAngle) * r)
                    clusterID = cap.id
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(cap.id)->\(entry.id)",
                        sourceID: "capsule:\(cap.id)",
                        targetID: nodeID,
                        kind: .capsuleToEntry,
                        restLength: min(145, 76 + CGFloat(idx / 6) * 14),
                        stiffness: 0.052
                    ))
                } else {
                    // Bridge node spanning multiple capsules
                    let capIDs = matchedCapsules.map(\.id)
                    let centroid = averagePoint(for: capIDs, lookup: capsulePositions)
                    let bridgeKey = capIDs.sorted().joined(separator: "+")
                    let idx = perClusterEntryIdx[bridgeKey, default: 0]
                    perClusterEntryIdx[bridgeKey] = idx + 1
                    let spreadAngle = Double(idx) * 2.39996
                    let spreadR = 16.0 + Double(idx) * 7.0
                    pos = CGPoint(
                        x: centroid.x + cos(spreadAngle) * spreadR,
                        y: centroid.y + sin(spreadAngle) * spreadR
                    )
                    clusterID = nil
                    for cap in matchedCapsules {
                        edges.append(NeuralGraphEdge(
                            id: "edge:\(cap.id)->\(entry.id)",
                            sourceID: "capsule:\(cap.id)",
                            targetID: nodeID,
                            kind: .capsuleToEntry,
                            restLength: 138,
                            stiffness: 0.048,
                            isBridge: true
                        ))
                    }
                }

                let compactLabel = String(entry.text.prefix(24)) + (entry.text.count > 24 ? "…" : "")
                nodes.append(NeuralGraphNode(
                    id: nodeID,
                    label: compactLabel,
                    subtitle: "\(entry.project) · \(entry.host)",
                    kind: .entry(entry),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: 3.3,
                    clusterCapsuleID: clusterID,
                    isCruising: false,
                    pendingProposalCount: 0
                ))
            }
        }

        var indexByID: [String: Int] = [:]
        for (idx, node) in nodes.enumerated() {
            indexByID[node.id] = idx
        }
        var adjacency: [String: Set<String>] = [:]
        for edge in edges {
            adjacency[edge.sourceID, default: []].insert(edge.targetID)
            adjacency[edge.targetID, default: []].insert(edge.sourceID)
        }

        let drawOrder = nodes.indices.sorted { lhs, rhs in
            let rank: (NeuralGraphNode) -> Int = { n in
                switch n.kind {
                case .entry: return 0
                case .tool: return 1
                case .repo: return 2
                case .globalHub: return 3
                case .capsule: return 4
                }
            }
            return rank(nodes[lhs]) < rank(nodes[rhs])
        }
        let labelOrder = nodes.indices.sorted { lhs, rhs in
            let prio: (NeuralGraphNode) -> Int = { n in
                switch n.kind {
                case .capsule: return 1
                case .globalHub: return 2
                case .repo: return 3
                case .tool: return 4
                case .entry: return 5
                }
            }
            return prio(nodes[lhs]) < prio(nodes[rhs])
        }

        var model = MemoryNeuralGraphModel(
            nodes: nodes,
            edges: edges,
            nodeIndexByID: indexByID,
            adjacency: adjacency,
            drawOrderIndices: drawOrder,
            baseLabelOrderIndices: labelOrder
        )
        if settleIterations > 0 {
            model.settle(iterations: settleIterations)
        }
        return model
    }

    mutating func updateLiveStatus(
        pendingProposalsByCapsule: [String: Int],
        cruisingCapsuleIDs: Set<String>
    ) {
        for idx in nodes.indices {
            guard case .capsule(let cap) = nodes[idx].kind else { continue }
            nodes[idx].pendingProposalCount = pendingProposalsByCapsule[cap.id] ?? 0
            nodes[idx].isCruising = cruisingCapsuleIDs.contains(cap.id)
        }
    }

    mutating func pinNode(id: String, at position: CGPoint) {
        guard let idx = nodeIndexByID[id] else { return }
        nodes[idx].position = position
        nodes[idx].homePosition = position
        nodes[idx].velocity = .zero
        nodes[idx].isPinned = true
    }

    mutating func settle(iterations: Int = 45) {
        for _ in 0..<iterations {
            _ = stepPhysics(pinnedNodeID: nil)
        }
        for idx in nodes.indices {
            nodes[idx].velocity = .zero
        }
    }

    /// Runs a single damped spring-repulsion relaxation step; returns total kinetic energy.
    @discardableResult
    mutating func stepPhysics(pinnedNodeID: String? = nil) -> CGFloat {
        let count = nodes.count
        guard count > 1 else { return 0 }
        var forces = Array(repeating: CGPoint.zero, count: count)

        // 1. Gentle bounded repulsion so neighboring micro-nodes separate cleanly
        for i in 0..<(count - 1) {
            let p1 = nodes[i].position
            let r1 = nodes[i].baseRadius
            for j in (i + 1)..<count {
                let p2 = nodes[j].position
                let dx = p2.x - p1.x
                let dy = p2.y - p1.y
                let distSq = dx * dx + dy * dy
                let minDist = (r1 + nodes[j].baseRadius + 18)
                if distSq > minDist * minDist * 6.5 {
                    continue
                }
                let softened = max(distSq, 140.0)
                let dist = sqrt(softened)
                let strength: CGFloat = (nodes[i].isCapsule || nodes[j].isCapsule) ? 720.0 : 220.0
                let mag = min(2.4, strength / softened)
                let fx = (dx / dist) * mag
                let fy = (dy / dist) * mag
                forces[i].x -= fx
                forces[i].y -= fy
                forces[j].x += fx
                forces[j].y += fy
            }
        }

        // 2. Spring attraction along edges
        for edge in edges {
            guard let i = nodeIndexByID[edge.sourceID],
                  let j = nodeIndexByID[edge.targetID] else { continue }
            let dx = nodes[j].position.x - nodes[i].position.x
            let dy = nodes[j].position.y - nodes[i].position.y
            let dist = max(1.0, hypot(dx, dy))
            let displacement = dist - edge.restLength
            let mag = displacement * edge.stiffness
            let fx = (dx / dist) * mag
            let fy = (dy / dist) * mag
            forces[i].x += fx
            forces[i].y += fy
            forces[j].x -= fx
            forces[j].y -= fy
        }

        // 3. Soft home tether for unpinned capsules; pinned capsules stay exactly where placed
        for i in 0..<count {
            let node = nodes[i]
            if node.isPinned || node.id == pinnedNodeID {
                continue
            }
            if node.id == Self.globalHubID {
                forces[i].x += (node.homePosition.x - node.position.x) * 0.08
                forces[i].y += (node.homePosition.y - node.position.y) * 0.08
            } else if node.isCapsule {
                forces[i].x += (node.homePosition.x - node.position.x) * 0.055
                forces[i].y += (node.homePosition.y - node.position.y) * 0.055
            } else {
                forces[i].x += -node.position.x * 0.0012
                forces[i].y += -node.position.y * 0.0012
            }
        }

        // 4. Velocity integration with strong damping & displacement clamp
        var energy: CGFloat = 0
        for i in 0..<count {
            if nodes[i].id == pinnedNodeID || (nodes[i].isPinned && (nodes[i].isCapsule || nodes[i].id == Self.globalHubID)) {
                nodes[i].velocity = .zero
                continue
            }
            var vx = (nodes[i].velocity.x + forces[i].x) * 0.78
            var vy = (nodes[i].velocity.y + forces[i].y) * 0.78
            let speed = hypot(vx, vy)
            if speed > 8.0 {
                vx = (vx / speed) * 8.0
                vy = (vy / speed) * 8.0
            }
            nodes[i].velocity = CGPoint(x: vx, y: vy)
            nodes[i].position.x += vx
            nodes[i].position.y += vy
            energy += speed * speed
        }
        return energy
    }

    private static func averagePoint(for capsuleIDs: [String], lookup: [String: CGPoint]) -> CGPoint {
        let pts = capsuleIDs.compactMap { lookup[$0] }
        guard !pts.isEmpty else { return .zero }
        let sum = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(pts.count), y: sum.y / CGFloat(pts.count))
    }

    private static func jitteredPoint(_ base: CGPoint, seed: String, radius: CGFloat) -> CGPoint {
        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let angle = Double(hash % 360) * Double.pi / 180.0
        return CGPoint(x: base.x + cos(angle) * radius, y: base.y + sin(angle) * radius)
    }
}

// MARK: - Selected Graph Target

enum MemoryGraphSelection: Equatable, Sendable {
    case capsule(id: String)
    case newCapsule
    case entry(id: String)
    case repo(repoName: String, capsuleIDs: [String])
    case tool(nodeID: String)

    var nodeID: String? {
        switch self {
        case .capsule(let id): return "capsule:\(id)"
        case .newCapsule: return nil
        case .entry(let id): return "entry:\(id)"
        case .repo(let name, _): return "repo:\(name.lowercased())"
        case .tool(let nodeID): return nodeID
        }
    }
}

// MARK: - Persistent Custom Capsule Positions

private enum MemoryGraphLayoutStore {
    private static let key = "loop.memory.graph.pinnedPositions.v1"

    static func load() -> [String: CGPoint] {
        guard let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] else {
            return [:]
        }
        var out: [String: CGPoint] = [:]
        for (id, pair) in raw where pair.count == 2 {
            let x = CGFloat(pair[0])
            let y = CGFloat(pair[1])
            if x.isFinite && y.isFinite {
                out[id] = CGPoint(x: x, y: y)
            }
        }
        return out
    }

    static func save(_ positions: [String: CGPoint]) {
        var dict: [String: [Double]] = [:]
        for (id, pt) in positions where pt.x.isFinite && pt.y.isFinite {
            dict[id] = [Double(pt.x), Double(pt.y)]
        }
        UserDefaults.standard.set(dict, forKey: key)
    }
}

// MARK: - Neural Memory Graph Canvas View

struct MemoryNeuralGraphView: View {
    static let minZoom: CGFloat = 0.30
    static let maxZoom: CGFloat = 4.00

    @MainActor private static var validatedSymbolCache: [String: String] = [:]

    private static let decisionsNormalGradient = Gradient(colors: [
        DS.Palette.accent.opacity(0.16),
        DS.Palette.accent.opacity(0.36)
    ])
    private static let decisionsBridgeGradient = Gradient(colors: [
        DS.Palette.accent.opacity(0.42),
        DS.Palette.accent.opacity(0.62)
    ])
    private static let decisionsEmphasizedGradient = Gradient(colors: [
        DS.Palette.accent.opacity(0.50),
        DS.Palette.accent.opacity(0.82)
    ])
    private static let researchNormalGradient = Gradient(colors: [
        DS.Palette.synthetic.opacity(0.16),
        DS.Palette.synthetic.opacity(0.36)
    ])
    private static let researchBridgeGradient = Gradient(colors: [
        DS.Palette.synthetic.opacity(0.42),
        DS.Palette.synthetic.opacity(0.62)
    ])
    private static let researchEmphasizedGradient = Gradient(colors: [
        DS.Palette.synthetic.opacity(0.50),
        DS.Palette.synthetic.opacity(0.82)
    ])

    static func shouldAnimateTimeline(
        cruisingCapsuleIDs: Set<String>,
        isSyncPulsing: Bool
    ) -> Bool {
        !cruisingCapsuleIDs.isEmpty || isSyncPulsing
    }

    let capsules: [MemoryCapsule]
    let entries: [MemoryEntryItem]
    let pendingProposalsByCapsule: [String: Int]
    let cruisingCapsuleIDs: Set<String>
    let searchText: String
    let lastSyncDate: Date?
    @Binding var selection: MemoryGraphSelection?
    var onEditEntry: ((MemoryEntryItem, String) async -> Bool)? = nil
    var onDeleteEntry: ((MemoryEntryItem) async -> Void)? = nil
    var onOpenTask: ((String) -> Void)? = nil
    var onCopyText: ((String, String) -> Void)? = nil
    var onSearchMatchCountChanged: ((Int) -> Void)? = nil

    @State private var graph = MemoryNeuralGraphModel(nodes: [], edges: [], nodeIndexByID: [:], adjacency: [:])
    @State private var cachedSearchMatchedIDs: Set<String> = []
    @State private var showRepos = true
    @State private var showTools = true
    @State private var showEntries = true
    @State private var showGlobal = false

    @State private var pinnedPositions: [String: CGPoint] = MemoryGraphLayoutStore.load()
    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize?
    @State private var zoomScale: CGFloat = 1.0
    @State private var magnifyBaseScale: CGFloat?

    @State private var hoveredNodeID: String?
    @State private var lastHoverPoint = CGPoint(x: -9_999, y: -9_999)
    @State private var draggedNodeID: String?
    @State private var isDraggingActive = false
    @State private var lastEmptyTapDate: Date = .distantPast
    @State private var physicsActive = false
    @State private var isSyncPulsing = false
    @State private var syncPulseResetTask: Task<Void, Never>?
    @State private var canvasSize: CGSize = CGSize(width: 900, height: 600)
    @State private var hasAutoFitted = false

    private var structuralTopologySignature: String {
        let capSig = capsules.map {
            "\($0.id):\($0.origin.rawValue):\($0.useCount):\($0.repos.count):\($0.memoryProjects.count):\($0.mcps.count):\($0.skillsAndRunbooks.count):\($0.repoFacts.filter(\.exists).count)"
        }.joined(separator: "|")
        let entrySig = entries.prefix(120).map { "\($0.id):\($0.project):\($0.bucket.rawValue)" }.joined(separator: ",")
        return "\(capSig)#\(entrySig)#\(showRepos)#\(showTools)#\(showEntries)#\(showGlobal)"
    }

    private var liveStatusSignature: String {
        let propSig = pendingProposalsByCapsule.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        let cruiseSig = cruisingCapsuleIDs.sorted().joined(separator: ",")
        return "\(propSig)#\(cruiseSig)"
    }

    private var shouldAnimatePulse: Bool {
        Self.shouldAnimateTimeline(
            cruisingCapsuleIDs: cruisingCapsuleIDs,
            isSyncPulsing: isSyncPulsing
        )
    }

    private var focusedNodeIDs: Set<String>? {
        guard let target = selection?.nodeID else { return nil }
        var set = graph.neighbors(of: target)
        set.insert(target)
        return set
    }

    private var selectedEntryAndPosition: (entry: MemoryEntryItem, screenPt: CGPoint)? {
        guard case .entry(let entryID) = selection,
              let node = graph.node(for: "entry:\(entryID)"),
              case .entry(let entry) = node.kind else {
            return nil
        }
        return (entry, screenPoint(for: node.position, in: canvasSize))
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                let size = geo.size
                ZStack(alignment: .topLeading) {
                    SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimatePulse)) { timeline in
                        Canvas { context, canvasSize in
                            drawDotGrid(context: &context, size: canvasSize)
                            drawEdges(context: &context, size: canvasSize, time: timeline.date.timeIntervalSinceReferenceDate)
                            drawNodes(context: &context, size: canvasSize, time: timeline.date.timeIntervalSinceReferenceDate)
                        } symbols: {
                            ForEach(capsules) { cap in
                                Image(systemName: Self.validatedSymbol(cap.icon))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(capsuleIconColor(for: cap))
                                    .tag("capsule-icon:\(cap.id)")
                            }
                            Image(systemName: "globe")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .tag("hub-icon:global")
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let pt):
                            guard !isDraggingActive else { return }
                            if hypot(pt.x - lastHoverPoint.x, pt.y - lastHoverPoint.y) >= 2.0 {
                                lastHoverPoint = pt
                                let hit = hitTestNode(at: pt, size: size)
                                if hoveredNodeID != hit {
                                    hoveredNodeID = hit
                                }
                            }
                        case .ended:
                            lastHoverPoint = CGPoint(x: -9_999, y: -9_999)
                            if hoveredNodeID != nil {
                                hoveredNodeID = nil
                            }
                        }
                    }
                    .gesture(unifiedPointerGesture(in: size))
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let base = magnifyBaseScale ?? zoomScale
                                magnifyBaseScale = base
                                zoomScale = min(Self.maxZoom, max(Self.minZoom, base * value))
                            }
                            .onEnded { _ in
                                magnifyBaseScale = nil
                            }
                    )
                    .background(
                        ScrollWheelZoomCatcher { deltaY, localPt in
                            zoomAround(anchor: localPt, deltaY: deltaY, size: size)
                        }
                    )
                    .onAppear {
                        canvasSize = size
                        if !hasAutoFitted && !graph.nodes.isEmpty {
                            fitToViewport(size: size, animated: false)
                            hasAutoFitted = true
                        }
                    }
                    .onChange(of: size) {
                        canvasSize = size
                    }

                    // In-place floating memory bubble directly beside clicked entry dot
                    if let active = selectedEntryAndPosition {
                        let bubbleWidth: CGFloat = 296
                        let bubbleHeight: CGFloat = 172
                        let anchor = clampedBubbleOrigin(
                            for: active.screenPt,
                            bubbleSize: CGSize(width: bubbleWidth, height: bubbleHeight),
                            in: size
                        )
                        MemoryEntryBubbleCard(
                            entry: active.entry,
                            onEdit: onEditEntry,
                            onDelete: { entry in
                                await onDeleteEntry?(entry)
                                await MainActor.run {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        selection = nil
                                    }
                                }
                            },
                            onOpenTask: onOpenTask,
                            onCopy: onCopyText,
                            onClose: {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    selection = nil
                                }
                            }
                        )
                        .frame(width: bubbleWidth)
                        .position(x: anchor.x + bubbleWidth * 0.5, y: anchor.y + bubbleHeight * 0.5)
                        .transition(.scale(scale: 0.94, anchor: .center).combined(with: .opacity))
                        .zIndex(20)
                    }
                }
            }

            // Floating HUD pills
            VStack {
                if let hoveredID = hoveredNodeID,
                   hoveredID != selection?.nodeID,
                   let node = graph.node(for: hoveredID) {
                    HStack {
                        hoverBadge(for: node)
                        Spacer()
                    }
                    .padding(.top, 14)
                    .padding(.horizontal, 18)
                    .allowsHitTesting(false)
                }
                Spacer()
                HStack(alignment: .bottom) {
                    bottomLeftLayerPill
                    Spacer(minLength: 12)
                    bottomRightControlPill
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
        }
        .background(DS.Palette.surface)
        .onAppear {
            rebuildGraph(preserveExistingPositions: false)
            if canvasSize.width > 100 && !hasAutoFitted {
                fitToViewport(size: canvasSize, animated: false)
                hasAutoFitted = true
            }
        }
        .onDisappear {
            syncPulseResetTask?.cancel()
            syncPulseResetTask = nil
            isSyncPulsing = false
            physicsActive = false
        }
        .onChange(of: structuralTopologySignature) {
            rebuildGraph(preserveExistingPositions: true)
        }
        .onChange(of: liveStatusSignature) {
            graph.updateLiveStatus(
                pendingProposalsByCapsule: pendingProposalsByCapsule,
                cruisingCapsuleIDs: cruisingCapsuleIDs
            )
        }
        .onChange(of: searchText) {
            refreshSearchMatches(in: graph)
        }
        .onChange(of: lastSyncDate) { oldValue, newValue in
            guard oldValue != nil, let newValue, newValue != oldValue else { return }
            triggerShortSyncPulse()
        }
        .task(id: physicsActive) {
            guard physicsActive else { return }
            while physicsActive && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_000_000)
                if Task.isCancelled { break }
                let energy = graph.stepPhysics(pinnedNodeID: draggedNodeID)
                if energy < 0.035 && draggedNodeID == nil {
                    physicsActive = false
                }
            }
        }
    }

    // MARK: - Graph Lifecycle & Coordinate Transforms

    private func triggerShortSyncPulse() {
        syncPulseResetTask?.cancel()
        isSyncPulsing = true
        syncPulseResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            isSyncPulsing = false
        }
    }

    private func refreshSearchMatches(in model: MemoryNeuralGraphModel) {
        let matches = model.matchingNodeIDs(for: searchText)
        if cachedSearchMatchedIDs != matches {
            cachedSearchMatchedIDs = matches
        }
        onSearchMatchCountChanged?(matches.count)
    }

    private func rebuildGraph(preserveExistingPositions: Bool) {
        let oldPositions = preserveExistingPositions
            ? Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.position) })
            : [:]
        var built = MemoryNeuralGraphModel.build(
            capsules: capsules,
            entries: entries,
            pendingProposalsByCapsule: pendingProposalsByCapsule,
            cruisingCapsuleIDs: cruisingCapsuleIDs,
            pinnedPositions: pinnedPositions,
            showRepos: showRepos,
            showTools: showTools,
            showEntries: showEntries,
            showGlobal: showGlobal,
            settleIterations: preserveExistingPositions ? 14 : 48
        )
        var needsPhysicsWake = false
        if !oldPositions.isEmpty {
            for idx in built.nodes.indices {
                let id = built.nodes[idx].id
                if let pinned = pinnedPositions[id] {
                    built.nodes[idx].position = pinned
                    built.nodes[idx].homePosition = pinned
                    built.nodes[idx].isPinned = true
                } else if let prev = oldPositions[id] {
                    built.nodes[idx].position = prev
                } else {
                    needsPhysicsWake = true
                }
            }
            if oldPositions.count != built.nodes.count {
                needsPhysicsWake = true
            }
        }
        graph = built
        refreshSearchMatches(in: built)
        if needsPhysicsWake {
            physicsActive = true
        }
    }

    private func screenPoint(for graphPoint: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: size.width * 0.5 + panOffset.width + graphPoint.x * zoomScale,
            y: size.height * 0.5 + panOffset.height + graphPoint.y * zoomScale
        )
    }

    private func graphPoint(for screenPoint: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: (screenPoint.x - size.width * 0.5 - panOffset.width) / max(0.01, zoomScale),
            y: (screenPoint.y - size.height * 0.5 - panOffset.height) / max(0.01, zoomScale)
        )
    }

    private func visualRadius(for node: NeuralGraphNode) -> CGFloat {
        switch node.kind {
        case .entry:
            // Sublinear growth so memory dots stay crisp & delicate even at 400% zoom
            return node.baseRadius * pow(max(0.45, zoomScale), 0.28)
        case .tool:
            return node.baseRadius * pow(max(0.50, zoomScale), 0.34)
        case .repo:
            return node.baseRadius * pow(max(0.55, zoomScale), 0.38)
        case .capsule, .globalHub:
            return node.baseRadius * pow(max(0.60, zoomScale), 0.36)
        }
    }

    /// Screen-pixel hit testing so adjacent memory dots never steal clicks at high zoom.
    private func hitTestNode(at screenPt: CGPoint, size: CGSize) -> String? {
        var bestID: String?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for node in graph.nodes {
            let pt = screenPoint(for: node.position, in: size)
            let vr = visualRadius(for: node)
            let hitR: CGFloat = node.isEntry ? max(9.5, vr + 5.5) : max(12.0, vr + 5.0)
            let dist = hypot(pt.x - screenPt.x, pt.y - screenPt.y)
            if dist <= hitR && dist < bestDist {
                bestDist = dist
                bestID = node.id
            }
        }
        return bestID
    }

    private func zoomAround(anchor: CGPoint, deltaY: CGFloat, size: CGSize) {
        let factor = 1.0 + deltaY * 0.0085
        let clamped = min(Self.maxZoom, max(Self.minZoom, zoomScale * factor))
        guard abs(clamped - zoomScale) > 0.0005 else { return }
        let gp = graphPoint(for: anchor, in: size)
        zoomScale = clamped
        panOffset = CGSize(
            width: anchor.x - size.width * 0.5 - gp.x * clamped,
            height: anchor.y - size.height * 0.5 - gp.y * clamped
        )
    }

    private func fitToViewport(size: CGSize, animated: Bool = true) {
        guard !graph.nodes.isEmpty, size.width > 80, size.height > 80 else {
            panOffset = .zero
            zoomScale = 1.0
            return
        }
        let bbox = graph.boundingBox()
        let padX: CGFloat = 90
        let padY: CGFloat = 96
        let usableW = max(120, size.width - padX * 2)
        let usableH = max(120, size.height - padY * 2)
        let targetScale = min(1.35, max(0.45, min(usableW / max(1, bbox.width), usableH / max(1, bbox.height))))
        let targetOffset = CGSize(
            width: -bbox.midX * targetScale,
            height: -bbox.midY * targetScale
        )
        if animated {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                zoomScale = targetScale
                panOffset = targetOffset
            }
        } else {
            zoomScale = targetScale
            panOffset = targetOffset
        }
    }

    /// Unified single pointer gesture: zero conflict between node click, node drag, and canvas pan.
    private func unifiedPointerGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let dist = hypot(value.translation.width, value.translation.height)
                if !isDraggingActive && dist >= 4 {
                    isDraggingActive = true
                    if let hitID = hitTestNode(at: value.startLocation, size: size) {
                        draggedNodeID = hitID
                        physicsActive = true
                    } else {
                        dragBaseOffset = panOffset
                    }
                }
                guard isDraggingActive else { return }

                if let activeID = draggedNodeID, let idx = graph.nodeIndexByID[activeID] {
                    let gp = graphPoint(for: value.location, in: size)
                    graph.nodes[idx].position = gp
                    graph.nodes[idx].velocity = .zero
                    if graph.nodes[idx].isCapsule || activeID == MemoryNeuralGraphModel.globalHubID {
                        graph.nodes[idx].homePosition = gp
                        graph.nodes[idx].isPinned = true
                    }
                    if !physicsActive { physicsActive = true }
                } else if let base = dragBaseOffset {
                    panOffset = CGSize(
                        width: base.width + value.translation.width,
                        height: base.height + value.translation.height
                    )
                }
            }
            .onEnded { value in
                if isDraggingActive {
                    if let activeID = draggedNodeID, let node = graph.node(for: activeID),
                       (node.isCapsule || activeID == MemoryNeuralGraphModel.globalHubID) {
                        pinnedPositions[activeID] = node.position
                        MemoryGraphLayoutStore.save(pinnedPositions)
                    }
                } else {
                    handleTap(at: value.location, size: size)
                }
                isDraggingActive = false
                draggedNodeID = nil
                dragBaseOffset = nil
            }
    }

    private func handleTap(at pt: CGPoint, size: CGSize) {
        guard let hitID = hitTestNode(at: pt, size: size),
              let node = graph.node(for: hitID) else {
            let now = Date()
            if now.timeIntervalSince(lastEmptyTapDate) < 0.30 {
                fitToViewport(size: size, animated: true)
                lastEmptyTapDate = .distantPast
            } else {
                lastEmptyTapDate = now
                withAnimation(.easeOut(duration: 0.16)) {
                    selection = nil
                }
            }
            return
        }
        lastEmptyTapDate = .distantPast
        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            switch node.kind {
            case .capsule(let cap):
                selection = .capsule(id: cap.id)
            case .entry(let entry):
                if selection == .entry(id: entry.id) {
                    selection = nil
                } else {
                    selection = .entry(id: entry.id)
                }
            case .repo(let payload):
                selection = .repo(repoName: payload.repo, capsuleIDs: payload.capsuleIDs)
            case .tool:
                selection = .tool(nodeID: node.id)
            case .globalHub:
                selection = nil
            }
        }
    }

    private func clampedBubbleOrigin(
        for pt: CGPoint,
        bubbleSize: CGSize,
        in canvasSize: CGSize
    ) -> CGPoint {
        let margin: CGFloat = 14
        let offset: CGFloat = 16
        var x = pt.x + offset
        if x + bubbleSize.width + margin > canvasSize.width {
            x = pt.x - bubbleSize.width - offset
        }
        x = max(margin, min(canvasSize.width - bubbleSize.width - margin, x))

        var y = pt.y - bubbleSize.height * 0.42
        let bottomReserved: CGFloat = 62
        y = max(margin, min(canvasSize.height - bubbleSize.height - bottomReserved, y))
        return CGPoint(x: x, y: y)
    }

    // MARK: - Canvas Drawing

    private func drawDotGrid(context: inout GraphicsContext, size: CGSize) {
        let rawSpacing = 28 * zoomScale
        let spacing = rawSpacing < 14 ? rawSpacing * 2 : (rawSpacing > 64 ? rawSpacing * 0.5 : rawSpacing)
        let originX = (size.width * 0.5 + panOffset.width).truncatingRemainder(dividingBy: spacing)
        let originY = (size.height * 0.5 + panOffset.height).truncatingRemainder(dividingBy: spacing)
        let dotColor = DS.Palette.border.opacity(0.55)
        var path = Path()
        var x = originX < 0 ? originX + spacing : originX
        while x < size.width {
            var y = originY < 0 ? originY + spacing : originY
            while y < size.height {
                path.addEllipse(in: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5))
                y += spacing
            }
            x += spacing
        }
        context.fill(path, with: .color(dotColor))
    }

    private func synapticGradient(for target: NeuralGraphNode, isEmphasized: Bool, isBridge: Bool) -> Gradient {
        let isResearch: Bool = {
            if case .entry(let e) = target.kind { return e.bucket == .research }
            return false
        }()
        if isResearch {
            if isEmphasized { return Self.researchEmphasizedGradient }
            return isBridge ? Self.researchBridgeGradient : Self.researchNormalGradient
        }
        if isEmphasized { return Self.decisionsEmphasizedGradient }
        return isBridge ? Self.decisionsBridgeGradient : Self.decisionsNormalGradient
    }

    private func drawEdges(context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let focus = focusedNodeIDs
        let activeSearch = cachedSearchMatchedIDs
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let selectedCenter = selection?.nodeID
        let hoveredCenter = hoveredNodeID
        let pulseActive = shouldAnimatePulse

        for (edgeIdx, edge) in graph.edges.enumerated() {
            guard let source = graph.node(for: edge.sourceID),
                  let target = graph.node(for: edge.targetID) else { continue }
            let p1 = screenPoint(for: source.position, in: size)
            let p2 = screenPoint(for: target.position, in: size)
            let control = bezierControlPoint(p1: p1, p2: p2, seed: edge.id)

            let isSelectedEdge: Bool = {
                guard let center = selectedCenter else { return true }
                return edge.sourceID == center || edge.targetID == center
            }()
            let isHoveredEdge: Bool = {
                guard let hover = hoveredCenter else { return false }
                return edge.sourceID == hover || edge.targetID == hover
            }()
            let isEmphasizedEdge = (focus != nil && isSelectedEdge) || isHoveredEdge
            let matchesSearch = !isSearching
                || activeSearch.contains(edge.sourceID)
                || activeSearch.contains(edge.targetID)

            let strokeColor: Color = {
                switch edge.kind {
                case .hubToCapsule:
                    return DS.Palette.border
                case .capsuleToEntry, .hubToEntry:
                    if case .entry(let e) = target.kind {
                        return entryBucketColor(e.bucket)
                    }
                    return DS.Palette.accent
                case .capsuleToRepo:
                    return DS.Palette.success
                case .capsuleToTool:
                    return DS.Palette.textTertiary
                }
            }()

            var bezier = Path()
            bezier.move(to: p1)
            bezier.addQuadCurve(to: p2, control: control)

            let isDimmed = (focus != nil && !isSelectedEdge) || (isSearching && !matchesSearch && focus == nil)
            let lineWidth: CGFloat = {
                if isEmphasizedEdge { return edge.isBridge ? 1.65 : 1.35 }
                if edge.isBridge { return 1.15 }
                if edge.kind == .capsuleToEntry || edge.kind == .hubToEntry { return 0.78 }
                return 0.95
            }()

            if isDimmed && !isHoveredEdge {
                context.stroke(
                    bezier,
                    with: .color(strokeColor.opacity(0.09)),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            } else if edge.kind == .capsuleToEntry || edge.kind == .hubToEntry {
                let gradient = synapticGradient(for: target, isEmphasized: isEmphasizedEdge, isBridge: edge.isBridge)
                context.stroke(
                    bezier,
                    with: .linearGradient(gradient, startPoint: p1, endPoint: p2),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            } else {
                let alpha: Double = {
                    if isEmphasizedEdge { return 0.72 }
                    if edge.isBridge { return 0.56 }
                    switch edge.kind {
                    case .capsuleToRepo: return 0.38
                    case .capsuleToTool: return 0.28
                    default: return 0.24
                    }
                }()
                context.stroke(
                    bezier,
                    with: .color(strokeColor.opacity(alpha)),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            }

            // Subtle synaptic signal dot gliding along active cruise / sync edges
            if pulseActive && !isDimmed && (source.isCruising || isSyncPulsing) && edge.kind != .hubToCapsule {
                let speed = source.isCruising ? 0.55 : 0.75
                let phase = (time * speed + Double(edgeIdx) * 0.19).truncatingRemainder(dividingBy: 1.0)
                let pt = quadBezierPoint(p1: p1, control: control, p2: p2, t: CGFloat(phase))
                let dotRect = CGRect(x: pt.x - 1.9, y: pt.y - 1.9, width: 3.8, height: 3.8)
                context.fill(Path(ellipseIn: dotRect), with: .color(strokeColor.opacity(0.85)))
            }
        }
    }

    private func drawNodes(context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let focus = focusedNodeIDs
        let activeSearch = cachedSearchMatchedIDs
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let selectedID = selection?.nodeID

        let drawIndices = graph.drawOrderIndices.count == graph.nodes.count
            ? graph.drawOrderIndices
            : Array(graph.nodes.indices)

        // Track label rects to prevent any overlapping text clutter
        var placedLabels: [CGRect] = []

        // First pass: draw all node shapes
        for idx in drawIndices {
            let node = graph.nodes[idx]
            let pt = screenPoint(for: node.position, in: size)
            let r = visualRadius(for: node)
            let isSelected = (node.id == selectedID)
            let isHovered = (node.id == hoveredNodeID)
            let isMatch = activeSearch.contains(node.id)

            let alpha: Double = {
                if let focus {
                    return focus.contains(node.id) ? 1.0 : 0.18
                }
                if isSearching {
                    return isMatch ? 1.0 : 0.20
                }
                return 1.0
            }()

            var nodeContext = context
            nodeContext.opacity = alpha

            switch node.kind {
            case .capsule(let cap):
                drawCapsuleNode(
                    context: &nodeContext,
                    node: node,
                    capsule: cap,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch,
                    time: time
                )
            case .globalHub:
                drawGlobalHubNode(context: &nodeContext, at: pt, radius: r, isHovered: isHovered)
            case .entry(let entry):
                drawEntryNode(
                    context: &nodeContext,
                    entry: entry,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            case .repo(let payload):
                drawRepoNode(
                    context: &nodeContext,
                    payload: payload,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            case .tool(let payload):
                drawToolNode(
                    context: &nodeContext,
                    payload: payload,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            }
        }

        // Second pass: semantic zoom (LOD) labels with collision avoidance
        // Priority: hovered/selected > capsules > repos > tools (>115%) > entries (>195%)
        let baseLabelIndices = graph.baseLabelOrderIndices.count == graph.nodes.count
            ? graph.baseLabelOrderIndices
            : Array(graph.nodes.indices)
        var prioritizedLabelIndices: [Int] = []
        prioritizedLabelIndices.reserveCapacity(baseLabelIndices.count)
        for idx in baseLabelIndices {
            let id = graph.nodes[idx].id
            if id == hoveredNodeID || id == selectedID {
                prioritizedLabelIndices.append(idx)
            }
        }
        for idx in baseLabelIndices {
            let id = graph.nodes[idx].id
            if id != hoveredNodeID && id != selectedID {
                prioritizedLabelIndices.append(idx)
            }
        }

        for idx in prioritizedLabelIndices {
            let node = graph.nodes[idx]
            let isPriority = (node.id == hoveredNodeID || node.id == selectedID || activeSearch.contains(node.id))
            let pt = screenPoint(for: node.position, in: size)
            let r = visualRadius(for: node)

            let alpha: Double = {
                if let focus {
                    return focus.contains(node.id) ? 1.0 : 0.14
                }
                if isSearching {
                    return activeSearch.contains(node.id) ? 1.0 : 0.16
                }
                return 1.0
            }()

            var labelContext = context
            labelContext.opacity = alpha

            switch node.kind {
            case .capsule(let cap):
                let rect = estimatedLabelRect(text: cap.name, centerX: pt.x, centerY: pt.y + r + 11, fontSize: 11)
                placedLabels.append(rect)
                let titleText = Text(cap.name)
                    .font(SwiftUI.Font.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                labelContext.draw(titleText, at: CGPoint(x: pt.x, y: pt.y + r + 11), anchor: .center)

            case .globalHub:
                let rect = estimatedLabelRect(text: node.label, centerX: pt.x, centerY: pt.y + r + 10, fontSize: 9.5)
                if isPriority || !collides(rect, with: placedLabels) {
                    placedLabels.append(rect)
                    let label = Text(node.label)
                        .font(SwiftUI.Font.system(size: 9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.textSecondary)
                    labelContext.draw(label, at: CGPoint(x: pt.x, y: pt.y + r + 10), anchor: .center)
                }

            case .repo(let payload):
                guard isPriority || zoomScale >= 0.72 else { continue }
                let labelY = pt.y + r + 11.5
                let display = (zoomScale >= 1.30 && payload.factsStatus?.exists == true)
                    ? "\(payload.repo) · \(payload.factsStatus?.lineCount ?? 0)L"
                    : payload.repo
                let rect = estimatedLabelRect(text: display, centerX: pt.x, centerY: labelY, fontSize: 9)
                if isPriority || !collides(rect, with: placedLabels) {
                    placedLabels.append(rect)
                    let label = Text(display)
                        .font(SwiftUI.Font.system(size: 9, weight: isPriority ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(DS.Palette.textSecondary)
                    labelContext.draw(label, at: CGPoint(x: pt.x, y: labelY), anchor: .center)
                }

            case .tool(let payload):
                guard isPriority || zoomScale >= 1.15 else { continue }
                let short = String(payload.name.prefix(14))
                let labelY = pt.y + r + 9
                let rect = estimatedLabelRect(text: short, centerX: pt.x, centerY: labelY, fontSize: 8.5)
                if isPriority || !collides(rect, with: placedLabels) {
                    placedLabels.append(rect)
                    let label = Text(short)
                        .font(SwiftUI.Font.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(DS.Palette.textTertiary)
                    labelContext.draw(label, at: CGPoint(x: pt.x, y: labelY), anchor: .center)
                }

            case .entry(let entry):
                // Semantic zoom: reveal concise memory snippets when zoomed in >= 195%
                guard zoomScale >= 1.95 || activeSearch.contains(node.id) else { continue }
                let short = String(entry.text.prefix(16)) + (entry.text.count > 16 ? "…" : "")
                let labelY = pt.y + r + 8.5
                let rect = estimatedLabelRect(text: short, centerX: pt.x, centerY: labelY, fontSize: 8.5)
                if !collides(rect, with: placedLabels) {
                    placedLabels.append(rect)
                    let label = Text(short)
                        .font(SwiftUI.Font.system(size: 8.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                    labelContext.draw(label, at: CGPoint(x: pt.x, y: labelY), anchor: .center)
                }
            }
        }
    }

    private func estimatedLabelRect(text: String, centerX: CGFloat, centerY: CGFloat, fontSize: CGFloat) -> CGRect {
        // Approximate CJK & ASCII width generously to prevent overlap
        let width = text.reduce(CGFloat(0)) { acc, ch in
            acc + (ch.isASCII ? fontSize * 0.62 : fontSize * 1.08)
        } + 8
        let height = fontSize + 5
        return CGRect(x: centerX - width * 0.5, y: centerY - height * 0.5, width: width, height: height)
    }

    private func collides(_ rect: CGRect, with existing: [CGRect]) -> Bool {
        for other in existing where rect.intersects(other) {
            return true
        }
        return false
    }

    private func drawCapsuleNode(
        context: inout GraphicsContext,
        node: NeuralGraphNode,
        capsule: MemoryCapsule,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool,
        time: TimeInterval
    ) {
        let accent = capsuleAccentColor(for: capsule)
        let drawR = isHovered ? r * 1.09 : r

        // Concentric pulse ripples while actively cruising; static ambient ring when holding pending proposals
        if node.isCruising {
            let period = 1.8
            for ringIdx in 0..<2 {
                let p = ((time / period) + Double(ringIdx) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let ringR = drawR + CGFloat(p) * 24.0
                let ringAlpha = (1.0 - p) * 0.40
                let ringRect = CGRect(x: pt.x - ringR, y: pt.y - ringR, width: ringR * 2, height: ringR * 2)
                context.stroke(Path(ellipseIn: ringRect), with: .color(accent.opacity(ringAlpha)), lineWidth: 1.2)
            }
        } else if node.pendingProposalCount > 0 {
            let ringR = drawR + 8.5
            let ringRect = CGRect(x: pt.x - ringR, y: pt.y - ringR, width: ringR * 2, height: ringR * 2)
            context.stroke(Path(ellipseIn: ringRect), with: .color(accent.opacity(0.24)), lineWidth: 1.1)
        }

        // Soft breathing halo scaled by useCount
        let haloR = drawR + (isSelected || isHovered ? 10 : 6)
        let haloRect = CGRect(x: pt.x - haloR, y: pt.y - haloR, width: haloR * 2, height: haloR * 2)
        context.fill(Path(ellipseIn: haloRect), with: .color(accent.opacity(isSelected ? 0.20 : (isHovered ? 0.15 : 0.08))))

        // Auto capsule dashed outer ring
        if capsule.origin == .auto {
            let autoR = drawR + 4.5
            let autoRect = CGRect(x: pt.x - autoR, y: pt.y - autoR, width: autoR * 2, height: autoR * 2)
            context.stroke(
                Path(ellipseIn: autoRect),
                with: .color(DS.Palette.warning.opacity(0.75)),
                style: StrokeStyle(lineWidth: 1.2, dash: [3.5, 3])
            )
        }

        // Core disc
        let coreRect = CGRect(x: pt.x - drawR, y: pt.y - drawR, width: drawR * 2, height: drawR * 2)
        context.fill(Path(ellipseIn: coreRect), with: .color(DS.Palette.surface))
        context.fill(Path(ellipseIn: coreRect), with: .color(accent.opacity(isSelected ? 0.22 : (isHovered ? 0.17 : 0.11))))
        context.stroke(
            Path(ellipseIn: coreRect),
            with: .color(isSelected || isSearchMatch || isHovered ? accent : accent.opacity(0.58)),
            lineWidth: isSelected || isSearchMatch ? 2.1 : (isHovered ? 1.8 : 1.35)
        )

        if let symbol = context.resolveSymbol(id: "capsule-icon:\(capsule.id)") {
            context.draw(symbol, at: pt)
        }

        if capsule.useCount > 0 {
            let badgeText = Text("\(capsule.useCount)")
                .font(SwiftUI.Font.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
            let bx = pt.x + drawR * 0.72
            let by = pt.y - drawR * 0.72
            let badgeRect = CGRect(x: bx - 9, y: by - 7.5, width: 18, height: 15)
            context.fill(Path(roundedRect: badgeRect, cornerRadius: 7.5), with: .color(DS.Palette.surface))
            context.stroke(Path(roundedRect: badgeRect, cornerRadius: 7.5), with: .color(accent.opacity(0.45)), lineWidth: 1)
            context.draw(badgeText, at: CGPoint(x: bx, y: by), anchor: .center)
        }
    }

    private func drawGlobalHubNode(
        context: inout GraphicsContext,
        at pt: CGPoint,
        radius r: CGFloat,
        isHovered: Bool
    ) {
        let drawR = isHovered ? r * 1.15 : r
        let rect = CGRect(x: pt.x - drawR, y: pt.y - drawR, width: drawR * 2, height: drawR * 2)
        context.fill(Path(ellipseIn: rect), with: .color(DS.Palette.surfaceSecondary))
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(isHovered ? DS.Palette.accent : DS.Palette.border),
            lineWidth: isHovered ? 1.6 : 1.0
        )
        if let symbol = context.resolveSymbol(id: "hub-icon:global") {
            context.draw(symbol, at: pt)
        }
    }

    private func drawEntryNode(
        context: inout GraphicsContext,
        entry: MemoryEntryItem,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let color = entryBucketColor(entry.bucket)
        let activeR: CGFloat = {
            if isHovered { return r * 1.65 + 1.4 }
            if isSelected { return r * 1.45 + 1.0 }
            return r
        }()
        if isSelected || isHovered || isSearchMatch {
            let haloR = activeR + (isHovered ? 5.5 : 4.5)
            let halo = CGRect(x: pt.x - haloR, y: pt.y - haloR, width: haloR * 2, height: haloR * 2)
            context.fill(Path(ellipseIn: halo), with: .color(color.opacity(isHovered ? 0.28 : 0.22)))
        }
        let rect = CGRect(x: pt.x - activeR, y: pt.y - activeR, width: activeR * 2, height: activeR * 2)
        context.fill(Path(ellipseIn: rect), with: .color(color.opacity(isSelected || isHovered ? 1.0 : 0.78)))
        if isSelected || isHovered || isSearchMatch {
            context.stroke(Path(ellipseIn: rect), with: .color(DS.Palette.surface), lineWidth: 1.3)
        }
    }

    private func drawRepoNode(
        context: inout GraphicsContext,
        payload: NeuralRepoNodePayload,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let hasFacts = payload.factsStatus?.exists == true
        let ringColor = hasFacts ? DS.Palette.success : DS.Palette.unknown
        let drawR = isHovered ? r * 1.18 : r
        let outerR = drawR + 3.2

        var arc = Path()
        if hasFacts {
            let ratio = min(1.0, max(0.25, Double(payload.factsStatus?.lineCount ?? 30) / 60.0))
            arc.addArc(
                center: pt,
                radius: outerR,
                startAngle: .degrees(-90),
                endAngle: .degrees(-90 + 360 * ratio),
                clockwise: false
            )
            context.stroke(arc, with: .color(DS.Palette.success.opacity(isHovered ? 0.95 : 0.85)), style: StrokeStyle(lineWidth: isHovered ? 2.1 : 1.8, lineCap: .round))
        } else {
            arc.addEllipse(in: CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2))
            context.stroke(arc, with: .color(DS.Palette.unknown.opacity(0.50)), style: StrokeStyle(lineWidth: 1.0, dash: [2.5, 2.5]))
        }

        let rect = CGRect(x: pt.x - drawR, y: pt.y - drawR, width: drawR * 2, height: drawR * 2)
        context.fill(Path(ellipseIn: rect), with: .color(DS.Palette.surface))
        context.fill(Path(ellipseIn: rect), with: .color(ringColor.opacity(isHovered ? 0.22 : 0.14)))
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(isSelected || isSearchMatch || isHovered ? ringColor : ringColor.opacity(0.58)),
            lineWidth: isSelected ? 1.8 : (isHovered ? 1.5 : 1.05)
        )
    }

    private func drawToolNode(
        context: inout GraphicsContext,
        payload: NeuralToolNodePayload,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let color = payload.toolKind == .mcp ? DS.Palette.textSecondary : DS.Palette.synthetic
        let drawR = isHovered ? r * 1.28 : r
        var shape = Path()
        if payload.toolKind == .mcp {
            shape.move(to: CGPoint(x: pt.x, y: pt.y - drawR))
            shape.addLine(to: CGPoint(x: pt.x + drawR, y: pt.y))
            shape.addLine(to: CGPoint(x: pt.x, y: pt.y + drawR))
            shape.addLine(to: CGPoint(x: pt.x - drawR, y: pt.y))
            shape.closeSubpath()
        } else {
            for step in 0..<6 {
                let a = Double(step) * Double.pi / 3.0 - Double.pi / 6.0
                let p = CGPoint(x: pt.x + cos(a) * drawR, y: pt.y + sin(a) * drawR)
                if step == 0 { shape.move(to: p) } else { shape.addLine(to: p) }
            }
            shape.closeSubpath()
        }
        context.fill(shape, with: .color(DS.Palette.surface))
        context.fill(shape, with: .color(color.opacity(isSelected || isHovered || isSearchMatch ? 0.30 : 0.14)))
        context.stroke(
            shape,
            with: .color(isSelected || isSearchMatch || isHovered ? DS.Palette.accent : color.opacity(0.72)),
            lineWidth: isSelected || isSearchMatch ? 1.5 : (isHovered ? 1.35 : 0.95)
        )
    }

    // MARK: - Bezier Helpers & Unified Colors

    private func entryBucketColor(_ bucket: MemoryBucket) -> Color {
        bucket == .decisions ? DS.Palette.accent : DS.Palette.synthetic
    }

    private func bezierControlPoint(p1: CGPoint, p2: CGPoint, seed: String) -> CGPoint {
        let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let len = max(1, hypot(dx, dy))
        let sign: CGFloat = (seed.utf8.reduce(0) { $0 &+ Int($1) } % 2 == 0) ? 1 : -1
        let bow = min(20.0, len * 0.09) * sign
        return CGPoint(x: mid.x + (-dy / len) * bow, y: mid.y + (dx / len) * bow)
    }

    private func quadBezierPoint(p1: CGPoint, control: CGPoint, p2: CGPoint, t: CGFloat) -> CGPoint {
        let inv = 1 - t
        let x = inv * inv * p1.x + 2 * inv * t * control.x + t * t * p2.x
        let y = inv * inv * p1.y + 2 * inv * t * control.y + t * t * p2.y
        return CGPoint(x: x, y: y)
    }

    private func capsuleAccentColor(for cap: MemoryCapsule) -> Color {
        switch cap.origin {
        case .builtin: return DS.Palette.accent
        case .auto: return DS.Palette.warning
        case .custom: return DS.Palette.synthetic
        }
    }

    private func capsuleIconColor(for cap: MemoryCapsule) -> Color {
        capsuleAccentColor(for: cap)
    }

    @MainActor
    private static func validatedSymbol(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = validatedSymbolCache[trimmed] {
            return cached
        }
        let resolved: String
        if !trimmed.isEmpty, NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil {
            resolved = trimmed
        } else {
            resolved = "sparkles"
        }
        validatedSymbolCache[trimmed] = resolved
        return resolved
    }

    // MARK: - Floating Control Pills

    private func hoverBadge(for node: NeuralGraphNode) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(hoverBadgeColor(for: node))
                .frame(width: 6, height: 6)
            Text(node.label)
                .font(DS.Font.metaEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            if let subtitle = node.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.85), lineWidth: 1))
    }

    private func hoverBadgeColor(for node: NeuralGraphNode) -> Color {
        switch node.kind {
        case .capsule(let cap): return capsuleAccentColor(for: cap)
        case .globalHub: return DS.Palette.textSecondary
        case .entry(let entry): return entryBucketColor(entry.bucket)
        case .repo(let p): return p.factsStatus?.exists == true ? DS.Palette.success : DS.Palette.unknown
        case .tool(let p): return p.toolKind == .mcp ? DS.Palette.textSecondary : DS.Palette.synthetic
        }
    }

    private var bottomLeftLayerPill: some View {
        HStack(spacing: 4) {
            layerToggleChip(title: "仓库", dot: DS.Palette.success, isOn: $showRepos)
            layerToggleChip(title: "工具", dot: DS.Palette.synthetic, isOn: $showTools)
            layerToggleChip(title: "记忆条", dot: DS.Palette.accent, isOn: $showEntries)
            layerToggleChip(title: "通用", dot: DS.Palette.textTertiary, isOn: $showGlobal)
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1))
    }

    private func layerToggleChip(title: String, dot: Color, isOn: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isOn.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isOn.wrappedValue ? dot : DS.Palette.textTertiary.opacity(0.4))
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(DS.Font.mono(10, weight: isOn.wrappedValue ? .semibold : .regular))
                    .foregroundStyle(isOn.wrappedValue ? DS.Palette.textPrimary : DS.Palette.textTertiary)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(isOn.wrappedValue ? DS.Palette.surface.opacity(0.85) : Color.clear))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private var bottomRightControlPill: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    selection = .newCapsule
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("新建记忆体")
                        .font(DS.Font.metaEmphasis)
                }
                .foregroundStyle(DS.Palette.accent)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .focusable(false)

            Divider()
                .frame(height: 14)
                .overlay(DS.Palette.divider)

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    zoomScale = max(Self.minZoom, zoomScale / 1.25)
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)

            Text("\(Int((zoomScale * 100).rounded()))%")
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .frame(minWidth: 36)

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    zoomScale = min(Self.maxZoom, zoomScale * 1.25)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)

            Button {
                fitToViewport(size: canvasSize, animated: true)
            } label: {
                Image(systemName: "scope")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("适配全图")
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1))
    }
}

// MARK: - In-Place Floating Memory Bubble Card

private struct MemoryEntryBubbleCard: View {
    let entry: MemoryEntryItem
    let onEdit: ((MemoryEntryItem, String) async -> Bool)?
    let onDelete: ((MemoryEntryItem) async -> Void)?
    let onOpenTask: ((String) -> Void)?
    let onCopy: ((String, String) -> Void)?
    let onClose: () -> Void

    @State private var isEditing = false
    @State private var draftText = ""
    @State private var isSaving = false

    private var bucketColor: Color {
        entry.bucket == .decisions ? DS.Palette.accent : DS.Palette.synthetic
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(bucketColor)
                    .frame(width: 6.5, height: 6.5)
                Text(entry.bucket.title)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(bucketColor)
                Spacer(minLength: 4)
                Text(entry.shortDay)
                    .font(DS.Font.mono(9))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("编辑记忆内容…", text: $draftText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(2...5)
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surface))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

                    HStack(spacing: 8) {
                        Spacer()
                        Button("取消") {
                            isEditing = false
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)

                        Button(isSaving ? "保存中…" : "保存") {
                            guard !isSaving else { return }
                            isSaving = true
                            let text = draftText
                            Task {
                                let ok = await onEdit?(entry, text) ?? false
                                await MainActor.run {
                                    isSaving = false
                                    if ok { isEditing = false }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.accent)
                        .disabled(isSaving || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } else {
                ScrollView {
                    Text(entry.text)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 92)

                HStack(spacing: 10) {
                    if onEdit != nil {
                        bubbleAction(title: "编辑", icon: "pencil") {
                            draftText = entry.text
                            isEditing = true
                        }
                    }
                    if let onCopy {
                        bubbleAction(title: "复制", icon: "doc.on.doc") {
                            onCopy(entry.text, entry.id)
                        }
                    }
                    if let taskRef = entry.taskRef, let onOpenTask {
                        bubbleAction(title: "任务", icon: "arrow.up.right.square") {
                            onOpenTask(taskRef)
                        }
                    }
                    Spacer(minLength: 0)
                    if let onDelete {
                        Button {
                            Task { await onDelete(entry) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 10))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help("删除记忆")
                    }
                }
            }
        }
        .padding(14)
        .loopPopoverGlassSurface(cornerRadius: DS.Glass.cornerRadius)
        .onChange(of: entry.id) {
            isEditing = false
        }
    }

    private func bubbleAction(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
                    .font(DS.Font.mono(9.5, weight: .medium))
            }
            .foregroundStyle(DS.Palette.textSecondary)
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

// MARK: - Scroll-Wheel Zoom Event Catcher (Zero Hit-Test Interference)

private struct ScrollWheelZoomCatcher: NSViewRepresentable {
    let onScrollZoom: (CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> ScrollWheelNSView {
        let view = ScrollWheelNSView()
        view.onScrollZoom = onScrollZoom
        return view
    }

    func updateNSView(_ nsView: ScrollWheelNSView, context: Context) {
        nsView.onScrollZoom = onScrollZoom
    }

    final class ScrollWheelNSView: NSView {
        var onScrollZoom: ((CGFloat, CGPoint) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        // Never intercept clicks, drags, or hover events meant for the SwiftUI Canvas
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil, let activeMonitor = monitor {
                NSEvent.removeMonitor(activeMonitor)
                monitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, let window = self.window, event.window == window else {
                        return event
                    }
                    let localPt = self.convert(event.locationInWindow, from: nil)
                    guard self.bounds.contains(localPt) else { return event }
                    let delta = event.scrollingDeltaY
                    if abs(delta) > 0.01 {
                        let scaledDelta = event.hasPreciseScrollingDeltas ? delta * 0.45 : delta * 3.0
                        self.onScrollZoom?(scaledDelta, localPt)
                    }
                    return event
                }
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
