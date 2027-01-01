import Combine
import Foundation

extension Notification.Name {
    static let loopFocusMemorySearch = Notification.Name("loop.memory.focusSearch")
}

// MARK: - Memory Domain Models

enum MemoryBucket: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case decisions
    case research

    var id: String { rawValue }

    var title: String {
        switch self {
        case .decisions: return "Decisions"
        case .research: return "Research"
        }
    }
}

enum MemoryBucketFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case decisions
    case research

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .decisions: return "Decisions"
        case .research: return "Research"
        }
    }

    var bucket: MemoryBucket? {
        switch self {
        case .all: return nil
        case .decisions: return .decisions
        case .research: return .research
        }
    }
}

enum MemoryScope: Equatable, Hashable, Identifiable, Sendable {
    case all
    case global
    case project(String)

    var id: String {
        switch self {
        case .all: return "scope::all"
        case .global: return "scope::global"
        case .project(let name): return "scope::project::\(name)"
        }
    }

    var title: String {
        switch self {
        case .all: return "All"
        case .global: return "Global"
        case .project(let name): return name
        }
    }

    var cliProjectArgument: String? {
        switch self {
        case .all, .global: return nil
        case .project(let name): return name
        }
    }
}

enum MemoryNodeFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case p620
    case imac
    case air

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .p620: return "p620"
        case .imac: return "imac"
        case .air: return "air"
        }
    }
}

struct MemoryEntryItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let timestamp: String
    let updatedAt: String
    let host: String
    let lowercasedHost: String
    let project: String
    let bucket: MemoryBucket
    let taskRef: String?
    let text: String
    let deleted: Bool
    let isArchived: Bool
    let relativePath: String
    let localFilePath: String
    let summary: String?
    let paths: [String]
    let utility: Int
    let exposures: Int
    let expansions: Int
    let invalidatedAt: String?
    let supersededBy: String?
    let effectiveUpdatedAt: String
    let createdDate: Date?
    let effectiveDate: Date?
    let isInvalidated: Bool
    let isFalsified: Bool
    let searchHaystack: String

    init(
        id: String,
        timestamp: String,
        updatedAt: String,
        host: String,
        project: String,
        bucket: MemoryBucket,
        taskRef: String?,
        text: String,
        deleted: Bool,
        isArchived: Bool,
        relativePath: String,
        localFilePath: String,
        summary: String? = nil,
        paths: [String] = [],
        utility: Int = 0,
        exposures: Int = 0,
        expansions: Int = 0,
        invalidatedAt: String? = nil,
        supersededBy: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.updatedAt = updatedAt
        self.host = host
        let lowerHost = host.lowercased()
        self.lowercasedHost = lowerHost
        self.project = project
        self.bucket = bucket
        self.taskRef = taskRef
        self.text = text
        self.deleted = deleted
        self.isArchived = isArchived
        self.relativePath = relativePath
        self.localFilePath = localFilePath
        self.summary = summary
        self.paths = paths
        self.utility = utility
        self.exposures = exposures
        self.expansions = expansions
        self.invalidatedAt = invalidatedAt
        self.supersededBy = supersededBy

        let trimmedUpdated = updatedAt.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedUpdated = trimmedUpdated.isEmpty ? timestamp : trimmedUpdated
        self.effectiveUpdatedAt = resolvedUpdated
        let parsedCreated = TimestampParser.date(from: timestamp)
        self.createdDate = parsedCreated
        self.effectiveDate = (resolvedUpdated == timestamp ? parsedCreated : TimestampParser.date(from: resolvedUpdated)) ?? parsedCreated

        let hasInv = !(invalidatedAt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasSup = !(supersededBy?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.isInvalidated = hasInv || hasSup
        self.isFalsified = text.range(of: "[FALSIFIED]", options: [.caseInsensitive]) != nil

        var hay = text
        if let summary, !summary.isEmpty { hay += " " + summary }
        if !paths.isEmpty { hay += " " + paths.joined(separator: " ") }
        if let supersededBy, !supersededBy.isEmpty { hay += " " + supersededBy }
        hay += " " + project + " " + lowerHost + " " + bucket.rawValue + " " + id
        if let taskRef, !taskRef.isEmpty { hay += " " + taskRef }
        self.searchHaystack = hay.lowercased()
    }

    var isActive: Bool {
        !deleted && !isArchived && !isInvalidated
    }

    var effectiveSummary: String {
        if let s = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if clean.count <= 56 { return clean }
        return String(clean.prefix(55)) + "…"
    }

    var utilityBadgeText: String? {
        guard utility != 0 else { return nil }
        return utility > 0 ? "★+\(utility)" : "★\(utility)"
    }

    var primaryPathLabel: String? {
        guard let first = paths.first, !first.isEmpty else { return nil }
        if paths.count == 1 { return first }
        return "\(first) +\(paths.count - 1)"
    }

    var shortDay: String {
        if timestamp.count >= 10 {
            return String(timestamp.prefix(10))
        }
        return "unknown"
    }

    var scopeLabel: String {
        project == "global" ? "global" : project
    }

    func isWithin24Hours(now: Date = Date()) -> Bool {
        guard let date = effectiveDate else { return false }
        return now.timeIntervalSince(date) <= 86_400
    }
}

struct MemoryPromptPreview: Codable, Equatable, Sendable {
    let renderedText: String
    let usedChars: Int
    let maxChars: Int
    let activeCount: Int
    let maxActiveEntries: Int
    let truncatedCount: Int
    let includedIDs: [String]
    let truncatedIDs: [String]
    let globalChars: Int
    let globalMaxChars: Int
    let globalIncludedCount: Int
    let memoryChars: Int
    let capsuleHeaderChars: Int

    init(
        renderedText: String,
        usedChars: Int,
        maxChars: Int,
        activeCount: Int,
        maxActiveEntries: Int,
        truncatedCount: Int,
        includedIDs: [String],
        truncatedIDs: [String],
        globalChars: Int = 0,
        globalMaxChars: Int = MemoryMarkdownCodec.defaultGlobalIronRulesChars,
        globalIncludedCount: Int = 0,
        memoryChars: Int? = nil,
        capsuleHeaderChars: Int = 0
    ) {
        self.renderedText = renderedText
        self.usedChars = usedChars
        self.maxChars = maxChars
        self.activeCount = activeCount
        self.maxActiveEntries = maxActiveEntries
        self.truncatedCount = truncatedCount
        self.includedIDs = includedIDs
        self.truncatedIDs = truncatedIDs
        self.globalChars = globalChars
        self.globalMaxChars = globalMaxChars
        self.globalIncludedCount = globalIncludedCount
        self.memoryChars = memoryChars ?? usedChars
        self.capsuleHeaderChars = capsuleHeaderChars
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        renderedText = try c.decode(String.self, forKey: .renderedText)
        usedChars = try c.decode(Int.self, forKey: .usedChars)
        maxChars = try c.decode(Int.self, forKey: .maxChars)
        activeCount = try c.decode(Int.self, forKey: .activeCount)
        maxActiveEntries = try c.decode(Int.self, forKey: .maxActiveEntries)
        truncatedCount = try c.decode(Int.self, forKey: .truncatedCount)
        includedIDs = try c.decode([String].self, forKey: .includedIDs)
        truncatedIDs = try c.decode([String].self, forKey: .truncatedIDs)
        globalChars = try c.decodeIfPresent(Int.self, forKey: .globalChars) ?? 0
        globalMaxChars = try c.decodeIfPresent(Int.self, forKey: .globalMaxChars) ?? MemoryMarkdownCodec.defaultGlobalIronRulesChars
        globalIncludedCount = try c.decodeIfPresent(Int.self, forKey: .globalIncludedCount) ?? 0
        memoryChars = try c.decodeIfPresent(Int.self, forKey: .memoryChars) ?? usedChars
        capsuleHeaderChars = try c.decodeIfPresent(Int.self, forKey: .capsuleHeaderChars) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case renderedText = "rendered_text"
        case usedChars = "used_chars"
        case maxChars = "max_chars"
        case activeCount = "active_count"
        case maxActiveEntries = "max_active_entries"
        case truncatedCount = "truncated_count"
        case includedIDs = "included_ids"
        case truncatedIDs = "truncated_ids"
        case globalChars = "global_chars"
        case globalMaxChars = "global_max_chars"
        case globalIncludedCount = "global_included_count"
        case memoryChars = "memory_chars"
        case capsuleHeaderChars = "capsule_header_chars"
    }
}

struct MemoryConsolidateReport: Codable, Equatable, Sendable {
    let scope: String
    let dryRun: Bool
    let scannedEntries: Int
    let remainingEntries: Int
    let mergedCount: Int
    let archivedCount: Int
    let demotedToProject: Int
    let promotedToGlobal: Int
    let skillsUpdated: Int?
    let skillsPruned: Int?
    let summary: String

    enum CodingKeys: String, CodingKey {
        case scope
        case dryRun = "dry_run"
        case scannedEntries = "scanned_entries"
        case remainingEntries = "remaining_entries"
        case mergedCount = "merged_count"
        case archivedCount = "archived_count"
        case demotedToProject = "demoted_to_project"
        case promotedToGlobal = "promoted_to_global"
        case skillsUpdated = "skills_updated"
        case skillsPruned = "skills_pruned"
        case summary
    }
}

private struct MemoryConsolidateEnvelope: Codable {
    let report: MemoryConsolidateReport
    let synced: MemorySyncReport?
}

private struct MemoryConsolidateBatchEnvelope: Codable {
    let reports: [MemoryConsolidateReport]
    let synced: MemorySyncReport?
}

struct MemoryLearnSkillReport: Equatable, Sendable {
    let capsuleId: String
    let capsuleName: String
    let sourceKind: String
    let sourceHint: String
    let beforeCount: Int
    let afterCount: Int
    let skills: [CapsuleSkill]
    let summary: String
}

private struct LearnedSkillWire: Decodable {
    let id: String?
    let title: String?
    let body: String?
    let paths: [String]?
    let always_on: Bool?
    let hits: UInt64?
    let utility_score: Int?
    let created_at: String?
    let last_used_at: String?
    let source_hint: String?

    func toModel() -> CapsuleSkill {
        CapsuleSkill(
            id: id ?? UUID().uuidString,
            title: title ?? "",
            body: body ?? "",
            paths: paths ?? [],
            alwaysOn: always_on ?? false,
            hits: hits ?? 0,
            utilityScore: utility_score ?? 0,
            createdAt: created_at ?? "",
            lastUsedAt: last_used_at ?? created_at ?? "",
            sourceHint: source_hint
        )
    }
}

private struct MemoryLearnSkillReportWire: Decodable {
    let capsule_id: String
    let capsule_name: String
    let source_kind: String
    let source_hint: String
    let before_count: Int
    let after_count: Int
    let skills: [LearnedSkillWire]?
    let summary: String

    func toModel() -> MemoryLearnSkillReport {
        MemoryLearnSkillReport(
            capsuleId: capsule_id,
            capsuleName: capsule_name,
            sourceKind: source_kind,
            sourceHint: source_hint,
            beforeCount: before_count,
            afterCount: after_count,
            skills: (skills ?? []).map { $0.toModel() },
            summary: summary
        )
    }
}

private struct MemoryLearnSkillEnvelope: Decodable {
    let report: MemoryLearnSkillReportWire
    let synced: MemorySyncReport?
}

struct MemorySyncReport: Codable, Equatable, Sendable {
    let peer: String
    let filesMerged: Int
    let entriesTotal: Int
    let pushedToPeer: Bool

    enum CodingKeys: String, CodingKey {
        case peer
        case filesMerged = "files_merged"
        case entriesTotal = "entries_total"
        case pushedToPeer = "pushed_to_peer"
    }
}

enum InstructionMountState: Equatable, Sendable {
    case mounted
    case missingReference
    case fileMissing

    var label: String {
        switch self {
        case .mounted: return "已挂载"
        case .missingReference: return "未引用"
        case .fileMissing: return "文件缺失"
        }
    }
}

struct InstructionMountItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    let filename: String
    let path: String
    let state: InstructionMountState
}

struct MeshNodeStatus: Identifiable, Equatable, Sendable {
    var id: String { node }
    let node: String
    let isLocal: Bool
    let isHub: Bool
    let entryCount: Int
    let lastActivityDate: Date?
}

// MARK: - Node Identity

enum MemoryNodeIdentity {
    static func normalizeHostLabel(_ raw: String) -> String? {
        let short = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: ".")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !short.isEmpty, short != "localhost", short != "localhost6" else {
            return nil
        }
        if short.contains("p620") || short.contains("thinkstation") {
            return "p620"
        }
        if short.contains("imac") {
            return "imac"
        }
        if short.contains("macbook")
            || short.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0 == "air" || $0 == "mba" }) {
            return "air"
        }
        let cleaned = String(short.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return trimmed.isEmpty ? nil : trimmed
    }

    static func detectLocalNodeLabel(
        envNodeName: String? = ProcessInfo.processInfo.environment["LOOP_NODE_NAME"],
        hostname: String? = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) -> String {
        if let envNodeName, let label = normalizeHostLabel(envNodeName) {
            return label
        }
        if let hostname, let label = normalizeHostLabel(hostname) {
            return label
        }
        return "imac"
    }
}

// MARK: - Markdown Codec & Disk Scanner

enum MemoryMarkdownCodec {
    static let defaultMaxPromptChars = 3200
    static let defaultGlobalIronRulesChars = 1000
    static let defaultV2IndexMaxChars = 900
    static let defaultV2InlineSkillsMaxChars = 460
    static let maxActiveEntriesPerFile = 64
    static let maxV2IndexItems = 8
    static let promptHeader = "[Loop Shared Memory — cross-host decisions & research]"
    static let v2IndexHeader = "[Loop Memory Index — progressive disclosure]"
    static let globalIronRulesHeader = "[Loop Global Iron Rules — cross-project constraints]"
    static let maxInjectedSkillsPerPrompt = 4
    static let maxInjectedSkillsChars = 700

    static func sanitizeProject(_ raw: String) -> String {
        let trimmedInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var mapped = ""
        mapped.reserveCapacity(trimmedInput.count)
        for scalar in trimmedInput.unicodeScalars {
            if isASCIIAlphaNumeric(scalar) || scalar == "-" || scalar == "_" || scalar == "." {
                mapped.unicodeScalars.append(scalar)
            } else {
                mapped.append("_")
            }
        }
        let trimChars = CharacterSet(charactersIn: "._")
        let trimmed = mapped.trimmingCharacters(in: trimChars)
        if trimmed.isEmpty {
            return "global"
        }
        return String(trimmed.unicodeScalars.prefix(64))
    }

    static func extractKeywords(_ prompt: String) -> [String] {
        let stopWords: Set<String> = [
            "the", "and", "for", "with", "that", "this", "from", "into", "have", "will", "just",
            "check", "please", "help", "make", "need", "want", "look", "show", "run", "test", "code",
            "file", "files", "update", "fix", "add", "remove", "change", "build"
        ]
        var out: [String] = []
        var seen: Set<String> = []
        var current = ""

        func flush() {
            let trimSet = CharacterSet(charactersIn: "-_.")
            let token = current.trimmingCharacters(in: trimSet)
            if !token.isEmpty {
                let isCJK = token.unicodeScalars.contains(where: isCJKScalar)
                let scalarLen = token.unicodeScalars.count
                let lower = token.lowercased()
                let valid = isCJK
                    ? (2...12).contains(scalarLen)
                    : ((3...32).contains(scalarLen) && !stopWords.contains(lower))
                if valid && seen.insert(lower).inserted {
                    out.append(token)
                }
            }
            current.removeAll(keepingCapacity: true)
        }

        for scalar in prompt.unicodeScalars.prefix(600) {
            if isASCIIAlphaNumeric(scalar) || scalar == "-" || scalar == "_" {
                if current.unicodeScalars.contains(where: isCJKScalar) {
                    flush()
                }
                current.unicodeScalars.append(scalar)
            } else if isCJKScalar(scalar) {
                if !current.isEmpty && !current.unicodeScalars.contains(where: isCJKScalar) {
                    flush()
                }
                current.unicodeScalars.append(scalar)
                if current.unicodeScalars.count >= 6 {
                    flush()
                }
            } else {
                flush()
            }
            if out.count >= 18 {
                break
            }
        }
        flush()
        return out
    }

    static func renderPromptPreview(
        entries: [MemoryEntryItem],
        scope: MemoryScope,
        query: String? = nil,
        maxChars: Int = defaultMaxPromptChars
    ) -> MemoryPromptPreview {
        renderPromptPreview(
            entries: entries,
            project: scope.cliProjectArgument,
            query: query,
            maxChars: maxChars
        )
    }

    static func renderPromptPreview(
        entries: [MemoryEntryItem],
        project: String?,
        query: String? = nil,
        maxChars: Int = defaultMaxPromptChars
    ) -> MemoryPromptPreview {
        let normalizedProject: String? = {
            guard let raw = project?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  raw.caseInsensitiveCompare("global") != .orderedSame else {
                return nil
            }
            return sanitizeProject(raw)
        }()

        var byID: [String: MemoryEntryItem] = [:]
        for entry in entries where !entry.isArchived {
            let matchesScope = entry.project == "global"
                || (normalizedProject != nil && entry.project.caseInsensitiveCompare(normalizedProject!) == .orderedSame)
            guard matchesScope else { continue }
            if let existing = byID[entry.id] {
                if compareLWW(entry, existing) == .orderedDescending {
                    byID[entry.id] = entry
                }
            } else {
                byID[entry.id] = entry
            }
        }

        let queryTokens = query.map(extractKeywords)?.map { $0.lowercased() } ?? []
        let ranked = byID.values
            .filter { !$0.deleted && !$0.isInvalidated }
            .sorted { lhs, rhs in
                let sl = relevanceScore(lhs, normalizedProject: normalizedProject, queryTokens: queryTokens)
                let sr = relevanceScore(rhs, normalizedProject: normalizedProject, queryTokens: queryTokens)
                if sl != sr { return sl > sr }
                let updOrder = compareTimestamps(rhs.effectiveUpdatedAt, lhs.effectiveUpdatedAt)
                if updOrder != .orderedSame { return updOrder == .orderedAscending }
                let tsOrder = compareTimestamps(rhs.timestamp, lhs.timestamp)
                if tsOrder != .orderedSame { return tsOrder == .orderedAscending }
                return lhs.id < rhs.id
            }

        let activeCount = ranked.count
        if ranked.isEmpty {
            return MemoryPromptPreview(
                renderedText: "",
                usedChars: 0,
                maxChars: maxChars,
                activeCount: 0,
                maxActiveEntries: maxActiveEntriesPerFile,
                truncatedCount: 0,
                includedIDs: [],
                truncatedIDs: []
            )
        }

        let headerChars = promptHeader.unicodeScalars.count
        var lines = [promptHeader]
        var used = headerChars
        var includedIDs: [String] = []
        var truncatedIDs: [String] = []
        var saturated = maxChars <= headerChars

        for entry in ranked {
            if saturated || includedIDs.count >= maxActiveEntriesPerFile {
                saturated = true
                truncatedIDs.append(entry.id)
                continue
            }
            let scopeLabel = entry.project == "global" ? "global" : "\(entry.project)/\(entry.bucket.rawValue)"
            let line = "- [\(entry.shortDay) · \(entry.host) · \(scopeLabel)] \(entry.text)"
            let lineChars = line.unicodeScalars.count
            if used + 1 + lineChars > maxChars {
                saturated = true
                truncatedIDs.append(entry.id)
                continue
            }
            used += 1 + lineChars
            lines.append(line)
            includedIDs.append(entry.id)
        }

        if includedIDs.isEmpty {
            return MemoryPromptPreview(
                renderedText: "",
                usedChars: 0,
                maxChars: maxChars,
                activeCount: activeCount,
                maxActiveEntries: maxActiveEntriesPerFile,
                truncatedCount: truncatedIDs.count,
                includedIDs: [],
                truncatedIDs: truncatedIDs
            )
        }

        let renderedText = lines.joined(separator: "\n")
        return MemoryPromptPreview(
            renderedText: renderedText,
            usedChars: renderedText.unicodeScalars.count,
            maxChars: maxChars,
            activeCount: activeCount,
            maxActiveEntries: maxActiveEntriesPerFile,
            truncatedCount: truncatedIDs.count,
            includedIDs: includedIDs,
            truncatedIDs: truncatedIDs
        )
    }

    /// Render the two-tier independent prompt preview matching the Rust kernel:
    /// 1. `[Loop Global Iron Rules]` (`global/`, <= `defaultGlobalIronRulesChars`)
    /// 2. `[Loop Shared Memory]` (non-global `capsule.memoryProjects` whitelist, <= `maxChars`)
    /// 3. `[Active Memory Capsule]` skeleton counted separately in `capsuleHeaderChars`.
    static func renderCapsulePromptPreview(
        entries: [MemoryEntryItem],
        capsule: MemoryCapsule,
        query: String? = nil,
        maxChars: Int = defaultV2IndexMaxChars,
        globalMaxChars: Int = 0
    ) -> MemoryPromptPreview {
        let queryTokens = query.map(extractKeywords)?.map { $0.lowercased() } ?? []
        let queryLower = (query ?? "").lowercased()

        let domainProjects = capsule.memoryProjects.filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("global") != .orderedSame
        }
        let whitelist = Set(domainProjects.map { sanitizeProject($0).lowercased() })
        var byID: [String: MemoryEntryItem] = [:]
        for entry in entries where !entry.isArchived {
            if entry.project.caseInsensitiveCompare("global") == .orderedSame { continue }
            let projKey = sanitizeProject(entry.project).lowercased()
            let matches = whitelist.contains(projKey)
                || domainProjects.contains { $0.caseInsensitiveCompare(entry.project) == .orderedSame }
            guard matches else { continue }
            if let existing = byID[entry.id] {
                if compareLWW(entry, existing) == .orderedDescending {
                    byID[entry.id] = entry
                }
            } else {
                byID[entry.id] = entry
            }
        }

        let ranked = byID.values
            .filter { !$0.deleted && !$0.isInvalidated }
            .sorted { lhs, rhs in
                let sl = relevanceScore(lhs, normalizedProject: domainProjects.first, queryTokens: queryTokens)
                    + max(-16, min(40, lhs.utility * 8))
                    + (lhs.isFalsified ? 10 : 0)
                let sr = relevanceScore(rhs, normalizedProject: domainProjects.first, queryTokens: queryTokens)
                    + max(-16, min(40, rhs.utility * 8))
                    + (rhs.isFalsified ? 10 : 0)
                if sl != sr { return sl > sr }
                let updOrder = compareTimestamps(rhs.effectiveUpdatedAt, lhs.effectiveUpdatedAt)
                if updOrder != .orderedSame { return updOrder == .orderedAscending }
                return lhs.id < rhs.id
            }

        // L0 Core: Capsule skeleton + path-scoped inline skills (<= 460 chars) + CapsuleLedger handoff
        var capLines = [
            "[Active Memory Capsule: \(capsule.name)]",
            "- Capsule: \(capsule.id) (\(capsule.origin.rawValue)) — \(capsule.description)",
        ]
        for (idx, repo) in capsule.repos.enumerated() {
            let role = idx == 0 ? "Primary Repo" : "Linked Repo"
            if let facts = capsule.repoFacts.first(where: { $0.repo.caseInsensitiveCompare(repo) == .orderedSame }) {
                let note = facts.exists ? "FACTS.md (\(facts.lineCount) lines)" : "FACTS.md not found"
                capLines.append("- \(role): \(repo)\(facts.path.map { " (\($0))" } ?? "") — \(note)")
            } else {
                capLines.append("- \(role): \(repo)")
            }
        }
        if domainProjects.isEmpty {
            capLines.append("- Memory Scope (whitelist): (isolated empty)")
        } else {
            capLines.append("- Memory Scope (whitelist): \(domainProjects.joined(separator: ", "))")
        }
        if !capsule.mcps.isEmpty {
            capLines.append("- MCP Whitelist: \(capsule.mcps.joined(separator: ", "))")
        }

        var inlineSkillChars = 0
        var deferredSkills: [CapsuleSkill] = []
        for skill in selectSkillsForPrompt(capsule: capsule, query: query) {
            let pathMatches = skill.paths.isEmpty || skill.alwaysOn || skill.paths.contains { pat in
                let stem = pat.replacingOccurrences(of: "/**", with: "").replacingOccurrences(of: "/*", with: "").lowercased()
                return !stem.isEmpty && !queryLower.isEmpty && queryLower.contains(stem)
            }
            let rendered = skill.body.isEmpty ? skill.title : "\(skill.title)：\(skill.body)"
            let line = "- Skill/Runbook: \(rendered)"
            if pathMatches && inlineSkillChars + line.unicodeScalars.count <= defaultV2InlineSkillsMaxChars {
                inlineSkillChars += line.unicodeScalars.count
                capLines.append(line)
            } else {
                deferredSkills.append(skill)
            }
        }
        if !capsule.routingHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            capLines.append("- Routing Hint: \(capsule.routingHint.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if let ledger = capsule.ledger, !ledger.activeGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var ledgerParts = ["Goal: \(ledger.activeGoal)"]
            if !ledger.openBlockers.isEmpty {
                ledgerParts.append("Blockers: \(ledger.openBlockers.joined(separator: "; "))")
            }
            if let next = ledger.nextStep, !next.isEmpty {
                ledgerParts.append("Next: \(next)")
            }
            capLines.append("- Handoff Ledger (ledger:\(capsule.id)): \(ledgerParts.joined(separator: " | "))")
        }

        // L1 Progressive Memory Index (<= 900 chars)
        let expandFooter = "Use loop_memory_expand(ids: [\"m:<id>\"]) to inspect full entry or skill bodies on demand."
        var indexLines = [v2IndexHeader]
        var used = v2IndexHeader.unicodeScalars.count + 1 + expandFooter.unicodeScalars.count
        var includedIDs: [String] = []
        var truncatedIDs: [String] = []
        var saturated = maxChars <= used

        for entry in ranked {
            if saturated || includedIDs.count >= maxV2IndexItems {
                saturated = true
                truncatedIDs.append(entry.id)
                continue
            }
            let utilTag: String = {
                if entry.utility > 0 { return " | ★+\(entry.utility)" }
                if entry.utility < 0 { return " | ★\(entry.utility)" }
                return ""
            }()
            let summaryText = entry.isFalsified ? entry.text : entry.effectiveSummary
            let line = "- [m:\(entry.id) | \(entry.project)/\(entry.bucket.rawValue)\(utilTag)] \(summaryText)"
            let lineChars = line.unicodeScalars.count
            if used + 1 + lineChars > maxChars {
                saturated = true
                truncatedIDs.append(entry.id)
                continue
            }
            used += 1 + lineChars
            indexLines.append(line)
            includedIDs.append(entry.id)
        }
        for sk in deferredSkills.prefix(3) {
            let scopeTag = sk.paths.first.map { " | \($0)" } ?? ""
            let line = "- [s:\(sk.id) | skill\(scopeTag)] \(sk.title)"
            if used + 1 + line.unicodeScalars.count <= maxChars {
                used += 1 + line.unicodeScalars.count
                indexLines.append(line)
            }
        }
        if !includedIDs.isEmpty || !deferredSkills.isEmpty {
            indexLines.append(expandFooter)
        }

        let memBlock = (includedIDs.isEmpty && deferredSkills.isEmpty) ? "" : indexLines.joined(separator: "\n")
        let capBlock = capLines.joined(separator: "\n")
        let memoryChars = memBlock.unicodeScalars.count
        let capsuleHeaderChars = capBlock.unicodeScalars.count
        let sections = [capBlock, memBlock].filter { !$0.isEmpty }
        let combined = sections.joined(separator: "\n\n")

        return MemoryPromptPreview(
            renderedText: combined,
            usedChars: combined.unicodeScalars.count,
            maxChars: maxChars,
            activeCount: ranked.count,
            maxActiveEntries: maxV2IndexItems,
            truncatedCount: truncatedIDs.count,
            includedIDs: includedIDs,
            truncatedIDs: truncatedIDs,
            globalChars: 0,
            globalMaxChars: globalMaxChars,
            globalIncludedCount: 0,
            memoryChars: memoryChars,
            capsuleHeaderChars: capsuleHeaderChars
        )
    }
    static func selectSkillsForPrompt(capsule: MemoryCapsule, query: String?) -> [CapsuleSkill] {
        let candidates = capsule.effectiveSkills
        guard !candidates.isEmpty else { return [] }
        let queryTokens = query.map(extractKeywords)?.map { $0.lowercased() } ?? []
        let now = Date()
        let ranked = candidates.sorted { lhs, rhs in
            let sl = skillRelevanceScore(lhs, queryTokens: queryTokens, now: now)
            let sr = skillRelevanceScore(rhs, queryTokens: queryTokens, now: now)
            if sl != sr { return sl > sr }
            if lhs.hits != rhs.hits { return lhs.hits > rhs.hits }
            return lhs.id < rhs.id
        }
        var selected: [CapsuleSkill] = []
        var usedChars = 0
        for skill in ranked {
            if selected.count >= maxInjectedSkillsPerPrompt { break }
            let line = skill.body.isEmpty ? skill.title : "\(skill.title)：\(skill.body)"
            let cost = line.unicodeScalars.count + 18
            if !selected.isEmpty && usedChars + cost > maxInjectedSkillsChars { continue }
            usedChars += cost
            selected.append(skill)
        }
        return selected
    }

    private static func skillRelevanceScore(_ skill: CapsuleSkill, queryTokens: [String], now: Date) -> Int {
        var score = min(Int(skill.hits), 12) * 3
        if !queryTokens.isEmpty {
            let hay = "\(skill.title) \(skill.body)".lowercased()
            let matches = queryTokens.filter { hay.contains($0) }.count
            score += matches * 25
        }
        if let last = skill.lastUsedDate {
            let ageDays = max(0, Int(now.timeIntervalSince(last) / 86_400))
            if ageDays <= 7 { score += 10 }
            else if ageDays <= 30 { score += 4 }
        }
        return score
    }

    static func defaultMemoryRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let custom = environment["LOOP_MEMORY_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        if let xdg = environment["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("loop/memory", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".local/share/loop/memory", isDirectory: true)
    }

    static func isSafeRelativeMarkdownPath(_ rel: String) -> Bool {
        guard !rel.isEmpty,
              rel.hasSuffix(".md"),
              !rel.hasPrefix("/"),
              !rel.contains("\\"),
              !rel.contains(".."),
              !rel.contains("\0") else {
            return false
        }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { seg in
            !seg.isEmpty && seg != "." && seg != ".." && !seg.hasPrefix(".")
        }
    }

    static func inferProjectAndBucket(fromRelativePath rel: String) -> (project: String, bucket: MemoryBucket, isArchived: Bool) {
        let parts = rel.split(separator: "/").map(String.init)
        let isArchived = parts.contains("archive")
        let stem = parts.last.map { name -> String in
            name.hasSuffix(".md") ? String(name.dropLast(3)) : name
        }?.lowercased() ?? "decisions"
        let bucket: MemoryBucket = (stem == "research") ? .research : .decisions
        let project = (parts.count >= 3 && parts[0] == "projects") ? parts[1] : "global"
        return (project, bucket, isArchived)
    }

    static func parseMarkdownDocument(
        _ raw: String,
        project: String,
        bucket: MemoryBucket,
        isArchived: Bool,
        relativePath: String,
        localFilePath: String
    ) -> [MemoryEntryItem] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var entries: [MemoryEntryItem] = []
        var i = 0

        while i < lines.count {
            if let meta = parseMarkerLine(lines[i]) {
                var bodyLines: [String] = []
                i += 1
                while i < lines.count && parseMarkerLine(lines[i]) == nil {
                    let trimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        bodyLines.append(trimmed)
                    }
                    i += 1
                }
                let rawBody = bodyLines.joined(separator: " ")
                let text = stripDisplayPrefix(rawBody)
                if !text.isEmpty || meta.deleted {
                    let resolvedBucket = meta.bucket.flatMap(MemoryBucket.init(rawValue:)) ?? bucket
                    let updatedAt = meta.updatedAt ?? meta.ts
                    entries.append(MemoryEntryItem(
                        id: meta.id,
                        timestamp: meta.ts,
                        updatedAt: updatedAt,
                        host: meta.host,
                        project: project,
                        bucket: resolvedBucket,
                        taskRef: meta.task,
                        text: text,
                        deleted: meta.deleted,
                        isArchived: isArchived,
                        relativePath: relativePath,
                        localFilePath: localFilePath,
                        summary: meta.summary,
                        paths: meta.paths,
                        utility: meta.utility,
                        exposures: meta.exposures,
                        expansions: meta.expansions,
                        invalidatedAt: meta.invalidatedAt,
                        supersededBy: meta.supersededBy
                    ))
                }
            } else {
                i += 1
            }
        }
        return entries
    }

    static func scanEntries(root: URL, includeArchived: Bool = false) -> [MemoryEntryItem] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let resolvedRoot = root.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"

        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var byKey: [String: MemoryEntryItem] = [:]
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if !includeArchived,
               values?.isDirectory == true,
               fileURL.lastPathComponent.caseInsensitiveCompare("archive") == .orderedSame {
                enumerator.skipDescendants()
                continue
            }
            guard values?.isRegularFile == true, fileURL.pathExtension.lowercased() == "md" else {
                continue
            }
            let filePath = fileURL.resolvingSymlinksInPath().path
            guard filePath.hasPrefix(rootPrefix) else { continue }
            let rel = String(filePath.dropFirst(rootPrefix.count)).replacingOccurrences(of: "\\", with: "/")
            guard isSafeRelativeMarkdownPath(rel) else { continue }

            let info = inferProjectAndBucket(fromRelativePath: rel)
            if !includeArchived && info.isArchived {
                continue
            }
            guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }

            let parsed = parseMarkdownDocument(
                raw,
                project: info.project,
                bucket: info.bucket,
                isArchived: info.isArchived,
                relativePath: rel,
                localFilePath: fileURL.path
            )
            for item in parsed {
                if let existing = byKey[item.id] {
                    if compareLWW(item, existing) == .orderedDescending {
                        byKey[item.id] = item
                    }
                } else {
                    byKey[item.id] = item
                }
            }
        }

        return byKey.values.sorted { lhs, rhs in
            let ld = lhs.effectiveDate ?? .distantPast
            let rd = rhs.effectiveDate ?? .distantPast
            if ld != rd { return ld > rd }
            if lhs.effectiveUpdatedAt != rhs.effectiveUpdatedAt {
                return lhs.effectiveUpdatedAt > rhs.effectiveUpdatedAt
            }
            return lhs.id < rhs.id
        }
    }

    static func collectLocalMarkdownMap(root: URL) -> [String: String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [:] }
        let resolvedRoot = root.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var map: [String: String] = [:]
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true, fileURL.pathExtension.lowercased() == "md" else {
                continue
            }
            let filePath = fileURL.resolvingSymlinksInPath().path
            guard filePath.hasPrefix(rootPrefix) else { continue }
            let rel = String(filePath.dropFirst(rootPrefix.count)).replacingOccurrences(of: "\\", with: "/")
            guard isSafeRelativeMarkdownPath(rel),
                  let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }
            map[rel] = raw
        }
        return map
    }

    static func writeLocalMarkdownMap(_ map: [String: String], root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (rel, content) in map {
            guard isSafeRelativeMarkdownPath(rel) else { continue }
            let dest = root.appendingPathComponent(rel, isDirectory: false)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).tmp.\(UUID().uuidString)")
            try content.write(to: tmp, atomically: false, encoding: .utf8)
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        }
    }

    // MARK: - Private Parsing Helpers

    private struct MarkerMeta {
        let id: String
        let ts: String
        let updatedAt: String?
        let host: String
        let task: String?
        let bucket: String?
        let deleted: Bool
        let summary: String?
        let paths: [String]
        let utility: Int
        let exposures: Int
        let expansions: Int
        let invalidatedAt: String?
        let supersededBy: String?
    }

    private static func percentDecodeAttr(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    private static func parseMarkerLine(_ line: String) -> MarkerMeta? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<!-- loop-mem:"),
              trimmed.hasSuffix("-->") else {
            return nil
        }
        let startIdx = trimmed.index(trimmed.startIndex, offsetBy: "<!-- loop-mem:".count)
        let endIdx = trimmed.index(trimmed.endIndex, offsetBy: -"-->".count)
        let inner = trimmed[startIdx..<endIdx].trimmingCharacters(in: .whitespacesAndNewlines)

        var id = ""
        var ts = ""
        var updatedAt: String? = nil
        var host = "local"
        var task: String? = nil
        var bucket: String? = nil
        var deleted = false
        var summary: String? = nil
        var paths: [String] = []
        var utility = 0
        var exposures = 0
        var expansions = 0
        var invalidatedAt: String? = nil
        var supersededBy: String? = nil

        for part in inner.split(whereSeparator: \.isWhitespace) {
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eqIdx])
            let val = String(part[part.index(after: eqIdx)...])
            switch key {
            case "id":
                id = val
            case "ts":
                ts = val
            case "updated_at":
                if !val.isEmpty && val != "-" { updatedAt = val }
            case "host":
                if !val.isEmpty { host = val }
            case "task":
                if !val.isEmpty && val != "-" { task = val }
            case "bucket":
                if !val.isEmpty && val != "-" { bucket = val }
            case "deleted":
                deleted = (val == "1" || val == "true" || val == "yes")
            case "summary":
                if !val.isEmpty && val != "-" {
                    let dec = percentDecodeAttr(val).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !dec.isEmpty { summary = dec }
                }
            case "paths":
                if !val.isEmpty && val != "-" {
                    paths = val
                        .split(separator: ",")
                        .map { percentDecodeAttr(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                }
            case "utility":
                if let n = Int(val) { utility = n }
            case "exposures":
                if let n = Int(val), n >= 0 { exposures = n }
            case "expansions":
                if let n = Int(val), n >= 0 { expansions = n }
            case "invalidated_at":
                if !val.isEmpty && val != "-" { invalidatedAt = val }
            case "superseded_by":
                if !val.isEmpty && val != "-" {
                    let dec = percentDecodeAttr(val).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !dec.isEmpty { supersededBy = dec }
                }
            default:
                break
            }
        }
        guard !id.isEmpty else { return nil }
        if ts.isEmpty, let updatedAt { ts = updatedAt }
        return MarkerMeta(
            id: id,
            ts: ts,
            updatedAt: updatedAt,
            host: host,
            task: task,
            bucket: bucket,
            deleted: deleted,
            summary: summary,
            paths: paths,
            utility: utility,
            exposures: exposures,
            expansions: expansions,
            invalidatedAt: invalidatedAt,
            supersededBy: supersededBy
        )
    }

    private static func stripDisplayPrefix(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("-") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("**["), let range = s.range(of: "]**") {
            return String(s[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func compareTimestamps(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let ld = TimestampParser.date(from: lhs),
           let rd = TimestampParser.date(from: rhs) {
            if ld < rd { return .orderedAscending }
            if ld > rd { return .orderedDescending }
            return .orderedSame
        }
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }

    private static func relevanceScore(
        _ entry: MemoryEntryItem,
        normalizedProject: String?,
        queryTokens: [String]
    ) -> Int {
        var score = 0
        if let normalizedProject,
           entry.project.caseInsensitiveCompare(normalizedProject) == .orderedSame {
            score += 20
        }
        if !queryTokens.isEmpty {
            let hay = entry.text.lowercased()
            let hits = queryTokens.filter { hay.contains($0) }.count
            score += hits * 15
        }
        return score
    }

    private static func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF)
    }

    private static func compareLWW(_ lhs: MemoryEntryItem, _ rhs: MemoryEntryItem) -> ComparisonResult {
        if let ld = lhs.effectiveDate, let rd = rhs.effectiveDate {
            if ld != rd {
                return ld < rd ? .orderedAscending : .orderedDescending
            }
        } else if lhs.effectiveUpdatedAt != rhs.effectiveUpdatedAt {
            return lhs.effectiveUpdatedAt < rhs.effectiveUpdatedAt ? .orderedAscending : .orderedDescending
        }
        if lhs.deleted != rhs.deleted {
            return lhs.deleted ? .orderedDescending : .orderedAscending
        }
        if lhs.isInvalidated != rhs.isInvalidated {
            return lhs.isInvalidated ? .orderedDescending : .orderedAscending
        }
        if lhs.utility != rhs.utility {
            return lhs.utility < rhs.utility ? .orderedAscending : .orderedDescending
        }
        if lhs.expansions != rhs.expansions {
            return lhs.expansions < rhs.expansions ? .orderedAscending : .orderedDescending
        }
        if lhs.exposures != rhs.exposures {
            return lhs.exposures < rhs.exposures ? .orderedAscending : .orderedDescending
        }
        if lhs.text != rhs.text {
            return lhs.text < rhs.text ? .orderedAscending : .orderedDescending
        }
        if lhs.host != rhs.host {
            return lhs.host < rhs.host ? .orderedAscending : .orderedDescending
        }
        let lTask = lhs.taskRef ?? ""
        let rTask = rhs.taskRef ?? ""
        if lTask != rTask {
            return lTask < rTask ? .orderedAscending : .orderedDescending
        }
        if lhs.isArchived != rhs.isArchived {
            return lhs.isArchived ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}

// MARK: - Instruction Mount Service (~/AGENTS.md)

enum MemoryInstructionMountService {
    static let startMarker = "<!-- loop-shared-memory:start -->"
    static let endMarker = "<!-- loop-shared-memory:end -->"
    static let filenames = ["AGENTS.md"]

    static let managedBlock = """
    <!-- loop-shared-memory:start -->
    ## Loop Shared Memory

    - Canonical cross-host Markdown memory lives at `~/.local/share/loop/memory/` (synced bidirectionally with the `p620` hub via `loop-supervisor memory-sync`).
    - Read relevant prior decisions and research before non-trivial tasks: `loop-supervisor memory-read --project <project>` (or inspect `~/.local/share/loop/memory/global/decisions.md` and `~/.local/share/loop/memory/projects/<project>/`).
    - Record durable cross-host decisions or research findings via `loop-supervisor memory-write --project <project> --bucket <decisions|research> "<note>"`.
    <!-- loop-shared-memory:end -->
    """

    static func checkMounts(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [InstructionMountItem] {
        let fm = FileManager.default
        return filenames.map { name in
            let url = homeDirectory.appendingPathComponent(name, isDirectory: false)
            guard fm.fileExists(atPath: url.path) else {
                return InstructionMountItem(filename: name, path: url.path, state: .fileMissing)
            }
            let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let isMounted = content.contains(startMarker)
                || content.contains(".local/share/loop/memory")
                || content.contains("Loop Shared Memory")
            return InstructionMountItem(
                filename: name,
                path: url.path,
                state: isMounted ? .mounted : .missingReference
            )
        }
    }

    @discardableResult
    static func repairMounts(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> [InstructionMountItem] {
        let fm = FileManager.default
        for name in filenames {
            let url = homeDirectory.appendingPathComponent(name, isDirectory: false)
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let updated: String
            if let startRange = existing.range(of: startMarker),
               let endRange = existing.range(of: endMarker),
               startRange.lowerBound <= endRange.lowerBound {
                var copy = existing
                copy.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: managedBlock)
                updated = copy.hasSuffix("\n") ? copy : copy + "\n"
            } else if existing.contains(".local/share/loop/memory") || existing.contains("Loop Shared Memory") {
                continue
            } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated = managedBlock + "\n"
            } else {
                let trimmed = existing.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                updated = trimmed + "\n\n" + managedBlock + "\n"
            }

            let tmp = homeDirectory.appendingPathComponent(".\(name).tmp.\(UUID().uuidString)")
            try updated.write(to: tmp, atomically: false, encoding: .utf8)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        }
        return checkMounts(homeDirectory: homeDirectory)
    }
}

// MARK: - Memory Store

private struct MemoryDiskSnapshot: Sendable {
    let entries: [MemoryEntryItem]
    let activeEntries: [MemoryEntryItem]
    let totalActiveCount: Int
    let globalActiveCount: Int
    let invalidatedEntriesCount: Int
    let projectsWithActiveCounts: [(name: String, count: Int)]
    let availableProjects: [String]
    let meshNodeStatuses: [MeshNodeStatus]
    let mountItems: [InstructionMountItem]
    let promptPreview: MemoryPromptPreview

    static func emptyMeshNodeStatuses(localNodeLabel: String) -> [MeshNodeStatus] {
        ["p620", "imac", "air"].map { node in
            MeshNodeStatus(
                node: node,
                isLocal: localNodeLabel == node,
                isHub: node == "p620",
                entryCount: 0,
                lastActivityDate: nil
            )
        }
    }

    static func load(
        root: URL,
        homeDirectory: URL,
        localNodeLabel: String,
        scope: MemoryScope,
        query: String
    ) -> MemoryDiskSnapshot {
        let mounts = MemoryInstructionMountService.checkMounts(homeDirectory: homeDirectory)
        let scanned = MemoryMarkdownCodec.scanEntries(root: root, includeArchived: false)
        let preview = MemoryMarkdownCodec.renderPromptPreview(
            entries: scanned,
            scope: scope,
            query: query
        )

        var active: [MemoryEntryItem] = []
        active.reserveCapacity(scanned.count)
        var globalCount = 0
        var invalidatedCount = 0
        var projectCounts: [String: Int] = [:]
        var allProjectNames = Set<String>()
        var nodeCounts: [String: Int] = ["p620": 0, "imac": 0, "air": 0]
        var nodeLatestDate: [String: Date] = [:]

        for entry in scanned {
            if entry.project != "global" {
                allProjectNames.insert(entry.project)
            }
            if !entry.deleted && !entry.isArchived {
                if entry.isInvalidated {
                    invalidatedCount += 1
                } else {
                    active.append(entry)
                    if entry.project == "global" {
                        globalCount += 1
                    } else {
                        projectCounts[entry.project, default: 0] += 1
                    }
                    let node = entry.lowercasedHost
                    if nodeCounts[node] != nil {
                        nodeCounts[node, default: 0] += 1
                        if let dt = entry.effectiveDate {
                            if let prev = nodeLatestDate[node] {
                                if dt > prev { nodeLatestDate[node] = dt }
                            } else {
                                nodeLatestDate[node] = dt
                            }
                        }
                    }
                }
            }
        }

        let sortedProjectCounts = projectCounts
            .map { (name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let sortedAvailableProjects = allProjectNames
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let meshStatuses = ["p620", "imac", "air"].map { node in
            MeshNodeStatus(
                node: node,
                isLocal: localNodeLabel == node,
                isHub: node == "p620",
                entryCount: nodeCounts[node] ?? 0,
                lastActivityDate: nodeLatestDate[node]
            )
        }

        return MemoryDiskSnapshot(
            entries: scanned,
            activeEntries: active,
            totalActiveCount: active.count,
            globalActiveCount: globalCount,
            invalidatedEntriesCount: invalidatedCount,
            projectsWithActiveCounts: sortedProjectCounts,
            availableProjects: sortedAvailableProjects,
            meshNodeStatuses: meshStatuses,
            mountItems: mounts,
            promptPreview: preview
        )
    }
}

@MainActor
final class MemoryStore: ObservableObject {
    typealias ProcessRunner = @Sendable (_ executable: String, _ arguments: [String], _ stdinData: Data?) -> (status: Int32, stdout: String, stderr: String)

    static let shared = MemoryStore()

    @Published private(set) var entries: [MemoryEntryItem] = []
    @Published private(set) var entriesRevision: UInt64 = 0
    @Published private(set) var promptPreview: MemoryPromptPreview?
    @Published private(set) var lastSyncReport: MemorySyncReport?
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var isSyncing = false
    @Published private(set) var isMutating = false
    @Published private(set) var isConsolidating = false
    @Published private(set) var lastConsolidateMessage: String?
    @Published private(set) var isLearningSkill = false
    @Published private(set) var lastLearnMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var mountItems: [InstructionMountItem] = []
    @Published private(set) var localBinaryPath: String?
    @Published private(set) var usingSSHRelayFallback = false
    @Published private(set) var localNodeLabel: String
    @Published private(set) var pendingUndoEntry: MemoryEntryItem?

    private(set) var activeEntries: [MemoryEntryItem] = []
    private(set) var invalidatedEntriesCount: Int = 0
    private(set) var totalActiveCount: Int = 0
    private(set) var globalActiveCount: Int = 0
    private(set) var projectsWithActiveCounts: [(name: String, count: Int)] = []
    private(set) var availableProjects: [String] = []
    private(set) var meshNodeStatuses: [MeshNodeStatus] = []

    private let customMemoryRootURL: URL?
    private let mountHomeDirectory: URL
    private let localBinaryResolver: @MainActor () -> String?
    private let processRunner: ProcessRunner

    private var activeScope: MemoryScope = .all
    private var activeQuery: String = ""
    private var pollTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var undoClearTask: Task<Void, Never>?

    init(
        memoryRoot: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        localNodeLabel: String? = nil,
        localBinaryResolver: (@MainActor () -> String?)? = nil,
        processRunner: @escaping ProcessRunner = { DispatchClient.runProcess(executable: $0, arguments: $1, stdinData: $2) }
    ) {
        let resolvedBinaryFn = localBinaryResolver ?? { Self.resolveLocalSupervisorBinary() }
        let detectedLabel = localNodeLabel ?? MemoryNodeIdentity.detectLocalNodeLabel()
        self.customMemoryRootURL = memoryRoot
        self.mountHomeDirectory = homeDirectory
        self.localBinaryResolver = resolvedBinaryFn
        self.processRunner = processRunner
        self.localNodeLabel = detectedLabel
        self.localBinaryPath = resolvedBinaryFn()
        self.meshNodeStatuses = MemoryDiskSnapshot.emptyMeshNodeStatuses(localNodeLabel: detectedLabel)
    }

    var memoryRootURL: URL {
        customMemoryRootURL ?? MemoryMarkdownCodec.defaultMemoryRoot()
    }

    var hasLocalSupervisor: Bool {
        localBinaryPath != nil
    }

    var isUsingLocalKernel: Bool {
        hasLocalSupervisor && !usingSSHRelayFallback
    }

    var allMountsHealthy: Bool {
        !mountItems.isEmpty && mountItems.allSatisfy { $0.state == .mounted }
    }

    private func applyDiskSnapshot(_ snapshot: MemoryDiskSnapshot) {
        activeEntries = snapshot.activeEntries
        invalidatedEntriesCount = snapshot.invalidatedEntriesCount
        totalActiveCount = snapshot.totalActiveCount
        globalActiveCount = snapshot.globalActiveCount
        projectsWithActiveCounts = snapshot.projectsWithActiveCounts
        availableProjects = snapshot.availableProjects
        meshNodeStatuses = snapshot.meshNodeStatuses
        mountItems = snapshot.mountItems
        if entries != snapshot.entries {
            entries = snapshot.entries
            entriesRevision &+= 1
        }
        promptPreview = snapshot.promptPreview
    }

    private func loadDiskSnapshotOffMain(scope: MemoryScope, query: String) async -> MemoryDiskSnapshot {
        let root = memoryRootURL
        let home = mountHomeDirectory
        let nodeLabel = localNodeLabel
        return await Task.detached(priority: .userInitiated) {
            MemoryDiskSnapshot.load(
                root: root,
                homeDirectory: home,
                localNodeLabel: nodeLabel,
                scope: scope,
                query: query
            )
        }.value
    }

    // MARK: - Lifecycle & Polling

    func startPolling(sshAlias: String, scope: MemoryScope, query: String) {
        stopPolling()
        activeScope = scope
        activeQuery = query
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.reloadFromDiskAsync(scope: scope, query: query)
            if Task.isCancelled { return }
            await self.syncNow(sshAlias: sshAlias, scope: self.activeScope, query: self.activeQuery)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { break }
                await self.syncNow(sshAlias: sshAlias, scope: self.activeScope, query: self.activeQuery, silent: true)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        previewTask?.cancel()
        previewTask = nil
    }

    func reloadFromDisk(scope: MemoryScope? = nil, query: String? = nil) {
        let resolvedScope = scope ?? activeScope
        let resolvedQuery = query ?? activeQuery
        activeScope = resolvedScope
        activeQuery = resolvedQuery
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            await self?.reloadFromDiskAsync(scope: resolvedScope, query: resolvedQuery)
        }
    }

    func reloadFromDiskAsync(scope: MemoryScope? = nil, query: String? = nil) async {
        let resolvedScope = scope ?? activeScope
        let resolvedQuery = query ?? activeQuery
        activeScope = resolvedScope
        activeQuery = resolvedQuery

        let bin = localBinaryResolver()
        let snapshot = await loadDiskSnapshotOffMain(scope: resolvedScope, query: resolvedQuery)
        localBinaryPath = bin
        applyDiskSnapshot(snapshot)
    }

    func repairInstructionMounts() {
        do {
            mountItems = try MemoryInstructionMountService.repairMounts(homeDirectory: mountHomeDirectory)
            errorMessage = nil
        } catch {
            errorMessage = "挂载指令文件失败：\(error.localizedDescription)"
        }
    }

    func dismissUndoBanner() {
        undoClearTask?.cancel()
        undoClearTask = nil
        pendingUndoEntry = nil
    }

    // MARK: - Sync & Preview

    func syncNow(sshAlias: String, scope: MemoryScope, query: String, silent: Bool = false) async {
        activeScope = scope
        activeQuery = query
        guard !isSyncing else { return }
        if !silent { isSyncing = true }
        defer { if !silent { isSyncing = false } }

        let bin = localBinaryResolver()
        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias

        do {
            var report: MemorySyncReport?
            var usedFallback = (bin == nil)

            if let bin {
                let runner = processRunner
                let output = await Task.detached(priority: .userInitiated) {
                    runner(bin, ["memory-sync", "--peer", peer], nil)
                }.value
                if output.status == 0 {
                    if let data = output.stdout.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(MemorySyncReport.self, from: data) {
                        report = decoded
                    }
                    usedFallback = false
                } else if Self.isUnknownSubcommandError(stderr: output.stderr, stdout: output.stdout) {
                    report = try await syncViaMergeStdin(sshAlias: peer)
                    usedFallback = true
                } else {
                    throw MemoryStoreError.commandFailed(output.stderr, output.status)
                }
            } else {
                report = try await syncViaMergeStdin(sshAlias: peer)
            }

            let snapshot = await loadDiskSnapshotOffMain(scope: activeScope, query: activeQuery)

            // Apply all published state atomically after completion to prevent layout flicker.
            localBinaryPath = bin
            usingSSHRelayFallback = usedFallback
            applyDiskSnapshot(snapshot)
            if let report {
                lastSyncReport = report
            }
            lastSyncDate = Date()
            errorMessage = nil
        } catch {
            let snapshot = await loadDiskSnapshotOffMain(scope: activeScope, query: activeQuery)

            localBinaryPath = bin
            applyDiskSnapshot(snapshot)
            if !silent || lastSyncDate == nil {
                errorMessage = error.localizedDescription
            }
        }
    }

    func refreshPromptPreview(scope: MemoryScope, query: String) {
        activeScope = scope
        activeQuery = query
        let snapshotEntries = entries
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            let preview = await Task.detached(priority: .userInitiated) {
                MemoryMarkdownCodec.renderPromptPreview(
                    entries: snapshotEntries,
                    scope: scope,
                    query: query
                )
            }.value
            guard !Task.isCancelled else { return }
            self?.promptPreview = preview
        }
    }

    // MARK: - Mutations (Local Binary or Air SSH Hub Fallback)

    @discardableResult
    func writeEntry(
        project: String?,
        bucket: MemoryBucket,
        text: String,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        self.activeScope = activeScope
        self.activeQuery = query
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let normalizedProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        var baseArgs = ["memory-write", "--bucket", bucket.rawValue, "--host", localNodeLabel]
        if let normalizedProj, !normalizedProj.isEmpty, normalizedProj.lowercased() != "global" {
            baseArgs.append(contentsOf: ["--project", normalizedProj])
        }

        let localArgs = baseArgs + ["--peer", peer, "--text", trimmedText]
        let remoteArgs = baseArgs + ["--no-sync", "--text", trimmedText]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: query)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func editEntry(
        _ entry: MemoryEntryItem,
        newText: String,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        self.activeScope = activeScope
        self.activeQuery = query
        let trimmedText = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let baseArgs = ["memory-edit", "--id", entry.id, "--host", localNodeLabel]
        let localArgs = baseArgs + ["--peer", peer, "--text", trimmedText]
        let remoteArgs = baseArgs + ["--no-sync", "--text", trimmedText]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: query)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func deleteEntry(
        _ entry: MemoryEntryItem,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        self.activeScope = activeScope
        self.activeQuery = query
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let baseArgs = ["memory-delete", "--id", entry.id]
        let localArgs = baseArgs + ["--peer", peer]
        let remoteArgs = baseArgs + ["--no-sync"]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            scheduleUndoBanner(for: entry)
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: query)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func softInvalidateEntry(
        _ entry: MemoryEntryItem,
        reason: String = "manual",
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        self.activeScope = activeScope
        self.activeQuery = query
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let cleanReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "manual" : reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseArgs = ["memory-invalidate", "--id", entry.id, "--by", cleanReason]
        let localArgs = baseArgs + ["--peer", peer]
        let remoteArgs = baseArgs + ["--no-sync"]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: query)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func restoreEntry(
        _ entry: MemoryEntryItem,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        self.activeScope = activeScope
        self.activeQuery = query
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let baseArgs = ["memory-restore", "--id", entry.id]
        let localArgs = baseArgs + ["--peer", peer]
        let remoteArgs = baseArgs + ["--no-sync"]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            if pendingUndoEntry?.id == entry.id {
                dismissUndoBanner()
            }
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: query)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func consolidateMemory(
        project: String?,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> MemoryConsolidateReport? {
        guard !isConsolidating else { return nil }
        self.activeScope = activeScope
        self.activeQuery = query
        isConsolidating = true
        defer { isConsolidating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let normalizedProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        var baseArgs = ["memory-consolidate", "--host", localNodeLabel]
        if let normalizedProj, !normalizedProj.isEmpty {
            baseArgs.append(contentsOf: ["--project", normalizedProj])
        } else {
            baseArgs.append(contentsOf: ["--project", "global"])
        }
        let localArgs = baseArgs + ["--peer", peer]
        let remoteArgs = baseArgs + ["--no-sync"]

        do {
            let bin = localBinaryResolver()
            let stdout: String
            var usedFallback = false
            var syncReport: MemorySyncReport?

            if let bin {
                let runner = processRunner
                let result = await Task.detached(priority: .userInitiated) {
                    runner(bin, localArgs, nil)
                }.value
                if result.status == 0 {
                    stdout = result.stdout
                } else if Self.isUnknownSubcommandError(stderr: result.stderr, stdout: result.stdout) {
                    stdout = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
                    syncReport = try await syncViaMergeStdin(sshAlias: peer)
                    usedFallback = true
                } else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                stdout = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
                syncReport = try await syncViaMergeStdin(sshAlias: peer)
                usedFallback = true
            }

            var decodedReport: MemoryConsolidateReport?
            var batchSummary: String?
            if let data = stdout.data(using: .utf8) {
                if let envelope = try? JSONDecoder().decode(MemoryConsolidateEnvelope.self, from: data) {
                    decodedReport = envelope.report
                    if syncReport == nil { syncReport = envelope.synced }
                } else if let batch = try? JSONDecoder().decode(MemoryConsolidateBatchEnvelope.self, from: data) {
                    if syncReport == nil { syncReport = batch.synced }
                    let merged = batch.reports.reduce(0) { $0 + $1.mergedCount }
                    let archived = batch.reports.reduce(0) { $0 + $1.archivedCount }
                    let demoted = batch.reports.reduce(0) { $0 + $1.demotedToProject }
                    batchSummary = "全库蒸馏完成（\(batch.reports.count) 个作用域）：合并 \(merged) 组、归档 \(archived) 条、下沉 \(demoted) 条"
                    decodedReport = batch.reports.first
                }
            }

            await applyMutationSuccess(
                outcome: MutationExecutionOutcome(
                    syncReport: syncReport,
                    usedSSHFallback: usedFallback,
                    resolvedBinary: bin
                ),
                scope: activeScope,
                query: query
            )
            if let batchSummary {
                lastConsolidateMessage = batchSummary
            } else if let report = decodedReport {
                lastConsolidateMessage = report.summary
            } else {
                lastConsolidateMessage = "记忆整理已完成"
            }
            return decodedReport
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func learnSkill(
        input: String,
        sourceURL: String? = nil,
        fileURLs: [URL] = [],
        capsuleID: String? = nil,
        workspace: String? = nil,
        sshAlias: String
    ) async -> MemoryLearnSkillReport? {
        guard !isLearningSkill else { return nil }
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSourceURL = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasExplicitURL = trimmedSourceURL.lowercased().hasPrefix("http://")
            || trimmedSourceURL.lowercased().hasPrefix("https://")
        guard !trimmedInput.isEmpty || !fileURLs.isEmpty || hasExplicitURL else { return nil }

        isLearningSkill = true
        defer { isLearningSkill = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let normalizedCap = capsuleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedWs = workspace?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isURL = trimmedInput.lowercased().hasPrefix("http://") || trimmedInput.lowercased().hasPrefix("https://")

        var localArgs = ["memory-learn", "--peer", peer]
        var remoteArgs = ["memory-learn", "--no-sync"]

        if let normalizedCap, !normalizedCap.isEmpty, normalizedCap.lowercased() != "auto" {
            localArgs.append(contentsOf: ["--capsule", normalizedCap])
            remoteArgs.append(contentsOf: ["--capsule", normalizedCap])
        }
        if let normalizedWs, !normalizedWs.isEmpty {
            localArgs.append(contentsOf: ["--workspace", normalizedWs])
            remoteArgs.append(contentsOf: ["--workspace", normalizedWs])
        }

        if let firstFile = fileURLs.first {
            localArgs.append(contentsOf: ["--file", firstFile.path])
            if !trimmedInput.isEmpty {
                localArgs.append(contentsOf: ["--text", trimmedInput])
            }
            // For remote SSH fallback, inline local file text off the main thread so P620 does not need Air's local path.
            let urlsToRead = Array(fileURLs.prefix(3))
            let remoteText = await Task.detached(priority: .userInitiated) {
                var combined = trimmedInput
                for fileURL in urlsToRead {
                    if let raw = try? String(contentsOf: fileURL, encoding: .utf8) {
                        let snippet = String(raw.prefix(6000))
                        let header = "\n[File: \(fileURL.lastPathComponent)]\n"
                        combined += header + snippet
                    }
                }
                return combined.trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
            if !remoteText.isEmpty {
                remoteArgs.append(contentsOf: ["--text", remoteText])
            } else {
                remoteArgs.append(contentsOf: ["--file", firstFile.path])
            }
        } else if hasExplicitURL {
            localArgs.append(contentsOf: ["--url", trimmedSourceURL])
            remoteArgs.append(contentsOf: ["--url", trimmedSourceURL])
            if !trimmedInput.isEmpty {
                localArgs.append(contentsOf: ["--text", trimmedInput])
                remoteArgs.append(contentsOf: ["--text", trimmedInput])
            }
        } else if isURL {
            localArgs.append(contentsOf: ["--url", trimmedInput])
            remoteArgs.append(contentsOf: ["--url", trimmedInput])
        } else {
            localArgs.append(contentsOf: ["--text", trimmedInput])
            remoteArgs.append(contentsOf: ["--text", trimmedInput])
        }

        do {
            let bin = localBinaryResolver()
            let stdout: String
            var usedFallback = false
            var syncReport: MemorySyncReport?

            if let bin {
                let runner = processRunner
                let result = await Task.detached(priority: .userInitiated) {
                    runner(bin, localArgs, nil)
                }.value
                if result.status == 0 {
                    stdout = result.stdout
                } else if Self.isUnknownSubcommandError(stderr: result.stderr, stdout: result.stdout) {
                    stdout = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
                    syncReport = try await syncViaMergeStdin(sshAlias: peer)
                    usedFallback = true
                } else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                stdout = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
                syncReport = try await syncViaMergeStdin(sshAlias: peer)
                usedFallback = true
            }

            var decodedReport: MemoryLearnSkillReport?
            if let data = stdout.data(using: .utf8),
               let envelope = try? JSONDecoder().decode(MemoryLearnSkillEnvelope.self, from: data) {
                decodedReport = envelope.report.toModel()
                if syncReport == nil { syncReport = envelope.synced }
            }

            await applyMutationSuccess(
                outcome: MutationExecutionOutcome(
                    syncReport: syncReport,
                    usedSSHFallback: usedFallback,
                    resolvedBinary: bin
                ),
                scope: activeScope,
                query: activeQuery
            )
            if let report = decodedReport {
                lastLearnMessage = report.summary.isEmpty
                    ? "已学习 → \(report.capsuleName) (\(report.afterCount)/\(MemoryCapsule.maxSkillsPerCapsule))"
                    : report.summary
            } else {
                lastLearnMessage = "技能学习已完成"
            }
            return decodedReport
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func deleteSkill(
        capsuleID: String,
        skillID: String,
        sshAlias: String
    ) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let baseArgs = ["memory-skill-delete", "--capsule", capsuleID, "--skill", skillID]
        let localArgs = baseArgs + ["--peer", peer]
        let remoteArgs = baseArgs + ["--no-sync"]

        do {
            let outcome = try await executeMutationWithFallback(
                localArgs: localArgs,
                remoteArgs: remoteArgs,
                sshAlias: peer
            )
            await applyMutationSuccess(outcome: outcome, scope: activeScope, query: activeQuery)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Subprocess & SSH Plumbing

    private struct MutationExecutionOutcome {
        let syncReport: MemorySyncReport?
        let usedSSHFallback: Bool
        let resolvedBinary: String?
    }

    private func executeMutationWithFallback(
        localArgs: [String],
        remoteArgs: [String],
        sshAlias peer: String
    ) async throws -> MutationExecutionOutcome {
        let bin = localBinaryResolver()
        if let bin {
            let runner = processRunner
            let result = await Task.detached(priority: .userInitiated) {
                runner(bin, localArgs, nil)
            }.value
            if result.status == 0 {
                return MutationExecutionOutcome(
                    syncReport: nil,
                    usedSSHFallback: false,
                    resolvedBinary: bin
                )
            }
            if Self.isUnknownSubcommandError(stderr: result.stderr, stdout: result.stdout) {
                _ = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
                let report = try await syncViaMergeStdin(sshAlias: peer)
                return MutationExecutionOutcome(
                    syncReport: report,
                    usedSSHFallback: true,
                    resolvedBinary: bin
                )
            }
            throw MemoryStoreError.commandFailed(result.stderr, result.status)
        }

        _ = try await runRemoteSupervisor(remoteArgs, sshAlias: peer)
        let report = try await syncViaMergeStdin(sshAlias: peer)
        return MutationExecutionOutcome(
            syncReport: report,
            usedSSHFallback: true,
            resolvedBinary: nil
        )
    }

    private func applyMutationSuccess(
        outcome: MutationExecutionOutcome,
        scope: MemoryScope,
        query: String
    ) async {
        let snapshot = await loadDiskSnapshotOffMain(scope: scope, query: query)

        localBinaryPath = outcome.resolvedBinary
        usingSSHRelayFallback = outcome.usedSSHFallback
        applyDiskSnapshot(snapshot)
        if let report = outcome.syncReport {
            lastSyncReport = report
        }
        lastSyncDate = Date()
        errorMessage = nil
    }

    private func scheduleUndoBanner(for entry: MemoryEntryItem) {
        undoClearTask?.cancel()
        pendingUndoEntry = entry
        undoClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.pendingUndoEntry?.id == entry.id {
                self?.pendingUndoEntry = nil
            }
        }
    }

    private func runRemoteSupervisor(_ args: [String], sshAlias: String, stdinData: Data? = nil) async throws -> String {
        let quotedArgs = args.map(Self.shellQuote).joined(separator: " ")
        let remoteCmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" loop-supervisor \(quotedArgs)"
        let sshArgs = Self.sshBaseArguments(alias: sshAlias) + [remoteCmd]
        let runner = processRunner
        let output = await Task.detached(priority: .userInitiated) {
            runner("/usr/bin/ssh", sshArgs, stdinData)
        }.value
        guard output.status == 0 else {
            throw MemoryStoreError.commandFailed(output.stderr, output.status)
        }
        return output.stdout
    }

    private func syncViaMergeStdin(sshAlias: String) async throws -> MemorySyncReport {
        let root = memoryRootURL
        let payload = try await Task.detached(priority: .userInitiated) {
            let localSnapshot = MemoryMarkdownCodec.collectLocalMarkdownMap(root: root)
            return try JSONEncoder().encode(localSnapshot)
        }.value
        let stdout = try await runRemoteSupervisor(["memory-merge-stdin"], sshAlias: sshAlias, stdinData: payload)
        guard let data = stdout.data(using: .utf8) else {
            throw MemoryStoreError.invalidResponse("memory-merge-stdin 返回空输出")
        }
        return try await Task.detached(priority: .userInitiated) {
            let mergedMap = try JSONDecoder().decode([String: String].self, from: data)
            try MemoryMarkdownCodec.writeLocalMarkdownMap(mergedMap, root: root)
            let activeCount = MemoryMarkdownCodec.scanEntries(root: root, includeArchived: false)
                .filter { !$0.deleted && !$0.isArchived }
                .count
            return MemorySyncReport(
                peer: sshAlias,
                filesMerged: mergedMap.count,
                entriesTotal: activeCount,
                pushedToPeer: true
            )
        }.value
    }

    static func isUnknownSubcommandError(stderr: String, stdout: String = "") -> Bool {
        let combined = "\(stderr)\n\(stdout)"
        return combined.range(of: "UNKNOWN_SUBCOMMAND", options: [.caseInsensitive]) != nil
    }

    static func resolveLocalSupervisorBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let custom = environment["LOOP_SUPERVISOR_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            candidates.append(custom)
        }
        candidates.append(homeDirectory.appendingPathComponent(".local/bin/loop-supervisor").path)
        candidates.append("/opt/homebrew/bin/loop-supervisor")
        candidates.append("/usr/local/bin/loop-supervisor")
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func sshBaseArguments(alias: String) -> [String] {
        [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=~/.ssh/cm-loop-%C",
            "-o", "ControlPersist=120",
            "-T", alias
        ]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

enum MemoryStoreError: LocalizedError {
    case commandFailed(String, Int32)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let stderr, let code):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "loop-supervisor 执行失败（exit \(code)）" : trimmed
        case .invalidResponse(let detail):
            return detail
        }
    }
}
