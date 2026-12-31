import Foundation

// Presentation-only derivation from the canonical Observer models.
// The wire contract is untouched: this file never invents fields, never infers success,
// and never exposes raw payloads.

// `TimestampParser`, `ProviderDisplay`, and `RelativeTime` live in `LoopCore`.

/// Distills verbose prompts, summaries, and P620 external session placeholders
/// (e.g. `pvxlabs「/dev/pts/8 · Claude」`) into concise, semantic titles while letting
/// the sidebar's actual width handle pixel-accurate tail truncation.
enum TaskTitleFormatter {
    static let maxVisualUnits = 44

    private static let distillCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 2048
        return cache
    }()

    private static let leadingFillerPrefixes: [String] = [
        "任务：", "任务:", "task:", "task：",
        "目标：", "目标:", "主题：", "主题:", "标题：", "标题:",
        "需求：", "需求:", "项目：", "项目:", "课题：", "课题:", "工单：", "工单:",
        "请帮我", "请你帮我", "帮我看看", "帮我看下", "看看我们", "看一下", "看看", "帮我", "请帮",
        "麻烦帮我", "麻烦你", "麻烦", "请你", "请问",
        "我想让你", "我想", "我需要", "我们需要", "需要你", "需要",
        "并且给出", "并且", "另外", "还有", "顺便", "以及",
        "接下来我们", "接下来", "现在我们", "现在", "继续", "好的，", "好的,", "好了，", "好了,",
        "please help me ", "help me ", "can you ", "could you ", "please ", "let's ", "lets ", "i want to ", "we need to "
    ]

    private static let genericActivityLabels: Set<String> = [
        "working", "running", "waiting", "idle", "queued", "started", "completed",
        "failed", "cancelled", "blocked", "external", "external session", "unknown",
        "thinking", "thinking...", "starting session...", "waiting for response..."
    ]

    /// Returns true when a raw task title is a machine-generated placeholder
    /// (such as `pvxlabs「/dev/pts/8 · Claude」`, `tsk_...`, or blank) rather than
    /// a human-meaningful topic.
    static func isPlaceholder(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("tsk_") || lower.hasPrefix("ext_") || lower.hasPrefix("obs_")
            || lower.hasPrefix("exe_") || lower.hasPrefix("clx-") || lower.hasPrefix("loop-") {
            return true
        }
        if ["claude", "agy", "pi", "codex", "untitled", "new chat", "start a loop", "external"].contains(lower) {
            return true
        }
        // External CLI format from kernel/src/engine/external/record.rs: "{project}「{label} · {provider}」"
        if trimmed.contains("「") && trimmed.contains("」") {
            if lower.contains("/dev/pts/") || lower.contains("pts/") || lower.contains("tty")
                || lower.contains("· claude") || lower.contains("· agy") || lower.contains("· pi") || lower.contains("· codex")
                || lower.contains("clx-") || lower.contains("loop-") {
                return true
            }
        }
        return false
    }

    /// Extracts a concise core topic from a title, user prompt,
    /// assistant reply, plan step, or summary, stripping redundant project prefixes.
    static func distill(_ raw: String?, maxUnits: Int = maxVisualUnits, strippingProject project: String? = nil) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let projKey = project?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cacheKey = "\(maxUnits)|\(projKey)|\(text.prefix(512))" as NSString
        if let cached = distillCache.object(forKey: cacheKey) {
            let str = cached as String
            return str.isEmpty ? nil : str
        }

        // Remove trailing `[Attachments]`, `📎`, or `[Loop Entry Context]` metadata before distilling the topic
        if let attRange = text.range(of: "\n[Attachments]") ?? text.range(of: "[Attachments]") {
            let head = String(text[..<attRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { text = head }
        }
        if let clipRange = text.range(of: "\n\n📎 ") {
            let head = String(text[..<clipRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { text = head }
        }
        text = WebPreviewPromptFormatter.cleanUserPrompt(from: text)

        // 1. Unwrap <USER_REQUEST>...</USER_REQUEST> if present
        if let open = text.range(of: "<USER_REQUEST>") {
            text = String(text[open.upperBound...])
            if let close = text.range(of: "</USER_REQUEST>") {
                text = String(text[..<close.lowerBound])
            } else {
                for stopTag in ["<ADDITIONAL_METADATA>", "<USER_SETTINGS_CHANGE>"] {
                    if let r = text.range(of: stopTag) {
                        text = String(text[..<r.lowerBound])
                        break
                    }
                }
            }
        }

        // 2. Skip upstream context wrapper header if present
        if text.hasPrefix("[Upstream Task Context]") {
            if let sep = text.range(of: "\n\n", options: .backwards) {
                let tail = String(text[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { text = tail }
            }
        }

        // 2b. Extract semantic pin comment from legacy WebPreview pin-only prompts
        if text.hasPrefix("请根据以下网页元素指向批注") {
            let commentPrefix = "- Comment:"
            for rawLine in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
                let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedLine.hasPrefix(commentPrefix) {
                    let comment = String(trimmedLine.dropFirst(commentPrefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !comment.isEmpty && !comment.contains("已标记目标元素，详见总体修改说明") {
                        text = comment
                        break
                    }
                }
            }
            if text.hasPrefix("请根据以下网页元素指向批注") {
                text = "修改网页元素批注"
            }
        }

        // 3. Strip fenced code blocks and XML-like tags
        text = stripFencedCodeBlocks(text)
        text = text.replacingOccurrences(of: #"<[^>]{1,80}>"#, with: " ", options: .regularExpression)

        // 4. Pick first meaningful line
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { cleanLine($0) }
            .filter { !$0.isEmpty && !isNoiseLine($0) }

        guard var candidate = lines.first else { return nil }

        // 5. Strip URLs and collapse whitespace
        candidate = candidate.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        candidate = candidate.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 6. Strip leading polite/filler prefixes and redundant project prefixes iteratively
        candidate = stripLeadingFillers(candidate)
        candidate = stripProjectPrefix(candidate, project: project)
        candidate = stripLeadingFillers(candidate)

        // 7. Prefer the first clause if it already carries enough meaning
        candidate = extractCoreClause(candidate, maxUnits: maxUnits)

        // 8. Trim boundary punctuation and clamp to visual width
        candidate = trimEdgePunctuation(candidate)
        guard !candidate.isEmpty, !isPlaceholder(candidate) else {
            distillCache.setObject("" as NSString, forKey: cacheKey)
            return nil
        }

        let clipped = clipToVisualUnits(candidate, maxUnits: maxUnits)
        let final = trimEdgePunctuation(clipped)
        guard visualUnits(of: final) >= 2 else {
            distillCache.setObject("" as NSString, forKey: cacheKey)
            return nil
        }
        distillCache.setObject(final as NSString, forKey: cacheKey)
        return final
    }

    /// Clean, compact fallback when no transcript or prompt is available yet.
    static func fallbackLabel(for task: ObservedTask) -> String {
        let provider = task.providerDisplayName
        let rawTitle = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Extract tty or session name from `project「/dev/pts/8 · Claude」`
        if let open = rawTitle.firstIndex(of: "「"),
           let close = rawTitle.lastIndex(of: "」"),
           open < close {
            let inner = String(rawTitle[rawTitle.index(after: open)..<close])
            let firstPart = inner.components(separatedBy: "·").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let shortTTY = shortenTTYOrSession(firstPart) {
                return "\(provider) · \(shortTTY)"
            }
        }

        if let session = task.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
           !session.isEmpty,
           let shortSession = shortenTTYOrSession(session) {
            return "\(provider) · \(shortSession)"
        }

        let workspace = task.workspaceName
        if !workspace.isEmpty && workspace != "UNASSIGNED" {
            return clipToVisualUnits("\(provider) · \(workspace)", maxUnits: maxVisualUnits)
        }
        return provider
    }

    static func isMeaningfulActivityLabel(_ label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return false }
        return !genericActivityLabels.contains(trimmed.lowercased())
    }

    // MARK: - Helpers

    private static func stripFencedCodeBlocks(_ text: String) -> String {
        var out: [String] = []
        var inFence = false
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence { out.append(line) }
        }
        return out.joined(separator: "\n")
    }

    private static func cleanLine(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading markdown headings, blockquotes, bullets, list numbers
        line = line.replacingOccurrences(of: #"^(?:[#>*-]+|\d+[.)、])\s*"#, with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: "**", with: "")
        line = line.replacingOccurrences(of: "__", with: "")
        line = line.replacingOccurrences(of: "`", with: "")
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isNoiseLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.hasPrefix("---") || lower.hasPrefix("===") || lower.hasPrefix("```") { return true }
        if lower.hasPrefix("tool ·") || lower.hasPrefix("tool:") || lower.hasPrefix("tool result")
            || lower.hasPrefix("thinking") { return true }
        let stripped = lower.trimmingCharacters(in: CharacterSet(charactersIn: " !！。.,，?？:："))
        let trivial: Set<String> = [
            "hi", "hello", "hey", "ok", "okay", "你好", "您好", "在吗", "继续", "执行", "好的",
            "目标", "背景", "需求", "任务", "上下文", "说明", "概述", "范围", "背景与目标",
            "goal", "objective", "background", "context", "task", "summary", "overview", "scope"
        ]
        return trivial.contains(stripped)
    }

    private static func stripLeadingFillers(_ text: String) -> String {
        var current = text
        var changed = true
        while changed {
            changed = false
            let lower = current.lowercased()
            for prefix in leadingFillerPrefixes {
                if lower.hasPrefix(prefix) {
                    let dropped = String(current.dropFirst(prefix.count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: " ：:，,。"))
                    if visualUnits(of: dropped) >= 4 {
                        current = dropped
                        changed = true
                        break
                    }
                }
            }
        }
        return current
    }

    private static func extractCoreClause(_ text: String, maxUnits: Int) -> String {
        // Always prefer the concise headline before an explicit title/subtitle separator
        // (e.g. `Orion-MicroFM Stage 1 — 初始化研发主线...` -> `Orion-MicroFM Stage 1`).
        for sep in [" — ", " —— ", "—", "——", " – ", " | ", " :: "] {
            if let range = text.range(of: sep) {
                let head = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if visualUnits(of: head) >= 4 {
                    return head
                }
            }
        }
        if visualUnits(of: text) <= maxUnits { return text }
        let sentenceSeps = CharacterSet(charactersIn: "。！？!?;；")
        if let firstSentence = text.components(separatedBy: sentenceSeps)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { visualUnits(of: $0) >= 6 }) {
            if visualUnits(of: firstSentence) <= maxUnits {
                return firstSentence
            }
            // Try first comma/colon clause inside a long sentence
            let clauseSeps = CharacterSet(charactersIn: "，,：:")
            if let firstClause = firstSentence.components(separatedBy: clauseSeps)
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { visualUnits(of: $0) >= 8 && visualUnits(of: $0) <= maxUnits }) {
                return firstClause
            }
            return firstSentence
        }
        return text
    }

    /// Strips redundant leading project/repo prefixes such as `orion-microfm「Stage 4...」`,
    /// `orion-microfm「Stage 1.6`, `Orion-MicroFM Stage 4 ...`, or `orion-hft: ...`.
    private static func stripProjectPrefix(_ text: String, project: String?) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Handle `<slug>「<inner>」` or `<slug>「<inner>` (e.g. `orion-microfm「Stage 4 零分配 Rust AVX2」`).
        if let openIdx = current.firstIndex(of: "「") {
            let before = current[..<openIdx].trimmingCharacters(in: .whitespaces)
            let afterStart = current.index(after: openIdx)
            let after = String(current[afterStart...])
            if !before.isEmpty && before.count <= 28 && !before.contains(" ") {
                let inner: String
                if let closeIdx = after.firstIndex(of: "」") {
                    let inside = String(after[..<closeIdx]).trimmingCharacters(in: .whitespaces)
                    let tail = String(after[after.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                    inner = visualUnits(of: inside) >= 4 ? inside : (inside + (tail.isEmpty ? "" : " " + tail))
                } else {
                    inner = after.trimmingCharacters(in: .whitespaces)
                }
                if visualUnits(of: inner) >= 4 {
                    current = inner
                }
            }
        }

        // 2. Strip explicit project name prefix when followed by separator or space.
        if let rawProj = project?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawProj.isEmpty,
           rawProj.uppercased() != "UNASSIGNED",
           rawProj.lowercased() != "global" {
            let lowerProj = rawProj.lowercased()
            var variants = [lowerProj]
            let spaced = lowerProj
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if spaced != lowerProj { variants.append(spaced) }
            let lowerCurrent = current.lowercased()
            let sepChars = CharacterSet(charactersIn: " \t:：-—·/「【")
            for variant in variants {
                if lowerCurrent.hasPrefix(variant) {
                    let afterIdx = current.index(current.startIndex, offsetBy: variant.count)
                    let rest = String(current[afterIdx...])
                    guard let firstScalar = rest.unicodeScalars.first, sepChars.contains(firstScalar) else {
                        continue
                    }
                    let stripped = rest.trimmingCharacters(in: sepChars)
                    if visualUnits(of: stripped) >= 4 {
                        current = stripped
                        break
                    }
                }
            }
        }
        return current
    }

    private static func trimEdgePunctuation(_ text: String) -> String {
        let punct = CharacterSet(charactersIn: " \t\n\r，,。.;；:：!！?？、-—·\"'“”‘’")
        var current = text.trimmingCharacters(in: punct)
        // Unwrap only matched outer bracket pairs so `[Tag] topic` never loses its opening `[`.
        let pairs: [(Character, Character)] = [
            ("「", "」"), ("【", "】"), ("《", "》"), ("(", ")"), ("（", "）"), ("[", "]")
        ]
        var unwrapped = true
        while unwrapped, current.count >= 2 {
            unwrapped = false
            for (open, close) in pairs {
                if current.first == open && current.last == close {
                    let inner = String(current.dropFirst().dropLast()).trimmingCharacters(in: punct)
                    if !inner.isEmpty {
                        current = inner
                        unwrapped = true
                        break
                    }
                }
            }
        }
        // Strip dangling unmatched corner quotes left by clause/width clipping.
        if current.hasPrefix("「") && !current.contains("」") {
            current = String(current.dropFirst()).trimmingCharacters(in: punct)
        }
        if current.hasSuffix("」") && !current.contains("「") {
            current = String(current.dropLast()).trimmingCharacters(in: punct)
        }
        return current
    }

    private static func shortenTTYOrSession(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/dev/") {
            return String(trimmed.dropFirst(5))
        }
        if trimmed.hasPrefix("clx-") || trimmed.hasPrefix("loop-") {
            let suffix = trimmed.components(separatedBy: "-").dropFirst().joined(separator: "-")
            if suffix.count > 10 { return String(suffix.prefix(8)) }
            return suffix.isEmpty ? nil : suffix
        }
        return clipToVisualUnits(trimmed, maxUnits: 12)
    }

    static func visualUnits(of text: String) -> Int {
        var units = 0
        for scalar in text.unicodeScalars {
            units += isWideScalar(scalar) ? 2 : 1
        }
        return units
    }

    private static func clipToVisualUnits(_ text: String, maxUnits: Int) -> String {
        guard visualUnits(of: text) > maxUnits else { return text }
        var units = 0
        var result = ""
        for ch in text {
            let chUnits = ch.unicodeScalars.reduce(0) { $0 + (isWideScalar($1) ? 2 : 1) }
            if units + chUnits > maxUnits { break }
            result.append(ch)
            units += chUnits
        }
        // Avoid leaving a broken trailing ASCII word fragment if we have a space nearby
        if let lastScalar = result.unicodeScalars.last, lastScalar.isASCII,
           let nextIdx = text.index(text.startIndex, offsetBy: result.count, limitedBy: text.endIndex),
           nextIdx < text.endIndex,
           let nextScalar = text[nextIdx].unicodeScalars.first,
           CharacterSet.alphanumerics.contains(nextScalar),
           let spaceIdx = result.lastIndex(of: " "),
           visualUnits(of: String(result[..<spaceIdx])) >= maxUnits / 2 {
            result = String(result[..<spaceIdx])
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF,   // CJK Radicals, Ideographs
             0xAC00...0xD7AF,   // Hangul
             0xF900...0xFAFF,   // CJK Compatibility
             0xFE10...0xFE6F,   // Vertical / Small Forms
             0xFF00...0xFF60,   // Fullwidth Forms
             0xFFE0...0xFFE6,
             0x20000...0x2FA1F: // CJK Extensions
            return true
        default:
            return false
        }
    }
}

extension ObservedTask {
    var startedDate: Date? { TimestampParser.date(from: timestamps.startedAt ?? timestamps.createdAt) }
    var lastProgressDate: Date? { TimestampParser.date(from: timestamps.lastProgressAt) }
    var completedDate: Date? { TimestampParser.date(from: timestamps.completedAt) }

    var titleText: String { title?.isEmpty == false ? title! : taskRef }

    var projectText: String { project?.isEmpty == false ? project! : "unassigned" }

    /// Display only; routing, filters and copied paths keep the complete identity.
    var workspaceName: String {
        guard let project, !project.isEmpty else { return "UNASSIGNED" }
        let name = (project as NSString).lastPathComponent
        return name.isEmpty ? project : name
    }

    var hostText: String {
        if let host, !host.isEmpty { return host }
        if let identifier = routing.host.identifier, !identifier.isEmpty { return identifier }
        return "—"
    }

    var providerText: String {
        if let identifier = routing.provider.identifier, !identifier.isEmpty { return identifier }
        if let surface = routing.surface.identifier, !surface.isEmpty { return surface }
        return routing.provider.status
    }

    /// Human provider label for cards and rows; never the hard-coded "Codex".
    var providerDisplayName: String {
        if let identifier = routing.provider.identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            return ProviderDisplay.name(for: identifier)
        }
        return ProviderDisplay.name(for: routing.surface.identifier)
    }

    /// External CLI sessions were started manually outside managed execution.
    var isExternalSession: Bool {
        executionMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "external"
    }

    /// Prefer the backend's `tmux new -As <session>` form so copy/open never attach
    /// exclusively to an existing pane. Older projections may only carry the session.
    var tmuxAttachCommand: String? {
        for candidate in [attachNewCommand, attachCommand] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty { return value }
        }
        if let session = tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
           !session.isEmpty { return "tmux new -As \(session)" }
        return nil
    }

    var executionText: String { executionRef ?? "—" }

    /// Stable SwiftUI/read-plane identity. A task reference alone is not sufficient when
    /// an historical execution overlaps a newer execution in the Observer pages.
    var executionIdentity: String {
        "\(taskRef)\u{1F}\(executionRef ?? "<unknown>")"
    }

    var activityText: String { currentActivity.label.isEmpty ? currentActivity.kind : currentActivity.label }

    var modelText: String {
        if let resolved = model.resolved?.trimmingCharacters(in: .whitespacesAndNewlines), !resolved.isEmpty {
            return resolved
        }
        if let logical = model.logical?.trimmingCharacters(in: .whitespacesAndNewlines), !logical.isEmpty {
            return "\(logical) (configured)"
        }
        return "UNKNOWN"
    }

    var startedDetailText: String {
        guard let date = startedDate else { return "UNKNOWN" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC+8'"
        return formatter.string(from: date)
    }

    var lastProgressText: String { RelativeTime.ago(since: lastProgressDate) }
    var lastProgressMinutes: Int? { RelativeTime.minutes(since: lastProgressDate) }
    var startedText: String { RelativeTime.clock(startedDate) }
    var durationText: String { RelativeTime.duration(from: startedDate, to: completedDate) }

    /// Row trailing text: attention rows lead with Blocked/Failed, completed rows with Done.
    func rowTail(status: MonitorStatus) -> String {
        if observationId != nil && stage == "INTERRUPTED" { return "Interrupted" }
        switch status {
        case .blocked: return "Blocked \(lastProgressText)"
        case .failed: return "Failed \(lastProgressText)"
        case .completed: return "Done \(lastProgressText)"
        case .cancelled: return "Cancelled \(lastProgressText)"
        default: return lastProgressText
        }
    }

    /// Merge the canonical event stream and host-operation evidence into one rail.
    /// Host operations carry real timestamps and exit codes, which is how the design's
    /// "Host command dispatched / completed" rows are produced without inventing data.
    var timeline: [TimelineItem] {
        var items: [TimelineItem] = recentEvents.items.map { event in
            TimelineItem(id: event.eventRef,
                         time: RelativeTime.clock(TimestampParser.date(from: event.occurredAt)),
                         kind: EventPresentation.kind(for: event.kind),
                         title: EventPresentation.title(for: event.kind),
                         meta: nil,
                         mono: event.eventRef,
                         occurredAt: TimestampParser.date(from: event.occurredAt))
        }
        for op in hostOperations {
            let start = TimestampParser.date(from: op.startedAt)
            let end = TimestampParser.date(from: op.completedAt)
            let failed = (op.exitCode ?? 0) != 0 || op.resultState.uppercased().contains("FAIL")
            items.append(TimelineItem(id: op.hostExecutionRef + ".start",
                                      time: RelativeTime.clock(start),
                                      kind: .dispatch,
                                      title: "Host command dispatched",
                                      meta: op.operation,
                                      mono: op.hostExecutionRef, occurredAt: start))
            if end != nil {
                items.append(TimelineItem(id: op.hostExecutionRef + ".end",
                                          time: RelativeTime.clock(end),
                                          kind: failed ? .error : .done,
                                          title: failed ? "Host command failed" : "Host command completed",
                                          meta: (failed ? "exit \(op.exitCode ?? 1)" : "exit 0") + " · " + RelativeTime.duration(from: start, to: end),
                                          mono: op.hostExecutionRef, occurredAt: end))
            }
        }
        return items.enumerated().sorted {
            let lhs = $0.element.occurredAt ?? .distantPast
            let rhs = $1.element.occurredAt ?? .distantPast
            return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
        }.map(\.element)
    }
}

// MARK: - Managed long-running jobs

extension ObservedTask {
    /// The provider turn ended but its child jobs are still alive. `state` stays
    /// `RUNNING`, so the task remains in Active and keeps the 2s poll cadence.
    var waitsOnJobs: Bool { stage == "WAITING_JOBS" }

    var activeJobs: [ManagedJob] { jobs.filter(\.isActive) }

    /// Distinct subtitle while a task waits on jobs. The server already projects a
    /// running job's name/percentage into `current_activity.label`; fall back to a
    /// local summary so the UI never shows the generic "Thinking..." footer.
    var jobActivitySummary: String? {
        guard waitsOnJobs else { return nil }
        let label = currentActivity.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty, label != "Waiting for jobs" { return label }
        let active = activeJobs
        guard !active.isEmpty else { return label.isEmpty ? "Waiting for jobs" : label }
        if active.count == 1, let job = active.first {
            if let progress = job.progressText {
                return "Running job \(job.name) · \(progress)"
            }
            return "Running job \(job.name)"
        }
        let names = active.map(\.name).joined(separator: ", ")
        return "\(active.count) jobs running · \(names)"
    }
}
