import Foundation
import Security

public enum MonitorError: Error, Equatable {
    case invalidEndpoint, credentialUnavailable, invalidResponse, incompatibleSchema
    case server(Int)
}


/// Endpoint policy for the private, read-only Observer.
///
/// Tailnet MagicDNS names (`.ts.net`) are first-class private hosts: Tailscale
/// issues them a publicly trusted certificate, so URLSession validates the TLS
/// chain with the system trust store — no pinning, ATS exception or proxy.
/// A non-standard port (the engine uses 18789) is only accepted for these
/// private hosts, `.local`/`.lan`/`.internal` names, localhost or IP literals.
enum ObserverEndpointPolicy {
    static let privateSuffixes = [".ts.net", ".local", ".lan", ".internal", ".home.arpa"]

    static func isPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        if host == "localhost" { return true }
        // Single-label MagicDNS/host names (for example `p620`) are LAN-local.
        if !host.contains(".") { return true }
        if privateSuffixes.contains(where: { host.hasSuffix($0) }) { return true }
        if host.contains(":") { return true } // IPv6 literal
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4,
           parts.allSatisfy({ part in
               !part.isEmpty && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
           }) {
            return true
        }
        return false
    }

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    static func validates(_ url: URL) -> Bool {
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

public protocol ObserverServing: Sendable {
    func health() async throws -> ObserverHealth
    func tasks(active: Bool, offset: Int) async throws -> TaskPage
    func task(_ ref: String) async throws -> ObservedTask
    func events(_ ref: String, after: String?) async throws -> EventPage
}

/// Server-side archive persistence. Older Observers do not expose these routes
/// and answer 404/405; callers fall back to the local `UserDefaults` archive.
public protocol ArchiveSyncServing: Sendable {
    func archives() async throws -> ArchiveListPage
    func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage
    func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage
}

/// Server-published Memory Capsule list & management (`GET|POST|DELETE /v1/capsules`).
public protocol CapsuleServing: Sendable {
    func fetchCapsules() async throws -> [MemoryCapsule]
    func upsertCapsule(_ capsule: MemoryCapsule) async throws -> [MemoryCapsule]
    func deleteCapsule(id: String) async throws -> [MemoryCapsule]
}

/// Proactive Cruise endpoints (`/v1/cruise*`).
public protocol CruiseServing: Sendable {
    func fetchCruise(capsuleID: String?) async throws -> CruiseStateSnapshot
    func updateCruiseConfig(_ config: CruiseConfig) async throws -> CruiseStateSnapshot
    func triggerCruiseRun(capsuleID: String) async throws -> CruiseStateSnapshot
    func triggerCruiseRun(capsuleID: String, lane: String?) async throws -> CruiseStateSnapshot
    func decideCruiseProposal(id: String, decision: String, reason: String?) async throws -> CruiseStateSnapshot
}

public extension CruiseServing {
    func triggerCruiseRun(capsuleID: String, lane: String?) async throws -> CruiseStateSnapshot {
        try await triggerCruiseRun(capsuleID: capsuleID)
    }
}

/// Hot-reloadable control-plane routing policy endpoints (`/v1/routing/policy`).
public protocol RoutingPolicyServing: Sendable {
    func fetchRoutingPolicy() async throws -> RoutingPolicy
    func updateRoutingPolicy(_ policy: RoutingPolicy) async throws -> RoutingPolicy
}

/// Server-published desktop app releases. `latestAppRelease` answers `nil` when
/// the Observer has no release (HTTP 404); download streams the signed zip to
/// disk so it is not constrained by the 16 MiB JSON response bound.
public protocol AppUpdateServing: Sendable {
    func latestAppRelease() async throws -> AppReleaseInfo?
    func downloadLatestApp(to destinationURL: URL) async throws
}

public enum ObserverKeychain {
    private static let service = "com.pvxlabs.loop.observer"
    private static let cacheLock = NSLock()
    private static var memoryCache: [String: String] = [:]

    private static var fallbackFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Loop", isDirectory: true)
            .appendingPathComponent("observer-credentials.json", isDirectory: false)
    }

    private static func readFallbackStore() -> [String: String] {
        guard let url = fallbackFileURL,
              let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return dict
    }

    private static func writeFallbackStore(_ dict: [String: String]) throws {
        guard let url = fallbackFileURL else { throw MonitorError.credentialUnavailable }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(dict)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    public static func read(account: String = "p620-observer") throws -> String {
        cacheLock.lock()
        let cached = memoryCache[account]
        cacheLock.unlock()
        if let cached, !cached.isEmpty { return cached }

        var request = query(account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty {
            cacheLock.lock()
            memoryCache[account] = value
            cacheLock.unlock()
            return value
        }

        if let fallback = readFallbackStore()[account], !fallback.isEmpty {
            cacheLock.lock()
            memoryCache[account] = fallback
            cacheLock.unlock()
            return fallback
        }

        throw MonitorError.credentialUnavailable
    }
    static func contains(account: String = "p620-observer") -> Bool {
        cacheLock.lock()
        let hasCached = memoryCache[account]?.isEmpty == false
        cacheLock.unlock()
        if hasCached { return true }
        if readFallbackStore()[account]?.isEmpty == false { return true }
        var request = query(account: account)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnAttributes as String] = true
        request[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let status = SecItemCopyMatching(request as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
    public static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("bearer ") {
            value = String(value.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }
    public static func isValidFormat(_ raw: String) -> Bool {
        normalize(raw).range(of: "^[A-Za-z0-9_-]{32,256}$", options: .regularExpression) != nil
    }
    public static func replace(_ credential: String, account: String = "p620-observer") throws {
        let normalized = normalize(credential)
        guard normalized.range(of: "^[A-Za-z0-9_-]{32,256}$", options: .regularExpression) != nil
        else { throw MonitorError.credentialUnavailable }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(normalized.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let query = query(account: account)
        // Always delete + re-add so the Keychain item's ACL is owned cleanly by the current app.
        _ = SecItemDelete(query as CFDictionary)
        let added = query.merging(attributes) { _, new in new }
        let keychainOK = SecItemAdd(added as CFDictionary, nil) == errSecSuccess

        // Also persist to an owner-only (0600) app-support store so self-signed / ad-hoc rebuilds
        // never lock out Observer reads due to macOS legacy Keychain ACL mismatches.
        var fallbackOK = false
        var store = readFallbackStore()
        store[account] = normalized
        if (try? writeFallbackStore(store)) != nil {
            fallbackOK = true
        }

        guard keychainOK || fallbackOK else {
            throw MonitorError.credentialUnavailable
        }
        cacheLock.lock()
        memoryCache[account] = normalized
        cacheLock.unlock()
    }
    public static func revokeLocal(account: String = "p620-observer") throws {
        cacheLock.lock()
        memoryCache.removeValue(forKey: account)
        cacheLock.unlock()
        var store = readFallbackStore()
        if store.removeValue(forKey: account) != nil {
            try? writeFallbackStore(store)
        }
        let result = SecItemDelete(query(account: account) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound
        else { throw MonitorError.credentialUnavailable }
    }
}

// Reject redirects so Authorization is never forwarded to another endpoint.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Resolves a node's SSH / local management channel so `ObserverClient` can authenticate
/// and query `127.0.0.1:18788` (`loop-engine`) / `127.0.0.1:8766` (`loop-observer`) directly
/// using the host's existing SSH / login access—without manual 64-char token entry.
enum ObserverHostChannel {
    private static let hostKeyPrefix = "monitor.observerSSHHost.v1."

    static func savedSSHHost(for account: String) -> String {
        UserDefaults.standard.string(forKey: hostKeyPrefix + account)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func setSavedSSHHost(_ raw: String, for account: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = hostKeyPrefix + account
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
    }

    static func inferredSSHHost(for rawEndpoint: String, account: String) -> String {
        let saved = savedSSHHost(for: account)
        if !saved.isEmpty { return saved }
        let host = (URL(string: rawEndpoint)?.host ?? rawEndpoint)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !host.isEmpty else {
            return account == "p620-observer" ? "p620" : ""
        }
        let short = host.split(separator: ".").first.map(String.init) ?? host
        let localNames = [
            ProcessInfo.processInfo.hostName.lowercased(),
            (Host.current().localizedName ?? "").lowercased(),
        ]
        if host == "localhost" || host == "127.0.0.1" ||
            localNames.contains(where: { !$0.isEmpty && ($0 == short || $0.hasPrefix(short + ".")) }) {
            return "local"
        }
        if short.contains("p620") {
            let resolved = TmuxSessionAccess.resolvedSSHHost(for: "p620")
            return resolved.isEmpty ? "p620" : resolved
        }
        if short.contains("imac") {
            let resolved = TmuxSessionAccess.resolvedSSHHost(for: "imac")
            return resolved.isEmpty ? "imac" : resolved
        }
        let resolved = TmuxSessionAccess.resolvedSSHHost(for: short)
        return resolved.isEmpty ? host : resolved
    }

    static func target(for baseURL: URL, account: String) -> ExecutionTarget? {
        let alias = inferredSSHHost(for: baseURL.absoluteString, account: account)
        guard !alias.isEmpty else { return nil }
        let lower = alias.lowercased()
        if lower == "local" || lower == "localhost" || lower == "127.0.0.1" || lower == "本机" || lower == "此计算机" {
            return .local
        }
        return .ssh(alias: alias)
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func run(target: ExecutionTarget, script: String, stdinData: Data? = nil) async -> (status: Int32, stdout: String, stderr: String) {
        await Task.detached(priority: .userInitiated) {
            switch target {
            case .local:
                return DispatchClient.runProcess(
                    executable: "/bin/sh",
                    arguments: ["-lc", script],
                    stdinData: stdinData
                )
            case .ssh(let alias):
                return DispatchClient.runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: [
                        "-o", "BatchMode=yes",
                        "-o", "ConnectTimeout=6",
                        "-o", "ControlMaster=auto",
                        "-o", "ControlPath=~/.ssh/cm-loop-%C",
                        "-o", "ControlPersist=120",
                        "-o", "StrictHostKeyChecking=accept-new",
                        "-T", alias,
                        script,
                    ],
                    stdinData: stdinData
                )
            }
        }.value
    }

    /// Reads live engine/observer tokens and optional Tailscale MagicDNS hostname over the host channel.
    static func discoverHTTPSCandidates(baseURL: URL, account: String) async -> (urls: [URL], tokens: [String]) {
        guard let target = target(for: baseURL, account: account) else { return ([baseURL], []) }
        let script = #"""
        PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
        emit_tok() {
          t="$(printf '%s' "$1" | tr -d '[:space:]"'\''')"
          if [ "${#t}" -ge 32 ] && [ "${#t}" -le 256 ]; then
            printf 'TOKEN=%s\n' "$t"
          fi
        }
        if command -v loop-engine >/dev/null 2>&1; then
          emit_tok "$(loop-engine --print-token 2>/dev/null || true)"
        fi
        for f in "$HOME/.config/loop/engine-token" "$HOME/.config/clinx/engine-token"; do
          [ -r "$f" ] && emit_tok "$(cat "$f" 2>/dev/null || true)"
        done
        for envf in "$HOME/.config/loop-observer/observer.env" "$HOME/.config/loop/engine.env"; do
          if [ -r "$envf" ]; then
            while IFS='=' read -r k v; do
              case "$k" in *TOKEN*) emit_tok "$v" ;; esac
            done < "$envf"
          fi
        done
        if command -v tailscale >/dev/null 2>&1; then
          dns="$(tailscale status --json 2>/dev/null | sed -n 's/.*"DNSName":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
          dns="${dns%.}"
          [ -n "$dns" ] && printf 'TS_DNS=%s\n' "$dns"
        fi
        """#

        let out = await run(target: target, script: script)
        var tokens: [String] = []
        var tsDNS: String?
        for line in out.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("TOKEN=") {
                let raw = ObserverKeychain.normalize(String(trimmed.dropFirst("TOKEN=".count)))
                if ObserverKeychain.isValidFormat(raw), !tokens.contains(raw) {
                    tokens.append(raw)
                }
            } else if trimmed.hasPrefix("TS_DNS=") {
                let dns = String(trimmed.dropFirst("TS_DNS=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dns.isEmpty { tsDNS = dns }
            }
        }

        var urls: [URL] = []
        func addURL(_ u: URL?) {
            guard let u, ObserverEndpointPolicy.validates(u), !urls.contains(u) else { return }
            urls.append(u)
        }
        if let tsDNS {
            addURL(URL(string: "https://\(tsDNS):18789"))
            addURL(URL(string: "https://\(tsDNS)"))
        }
        if var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            let origPort = comps.port
            addURL(baseURL)
            if origPort != 18789 {
                comps.port = 18789
                addURL(comps.url)
            }
            if origPort != nil && origPort != 443 {
                comps.port = nil
                addURL(comps.url)
            }
        } else {
            addURL(baseURL)
        }
        return (urls, tokens)
    }

    /// Executes an Observer HTTP request directly on the host's loopback (`127.0.0.1:18788`
    /// unified engine, falling back to `127.0.0.1:8766` legacy observer) over SSH / local shell.
    static func requestViaLoopback(
        baseURL: URL,
        account: String,
        method: String,
        path: String,
        query: [URLQueryItem],
        body: Data?
    ) async throws -> Data {
        guard ["GET", "POST", "DELETE"].contains(method) else {
            throw MonitorError.invalidEndpoint
        }
        guard let target = target(for: baseURL, account: account) else {
            throw MonitorError.credentialUnavailable
        }

        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = 18788
        comps.path = "/" + path
        if !query.isEmpty { comps.queryItems = query }
        guard let engineURL = comps.url?.absoluteString else {
            throw MonitorError.invalidEndpoint
        }
        comps.port = 8766
        let observerURL = comps.url?.absoluteString ?? engineURL

        let quotedEngineURL = shellSingleQuote(engineURL)
        let quotedObserverURL = shellSingleQuote(observerURL)
        let bodyFlags = body != nil
            ? "-H 'Content-Type: application/json' --data-binary @-"
            : ""

        let maxTimeSeconds = path == "v1/cruise/run" ? 35 : 12
        let script = """
        PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
        tok=""
        if [ -r "$HOME/.config/loop/engine-token" ]; then
          tok="$(tr -d '[:space:]' < "$HOME/.config/loop/engine-token" 2>/dev/null || true)"
        elif [ -r "$HOME/.config/clinx/engine-token" ]; then
          tok="$(tr -d '[:space:]' < "$HOME/.config/clinx/engine-token" 2>/dev/null || true)"
        elif command -v loop-engine >/dev/null 2>&1; then
          tok="$(loop-engine --print-token 2>/dev/null | tr -d '[:space:]' || true)"
        fi
        if [ -n "$tok" ]; then
          curl -fsS --noproxy '*' --max-time \(maxTimeSeconds) -X \(method) -H "Authorization: Bearer $tok" -H "Accept: application/json" \(bodyFlags) \(quotedEngineURL) 2>/dev/null
          exit $?
        fi
        obs_tok=""
        if [ -r "$HOME/.config/loop-observer/observer.env" ]; then
          obs_tok="$(sed -n 's/^LOOP_OBSERVER_TOKEN=//p' "$HOME/.config/loop-observer/observer.env" 2>/dev/null | head -n 1 | tr -d '[:space:]"\\x27')"
        fi
        if [ -n "$obs_tok" ] && curl -fsS --noproxy '*' --max-time \(maxTimeSeconds) -X \(method) -H "Authorization: Bearer $obs_tok" -H "Accept: application/json" \(bodyFlags) \(quotedObserverURL) 2>/dev/null; then
          exit 0
        fi
        exit 22
        """

        let out = await run(target: target, script: script, stdinData: body)
        guard out.status == 0 else {
            throw MonitorError.server(503)
        }
        let data = Data(out.stdout.utf8)
        guard !data.isEmpty, data.count < 2 * 1024 * 1024 else {
            throw MonitorError.invalidResponse
        }
        return data
    }

    /// Streams a binary release archive from the host's loopback engine (`127.0.0.1:18788`)
    /// directly over SSH / local shell when HTTPS download is unavailable.
    static func downloadViaLoopback(
        baseURL: URL,
        account: String,
        path: String,
        to destinationURL: URL
    ) async throws {
        guard let target = target(for: baseURL, account: account) else {
            throw MonitorError.credentialUnavailable
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = 18788
        comps.path = "/" + path
        guard let engineURL = comps.url?.absoluteString else {
            throw MonitorError.invalidEndpoint
        }
        comps.port = 8766
        let observerURL = comps.url?.absoluteString ?? engineURL

        let quotedEngineURL = shellSingleQuote(engineURL)
        let quotedObserverURL = shellSingleQuote(observerURL)
        let script = """
        PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
        tok=""
        if [ -r "$HOME/.config/loop/engine-token" ]; then
          tok="$(tr -d '[:space:]' < "$HOME/.config/loop/engine-token" 2>/dev/null || true)"
        elif [ -r "$HOME/.config/clinx/engine-token" ]; then
          tok="$(tr -d '[:space:]' < "$HOME/.config/clinx/engine-token" 2>/dev/null || true)"
        elif command -v loop-engine >/dev/null 2>&1; then
          tok="$(loop-engine --print-token 2>/dev/null | tr -d '[:space:]' || true)"
        fi
        if [ -n "$tok" ]; then
          curl -fsS --noproxy '*' --max-time 600 -H "Authorization: Bearer $tok" -H "Accept: application/zip" \(quotedEngineURL) 2>/dev/null
          exit $?
        fi
        obs_tok=""
        if [ -r "$HOME/.config/loop-observer/observer.env" ]; then
          obs_tok="$(sed -n 's/^LOOP_OBSERVER_TOKEN=//p' "$HOME/.config/loop-observer/observer.env" 2>/dev/null | head -n 1 | tr -d '[:space:]"\\x27')"
        fi
        if [ -n "$obs_tok" ] && curl -fsS --noproxy '*' --max-time 600 -H "Authorization: Bearer $obs_tok" -H "Accept: application/zip" \(quotedObserverURL) 2>/dev/null; then
          exit 0
        fi
        exit 22
        """

        let out = await Task.detached(priority: .userInitiated) {
            switch target {
            case .local:
                return DispatchClient.runProcess(
                    executable: "/bin/sh",
                    arguments: ["-lc", script],
                    stdinData: nil,
                    captureRawStdout: true
                )
            case .ssh(let alias):
                return DispatchClient.runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: [
                        "-o", "BatchMode=yes",
                        "-o", "ConnectTimeout=8",
                        "-o", "ControlMaster=auto",
                        "-o", "ControlPath=~/.ssh/cm-loop-%C",
                        "-o", "ControlPersist=120",
                        "-o", "StrictHostKeyChecking=accept-new",
                        "-T", alias,
                        script,
                    ],
                    stdinData: nil,
                    captureRawStdout: true
                )
            }
        }.value

        guard out.status == 0, let rawData = out.rawStdout, rawData.count > 1024 else {
            throw MonitorError.server(503)
        }
        let manager = FileManager.default
        try manager.createDirectory(at: destinationURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        try rawData.write(to: destinationURL, options: .atomic)
    }
}

public actor ObserverClient: ObserverServing, ArchiveSyncServing, CapsuleServing, CruiseServing, RoutingPolicyServing,
                            ActivityServing, NetworkObservationServing, AppUpdateServing {
    private let baseURL: URL
    private let session: URLSession
    private let streamSession: URLSession
    private let credential: @Sendable () throws -> String
    private let credentialAccount: String?
    private let enableHostBridge: Bool
    private var activeBaseURL: URL
    private var bridgedToken: String?
    private var lastBootstrapAttempt: Date?

    public init(baseURL: URL, credentialAccount: String = "p620-observer") throws {
        try self.init(
            baseURL: baseURL,
            session: Self.makeSession(),
            streamSession: Self.makeStreamSession(),
            credentialAccount: credentialAccount,
            enableHostBridge: true,
            credential: { try ObserverKeychain.read(account: credentialAccount) }
        )
    }
    /// Direct local loopback client reading `~/.config/loop/engine-token` in-process
    /// without Keychain prompts or SSH/shell subprocess overhead.
    public static func localLoopback(port: Int = 18788, tokenPath: String? = nil) throws -> ObserverClient {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        guard let url = components.url else {
            throw MonitorError.invalidEndpoint
        }
        let resolvedPath = tokenPath ?? (NSHomeDirectory() as NSString)
            .appendingPathComponent(".config/loop/engine-token")
        return try ObserverClient(
            baseURL: url,
            session: Self.makeSession(),
            streamSession: Self.makeStreamSession(),
            credentialAccount: nil,
            enableHostBridge: false,
            credential: {
                guard let raw = try? String(contentsOfFile: resolvedPath, encoding: .utf8) else {
                    throw MonitorError.credentialUnavailable
                }
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { throw MonitorError.credentialUnavailable }
                return token
            }
        )
    }
    init(baseURL: URL, candidateCredential: String) throws {
        try self.init(
            baseURL: baseURL,
            session: Self.makeSession(),
            streamSession: Self.makeStreamSession(),
            credentialAccount: nil,
            enableHostBridge: false,
            credential: { candidateCredential }
        )
    }
    // Internal injection permits transport tests without a real endpoint or credential.
    init(baseURL: URL, session: URLSession, credential: @escaping @Sendable () throws -> String) throws {
        try self.init(
            baseURL: baseURL,
            session: session,
            streamSession: session,
            credentialAccount: nil,
            enableHostBridge: false,
            credential: credential
        )
    }
    private init(
        baseURL: URL,
        session: URLSession,
        streamSession: URLSession,
        credentialAccount: String?,
        enableHostBridge: Bool,
        credential: @escaping @Sendable () throws -> String
    ) throws {
        guard ObserverEndpointPolicy.validates(baseURL)
        else { throw MonitorError.invalidEndpoint }
        self.baseURL = baseURL
        self.activeBaseURL = baseURL
        self.session = session
        self.streamSession = streamSession
        self.credentialAccount = credentialAccount
        self.enableHostBridge = enableHostBridge
        self.credential = credential
    }
    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // The private Observer must use the Tailnet route, not a system web proxy.
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    /// App bundles are up to 100 MiB; the JSON session's 15 s resource cap is
    /// intentionally not applied to the streaming download.
    private static func makeStreamSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 35
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    private static func makeDownloadSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 15 * 60
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    private func get<T: Decodable & Sendable>(_ path: String,
                                              query: [URLQueryItem] = []) async throws -> T {
        try await send("GET", path, query: query)
    }
    private func directHTTPSData(
        targetBaseURL: URL,
        token: String,
        method: String,
        path: String,
        query: [URLQueryItem],
        body: Data?
    ) async throws -> Data {
        guard var components = URLComponents(url: targetBaseURL, resolvingAgainstBaseURL: false)
        else { throw MonitorError.invalidEndpoint }
        components.path = "/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw MonitorError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if targetBaseURL.scheme?.lowercased() == "http" {
            request.setValue("close", forHTTPHeaderField: "Connection")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Read in native chunks rather than byte-by-byte async iteration (which stalls on 400KB+ recent lists).
        let activeSession = (path == "v1/cruise/run") ? streamSession : session
        let (data, response) = try await activeSession.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw MonitorError.invalidResponse }
        guard response.statusCode == 200 else { throw MonitorError.server(response.statusCode) }
        guard response.mimeType == "application/json" else { throw MonitorError.invalidResponse }
        guard data.count < 2 * 1024 * 1024 else { throw MonitorError.invalidResponse }
        return data
    }
    private var preferLoopbackUnifiedEngine = false
    private var loopbackFallbackSince: Date?
    private var checkedUnifiedUpgrade = false
    private var hasSeenUnifiedEngine = false

    private func bootstrapHTTPSViaHostIfNeeded(force: Bool = false) async -> Bool {
        guard enableHostBridge, let account = credentialAccount else { return false }
        if !force, let last = lastBootstrapAttempt, Date().timeIntervalSince(last) < 30 {
            return false
        }
        lastBootstrapAttempt = Date()
        let discovered = await ObserverHostChannel.discoverHTTPSCandidates(baseURL: baseURL, account: account)
        guard !discovered.tokens.isEmpty else { return false }
        var legacyFallback: (URL, String)?
        for candidateURL in discovered.urls {
            for candidateToken in discovered.tokens {
                if let raw = try? await directHTTPSData(
                    targetBaseURL: candidateURL,
                    token: candidateToken,
                    method: "GET",
                    path: "v1/health",
                    query: [],
                    body: nil
                ),
                let health = try? Self.decodeJSON(ObserverHealth.self, from: raw),
                health.schemaVersion == "1",
                health.readOnly {
                    if health.authority == "UNIFIED_ENGINE" {
                        activeBaseURL = candidateURL
                        bridgedToken = candidateToken
                        preferLoopbackUnifiedEngine = false
                        loopbackFallbackSince = nil
                        hasSeenUnifiedEngine = true
                        try? ObserverKeychain.replace(candidateToken, account: account)
                        return true
                    } else if legacyFallback == nil {
                        legacyFallback = (candidateURL, candidateToken)
                    }
                }
            }
        }
        // If no HTTPS port serves UNIFIED_ENGINE, check whether 127.0.0.1:18788 on the host
        // is running UNIFIED_ENGINE before settling for an empty legacy :443 observer.
        if let rawLoopback = try? await ObserverHostChannel.requestViaLoopback(
            baseURL: baseURL,
            account: account,
            method: "GET",
            path: "v1/health",
            query: [],
            body: nil
        ),
        let loopbackHealth = try? Self.decodeJSON(ObserverHealth.self, from: rawLoopback),
        loopbackHealth.authority == "UNIFIED_ENGINE" {
            preferLoopbackUnifiedEngine = true
            loopbackFallbackSince = Date()
            hasSeenUnifiedEngine = true
            return false
        }
        // Never downgrade a known UNIFIED_ENGINE connection to an empty legacy :443 observer on transient hiccups.
        if !hasSeenUnifiedEngine, let (fallbackURL, fallbackToken) = legacyFallback {
            activeBaseURL = fallbackURL
            bridgedToken = fallbackToken
            try? ObserverKeychain.replace(fallbackToken, account: account)
            return true
        }
        return false
    }
    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw MonitorError.invalidResponse }
    }
    private func send<T: Decodable & Sendable>(_ method: String,
                                               _ path: String,
                                               query: [URLQueryItem] = [],
                                               body: Data? = nil) async throws -> T {
        if enableHostBridge, preferLoopbackUnifiedEngine, let account = credentialAccount {
            // Periodically self-heal back to direct Tailnet HTTPS so a transient network hiccup
            // never permanently pins `preferLoopbackUnifiedEngine = true` on SSH subprocesses.
            if let since = loopbackFallbackSince, Date().timeIntervalSince(since) >= 45 {
                if await bootstrapHTTPSViaHostIfNeeded(force: true), !preferLoopbackUnifiedEngine {
                    // Direct Tailnet HTTPS recovered; fall through to URLSession fast path.
                } else {
                    loopbackFallbackSince = Date()
                }
            }
            if preferLoopbackUnifiedEngine {
                let loopbackData = try await ObserverHostChannel.requestViaLoopback(
                    baseURL: activeBaseURL,
                    account: account,
                    method: method,
                    path: path,
                    query: query,
                    body: body
                )
                return try Self.decodeJSON(T.self, from: loopbackData)
            }
        }

        // 1. Fast path: direct Tailnet HTTPS with stored or auto-bridged token.
        var directError: Error?
        let currentToken: String?
        if let bridgedToken {
            currentToken = bridgedToken
        } else {
            do {
                currentToken = try credential()
            } catch {
                directError = error
                currentToken = nil
            }
        }

        if let token = currentToken {
            do {
                let data = try await directHTTPSData(
                    targetBaseURL: activeBaseURL,
                    token: token,
                    method: method,
                    path: path,
                    query: query,
                    body: body
                )
                return try Self.decodeJSON(T.self, from: data)
            } catch {
                directError = error
            }
        }

        guard enableHostBridge, let account = credentialAccount else {
            throw directError ?? MonitorError.credentialUnavailable
        }

        // Do not mask genuine 404/405/409 responses from a connected Observer with SSH fallback.
        if let monitorErr = directError as? MonitorError {
            switch monitorErr {
            case .server(404), .server(405), .server(409), .incompatibleSchema, .invalidEndpoint:
                throw monitorErr
            default:
                break
            }
        }

        // 2. Auto-discover live token & Tailscale HTTPS port (:18789 / :443) via SSH / local channel.
        let forceBootstrap = (directError as? MonitorError) == .server(401) || bridgedToken == nil
        if await bootstrapHTTPSViaHostIfNeeded(force: forceBootstrap), let refreshedToken = bridgedToken {
            if let data = try? await directHTTPSData(
                targetBaseURL: activeBaseURL,
                token: refreshedToken,
                method: method,
                path: path,
                query: query,
                body: body
            ) {
                return try Self.decodeJSON(T.self, from: data)
            }
        }

        // 3. Guaranteed fallback: query the host's loopback (127.0.0.1:18788 / 8766) directly over SSH / local shell.
        do {
            let loopbackData = try await ObserverHostChannel.requestViaLoopback(
                baseURL: activeBaseURL,
                account: account,
                method: method,
                path: path,
                query: query,
                body: body
            )
            return try Self.decodeJSON(T.self, from: loopbackData)
        } catch {
            throw directError ?? error
        }
    }
    public func health() async throws -> ObserverHealth {
        var value: ObserverHealth = try await get("v1/health")
        if value.authority == "UNIFIED_ENGINE" { hasSeenUnifiedEngine = true }
        if enableHostBridge, !checkedUnifiedUpgrade, value.authority != "UNIFIED_ENGINE" {
            checkedUnifiedUpgrade = true
            _ = await bootstrapHTTPSViaHostIfNeeded(force: true)
            if let upgraded: ObserverHealth = try? await get("v1/health"),
               upgraded.schemaVersion == "1", upgraded.readOnly {
                value = upgraded
                if value.authority == "UNIFIED_ENGINE" { hasSeenUnifiedEngine = true }
            }
        }
        guard value.schemaVersion == "1", value.readOnly else { throw MonitorError.incompatibleSchema }
        return value
    }
    public func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        guard (0...100000).contains(offset) else { throw MonitorError.invalidEndpoint }
        let value: TaskPage = try await get("v1/tasks", query: [
            URLQueryItem(name: "state", value: active ? "active" : "recent"),
            URLQueryItem(name: "offset", value: String(offset))])
        guard value.schemaVersion == "1", value.items.allSatisfy({
            $0.schemaVersion == "1" && $0.mutationBoundary.observerReadOnly &&
            $0.mutationBoundary.allowedActions.isEmpty
        }) else { throw MonitorError.incompatibleSchema }
        return value
    }
    private func checkedRef(_ ref: String) throws -> String {
        guard ref.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidEndpoint }
        return ref
    }
    public func task(_ ref: String) async throws -> ObservedTask {
        let value: ObservedTask = try await get("v1/tasks/" + checkedRef(ref))
        guard value.schemaVersion == "1", value.mutationBoundary.observerReadOnly,
              value.mutationBoundary.allowedActions.isEmpty else { throw MonitorError.incompatibleSchema }
        return value
    }
    public func events(_ ref: String, after: String? = nil) async throws -> EventPage {
        if let after, after.range(of: "^[a-f0-9]{16}\\.[0-9]{1,20}$", options: .regularExpression) == nil {
            throw MonitorError.invalidEndpoint
        }
        let value: EventPage = try await get("v1/tasks/" + checkedRef(ref) + "/events",
            query: after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
        guard value.schemaVersion == "1", value.taskRef == ref else { throw MonitorError.incompatibleSchema }
        return value
    }
    public static let activityPageLimit = 600
    private var compactActivityUnsupported = false
    private var activityStreamUnsupported = false

    private func markActivityStreamUnsupported() {
        activityStreamUnsupported = true
    }

    public func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        guard after == nil || before == nil else { throw MonitorError.invalidEndpoint }
        let checkedTaskRef = try checkedRef(ref)
        let checkedExecRef = try checkedRef(execution)
        var baseQuery = [
            URLQueryItem(name: "execution_ref", value: checkedExecRef),
            URLQueryItem(name: "limit", value: String(Self.activityPageLimit)),
        ]
        for (key, value) in [("after", after), ("before", before)] {
            if let value {
                guard !value.isEmpty, value.count <= 1024,
                      value.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
                else { throw MonitorError.invalidEndpoint }
                baseQuery.append(URLQueryItem(name: key, value: value))
            }
        }
        let path = "v1/tasks/" + checkedTaskRef + "/activity"
        let page: ActivityPage
        if !compactActivityUnsupported {
            do {
                page = try await get(path, query: baseQuery + [URLQueryItem(name: "compact", value: "1")])
            } catch MonitorError.server(400) {
                compactActivityUnsupported = true
                page = try await get(path, query: baseQuery)
            }
        } else {
            page = try await get(path, query: baseQuery)
        }
        guard page.schemaVersion == "1", page.taskRef == ref, page.executionRef == execution,
              page.source == "CODEX_NATIVE_HISTORY", ["AVAILABLE", "UNAVAILABLE"].contains(page.availability),
              page.items.count <= Self.activityPageLimit, page.items.allSatisfy({
                  ["feedback", "result", "user"].contains($0.kind) && $0.text.utf8.count <= 16384
              }) else { throw MonitorError.incompatibleSchema }
        return page
    }

    public func activityStream(_ ref: String, execution: String, after: String?) async -> AsyncThrowingStream<ActivityPage, Error>? {
        guard !preferLoopbackUnifiedEngine, !activityStreamUnsupported else { return nil }
        guard let checkedTaskRef = try? checkedRef(ref),
              let checkedExecRef = try? checkedRef(execution) else { return nil }
        var query = [
            URLQueryItem(name: "execution_ref", value: checkedExecRef),
            URLQueryItem(name: "limit", value: String(Self.activityPageLimit)),
        ]
        if !compactActivityUnsupported {
            query.append(URLQueryItem(name: "compact", value: "1"))
        }
        if let after {
            guard !after.isEmpty, after.count <= 1024,
                  after.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { return nil }
            query.append(URLQueryItem(name: "after", value: after))
        }
        guard let token = bridgedToken ?? (try? credential()), !token.isEmpty else { return nil }
        guard var components = URLComponents(url: activeBaseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/v1/tasks/" + checkedTaskRef + "/activity/stream"
        components.queryItems = query
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let session = self.streamSession
        let pageLimit = Self.activityPageLimit

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.finish(throwing: MonitorError.invalidResponse)
                        return
                    }
                    if httpResponse.statusCode == 404 || httpResponse.statusCode == 405 {
                        self.markActivityStreamUnsupported()
                        continuation.finish(throwing: MonitorError.server(httpResponse.statusCode))
                        return
                    }
                    guard httpResponse.statusCode == 200 else {
                        continuation.finish(throwing: MonitorError.server(httpResponse.statusCode))
                        return
                    }
                    guard httpResponse.mimeType == "text/event-stream" else {
                        continuation.finish(throwing: MonitorError.invalidResponse)
                        return
                    }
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
                                if let data = payload.data(using: .utf8),
                                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                   let status = obj["status"] as? Int {
                                    continuation.finish(throwing: MonitorError.server(status))
                                } else {
                                    continuation.finish(throwing: MonitorError.invalidResponse)
                                }
                                return
                            }
                            if eventName == "page", let data = payload.data(using: .utf8) {
                                let page = try Self.decodeJSON(ActivityPage.self, from: data)
                                guard page.schemaVersion == "1", page.taskRef == ref, page.executionRef == execution,
                                      page.source == "CODEX_NATIVE_HISTORY",
                                      ["AVAILABLE", "UNAVAILABLE"].contains(page.availability),
                                      page.items.count <= pageLimit, page.items.allSatisfy({
                                          ["feedback", "result", "user"].contains($0.kind) && $0.text.utf8.count <= 16384
                                      }) else {
                                    continuation.finish(throwing: MonitorError.incompatibleSchema)
                                    return
                                }
                                continuation.yield(page)
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled {
                        continuation.finish(throwing: error)
                    } else {
                        continuation.finish()
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Server-side archives

    public func archives() async throws -> ArchiveListPage {
        let page: ArchiveListPage = try await get("v1/archives")
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    public func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage {
        guard items.count <= 500 else { throw MonitorError.invalidEndpoint }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(ArchiveWriteRequest(items: items))
        let page: ArchiveListPage = try await send("POST", "v1/archives", body: body)
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    public func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage {
        let page: ArchiveListPage = try await send("DELETE", "v1/archives/" + checkedRef(taskRef))
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    // MARK: - Memory Capsules

    public func fetchCapsules() async throws -> [MemoryCapsule] {
        let page: CapsuleListPage = try await get("v1/capsules")
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page.items
    }

    public func upsertCapsule(_ capsule: MemoryCapsule) async throws -> [MemoryCapsule] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(capsule)
        let page: CapsuleListPage = try await send("POST", "v1/capsules", body: body)
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page.items
    }

    public func deleteCapsule(id: String) async throws -> [MemoryCapsule] {
        let checked = try checkedRef(id)
        let page: CapsuleListPage = try await send("DELETE", "v1/capsules/\(checked)")
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page.items
    }

    // MARK: - Proactive Cruise

    public func fetchCruise(capsuleID: String? = nil) async throws -> CruiseStateSnapshot {
        var query: [URLQueryItem] = []
        if let capsuleID {
            let trimmed = capsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.caseInsensitiveCompare("auto") != .orderedSame {
                query.append(URLQueryItem(name: "capsule_id", value: try checkedRef(trimmed)))
            }
        }
        let snap: CruiseStateSnapshot = try await get("v1/cruise", query: query)
        guard snap.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return snap
    }

    public func fetchRoutingPolicy() async throws -> RoutingPolicy {
        let policy: RoutingPolicy = try await get("v1/routing/policy")
        guard policy.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return policy
    }

    public func updateRoutingPolicy(_ policy: RoutingPolicy) async throws -> RoutingPolicy {
        let body = try JSONEncoder().encode(policy)
        let saved: RoutingPolicy = try await send("POST", "v1/routing/policy", body: body)
        guard saved.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return saved
    }

    public func updateCruiseConfig(_ config: CruiseConfig) async throws -> CruiseStateSnapshot {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(config)
        let snap: CruiseStateSnapshot = try await send("POST", "v1/cruise/config", body: body)
        guard snap.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return snap
    }

    public func triggerCruiseRun(capsuleID: String) async throws -> CruiseStateSnapshot {
        try await triggerCruiseRun(capsuleID: capsuleID, lane: nil)
    }

    public func triggerCruiseRun(capsuleID: String, lane: String?) async throws -> CruiseStateSnapshot {
        let trimmed = capsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let checked = try checkedRef(trimmed.isEmpty ? "auto" : trimmed)
        let cleanLane = lane?.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(CruiseRunRequest(
            capsuleId: checked,
            lane: (cleanLane?.isEmpty == false) ? cleanLane : nil
        ))
        let snap: CruiseStateSnapshot = try await send("POST", "v1/cruise/run", body: body)
        guard snap.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return snap
    }

    public func decideCruiseProposal(
        id: String,
        decision: String,
        reason: String? = nil
    ) async throws -> CruiseStateSnapshot {
        let checked = try checkedRef(id)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(CruiseDecideRequest(decision: decision, reason: reason))
        let snap: CruiseStateSnapshot = try await send("POST", "v1/cruise/proposals/\(checked)/decide", body: body)
        guard snap.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return snap
    }

    func observations(filters: ObservationFilters, cursor: String?) async throws -> ObservationPage {
        var query = filters.query
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let page: ObservationPage = try await get("v2/observations", query: query)
        guard page.schemaVersion == "loop-observation-v1" else { throw MonitorError.incompatibleSchema }
        return page
    }
    func observation(_ id: String, cursor: String?) async throws -> ObservationDetail {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationDetail = try await get("v2/observations/" + id,
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "loop-observation-v1", page.item.id == id
        else { throw MonitorError.incompatibleSchema }
        return page
    }
    func observationContext(_ id: String, cursor: String?) async throws -> ObservationContext {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationContext = try await get("v2/observations/" + id + "/context",
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "loop-observation-v1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    func observationActivity(_ id: String, cursor: String?) async throws -> ObservationActivityPage {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationActivityPage = try await get("v2/observations/" + id + "/activity",
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "loop-observation-v1", page.observationId == id
        else { throw MonitorError.incompatibleSchema }
        return page
    }

    // MARK: - App updates

    public func latestAppRelease() async throws -> AppReleaseInfo? {
        do {
            let value: AppReleaseInfo = try await get("v1/app/latest")
            guard value.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
            return value
        } catch MonitorError.server(404) {
            return nil
        }
    }

    private func directHTTPSDownload(
        targetBaseURL: URL,
        token: String,
        to destinationURL: URL
    ) async throws {
        guard var components = URLComponents(url: targetBaseURL, resolvingAgainstBaseURL: false)
        else { throw MonitorError.invalidEndpoint }
        components.path = "/v1/app/download"
        components.queryItems = nil
        guard let url = components.url else { throw MonitorError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/zip", forHTTPHeaderField: "Accept")
        let downloadSession = Self.makeDownloadSession()
        defer { downloadSession.finishTasksAndInvalidate() }
        let (temporary, response) = try await downloadSession.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw MonitorError.invalidResponse }
        guard http.statusCode == 200 else { throw MonitorError.server(http.statusCode) }
        if let mime = http.mimeType, mime != "application/zip" {
            throw MonitorError.invalidResponse
        }
        let manager = FileManager.default
        try manager.createDirectory(at: destinationURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        if manager.fileExists(atPath: destinationURL.path) {
            try manager.removeItem(at: destinationURL)
        }
        try manager.moveItem(at: temporary, to: destinationURL)
    }

    public func downloadLatestApp(to destinationURL: URL) async throws {
        if enableHostBridge, preferLoopbackUnifiedEngine, let account = credentialAccount {
            try await ObserverHostChannel.downloadViaLoopback(
                baseURL: activeBaseURL,
                account: account,
                path: "v1/app/download",
                to: destinationURL
            )
            return
        }

        var directError: Error?
        let currentToken: String?
        if let bridgedToken {
            currentToken = bridgedToken
        } else {
            do {
                currentToken = try credential()
            } catch {
                directError = error
                currentToken = nil
            }
        }

        if let token = currentToken {
            do {
                try await directHTTPSDownload(targetBaseURL: activeBaseURL, token: token, to: destinationURL)
                return
            } catch {
                directError = error
            }
        }

        guard enableHostBridge, let account = credentialAccount else {
            throw directError ?? MonitorError.credentialUnavailable
        }

        let forceBootstrap = (directError as? MonitorError) == .server(401) || bridgedToken == nil
        if await bootstrapHTTPSViaHostIfNeeded(force: forceBootstrap), let refreshedToken = bridgedToken {
            if (try? await directHTTPSDownload(targetBaseURL: activeBaseURL, token: refreshedToken, to: destinationURL)) != nil {
                return
            }
        }

        do {
            try await ObserverHostChannel.downloadViaLoopback(
                baseURL: activeBaseURL,
                account: account,
                path: "v1/app/download",
                to: destinationURL
            )
        } catch {
            throw directError ?? error
        }
    }

}

/// A manually configured read-only Observer host (for example `imac` alongside `p620`).
struct ManualObserverNode: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var endpoint: String

    var credentialAccount: String { "manual-node:\(id)" }
}

/// Aggregates multiple independent unified-engine Observers (for example P620 + iMac)
/// behind the existing single-observer protocols without altering the read-only contract.
actor MultiNodeObserver: ObserverServing, ArchiveSyncServing, CapsuleServing, CruiseServing, RoutingPolicyServing,
                         ActivityServing, NetworkObservationServing, AppUpdateServing {
    private let clients: [ObserverClient]
    private var taskOwners: [String: Int] = [:]
    private var cachedPages: [String: TaskPage] = [:]
    private var cachedArchives: [Int: [RemoteArchiveEntry]] = [:]
    /// Node that most recently answered `/v1/app/latest`; downloads prefer it.
    private var releaseOwner: Int?

    init(clients: [ObserverClient]) {
        self.clients = clients
    }

    func health() async throws -> ObserverHealth {
        var firstError: Error?
        var okHealth: ObserverHealth?
        for client in clients {
            do {
                let value = try await client.health()
                if value.status == "OK" { return value }
                okHealth = okHealth ?? value
            } catch {
                firstError = firstError ?? error
            }
        }
        if let okHealth { return okHealth }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        var merged: [(ObservedTask, Int)] = []
        var latestObservedAt = ""
        var anyHasMore = false
        var nextOffset: Int?
        var succeeded = 0
        var firstError: Error?

        await withTaskGroup(of: (Int, Result<TaskPage, Error>).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    do { return (index, .success(try await client.tasks(active: active, offset: offset))) }
                    catch { return (index, .failure(error)) }
                }
            }
            for await (index, outcome) in group {
                let cacheKey = "\(index):\(active):\(offset)"
                switch outcome {
                case .success(let page):
                    succeeded += 1
                    cachedPages[cacheKey] = page
                    if page.observedAt > latestObservedAt { latestObservedAt = page.observedAt }
                    if page.hasMore {
                        anyHasMore = true
                        nextOffset = nextOffset ?? page.nextOffset
                    }
                    for item in page.items {
                        merged.append((item, index))
                    }
                case .failure(let error):
                    firstError = firstError ?? error
                    if let cached = cachedPages[cacheKey] {
                        if cached.observedAt > latestObservedAt { latestObservedAt = cached.observedAt }
                        if cached.hasMore {
                            anyHasMore = true
                            nextOffset = nextOffset ?? cached.nextOffset
                        }
                        for item in cached.items {
                            merged.append((item, index))
                        }
                    }
                }
            }
        }

        if succeeded == 0 && merged.isEmpty { throw firstError ?? MonitorError.invalidResponse }

        // Deduplicate by taskRef when both the origin node (e.g. local air/imac)
        // and the P620 Hub replica return the same task. Prefer newer updatedAt,
        // and on ties prefer higher client index (local/peer live origin over Hub replica).
        var bestByRef: [String: (item: ObservedTask, owner: Int)] = [:]
        for (item, owner) in merged {
            if let existing = bestByRef[item.taskRef] {
                let lhsTs = existing.item.timestamps.updatedAt ?? existing.item.timestamps.lastProgressAt ?? ""
                let rhsTs = item.timestamps.updatedAt ?? item.timestamps.lastProgressAt ?? ""
                if rhsTs > lhsTs || (rhsTs == lhsTs && owner > existing.owner) {
                    bestByRef[item.taskRef] = (item, owner)
                }
            } else {
                bestByRef[item.taskRef] = (item, owner)
            }
        }
        for (ref, entry) in bestByRef {
            taskOwners[ref] = entry.owner
        }
        var deduped = bestByRef.values.map(\.item)
        deduped.sort { lhs, rhs in
            let l = lhs.timestamps.lastProgressAt ?? lhs.timestamps.updatedAt ?? ""
            let r = rhs.timestamps.lastProgressAt ?? rhs.timestamps.updatedAt ?? ""
            return l > r
        }
        return TaskPage(
            schemaVersion: "1",
            observedAt: latestObservedAt,
            items: deduped,
            nextOffset: nextOffset,
            hasMore: anyHasMore
        )
    }

    private func orderedClients(for ref: String) -> [(Int, ObserverClient)] {
        var order = Array(clients.indices)
        if let owner = taskOwners[ref], owner < clients.count {
            order.removeAll { $0 == owner }
            order.insert(owner, at: 0)
        }
        return order.map { ($0, clients[$0]) }
    }

    func task(_ ref: String) async throws -> ObservedTask {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.task(ref)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    func events(_ ref: String, after: String? = nil) async throws -> EventPage {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.events(ref, after: after)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.activity(ref, execution: execution, after: after, before: before)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    func activityStream(_ ref: String, execution: String, after: String?) async -> AsyncThrowingStream<ActivityPage, Error>? {
        guard let owner = taskOwners[ref], owner < clients.count else { return nil }
        return await clients[owner].activityStream(ref, execution: execution, after: after)
    }

    // MARK: - Server-side archives

    func archives() async throws -> ArchiveListPage {
        var merged: [RemoteArchiveEntry] = []
        var succeeded = 0
        var unsupported = 0
        var firstError: Error?
        await withTaskGroup(of: (Int, Result<ArchiveListPage, Error>).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    do { return (index, .success(try await client.archives())) }
                    catch { return (index, .failure(error)) }
                }
            }
            for await (index, outcome) in group {
                switch outcome {
                case .success(let page):
                    succeeded += 1
                    cachedArchives[index] = page.items
                    merged.append(contentsOf: page.items)
                case .failure(let error):
                    firstError = firstError ?? error
                    if case MonitorError.server(404) = error { unsupported += 1 }
                    if case MonitorError.server(405) = error { unsupported += 1 }
                    if let cached = cachedArchives[index] { merged.append(contentsOf: cached) }
                }
            }
        }
        if succeeded == 0 {
            // Every reachable node predates the archive routes.
            if unsupported == clients.count { throw MonitorError.server(404) }
            throw firstError ?? MonitorError.invalidResponse
        }
        var seen = Set<String>()
        let items = merged
            .filter { seen.insert($0.taskRef).inserted }
            .sorted { $0.archivedAt > $1.archivedAt }
        return ArchiveListPage(schemaVersion: "1", items: items)
    }

    func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage {
        guard !items.isEmpty else { return try await archives() }
        // Mirror archives across all reachable Observers (both origin node and P620 Hub)
        // so Loop macOS and iOS LoopRemote stay 100% synchronized.
        var wrote = false
        var firstError: Error?
        for client in clients {
            do {
                _ = try await client.archiveTasks(items)
                wrote = true
            } catch {
                firstError = firstError ?? error
            }
        }
        guard wrote else { throw firstError ?? MonitorError.invalidEndpoint }
        return try await archives()
    }

    func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage {
        var wrote = false
        var unsupported = 0
        var firstError: Error?
        for (_, client) in orderedClients(for: taskRef) {
            do {
                _ = try await client.unarchiveTask(taskRef)
                wrote = true
            } catch {
                firstError = firstError ?? error
                if case MonitorError.server(404) = error { unsupported += 1 }
                if case MonitorError.server(405) = error { unsupported += 1 }
            }
        }
        if !wrote {
            if unsupported == clients.count { throw MonitorError.server(404) }
            throw firstError ?? MonitorError.invalidEndpoint
        }
        return try await archives()
    }

    // MARK: - Memory Capsules

    func fetchCapsules() async throws -> [MemoryCapsule] {
        var byID: [String: MemoryCapsule] = [:]
        var succeeded = 0
        var firstError: Error?
        await withTaskGroup(of: Result<[MemoryCapsule], Error>.self) { group in
            for client in clients {
                group.addTask {
                    do { return .success(try await client.fetchCapsules()) }
                    catch { return .failure(error) }
                }
            }
            for await outcome in group {
                switch outcome {
                case .success(let items):
                    succeeded += 1
                    for item in items {
                        if let existing = byID[item.id] {
                            let useCount = max(existing.useCount, item.useCount)
                            let newer = item.updatedAt > existing.updatedAt ? item : existing
                            let mergedFacts = Self.mergeRepoFacts(primary: newer.repoFacts, secondary: (item.updatedAt > existing.updatedAt ? existing.repoFacts : item.repoFacts))
                            byID[item.id] = MemoryCapsule(
                                id: newer.id,
                                name: newer.name,
                                icon: newer.icon,
                                origin: newer.origin,
                                description: newer.description,
                                repos: newer.repos,
                                memoryProjects: newer.memoryProjects,
                                mcps: newer.mcps,
                                skillsAndRunbooks: newer.skillsAndRunbooks,
                                routingHint: newer.routingHint,
                                keywords: newer.keywords,
                                useCount: useCount,
                                updatedAt: newer.updatedAt,
                                preferenceSignals: newer.preferenceSignals,
                                repoFacts: mergedFacts
                            )
                        } else {
                            byID[item.id] = item
                        }
                    }
                case .failure(let error):
                    firstError = firstError ?? error
                }
            }
        }
        if succeeded == 0 {
            throw firstError ?? MonitorError.invalidResponse
        }
        let builtinOrder = ["strategy-dev": 0, "loop-dev": 1, "infra-ops": 2]
        return byID.values.sorted { a, b in
            let aBuiltin = a.origin == .builtin
            let bBuiltin = b.origin == .builtin
            if aBuiltin != bBuiltin { return aBuiltin }
            if aBuiltin, bBuiltin {
                let ra = builtinOrder[a.id] ?? 99
                let rb = builtinOrder[b.id] ?? 99
                if ra != rb { return ra < rb }
            }
            if a.useCount != b.useCount { return a.useCount > b.useCount }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
    }

    func upsertCapsule(_ capsule: MemoryCapsule) async throws -> [MemoryCapsule] {
        var firstError: Error?
        var fallbackItems: [MemoryCapsule]?
        for client in clients {
            do {
                let items = try await client.upsertCapsule(capsule)
                if fallbackItems == nil {
                    fallbackItems = items
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        guard let fallbackItems else {
            throw firstError ?? MonitorError.invalidEndpoint
        }
        return (try? await fetchCapsules()) ?? fallbackItems
    }

    func deleteCapsule(id: String) async throws -> [MemoryCapsule] {
        var firstError: Error?
        var fallbackItems: [MemoryCapsule]?
        for client in clients {
            do {
                let items = try await client.deleteCapsule(id: id)
                if fallbackItems == nil {
                    fallbackItems = items
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        guard let fallbackItems else {
            throw firstError ?? MonitorError.invalidEndpoint
        }
        return (try? await fetchCapsules()) ?? fallbackItems
    }

    private static func mergeRepoFacts(primary: [RepoFactsStatus], secondary: [RepoFactsStatus]) -> [RepoFactsStatus] {
        var byRepo: [String: RepoFactsStatus] = [:]
        for item in secondary {
            byRepo[item.repo.lowercased()] = item
        }
        for item in primary {
            let key = item.repo.lowercased()
            if let existing = byRepo[key] {
                byRepo[key] = (existing.exists && !item.exists) ? existing : item
            } else {
                byRepo[key] = item
            }
        }
        var ordered: [RepoFactsStatus] = []
        var seen = Set<String>()
        for item in primary + secondary {
            let key = item.repo.lowercased()
            if seen.insert(key).inserted, let chosen = byRepo[key] {
                ordered.append(chosen)
            }
        }
        return ordered
    }

    // MARK: - Proactive Cruise

    func fetchCruise(capsuleID: String? = nil) async throws -> CruiseStateSnapshot {
        var snapshots: [CruiseStateSnapshot] = []
        var firstError: Error?
        await withTaskGroup(of: Result<CruiseStateSnapshot, Error>.self) { group in
            for client in clients {
                group.addTask {
                    do { return .success(try await client.fetchCruise(capsuleID: capsuleID)) }
                    catch { return .failure(error) }
                }
            }
            for await outcome in group {
                switch outcome {
                case .success(let snap):
                    snapshots.append(snap)
                case .failure(let error):
                    firstError = firstError ?? error
                }
            }
        }
        guard let first = snapshots.first else {
            throw firstError ?? MonitorError.invalidResponse
        }
        var byID: [String: CruiseProposal] = [:]
        var runs: [String: CruiseRunStatus] = [:]
        for snap in snapshots {
            for prop in snap.proposals {
                if let existing = byID[prop.id] {
                    let lhsTs = prop.decidedAt ?? prop.createdAt
                    let rhsTs = existing.decidedAt ?? existing.createdAt
                    if lhsTs > rhsTs || (lhsTs == rhsTs && prop.readOnly && !existing.readOnly) {
                        byID[prop.id] = prop
                    }
                } else {
                    byID[prop.id] = prop
                }
            }
            for (k, run) in snap.lastRuns {
                if let existing = runs[k] {
                    if run.ranAt > existing.ranAt { runs[k] = run }
                } else {
                    runs[k] = run
                }
            }
        }
        let sorted = byID.values.sorted { $0.createdAt > $1.createdAt }
        return CruiseStateSnapshot(
            schemaVersion: "1",
            config: first.config,
            proposals: sorted,
            lastRuns: runs
        )
    }

    func fetchRoutingPolicy() async throws -> RoutingPolicy {
        var latest: RoutingPolicy?
        var firstError: Error?
        for client in clients {
            do {
                let p = try await client.fetchRoutingPolicy()
                if let current = latest {
                    if p.updatedAt > current.updatedAt { latest = p }
                } else {
                    latest = p
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        if let latest { return latest }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func updateRoutingPolicy(_ policy: RoutingPolicy) async throws -> RoutingPolicy {
        var latest: RoutingPolicy?
        var firstError: Error?
        for client in clients {
            do {
                let saved = try await client.updateRoutingPolicy(policy)
                latest = saved
            } catch {
                firstError = firstError ?? error
            }
        }
        if let latest { return latest }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func updateCruiseConfig(_ config: CruiseConfig) async throws -> CruiseStateSnapshot {
        var firstError: Error?
        var succeeded = false
        for client in clients {
            do {
                _ = try await client.updateCruiseConfig(config)
                succeeded = true
            } catch {
                firstError = firstError ?? error
            }
        }
        guard succeeded else {
            throw firstError ?? MonitorError.invalidEndpoint
        }
        return try await fetchCruise(capsuleID: nil)
    }

    func triggerCruiseRun(capsuleID: String) async throws -> CruiseStateSnapshot {
        try await triggerCruiseRun(capsuleID: capsuleID, lane: nil)
    }

    func triggerCruiseRun(capsuleID: String, lane: String?) async throws -> CruiseStateSnapshot {
        var firstError: Error?
        for client in clients {
            do {
                _ = try await client.triggerCruiseRun(capsuleID: capsuleID, lane: lane)
                return try await fetchCruise(capsuleID: nil)
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func decideCruiseProposal(
        id: String,
        decision: String,
        reason: String? = nil
    ) async throws -> CruiseStateSnapshot {
        var firstError: Error?
        for client in clients {
            do {
                _ = try await client.decideCruiseProposal(id: id, decision: decision, reason: reason)
                return try await fetchCruise(capsuleID: nil)
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func observations(filters: ObservationFilters, cursor: String?) async throws -> ObservationPage {
        var firstError: Error?
        for client in clients {
            do {
                return try await client.observations(filters: filters, cursor: cursor)
            } catch {
                firstError = firstError ?? error
            }
        }
        if !clients.isEmpty {
            return ObservationPage(
                schemaVersion: "loop-observation-v1",
                items: [],
                nextCursor: nil,
                hasMore: false,
                coverage: [:],
                retentionEvicted: 0,
                sources: []
            )
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func observation(_ id: String, cursor: String?) async throws -> ObservationDetail {
        var firstError: Error?
        for client in clients {
            do {
                return try await client.observation(id, cursor: cursor)
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func observationContext(_ id: String, cursor: String?) async throws -> ObservationContext {
        var firstError: Error?
        for client in clients {
            do {
                return try await client.observationContext(id, cursor: cursor)
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func observationActivity(_ id: String, cursor: String?) async throws -> ObservationActivityPage {
        var firstError: Error?
        for client in clients {
            do {
                return try await client.observationActivity(id, cursor: cursor)
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.incompatibleSchema
    }

    // MARK: - App updates

    func latestAppRelease() async throws -> AppReleaseInfo? {
        // Query all configured nodes concurrently and pick the highest build so
        // clients always track the freshest release across iMac and P620.
        var best: (index: Int, release: AppReleaseInfo)?
        await withTaskGroup(of: (Int, AppReleaseInfo?).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    (index, try? await client.latestAppRelease())
                }
            }
            for await (index, release) in group {
                guard let release else { continue }
                if let current = best {
                    if release.build > current.release.build {
                        best = (index, release)
                    }
                } else {
                    best = (index, release)
                }
            }
        }
        if let best {
            releaseOwner = best.index
            return best.release
        }
        return nil
    }

    func downloadLatestApp(to destinationURL: URL) async throws {
        var order = Array(clients.indices)
        if let owner = releaseOwner, owner < clients.count {
            order.removeAll { $0 == owner }
            order.insert(owner, at: 0)
        }
        var firstError: Error?
        for index in order {
            do {
                try await clients[index].downloadLatestApp(to: destinationURL)
                return
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }
}
