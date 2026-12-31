import CoreGraphics
import Foundation

// MARK: - Viewport Presets & Console Entries

enum WebViewportPreset: String, CaseIterable, Identifiable, Equatable, Hashable, Codable, Sendable {
    case responsive
    case tablet
    case mobile

    var id: String { rawValue }

    var fixedWidth: CGFloat? {
        switch self {
        case .responsive: return nil
        case .tablet: return 768
        case .mobile: return 390
        }
    }

    var title: String {
        switch self {
        case .responsive: return "自适应桌面"
        case .tablet: return "平板 · 768pt"
        case .mobile: return "手机 · 390pt"
        }
    }

    var shortLabel: String {
        switch self {
        case .responsive: return "桌面"
        case .tablet: return "768"
        case .mobile: return "390"
        }
    }

    var promptLabel: String {
        switch self {
        case .responsive: return "Desktop (Responsive)"
        case .tablet: return "Tablet (768pt)"
        case .mobile: return "Mobile (390pt)"
        }
    }

    var symbolName: String {
        switch self {
        case .responsive: return "display"
        case .tablet: return "ipad"
        case .mobile: return "iphone"
        }
    }

    var next: WebViewportPreset {
        switch self {
        case .responsive: return .tablet
        case .tablet: return .mobile
        case .mobile: return .responsive
        }
    }
}

struct WebConsoleEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: UUID
    let level: String
    let message: String
    let source: String?
    let timestamp: Date

    init(
        id: UUID = UUID(),
        level: String = "error",
        message: String,
        source: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.level = level
        self.message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.source = (trimmedSource?.isEmpty == false) ? trimmedSource : nil
        self.timestamp = timestamp
    }
}

// MARK: - Browser Sub-Tab Model

struct WebBrowserTab: Identifiable, Equatable, Sendable {
    static let maxConsoleErrors = 20

    let id: UUID
    var title: String
    var urlString: String
    var resolvedURL: URL?
    var isLoading: Bool
    var estimatedProgress: Double
    var canGoBack: Bool
    var canGoForward: Bool
    var errorMessage: String?
    var viewportPreset: WebViewportPreset
    var consoleErrors: [WebConsoleEntry]

    init(
        id: UUID = UUID(),
        title: String = "",
        urlString: String = "",
        resolvedURL: URL? = nil,
        isLoading: Bool = false,
        estimatedProgress: Double = 0,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        errorMessage: String? = nil,
        viewportPreset: WebViewportPreset = .responsive,
        consoleErrors: [WebConsoleEntry] = []
    ) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.resolvedURL = resolvedURL
        self.isLoading = isLoading
        self.estimatedProgress = estimatedProgress
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.errorMessage = errorMessage
        self.viewportPreset = viewportPreset
        self.consoleErrors = Array(consoleErrors.suffix(Self.maxConsoleErrors))
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let url = resolvedURL {
            if url.isFileURL {
                let name = url.lastPathComponent
                return name.isEmpty ? "本地文件" : name
            }
            if let host = url.host, !host.isEmpty {
                if let port = url.port {
                    return "\(host):\(port)"
                }
                return host
            }
            return url.absoluteString
        }
        return "新标签页"
    }

    mutating func appendConsoleError(_ entry: WebConsoleEntry) {
        guard !entry.message.isEmpty else { return }
        if let last = consoleErrors.last,
           last.level == entry.level,
           last.message == entry.message,
           last.source == entry.source,
           abs(entry.timestamp.timeIntervalSince(last.timestamp)) < 0.4 {
            return
        }
        consoleErrors.append(entry)
        if consoleErrors.count > Self.maxConsoleErrors {
            consoleErrors.removeFirst(consoleErrors.count - Self.maxConsoleErrors)
        }
    }
}

// MARK: - Pinned DOM Element & Geometry

struct WebElementRect: Equatable, Hashable, Codable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var formattedSummary: String {
        "x=\(Int(x.rounded())), y=\(Int(y.rounded())), w=\(Int(width.rounded())), h=\(Int(height.rounded()))"
    }
}

struct PinnedDOMElement: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: UUID
    var index: Int
    let tabID: UUID
    var pageURL: String
    var selector: String
    var tagName: String
    var elementID: String?
    var classList: [String]
    var role: String?
    var textSnippet: String
    var htmlSnippet: String
    var sourceLocation: String?
    var boundingRect: WebElementRect
    var computedStyles: [String: String]
    var comment: String

    init(
        id: UUID = UUID(),
        index: Int,
        tabID: UUID,
        pageURL: String,
        selector: String,
        tagName: String,
        elementID: String? = nil,
        classList: [String] = [],
        role: String? = nil,
        textSnippet: String = "",
        htmlSnippet: String = "",
        sourceLocation: String? = nil,
        boundingRect: WebElementRect = WebElementRect(x: 0, y: 0, width: 0, height: 0),
        computedStyles: [String: String] = [:],
        comment: String = ""
    ) {
        self.id = id
        self.index = index
        self.tabID = tabID
        self.pageURL = pageURL
        self.selector = selector
        self.tagName = tagName
        let cleanID = elementID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.elementID = (cleanID?.isEmpty == false) ? cleanID : nil
        self.classList = classList
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanRole = role?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.role = (cleanRole?.isEmpty == false) ? cleanRole : nil
        self.textSnippet = textSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        self.htmlSnippet = htmlSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSource = sourceLocation?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceLocation = (cleanSource?.isEmpty == false) ? cleanSource : nil
        self.boundingRect = boundingRect
        self.computedStyles = computedStyles
        self.comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var badgeLabel: String { "#\(index)" }

    var normalizedTagName: String {
        let lower = tagName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty ? "element" : lower
    }

    var tagBadgeText: String {
        "<\(normalizedTagName)>"
    }

    var descriptorTag: String {
        var parts = normalizedTagName
        if let elementID, !elementID.isEmpty {
            parts += "#\(elementID)"
        }
        let conciseClasses = classList.prefix(2)
        if !conciseClasses.isEmpty {
            parts += "." + conciseClasses.joined(separator: ".")
        }
        return "<\(parts)>"
    }

    var chipSummaryText: String {
        if !comment.isEmpty {
            return comment
        }
        if !textSnippet.isEmpty {
            return textSnippet
        }
        if let sourceLocation, !sourceLocation.isEmpty {
            return (sourceLocation as NSString).lastPathComponent
        }
        return selector
    }

    /// Deterministically renumbers remaining pins `#1..#K` while preserving order.
    static func reindex(_ pins: [PinnedDOMElement]) -> [PinnedDOMElement] {
        pins.enumerated().map { offset, item in
            var copy = item
            copy.index = offset + 1
            return copy
        }
    }

    /// Removes a target pin ID and renumbers the remaining pins `#1..#K`.
    static func removing(id: UUID, from pins: [PinnedDOMElement]) -> [PinnedDOMElement] {
        reindex(pins.filter { $0.id != id })
    }
}

// MARK: - Visited Page History & UI Entry Surface

struct WebVisitHistoryItem: Identifiable, Equatable, Hashable, Codable, Sendable {
    static let maxStoredItems = 50
    static let recentDisplayLimit = 5

    var id: String { canonicalKey }
    let canonicalKey: String
    var urlString: String
    var title: String
    var lastVisitedAt: Date
    var visitCount: Int

    init(
        canonicalKey: String,
        urlString: String,
        title: String = "",
        lastVisitedAt: Date = Date(),
        visitCount: Int = 1
    ) {
        self.canonicalKey = canonicalKey
        self.urlString = urlString
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastVisitedAt = lastVisitedAt
        self.visitCount = max(1, visitCount)
    }

    static func canonicalIdentity(for url: URL) -> String? {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lowerScheme = url.scheme?.lowercased() ?? ""
        if lowerScheme == "about" || lowerScheme == "javascript" || lowerScheme == "vbscript" || lowerScheme == "data" {
            return nil
        }
        if url.isFileURL {
            return url.standardizedFileURL.path
        }
        guard var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return raw
        }
        comp.scheme = comp.scheme?.lowercased()
        comp.host = comp.host?.lowercased()
        comp.fragment = nil
        if comp.path == "/" {
            comp.path = ""
        }
        return comp.string ?? raw
    }

    var searchQuery: String? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              (host == "www.google.com" || host == "google.com"),
              url.path == "/search",
              let comp = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let q = comp.queryItems?.first(where: { $0.name == "q" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !q.isEmpty else {
            return nil
        }
        return q
    }

    var isSearchEntry: Bool {
        searchQuery != nil
    }

    var isLocalDevEntry: Bool {
        guard let url = URL(string: urlString) else { return false }
        if url.isFileURL { return true }
        guard let host = url.host?.lowercased() else { return false }
        return WebURLNormalizer.shouldDefaultToHTTP(host: host)
    }

    var symbolName: String {
        if isSearchEntry { return "magnifyingglass" }
        if isLocalDevEntry { return "terminal" }
        return "globe"
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let q = searchQuery {
            return q
        }
        return displaySubtitle
    }

    var displaySubtitle: String {
        if searchQuery != nil {
            return "Google Search"
        }
        guard let url = URL(string: urlString) else { return urlString }
        if url.isFileURL {
            return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        }
        var out = url.host ?? urlString
        if let port = url.port {
            out += ":\(port)"
        }
        let path = url.path
        if !path.isEmpty && path != "/" {
            out += path
        }
        if let query = url.query, !query.isEmpty {
            out += "?\(query)"
        }
        return out
    }
}

enum LoopEntrySurface: Equatable, Sendable {
    case standardConversation
    case designPreview(paneID: UUID, isSplit: Bool)
}

// MARK: - URL Normalizer

enum WebURLNormalizer {
    static let defaultLoopbackHost = "localhost"

    static func normalize(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Local filesystem path shorthands
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        if trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }

        // Reject whitespace or script pseudo-schemes
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") {
            return nil
        }

        // Preserve explicit URI schemes (`http://`, `https://`, `file://`, `about:`, `data:`)
        if hasExplicitScheme(trimmed) {
            guard let url = URL(string: trimmed) else { return nil }
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                guard let host = url.host, !host.isEmpty else { return nil }
                if let port = url.port, !(1...65535).contains(port) { return nil }
            }
            return url
        }

        // Shorthand `:3403`, `3403`, `:3403/path?x=1`, `3403/path`
        if let portNormalized = normalizePortShorthand(trimmed) {
            return portNormalized
        }
        // Reject invalid pure-port shorthands such as `:0`, `:99999`, or `99999`
        if looksLikeBarePortShorthand(trimmed) {
            return nil
        }

        // Parse host/port/path via temporary http:// prefix to classify local/private vs public domain
        guard let probe = URLComponents(string: "http://\(trimmed)"),
              let rawHost = probe.host,
              !rawHost.isEmpty else {
            return nil
        }
        if let port = probe.port, !(1...65535).contains(port) {
            return nil
        }

        let cleanHost = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        let scheme = shouldDefaultToHTTP(host: cleanHost) ? "http" : "https"
        return URL(string: "\(scheme)://\(trimmed)")
    }

    private static func hasExplicitScheme(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.hasPrefix("about:") || lower.hasPrefix("data:") || lower.hasPrefix("blob:") {
            return true
        }
        guard let range = text.range(of: "://") else { return false }
        let scheme = text[..<range.lowerBound]
        guard let first = scheme.first, first.isASCII && first.isLetter else {
            return false
        }
        return scheme.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    private static func looksLikeBarePortShorthand(_ text: String) -> Bool {
        let candidate = text.hasPrefix(":") ? String(text.dropFirst()) : text
        guard !candidate.isEmpty else { return text.hasPrefix(":") }
        let endIdx = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? candidate.endIndex
        let head = candidate[..<endIdx]
        return !head.isEmpty && head.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func normalizePortShorthand(_ text: String) -> URL? {
        let hasLeadingColon = text.hasPrefix(":")
        let body = hasLeadingColon ? String(text.dropFirst()) : text
        guard !body.isEmpty else { return nil }

        let boundary = body.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? body.endIndex
        let portSlice = body[..<boundary]
        guard !portSlice.isEmpty,
              portSlice.count <= 5,
              portSlice.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(portSlice),
              (1...65535).contains(port) else {
            return nil
        }

        let suffix = String(body[boundary...])
        return URL(string: "http://\(defaultLoopbackHost):\(port)\(suffix)")
    }

    static func shouldDefaultToHTTP(host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") {
            return true
        }
        if host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }
        if host.hasSuffix(".local") {
            return true
        }
        if let octets = parseIPv4Octets(host) {
            let (a, b, c, d) = octets
            // Loopback 127.0.0.0/8
            if a == 127 { return true }
            // Unspecified 0.0.0.0
            if a == 0 && b == 0 && c == 0 && d == 0 { return true }
            // Tailscale 100.* mesh addresses
            if a == 100 { return true }
            // Private RFC1918 LAN ranges & link-local
            if a == 10 { return true }
            if a == 192 && b == 168 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 169 && b == 254 { return true }
            return false
        }
        // Single-label intranet hostnames (e.g. `p620:3403` or `imac:8080`)
        if !host.contains(".") && !host.contains(":") {
            return true
        }
        return false
    }

    private static func parseIPv4Octets(_ host: String) -> (Int, Int, Int, Int)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty,
                  part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part),
                  (0...255).contains(value) else {
                return nil
            }
            nums.append(value)
        }
        return (nums[0], nums[1], nums[2], nums[3])
    }

    /// Smart address bar & Search entry resolver: routes valid URLs, localhost/intranet hosts,
    /// file paths, and port shorthands directly while turning search keywords or multi-word
    /// queries into a Google Search URL inside the embedded Design Preview.
    static func normalizeOrSearch(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") {
            return nil
        }
        if looksLikeBarePortShorthand(trimmed) {
            return normalizePortShorthand(trimmed)
        }
        if isDirectNavigationCandidate(trimmed), let direct = normalize(trimmed) {
            return direct
        }
        return searchURL(for: trimmed)
    }

    static func searchURL(for rawQuery: String) -> URL? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var comp = URLComponents()
        comp.scheme = "https"
        comp.host = "www.google.com"
        comp.path = "/search"
        comp.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return comp.url
    }

    private static func isDirectNavigationCandidate(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            return true
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return false
        }
        if hasExplicitScheme(trimmed) {
            return true
        }
        if normalizePortShorthand(trimmed) != nil {
            return true
        }
        if trimmed.hasPrefix("[") && trimmed.contains("]") {
            return true
        }
        let boundary = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
        let authority = String(trimmed[..<boundary])
        guard !authority.isEmpty else { return false }

        if let colonIdx = authority.lastIndex(of: ":") {
            let hostPart = String(authority[..<colonIdx])
            let portPart = String(authority[authority.index(after: colonIdx)...])
            if !hostPart.isEmpty,
               !portPart.isEmpty,
               portPart.count <= 5,
               portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
               let port = Int(portPart),
               (1...65535).contains(port),
               hostPart.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_") }) {
                return true
            }
        }

        let lowerAuthority = authority.lowercased()
        if lowerAuthority == "localhost" || lowerAuthority.hasSuffix(".localhost") || lowerAuthority.hasSuffix(".local") {
            return true
        }
        if parseIPv4Octets(lowerAuthority) != nil {
            return true
        }
        let labels = lowerAuthority.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count >= 2,
           labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { ch in ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") } }),
           let tld = labels.last,
           tld.count >= 2,
           tld.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return true
        }
        return false
    }
}

// MARK: - Structured Prompt Formatter

enum WebPreviewPromptFormatter {
    static let maxHTMLSnippetLength = 360
    static let maxTextSnippetLength = 140

    private static let orderedCSSKeys: [(camel: String, css: String)] = [
        ("display", "display"),
        ("position", "position"),
        ("flexDirection", "flex-direction"),
        ("justifyContent", "justify-content"),
        ("alignItems", "align-items"),
        ("gap", "gap"),
        ("padding", "padding"),
        ("margin", "margin"),
        ("font", "font"),
        ("color", "color"),
        ("backgroundColor", "background-color"),
        ("border", "border"),
        ("borderRadius", "border-radius"),
        ("opacity", "opacity"),
    ]

    static func formatContextBlock(
        pageURL: String?,
        viewportPreset: WebViewportPreset = .responsive,
        pins: [PinnedDOMElement],
        consoleErrors: [WebConsoleEntry] = []
    ) -> String? {
        let orderedPins = PinnedDOMElement.reindex(pins)
        guard !orderedPins.isEmpty || !consoleErrors.isEmpty else {
            return nil
        }

        let resolvedAddress: String = {
            if let pageURL = pageURL?.trimmingCharacters(in: .whitespacesAndNewlines), !pageURL.isEmpty {
                return pageURL
            }
            if let pinURL = orderedPins.first?.pageURL.trimmingCharacters(in: .whitespacesAndNewlines), !pinURL.isEmpty {
                return pinURL
            }
            return "about:blank"
        }()

        var lines: [String] = [
            "[Web UI Element Annotations]",
            "Page Address: \(resolvedAddress) (Viewport: \(viewportPreset.promptLabel))"
        ]

        for pin in orderedPins {
            lines.append("")
            lines.append("#\(pin.index) \(pin.descriptorTag)")
            if !pin.comment.isEmpty {
                lines.append("- Comment: \(collapseWhitespace(pin.comment))")
            } else {
                lines.append("- Comment: (已标记目标元素，详见总体修改说明)")
            }
            if let source = pin.sourceLocation, !source.isEmpty {
                lines.append("- Source: \(source)")
            }
            lines.append("- Selector: \(pin.selector)")
            lines.append("- Rect: \(pin.boundingRect.formattedSummary)")

            var semanticBits: [String] = []
            if let role = pin.role, !role.isEmpty {
                semanticBits.append("role=\"\(role)\"")
            }
            if !pin.textSnippet.isEmpty {
                let clippedText = truncate(collapseWhitespace(pin.textSnippet), limit: maxTextSnippetLength)
                semanticBits.append("\"\(clippedText)\"")
            }
            if !semanticBits.isEmpty {
                lines.append("- Text: \(semanticBits.joined(separator: " · "))")
            }

            let cssSummary = formatSelectedComputedCSS(pin.computedStyles)
            if !cssSummary.isEmpty {
                lines.append("- Computed CSS: \(cssSummary)")
            }

            if !pin.htmlSnippet.isEmpty {
                let clippedHTML = truncate(collapseWhitespace(pin.htmlSnippet), limit: maxHTMLSnippetLength)
                lines.append("- HTML: \(clippedHTML)")
            }
        }

        if !consoleErrors.isEmpty {
            lines.append("")
            lines.append("Console Errors (\(consoleErrors.count)):")
            for entry in consoleErrors.suffix(WebBrowserTab.maxConsoleErrors) {
                let msg = truncate(collapseWhitespace(entry.message), limit: 280)
                if let src = entry.source, !src.isEmpty {
                    lines.append("- [\(entry.level)] \(msg) (\(src))")
                } else {
                    lines.append("- [\(entry.level)] \(msg)")
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    static func composePrompt(
        userText: String,
        pageURL: String?,
        viewportPreset: WebViewportPreset = .responsive,
        pins: [PinnedDOMElement],
        consoleErrors: [WebConsoleEntry] = [],
        hasAnnotatedSnapshot: Bool = false
    ) -> String {
        let trimmedText = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let block = formatContextBlock(
            pageURL: pageURL,
            viewportPreset: viewportPreset,
            pins: pins,
            consoleErrors: consoleErrors
        ) else {
            return trimmedText
        }

        if !trimmedText.isEmpty {
            return "\(trimmedText)\n\n\(block)"
        }

        if !pins.isEmpty {
            let snapshotHint = hasAnnotatedSnapshot ? "（已附带框选编号视口截图）" : ""
            let orderedPins = PinnedDOMElement.reindex(pins)
            if let firstComment = orderedPins.first(where: { !$0.comment.isEmpty })?.comment {
                let headline = collapseWhitespace(firstComment)
                if !headline.isEmpty {
                    return "\(headline)\n\n请根据以下网页元素指向批注\(snapshotHint)修改对应前端代码：\n\n\(block)"
                }
            }
            return "请根据以下网页元素指向批注\(snapshotHint)修改对应前端代码：\n\n\(block)"
        }
        return "请排查并修复当前网页预览捕获的 Console 报错：\n\n\(block)"
    }

    static func formatSelectedComputedCSS(_ styles: [String: String]) -> String {
        guard !styles.isEmpty else { return "" }
        let displayValue = (styles["display"] ?? "").lowercased()
        let isFlexOrGrid = displayValue.contains("flex") || displayValue.contains("grid")

        var declarations: [String] = []
        for key in orderedCSSKeys {
            guard let raw = styles[key.camel] ?? styles[key.css] else { continue }
            let val = collapseWhitespace(raw)
            guard !val.isEmpty, !isDefaultCSSValue(property: key.camel, value: val, isFlexOrGrid: isFlexOrGrid) else {
                continue
            }
            declarations.append("\(key.css): \(val)")
        }
        return declarations.joined(separator: "; ")
    }

    private static func isDefaultCSSValue(property: String, value: String, isFlexOrGrid: Bool) -> Bool {
        let lower = value.lowercased()
        if lower == "initial" || lower == "unset" {
            return true
        }
        switch property {
        case "position":
            return lower == "static"
        case "flexDirection":
            return !isFlexOrGrid || lower == "row"
        case "justifyContent", "alignItems":
            return !isFlexOrGrid || lower == "normal" || lower == "stretch"
        case "gap":
            return !isFlexOrGrid || lower == "normal" || lower == "0px" || lower == "0px 0px"
        case "padding", "margin", "borderRadius":
            return lower == "0px" || lower == "0px 0px" || lower == "0px 0px 0px 0px"
        case "backgroundColor":
            return lower == "rgba(0, 0, 0, 0)" || lower == "transparent"
        case "border":
            return lower == "none" || lower.hasPrefix("0px none") || lower == "0px"
        case "opacity":
            return lower == "1"
        default:
            return false
        }
    }

    private static func collapseWhitespace(_ input: String) -> String {
        input
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncate(_ input: String, limit: Int) -> String {
        guard limit > 1, input.count > limit else { return input }
        let idx = input.index(input.startIndex, offsetBy: limit - 1)
        return String(input[..<idx]) + "…"
    }

    // MARK: - Multi-Entry-Point Intent Context (`[Loop Entry Context]`)

    static let entryContextHeader = "[Loop Entry Context]"

    static func formatEntryContextBlock(
        entrySurface: LoopEntrySurface,
        pageURL: String?,
        viewportPreset: WebViewportPreset = .responsive
    ) -> String? {
        guard case .designPreview(let paneID, let isSplit) = entrySurface else {
            return nil
        }
        let cleanURL = pageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentPage = cleanURL.isEmpty ? "blank" : cleanURL
        let layoutMode = isSplit ? "split_pane" : "single_pane"
        let paneToken = paneID.uuidString.lowercased()
        return [
            entryContextHeader,
            "- Entry Surface: Design Preview Mode (layout: \(layoutMode), pane_id: \(paneToken))",
            "- Current Preview Page: \(currentPage) (Viewport: \(viewportPreset.promptLabel))",
            "- Preview Control: You can directly navigate, switch viewport, or reload this embedded Design Preview browser pane via `loop-job preview open <url_or_port_or_query> --pane \(paneToken) [--viewport desktop|tablet|mobile]`, `loop-job preview reload --pane \(paneToken)`, or `loop-job preview viewport <desktop|tablet|mobile> --pane \(paneToken)`. When the user asks to open or preview a page/app here, verify or start the dev server if needed and run `loop-job preview open ... --pane \(paneToken)` directly instead of launching an external system browser."
        ].joined(separator: "\n")
    }

    static func composeSubmissionPrompt(
        userText: String,
        entrySurface: LoopEntrySurface = .standardConversation,
        pageURL: String?,
        viewportPreset: WebViewportPreset = .responsive,
        pins: [PinnedDOMElement] = [],
        consoleErrors: [WebConsoleEntry] = [],
        hasAnnotatedSnapshot: Bool = false
    ) -> String {
        let base: String
        if !pins.isEmpty || !consoleErrors.isEmpty {
            base = composePrompt(
                userText: userText,
                pageURL: pageURL,
                viewportPreset: viewportPreset,
                pins: pins,
                consoleErrors: consoleErrors,
                hasAnnotatedSnapshot: hasAnnotatedSnapshot
            )
        } else {
            base = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let entryBlock = formatEntryContextBlock(
            entrySurface: entrySurface,
            pageURL: pageURL,
            viewportPreset: viewportPreset
        ) else {
            return base
        }
        if base.isEmpty {
            return entryBlock
        }
        return "\(base)\n\n\(entryBlock)"
    }

    static func cleanUserPrompt(from raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let headerIdx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == entryContextHeader
        }) else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let head = lines[..<headerIdx]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var endIdx = headerIdx + 1
        while endIdx < lines.count {
            let trimmedLine = lines[endIdx].trimmingCharacters(in: .whitespaces)
            if trimmedLine == "[Attachments]" || trimmedLine.hasPrefix("📎 ") {
                break
            }
            if trimmedLine.isEmpty {
                let nextNonEmpty = lines[(endIdx + 1)...].first {
                    !$0.trimmingCharacters(in: .whitespaces).isEmpty
                }?.trimmingCharacters(in: .whitespaces)
                if let nextNonEmpty, !nextNonEmpty.hasPrefix("- ") {
                    endIdx += 1
                    break
                }
            }
            endIdx += 1
        }
        let tail = endIdx < lines.count
            ? lines[endIdx...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        if head.isEmpty { return tail }
        if tail.isEmpty { return head }
        return "\(head)\n\n\(tail)"
    }
}
