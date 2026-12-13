import Foundation

/// Rejects HTTP redirects so Bearer tokens are never forwarded off the paired Tailnet Hub.
private final class RemoteNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct RemoteErrorEnvelope: Decodable {
    let error: String?
}

/// Pure-URLSession cross-platform client for the Loop Hub Remote API (`p620` Tailscale Serve HTTPS).
/// Zero local subprocesses or SSH dependencies — works identically on iOS and macOS.
public actor RemoteHubClient {
    public let baseURL: URL
    private let session: URLSession
    private let tokenProvider: @Sendable () throws -> String

    public init(
        baseURL: URL,
        tokenProvider: @escaping @Sendable () throws -> String,
        session: URLSession? = nil
    ) throws {
        guard RemoteEndpointPolicy.validates(baseURL) else {
            throw RemoteClientError.invalidEndpoint
        }
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.session = session ?? Self.makeDefaultSession()
    }

    public init(baseURL: URL, bearerToken: String, session: URLSession? = nil) throws {
        let normalized = RemotePairingPayload.normalizeToken(bearerToken)
        guard !normalized.isEmpty else {
            throw RemoteClientError.credentialUnavailable
        }
        try self.init(baseURL: baseURL, tokenProvider: { normalized }, session: session)
    }

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: RemoteNoRedirects(), delegateQueue: nil)
    }

    // MARK: - Read Endpoints

    public func health() async throws -> ObserverHealth {
        let value: ObserverHealth = try await send("GET", "v1/health")
        guard value.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return value
    }

    public func nodes(node: String = "all") async throws -> RemoteNodesSnapshot {
        let clean = try checkedIdentifier(node)
        return try await send("GET", "v1/nodes", query: [URLQueryItem(name: "node", value: clean)])
    }

    public func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        guard (0...100_000).contains(offset) else { throw RemoteClientError.invalidEndpoint }
        let page: TaskPage = try await send("GET", "v1/tasks", query: [
            URLQueryItem(name: "state", value: active ? "active" : "recent"),
            URLQueryItem(name: "offset", value: String(offset))
        ])
        guard page.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return page
    }

    public func task(_ taskRef: String) async throws -> ObservedTask {
        let ref = try checkedIdentifier(taskRef)
        let value: ObservedTask = try await send("GET", "v1/tasks/\(ref)")
        guard value.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return value
    }

    public func events(_ taskRef: String, after: String? = nil) async throws -> EventPage {
        let ref = try checkedIdentifier(taskRef)
        let query = after.map { [URLQueryItem(name: "after", value: $0)] } ?? []
        return try await send("GET", "v1/tasks/\(ref)/events", query: query)
    }

    public func pane(_ taskRef: String, lines: Int = 80, node: String? = nil) async throws -> RemotePaneSnapshot {
        let ref = try checkedIdentifier(taskRef)
        let clamped = max(1, min(200, lines))
        var query = [URLQueryItem(name: "lines", value: String(clamped))]
        if let node, !node.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query.append(URLQueryItem(name: "node", value: try checkedIdentifier(node)))
        }
        return try await send("GET", "v1/tasks/\(ref)/pane", query: query)
    }

    // MARK: - Control Endpoints

    public func submitTask(_ request: RemoteSubmitTaskRequest) async throws -> RemoteSubmitTaskResponse {
        let body = try encodeJSON(request)
        return try await send("POST", "v1/tasks", body: body)
    }

    public func sendInput(
        taskRef: String,
        input: String,
        node: String? = nil,
        approved: Bool = true
    ) async throws -> RemoteSendInputResponse {
        let ref = try checkedIdentifier(taskRef)
        let payload = RemoteSendInputRequest(input: input, approved: approved, node: node)
        let body = try encodeJSON(payload)
        return try await send("POST", "v1/tasks/\(ref)/input", body: body)
    }

    public func cancelTask(
        taskRef: String,
        node: String? = nil,
        approved: Bool = true
    ) async throws -> RemoteCancelTaskResponse {
        let ref = try checkedIdentifier(taskRef)
        let payload = RemoteCancelTaskRequest(approved: approved, node: node)
        let body = try encodeJSON(payload)
        return try await send("POST", "v1/tasks/\(ref)/cancel", body: body)
    }

    public func archiveTask(
        taskRef: String,
        executionRef: String? = nil,
        title: String
    ) async throws {
        struct ArchivePayload: Encodable {
            let taskRef: String
            let executionRef: String?
            let title: String
        }
        struct ArchiveAck: Decodable {}
        let ref = try checkedIdentifier(taskRef)
        let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        let payload = ArchivePayload(
            taskRef: ref,
            executionRef: executionRef,
            title: cleanTitle.isEmpty ? ref : cleanTitle
        )
        let body = try encodeJSON(payload)
        let _: ArchiveAck = try await send("POST", "v1/archives", body: body)
    }

    // MARK: - Transport Internals

    private func checkedIdentifier(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else {
            throw RemoteClientError.badRequest("INVALID_IDENTIFIER")
        }
        return trimmed
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw RemoteClientError.invalidResponse
        }
    }

    private func send<T: Decodable & Sendable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> T {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteClientError.invalidEndpoint
        }
        components.path = "/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw RemoteClientError.invalidEndpoint
        }

        let token = try tokenProvider()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteClientError.invalidResponse
        }
        guard data.count < 2 * 1024 * 1024 else {
            throw RemoteClientError.invalidResponse
        }

        if http.statusCode == 200 {
            return try decodeJSON(T.self, from: data)
        }

        let code = (try? JSONDecoder().decode(RemoteErrorEnvelope.self, from: data))?.error
            ?? "HTTP_\(http.statusCode)"
        switch http.statusCode {
        case 401: throw RemoteClientError.unauthorized
        case 400: throw RemoteClientError.badRequest(code)
        case 404: throw RemoteClientError.notFound(code)
        case 409: throw RemoteClientError.conflict(code)
        case 503: throw RemoteClientError.serviceUnavailable(code)
        default: throw RemoteClientError.server(http.statusCode, code)
        }
    }
}
