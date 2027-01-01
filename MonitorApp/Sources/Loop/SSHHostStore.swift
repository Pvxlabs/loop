import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Models

struct ComposerAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let name: String
    let isDirectory: Bool
    let byteSize: Int64?

    init(url: URL) {
        self.id = UUID()
        self.url = url
        self.name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        self.isDirectory = values?.isDirectory == true
        self.byteSize = values?.fileSize.map(Int64.init)
    }

    var isImage: Bool {
        guard !isDirectory else { return false }
        let ext = url.pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp", "svg"].contains(ext)
    }

    var symbolName: String {
        if isDirectory { return "folder.fill" }
        let ext = url.pathExtension.lowercased()
        if isImage { return "photo" }
        if ["pdf"].contains(ext) { return "doc.richtext" }
        if ["swift", "rs", "py", "ts", "tsx", "js", "json", "toml", "yaml", "yml", "sh", "md", "c", "cpp", "h"].contains(ext) {
            return "doc.text"
        }
        if ["zip", "tar", "gz", "tgz", "xz"].contains(ext) { return "doc.zipper" }
        return "paperclip"
    }

    var sizeText: String? {
        if isDirectory { return "文件夹" }
        guard let byteSize, byteSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
    }

    @MainActor
    static func pickViaOpenPanel() -> [ComposerAttachment] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "添加附件"
        panel.message = "选择要附加到当前 Loop 对话的文件、图片或目录"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map(ComposerAttachment.init(url:))
    }

    static func composeDisplayPrompt(text: String, attachments: [ComposerAttachment]) -> String {
        guard !attachments.isEmpty else { return text }
        let names = attachments.map(\.name).joined(separator: " · ")
        return "\(text)\n\n📎 \(names)"
    }

    static func composeWirePrompt(text: String, staged: [(name: String, path: String)]) -> String {
        guard !staged.isEmpty else { return text }
        let lines = staged.map { "- \($0.name): \($0.path)" }.joined(separator: "\n")
        return "\(text)\n\n[Attachments]\n\(lines)"
    }

    nonisolated static func directoryOrFileSize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        }
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var sum: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true,
               let sz = vals.fileSize {
                sum += Int64(sz)
            }
        }
        return sum
    }
}

enum ExecutionTarget: Hashable, Codable {
    case local
    case ssh(alias: String)

    var displayName: String {
        switch self {
        case .local: return "此计算机"
        case .ssh(let alias): return alias
        }
    }

    var isSSH: Bool {
        if case .ssh = self { return true }
        return false
    }
}

struct CLIProviderOption: Identifiable, Equatable {
    let id: String
    let label: String
    let available: Bool

    static func displayName(for id: String) -> String {
        switch id.lowercased() {
        case "auto": return "Auto"
        case "claude": return "Claude Code"
        case "agy": return "AGY"
        case "pi": return "Pi"
        default: return id
        }
    }

    static func options(from detected: [String]) -> [CLIProviderOption] {
        let supported = ["pi", "agy"]
        let normalized = Set(detected.map { $0.lowercased() })
        if normalized.isEmpty {
            return supported.map { CLIProviderOption(id: $0, label: displayName(for: $0), available: true) }
        }
        return supported.map { id in
            CLIProviderOption(id: id, label: displayName(for: id), available: normalized.contains(id))
        }
    }

    static func optionsWithAuto(from detected: [String]) -> [CLIProviderOption] {
        [CLIProviderOption(id: "auto", label: "Auto", available: true)] + options(from: detected)
    }
}

enum ReasoningEffortLevel: String, CaseIterable, Codable, Identifiable {
    case low = "low"
    case medium = "medium"
    case high = "high"
    case xhigh = "xhigh"
    case max = "max"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "超高"
        case .max: return "最高"
        }
    }

    var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .xhigh: return 3
        case .max: return 4
        }
    }
}

struct CLIModelPreset: Identifiable, Equatable {
    /// Empty string `""` represents CLI-configured default model (`settings.json`).
    let id: String
    let label: String
    let shortBadge: String
    let compactBadge: String
    let supportedEfforts: [ReasoningEffortLevel]
    let usesAgyEffortSuffix: Bool
    let group: Int

    var isCLIDefault: Bool { id.isEmpty }
    var supportsEffort: Bool { !supportedEfforts.isEmpty }

    func clampedEffort(_ desired: ReasoningEffortLevel) -> ReasoningEffortLevel? {
        guard !supportedEfforts.isEmpty else { return nil }
        if supportedEfforts.contains(desired) { return desired }
        return supportedEfforts.min {
            abs($0.rank - desired.rank) < abs($1.rank - desired.rank)
        } ?? supportedEfforts.last
    }

    func resolvedDispatch(desiredEffort: ReasoningEffortLevel) -> (model: String?, effort: String?) {
        let effort = clampedEffort(desiredEffort)
        if usesAgyEffortSuffix, let effort {
            return ("\(id)-\(effort.rawValue)", effort.rawValue)
        }
        let wireModel = id.isEmpty ? nil : id
        let wireEffort = effort?.rawValue
        return (wireModel, wireEffort)
    }

    static let routingPolicyDidChangeNotification = Notification.Name("LoopRoutingPolicyDidChange")
    private static let policyLock = NSLock()
    private nonisolated(unsafe) static var cachedRoutingPolicy: RoutingPolicy = .defaultPolicy

    static func currentRoutingPolicy() -> RoutingPolicy {
        policyLock.lock()
        defer { policyLock.unlock() }
        return cachedRoutingPolicy
    }

    static func applyRoutingPolicy(_ policy: RoutingPolicy) {
        let changed: Bool = {
            policyLock.lock()
            defer { policyLock.unlock() }
            guard cachedRoutingPolicy != policy else { return false }
            cachedRoutingPolicy = policy
            return true
        }()
        if changed {
            NotificationCenter.default.post(name: routingPolicyDidChangeNotification, object: policy)
        }
    }

    /// Initial / reset model selection for each CLI driven by hot-reloadable `RoutingPolicy`.
    /// `pi` defaults to `opencode-go/deepseek-v4.1-flash`; `agy` defaults to `gemini-4-carbon`.
    static func initialModelID(for provider: String) -> String {
        let key = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let policy = currentRoutingPolicy()
        if let rawDefault = policy.providers[key]?.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDefault.isEmpty {
            let normalized = key == "agy" ? RoutingPolicy.stripAgyEffortSuffix(rawDefault) : rawDefault
            if policy.isModelAllowed(provider: key, modelID: normalized) {
                return normalized
            }
        }
        switch key {
        case "pi": return "opencode-go/deepseek-v4.1-flash"
        case "agy": return "gemini-4-carbon"
        default: return ""
        }
    }

    /// Historical catalog used to resolve display badges of already-executed tasks in transcripts.
    static func historicalCatalog(for provider: String) -> [CLIModelPreset] {
        switch provider.lowercased() {
        case "agy":
            return [
                CLIModelPreset(
                    id: "gemini-4-helium",
                    label: "Gemini 4 Helium",
                    shortBadge: "Gemini 4 Helium",
                    compactBadge: "4 Helium",
                    supportedEfforts: [.low, .medium, .high, .xhigh],
                    usesAgyEffortSuffix: true,
                    group: 1
                ),
                CLIModelPreset(
                    id: "gemini-4-neon",
                    label: "Gemini 4 Neon",
                    shortBadge: "Gemini 4 Neon",
                    compactBadge: "4 Neon",
                    supportedEfforts: [.low, .medium, .high, .xhigh],
                    usesAgyEffortSuffix: true,
                    group: 1
                ),
                CLIModelPreset(
                    id: "gemini-4-carbon",
                    label: "Gemini 4 Carbon",
                    shortBadge: "Gemini 4 Carbon",
                    compactBadge: "4 Carbon",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: true,
                    group: 1
                ),
                CLIModelPreset(
                    id: "claude-opus-5-5",
                    label: "Claude Opus 5.5",
                    shortBadge: "Claude Opus 5.5",
                    compactBadge: "Opus 5.5",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: true,
                    group: 2
                ),
                CLIModelPreset(
                    id: "claude-sonnet-5-5",
                    label: "Claude Sonnet 5.5",
                    shortBadge: "Claude Sonnet 5.5",
                    compactBadge: "Sonnet 5.5",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: true,
                    group: 2
                ),
                CLIModelPreset(
                    id: "gemini-pro-orchestrator",
                    label: "Orchestrator (Carbon)",
                    shortBadge: "Orchestrator (Carbon)",
                    compactBadge: "Orch Carbon",
                    supportedEfforts: [],
                    usesAgyEffortSuffix: false,
                    group: 3
                ),
                CLIModelPreset(
                    id: "gemini-pro-orchestrator-neon",
                    label: "Orchestrator (Neon)",
                    shortBadge: "Orchestrator (Neon)",
                    compactBadge: "Orch Neon",
                    supportedEfforts: [],
                    usesAgyEffortSuffix: false,
                    group: 3
                ),
                CLIModelPreset(
                    id: "gemini-pro-orchestrator-argon",
                    label: "Orchestrator (Argon)",
                    shortBadge: "Orchestrator (Argon)",
                    compactBadge: "Orch Argon",
                    supportedEfforts: [],
                    usesAgyEffortSuffix: false,
                    group: 3
                ),
                CLIModelPreset(
                    id: "",
                    label: "默认（跟随 CLI 配置）",
                    shortBadge: "AGY",
                    compactBadge: "AGY",
                    supportedEfforts: [.low, .medium, .high, .xhigh],
                    usesAgyEffortSuffix: false,
                    group: 0
                ),
            ]
        case "pi":
            return [
                CLIModelPreset(
                    id: "opencode-go/deepseek-v4.1-flash",
                    label: "DeepSeek V4.1 Flash",
                    shortBadge: "DeepSeek V4.1 Flash",
                    compactBadge: "DS V4.1",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: false,
                    group: 1
                ),
                CLIModelPreset(
                    id: "",
                    label: "默认（DeepSeek V4.1 Flash）",
                    shortBadge: "Pi",
                    compactBadge: "Pi",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: false,
                    group: 0
                ),
            ]
        default:
            return [
                CLIModelPreset(
                    id: "",
                    label: "默认（跟随 CLI 配置）",
                    shortBadge: "Claude Code",
                    compactBadge: "Claude",
                    supportedEfforts: [.low, .medium, .high, .xhigh, .max],
                    usesAgyEffortSuffix: false,
                    group: 0
                ),
                CLIModelPreset(
                    id: "claude-sonnet-5-5",
                    label: "Claude Sonnet 5.5",
                    shortBadge: "Claude Sonnet 5.5",
                    compactBadge: "Sonnet 5.5",
                    supportedEfforts: [.low, .medium, .high, .xhigh, .max],
                    usesAgyEffortSuffix: false,
                    group: 1
                ),
                CLIModelPreset(
                    id: "claude-opus-5-5",
                    label: "Claude Opus 5.5",
                    shortBadge: "Claude Opus 5.5",
                    compactBadge: "Opus 5.5",
                    supportedEfforts: [.low, .medium, .high, .xhigh, .max],
                    usesAgyEffortSuffix: false,
                    group: 1
                ),
                CLIModelPreset(
                    id: "fable",
                    label: "Claude Fable 5",
                    shortBadge: "Claude Fable 5",
                    compactBadge: "Fable 5",
                    supportedEfforts: [.low, .medium, .high, .xhigh, .max],
                    usesAgyEffortSuffix: false,
                    group: 1
                ),
                CLIModelPreset(
                    id: "claude-haiku-5-5",
                    label: "Claude Haiku 5.5",
                    shortBadge: "Claude Haiku 5.5",
                    compactBadge: "Haiku 5.5",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: false,
                    group: 1
                ),
                CLIModelPreset(
                    id: "deepseek-v4.1-flash",
                    label: "DeepSeek V4.1 Flash",
                    shortBadge: "DeepSeek V4.1 Flash",
                    compactBadge: "DS V4.1",
                    supportedEfforts: [.low, .medium, .high],
                    usesAgyEffortSuffix: false,
                    group: 2
                ),
            ]
        }
    }

    /// Active selectable model presets filtered and augmented live by `RoutingPolicy` (`/v1/routing/policy`).
    static func allPresets(for provider: String) -> [CLIModelPreset] {
        let key = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let policy = currentRoutingPolicy()
        var filtered = historicalCatalog(for: key).filter { preset in
            policy.isModelAllowed(provider: key, modelID: preset.id)
        }

        if let providerPolicy = policy.providers[key] {
            for rawAllowed in providerPolicy.allowedModels {
                let clean = rawAllowed.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, !policy.isModelBlocked(clean) else { continue }
                let baseID = key == "agy" ? RoutingPolicy.stripAgyEffortSuffix(clean) : clean
                let alreadyPresent = filtered.contains { !$0.id.isEmpty && matchesModelID($0.id, candidate: baseID) }
                if !alreadyPresent {
                    let isOrch = baseID.lowercased().contains("orchestrator")
                    filtered.append(CLIModelPreset(
                        id: baseID,
                        label: baseID,
                        shortBadge: baseID,
                        compactBadge: baseID,
                        supportedEfforts: isOrch ? [] : [.low, .medium, .high],
                        usesAgyEffortSuffix: key == "agy" && !isOrch,
                        group: 4
                    ))
                }
            }
        }

        if filtered.isEmpty {
            return [CLIModelPreset(
                id: "",
                label: "默认",
                shortBadge: CLIProviderOption.displayName(for: key),
                compactBadge: CLIProviderOption.displayName(for: key),
                supportedEfforts: [.low, .medium, .high],
                usesAgyEffortSuffix: false,
                group: 0
            )]
        }
        return filtered
    }

    private static func matchesModelID(_ presetID: String, candidate: String) -> Bool {
        let lhs = presetID.lowercased()
        let rhs = candidate.lowercased()
        if lhs == rhs { return true }
        if lhs.hasSuffix("/\(rhs)") || rhs.hasSuffix("/\(lhs)") { return true }
        return false
    }

    static func resolvePreset(for provider: String, modelID: String) -> CLIModelPreset {
        let list = allPresets(for: provider)
        if let exact = list.first(where: { !$0.id.isEmpty && matchesModelID($0.id, candidate: modelID) }) {
            return exact
        }
        if modelID.isEmpty, let cliDefault = list.first(where: { $0.id.isEmpty }) {
            return cliDefault
        }
        // Handle full wire IDs like `gemini-4-neon-xhigh` -> `gemini-4-neon`.
        for effort in ReasoningEffortLevel.allCases {
            let suffix = "-\(effort.rawValue)"
            if modelID.hasSuffix(suffix) {
                let base = String(modelID.dropLast(suffix.count))
                if let matched = list.first(where: { !$0.id.isEmpty && matchesModelID($0.id, candidate: base) }) {
                    return matched
                }
            }
        }
        let fallbackID = initialModelID(for: provider)
        return list.first(where: { $0.id == fallbackID }) ?? list[0]
    }

    /// Resolves the actual model preset and reasoning effort recorded on an existing task.
    /// Never silently falls back to `gemini-4-neon` when the task ran another model or CLI default.
    static func resolveForTask(
        provider: String,
        resolvedModel: String?,
        logicalModel: String?,
        reasoning: String?
    ) -> TaskModelSelection {
        let normalizedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let list = allPresets(for: normalizedProvider)
        let cliDefaultPreset = list.first(where: { $0.id.isEmpty }) ?? list[0]

        var parsedEffort: ReasoningEffortLevel? = reasoning
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .flatMap(ReasoningEffortLevel.init(rawValue:))

        func cleanCandidate(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  trimmed.lowercased() != "unknown" else { return nil }
            return trimmed
        }

        let rawModel = cleanCandidate(resolvedModel) ?? cleanCandidate(logicalModel)
        guard var modelPart = rawModel else {
            let clamped = parsedEffort.flatMap { cliDefaultPreset.clampedEffort($0) }
            return TaskModelSelection(preset: cliDefaultPreset, effort: clamped, hasExplicitModel: false)
        }

        // Handle wire strings that carry `@<effort>` (e.g. `gemini-4-carbon@high`).
        if let atIdx = modelPart.lastIndex(of: "@") {
            let effortToken = String(modelPart[modelPart.index(after: atIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if parsedEffort == nil, let tokenEffort = ReasoningEffortLevel(rawValue: effortToken) {
                parsedEffort = tokenEffort
            }
            modelPart = String(modelPart[..<atIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let lowerModel = modelPart.lowercased()
        if lowerModel.isEmpty || lowerModel == normalizedProvider || lowerModel == "agy" || lowerModel == "claude" || lowerModel == "codex" || lowerModel == "pi" {
            let clamped = parsedEffort.flatMap { cliDefaultPreset.clampedEffort($0) }
            return TaskModelSelection(preset: cliDefaultPreset, effort: clamped, hasExplicitModel: false)
        }

        let crossCatalogs = [list, historicalCatalog(for: normalizedProvider), allPresets(for: "pi"), allPresets(for: "agy"), historicalCatalog(for: "agy"), historicalCatalog(for: "claude")]
        for catalog in crossCatalogs {
            if let exact = catalog.first(where: { !$0.id.isEmpty && matchesModelID($0.id, candidate: lowerModel) }) {
                let clamped = parsedEffort.flatMap { exact.clampedEffort($0) }
                return TaskModelSelection(preset: exact, effort: clamped, hasExplicitModel: true)
            }
            for suffixEffort in ReasoningEffortLevel.allCases {
                let suffix = "-\(suffixEffort.rawValue)"
                if lowerModel.hasSuffix(suffix) {
                    let base = String(lowerModel.dropLast(suffix.count))
                    if let matched = catalog.first(where: { !$0.id.isEmpty && matchesModelID($0.id, candidate: base) }) {
                        let effectiveEffort = parsedEffort ?? suffixEffort
                        let clamped = matched.clampedEffort(effectiveEffort)
                        return TaskModelSelection(preset: matched, effort: clamped, hasExplicitModel: true)
                    }
                }
            }
        }

        // Uncataloged / newer model ID: strip trailing effort suffix if present and surface it verbatim.
        var displayID = modelPart
        for suffixEffort in ReasoningEffortLevel.allCases {
            let suffix = "-\(suffixEffort.rawValue)"
            if lowerModel.hasSuffix(suffix) && modelPart.count > suffix.count {
                displayID = String(modelPart.dropLast(suffix.count))
                if parsedEffort == nil { parsedEffort = suffixEffort }
                break
            }
        }
        let dynamicPreset = CLIModelPreset(
            id: displayID,
            label: displayID,
            shortBadge: displayID,
            compactBadge: displayID,
            supportedEfforts: parsedEffort != nil ? ReasoningEffortLevel.allCases : [],
            usesAgyEffortSuffix: false,
            group: 99
        )
        return TaskModelSelection(preset: dynamicPreset, effort: parsedEffort, hasExplicitModel: true)
    }
}

struct TaskModelSelection: Equatable {
    let preset: CLIModelPreset
    let effort: ReasoningEffortLevel?
    let hasExplicitModel: Bool
}

struct ThreadModelOverride: Equatable {
    var modelID: String?
    var effort: ReasoningEffortLevel?
}

struct SSHHostProfile: Identifiable, Codable, Equatable {
    var id: String
    var alias: String
    var hostname: String
    var user: String
    var port: Int
    var identityFile: String
    var workspaceRoot: String
    var recentProjects: [String]
    var availableCLIs: [String]
    var isReachable: Bool?
    var engineReady: Bool?
    var tmuxReady: Bool?
    var lastCheckMessage: String?
    var lastCheckedAt: Date?

    init(
        id: String = UUID().uuidString,
        alias: String,
        hostname: String = "",
        user: String = "",
        port: Int = 22,
        identityFile: String = "~/.ssh/id_ed25519",
        workspaceRoot: String = "/work/dev",
        recentProjects: [String] = [],
        availableCLIs: [String] = ["pi", "agy"],
        isReachable: Bool? = nil,
        engineReady: Bool? = nil,
        tmuxReady: Bool? = nil,
        lastCheckMessage: String? = nil,
        lastCheckedAt: Date? = nil
    ) {
        self.id = id
        self.alias = alias
        self.hostname = hostname
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.workspaceRoot = workspaceRoot
        self.recentProjects = recentProjects
        self.availableCLIs = availableCLIs
        self.isReachable = isReachable
        self.engineReady = engineReady
        self.tmuxReady = tmuxReady
        self.lastCheckMessage = lastCheckMessage
        self.lastCheckedAt = lastCheckedAt
    }

    var endpointSummary: String {
        let hostPart = hostname.isEmpty ? alias : hostname
        let userPart = user.isEmpty ? "" : "\(user)@"
        let portPart = port == 22 ? "" : ":\(port)"
        return "\(userPart)\(hostPart)\(portPart)"
    }
}

struct HostProbeResult: Sendable {
    let sshReachable: Bool
    let mcpReady: Bool
    let engineReady: Bool
    let tmuxReady: Bool
    let availableCLIs: [String]
    let projects: [String]
    let detail: String
}

// MARK: - Persisted Conversation Turn & Optimistic Bubble Store

struct ConversationTurnMeta: Codable, Equatable, Sendable {
    let taskRef: String
    var prompt: String
    var parentTaskID: String?
    var continueSession: Bool? = nil
    var host: String?
    var createdAt: String?
}

enum FollowUpExecutionMode: String, Equatable, Sendable {
    case standard
    case steerNow
    case queueInOrder
}

struct PendingFollowUp: Equatable, Identifiable, Sendable {
    let id: String
    let threadIdentity: String
    let parentTaskRef: String
    let prompt: String
    let sentAt: Date
    var assignedTaskRef: String?
    var isQueuedBehindRunning: Bool = false
}

/// Persists user prompt text and parent-child turn links locally across app launches,
/// holds 0ms optimistic follow-up bubbles while submission is in flight, and lazily
/// backfills verbatim prompts from the target host's read-only SQLite / prompt store
/// for existing or MCP-dispatched tasks.
@MainActor
final class ConversationTurnStore: ObservableObject {
    static let shared = ConversationTurnStore()

    private static let storageKey = "monitor.conversationTurns.v1"
    private static let geminiOriginsKey = "monitor.geminiOrigins.v1"
    private static let autoCallbackThreadsKey = "monitor.autoCallbackThreads.v1"
    private static let autoCallbackFiredKey = "monitor.autoCallbackFiredTaskRefs.v1"
    private static let threadLastPromptAtKey = "monitor.threadLastPromptAt.v1"
    private static let maxStoredEntries = 1200
    private static let maxFiredTaskRefs = 500

    @Published private(set) var entries: [String: ConversationTurnMeta] = [:]
    @Published private(set) var geminiOrigins: [String: String] = [:]
    @Published private(set) var autoCallbackThreads: Set<String> = []
    @Published private(set) var threadLastPromptAt: [String: String] = [:]
    @Published private(set) var revision: Int = 0
    @Published var pendingFollowUp: PendingFollowUp? {
        didSet {
            if oldValue != pendingFollowUp {
                revision &+= 1
            }
        }
    }

    private let defaults: UserDefaults
    private var autoCallbackFiredTaskRefs: [String] = []
    private var autoCallbackFiredSet: Set<String> = []
    private var attemptedBackfillRefs: Set<String> = []
    private var inFlightRefs: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ConversationTurnMeta].self, from: data) {
            self.entries = decoded
        }
        if let originData = defaults.data(forKey: Self.geminiOriginsKey),
           let decodedOrigins = try? JSONDecoder().decode([String: String].self, from: originData) {
            self.geminiOrigins = decodedOrigins
        }
        if let storedThreads = defaults.stringArray(forKey: Self.autoCallbackThreadsKey) {
            self.autoCallbackThreads = Set(storedThreads)
        }
        if let storedFired = defaults.stringArray(forKey: Self.autoCallbackFiredKey) {
            self.autoCallbackFiredTaskRefs = storedFired
            self.autoCallbackFiredSet = Set(storedFired)
        }
        if let promptData = defaults.data(forKey: Self.threadLastPromptAtKey),
           let decodedPrompts = try? JSONDecoder().decode([String: String].self, from: promptData) {
            self.threadLastPromptAt = decodedPrompts
        }
    }

    func geminiOrigin(for threadIdentity: String) -> String? {
        guard let title = geminiOrigins[threadIdentity]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    func effectiveGeminiOrigin(for threadIdentity: String, turns: [ObservedTask] = []) -> String? {
        if let manual = geminiOrigin(for: threadIdentity) {
            return manual
        }
        for turn in turns.reversed() {
            if let chat = turn.callbackChat?.trimmingCharacters(in: .whitespacesAndNewlines),
               !chat.isEmpty {
                return chat
            }
        }
        return nil
    }

    func isAutoCallbackEnabled(for threadIdentity: String) -> Bool {
        autoCallbackThreads.contains(threadIdentity)
    }

    func setAutoCallbackEnabled(_ enabled: Bool, for threadIdentity: String) {
        let changed: Bool
        if enabled {
            changed = autoCallbackThreads.insert(threadIdentity).inserted
        } else {
            changed = autoCallbackThreads.remove(threadIdentity) != nil
        }
        guard changed else { return }
        revision &+= 1
        defaults.set(Array(autoCallbackThreads).sorted(), forKey: Self.autoCallbackThreadsKey)
    }

    @discardableResult
    func toggleAutoCallback(for threadIdentity: String) -> Bool {
        let next = !isAutoCallbackEnabled(for: threadIdentity)
        setAutoCallbackEnabled(next, for: threadIdentity)
        return next
    }

    func hasFiredAutoCallback(for taskRef: String) -> Bool {
        autoCallbackFiredSet.contains(taskRef)
    }

    func markAutoCallbackFired(for taskRef: String) {
        guard autoCallbackFiredSet.insert(taskRef).inserted else { return }
        autoCallbackFiredTaskRefs.append(taskRef)
        if autoCallbackFiredTaskRefs.count > Self.maxFiredTaskRefs {
            let overflow = autoCallbackFiredTaskRefs.count - Self.maxFiredTaskRefs
            let evicted = autoCallbackFiredTaskRefs.prefix(overflow)
            autoCallbackFiredTaskRefs.removeFirst(overflow)
            for ref in evicted {
                autoCallbackFiredSet.remove(ref)
            }
        }
        defaults.set(autoCallbackFiredTaskRefs, forKey: Self.autoCallbackFiredKey)
    }

    func setGeminiOrigin(_ title: String?, for threadIdentity: String) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard geminiOrigins[threadIdentity] != nil else { return }
            geminiOrigins.removeValue(forKey: threadIdentity)
        } else {
            guard geminiOrigins[threadIdentity] != trimmed else { return }
            geminiOrigins[threadIdentity] = trimmed
        }
        revision &+= 1
        if let data = try? JSONEncoder().encode(geminiOrigins) {
            defaults.set(data, forKey: Self.geminiOriginsKey)
        }
    }

    func recordThreadPromptActivity(threadIdentity: String, at date: Date = Date()) {
        let cleanID = threadIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso = formatter.string(from: date)
        if let existingISO = threadLastPromptAt[cleanID],
           let existingDate = TimestampParser.date(from: existingISO),
           existingDate >= date {
            return
        }
        threadLastPromptAt[cleanID] = iso
        if threadLastPromptAt.count > Self.maxStoredEntries {
            let sorted = threadLastPromptAt.sorted { $0.value < $1.value }
            let dropCount = threadLastPromptAt.count - Self.maxStoredEntries
            for (key, _) in sorted.prefix(dropCount) {
                threadLastPromptAt.removeValue(forKey: key)
            }
        }
        revision &+= 1
        if let data = try? JSONEncoder().encode(threadLastPromptAt) {
            defaults.set(data, forKey: Self.threadLastPromptAtKey)
        }
    }

    func lastPromptDate(for threadIdentity: String) -> Date? {
        guard let iso = threadLastPromptAt[threadIdentity] else { return nil }
        return TimestampParser.date(from: iso)
    }

    func entryCreatedDate(for taskRef: String) -> Date? {
        guard let iso = entries[taskRef]?.createdAt else { return nil }
        return TimestampParser.date(from: iso)
    }

    func prompt(for taskRef: String) -> String? {
        guard let text = entries[taskRef]?.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    func parentTaskID(for taskRef: String) -> String? {
        guard let parent = entries[taskRef]?.parentTaskID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parent.isEmpty else { return nil }
        return parent
    }

    func continueSession(for taskRef: String) -> Bool? {
        entries[taskRef]?.continueSession
    }

    func hasAttemptedBackfill(for taskRef: String) -> Bool {
        attemptedBackfillRefs.contains(taskRef)
    }

    func record(
        taskRef: String,
        prompt: String,
        parentTaskID: String?,
        continueSession: Bool? = nil,
        host: String?,
        createdAt: String? = nil
    ) {
        let cleanRef = taskRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = WebPreviewPromptFormatter.cleanUserPrompt(from: prompt)
        guard !cleanRef.isEmpty else { return }

        var current = entries[cleanRef] ?? ConversationTurnMeta(
            taskRef: cleanRef,
            prompt: cleanPrompt,
            parentTaskID: parentTaskID,
            continueSession: continueSession,
            host: host,
            createdAt: createdAt
        )
        if !cleanPrompt.isEmpty { current.prompt = cleanPrompt }
        if let parentTaskID, !parentTaskID.isEmpty { current.parentTaskID = parentTaskID }
        if let continueSession { current.continueSession = continueSession }
        if let host, !host.isEmpty { current.host = host }
        if let createdAt, !createdAt.isEmpty { current.createdAt = createdAt }

        guard entries[cleanRef] != current else { return }
        entries[cleanRef] = current
        revision &+= 1
        persist()
    }

    func clearPendingFollowUpIfAppeared(in tasks: [ObservedTask]) {
        guard let pending = pendingFollowUp,
              let assigned = pending.assignedTaskRef,
              tasks.contains(where: { $0.taskRef == assigned }) else { return }
        pendingFollowUp = nil
    }

    nonisolated static func localHostShortName() -> String {
        let hostName = ProcessInfo.processInfo.hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let short = hostName.split(separator: ".").first.map(String.init) ?? hostName
        if !short.isEmpty { return short.lowercased() }
        let localized = Host.current().localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return localized.isEmpty ? "local" : localized.lowercased()
    }

    nonisolated static func isLocalHostName(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.isEmpty || host == "—" || host == "local" || host == "localhost" || host == "127.0.0.1" {
            return true
        }
        let shortHost = host.split(separator: ".").first.map(String.init) ?? host
        let candidates = [
            ProcessInfo.processInfo.hostName.lowercased(),
            Host.current().localizedName?.lowercased() ?? "",
        ].filter { !$0.isEmpty }
        for candidate in candidates {
            let shortCandidate = candidate.split(separator: ".").first.map(String.init) ?? candidate
            if host == candidate || shortHost == shortCandidate {
                return true
            }
        }
        return false
    }

    func resolveTarget(for task: ObservedTask, configuredHosts: [SSHHostProfile] = []) -> ExecutionTarget {
        let host = task.hostText.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isLocalHostName(host) {
            return .local
        }
        let resolved = TmuxSessionAccess.resolvedSSHHost(for: host)
        if !resolved.isEmpty {
            return .ssh(alias: resolved)
        }
        return .ssh(alias: host)
    }

    func backfillTurnsIfNeeded(_ tasks: [ObservedTask], configuredHosts: [SSHHostProfile] = []) {
        let candidates = tasks.filter { task in
            let needsPrompt = prompt(for: task.taskRef) == nil
            let needsContinueFlag = parentTaskID(for: task.taskRef) != nil &&
                continueSession(for: task.taskRef) == nil &&
                task.continueSession == nil
            return !task.isExternalSession &&
                task.observationId == nil &&
                Self.isValidManagedTaskRef(task.taskRef) &&
                (needsPrompt || needsContinueFlag) &&
                !attemptedBackfillRefs.contains(task.taskRef) &&
                !inFlightRefs.contains(task.taskRef)
        }
        guard !candidates.isEmpty else { return }

        let allSSH = configuredHosts.isEmpty ? SSHConfigManager.discoverHosts() : configuredHosts
        var byTarget: [ExecutionTarget: [ObservedTask]] = [:]
        for task in candidates {
            let target = resolveTarget(for: task, configuredHosts: allSSH)
            byTarget[target, default: []].append(task)
        }

        for (target, group) in byTarget {
            let batch = Array(group.prefix(40))
            let refs = batch.map(\.taskRef)
            let hostByRef = Dictionary(uniqueKeysWithValues: batch.map { ($0.taskRef, $0.hostText) })
            inFlightRefs.formUnion(refs)

            Task { [weak self] in
                let fetched = await DispatchClient.fetchTaskTurnMetadata(target: target, taskRefs: refs)
                guard let self else { return }
                self.inFlightRefs.subtract(refs)
                self.attemptedBackfillRefs.formUnion(refs)

                var changed = false
                for (ref, item) in fetched {
                    var merged = item
                    merged.prompt = WebPreviewPromptFormatter.cleanUserPrompt(from: merged.prompt)
                    if merged.host == nil { merged.host = hostByRef[ref] }
                    if self.entries[ref] != merged {
                        self.entries[ref] = merged
                        changed = true
                    }
                }
                if changed {
                    self.revision &+= 1
                    self.persist()
                }
            }
        }
    }

    fileprivate static func isValidManagedTaskRef(_ ref: String) -> Bool {
        guard ref.hasPrefix("tsk_"), !ref.hasPrefix("tsk_ext_"), ref.count <= 64 else { return false }
        return ref.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) ||
            (byte >= 0x41 && byte <= 0x5A) ||
            (byte >= 0x61 && byte <= 0x7A) ||
            byte == 0x5F || byte == 0x2D
        }
    }

    private func persist() {
        if entries.count > Self.maxStoredEntries {
            let sortedKeys = entries.values
                .sorted { ($0.createdAt ?? "") < ($1.createdAt ?? "") }
                .prefix(entries.count - Self.maxStoredEntries)
                .map(\.taskRef)
            for key in sortedKeys { entries.removeValue(forKey: key) }
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - ~/.ssh/config parser & writer

enum SSHConfigManager {
    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config")
    }

    static func discoverHosts() -> [SSHHostProfile] {
        guard let content = try? String(contentsOf: configURL, encoding: .utf8) else { return [] }
        var result: [SSHHostProfile] = []
        var currentAliases: [String] = []
        var hostname = ""
        var user = ""
        var port = 22
        var identity = ""

        func flush() {
            for alias in currentAliases {
                let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty,
                      !clean.contains("*"),
                      !clean.contains("?"),
                      !clean.hasPrefix("!") else { continue }
                let defaultRoot = clean.lowercased().contains("p620") ? "/work/dev" : ""
                result.append(SSHHostProfile(
                    id: "ssh:\(clean.lowercased())",
                    alias: clean,
                    hostname: hostname,
                    user: user,
                    port: port,
                    identityFile: identity.isEmpty ? "~/.ssh/id_ed25519" : identity,
                    workspaceRoot: defaultRoot
                ))
            }
            currentAliases = []
            hostname = ""
            user = ""
            port = 22
            identity = ""
        }

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "host":
                flush()
                currentAliases = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            case "hostname":
                hostname = value
            case "user":
                user = value
            case "port":
                port = Int(value) ?? 22
            case "identityfile":
                identity = value
            default:
                break
            }
        }
        flush()
        return result
    }

    static func upsertHost(_ profile: SSHHostProfile) throws {
        let alias = profile.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { throw DispatchError.invalidArgument("SSH 主机别名不能为空") }
        let sshDir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sshDir.path)

        let existing = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let startMarker = "# >>> LOOP SSH: \(alias) >>>"
        let endMarker = "# <<< LOOP SSH: \(alias) <<<"

        var blockLines = [startMarker, "Host \(alias)"]
        if !profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    HostName \(profile.hostname.trimmingCharacters(in: .whitespaces))")
        }
        if !profile.user.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    User \(profile.user.trimmingCharacters(in: .whitespaces))")
        }
        if profile.port != 22 && profile.port > 0 {
            blockLines.append("    Port \(profile.port)")
        }
        if !profile.identityFile.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    IdentityFile \(profile.identityFile.trimmingCharacters(in: .whitespaces))")
        }
        blockLines.append("    ServerAliveInterval 30")
        blockLines.append(endMarker)
        let block = blockLines.joined(separator: "\n")

        let updated: String
        if let startRange = existing.range(of: startMarker),
           let endRange = existing.range(of: endMarker, range: startRange.upperBound..<existing.endIndex) {
            updated = existing.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: block)
        } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated = block + "\n"
        } else {
            let separator = existing.hasSuffix("\n\n") ? "" : (existing.hasSuffix("\n") ? "\n" : "\n\n")
            updated = existing + separator + block + "\n"
        }

        try updated.write(to: configURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }
}

// MARK: - Process / SSH Dispatch Client

enum DispatchError: LocalizedError {
    case invalidArgument(String)
    case processFailed(String)
    case engineError(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .processFailed(let msg): return msg
        case .engineError(let msg): return msg
        }
    }
}

enum DispatchClient {
    /// Explicitly disable OpenSSH ControlMaster/ControlPersist multiplexing for short-lived
    /// RPC/attachment processes: `ControlPersist=120` forks a background `[mux]` daemon that
    /// inherits `stderr` pipes (blocking `readToEnd()` for 120s), and stale mux sockets ignore
    /// `ConnectTimeout` after sleep or Wi-Fi/Tailscale transitions.
    static let sshControlArgs = [
        "-o", "ControlMaster=no",
        "-o", "ControlPath=none",
        "-o", "TCPKeepAlive=yes",
        "-o", "ServerAliveInterval=4",
        "-o", "ServerAliveCountMax=2",
    ]

    static func sshArgs(timeout: Int, alias: String, command: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(timeout)"] + sshControlArgs + ["-T", alias, command]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func probeScript(workspaceRoot: String) -> String {
        let quotedRoot = shellQuote(workspaceRoot)
        return """
        nvm_bins="$(ls -1d "$HOME/.nvm/versions/node"/*/bin 2>/dev/null | sort -r | tr '\n' ':' || true)"
        PATH="$HOME/.local/bin:$HOME/.cargo/bin:${nvm_bins}$HOME/.npm-global/bin:$HOME/Library/pnpm:$HOME/.local/share/pnpm:$HOME/.volta/bin:$HOME/.bun/bin:$HOME/.yarn/bin:$HOME/.asdf/shims:$HOME/.local/share/mise/shims:$HOME/.fnm/current/bin:$HOME/Library/Application Support/fnm/aliases/default/bin:$HOME/.antigravity/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        has_cli() { command -v "$1" >/dev/null 2>&1 || "${SHELL:-/bin/zsh}" -lc "command -v $1 >/dev/null 2>&1" 2>/dev/null; }
        echo "SSH=OK"
        command -v loop-mcp >/dev/null 2>&1 && echo "MCP=OK" || echo "MCP=MISSING"
        command -v loop-engine >/dev/null 2>&1 && echo "ENGINE=OK" || echo "ENGINE=MISSING"
        command -v tmux >/dev/null 2>&1 && echo "TMUX=OK" || echo "TMUX=MISSING"
        clis=""
        if has_cli claude || has_cli claude-go; then clis="claude"; fi
        if has_cli agy; then clis="${clis:+$clis,}agy"; fi
        if has_cli pi; then clis="${clis:+$clis,}pi"; fi
        echo "CLIS=$clis"
        root=\(quotedRoot)
        case "$root" in "~"|"~"/*) root="$HOME${root#\\~}" ;; esac
        {
          for base in "$root" "$HOME/github" "$HOME/Developer" "$HOME/work" "$HOME/projects" "/work/dev"; do
            if [ -n "$base" ] && [ -d "$base" ]; then
              find "$base" -mindepth 1 -maxdepth 1 -type d ! -name '.*' 2>/dev/null | sort
            fi
          done
        } | awk '!seen[$0]++' | head -n 40 | while IFS= read -r d; do echo "PROJECT=$d"; done
        """
    }

    static func probe(target: ExecutionTarget, workspaceRoot: String) async -> HostProbeResult {
        await Task.detached(priority: .userInitiated) {
            let script = probeScript(workspaceRoot: workspaceRoot)
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", script], stdinData: nil)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 6, alias: alias, command: script),
                    stdinData: nil
                )
            }
            if output.status != 0 && !output.stdout.contains("SSH=OK") {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return HostProbeResult(
                    sshReachable: false,
                    mcpReady: false,
                    engineReady: false,
                    tmuxReady: false,
                    availableCLIs: [],
                    projects: [],
                    detail: err.isEmpty ? "无法连接到主机（exit \(output.status)）" : err
                )
            }

            var mcpReady = false
            var engineReady = false
            var tmuxReady = false
            var clis: [String] = []
            var projects: [String] = []
            for line in output.stdout.components(separatedBy: .newlines) {
                if line == "MCP=OK" { mcpReady = true }
                else if line == "ENGINE=OK" { engineReady = true }
                else if line == "TMUX=OK" { tmuxReady = true }
                else if line.hasPrefix("CLIS=") {
                    let raw = String(line.dropFirst(5))
                    clis = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
                } else if line.hasPrefix("PROJECT=") {
                    let path = String(line.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty { projects.append(path) }
                }
            }
            let summaryParts = [
                mcpReady && engineReady ? "Loop 引擎就绪" : "缺少 loop-mcp / loop-engine",
                tmuxReady ? "tmux 就绪" : "缺少 tmux",
                clis.isEmpty ? "未检测到 CLI" : "CLI: \(clis.map(CLIProviderOption.displayName(for:)).joined(separator: " / "))",
                projects.isEmpty ? nil : "\(projects.count) 个项目目录",
            ].compactMap { $0 }

            return HostProbeResult(
                sshReachable: true,
                mcpReady: mcpReady,
                engineReady: engineReady,
                tmuxReady: tmuxReady,
                availableCLIs: clis,
                projects: projects,
                detail: summaryParts.joined(separator: " · ")
            )
        }.value
    }

    /// Read-only backfill of verbatim user prompt text and `parent_task_id` for existing
    /// LOOP tasks from `engine.sqlite3` (opened `?mode=ro`) or `~/.local/share/loop/prompts/`.
    static func fetchTaskTurnMetadata(
        target: ExecutionTarget,
        taskRefs: [String]
    ) async -> [String: ConversationTurnMeta] {
        let validRefs = Array(Set(taskRefs.filter { ref in
            guard ref.hasPrefix("tsk_"), !ref.hasPrefix("tsk_ext_"), ref.count <= 64 else { return false }
            return ref.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) ||
                (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
            }
        }))
        guard !validRefs.isEmpty else { return [:] }

        let pyScript = """
        import json, os, sqlite3, sys
        refs = [r for r in sys.argv[1:] if r.startswith("tsk_")]
        base = os.environ.get("LOOP_ENGINE_DATA_DIR") or os.path.join(
            os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "loop"
        )
        db = os.environ.get("LOOP_ENGINE_DB") or os.path.join(base, "engine.sqlite3")
        pdir = os.path.join(base, "prompts")
        out = {}
        if os.path.exists(db) and refs:
            try:
                conn = sqlite3.connect("file:" + db + "?mode=ro", uri=True, timeout=3.0)
                q = ",".join("?" for _ in refs)
                try:
                    sql = "SELECT task_ref, prompt, parent_task_id, continue_session, created_at FROM tasks WHERE task_ref IN (" + q + ")"
                    for ref, prompt, parent, cont, created in conn.execute(sql, refs):
                        out[ref] = {
                            "prompt": prompt or "",
                            "parent": parent,
                            "continue_session": None if cont is None else bool(cont),
                            "created_at": created,
                        }
                except sqlite3.OperationalError:
                    sql = "SELECT task_ref, prompt, parent_task_id, created_at FROM tasks WHERE task_ref IN (" + q + ")"
                    for ref, prompt, parent, created in conn.execute(sql, refs):
                        out[ref] = {"prompt": prompt or "", "parent": parent, "created_at": created}
                conn.close()
            except Exception:
                pass
        for ref in refs:
            if ref not in out or not out[ref].get("prompt"):
                pf = os.path.join(pdir, ref + ".prompt")
                if os.path.exists(pf):
                    try:
                        with open(pf, "r", encoding="utf-8", errors="replace") as f:
                            prev = out.get(ref, {})
                            out[ref] = {
                                "prompt": f.read().strip(),
                                "parent": prev.get("parent"),
                                "continue_session": prev.get("continue_session"),
                                "created_at": prev.get("created_at"),
                            }
                    except Exception:
                        pass
        print(json.dumps(out, ensure_ascii=False))
        """

        let argsText = validRefs.map(shellQuote).joined(separator: " ")
        let command = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 - \(argsText)"
        let stdinPayload = Data(pyScript.utf8)

        return await Task.detached(priority: .utility) {
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", command], stdinData: stdinPayload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 6, alias: alias, command: command),
                    stdinData: stdinPayload
                )
            }
            guard output.status == 0 else { return [:] }
            for line in output.stdout.components(separatedBy: .newlines).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
                    continue
                }
                var parsed: [String: ConversationTurnMeta] = [:]
                for (ref, dict) in raw {
                    let prompt = (dict["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let parent = (dict["parent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let continueSession = dict["continue_session"] as? Bool
                    let created = (dict["created_at"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prompt.isEmpty || (parent?.isEmpty == false) {
                        parsed[ref] = ConversationTurnMeta(
                            taskRef: ref,
                            prompt: prompt,
                            parentTaskID: parent?.isEmpty == false ? parent : nil,
                            continueSession: continueSession,
                            host: nil,
                            createdAt: created?.isEmpty == false ? created : nil
                        )
                    }
                }
                return parsed
            }
            return [:]
        }.value
    }

    struct TaskResumeInfo: Sendable {
        let attachCommand: String?
        let workspace: String?
        let provider: String?
        let providerHandle: String?
    }

    static func fetchTaskResumeInfo(
        target: ExecutionTarget,
        taskRef: String
    ) async -> TaskResumeInfo? {
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_get_task",
                "arguments": ["task_ref": taskRef],
            ],
        ]
        guard var payload = try? JSONSerialization.data(withJSONObject: rpc) else { return nil }
        payload.append(0x0A)

        return await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 6, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = obj["result"] as? [String: Any],
                      let structured = result["structuredContent"] as? [String: Any] else { continue }
                let execDict = structured["execution"] as? [String: Any]
                let attachNew = (structured["attach_new_command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let attachOld = (structured["attach_command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let tmuxSession = (structured["tmux_session"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let attach: String?
                if let attachNew, !attachNew.isEmpty {
                    attach = attachNew
                } else if let attachOld, !attachOld.isEmpty {
                    attach = attachOld
                } else if let tmuxSession, !tmuxSession.isEmpty {
                    attach = "tmux new -As \(tmuxSession)"
                } else {
                    attach = nil
                }
                let workspace = (structured["workspace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let provider = ((structured["provider"] as? String) ?? (execDict?["provider"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let handle = (execDict?["provider_handle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return TaskResumeInfo(
                    attachCommand: attach,
                    workspace: (workspace?.isEmpty == false) ? workspace : nil,
                    provider: (provider?.isEmpty == false) ? provider : nil,
                    providerHandle: (handle?.isEmpty == false) ? handle : nil
                )
            }
            return nil
        }.value
    }

    static func fetchTaskWorkspace(
        target: ExecutionTarget,
        taskRef: String
    ) async throws -> String {
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_get_task",
                "arguments": ["task_ref": taskRef],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        return try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = obj["result"] as? [String: Any],
                      let structured = result["structuredContent"] as? [String: Any],
                      let ws = structured["workspace"] as? String,
                      ws.hasPrefix("/") else { continue }
                return ws
            }
            throw DispatchError.engineError("无法解析父任务的工作目录绝对路径（\(taskRef)）")
        }.value
    }

    /// Stages user-picked local attachments so the target CLI (`claude` / `agy`) can read them:
    /// - `.local`: references the local filesystem path directly.
    /// - `.ssh(alias)`: streams the attachments via `tar` over SSH into `~/.cache/loop-attachments/<batch>/`
    ///   (outside the git worktree so `git status` stays clean) and returns the remote absolute paths.
    static func stageAttachments(
        _ attachments: [ComposerAttachment],
        target: ExecutionTarget
    ) async throws -> [(name: String, path: String)] {
        guard !attachments.isEmpty else { return [] }

        for item in attachments {
            guard FileManager.default.fileExists(atPath: item.url.path) else {
                throw DispatchError.invalidArgument("找不到附件文件：\(item.name)")
            }
        }

        switch target {
        case .local:
            return attachments.map { ($0.name, $0.url.path) }

        case .ssh(let alias):
            return try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let batchID = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
                let stagingDir = fm.temporaryDirectory.appendingPathComponent("loop-upload-\(batchID)", isDirectory: true)
                try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: stagingDir) }

                let maxBytes: Int64 = 150 * 1024 * 1024
                var totalBytes: Int64 = 0
                var stagedNames: [(original: String, staged: String)] = []
                var usedNames: Set<String> = []

                for (index, item) in attachments.enumerated() {
                    var candidate = item.name.replacingOccurrences(of: "/", with: "_")
                    if candidate.isEmpty || candidate == "." || candidate == ".." {
                        candidate = "attachment-\(index + 1)"
                    }
                    if usedNames.contains(candidate) {
                        let ext = (candidate as NSString).pathExtension
                        let base = (candidate as NSString).deletingPathExtension
                        candidate = ext.isEmpty ? "\(base)-\(index + 1)" : "\(base)-\(index + 1).\(ext)"
                    }
                    usedNames.insert(candidate)

                    let destURL = stagingDir.appendingPathComponent(candidate)
                    try fm.copyItem(at: item.url, to: destURL)
                    totalBytes += ComposerAttachment.directoryOrFileSize(at: destURL)
                    if totalBytes > maxBytes {
                        throw DispatchError.invalidArgument("附件总大小超过 150 MB 上限，请精简后再试")
                    }
                    stagedNames.append((item.name, candidate))
                }

                let tarOut = runProcess(
                    executable: "/usr/bin/tar",
                    arguments: ["-cf", "-", "-C", stagingDir.path, "."],
                    stdinData: nil,
                    captureRawStdout: true
                )
                guard tarOut.status == 0, let archiveData = tarOut.rawStdout else {
                    let err = tarOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw DispatchError.processFailed(err.isEmpty ? "打包附件失败" : err)
                }

                let remoteCmd = "set -e; dir=\"$HOME/.cache/loop-attachments/\(batchID)\"; mkdir -p \"$dir\"; tar -xf - -C \"$dir\"; printf 'REMOTE_DIR=%s\\n' \"$dir\""
                let sshOut = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 10, alias: alias, command: remoteCmd),
                    stdinData: archiveData
                )
                guard sshOut.status == 0 else {
                    let err = sshOut.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw DispatchError.processFailed(err.isEmpty ? "上传附件到 \(alias) 失败（exit \(sshOut.status)）" : err)
                }

                var remoteDir = "~/.cache/loop-attachments/\(batchID)"
                for line in sshOut.stdout.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("REMOTE_DIR=") {
                        let parsed = String(trimmed.dropFirst("REMOTE_DIR=".count))
                        if !parsed.isEmpty { remoteDir = parsed }
                    }
                }
                return stagedNames.map { ($0.original, "\(remoteDir)/\($0.staged)") }
            }.value
        }
    }

    struct AutoRouteDecision: Sendable {
        let provider: String
        let wireModel: String?
        let effort: String?
        let tier: String
        let reason: String
    }

    /// Resolves `Auto (JEV)` locally on iMac via `loop-supervisor route`, returning an exact
    /// `(provider, wireModel, effort)` tuple usable on both `.local` (iMac) and `.ssh("p620")`.
    static func resolveAutoRoute(
        prompt: String,
        workspace: String?,
        project: String?,
        host: String?
    ) async -> AutoRouteDecision {
        await Task.detached(priority: .userInitiated) {
            var parts = [
                "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"",
                "loop-supervisor route",
                "--prompt", shellQuote(prompt),
            ]
            if let workspace, !workspace.isEmpty {
                parts += ["--workspace", shellQuote(workspace)]
            }
            if let project, !project.isEmpty {
                parts += ["--project", shellQuote(project)]
            }
            if let host, !host.isEmpty {
                parts += ["--host", shellQuote(host)]
            }
            let cmd = parts.joined(separator: " ")
            let output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: nil)
            if output.status == 0 {
                for line in output.stdout.components(separatedBy: .newlines).reversed() {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("{"),
                          let data = trimmed.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let provider = obj["provider"] as? String,
                          !provider.isEmpty else { continue }
                    let wireModel = obj["wire_model"] as? String
                    let effort = obj["effort"] as? String
                    let tier = (obj["tier"] as? String) ?? "L2"
                    let reason = (obj["reason"] as? String) ?? ""
                    return AutoRouteDecision(
                        provider: provider,
                        wireModel: wireModel,
                        effort: effort,
                        tier: tier,
                        reason: reason
                    )
                }
            }
            return AutoRouteDecision(
                provider: "pi",
                wireModel: "gemini-4-neon",
                effort: "high",
                tier: "L2",
                reason: "fallback to Pi Gemini 4 Neon (high)"
            )
        }.value
    }

    static func makeSubmitTaskArguments(
        workspace: String,
        provider: String,
        model: String? = nil,
        effort: String? = nil,
        prompt: String,
        title: String?,
        project: String?,
        parentTaskID: String?,
        continueSession: Bool,
        steer: Bool = false,
        capsuleID: String? = nil,
        readOnly: Bool = false,
        isolation: String? = nil
    ) -> [String: Any] {
        var arguments: [String: Any] = [
            "provider": provider,
            "prompt": prompt,
        ]
        let trimmedWorkspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWorkspace.isEmpty {
            arguments["workspace"] = trimmedWorkspace
        }
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            arguments["model"] = model
        }
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            arguments["effort"] = effort
        }
        if let title, !title.isEmpty { arguments["title"] = title }
        if let project, !project.isEmpty { arguments["project"] = project }
        if let parentTaskID, !parentTaskID.isEmpty { arguments["parent_task_id"] = parentTaskID }
        if continueSession { arguments["continue_session"] = true }
        if steer { arguments["steer"] = true }
        if let capsuleID = capsuleID?.trimmingCharacters(in: .whitespacesAndNewlines), !capsuleID.isEmpty {
            arguments["capsule_id"] = capsuleID
        }
        if readOnly {
            arguments["read_only"] = true
        }
        if let isolation = isolation?.trimmingCharacters(in: .whitespacesAndNewlines),
           !isolation.isEmpty {
            arguments["isolation"] = isolation
        }
        return arguments
    }

    static func submitTask(
        target: ExecutionTarget,
        workspace: String,
        provider: String,
        model: String? = nil,
        effort: String? = nil,
        prompt: String,
        title: String?,
        project: String?,
        parentTaskID: String?,
        continueSession: Bool,
        steer: Bool = false,
        capsuleID: String? = nil,
        readOnly: Bool = false,
        isolation: String? = nil
    ) async throws -> String {
        var resolvedWorkspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolvedWorkspace.hasPrefix("/"),
           let parentTaskID,
           !parentTaskID.isEmpty {
            resolvedWorkspace = try await fetchTaskWorkspace(target: target, taskRef: parentTaskID)
        }

        let arguments = makeSubmitTaskArguments(
            workspace: resolvedWorkspace,
            provider: provider,
            model: model,
            effort: effort,
            prompt: prompt,
            title: title,
            project: project,
            parentTaskID: parentTaskID,
            continueSession: continueSession,
            steer: steer,
            capsuleID: capsuleID,
            readOnly: readOnly,
            isolation: isolation
        )

        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_submit_task",
                "arguments": arguments,
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        return try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "提交失败（exit \(output.status)）" : err)
            }

            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    let structured = result["structuredContent"] as? [String: Any]
                    if isError {
                        let code = structured?["error_code"] as? String ?? "ENGINE_REJECTED"
                        throw DispatchError.engineError("引擎拒绝提交：\(code)")
                    }
                    if let taskRef = structured?["task_ref"] as? String, !taskRef.isEmpty {
                        return taskRef
                    }
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到引擎返回的 task_ref" : err)
        }.value
    }

    static func cancelTask(
        target: ExecutionTarget,
        taskRef: String
    ) async throws {
        let trimmedRef = taskRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRef.isEmpty else {
            throw DispatchError.invalidArgument("任务标识不能为空")
        }
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_cancel_task",
                "arguments": [
                    "task_ref": trimmedRef,
                    "approved": true,
                ],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "取消任务失败（exit \(output.status)）" : err)
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    if isError {
                        let structured = result["structuredContent"] as? [String: Any]
                        let code = structured?["error_code"] as? String ?? "CANCEL_REJECTED"
                        throw DispatchError.engineError("引擎拒绝取消：\(code)")
                    }
                    return
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到取消确认" : err)
        }.value
    }

    static func steerTask(
        target: ExecutionTarget,
        taskRef: String
    ) async throws {
        let trimmedRef = taskRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRef.isEmpty else {
            throw DispatchError.invalidArgument("任务标识不能为空")
        }
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_steer_task",
                "arguments": [
                    "task_ref": trimmedRef,
                    "approved": true,
                ],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "插队转向失败（exit \(output.status)）" : err)
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    if isError {
                        let structured = result["structuredContent"] as? [String: Any]
                        let code = structured?["error_code"] as? String ?? "STEER_REJECTED"
                        throw DispatchError.engineError("引擎拒绝插队转向：\(code)")
                    }
                    return
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到插队转向确认" : err)
        }.value
    }

    static func renameTask(
        target: ExecutionTarget,
        taskRef: String,
        title: String
    ) async throws {
        let trimmedRef = taskRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRef.isEmpty, !trimmedTitle.isEmpty else {
            throw DispatchError.invalidArgument("任务标识和标题不能为空")
        }
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_rename_task",
                "arguments": [
                    "task_ref": trimmedRef,
                    "title": trimmedTitle,
                ],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "重命名任务失败（exit \(output.status)）" : err)
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    if isError {
                        let structured = result["structuredContent"] as? [String: Any]
                        let code = structured?["error_code"] as? String ?? "RENAME_REJECTED"
                        throw DispatchError.engineError("引擎拒绝重命名：\(code)")
                    }
                    return
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到重命名确认" : err)
        }.value
    }

    static func sendInput(
        target: ExecutionTarget,
        taskRef: String,
        input: String
    ) async throws -> String? {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else {
            throw DispatchError.invalidArgument("回复内容不能为空")
        }
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "loop_send_input",
                "arguments": [
                    "task_ref": taskRef,
                    "approved": true,
                    "input": trimmedInput,
                ],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        return try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec loop-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: sshArgs(timeout: 8, alias: alias, command: cmd),
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "发送交互回复失败（exit \(output.status)）" : err)
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    let structured = result["structuredContent"] as? [String: Any]
                    if isError {
                        let code = structured?["error_code"] as? String ?? "ENGINE_REJECTED"
                        throw DispatchError.engineError("发送回复被引擎拒绝：\(code)")
                    }
                    return structured?["stage"] as? String
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到引擎的交互回复确认" : err)
        }.value
    }

    private static let ignoreSigpipeOnce: Void = {
        Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    static let defaultProcessTimeoutSeconds: TimeInterval = 22

    static func runProcess(
        executable: String,
        arguments: [String],
        stdinData: Data?,
        timeoutSeconds: TimeInterval = defaultProcessTimeoutSeconds
    ) -> (status: Int32, stdout: String, stderr: String) {
        let raw = runProcess(
            executable: executable,
            arguments: arguments,
            stdinData: stdinData,
            captureRawStdout: false,
            timeoutSeconds: timeoutSeconds
        )
        return (raw.status, raw.stdout, raw.stderr)
    }

    static func runProcess(
        executable: String,
        arguments: [String],
        stdinData: Data?,
        captureRawStdout: Bool,
        timeoutSeconds: TimeInterval = defaultProcessTimeoutSeconds
    ) -> (status: Int32, stdout: String, stderr: String, rawStdout: Data?) {
        _ = ignoreSigpipeOnce

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe = Pipe()
        process.standardInput = stdinPipe

        final class PipeAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func append(_ bytes: UnsafeRawBufferPointer) {
                guard !bytes.isEmpty else { return }
                lock.lock()
                storage.append(bytes.bindMemory(to: UInt8.self))
                lock.unlock()
            }
            var snapshot: Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }
        final class ExitSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var exitedAt: Date?
            func markExited() {
                lock.lock()
                if exitedAt == nil { exitedAt = Date() }
                lock.unlock()
            }
            func shouldStopDraining(graceSeconds: TimeInterval = 0.08) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard let exitedAt else { return false }
                return Date().timeIntervalSince(exitedAt) >= graceSeconds
            }
        }
        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var didTimeout: Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            func markTimedOut() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if value { return false }
                value = true
                return true
            }
        }

        func drainPipe(fd: Int32, into box: PipeAccumulator, exitSignal: ExitSignal) {
            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, 40)
                if rc > 0 {
                    if (pfd.revents & Int16(POLLIN | POLLHUP)) != 0 {
                        let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                            guard let base = rawBuf.baseAddress else { return 0 }
                            return Darwin.read(fd, base, rawBuf.count)
                        }
                        if n > 0 {
                            buffer.withUnsafeBytes { rawBuf in
                                box.append(UnsafeRawBufferPointer(rebasing: rawBuf.prefix(n)))
                            }
                            continue
                        }
                        if n == 0 {
                            break
                        }
                        if errno == EINTR {
                            continue
                        }
                        break
                    }
                    if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                        break
                    }
                } else if rc < 0 && errno != EINTR {
                    break
                }
                if exitSignal.shouldStopDraining() {
                    break
                }
            }
        }

        do {
            try process.run()
        } catch {
            return (-1, "", error.localizedDescription, nil)
        }

        let pid = process.processIdentifier
        let timeoutFlag = TimeoutFlag()
        let exitSignal = ExitSignal()
        let clampedTimeout = max(0.5, timeoutSeconds)
        let watchdog = DispatchWorkItem {
            guard process.isRunning, timeoutFlag.markTimedOut() else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + clampedTimeout,
            execute: watchdog
        )

        let ioGroup = DispatchGroup()
        let stdoutBox = PipeAccumulator()
        let stderrBox = PipeAccumulator()

        let stdinWriter = stdinPipe.fileHandleForWriting
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            if let stdinData, !stdinData.isEmpty {
                try? stdinWriter.write(contentsOf: stdinData)
            }
            try? stdinWriter.close()
            ioGroup.leave()
        }

        let stdoutReader = stdoutPipe.fileHandleForReading
        let stdoutFD = stdoutReader.fileDescriptor
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            drainPipe(fd: stdoutFD, into: stdoutBox, exitSignal: exitSignal)
            ioGroup.leave()
        }

        let stderrReader = stderrPipe.fileHandleForReading
        let stderrFD = stderrReader.fileDescriptor
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            drainPipe(fd: stderrFD, into: stderrBox, exitSignal: exitSignal)
            ioGroup.leave()
        }

        process.waitUntilExit()
        watchdog.cancel()
        exitSignal.markExited()
        // Wait for incremental pipe readers to drain buffered bytes and exit after 80ms post-exit grace.
        _ = ioGroup.wait(timeout: .now() + 1.0)
        try? stdoutReader.close()
        try? stderrReader.close()

        let stdoutData = stdoutBox.snapshot
        let stderrData = stderrBox.snapshot
        if timeoutFlag.didTimeout {
            let errText = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let msg = errText.isEmpty
                ? "命令执行超时（\(Int(ceil(clampedTimeout)))s），请检查目标节点网络或 SSH 连接"
                : errText
            return (-124, "", msg, nil)
        }

        let out = captureRawStdout ? "" : (String(data: stdoutData, encoding: .utf8) ?? "")
        let err = String(data: stderrData, encoding: .utf8) ?? ""
        return (process.terminationStatus, out, err, captureRawStdout ? stdoutData : nil)
    }
}

// MARK: - Dispatch Store

struct NewTaskSubmissionBinding: Equatable, Sendable {
    static let defaultAuto = NewTaskSubmissionBinding(
        capsuleID: "auto",
        workspace: "",
        readOnly: false
    )

    let capsuleID: String
    let workspace: String
    let readOnly: Bool

    init(capsuleID: String, workspace: String, readOnly: Bool = false) {
        self.capsuleID = capsuleID
        self.workspace = workspace
        self.readOnly = readOnly
    }

    var isDefaultAuto: Bool {
        self == .defaultAuto
    }

    var projectName: String? {
        workspace.isEmpty ? nil : (workspace as NSString).lastPathComponent
    }
}

enum WorkspaceIsolationMode: String, CaseIterable, Identifiable, Equatable {
    case auto = "auto"
    case worktree = "worktree"
    case shared = "shared"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动隔离"
        case .worktree: return "Worktree"
        case .shared: return "共享"
        }
    }
}

@MainActor
final class DispatchStore: ObservableObject {
    private static let hostsKey = "monitor.dispatch.sshHosts.v1"
    private static let localRootKey = "monitor.dispatch.localRoot.v1"
    private static let localProjectsKey = "monitor.dispatch.localProjects.v1"
    private static let localCLIsKey = "monitor.dispatch.localCLIs.v1"
    private static let selectedTargetKey = "monitor.dispatch.selectedTarget.v1"
    private static let selectedProjectKey = "monitor.dispatch.selectedProject.v1"
    private static let selectedCLIKey = "monitor.dispatch.selectedCLI.v1"
    private static let selectedCapsuleIDKey = "monitor.dispatch.selectedCapsuleID.v1"
    private static let selectedModelsByCLIKey = "monitor.dispatch.selectedModelsByCLI.v2"
    private static let selectedEffortsByCLIKey = "monitor.dispatch.selectedEffortsByCLI.v2"

    @Published var hosts: [SSHHostProfile] = []
    @Published var localWorkspaceRoot: String
    @Published var localProjects: [String] = []
    @Published var localCLIs: [String] = ["pi", "agy"]
    @Published var localProbeDetail: String?

    @Published var selectedTarget: ExecutionTarget = .local {
        didSet {
            guard !isInitializing else { return }
            saveSelection()
            syncProjectAndCLIForSelectedTarget()
        }
    }
    @Published var selectedProject: String = "" {
        didSet { saveSelection() }
    }
    @Published var selectedCLI: String = "pi" {
        didSet { saveSelection() }
    }
    @Published var selectedCapsuleID: String = "auto" {
        didSet { saveSelection() }
    }
    @Published var selectedModelsByCLI: [String: String] = [:] {
        didSet { saveSelection() }
    }
    @Published var selectedEffortsByCLI: [String: String] = [:] {
        didSet { saveSelection() }
    }
    @Published var readOnlyMode: Bool = false
    @Published private(set) var boundAdoptedDraftReadOnly: Bool = false
    @Published var isolationMode: WorkspaceIsolationMode = .auto

    var effectiveNewTaskReadOnly: Bool {
        readOnlyMode || boundAdoptedDraftReadOnly
    }
    /// Per-thread explicit overrides chosen in a conversation's follow-up composer.
    /// When absent for a thread, the composer reflects and inherits the task's actual model & effort.
    @Published var threadModelOverrides: [String: ThreadModelOverride] = [:]

    @Published var isSubmitting = false
    @Published var cancellingTaskRefs: Set<String> = []
    @Published var steeringTaskRefs: Set<String> = []

    func isCancelling(_ taskRef: String) -> Bool {
        cancellingTaskRefs.contains(taskRef)
    }

    func isSteering(_ taskRef: String) -> Bool {
        steeringTaskRefs.contains(taskRef)
    }
    @Published var submitError: String?
    @Published var probingHostID: String?
    @Published var probingLocal = false

    private let defaults: UserDefaults
    private var isInitializing = true

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let home = FileManager.default.homeDirectoryForCurrentUser
        let githubDir = home.appendingPathComponent("github").path
        let defaultDev = FileManager.default.fileExists(atPath: githubDir)
            ? githubDir
            : home.appendingPathComponent("Developer").path
        self.localWorkspaceRoot = defaults.string(forKey: Self.localRootKey) ?? defaultDev
        self.localProjects = defaults.stringArray(forKey: Self.localProjectsKey) ?? []
        self.localCLIs = defaults.stringArray(forKey: Self.localCLIsKey) ?? ["pi", "agy"]

        if let data = defaults.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([SSHHostProfile].self, from: data) {
            self.hosts = decoded
        }
        mergeDiscoveredSSHConfig()

        if let data = defaults.data(forKey: Self.selectedTargetKey),
           let decoded = try? JSONDecoder().decode(ExecutionTarget.self, from: data) {
            self.selectedTarget = decoded
        }
        let savedProject = defaults.string(forKey: Self.selectedProjectKey) ?? ""
        self.selectedProject = savedProject.hasSuffix("/Archives") ? "" : savedProject
        self.selectedCLI = defaults.string(forKey: Self.selectedCLIKey) ?? "pi"
        let savedCapsule = defaults.string(forKey: Self.selectedCapsuleIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedCapsuleID = (savedCapsule?.isEmpty == false ? savedCapsule : nil) ?? "auto"
        if let modelData = defaults.data(forKey: Self.selectedModelsByCLIKey),
           let decodedModels = try? JSONDecoder().decode([String: String].self, from: modelData) {
            self.selectedModelsByCLI = decodedModels
        }
        if let effortData = defaults.data(forKey: Self.selectedEffortsByCLIKey),
           let decodedEfforts = try? JSONDecoder().decode([String: String].self, from: effortData) {
            self.selectedEffortsByCLI = decodedEfforts
        }
        self.isInitializing = false
        sanitizeModelAndEffortSelections()
        syncProjectAndCLIForSelectedTarget()
        NotificationCenter.default.addObserver(
            forName: CLIModelPreset.routingPolicyDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sanitizeModelAndEffortSelections()
            }
        }
    }

    private func sanitizeModelAndEffortSelections() {
        for provider in ["pi", "agy", "claude"] {
            let validIDs = Set(CLIModelPreset.allPresets(for: provider).map(\.id))
            if let saved = selectedModelsByCLI[provider], !validIDs.contains(saved) {
                selectedModelsByCLI[provider] = CLIModelPreset.initialModelID(for: provider)
            } else if selectedModelsByCLI[provider] == nil {
                selectedModelsByCLI[provider] = CLIModelPreset.initialModelID(for: provider)
            }
            let preset = activeModelPreset(for: provider)
            let current = selectedEffort(for: provider)
            if let clamped = preset.clampedEffort(current), clamped != current {
                selectedEffortsByCLI[provider] = clamped.rawValue
            }
        }
    }

    func selectedModelID(for provider: String) -> String {
        let key = provider.lowercased()
        let valid = CLIModelPreset.allPresets(for: key)
        if let stored = selectedModelsByCLI[key], valid.contains(where: { $0.id == stored }) {
            return stored
        }
        return CLIModelPreset.initialModelID(for: key)
    }

    func setSelectedModelID(_ id: String, for provider: String) {
        let key = provider.lowercased()
        rememberCLI(key)
        selectedModelsByCLI[key] = id
        let preset = CLIModelPreset.resolvePreset(for: key, modelID: id)
        if let clamped = preset.clampedEffort(selectedEffort(for: key)) {
            selectedEffortsByCLI[key] = clamped.rawValue
        }
    }

    func activeModelPreset(for provider: String) -> CLIModelPreset {
        CLIModelPreset.resolvePreset(for: provider, modelID: selectedModelID(for: provider))
    }

    func selectedEffort(for provider: String) -> ReasoningEffortLevel {
        let key = provider.lowercased()
        let raw = selectedEffortsByCLI[key].flatMap(ReasoningEffortLevel.init(rawValue:)) ?? .high
        let preset = activeModelPreset(for: key)
        return preset.clampedEffort(raw) ?? .high
    }

    func setSelectedEffort(_ effort: ReasoningEffortLevel, for provider: String) {
        let key = provider.lowercased()
        rememberCLI(key)
        let preset = activeModelPreset(for: key)
        let resolved = preset.clampedEffort(effort) ?? effort
        selectedEffortsByCLI[key] = resolved.rawValue
    }

    func resolvedDispatchConfig(for provider: String) -> (model: String?, effort: String?) {
        let preset = activeModelPreset(for: provider)
        return preset.resolvedDispatch(desiredEffort: selectedEffort(for: provider))
    }

    func hasNonDefaultModelOrEffort(for provider: String) -> Bool {
        let key = provider.lowercased()
        let initialID = CLIModelPreset.initialModelID(for: key)
        return selectedModelID(for: key) != initialID || selectedEffort(for: key) != .high
    }

    func resetModelAndEffort(for provider: String) {
        let key = provider.lowercased()
        selectedModelsByCLI[key] = CLIModelPreset.initialModelID(for: key)
        selectedEffortsByCLI[key] = ReasoningEffortLevel.high.rawValue
    }

    // MARK: - Per-thread task-inherited model & effort

    func taskBaseSelection(for task: ObservedTask) -> TaskModelSelection {
        CLIModelPreset.resolveForTask(
            provider: normalizedProvider(for: task),
            resolvedModel: task.model.resolved,
            logicalModel: task.model.logical,
            reasoning: task.reasoning
        )
    }

    func effectiveModelPreset(for task: ObservedTask, threadIdentity: String) -> CLIModelPreset {
        if let overrideModelID = threadModelOverrides[threadIdentity]?.modelID {
            return CLIModelPreset.resolvePreset(for: normalizedProvider(for: task), modelID: overrideModelID)
        }
        return taskBaseSelection(for: task).preset
    }

    func effectiveEffort(for task: ObservedTask, threadIdentity: String) -> ReasoningEffortLevel? {
        let preset = effectiveModelPreset(for: task, threadIdentity: threadIdentity)
        guard preset.supportsEffort else { return nil }
        if let overrideEffort = threadModelOverrides[threadIdentity]?.effort {
            return preset.clampedEffort(overrideEffort)
        }
        let baseEffort = taskBaseSelection(for: task).effort
        if threadModelOverrides[threadIdentity]?.modelID != nil {
            return preset.clampedEffort(baseEffort ?? .high)
        }
        return baseEffort.flatMap { preset.clampedEffort($0) }
    }

    func effectiveSelectedModelID(for task: ObservedTask, threadIdentity: String) -> String {
        effectiveModelPreset(for: task, threadIdentity: threadIdentity).id
    }

    func setThreadModelID(_ id: String, for task: ObservedTask, threadIdentity: String) {
        let provider = normalizedProvider(for: task)
        let preset = CLIModelPreset.resolvePreset(for: provider, modelID: id)
        var entry = threadModelOverrides[threadIdentity] ?? ThreadModelOverride()
        entry.modelID = id
        if preset.supportsEffort {
            let desired = entry.effort ?? taskBaseSelection(for: task).effort ?? .high
            entry.effort = preset.clampedEffort(desired)
        } else {
            entry.effort = nil
        }
        threadModelOverrides[threadIdentity] = entry
    }

    func setThreadEffort(_ effort: ReasoningEffortLevel, for task: ObservedTask, threadIdentity: String) {
        let preset = effectiveModelPreset(for: task, threadIdentity: threadIdentity)
        var entry = threadModelOverrides[threadIdentity] ?? ThreadModelOverride()
        entry.effort = preset.clampedEffort(effort) ?? effort
        threadModelOverrides[threadIdentity] = entry
    }

    func hasThreadOverride(for threadIdentity: String) -> Bool {
        threadModelOverrides[threadIdentity] != nil
    }

    func resetThreadOverride(for threadIdentity: String) {
        threadModelOverrides.removeValue(forKey: threadIdentity)
    }

    func resolvedFollowUpDispatchConfig(for task: ObservedTask, threadIdentity: String) -> (model: String?, effort: String?) {
        let preset = effectiveModelPreset(for: task, threadIdentity: threadIdentity)
        if let effort = effectiveEffort(for: task, threadIdentity: threadIdentity) {
            return preset.resolvedDispatch(desiredEffort: effort)
        }
        let wireModel = preset.id.isEmpty ? nil : preset.id
        return (wireModel, nil)
    }

    func mergeDiscoveredSSHConfig() {
        let discovered = SSHConfigManager.discoverHosts()
        var existingByAlias = Dictionary(uniqueKeysWithValues: hosts.map { ($0.alias.lowercased(), $0) })
        var changed = false
        for item in discovered {
            let key = item.alias.lowercased()
            if existingByAlias[key] == nil {
                hosts.append(item)
                existingByAlias[key] = item
                changed = true
            }
        }
        if changed { persistHosts() }
    }

    var currentHostProfile: SSHHostProfile? {
        guard case .ssh(let alias) = selectedTarget else { return nil }
        return hosts.first { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
    }

    var currentProjectOptions: [String] {
        switch selectedTarget {
        case .local:
            return localProjects
        case .ssh:
            return currentHostProfile?.recentProjects ?? []
        }
    }

    var currentCLIOptions: [CLIProviderOption] {
        switch selectedTarget {
        case .local:
            return CLIProviderOption.options(from: localCLIs)
        case .ssh:
            return CLIProviderOption.options(from: currentHostProfile?.availableCLIs ?? [])
        }
    }

    var currentCLIOptionsWithAuto: [CLIProviderOption] {
        switch selectedTarget {
        case .local:
            return CLIProviderOption.optionsWithAuto(from: localCLIs)
        case .ssh:
            return CLIProviderOption.optionsWithAuto(from: currentHostProfile?.availableCLIs ?? [])
        }
    }

    var selectedProjectDisplayName: String {
        guard !selectedProject.isEmpty else { return "自动推断" }
        return (selectedProject as NSString).lastPathComponent
    }

    func currentNewTaskSubmissionBinding() -> NewTaskSubmissionBinding {
        let trimmedCapsule = selectedCapsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCapsuleID = trimmedCapsule.isEmpty ? "auto" : trimmedCapsule
        let workspace = selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
        return NewTaskSubmissionBinding(
            capsuleID: resolvedCapsuleID,
            workspace: workspace,
            readOnly: boundAdoptedDraftReadOnly
        )
    }

    func resetNewTaskSubmissionBinding(matching expected: NewTaskSubmissionBinding? = nil) {
        if let expected, currentNewTaskSubmissionBinding() != expected {
            return
        }
        if selectedCapsuleID != "auto" {
            selectedCapsuleID = "auto"
        }
        if !selectedProject.isEmpty {
            selectedProject = ""
        }
        if boundAdoptedDraftReadOnly {
            boundAdoptedDraftReadOnly = false
        }
    }

    func restoreNewTaskSubmissionBinding(_ binding: NewTaskSubmissionBinding) {
        selectedCapsuleID = binding.capsuleID
        selectedProject = binding.workspace
        boundAdoptedDraftReadOnly = binding.readOnly
    }

    func restoreNewTaskSubmissionBindingIfUnchangedOrDefault(_ binding: NewTaskSubmissionBinding) {
        let current = currentNewTaskSubmissionBinding()
        guard current == binding || current.isDefaultAuto else { return }
        if current != binding {
            restoreNewTaskSubmissionBinding(binding)
        }
    }

    func resolveProjectPath(forRepoHints repoHints: [String]) -> String {
        let cleanedHints = repoHints
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanedHints.isEmpty else { return "" }

        let options = currentProjectOptions

        // Pass 1: exact path match against known project options for absolute hints
        for hint in cleanedHints where hint.hasPrefix("/") {
            if let exact = options.first(where: { $0 == hint }) {
                return exact
            }
            if let caseInsensitive = options.first(where: { $0.caseInsensitiveCompare(hint) == .orderedSame }) {
                return caseInsensitive
            }
        }

        // Pass 2: basename match against known project options
        for hint in cleanedHints {
            let repoName = (hint as NSString).lastPathComponent
            guard !repoName.isEmpty else { continue }
            if let matched = options.first(where: {
                ($0 as NSString).lastPathComponent.caseInsensitiveCompare(repoName) == .orderedSame
            }) {
                return matched
            }
        }

        // Pass 3: local filesystem directory fallback under localWorkspaceRoot (or absolute hint)
        if case .local = selectedTarget {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            for hint in cleanedHints {
                if hint.hasPrefix("/") {
                    if fm.fileExists(atPath: hint, isDirectory: &isDir), isDir.boolValue {
                        return hint
                    }
                    continue
                }
                let repoName = (hint as NSString).lastPathComponent
                guard !repoName.isEmpty, !localWorkspaceRoot.isEmpty else { continue }
                let candidate = (localWorkspaceRoot as NSString).appendingPathComponent(repoName)
                if fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                    return candidate
                }
            }
        }

        return ""
    }

    @discardableResult
    func applyAdoptedCruiseDraft(_ draft: AdoptedCruiseDraft, capsules: [MemoryCapsule]) -> NewTaskSubmissionBinding {
        let trimmedCapsule = draft.capsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCapsuleID = trimmedCapsule.isEmpty ? "auto" : trimmedCapsule
        selectedCapsuleID = resolvedCapsuleID

        var seen = Set<String>()
        var repoHints: [String] = []
        let capsuleRepos = capsules.first(where: { $0.id == resolvedCapsuleID }).map {
            $0.repos + $0.repoFacts.map(\.repo)
        } ?? []
        for raw in draft.repoHints + capsuleRepos {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                repoHints.append(clean)
            }
        }

        let matchedProject = resolveProjectPath(forRepoHints: repoHints)
        selectedProject = matchedProject
        boundAdoptedDraftReadOnly = draft.readOnly
        return NewTaskSubmissionBinding(
            capsuleID: resolvedCapsuleID,
            workspace: matchedProject,
            readOnly: draft.readOnly
        )
    }

    func selectLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择项目目录"
        if panel.runModal() == .OK, let url = panel.url {
            selectedTarget = .local
            selectedProject = url.path
            rememberProject(url.path, for: .local)
        }
    }

    func rememberProject(_ path: String, for target: ExecutionTarget) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch target {
        case .local:
            localProjects.removeAll { $0 == trimmed }
            localProjects.insert(trimmed, at: 0)
            if localProjects.count > 40 { localProjects = Array(localProjects.prefix(40)) }
            defaults.set(localProjects, forKey: Self.localProjectsKey)
        case .ssh(let alias):
            if let idx = hosts.firstIndex(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
                hosts[idx].recentProjects.removeAll { $0 == trimmed }
                hosts[idx].recentProjects.insert(trimmed, at: 0)
                if hosts[idx].recentProjects.count > 40 {
                    hosts[idx].recentProjects = Array(hosts[idx].recentProjects.prefix(40))
                }
                persistHosts()
            }
        }
    }

    func saveHost(_ profile: SSHHostProfile, writeToSSHConfig: Bool) throws {
        let cleanAlias = profile.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAlias.isEmpty else { throw DispatchError.invalidArgument("请输入主机别名（例如 p620）") }
        var normalized = profile
        normalized.alias = cleanAlias
        normalized.hostname = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.identityFile = profile.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.workspaceRoot = profile.workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)

        if writeToSSHConfig {
            try SSHConfigManager.upsertHost(normalized)
        }

        if let idx = hosts.firstIndex(where: { $0.id == normalized.id || $0.alias.caseInsensitiveCompare(cleanAlias) == .orderedSame }) {
            let priorProjects = hosts[idx].recentProjects
            let priorCLIs = hosts[idx].availableCLIs
            if normalized.recentProjects.isEmpty { normalized.recentProjects = priorProjects }
            if normalized.availableCLIs.isEmpty { normalized.availableCLIs = priorCLIs }
            hosts[idx] = normalized
        } else {
            hosts.append(normalized)
        }
        persistHosts()
    }

    func removeHost(id: String) {
        if let host = hosts.first(where: { $0.id == id }),
           case .ssh(let selectedAlias) = selectedTarget,
           selectedAlias.caseInsensitiveCompare(host.alias) == .orderedSame {
            selectedTarget = .local
        }
        hosts.removeAll { $0.id == id }
        persistHosts()
    }

    func probeHost(_ profile: SSHHostProfile) async -> HostProbeResult {
        probingHostID = profile.id
        defer { probingHostID = nil }
        let result = await DispatchClient.probe(target: .ssh(alias: profile.alias), workspaceRoot: profile.workspaceRoot)
        if let idx = hosts.firstIndex(where: { $0.id == profile.id || $0.alias.caseInsensitiveCompare(profile.alias) == .orderedSame }) {
            hosts[idx].isReachable = result.sshReachable
            hosts[idx].engineReady = result.mcpReady && result.engineReady
            hosts[idx].tmuxReady = result.tmuxReady
            hosts[idx].lastCheckMessage = result.detail
            hosts[idx].lastCheckedAt = Date()
            if !result.availableCLIs.isEmpty {
                hosts[idx].availableCLIs = result.availableCLIs
            }
            if !result.projects.isEmpty {
                let merged = result.projects + hosts[idx].recentProjects.filter { !result.projects.contains($0) }
                hosts[idx].recentProjects = Array(merged.prefix(40))
            }
            persistHosts()
        }
        syncProjectAndCLIForSelectedTarget()
        return result
    }

    func probeLocal() async {
        probingLocal = true
        defer { probingLocal = false }
        let result = await DispatchClient.probe(target: .local, workspaceRoot: localWorkspaceRoot)
        localProbeDetail = result.detail
        if !result.availableCLIs.isEmpty {
            localCLIs = result.availableCLIs
            defaults.set(localCLIs, forKey: Self.localCLIsKey)
        }
        if !result.projects.isEmpty {
            let merged = result.projects + localProjects.filter { !result.projects.contains($0) }
            localProjects = Array(merged.prefix(40))
            defaults.set(localProjects, forKey: Self.localProjectsKey)
        }
        syncProjectAndCLIForSelectedTarget()
    }

    func probeSelectedTargetIfNeeded() async {
        switch selectedTarget {
        case .local:
            let lower = Set(localCLIs.map { $0.lowercased() })
            if localProjects.isEmpty || !lower.contains("pi") || !lower.contains("agy") {
                await probeLocal()
            }
        case .ssh(let alias):
            if let host = hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
                let lower = Set(host.availableCLIs.map { $0.lowercased() })
                if host.lastCheckedAt == nil || !lower.contains("pi") || !lower.contains("agy") {
                    _ = await probeHost(host)
                }
            }
        }
    }

    func submitNewTask(
        prompt: String,
        attachments: [ComposerAttachment] = [],
        binding: NewTaskSubmissionBinding? = nil,
        monitor: MonitorStore
    ) async -> Bool {
        await submitNewTaskReference(
            prompt: prompt,
            attachments: attachments,
            binding: binding,
            monitor: monitor
        ) != nil
    }

    /// Same submission path as `submitNewTask`, returning the accepted task reference so
    /// a workspace pane can follow the freshly created turn.
    func submitNewTaskReference(
        prompt: String,
        attachments: [ComposerAttachment] = [],
        binding explicitBinding: NewTaskSubmissionBinding? = nil,
        monitor: MonitorStore
    ) async -> String? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty || !attachments.isEmpty else { return nil }
        let binding = explicitBinding ?? currentNewTaskSubmissionBinding()
        let workspace = binding.workspace
        let capsuleID = binding.capsuleID
        let effectiveReadOnly = readOnlyMode || binding.readOnly

        isSubmitting = true
        submitError = nil
        defer { isSubmitting = false }

        let basePrompt = trimmedPrompt.isEmpty ? "请查看并处理以下附件：" : trimmedPrompt
        let projectName: String? = binding.projectName
        let attachmentOnlyTitle: String? = trimmedPrompt.isEmpty
            ? "附件 · \(attachments.first?.name ?? "文件")"
            : nil
        let nowISO = ISO8601DateFormatter().string(from: Date())
        let cleanDisplayBase = WebPreviewPromptFormatter.cleanUserPrompt(from: basePrompt)
        let displayPrompt = ComposerAttachment.composeDisplayPrompt(
            text: cleanDisplayBase.isEmpty ? "请查看并处理以下附件：" : cleanDisplayBase,
            attachments: attachments
        )

        do {
            let staged = try await DispatchClient.stageAttachments(attachments, target: selectedTarget)
            let wirePrompt = ComposerAttachment.composeWirePrompt(text: basePrompt, staged: staged)
            let effectiveProvider: String
            let effectiveModel: String?
            let effectiveEffort: String?
            let localHost = ConversationTurnStore.localHostShortName()
            if selectedCLI.lowercased() == "auto" {
                let route = await DispatchClient.resolveAutoRoute(
                    prompt: cleanDisplayBase.isEmpty ? basePrompt : cleanDisplayBase,
                    workspace: workspace.isEmpty ? nil : workspace,
                    project: projectName,
                    host: selectedTarget.isSSH ? selectedTarget.displayName : localHost
                )
                effectiveProvider = route.provider
                effectiveModel = route.wireModel
                effectiveEffort = route.effort
            } else {
                let resolved = resolvedDispatchConfig(for: selectedCLI)
                effectiveProvider = selectedCLI
                effectiveModel = resolved.model
                effectiveEffort = resolved.effort
            }
            let taskRef = try await DispatchClient.submitTask(
                target: selectedTarget,
                workspace: workspace,
                provider: effectiveProvider,
                model: effectiveModel,
                effort: effectiveEffort,
                prompt: wirePrompt,
                title: attachmentOnlyTitle,
                project: projectName,
                parentTaskID: nil,
                continueSession: false,
                capsuleID: capsuleID,
                readOnly: effectiveReadOnly,
                isolation: effectiveReadOnly ? nil : isolationMode.rawValue
            )
            Task { await monitor.refreshCapsules() }
            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: displayPrompt,
                parentTaskID: nil,
                continueSession: false,
                host: selectedTarget.isSSH ? selectedTarget.displayName : localHost,
                createdAt: nowISO
            )
            if !workspace.isEmpty {
                rememberProject(workspace, for: selectedTarget)
            }
            if monitor.view != .recent && monitor.view != .active {
                monitor.view = .recent
            }
            // Release submission spinner immediately upon engine acceptance; observer refresh
            // runs asynchronously so cross-node HTTP polls never block the composer UI.
            isSubmitting = false
            monitor.wakePolling()
            Task { @MainActor in
                await monitor.refresh()
                let observedNow = monitor.allTasks.first(where: { $0.taskRef == taskRef })
                if observedNow != nil {
                    monitor.beginSelection(taskRef)
                }
                let claimedReady = observedNow?.executionRef?.isEmpty == false
                if !claimedReady {
                    for _ in 0..<12 {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        monitor.wakePolling()
                        await monitor.refresh()
                        if let observed = monitor.allTasks.first(where: { $0.taskRef == taskRef }) {
                            if monitor.selected == nil || monitor.selectedRef == taskRef {
                                monitor.beginSelection(taskRef)
                            }
                            if observed.executionRef?.isEmpty == false || observed.hasCanonicalTerminalState {
                                break
                            }
                        }
                    }
                }
            }
            return taskRef
        } catch {
            submitError = error.localizedDescription
            return nil
        }
    }

    func submitFollowUp(
        task: ObservedTask,
        threadIdentity: String? = nil,
        prompt: String,
        attachments: [ComposerAttachment] = [],
        executionMode: FollowUpExecutionMode = .standard,
        monitor: MonitorStore
    ) async -> Bool {
        await submitFollowUpReference(
            task: task,
            threadIdentity: threadIdentity,
            prompt: prompt,
            attachments: attachments,
            executionMode: executionMode,
            monitor: monitor
        ) != nil
    }

    /// Same follow-up path, returning the created turn reference.
    @discardableResult
    func cancelTask(_ task: ObservedTask, monitor: MonitorStore, overrideTaskRef: String? = nil) async -> Bool {
        let refToCancel = overrideTaskRef ?? task.taskRef
        guard !cancellingTaskRefs.contains(refToCancel) else { return false }
        cancellingTaskRefs.insert(refToCancel)
        submitError = nil
        defer { cancellingTaskRefs.remove(refToCancel) }
        do {
            let target = targetForTask(task)
            try await DispatchClient.cancelTask(target: target, taskRef: refToCancel)
            if ConversationTurnStore.shared.pendingFollowUp?.assignedTaskRef == refToCancel {
                ConversationTurnStore.shared.pendingFollowUp = nil
            }
            monitor.wakePolling()
            await monitor.refresh()
            return true
        } catch {
            submitError = error.localizedDescription
            return false
        }
    }

    /// Promotes a `QUEUED` follow-up turn to steer immediately ahead of other queued items.
    @discardableResult
    func promoteQueuedFollowUp(_ queuedTask: ObservedTask, monitor: MonitorStore) async -> Bool {
        let ref = queuedTask.taskRef
        guard !steeringTaskRefs.contains(ref), !cancellingTaskRefs.contains(ref) else { return false }
        steeringTaskRefs.insert(ref)
        submitError = nil
        defer { steeringTaskRefs.remove(ref) }
        do {
            let target = targetForTask(queuedTask)
            try await DispatchClient.steerTask(target: target, taskRef: ref)
            let resolvedThreadID = monitor.threadIdentity(for: queuedTask)
            ConversationTurnStore.shared.recordThreadPromptActivity(threadIdentity: resolvedThreadID)
            monitor.wakePolling()
            Task { @MainActor in
                for _ in 0..<8 {
                    await monitor.refresh()
                    monitor.advanceSelectionWithinThread(to: ref, expectedThreadIdentity: resolvedThreadID)
                    if let observed = monitor.allTasks.first(where: { $0.taskRef == ref }),
                       (observed.executionRef?.isEmpty == false || observed.hasCanonicalTerminalState) {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
            return true
        } catch {
            submitError = error.localizedDescription
            return false
        }
    }

    /// Cancels a `QUEUED` follow-up turn and returns its raw user prompt for composer restoration.
    func cancelQueuedFollowUp(_ queuedTask: ObservedTask, monitor: MonitorStore) async -> String? {
        let savedPrompt = ConversationTurnStore.shared.prompt(for: queuedTask.taskRef)
        let ok = await cancelTask(queuedTask, monitor: monitor)
        guard ok else { return nil }
        if let savedPrompt, !savedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return savedPrompt
        }
        let fallback = (queuedTask.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "" : fallback
    }

    func submitFollowUpReference(
        task: ObservedTask,
        threadIdentity: String? = nil,
        prompt: String,
        attachments: [ComposerAttachment] = [],
        executionMode: FollowUpExecutionMode = .standard,
        monitor: MonitorStore
    ) async -> String? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty || !attachments.isEmpty else { return nil }

        let basePrompt = trimmedPrompt.isEmpty ? "请查看并处理以下附件：" : trimmedPrompt
        let cleanDisplayBase = WebPreviewPromptFormatter.cleanUserPrompt(from: basePrompt)
        let displayPrompt = ComposerAttachment.composeDisplayPrompt(
            text: cleanDisplayBase.isEmpty ? "请查看并处理以下附件：" : cleanDisplayBase,
            attachments: attachments
        )
        let resolvedThreadID = threadIdentity ?? monitor.threadIdentity(for: task)
        let partition = monitor.threadTurnPartition(for: task)
        let parentStillActive = !MonitorStore.isTurnTerminal(partition.primaryTurn)
        let shouldSteer = (executionMode == .steerNow) && parentStillActive
        let isMidFlightSubmission = (executionMode != .standard) || parentStillActive
        let anchorTask = shouldSteer ? partition.primaryTurn : partition.tailTurn
        let target = targetForTask(anchorTask)
        let provider = normalizedProvider(for: anchorTask)
        rememberCLI(provider)
        let sentAt = Date()
        let pendingID = UUID().uuidString

        ConversationTurnStore.shared.recordThreadPromptActivity(threadIdentity: resolvedThreadID, at: sentAt)
        // 0ms optimistic user bubble (rendered in QueuedFollowUpStrip when queued behind an active turn)
        ConversationTurnStore.shared.pendingFollowUp = PendingFollowUp(
            id: pendingID,
            threadIdentity: resolvedThreadID,
            parentTaskRef: anchorTask.taskRef,
            prompt: displayPrompt,
            sentAt: sentAt,
            assignedTaskRef: nil,
            isQueuedBehindRunning: isMidFlightSubmission
        )

        isSubmitting = true
        submitError = nil
        defer { isSubmitting = false }

        do {
            let staged = try await DispatchClient.stageAttachments(attachments, target: target)
            let wirePrompt = ComposerAttachment.composeWirePrompt(text: basePrompt, staged: staged)
            let rootTitle = monitor.threadTitle(for: anchorTask)
            let resolved = resolvedFollowUpDispatchConfig(for: anchorTask, threadIdentity: resolvedThreadID)
            let taskRef: String
            do {
                taskRef = try await DispatchClient.submitTask(
                    target: target,
                    workspace: anchorTask.projectText,
                    provider: provider,
                    model: resolved.model,
                    effort: resolved.effort,
                    prompt: wirePrompt,
                    title: rootTitle,
                    project: anchorTask.workspaceName,
                    parentTaskID: anchorTask.taskRef,
                    continueSession: true,
                    steer: shouldSteer
                )
            } catch {
                // Compatibility fallback if a remote peer node has not yet upgraded its engine binary
                if error.localizedDescription.contains("PARENT_TASK_NOT_TERMINAL") {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    await monitor.refresh()
                    let latest = monitor.conversationTurns(for: anchorTask).last ?? anchorTask
                    taskRef = try await DispatchClient.submitTask(
                        target: target,
                        workspace: latest.projectText,
                        provider: provider,
                        model: resolved.model,
                        effort: resolved.effort,
                        prompt: wirePrompt,
                        title: rootTitle,
                        project: latest.workspaceName,
                        parentTaskID: latest.taskRef,
                        continueSession: true,
                        steer: shouldSteer
                    )
                } else {
                    throw error
                }
            }

            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: displayPrompt,
                parentTaskID: anchorTask.taskRef,
                continueSession: true,
                host: anchorTask.hostText,
                createdAt: ISO8601DateFormatter().string(from: sentAt)
            )
            if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                ConversationTurnStore.shared.pendingFollowUp?.assignedTaskRef = taskRef
            }

            if monitor.view != .recent && monitor.view != .active {
                monitor.view = .recent
            }
            // Release submission spinner immediately upon engine acceptance; observer refresh
            // runs asynchronously so cross-node HTTP polls never block the composer UI.
            isSubmitting = false
            monitor.wakePolling()
            let isQueueOnly = (executionMode == .queueInOrder) && parentStillActive
            Task { @MainActor in
                await monitor.refresh()
                monitor.advanceSelectionWithinThread(to: taskRef, expectedThreadIdentity: resolvedThreadID)
                ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: monitor.allTasks)

                if isQueueOnly {
                    if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                        for _ in 0..<4 {
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            await monitor.refresh()
                            ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: monitor.allTasks)
                            if ConversationTurnStore.shared.pendingFollowUp?.id != pendingID {
                                break
                            }
                        }
                        if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                            ConversationTurnStore.shared.pendingFollowUp = nil
                        }
                    }
                    return
                }

                let alreadyClaimed: Bool = {
                    guard let observed = monitor.allTasks.first(where: { $0.taskRef == taskRef }) else { return false }
                    return observed.executionRef?.isEmpty == false || observed.hasCanonicalTerminalState
                }()
                if !alreadyClaimed || ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                    for _ in 0..<16 {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        monitor.wakePolling()
                        await monitor.refresh()
                        monitor.advanceSelectionWithinThread(to: taskRef, expectedThreadIdentity: resolvedThreadID)
                        ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: monitor.allTasks)
                        if let observed = monitor.allTasks.first(where: { $0.taskRef == taskRef }),
                           (observed.executionRef?.isEmpty == false || observed.hasCanonicalTerminalState),
                           ConversationTurnStore.shared.pendingFollowUp?.id != pendingID {
                            break
                        }
                    }
                    if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                        ConversationTurnStore.shared.pendingFollowUp = nil
                    }
                }
            }
            return taskRef
        } catch {
            if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                ConversationTurnStore.shared.pendingFollowUp = nil
            }
            submitError = error.localizedDescription
            return nil
        }
    }

    /// Retries a completed or failed turn inside the same conversation thread,
    /// preserving the original user prompt and updating the thread's latest status.
    func retryTurn(
        _ turn: ObservedTask,
        threadIdentity: String,
        monitor: MonitorStore
    ) async -> String? {
        guard !isSubmitting else { return nil }
        let target = targetForTask(turn)
        var prompt = ConversationTurnStore.shared.prompt(for: turn.taskRef)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if prompt.isEmpty {
            let fetched = await DispatchClient.fetchTaskTurnMetadata(target: target, taskRefs: [turn.taskRef])
            if let meta = fetched[turn.taskRef] {
                ConversationTurnStore.shared.record(
                    taskRef: turn.taskRef,
                    prompt: meta.prompt,
                    parentTaskID: meta.parentTaskID,
                    host: turn.hostText,
                    createdAt: meta.createdAt
                )
                prompt = meta.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if prompt.isEmpty {
            prompt = turn.titleText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !prompt.isEmpty else {
            submitError = "无法获取该轮任务的原始指令"
            return nil
        }
        return await submitFollowUpReference(
            task: turn,
            threadIdentity: threadIdentity,
            prompt: prompt,
            attachments: [],
            monitor: monitor
        )
    }

    func targetForTask(_ task: ObservedTask) -> ExecutionTarget {
        ConversationTurnStore.shared.resolveTarget(for: task, configuredHosts: hosts)
    }

    private func normalizedProvider(for task: ObservedTask) -> String {
        let raw = task.providerText.lowercased()
        if raw.contains("pi") { return "pi" }
        if raw.contains("agy") || raw.contains("gemini") { return "agy" }
        return "claude"
    }

    private func rememberCLI(_ provider: String) {
        if selectedCLI.lowercased() == "auto" { return }
        let key = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard key == "pi" || key == "agy" else { return }
        if selectedCLI != key {
            selectedCLI = key
        }
    }

    private func syncProjectAndCLIForSelectedTarget() {
        let options = currentProjectOptions
        if !selectedProject.isEmpty && !options.contains(selectedProject) {
            selectedProject = ""
        }
        let normalized = selectedCLI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized != "auto" && normalized != "pi" && normalized != "agy" {
            let clis = currentCLIOptions.filter(\.available)
            selectedCLI = clis.first?.id ?? "pi"
        } else if selectedCLI != normalized {
            selectedCLI = normalized
        }
    }

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
    }

    private func saveSelection() {
        guard !isInitializing else { return }
        if let data = try? JSONEncoder().encode(selectedTarget) {
            defaults.set(data, forKey: Self.selectedTargetKey)
        }
        defaults.set(selectedProject, forKey: Self.selectedProjectKey)
        defaults.set(selectedCLI, forKey: Self.selectedCLIKey)
        defaults.set(selectedCapsuleID, forKey: Self.selectedCapsuleIDKey)
        if let modelData = try? JSONEncoder().encode(selectedModelsByCLI) {
            defaults.set(modelData, forKey: Self.selectedModelsByCLIKey)
        }
        if let effortData = try? JSONEncoder().encode(selectedEffortsByCLI) {
            defaults.set(effortData, forKey: Self.selectedEffortsByCLIKey)
        }
    }
}

extension Notification.Name {
    static let loopOpenSSHSettings = Notification.Name("com.pvxlabs.loop.openSSHSettings")
}

// MARK: - Gemini Desktop Handoff Bridge

@MainActor
enum GeminiDesktopBridge {
    /// Copies structured LOOP handoff context and routes it back to the
    /// originating Gemini Desktop conversation via Shortcuts (or activates
    /// Gemini.app directly if no shortcut is configured).
    @discardableResult
    @MainActor
    static func handoff(
        rootTitle: String,
        latestTurn: ObservedTask,
        threadIdentity: String,
        turnCount: Int,
        replyText: String? = nil,
        turns: [ObservedTask] = [],
        autoSendOverride: Bool? = nil
    ) -> Bool {
        let effectiveTurns = turns.isEmpty ? [latestTurn] : turns
        let originTitle = ConversationTurnStore.shared.effectiveGeminiOrigin(
            for: threadIdentity,
            turns: effectiveTurns
        )
        let payload = buildHandoffPrompt(
            rootTitle: rootTitle,
            latestTurn: latestTurn,
            originTitle: originTitle,
            turnCount: turnCount,
            replyText: replyText,
            webAnnotationBlock: WebPreviewStore.activeHandoffContextBlock()
        )
        let capsuleId = latestTurn.capsuleId ?? effectiveTurns.reversed().compactMap(\.capsuleId).first ?? ""
        let capsuleName = latestTurn.capsuleName ?? effectiveTurns.reversed().compactMap(\.capsuleName).first ?? ""
        let outcome = GeminiReviewHandoff.sendTaskCallback(
            taskRef: latestTurn.taskRef,
            title: rootTitle,
            capsuleId: capsuleId,
            capsuleName: capsuleName,
            targetChat: originTitle,
            prompt: payload,
            autoSend: autoSendOverride
        )
        return outcome != .copiedOnly
    }

    static func buildHandoffPrompt(
        rootTitle: String,
        latestTurn: ObservedTask,
        originTitle: String?,
        turnCount: Int,
        replyText: String?,
        webAnnotationBlock: String? = nil
    ) -> String {
        var lines: [String] = []
        lines.append("请接手并继续编排以下 Loop 对话：")
        if let originTitle, !originTitle.isEmpty {
            lines.append("- 源头 Gemini 对话：\(originTitle)")
        }
        lines.append("- 会话标题：\(rootTitle)（共 \(turnCount) 轮，当前状态：\(latestTurn.statusLabel)）")
        lines.append("- 节点与执行器：\(latestTurn.hostText) · \(latestTurn.providerDisplayName) · \(latestTurn.projectText)")
        lines.append("- 最新轮次 task_ref：`\(latestTurn.taskRef)`（如需继续追问，请直接传 `continue_session: true` 与 `parent_task_id: \"\(latestTurn.taskRef)\"`）")
        if let attach = latestTurn.tmuxAttachCommand {
            lines.append("- tmux 会话：`\(attach)`")
        }

        let body = (replyText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? replyText!.trimmingCharacters(in: .whitespacesAndNewlines)
            : latestTurn.exactResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let body, !body.isEmpty {
            lines.append("")
            lines.append("### 最新一轮回复")
            lines.append(body)
        }
        if let webBlock = webAnnotationBlock?.trimmingCharacters(in: .whitespacesAndNewlines),
           !webBlock.isEmpty {
            lines.append("")
            lines.append(webBlock)
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    static func activateGeminiDesktop() -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != selfPID,
                  app.activationPolicy == .regular else { return false }
            let name = app.localizedName?.lowercased() ?? ""
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            return name.contains("gemini") || bundle.contains("gemini")
        }
        if let running {
            return running.activate(options: [.activateIgnoringOtherApps])
        }

        let candidatePaths = [
            "/Applications/Gemini.app",
            "/Applications/Google Gemini.app",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/Gemini.app"),
        ]
        for path in candidatePaths where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return false
    }
}
