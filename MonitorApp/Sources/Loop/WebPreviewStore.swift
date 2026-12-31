import AppKit
import Combine
import Darwin
import Foundation
import WebKit

// MARK: - Weak WKScriptMessageHandler Proxy

private final class WeakInspectorMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Single-Resume Bounded Continuation Gate

/// Thread-safe one-shot gate that pairs a `CheckedContinuation` with a bounded timeout task,
/// guaranteeing at-most-once resume and zero continuation leaks even if WebKit never calls back.
final class OneShotContinuationGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var resolved = false

    var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }

    func install(
        _ continuation: CheckedContinuation<Value?, Never>,
        timeoutNanoseconds: UInt64
    ) -> Bool {
        lock.lock()
        if resolved {
            lock.unlock()
            return false
        }
        self.continuation = continuation
        let gate = self
        let timer = Task.detached {
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled else { return }
            gate.resolve(nil)
        }
        self.timeoutTask = timer
        lock.unlock()
        return true
    }

    @discardableResult
    func resolve(_ value: Value?) -> Bool {
        let (cont, timer): (CheckedContinuation<Value?, Never>?, Task<Void, Never>?) = {
            lock.lock()
            defer { lock.unlock() }
            guard !resolved else { return (nil, nil) }
            resolved = true
            let currentCont = continuation
            let currentTimer = timeoutTask
            continuation = nil
            timeoutTask = nil
            return (currentCont, currentTimer)
        }()
        timer?.cancel()
        cont?.resume(returning: value)
        return cont != nil
    }
}

// MARK: - Fast Non-Blocking Local Port Prober

enum WebLocalPortScanner {
    static let defaultCandidatePorts: [Int] = [3000, 3403, 4173, 5173, 5174, 8000, 8080, 8787]

    static func probeListeningPorts(
        candidates: [Int] = defaultCandidatePorts,
        timeoutMs: Int32 = 120
    ) async -> [Int] {
        let clampedTimeout = max(20, min(timeoutMs, 150))
        return await withTaskGroup(of: (Int, Bool).self) { group in
            for port in candidates where (1...65535).contains(port) {
                group.addTask {
                    let alive = isLocalTCPPortListening(port: UInt16(port), timeoutMs: clampedTimeout)
                    return (port, alive)
                }
            }
            var open: [Int] = []
            for await (port, alive) in group where alive {
                open.append(port)
            }
            return open.sorted()
        }
    }

    private static func isLocalTCPPortListening(port: UInt16, timeoutMs: Int32) -> Bool {
        if probeIPv4Loopback(port: port, timeoutMs: timeoutMs) {
            return true
        }
        return probeIPv6Loopback(port: port, timeoutMs: timeoutMs)
    }

    private static func probeIPv4Loopback(port: UInt16, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return false
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                Darwin.connect(fd, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }
        return waitSocketWritable(fd: fd, timeoutMs: timeoutMs)
    }

    private static func probeIPv6Loopback(port: UInt16, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return false
        }

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        _ = inet_pton(AF_INET6, "::1", &addr.sin6_addr)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                Darwin.connect(fd, ptr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }
        return waitSocketWritable(fd: fd, timeoutMs: timeoutMs)
    }

    private static func waitSocketWritable(fd: Int32, timeoutMs: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let polled = Darwin.poll(&pfd, 1, timeoutMs)
        guard polled > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else {
            return false
        }
        return soError == 0
    }
}

// MARK: - Per-Tab Reusable WKWebView Session Controller

@MainActor
private final class WebTabSessionController: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    var tabID: UUID
    let webView: WKWebView
    weak var store: WebPreviewStore?
    private var observations: [NSKeyValueObservation] = []
    private var lastCommittedOriginAndPath: String?

    init(tabID: UUID, store: WebPreviewStore) {
        self.tabID = tabID
        self.store = store

        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let contentController = WKUserContentController()
        contentController.addUserScript(WebInspectorScript.makeUserScript())
        config.userContentController = contentController

        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 720), configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        if #available(macOS 13.3, *) {
            view.isInspectable = true
        }
        self.webView = view

        super.init()

        contentController.add(
            WeakInspectorMessageProxy(target: self),
            contentWorld: WebInspectorScript.contentWorld,
            name: WebInspectorScript.messageHandlerName
        )
        view.navigationDelegate = self
        view.uiDelegate = self
        installObservers()
    }

    private func installObservers() {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                let newTitle = view.title ?? ""
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleTitleUpdate(tabID: self.tabID, title: newTitle)
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                let newURL = view.url
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleURLUpdate(tabID: self.tabID, url: newURL)
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                let loading = view.isLoading
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleLoadingUpdate(tabID: self.tabID, isLoading: loading)
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let progress = view.estimatedProgress
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleProgressUpdate(tabID: self.tabID, progress: progress)
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                let canBack = view.canGoBack
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleNavigationCapabilities(
                        tabID: self.tabID,
                        canGoBack: canBack,
                        canGoForward: self.webView.canGoForward
                    )
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                let canForward = view.canGoForward
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.store?.handleNavigationCapabilities(
                        tabID: self.tabID,
                        canGoBack: self.webView.canGoBack,
                        canGoForward: canForward
                    )
                }
            },
        ]
    }

    func teardown() {
        for obs in observations {
            obs.invalidate()
        }
        observations.removeAll()
        webView.stopLoading()
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(
            forName: WebInspectorScript.messageHandlerName,
            contentWorld: WebInspectorScript.contentWorld
        )
        ucc.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        store?.handleDidStartNavigation(tabID: tabID)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let key = Self.documentIdentity(for: webView.url)
        let originOrPathChanged: Bool = {
            guard let prev = lastCommittedOriginAndPath, let key else { return false }
            return prev != key
        }()
        store?.handleDocumentCommitted(tabID: tabID, originOrPathChanged: originOrPathChanged)
        lastCommittedOriginAndPath = key
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        store?.handleDidFinishNavigation(
            tabID: tabID,
            title: webView.title,
            url: webView.url,
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward
        )
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        store?.handleWebContentProcessDidTerminate(tabID: tabID)
    }

    private func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        store?.handleNavigationFailure(tabID: tabID, message: error.localizedDescription)
    }

    private static func documentIdentity(for url: URL?) -> String? {
        guard let url else { return nil }
        var comp = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comp?.fragment = nil
        return comp?.string ?? url.absoluteString
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            store?.newTab(urlString: url.absoluteString)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "网页提示"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "网页确认"
        alert.informativeText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    // MARK: WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == WebInspectorScript.messageHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }
        store?.handleInspectorMessage(tabID: tabID, type: type, payload: body)
    }
}

// MARK: - WebPreviewStore

@MainActor
final class WebPreviewStore: ObservableObject {
    private(set) static weak var current: WebPreviewStore?

    @Published private(set) var tabs: [WebBrowserTab]
    @Published var activeTabID: UUID
    @Published private(set) var isInspectMode: Bool = false
    @Published private(set) var pinsByTab: [UUID: [PinnedDOMElement]] = [:]
    @Published private(set) var boundTaskRefByTab: [UUID: String] = [:]
    static let visitHistoryStorageKey = "loop.webPreview.visitHistory.v1"

    @Published private(set) var titleRevision: UInt64 = 0
    @Published var attachConsoleErrors: Bool = false
    @Published private(set) var listeningLocalPorts: [Int] = []
    @Published private(set) var isProbingPorts: Bool = false
    @Published private(set) var visitHistory: [WebVisitHistoryItem] = []

    private let defaults: UserDefaults
    private let launchCutoffDate: Date
    private var appliedCommandIDs: Set<String> = []
    private var controllersByTab: [UUID: WebTabSessionController] = [:]
    private var boundPaneTabIDs: Set<UUID> = []

    init(defaults: UserDefaults = .standard, launchDate: Date = Date()) {
        self.defaults = defaults
        self.launchCutoffDate = launchDate.addingTimeInterval(-3)
        let first = WebBrowserTab()
        self.tabs = [first]
        self.activeTabID = first.id
        if let data = defaults.data(forKey: Self.visitHistoryStorageKey),
           let decoded = try? JSONDecoder().decode([WebVisitHistoryItem].self, from: data) {
            self.visitHistory = Array(
                decoded
                    .sorted { $0.lastVisitedAt > $1.lastVisitedAt }
                    .prefix(WebVisitHistoryItem.maxStoredItems)
            )
        }
        Self.current = self
    }

    // MARK: Derived Properties

    var activeTab: WebBrowserTab {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    var activePins: [PinnedDOMElement] {
        pinsByTab[activeTabID] ?? []
    }

    var activeConsoleErrors: [WebConsoleEntry] {
        activeTab.consoleErrors
    }

    var shouldAttachActiveConsoleErrors: Bool {
        attachConsoleErrors && !activeConsoleErrors.isEmpty
    }

    var hasActiveComposableContext: Bool {
        !activePins.isEmpty || shouldAttachActiveConsoleErrors
    }

    func tab(for id: UUID) -> WebBrowserTab {
        tabs.first(where: { $0.id == id }) ?? activeTab
    }

    func pins(for id: UUID) -> [PinnedDOMElement] {
        pinsByTab[id] ?? []
    }

    func consoleErrors(for id: UUID) -> [WebConsoleEntry] {
        tabs.first(where: { $0.id == id })?.consoleErrors ?? []
    }

    func shouldAttachConsoleErrors(for id: UUID) -> Bool {
        attachConsoleErrors && !consoleErrors(for: id).isEmpty
    }

    func hasComposableContext(for id: UUID) -> Bool {
        !pins(for: id).isEmpty || shouldAttachConsoleErrors(for: id)
    }

    func boundTaskRef(for id: UUID) -> String? {
        boundTaskRefByTab[id]
    }

    func bindTask(_ taskRef: String, to id: UUID) {
        boundTaskRefByTab[id] = taskRef
    }

    func unbindTask(for id: UUID) {
        boundTaskRefByTab.removeValue(forKey: id)
    }

    static func activeHandoffContextBlock() -> String? {
        guard let store = current else { return nil }
        return store.currentHandoffContextBlock()
    }

    func currentHandoffContextBlock() -> String? {
        let pins = activePins
        let errors = shouldAttachActiveConsoleErrors ? activeConsoleErrors : []
        guard !pins.isEmpty || !errors.isEmpty else { return nil }
        let tab = activeTab
        let url = tab.resolvedURL?.absoluteString ?? tab.urlString
        return WebPreviewPromptFormatter.formatContextBlock(
            pageURL: url,
            viewportPreset: tab.viewportPreset,
            pins: pins,
            consoleErrors: errors
        )
    }

    // MARK: Reusable WKWebView Access

    func webView(for tabID: UUID) -> WKWebView {
        if let existing = controllersByTab[tabID] {
            return existing.webView
        }
        let controller = WebTabSessionController(tabID: tabID, store: self)
        controllersByTab[tabID] = controller
        return controller.webView
    }

    // MARK: Tab Lifecycle

    @discardableResult
    func newTab(urlString: String? = nil) -> UUID {
        let tab = WebBrowserTab()
        tabs.append(tab)
        activeTabID = tab.id
        if let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            navigate(to: raw, in: tab.id)
        } else {
            syncInspectModeToActiveWebView()
            refreshListeningPorts()
        }
        return tab.id
    }

    func ensureTab(id: UUID) {
        if tabs.contains(where: { $0.id == id }) {
            boundPaneTabIDs.insert(id)
            return
        }
        if tabs.count == 1, !boundPaneTabIDs.contains(tabs[0].id) {
            let old = tabs[0]
            let replacement = WebBrowserTab(
                id: id,
                title: old.title,
                urlString: old.urlString,
                resolvedURL: old.resolvedURL,
                isLoading: old.isLoading,
                estimatedProgress: old.estimatedProgress,
                canGoBack: old.canGoBack,
                canGoForward: old.canGoForward,
                errorMessage: old.errorMessage,
                viewportPreset: old.viewportPreset,
                consoleErrors: old.consoleErrors
            )
            if let controller = controllersByTab.removeValue(forKey: old.id) {
                controller.tabID = id
                controllersByTab[id] = controller
            }
            if let pins = pinsByTab.removeValue(forKey: old.id) {
                pinsByTab[id] = pins
            }
            if let boundRef = boundTaskRefByTab.removeValue(forKey: old.id) {
                boundTaskRefByTab[id] = boundRef
            }
            tabs = [replacement]
            activeTabID = id
            boundPaneTabIDs.insert(id)
            titleRevision &+= 1
            return
        }
        tabs.append(WebBrowserTab(id: id))
        boundPaneTabIDs.insert(id)
        titleRevision &+= 1
    }

    func activateTab(id: UUID) {
        ensureTab(id: id)
        if activeTabID != id {
            selectTab(id)
        }
    }

    func reconcileOpenPaneTabs(keeping openPaneIDs: Set<UUID>) {
        if openPaneIDs.isEmpty {
            for (_, controller) in controllersByTab {
                controller.teardown()
            }
            controllersByTab.removeAll()
            pinsByTab.removeAll()
            boundTaskRefByTab.removeAll()
            boundPaneTabIDs.removeAll()
            let placeholder = WebBrowserTab()
            tabs = [placeholder]
            activeTabID = placeholder.id
            if isInspectMode {
                isInspectMode = false
            }
            titleRevision &+= 1
            return
        }

        if openPaneIDs.count == 1,
           let soleOpenID = openPaneIDs.first,
           tabs.count == 1,
           !boundPaneTabIDs.contains(tabs[0].id) {
            ensureTab(id: soleOpenID)
            return
        }

        let staleIDs = tabs.map(\.id).filter { !openPaneIDs.contains($0) }
        for staleID in staleIDs {
            if let controller = controllersByTab.removeValue(forKey: staleID) {
                controller.teardown()
            }
            pinsByTab.removeValue(forKey: staleID)
            boundTaskRefByTab.removeValue(forKey: staleID)
            boundPaneTabIDs.remove(staleID)
        }
        tabs.removeAll { !openPaneIDs.contains($0.id) }
        for openID in openPaneIDs where !tabs.contains(where: { $0.id == openID }) {
            tabs.append(WebBrowserTab(id: openID))
            boundPaneTabIDs.insert(openID)
        }
        if !tabs.contains(where: { $0.id == activeTabID }), let first = tabs.first {
            activeTabID = first.id
            syncInspectModeToActiveWebView()
        }
        titleRevision &+= 1
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }), activeTabID != id else { return }
        let previousID = activeTabID
        if isInspectMode, let prev = controllersByTab[previousID]?.webView {
            prev.evaluateJavaScript("window.__loopWebInspector && window.__loopWebInspector.setInspectEnabled(false);", completionHandler: nil)
        }
        activeTabID = id
        syncInspectModeToActiveWebView()
    }

    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let controller = controllersByTab.removeValue(forKey: id) {
            controller.teardown()
        }
        pinsByTab.removeValue(forKey: id)
        boundTaskRefByTab.removeValue(forKey: id)
        boundPaneTabIDs.remove(id)

        if tabs.count == 1 {
            let replacement = WebBrowserTab()
            tabs = [replacement]
            activeTabID = replacement.id
            isInspectMode = false
            titleRevision &+= 1
            return
        }

        tabs.remove(at: idx)
        if activeTabID == id {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabID = tabs[nextIdx].id
            syncInspectModeToActiveWebView()
        }
        titleRevision &+= 1
    }

    // MARK: Navigation & Viewport

    func navigate(to rawInput: String, in targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        if let targetTabID, !tabs.contains(where: { $0.id == targetTabID }) {
            ensureTab(id: targetTabID)
        }
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }

        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = WebURLNormalizer.normalizeOrSearch(trimmed) else {
            tabs[idx].urlString = trimmed
            tabs[idx].errorMessage = trimmed.isEmpty ? nil : "无法解析该网址或端口"
            return
        }

        let previousURL = tabs[idx].resolvedURL
        tabs[idx].urlString = normalized.absoluteString
        tabs[idx].resolvedURL = normalized
        tabs[idx].errorMessage = nil
        titleRevision &+= 1
        recordHistoryVisit(url: normalized, title: nil, bumpCount: true)

        if previousURL?.absoluteString != normalized.absoluteString {
            pinsByTab[tabID] = []
            clearActiveConsoleErrors(for: tabID)
        }

        let view = webView(for: tabID)
        if normalized.isFileURL {
            view.loadFileURL(normalized, allowingReadAccessTo: normalized.deletingLastPathComponent())
        } else {
            let request = URLRequest(url: normalized)
            view.load(request)
        }
    }

    // MARK: Persistent Browsing History

    var recentFiveHistory: [WebVisitHistoryItem] {
        Array(visitHistory.prefix(WebVisitHistoryItem.recentDisplayLimit))
    }

    func recentHistory(matching rawQuery: String = "", limit: Int = WebVisitHistoryItem.recentDisplayLimit) -> [WebVisitHistoryItem] {
        let clampedLimit = max(1, limit)
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            return Array(visitHistory.prefix(clampedLimit))
        }
        let filtered = visitHistory.filter { item in
            item.displayTitle.lowercased().contains(query) ||
            item.displaySubtitle.lowercased().contains(query) ||
            item.urlString.lowercased().contains(query)
        }
        return Array(filtered.prefix(clampedLimit))
    }

    func removeHistoryItem(id: String) {
        let beforeCount = visitHistory.count
        visitHistory.removeAll { $0.id == id }
        if visitHistory.count != beforeCount {
            persistVisitHistory()
        }
    }

    func clearHistory() {
        guard !visitHistory.isEmpty else { return }
        visitHistory.removeAll()
        persistVisitHistory()
    }

    func recordHistoryVisit(
        url: URL,
        title: String?,
        visitedAt: Date = Date(),
        bumpCount: Bool
    ) {
        guard let key = WebVisitHistoryItem.canonicalIdentity(for: url) else { return }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let existingIdx = visitHistory.firstIndex(where: { $0.canonicalKey == key }) {
            var item = visitHistory[existingIdx]
            item.urlString = url.absoluteString
            if !cleanTitle.isEmpty {
                item.title = cleanTitle
            }
            if bumpCount {
                item.visitCount += 1
                item.lastVisitedAt = visitedAt
                visitHistory.remove(at: existingIdx)
                visitHistory.insert(item, at: 0)
            } else {
                visitHistory[existingIdx] = item
            }
        } else {
            let item = WebVisitHistoryItem(
                canonicalKey: key,
                urlString: url.absoluteString,
                title: cleanTitle,
                lastVisitedAt: visitedAt,
                visitCount: 1
            )
            visitHistory.insert(item, at: 0)
        }
        if visitHistory.count > WebVisitHistoryItem.maxStoredItems {
            visitHistory = Array(visitHistory.prefix(WebVisitHistoryItem.maxStoredItems))
        }
        persistVisitHistory()
    }

    private func persistVisitHistory() {
        if let data = try? JSONEncoder().encode(visitHistory) {
            defaults.set(data, forKey: Self.visitHistoryStorageKey)
        }
    }

    // MARK: Agent-Driven Live Design Preview Commands (`loop-job preview`)

    func processRemotePreviewCommands(
        tasks: [ObservedTask],
        monitor: MonitorStore,
        workspace: WorkspaceStore
    ) {
        struct Candidate {
            let task: ObservedTask
            let cmd: WebPreviewCommand
            let issuedDate: Date
        }
        var pending: [Candidate] = []
        for task in tasks {
            guard let cmd = task.webPreviewCommand,
                  !cmd.commandId.isEmpty,
                  !appliedCommandIDs.contains(cmd.commandId) else {
                continue
            }
            let issuedDate = TimestampParser.date(from: cmd.issuedAt) ?? .distantPast
            if issuedDate < launchCutoffDate {
                appliedCommandIDs.insert(cmd.commandId)
                continue
            }
            pending.append(Candidate(task: task, cmd: cmd, issuedDate: issuedDate))
        }
        guard !pending.isEmpty else { return }
        pending.sort { $0.issuedDate < $1.issuedDate }

        for item in pending {
            appliedCommandIDs.insert(item.cmd.commandId)
            applyRemotePreviewCommand(item.cmd, from: item.task, monitor: monitor, workspace: workspace)
        }
    }

    private func applyRemotePreviewCommand(
        _ cmd: WebPreviewCommand,
        from task: ObservedTask,
        monitor: MonitorStore,
        workspace: WorkspaceStore
    ) {
        let targetPaneID = resolveTargetPreviewPane(for: cmd, task: task, monitor: monitor, workspace: workspace)
        activateTab(id: targetPaneID)
        bindTask(task.taskRef, to: targetPaneID)

        if let rawVP = cmd.viewport?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawVP.isEmpty {
            switch rawVP {
            case "responsive", "desktop":
                setViewportPreset(.responsive, for: targetPaneID)
            case "tablet", "768":
                setViewportPreset(.tablet, for: targetPaneID)
            case "mobile", "390":
                setViewportPreset(.mobile, for: targetPaneID)
            default:
                break
            }
        }

        switch cmd.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "open":
            if let url = cmd.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                navigate(to: url, in: targetPaneID)
            }
        case "reload", "refresh":
            reloadOrStop(in: targetPaneID)
        case "viewport":
            break
        default:
            break
        }
    }

    private func resolveTargetPreviewPane(
        for cmd: WebPreviewCommand,
        task: ObservedTask,
        monitor: MonitorStore,
        workspace: WorkspaceStore
    ) -> UUID {
        let openPaneIDs = workspace.openWebPreviewPaneIDs

        // 1. Explicit `--pane <uuid>` matching an open preview pane
        if let rawPane = cmd.paneId?.trimmingCharacters(in: .whitespacesAndNewlines),
           let explicitUUID = UUID(uuidString: rawPane),
           openPaneIDs.contains(explicitUUID) {
            return explicitUUID
        }

        // 2. Preview pane bound to the exact taskRef, parentTaskId, or same conversation thread
        let taskThreadID = monitor.threadIdentity(for: task)
        for (paneID, boundRef) in boundTaskRefByTab where openPaneIDs.contains(paneID) {
            if boundRef == task.taskRef || boundRef == task.parentTaskId {
                return paneID
            }
            if let boundTask = monitor.allTasks.first(where: { $0.taskRef == boundRef }),
               monitor.threadIdentity(for: boundTask) == taskThreadID {
                return paneID
            }
        }

        // 3. Preview pane currently visible in the active workspace tab
        if workspace.activeTab.left.target.isWebPreview {
            return workspace.activeTab.left.id
        }
        if let right = workspace.activeTab.right, right.target.isWebPreview {
            return right.id
        }

        // 4. Any open preview pane across background tabs
        if let existingOpen = openPaneIDs.first {
            return existingOpen
        }

        // 5. No preview pane open yet — open a right-side Design Preview split automatically
        workspace.openWebPreview(placement: .rightSplit)
        if let right = workspace.activeTab.right, right.target.isWebPreview {
            return right.id
        }
        if workspace.activeTab.left.target.isWebPreview {
            return workspace.activeTab.left.id
        }
        return workspace.openDesignPreviewTab()
    }

    func goBack(in targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let view = controllersByTab[tabID]?.webView, view.canGoBack else { return }
        view.goBack()
    }

    func goForward(in targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let view = controllersByTab[tabID]?.webView, view.canGoForward else { return }
        view.goForward()
    }

    func reloadOrStop(in targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        let current = tab(for: tabID)
        if let controller = controllersByTab[current.id] {
            if current.isLoading {
                controller.webView.stopLoading()
            } else if controller.webView.url != nil {
                controller.webView.reload()
            } else if let resolved = current.resolvedURL {
                navigate(to: resolved.absoluteString, in: current.id)
            }
        } else if let resolved = current.resolvedURL {
            navigate(to: resolved.absoluteString, in: current.id)
        }
    }

    func setViewportPreset(_ preset: WebViewportPreset, for targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].viewportPreset = preset
    }

    func openInExternalBrowser(in targetTabID: UUID? = nil) {
        let current = tab(for: targetTabID ?? activeTabID)
        guard let url = current.resolvedURL ?? WebURLNormalizer.normalize(current.urlString) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: Element Inspect & Pin Management

    func toggleInspectMode(in targetTabID: UUID? = nil) {
        if let targetTabID {
            activateTab(id: targetTabID)
        }
        setInspectMode(!isInspectMode, in: targetTabID)
    }

    func setInspectMode(_ enabled: Bool, in targetTabID: UUID? = nil) {
        if let targetTabID, enabled {
            activateTab(id: targetTabID)
        }
        let target = tab(for: targetTabID ?? activeTabID)
        guard target.resolvedURL != nil || !enabled else { return }
        if isInspectMode != enabled {
            isInspectMode = enabled
        }
        syncInspectModeToActiveWebView()
    }

    private func syncInspectModeToActiveWebView() {
        guard let view = controllersByTab[activeTabID]?.webView else { return }
        let flag = isInspectMode ? "true" : "false"
        view.evaluateJavaScript(
            "window.__loopWebInspector && window.__loopWebInspector.setInspectEnabled(\(flag));",
            completionHandler: nil
        )
        if isInspectMode {
            view.window?.makeFirstResponder(view)
        }
    }

    func removePin(id: UUID, in targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let currentPins = pinsByTab[tabID], !currentPins.isEmpty else { return }
        let updated = PinnedDOMElement.removing(id: id, from: currentPins)
        pinsByTab[tabID] = updated
        if let view = controllersByTab[tabID]?.webView {
            let escapedID = id.uuidString.lowercased().replacingOccurrences(of: "'", with: "")
            view.evaluateJavaScript(
                "window.__loopWebInspector && window.__loopWebInspector.removePin('\(escapedID)');",
                completionHandler: nil
            )
        }
    }

    func clearActivePins() {
        clearPins(for: activeTabID)
    }

    func clearPins(for tabID: UUID) {
        pinsByTab[tabID] = []
        if let view = controllersByTab[tabID]?.webView {
            view.evaluateJavaScript(
                "window.__loopWebInspector && window.__loopWebInspector.clearPins();",
                completionHandler: nil
            )
        }
    }

    func consumeSubmittedContext(
        for tabID: UUID,
        consumedPinIDs: Set<UUID>,
        consumedConsoleErrorIDs: Set<UUID> = []
    ) {
        let currentPins = pinsByTab[tabID] ?? []
        let remainingPins: [PinnedDOMElement]
        if !consumedPinIDs.isEmpty {
            remainingPins = PinnedDOMElement.reindex(
                currentPins.filter { !consumedPinIDs.contains($0.id) }
            )
            pinsByTab[tabID] = remainingPins
            if let view = controllersByTab[tabID]?.webView,
               let jsonData = try? JSONSerialization.data(withJSONObject: consumedPinIDs.map { $0.uuidString.lowercased() }),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                view.evaluateJavaScript(
                    "window.__loopWebInspector && window.__loopWebInspector.removePins(\(jsonString));",
                    in: nil,
                    in: WebInspectorScript.contentWorld,
                    completionHandler: nil
                )
            }
        } else {
            remainingPins = currentPins
        }

        if !consumedConsoleErrorIDs.isEmpty,
           let idx = tabs.firstIndex(where: { $0.id == tabID }) {
            tabs[idx].consoleErrors.removeAll { consumedConsoleErrorIDs.contains($0.id) }
            if tabs[idx].consoleErrors.isEmpty && tabID == activeTabID {
                attachConsoleErrors = false
            }
        }

        if remainingPins.isEmpty && tabID == activeTabID && isInspectMode {
            setInspectMode(false)
        }
    }

    func restorePins(_ pins: [PinnedDOMElement], for tabID: UUID) {
        let reindexed = PinnedDOMElement.reindex(pins)
        pinsByTab[tabID] = reindexed
        guard let view = controllersByTab[tabID]?.webView else { return }
        let payload: [[String: Any]] = reindexed.map { pin in
            var dict: [String: Any] = [
                "id": pin.id.uuidString.lowercased(),
                "index": pin.index,
                "pageURL": pin.pageURL,
                "selector": pin.selector,
                "tagName": pin.tagName,
                "classList": pin.classList,
                "textSnippet": pin.textSnippet,
                "htmlSnippet": pin.htmlSnippet,
                "boundingRect": [
                    "x": pin.boundingRect.x,
                    "y": pin.boundingRect.y,
                    "width": pin.boundingRect.width,
                    "height": pin.boundingRect.height,
                ],
                "computedStyles": pin.computedStyles,
                "comment": pin.comment,
            ]
            if let elementID = pin.elementID { dict["elementID"] = elementID }
            if let role = pin.role { dict["role"] = role }
            if let sourceLocation = pin.sourceLocation { dict["sourceLocation"] = sourceLocation }
            return dict
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            view.evaluateJavaScript(
                "window.__loopWebInspector && window.__loopWebInspector.restorePins(\(jsonString));",
                completionHandler: nil
            )
        }
    }

    func clearActiveConsoleErrors(for targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        if !tabs[idx].consoleErrors.isEmpty {
            tabs[idx].consoleErrors.removeAll()
        }
        if tabID == activeTabID && attachConsoleErrors {
            attachConsoleErrors = false
        }
    }

    // MARK: Annotated Snapshot Capture

    static let snapshotPrepareTimeoutNanoseconds: UInt64 = 1_500_000_000
    static let snapshotCaptureTimeoutNanoseconds: UInt64 = 1_500_000_000
    static let snapshotRestoreTimeoutNanoseconds: UInt64 = 500_000_000

    func captureAnnotatedSnapshot() async -> URL? {
        await captureAnnotatedSnapshot(for: activeTabID)
    }

    func captureAnnotatedSnapshot(for tabID: UUID) async -> URL? {
        guard let controller = controllersByTab[tabID],
              tabs.first(where: { $0.id == tabID })?.resolvedURL != nil else {
            return nil
        }
        let view = controller.webView

        let prepared = await Self.evaluateJavaScriptBounded(
            "window.__loopWebInspector && window.__loopWebInspector.prepareForSnapshot(true);",
            in: view,
            timeoutNanoseconds: Self.snapshotPrepareTimeoutNanoseconds
        )
        guard prepared else {
            _ = await Self.evaluateJavaScriptBounded(
                "window.__loopWebInspector && window.__loopWebInspector.prepareForSnapshot(false);",
                in: view,
                timeoutNanoseconds: Self.snapshotRestoreTimeoutNanoseconds
            )
            return nil
        }

        // Wait one compositor paint interval (34ms) so hover/editor overlays vanish cleanly.
        try? await Task.sleep(nanoseconds: 34_000_000)

        let snapshotConfig = WKSnapshotConfiguration()
        if view.bounds.width > 1, view.bounds.height > 1 {
            snapshotConfig.rect = view.bounds
        }

        let pngData = await Self.takeSnapshotPNGBounded(
            in: view,
            configuration: snapshotConfig,
            timeoutNanoseconds: Self.snapshotCaptureTimeoutNanoseconds
        )

        let restored = await Self.evaluateJavaScriptBounded(
            "window.__loopWebInspector && window.__loopWebInspector.prepareForSnapshot(false);",
            in: view,
            timeoutNanoseconds: Self.snapshotRestoreTimeoutNanoseconds
        )

        guard let pngData, restored else {
            return nil
        }

        let filename = "loop-web-preview-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.lowercased().prefix(6)).png"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try pngData.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    @MainActor
    private static func evaluateJavaScriptBounded(
        _ script: String,
        in webView: WKWebView,
        contentWorld: WKContentWorld = WebInspectorScript.contentWorld,
        timeoutNanoseconds: UInt64
    ) async -> Bool {
        let gate = OneShotContinuationGate<Bool>()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
                guard gate.install(continuation, timeoutNanoseconds: timeoutNanoseconds) else {
                    continuation.resume(returning: nil)
                    return
                }
                webView.evaluateJavaScript(script, in: nil, in: contentWorld) { result in
                    switch result {
                    case .success:
                        gate.resolve(true)
                    case .failure:
                        gate.resolve(false)
                    }
                }
            }
        } onCancel: {
            gate.resolve(nil)
        }
        return outcome == true
    }

    @MainActor
    private static func takeSnapshotPNGBounded(
        in webView: WKWebView,
        configuration: WKSnapshotConfiguration,
        timeoutNanoseconds: UInt64
    ) async -> Data? {
        let gate = OneShotContinuationGate<Data>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                guard gate.install(continuation, timeoutNanoseconds: timeoutNanoseconds) else {
                    continuation.resume(returning: nil)
                    return
                }
                webView.takeSnapshot(with: configuration) { image, error in
                    guard !gate.isResolved else { return }
                    guard error == nil,
                          let image,
                          let tiffData = image.tiffRepresentation,
                          let bitmap = NSBitmapImageRep(data: tiffData),
                          let pngData = bitmap.representation(using: .png, properties: [:]) else {
                        gate.resolve(nil)
                        return
                    }
                    gate.resolve(pngData)
                }
            }
        } onCancel: {
            gate.resolve(nil)
        }
    }

    // MARK: Local Dev Port Sniffer

    func refreshListeningPorts() {
        guard !isProbingPorts else { return }
        isProbingPorts = true
        Task {
            let openPorts = await WebLocalPortScanner.probeListeningPorts()
            self.listeningLocalPorts = openPorts
            self.isProbingPorts = false
        }
    }

    // MARK: Internal Callbacks from WebTabSessionController

    fileprivate func handleTitleUpdate(tabID: UUID, title: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        if tabs[idx].title != title {
            tabs[idx].title = title
            titleRevision &+= 1
        }
        if let resolved = tabs[idx].resolvedURL, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recordHistoryVisit(url: resolved, title: title, bumpCount: false)
        }
    }

    func recordConsoleError(_ entry: WebConsoleEntry, for targetTabID: UUID? = nil) {
        let tabID = targetTabID ?? activeTabID
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].appendConsoleError(entry)
    }

    func handleURLUpdate(tabID: UUID, url: URL?) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), let url else { return }
        tabs[idx].resolvedURL = url
        tabs[idx].urlString = url.absoluteString
        titleRevision &+= 1
        recordHistoryVisit(url: url, title: tabs[idx].title, bumpCount: false)
    }

    fileprivate func handleLoadingUpdate(tabID: UUID, isLoading: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].isLoading = isLoading
    }

    fileprivate func handleProgressUpdate(tabID: UUID, progress: Double) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].estimatedProgress = progress
    }

    fileprivate func handleNavigationCapabilities(tabID: UUID, canGoBack: Bool, canGoForward: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].canGoBack = canGoBack
        tabs[idx].canGoForward = canGoForward
    }

    fileprivate func handleDidStartNavigation(tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].errorMessage = nil
    }

    func handleDocumentCommitted(tabID: UUID, originOrPathChanged: Bool) {
        clearActiveConsoleErrors(for: tabID)
        if originOrPathChanged, !(pinsByTab[tabID]?.isEmpty ?? true) {
            pinsByTab[tabID] = []
        }
    }

    fileprivate func handleDidFinishNavigation(
        tabID: UUID,
        title: String?,
        url: URL?,
        canGoBack: Bool,
        canGoForward: Bool
    ) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        if let title { tabs[idx].title = title }
        if let url {
            tabs[idx].resolvedURL = url
            tabs[idx].urlString = url.absoluteString
        }
        if let finalURL = url ?? tabs[idx].resolvedURL {
            recordHistoryVisit(url: finalURL, title: tabs[idx].title, bumpCount: false)
        }
        tabs[idx].canGoBack = canGoBack
        tabs[idx].canGoForward = canGoForward
        tabs[idx].isLoading = false
        titleRevision &+= 1
        if tabID == activeTabID && isInspectMode {
            syncInspectModeToActiveWebView()
        }
    }

    fileprivate func handleNavigationFailure(tabID: UUID, message: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[idx].isLoading = false
        tabs[idx].errorMessage = message
    }

    fileprivate func handleWebContentProcessDidTerminate(tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        pinsByTab[tabID] = []
        clearActiveConsoleErrors(for: tabID)
        tabs[idx].isLoading = false
        if let view = controllersByTab[tabID]?.webView, view.url != nil {
            view.reload()
        } else if let resolved = tabs[idx].resolvedURL {
            navigate(to: resolved.absoluteString, in: tabID)
        }
    }

    fileprivate func handleInspectorMessage(tabID: UUID, type: String, payload: [String: Any]) {
        switch type {
        case "pinsUpdated":
            guard let rawPins = payload["pins"] as? [[String: Any]] else { return }
            let fallbackURL = (payload["pageURL"] as? String)
                ?? tabs.first(where: { $0.id == tabID })?.resolvedURL?.absoluteString
                ?? ""
            let parsed = Self.decodePinnedElements(rawPins, tabID: tabID, fallbackPageURL: fallbackURL)
            pinsByTab[tabID] = PinnedDOMElement.reindex(parsed)

        case "inspectExited":
            if tabID == activeTabID {
                isInspectMode = false
            }

        case "consoleError":
            guard let message = payload["message"] as? String else {
                return
            }
            let level = (payload["level"] as? String) ?? "error"
            let source = payload["source"] as? String
            recordConsoleError(
                WebConsoleEntry(level: level, message: message, source: source),
                for: tabID
            )

        default:
            break
        }
    }

    static func decodePinnedElements(
        _ rawPins: [[String: Any]],
        tabID: UUID,
        fallbackPageURL: String
    ) -> [PinnedDOMElement] {
        var decoded: [PinnedDOMElement] = []
        decoded.reserveCapacity(rawPins.count)

        for (offset, item) in rawPins.enumerated() {
            let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            let pageURL = (item["pageURL"] as? String) ?? fallbackPageURL
            let selector = (item["selector"] as? String) ?? "body"
            let tagName = (item["tagName"] as? String) ?? "div"
            let elementID = item["elementID"] as? String
            let classList = (item["classList"] as? [String]) ?? []
            let role = item["role"] as? String
            let textSnippet = (item["textSnippet"] as? String) ?? ""
            let htmlSnippet = (item["htmlSnippet"] as? String) ?? ""
            let sourceLocation = item["sourceLocation"] as? String
            let comment = (item["comment"] as? String) ?? ""

            var rect = WebElementRect(x: 0, y: 0, width: 0, height: 0)
            if let r = item["boundingRect"] as? [String: Any] {
                rect = WebElementRect(
                    x: Self.doubleValue(r["x"]),
                    y: Self.doubleValue(r["y"]),
                    width: Self.doubleValue(r["width"]),
                    height: Self.doubleValue(r["height"])
                )
            }

            var styles: [String: String] = [:]
            if let rawStyles = item["computedStyles"] as? [String: Any] {
                for (k, v) in rawStyles {
                    if let str = v as? String, !str.isEmpty {
                        styles[k] = str
                    }
                }
            }

            decoded.append(
                PinnedDOMElement(
                    id: id,
                    index: offset + 1,
                    tabID: tabID,
                    pageURL: pageURL,
                    selector: selector,
                    tagName: tagName,
                    elementID: elementID,
                    classList: classList,
                    role: role,
                    textSnippet: textSnippet,
                    htmlSnippet: htmlSnippet,
                    sourceLocation: sourceLocation,
                    boundingRect: rect,
                    computedStyles: styles,
                    comment: comment
                )
            )
        }
        return decoded
    }

    private static func doubleValue(_ any: Any?) -> Double {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let i = any as? Int { return Double(i) }
        return 0
    }
}
