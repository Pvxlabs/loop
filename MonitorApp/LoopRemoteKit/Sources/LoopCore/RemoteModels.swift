import Foundation
import Security

// MARK: - Remote Hub Error

public enum RemoteClientError: Error, Equatable, LocalizedError, Sendable {
    case invalidEndpoint
    case credentialUnavailable
    case unauthorized
    case badRequest(String)
    case notFound(String)
    case conflict(String)
    case serviceUnavailable(String)
    case server(Int, String)
    case invalidResponse
    case incompatibleSchema

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "Invalid Hub endpoint URL"
        case .credentialUnavailable: return "Hub bearer token is missing"
        case .unauthorized: return "Authentication failed (401)"
        case .badRequest(let code): return "Invalid request (\(code))"
        case .notFound(let code): return "Not found (\(code))"
        case .conflict(let code): return "Action conflict (\(code))"
        case .serviceUnavailable(let code): return "Node unavailable (\(code))"
        case .server(let status, let code): return "Server error \(status) (\(code))"
        case .invalidResponse: return "Invalid server response"
        case .incompatibleSchema: return "Incompatible schema version"
        }
    }
}

// MARK: - Endpoint Policy (Tailnet / Private / Loopback)

public enum RemoteEndpointPolicy {
    public static let privateSuffixes = [".ts.net", ".local", ".lan", ".internal", ".home.arpa"]

    public static func isPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        if host == "localhost" { return true }
        if !host.contains(".") { return true }
        if privateSuffixes.contains(where: { host.hasSuffix($0) }) { return true }
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4,
           parts.allSatisfy({ part in
               !part.isEmpty && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
           }) {
            return true
        }
        return false
    }

    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    public static func validates(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              (url.path.isEmpty || url.path == "/")
        else { return false }
        if scheme == "http" {
            return isLoopbackHost(host)
        }
        guard scheme == "https" else { return false }
        return (url.port ?? 443) == 443 || isPrivateHost(host)
    }
}

// MARK: - Pairing Payload (QR / Deep Link)

/// Encodes a zero-typing pairing payload (`loop-remote://pair?endpoint=...&token=...` or JSON).
public struct RemotePairingPayload: Codable, Sendable, Equatable {
    public let endpoint: String
    public let token: String
    public let label: String?

    public init(endpoint: String, token: String, label: String? = nil) {
        self.endpoint = endpoint
        self.token = token
        self.label = label
    }

    public var validatedURL: URL? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), RemoteEndpointPolicy.validates(url) else {
            return nil
        }
        return url
    }

    public static func normalizeToken(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("bearer ") {
            value = String(value.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    public static func isValidTokenFormat(_ raw: String) -> Bool {
        normalizeToken(raw).range(of: "^[A-Za-z0-9_-]{16,256}$", options: .regularExpression) != nil
    }

    /// Parses either a `loop-remote://pair?endpoint=...&token=...` URI or a JSON object payload.
    public static func parse(_ raw: String) -> RemotePairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(RemotePairingPayload.self, from: data) {
            let cleanToken = normalizeToken(decoded.token)
            let candidate = RemotePairingPayload(
                endpoint: decoded.endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                token: cleanToken,
                label: decoded.label
            )
            guard candidate.validatedURL != nil, isValidTokenFormat(candidate.token) else { return nil }
            return candidate
        }

        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "loop-remote",
              let items = comps.queryItems else {
            return nil
        }
        let map = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, last in last })
        guard let endpoint = map["endpoint"], let token = map["token"] else { return nil }
        let candidate = RemotePairingPayload(
            endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            token: normalizeToken(token),
            label: map["label"]
        )
        guard candidate.validatedURL != nil, isValidTokenFormat(candidate.token) else { return nil }
        return candidate
    }
}

// MARK: - Cross-platform Keychain Store

public enum RemoteKeychainStore {
    private static let service = "com.pvxlabs.loop.remote"
    public static let defaultAccount = "hub-primary"

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    public static func readToken(account: String = defaultAccount) throws -> String {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            throw RemoteClientError.credentialUnavailable
        }
        return token
    }

    public static func saveToken(_ rawToken: String, account: String = defaultAccount) throws {
        let token = RemotePairingPayload.normalizeToken(rawToken)
        guard RemotePairingPayload.isValidTokenFormat(token) else {
            throw RemoteClientError.credentialUnavailable
        }
        let query = baseQuery(account: account)
        _ = SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw RemoteClientError.credentialUnavailable
        }
    }

    public static func deleteToken(account: String = defaultAccount) {
        _ = SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}

// MARK: - Phase 1 Remote HTTP Wire Models

public struct RemoteProviderInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { provider }
    public let provider: String
    public let available: Bool
    public let binary: String?
    public let executionMode: String?
}

public struct RemoteNodeSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String { node ?? host }
    public let node: String?
    public let host: String
    public let online: Bool
    public let activeCount: Int
    public let queuedCount: Int
    public let maxConcurrent: Int
    public let sqliteBytes: Int64?
    public let observedAt: String?
    public let activeWorkspaces: [String]
    public let providers: [RemoteProviderInfo]
    public let error: String?

    public var displayName: String {
        let raw = (node ?? host).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.contains("p620") { return "p620" }
        if raw.contains("imac") { return "imac" }
        if raw == "air" || raw.hasPrefix("air.") { return "air" }
        return node ?? host
    }

    private enum CodingKeys: String, CodingKey {
        case node, host, online, activeCount, queuedCount, maxConcurrent
        case sqliteBytes, observedAt, activeWorkspaces, providers, error
    }

    public init(
        node: String? = nil,
        host: String,
        online: Bool = true,
        activeCount: Int = 0,
        queuedCount: Int = 0,
        maxConcurrent: Int = 4,
        sqliteBytes: Int64? = nil,
        observedAt: String? = nil,
        activeWorkspaces: [String] = [],
        providers: [RemoteProviderInfo] = [],
        error: String? = nil
    ) {
        self.node = node
        self.host = host
        self.online = online
        self.activeCount = activeCount
        self.queuedCount = queuedCount
        self.maxConcurrent = maxConcurrent
        self.sqliteBytes = sqliteBytes
        self.observedAt = observedAt
        self.activeWorkspaces = activeWorkspaces
        self.providers = providers
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        node = try c.decodeIfPresent(String.self, forKey: .node)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? node ?? "unknown"
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? true
        activeCount = try c.decodeIfPresent(Int.self, forKey: .activeCount) ?? 0
        queuedCount = try c.decodeIfPresent(Int.self, forKey: .queuedCount) ?? 0
        maxConcurrent = try c.decodeIfPresent(Int.self, forKey: .maxConcurrent) ?? 0
        sqliteBytes = try c.decodeIfPresent(Int64.self, forKey: .sqliteBytes)
        observedAt = try c.decodeIfPresent(String.self, forKey: .observedAt)
        activeWorkspaces = try c.decodeIfPresent([String].self, forKey: .activeWorkspaces) ?? []
        providers = try c.decodeIfPresent([RemoteProviderInfo].self, forKey: .providers) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

/// `GET /v1/nodes` response — handles both aggregated `node=all` and single-node payloads.
public struct RemoteNodesSnapshot: Codable, Sendable, Equatable {
    public let localNode: String?
    public let observedAt: String?
    public let onlineCount: Int
    public let offlineCount: Int
    public let totalActiveCount: Int
    public let totalQueuedCount: Int
    public let nodes: [RemoteNodeSummary]

    private enum CodingKeys: String, CodingKey {
        case localNode, observedAt, onlineCount, offlineCount, totalActiveCount, totalQueuedCount, nodes
    }

    public init(
        localNode: String? = nil,
        observedAt: String? = nil,
        onlineCount: Int,
        offlineCount: Int,
        totalActiveCount: Int,
        totalQueuedCount: Int,
        nodes: [RemoteNodeSummary]
    ) {
        self.localNode = localNode
        self.observedAt = observedAt
        self.onlineCount = onlineCount
        self.offlineCount = offlineCount
        self.totalActiveCount = totalActiveCount
        self.totalQueuedCount = totalQueuedCount
        self.nodes = nodes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let dict = try? c.decodeIfPresent([String: RemoteNodeSummary].self, forKey: .nodes) {
            let preferredOrder = ["p620": 0, "imac": 1, "air": 2]
            let sorted = dict.values.sorted { lhs, rhs in
                let lRank = preferredOrder[lhs.displayName] ?? 99
                let rRank = preferredOrder[rhs.displayName] ?? 99
                return lRank != rRank ? lRank < rRank : lhs.displayName < rhs.displayName
            }
            self.localNode = try c.decodeIfPresent(String.self, forKey: .localNode)
            self.observedAt = try c.decodeIfPresent(String.self, forKey: .observedAt)
            self.nodes = sorted
            self.onlineCount = try c.decodeIfPresent(Int.self, forKey: .onlineCount) ?? sorted.filter(\.online).count
            self.offlineCount = try c.decodeIfPresent(Int.self, forKey: .offlineCount) ?? sorted.filter { !$0.online }.count
            self.totalActiveCount = try c.decodeIfPresent(Int.self, forKey: .totalActiveCount) ?? sorted.reduce(0) { $0 + $1.activeCount }
            self.totalQueuedCount = try c.decodeIfPresent(Int.self, forKey: .totalQueuedCount) ?? sorted.reduce(0) { $0 + $1.queuedCount }
        } else {
            let single = try RemoteNodeSummary(from: decoder)
            self.localNode = single.displayName
            self.observedAt = single.observedAt
            self.nodes = [single]
            self.onlineCount = single.online ? 1 : 0
            self.offlineCount = single.online ? 0 : 1
            self.totalActiveCount = single.activeCount
            self.totalQueuedCount = single.queuedCount
        }
    }
}

/// `POST /v1/tasks` request body.
public struct RemoteSubmitTaskRequest: Encodable, Sendable, Equatable {
    public let title: String?
    public let prompt: String
    public let node: String?
    public let workspace: String?
    public let project: String?
    public let capsuleId: String?
    public let provider: String?
    public let model: String?
    public let effort: String?
    public let parentTaskId: String?
    public let continueSession: Bool?
    public let readOnly: Bool?

    public init(
        title: String? = nil,
        prompt: String,
        node: String? = nil,
        workspace: String? = nil,
        project: String? = nil,
        capsuleId: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        parentTaskId: String? = nil,
        continueSession: Bool? = nil,
        readOnly: Bool? = nil
    ) {
        self.title = title
        self.prompt = prompt
        self.node = node
        self.workspace = workspace
        self.project = project
        self.capsuleId = capsuleId
        self.provider = provider
        self.model = model
        self.effort = effort
        self.parentTaskId = parentTaskId
        self.continueSession = continueSession
        self.readOnly = readOnly
    }
}

/// `POST /v1/tasks` response body.
public struct RemoteSubmitTaskResponse: Codable, Sendable, Equatable {
    public let taskRef: String
    public let state: String?
    public let node: String?
    public let host: String?
    public let workspace: String?
    public let provider: String?
    public let model: String?
    public let tmuxSession: String?

    public init(
        taskRef: String,
        state: String? = nil,
        node: String? = nil,
        host: String? = nil,
        workspace: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        tmuxSession: String? = nil
    ) {
        self.taskRef = taskRef
        self.state = state
        self.node = node
        self.host = host
        self.workspace = workspace
        self.provider = provider
        self.model = model
        self.tmuxSession = tmuxSession
    }
}

/// `POST /v1/tasks/{ref}/input` request body.
public struct RemoteSendInputRequest: Encodable, Sendable, Equatable {
    public let input: String
    public let approved: Bool
    public let node: String?

    public init(input: String, approved: Bool = true, node: String? = nil) {
        self.input = input
        self.approved = approved
        self.node = node
    }
}

/// `POST /v1/tasks/{ref}/input` response body.
public struct RemoteSendInputResponse: Codable, Sendable, Equatable {
    public let taskRef: String
    public let sent: Bool?
    public let state: String?
    public let stage: String?
    public let node: String?

    public init(
        taskRef: String,
        sent: Bool? = true,
        state: String? = nil,
        stage: String? = nil,
        node: String? = nil
    ) {
        self.taskRef = taskRef
        self.sent = sent
        self.state = state
        self.stage = stage
        self.node = node
    }
}

/// `POST /v1/tasks/{ref}/cancel` request body.
public struct RemoteCancelTaskRequest: Encodable, Sendable, Equatable {
    public let approved: Bool
    public let node: String?

    public init(approved: Bool = true, node: String? = nil) {
        self.approved = approved
        self.node = node
    }
}

/// `POST /v1/tasks/{ref}/cancel` response body.
public struct RemoteCancelTaskResponse: Codable, Sendable, Equatable {
    public let taskRef: String
    public let state: String
    public let cancelRequested: Bool
    public let node: String?

    public init(
        taskRef: String,
        state: String,
        cancelRequested: Bool,
        node: String? = nil
    ) {
        self.taskRef = taskRef
        self.state = state
        self.cancelRequested = cancelRequested
        self.node = node
    }
}

/// `GET /v1/tasks/{ref}/pane` response body.
public struct RemotePaneSnapshot: Codable, Sendable, Equatable {
    public let taskRef: String
    public let session: String?
    public let alive: Bool?
    public let paneCurrentCommand: String?
    public let captured: String?
    public let lines: Int?
    public let node: String?

    private enum CodingKeys: String, CodingKey {
        case taskRef, session, alive, paneCurrentCommand, captured, text, output, lines, node
    }

    public init(
        taskRef: String,
        session: String? = nil,
        alive: Bool? = nil,
        paneCurrentCommand: String? = nil,
        captured: String? = nil,
        lines: Int? = nil,
        node: String? = nil
    ) {
        self.taskRef = taskRef
        self.session = session
        self.alive = alive
        self.paneCurrentCommand = paneCurrentCommand
        self.captured = captured
        self.lines = lines
        self.node = node
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskRef = try c.decodeIfPresent(String.self, forKey: .taskRef) ?? ""
        session = try c.decodeIfPresent(String.self, forKey: .session)
        alive = try c.decodeIfPresent(Bool.self, forKey: .alive)
        paneCurrentCommand = try c.decodeIfPresent(String.self, forKey: .paneCurrentCommand)
        captured = try c.decodeIfPresent(String.self, forKey: .captured)
            ?? (try c.decodeIfPresent(String.self, forKey: .text))
            ?? (try c.decodeIfPresent(String.self, forKey: .output))
        lines = try c.decodeIfPresent(Int.self, forKey: .lines)
        node = try c.decodeIfPresent(String.self, forKey: .node)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(taskRef, forKey: .taskRef)
        try c.encodeIfPresent(session, forKey: .session)
        try c.encodeIfPresent(alive, forKey: .alive)
        try c.encodeIfPresent(paneCurrentCommand, forKey: .paneCurrentCommand)
        try c.encodeIfPresent(captured, forKey: .captured)
        try c.encodeIfPresent(lines, forKey: .lines)
        try c.encodeIfPresent(node, forKey: .node)
    }
}

// MARK: - Live Execution Activity Stream (`GET /v1/tasks/{ref}/activity` & `/activity/stream`)

public struct RemoteActivityMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let ordinal: Int64
    public let revision: Int64
    public let timestampMs: Int64?
    public let kind: String
    public let text: String
    public let truncated: Bool
    public let role: String?
    public let itemType: String?
    public let eventKind: String?
    public let toolName: String?
    public let toolUseId: String?
    public let isError: Bool?
    public let ephemeral: Bool?

    public init(
        id: String,
        ordinal: Int64,
        revision: Int64 = 1,
        timestampMs: Int64? = nil,
        kind: String,
        text: String,
        truncated: Bool = false,
        role: String? = nil,
        itemType: String? = nil,
        eventKind: String? = nil,
        toolName: String? = nil,
        toolUseId: String? = nil,
        isError: Bool? = nil,
        ephemeral: Bool? = nil
    ) {
        self.id = id
        self.ordinal = ordinal
        self.revision = revision
        self.timestampMs = timestampMs
        self.kind = kind
        self.text = text
        self.truncated = truncated
        self.role = role
        self.itemType = itemType
        self.eventKind = eventKind
        self.toolName = toolName
        self.toolUseId = toolUseId
        self.isError = isError
        self.ephemeral = ephemeral
    }

    public var date: Date? {
        timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
    }
}

public struct RemoteActivityPage: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let taskRef: String
    public let executionRef: String
    public let observedAt: String?
    public let source: String?
    public let availability: String
    public let reason: String?
    public let items: [RemoteActivityMessage]
    public let nextCursor: String?
    public let olderCursor: String?
    public let hasMore: Bool

    public init(
        schemaVersion: String = "1",
        taskRef: String,
        executionRef: String,
        observedAt: String? = nil,
        source: String? = "CODEX_NATIVE_HISTORY",
        availability: String = "AVAILABLE",
        reason: String? = nil,
        items: [RemoteActivityMessage],
        nextCursor: String? = nil,
        olderCursor: String? = nil,
        hasMore: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.observedAt = observedAt
        self.source = source
        self.availability = availability
        self.reason = reason
        self.items = items
        self.nextCursor = nextCursor
        self.olderCursor = olderCursor
        self.hasMore = hasMore
    }
}

// MARK: - Clean Coalesced Mobile Transcript Builder (eliminates raw `Tool result` noise)

public enum RemotePlanStepState: String, Sendable, Equatable {
    case completed
    case inProgress
    case pending
}

public struct RemotePlanStep: Identifiable, Sendable, Equatable {
    public let id: Int
    public let title: String
    public let state: RemotePlanStepState

    public init(id: Int, title: String, state: RemotePlanStepState) {
        self.id = id
        self.title = title
        self.state = state
    }
}

public enum RemoteExecutionActionKind: String, Sendable, Equatable {
    case thinking
    case explore
    case search
    case command
    case edit
    case tool
    case error

    public var symbolName: String {
        switch self {
        case .thinking: return "sparkles"
        case .explore: return "doc.text"
        case .search: return "magnifyingglass"
        case .command: return "terminal"
        case .edit: return "pencil"
        case .tool: return "wrench.and.screwdriver"
        case .error: return "exclamationmark.triangle.fill"
        }
    }
}

public struct RemoteExecutionFeedItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: RemoteExecutionActionKind
    public let label: String
    public let detail: String?

    public init(id: String, kind: RemoteExecutionActionKind, label: String, detail: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.detail = detail
    }
}

public struct RemoteAssistantEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let markdown: String
    public let isFinal: Bool

    public init(id: String, markdown: String, isFinal: Bool) {
        self.id = id
        self.markdown = markdown
        self.isFinal = isFinal
    }
}

public struct RemoteTranscriptSnapshot: Sendable, Equatable {
    public let userPrompts: [String]
    public let planSteps: [RemotePlanStep]
    public let executionFeed: [RemoteExecutionFeedItem]
    public let assistantEntries: [RemoteAssistantEntry]
    public let liveHeadline: String?

    public init(
        userPrompts: [String] = [],
        planSteps: [RemotePlanStep] = [],
        executionFeed: [RemoteExecutionFeedItem] = [],
        assistantEntries: [RemoteAssistantEntry] = [],
        liveHeadline: String? = nil
    ) {
        self.userPrompts = userPrompts
        self.planSteps = planSteps
        self.executionFeed = executionFeed
        self.assistantEntries = assistantEntries
        self.liveHeadline = liveHeadline
    }

    public var isEmpty: Bool {
        userPrompts.isEmpty && planSteps.isEmpty && executionFeed.isEmpty && assistantEntries.isEmpty
    }
}

public enum RemoteTranscriptBuilder {
    private enum RawStep {
        case noise
        case user(String)
        case plan([RemotePlanStep])
        case action(id: String, kind: RemoteExecutionActionKind, detail: String?)
        case assistant(id: String, text: String, isFinal: Bool)
    }

    public static func build(
        from messages: [RemoteActivityMessage],
        isTerminal: Bool = false,
        hasBlocker: Bool = false
    ) -> RemoteTranscriptSnapshot {
        let ordered = messages.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        var prompts: [String] = []
        var latestPlan: [RemotePlanStep] = []
        var rawActions: [(id: String, kind: RemoteExecutionActionKind, detail: String?)] = []
        var assistants: [RemoteAssistantEntry] = []
        var liveHeadline: String? = nil

        for msg in ordered {
            switch classify(msg) {
            case .noise:
                continue
            case .user(let prompt):
                let clean = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                if !prompts.contains(where: { normalize($0) == normalize(clean) }) {
                    prompts.append(clean)
                }
                liveHeadline = "Waiting for response…"
            case .plan(let steps):
                latestPlan = steps
                if let active = steps.first(where: { $0.state == .inProgress }) ?? steps.first(where: { $0.state == .pending }) {
                    liveHeadline = active.title
                }
            case .action(let id, let kind, let detail):
                rawActions.append((id, kind, detail))
                switch kind {
                case .thinking: liveHeadline = detail ?? "Thinking…"
                case .explore: liveHeadline = detail.map { "Reading \($0)" } ?? "Reading files…"
                case .search: liveHeadline = detail.map { "Searching \($0)" } ?? "Searching codebase…"
                case .command: liveHeadline = detail.map { "Running \($0)" } ?? "Running command…"
                case .edit: liveHeadline = detail.map { "Editing \($0)" } ?? "Editing files…"
                case .tool: liveHeadline = detail.map { "Using \($0)" } ?? "Running tool…"
                case .error: liveHeadline = detail ?? "Handling error…"
                }
            case .assistant(let id, let rawText, let isFinal):
                let clean = stripResultBanner(rawText)
                guard !clean.isEmpty else { continue }
                liveHeadline = isFinal ? nil : "Generating response…"
                let normNext = normalize(clean)
                if let last = assistants.last {
                    let normPrev = normalize(last.markdown)
                    if normNext == normPrev || normPrev.contains(normNext) {
                        if isFinal && !last.isFinal {
                            assistants[assistants.count - 1] = RemoteAssistantEntry(id: last.id, markdown: last.markdown, isFinal: true)
                        }
                        continue
                    } else if normNext.contains(normPrev) {
                        assistants[assistants.count - 1] = RemoteAssistantEntry(id: id, markdown: clean, isFinal: isFinal || last.isFinal)
                        continue
                    }
                }
                assistants.append(RemoteAssistantEntry(id: id, markdown: clean, isFinal: isFinal))
            }
        }

        if isTerminal, !latestPlan.contains(where: { $0.state == .pending }) {
            latestPlan = latestPlan.map {
                $0.state == .inProgress ? RemotePlanStep(id: $0.id, title: $0.title, state: .completed) : $0
            }
        }

        let filteredActions = (hasBlocker || (isTerminal && !assistants.isEmpty))
            ? rawActions.filter { $0.kind != .error }
            : rawActions
        let coalesced = coalesceActions(filteredActions)
        return RemoteTranscriptSnapshot(
            userPrompts: prompts,
            planSteps: latestPlan,
            executionFeed: coalesced,
            assistantEntries: assistants,
            liveHeadline: isTerminal ? nil : liveHeadline
        )
    }

    private static func coalesceActions(
        _ actions: [(id: String, kind: RemoteExecutionActionKind, detail: String?)]
    ) -> [RemoteExecutionFeedItem] {
        var items: [RemoteExecutionFeedItem] = []
        var runKind: RemoteExecutionActionKind?
        var runID: String = ""
        var runCount: Int = 0
        var runDetails: [String] = []

        func flush() {
            guard let kind = runKind, runCount > 0 else { return }
            defer {
                runKind = nil
                runID = ""
                runCount = 0
                runDetails = []
            }
            var seen = Set<String>()
            let unique = runDetails.filter { !$0.isEmpty && seen.insert($0).inserted }
            let joined = unique.isEmpty ? nil : unique.prefix(3).map { clip($0, limit: 48) }.joined(separator: " · ")

            let label: String
            switch kind {
            case .thinking:
                label = "Thinking"
            case .explore:
                label = runCount == 1 ? "Explored 1 file" : "Explored \(runCount) files"
            case .search:
                label = runCount == 1 ? "Searched codebase" : "Ran \(runCount) searches"
            case .command:
                label = runCount == 1 ? "Ran command" : "Ran \(runCount) commands"
            case .edit:
                label = runCount == 1 ? "Edited 1 file" : "Edited \(runCount) files"
            case .tool:
                label = runCount == 1 ? (unique.first.map { "Used \($0)" } ?? "Used 1 tool") : "Used \(runCount) tools"
            case .error:
                label = runCount == 1 ? "Error" : "\(runCount) errors"
            }
            let detail = (kind == .tool && runCount == 1) ? nil : (kind == .thinking ? unique.last.map { clip($0, limit: 88) } : joined)
            items.append(RemoteExecutionFeedItem(id: runID, kind: kind, label: label, detail: detail))
        }

        for step in actions {
            if runKind == step.kind {
                runCount += 1
                if let d = step.detail, !d.isEmpty { runDetails.append(d) }
            } else {
                flush()
                runKind = step.kind
                runID = step.id
                runCount = 1
                runDetails = step.detail.map { [$0] } ?? []
            }
        }
        flush()
        return items
    }

    private static func classify(_ msg: RemoteActivityMessage) -> RawStep {
        let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .noise }

        let xmlNoise = [
            "<command-name>", "<command-message>", "<local-command-stdout>",
            "<system-reminder>", "<task-notification>",
            "<SYSTEM_MESSAGE>", "<EPHEMERAL_MESSAGE>"
        ]
        if xmlNoise.contains(where: { trimmed.contains($0) }) { return .noise }

        let firstPlain = firstNonEmptyLine(trimmed)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerFirst = firstPlain.lowercased()

        if let itemType = msg.itemType {
            switch itemType {
            case "status":
                return msg.isError == true ? .action(id: msg.id, kind: .error, detail: firstPlain) : .noise
            case "error":
                return .action(id: msg.id, kind: .error, detail: firstPlain)
            case "reasoning":
                return .action(id: msg.id, kind: .thinking, detail: cleanThinkingDetail(trimmed))
            case "tool_result":
                return .noise
            case "tool_call":
                if let plan = parsePlan(trimmed) { return .plan(plan) }
                let label = msg.toolName ?? cleanToolName(firstPlain)
                return .action(id: msg.id, kind: inferToolKind(label + " " + firstPlain), detail: cleanTarget(from: firstPlain, fallback: label))
            case "message":
                if msg.role == "user" {
                    return .user(cleanUserPrompt(trimmed))
                }
                return .assistant(id: msg.id, text: trimmed, isFinal: false)
            case "result":
                return .assistant(id: msg.id, text: trimmed, isFinal: true)
            default:
                break
            }
        }

        let lifecyclePrefixes = [
            "prompt injected", "task started", "execution started", "tmux session started",
            "provider launched", "provider session resumed", "follow-up in the live pane",
            "workspace trust accepted", "session ready", "session started", "session stopped",
            "session resumed", "cancel sent", "cancel requested", "tmux pane exited",
            "result received", "prompt accepted"
        ]
        if lifecyclePrefixes.contains(where: { lowerFirst.hasPrefix($0) }) {
            return .noise
        }

        if lowerFirst.hasPrefix("tool result") || lowerFirst.hasPrefix("tool output") || lowerFirst.hasPrefix("tool error") {
            return .noise
        }
        if lowerFirst.hasPrefix("thinking") {
            return .action(id: msg.id, kind: .thinking, detail: cleanThinkingDetail(trimmed))
        }

        let lowerKind = msg.kind.lowercased()
        if lowerKind != "result", let plan = parsePlan(trimmed) {
            return .plan(plan)
        }
        if lowerKind == "user" || lowerKind == "prompt" {
            return .user(cleanUserPrompt(trimmed))
        }
        if lowerKind != "result",
           trimmed.hasPrefix("<USER_REQUEST>")
           || trimmed.hasPrefix("<pasted_content")
           || trimmed.hasPrefix("[Loop Shared Memory")
           || trimmed.hasPrefix("[Active Memory Capsule:")
           || trimmed.hasPrefix("[Live Repo Facts")
           || trimmed.hasPrefix("[Loop Runtime Capabilities]")
           || trimmed.hasPrefix("[Upstream Task Context") {
            return .user(cleanUserPrompt(trimmed))
        }

        if lowerFirst.hasPrefix("tool ·") || lowerFirst.hasPrefix("tool:") {
            let name = cleanToolName(firstPlain)
            return .action(id: msg.id, kind: inferToolKind(firstPlain), detail: name)
        }
        if trimmed.hasPrefix(">") && lowerKind != "result" {
            return .noise
        }

        let lineCount = trimmed.components(separatedBy: .newlines).count
        if lineCount <= 6 && lowerKind != "result" {
            for (prefixes, kind) in [
                (["ran ", "bash ", "command "], RemoteExecutionActionKind.command),
                (["searched ", "grep ", "glob "], RemoteExecutionActionKind.search),
                (["read "], RemoteExecutionActionKind.explore),
                (["edited ", "wrote ", "edit ", "write "], RemoteExecutionActionKind.edit),
            ] {
                if let match = prefixes.first(where: { lowerFirst.hasPrefix($0) }) {
                    let target = String(firstPlain.dropFirst(match.count)).trimmingCharacters(in: .whitespaces)
                    return .action(id: msg.id, kind: kind, detail: shortPath(target))
                }
            }
        }

        return .assistant(id: msg.id, text: trimmed, isFinal: lowerKind == "result")
    }

    private static func parsePlan(_ text: String) -> [RemotePlanStep]? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let idx = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }
        let header = lines[idx].replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        guard header == "Plan" || header.hasPrefix("Plan ·") || header.hasPrefix("Plan:") else {
            return nil
        }
        var steps: [RemotePlanStep] = []
        for raw in lines[(idx + 1)...] {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(">") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            guard line.hasPrefix("- [") || line.hasPrefix("* [") else { continue }
            let rest = String(line.dropFirst(3))
            guard let close = rest.firstIndex(of: "]") else { continue }
            let mark = String(rest[..<close]).trimmingCharacters(in: .whitespaces).lowercased()
            let title = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { continue }
            let state: RemotePlanStepState
            switch mark {
            case "x", "✓", "done": state = .completed
            case "/", "~", ">", "•", "●": state = .inProgress
            default: state = .pending
            }
            steps.append(RemotePlanStep(id: steps.count, title: title, state: state))
        }
        return steps.isEmpty ? nil : steps
    }

    private static func cleanUserPrompt(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<pasted_content"), let end = text.firstIndex(of: ">") {
            text = String(text[text.index(after: end)...])
            if let close = text.range(of: "</pasted_content", options: .backwards) {
                text = String(text[..<close.lowerBound])
            }
        }
        if let open = text.range(of: "<USER_REQUEST>") {
            text = String(text[open.upperBound...])
        }
        if let close = text.range(of: "</USER_REQUEST>") {
            text = String(text[..<close.lowerBound])
        }
        for stop in ["<ADDITIONAL_METADATA>", "<USER_SETTINGS_CHANGE>"] {
            if let r = text.range(of: stop) { text = String(text[..<r.lowerBound]) }
        }
        let lines = text.components(separatedBy: "\n")
        if let userTaskIdx = lines.lastIndex(where: {
            let s = $0.trimmingCharacters(in: .whitespaces)
            return s == "[User Task]" || s == "[Your Task]"
        }) {
            text = lines[(userTaskIdx + 1)...].joined(separator: "\n")
        } else if text.hasPrefix("[Upstream Task Context")
               || text.hasPrefix("[Loop Shared Memory")
               || text.hasPrefix("[Active Memory Capsule:")
               || text.hasPrefix("[Live Repo Facts")
               || text.hasPrefix("[Loop Runtime Capabilities]") {
            return ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanThinkingDetail(_ raw: String) -> String? {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        if lines[0].lowercased().hasPrefix("thinking") {
            let tail = String(lines[0].dropFirst("thinking".count)).trimmingCharacters(in: CharacterSet(charactersIn: " :·-"))
            if !tail.isEmpty { return clip(tail, limit: 88) }
            let rest = lines.dropFirst().joined(separator: " ")
            return rest.isEmpty ? nil : clip(rest, limit: 88)
        }
        return clip(lines.joined(separator: " "), limit: 88)
    }

    private static func stripResultBanner(_ raw: String) -> String {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let idx = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return ""
        }
        let first = lines[idx].replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces).lowercased()
        if first.hasPrefix("result · completed") || first.hasPrefix("result · pass")
            || first == "result · failed" || first == "result · cancelled" {
            return lines[(idx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanToolName(_ header: String) -> String {
        var s = header.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        for prefix in ["Tool ·", "Tool:", "tool ·", "tool:"] {
            if let r = s.range(of: prefix) {
                s = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return (s.components(separatedBy: "__").last ?? s).trimmingCharacters(in: .whitespaces)
    }

    private static func cleanTarget(from firstLine: String, fallback: String) -> String {
        let cleaned = cleanToolName(firstLine)
        return shortPath(cleaned.isEmpty ? fallback : cleaned)
    }

    private static func shortPath(_ raw: String) -> String {
        let head = raw.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces) ?? raw
        let parts = head.split(separator: "/").map(String.init)
        if parts.count >= 2, let last = parts.last, last.count <= 32 {
            return last
        }
        return head
    }

    private static func inferToolKind(_ text: String) -> RemoteExecutionActionKind {
        let lower = text.lowercased()
        if lower.contains("grep") || lower.contains("glob") || lower.contains("search") || lower.contains("find_by_name") {
            return .search
        }
        if lower.contains("read") || lower.contains("view_file") || lower.contains("list_dir") {
            return .explore
        }
        if lower.contains("write") || lower.contains("edit") || lower.contains("replace_file") || lower.contains("patch") {
            return .edit
        }
        if lower.contains("bash") || lower.contains("command") || lower.contains("shell") || lower.contains("exec") || lower.contains("ran ") {
            return .command
        }
        return .tool
    }

    private static func firstNonEmptyLine(_ text: String) -> String {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return line }
        }
        return text
    }

    private static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clip(_ text: String, limit: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > limit else { return single }
        return String(single.prefix(max(1, limit - 1))) + "…"
    }
}
