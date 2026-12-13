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
    public let capsuleId: String?
    public let provider: String?
    public let model: String?
    public let effort: String?
    public let readOnly: Bool?

    public init(
        title: String? = nil,
        prompt: String,
        node: String? = nil,
        workspace: String? = nil,
        capsuleId: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        readOnly: Bool? = nil
    ) {
        self.title = title
        self.prompt = prompt
        self.node = node
        self.workspace = workspace
        self.capsuleId = capsuleId
        self.provider = provider
        self.model = model
        self.effort = effort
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
