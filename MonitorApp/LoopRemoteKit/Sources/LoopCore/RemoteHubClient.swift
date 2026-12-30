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
    private let streamSession: URLSession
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
        self.streamSession = session ?? Self.makeStreamSession()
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
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config, delegate: RemoteNoRedirects(), delegateQueue: nil)
    }

    public static func makeStreamSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 40
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: RemoteNoRedirects(), delegateQueue: nil)
    }

    // MARK: - Read Endpoints

    public func health() async throws -> ObserverHealth {
        let value: ObserverHealth = try await send("GET", "v1/health", timeout: 6)
        guard value.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return value
    }

    public func nodes(node: String = "all") async throws -> RemoteNodesSnapshot {
        let clean = try checkedIdentifier(node)
        return try await send("GET", "v1/nodes", query: [URLQueryItem(name: "node", value: clean)], timeout: 10)
    }

    public func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        guard (0...100_000).contains(offset) else { throw RemoteClientError.invalidEndpoint }
        let page: TaskPage = try await send(
            "GET",
            "v1/tasks",
            query: [
                URLQueryItem(name: "state", value: active ? "active" : "recent"),
                URLQueryItem(name: "offset", value: String(offset))
            ],
            timeout: 7
        )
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

    public func activity(
        _ taskRef: String,
        executionRef: String,
        after: String? = nil,
        limit: Int = 200
    ) async throws -> RemoteActivityPage {
        let ref = try checkedIdentifier(taskRef)
        let exec = try checkedIdentifier(executionRef)
        let clamped = max(1, min(600, limit))
        var query = [
            URLQueryItem(name: "execution_ref", value: exec),
            URLQueryItem(name: "limit", value: String(clamped)),
            URLQueryItem(name: "compact", value: "1"),
        ]
        if let after, !after.isEmpty {
            query.append(URLQueryItem(name: "after", value: after))
        }
        let page: RemoteActivityPage = try await send("GET", "v1/tasks/\(ref)/activity", query: query)
        guard page.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return page
    }

    public func activityStream(
        _ taskRef: String,
        executionRef: String,
        after: String? = nil,
        limit: Int = 200
    ) -> AsyncThrowingStream<RemoteActivityPage, Error>? {
        guard let ref = try? checkedIdentifier(taskRef),
              let exec = try? checkedIdentifier(executionRef),
              let token = try? tokenProvider(),
              !token.isEmpty,
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let clamped = max(1, min(600, limit))
        var query = [
            URLQueryItem(name: "execution_ref", value: exec),
            URLQueryItem(name: "limit", value: String(clamped)),
            URLQueryItem(name: "compact", value: "1"),
        ]
        if let after, !after.isEmpty {
            query.append(URLQueryItem(name: "after", value: after))
        }
        components.path = "/v1/tasks/\(ref)/activity/stream"
        components.queryItems = query
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let sseSession = self.streamSession

        return AsyncThrowingStream { continuation in
            let streamTask = Task {
                do {
                    let (bytes, response) = try await sseSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        continuation.finish(throwing: RemoteClientError.invalidResponse)
                        return
                    }
                    guard http.statusCode == 200, http.mimeType == "text/event-stream" else {
                        continuation.finish(throwing: RemoteClientError.server(http.statusCode, "SSE_UNAVAILABLE"))
                        return
                    }
                    let decoder = JSONDecoder()
                    decoder.keyDecodingStrategy = .convertFromSnakeCase
                    var currentEvent = ""
                    for try await rawLine in bytes.lines {
                        if Task.isCancelled { break }
                        if rawLine.hasPrefix(":") { continue }
                        if rawLine.hasPrefix("event:") {
                            currentEvent = rawLine.dropFirst(6).trimmingCharacters(in: .whitespaces)
                            continue
                        }
                        if rawLine.hasPrefix("data:") {
                            let payload = rawLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            let eventName = currentEvent.isEmpty ? "page" : currentEvent
                            currentEvent = ""
                            if eventName == "done" {
                                continuation.finish()
                                return
                            }
                            if eventName == "error" {
                                continuation.finish(throwing: RemoteClientError.invalidResponse)
                                return
                            }
                            if eventName == "page",
                               let data = payload.data(using: .utf8),
                               let page = try? decoder.decode(RemoteActivityPage.self, from: data),
                               page.schemaVersion == "1" {
                                continuation.yield(page)
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                streamTask.cancel()
            }
        }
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

    // MARK: - Server-Side Archives (`GET|POST|DELETE /v1/archives`)

    public func archives() async throws -> ArchiveListPage {
        let page: ArchiveListPage = try await send("GET", "v1/archives")
        guard page.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return page
    }

    public func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage {
        guard !items.isEmpty, items.count <= 500 else {
            return try await archives()
        }
        let body = try encodeJSON(ArchiveWriteRequest(items: items))
        let page: ArchiveListPage = try await send("POST", "v1/archives", body: body)
        guard page.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return page
    }

    public func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage {
        let ref = try checkedIdentifier(taskRef)
        let page: ArchiveListPage = try await send("DELETE", "v1/archives/\(ref)")
        guard page.schemaVersion == "1" else { throw RemoteClientError.incompatibleSchema }
        return page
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
        let ref = try checkedIdentifier(taskRef)
        let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        let iso = ISO8601DateFormatter().string(from: Date())
        let entry = RemoteArchiveEntry(
            taskRef: ref,
            executionRef: executionRef,
            title: cleanTitle.isEmpty ? ref : cleanTitle,
            archivedAt: iso
        )
        _ = try await archiveTasks([entry])
    }

    // MARK: - Memory Capsules & Proactive Cruise (`/v1/capsules`, `/v1/cruise`)

    public func capsules() async throws -> [MemoryCapsule] {
        let page: CapsuleListPage = try await send("GET", "v1/capsules")
        return page.items
    }

    public func cruiseState(capsuleId: String? = nil) async throws -> CruiseStateSnapshot {
        var query: [URLQueryItem] = []
        if let capsuleId, !capsuleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query.append(URLQueryItem(name: "capsule_id", value: try checkedIdentifier(capsuleId)))
        }
        return try await send("GET", "v1/cruise", query: query)
    }

    public func updateCruiseConfig(_ config: CruiseConfig) async throws -> CruiseStateSnapshot {
        let body = try encodeJSON(config)
        return try await send("POST", "v1/cruise/config", body: body)
    }

    public func runCruise(capsuleId: String = "auto") async throws -> CruiseStateSnapshot {
        let trimmed = capsuleId.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? "auto" : try checkedIdentifier(trimmed)
        let body = try encodeJSON(CruiseRunRequest(capsuleId: target))
        return try await send("POST", "v1/cruise/run", body: body)
    }

    public func decideCruiseProposal(
        id: String,
        decision: String,
        reason: String? = nil
    ) async throws -> CruiseStateSnapshot {
        let cleanId = try checkedIdentifier(id)
        let body = try encodeJSON(CruiseDecideRequest(decision: decision, reason: reason))
        return try await send("POST", "v1/cruise/proposals/\(cleanId)/decide", body: body)
    }

    // MARK: - Transport Internals

    private func checkedIdentifier(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39)
                      || (byte >= 0x41 && byte <= 0x5A)
                      || (byte >= 0x61 && byte <= 0x7A)
                      || byte == 0x5F
                      || byte == 0x2D
              }) else {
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
        body: Data? = nil,
        timeout: TimeInterval? = nil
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
        if let timeout {
            request.timeoutInterval = timeout
        }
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
