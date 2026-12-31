import Foundation
@preconcurrency import MarkdownUI

/// Presentation limits for Activity content. Every rule here exists to keep a
/// long transcript cheap to *display*: expensive Markdown is only prepared for
/// content that is actually visible, and oversized bodies stay plain text.
enum ActivityContentPolicy {
    /// Above this size a body is collapsed to a preview. Markdown is not parsed
    /// until the user explicitly expands it (and even then large bodies stay as
    /// plain, selectable text instead of a MarkdownUI tree).
    static let eagerMarkdownLimit = 4000
    /// Assistant answers up to this size are prepared asynchronously off the main
    /// thread so full reports render directly as Markdown instead of collapsing.
    static let assistantMarkdownLimit = 24_000
    /// A collapsed row shows a one-line preview of at most this many characters.
    static let previewCharacterLimit = 140
    /// Expanded bodies above this size are rendered as plain monospaced text.
    /// MarkdownUI parses 16 KB tool returns slowly enough to stall the main
    /// thread, so the full body is shown with native `Text` instead.
    static let plainTextRenderLimit = 8000
    /// Tool calls stay expanded while their parameters are this small.
    static let toolCallLineThreshold = 6
    static let toolCallByteThreshold = 300
    /// A fenced code block this long is treated as an oversized body.
    static let longCodeLineThreshold = 80
    /// A Markdown table row with more pipes than this is a wide table (10+ cols).
    static let wideTablePipeThreshold = 10

    /// True when the body should start collapsed to a preview instead of being
    /// handed to MarkdownUI. A long code block or wide table counts as oversized
    /// even below the byte threshold.
    static func requiresPreview(_ text: String) -> Bool {
        if text.utf8.count > eagerMarkdownLimit { return true }
        return hasOversizedStructure(text)
    }

    private static func hasOversizedStructure(_ text: String) -> Bool {
        var inFence = false
        var codeLines = 0
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inFence {
                    if codeLines >= longCodeLineThreshold { return true }
                    codeLines = 0
                }
                inFence.toggle()
                continue
            }
            if inFence {
                codeLines += 1
                continue
            }
            if line.hasPrefix("|"),
               line.filter({ $0 == "|" }).count > wideTablePipeThreshold {
                return true
            }
        }
        return inFence && codeLines >= longCodeLineThreshold
    }
}

public struct ActivityMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let ordinal: Int64
    public let revision: Int64
    public let timestampMs: Int64?
    public let kind: String
    public let text: String
    public let truncated: Bool
    /// Structured timeline contract fields emitted by Phase 1+ engines.
    /// Optional for full backwards compatibility with legacy v1 servers/caches.
    public let role: String?
    public let itemType: String?
    public let eventKind: String?
    public let toolName: String?
    public let toolUseId: String?
    public let isError: Bool?
    public let ephemeral: Bool?
    // Prepared once on ObserverClient's actor during decoding, not when a lazy row
    // enters the viewport. Keep derived presentation out of the wire payload.
    // Thinking blocks, large tool calls, tool returns and oversized bodies stay
    // `nil`: they are collapsed to a summary, so parsing their full body before
    // the user expands them is wasted work — and parsing it in `body` would
    // block the main thread.
    let formattedText: MarkdownContent?
    /// Entries that collapse to a one-line summary before the full body is
    /// rendered, so a large block cannot dominate the transcript by default.
    let toolOutput: ToolOutputSummary?

    enum CodingKeys: String, CodingKey {
        case id, ordinal, revision, timestampMs, kind, text, truncated
        case role, itemType, eventKind, toolName, toolUseId, isError, ephemeral
    }

    init(id: String, ordinal: Int64, revision: Int64, timestampMs: Int64?,
         kind: String, text: String, truncated: Bool,
         role: String? = nil, itemType: String? = nil, eventKind: String? = nil,
         toolName: String? = nil, toolUseId: String? = nil,
         isError: Bool? = nil, ephemeral: Bool? = nil) {
        self.id = id; self.ordinal = ordinal; self.revision = revision
        self.timestampMs = timestampMs; self.kind = kind; self.text = text
        self.truncated = truncated
        self.role = role; self.itemType = itemType; self.eventKind = eventKind
        self.toolName = toolName; self.toolUseId = toolUseId
        self.isError = isError; self.ephemeral = ephemeral
        // When the server explicitly classifies this item as a user/assistant
        // message or final result, never let legacy string heuristics hijack it
        // into a collapsed tool/thinking card (preserves tables, quotes, forms).
        let isExplicitProseOrUser = itemType == "message" || itemType == "result"
        let summary = isExplicitProseOrUser ? nil : ToolOutputSummary.parse(text)
        toolOutput = summary
        // Never parse an oversized body eagerly: it is summarised above and its
        // expanded view uses plain text for large bodies.
        formattedText = summary == nil && text.utf8.count <= ActivityContentPolicy.eagerMarkdownLimit
            ? MarkdownContent(text) : nil
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try value.decode(String.self, forKey: .id),
                  ordinal: try value.decode(Int64.self, forKey: .ordinal),
                  revision: try value.decode(Int64.self, forKey: .revision),
                  timestampMs: try value.decodeIfPresent(Int64.self, forKey: .timestampMs),
                  kind: try value.decode(String.self, forKey: .kind),
                  text: try value.decode(String.self, forKey: .text),
                  truncated: try value.decode(Bool.self, forKey: .truncated),
                  role: try value.decodeIfPresent(String.self, forKey: .role),
                  itemType: try value.decodeIfPresent(String.self, forKey: .itemType),
                  eventKind: try value.decodeIfPresent(String.self, forKey: .eventKind),
                  toolName: try value.decodeIfPresent(String.self, forKey: .toolName),
                  toolUseId: try value.decodeIfPresent(String.self, forKey: .toolUseId),
                  isError: try value.decodeIfPresent(Bool.self, forKey: .isError),
                  ephemeral: try value.decodeIfPresent(Bool.self, forKey: .ephemeral))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.ordinal == rhs.ordinal &&
        lhs.timestampMs == rhs.timestampMs && lhs.kind == rhs.kind &&
        lhs.text == rhs.text && lhs.truncated == rhs.truncated &&
        lhs.role == rhs.role && lhs.itemType == rhs.itemType &&
        lhs.eventKind == rhs.eventKind && lhs.toolName == rhs.toolName &&
        lhs.toolUseId == rhs.toolUseId && lhs.isError == rhs.isError &&
        lhs.ephemeral == rhs.ephemeral
    }

    var date: Date? { timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    /// True only when this item represents an actionable failure rather than an
    /// empty-output `exit 1` shell/search probe (`rg` zero matches, `git diff --quiet`,
    /// `test -f`, `pgrep`, etc.) or synthetic system-envelope status noise.
    var isEffectiveError: Bool {
        guard isError == true else { return false }
        if ChatTranscriptBuilder.containsXMLNoiseMarker(text) {
            return false
        }
        if itemType == "tool_result" || itemType == "status" || itemType == nil {
            if ToolOutputSummary.isBenignProbeExitOne(text: text, toolName: toolName) {
                return false
            }
        }
        return true
    }
}

/// Presentation summary for feedback that must stay collapsed by default. The
/// wire text is unchanged; only the default rendering switches from the full
/// body to this one-line card.
struct ToolOutputSummary: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case result, error, output, thinking, toolCall, longText

        var title: String {
            switch self {
            case .result: return "Tool result"
            case .error: return "Tool error"
            case .output: return "Tool output"
            case .thinking: return "Thinking"
            case .toolCall: return "Tool call"
            case .longText: return "Message"
            }
        }

        var isError: Bool { self == .error }

        /// Tool parameters and returns read better as monospaced text than as
        /// Markdown when expanded.
        var prefersMonospacedBody: Bool {
            self == .toolCall || self == .result || self == .error || self == .output
        }
    }

    /// A quoted block without an explicit tool header only collapses when it is
    /// large enough to crowd the transcript.
    static let collapsedLineThreshold = 8
    static let collapsedByteThreshold = 400

    let kind: Kind
    /// Header shown on the collapsed card. Tool calls keep their name.
    let title: String
    let preview: String
    let lineCount: Int
    let byteCount: Int

    var sizeText: String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
        return "\(lineCount) line\(lineCount == 1 ? "" : "s") · \(bytes)"
    }

    static func parse(_ text: String) -> ToolOutputSummary? {
        let rows = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let headerIndex = rows.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        let header = rows[headerIndex].trimmingCharacters(in: .whitespaces)

        if header.hasPrefix("**Thinking**") {
            var body = trailingBody(rows, from: headerIndex)
            let inline = String(header.dropFirst("**Thinking**".count))
                .trimmingCharacters(in: .whitespaces)
            if !inline.isEmpty { body.insert(inline, at: 0) }
            guard !body.isEmpty else { return nil }
            return summary(.thinking, title: Kind.thinking.title, body: body)
        }
        if header.hasPrefix("**Tool ·") {
            let body = trailingBody(rows, from: headerIndex)
            // Small tool calls stay readable inline; only large parameters are
            // worth collapsing. Both counts are cheap and measured on decode.
            guard !body.isEmpty else { return nil }
            let bodyText = body.joined(separator: "\n")
            guard body.count > ActivityContentPolicy.toolCallLineThreshold ||
                  bodyText.utf8.count > ActivityContentPolicy.toolCallByteThreshold
            else { return nil }
            let title = header.replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespaces)
            return summary(.toolCall, title: title, body: body)
        }

        let kind: Kind
        var headerFallbackPreview: String? = nil
        if header.hasPrefix("**Tool error**") {
            if isBenignProbeExitOne(text: text) {
                let existingBody = trailingBody(rows, from: headerIndex)
                if existingBody.isEmpty {
                    return ToolOutputSummary(
                        kind: .result,
                        title: Kind.result.title,
                        preview: "exit 1 (no output)",
                        lineCount: 1,
                        byteCount: 0
                    )
                }
                kind = .result
                headerFallbackPreview = "exit 1 (diff)"
            } else {
                kind = .error
                headerFallbackPreview = extractHeaderSuffix(header, prefix: "**Tool error**")
            }
        } else if header.hasPrefix("**Tool result**") {
            kind = .result
            let suffix = extractHeaderSuffix(header, prefix: "**Tool result**")
            if let suffix, !suffix.contains(" line") {
                headerFallbackPreview = suffix
            }
        } else if header.hasPrefix(">") {
            kind = .output
        } else {
            // Ordinary assistant text stays expanded until it becomes large
            // enough to stall layout (long body, huge code block, wide table).
            guard ActivityContentPolicy.requiresPreview(text) else { return nil }
            let body = rows
            return summary(.longText, title: Kind.longText.title, body: body)
        }

        let body = kind == .output
            ? Array(rows[headerIndex...])
            : trailingBody(rows, from: headerIndex)
        let bodyText = body.joined(separator: "\n")

        if kind == .output,
           body.count <= collapsedLineThreshold,
           bodyText.utf8.count <= collapsedByteThreshold {
            return nil
        }
        return summary(kind, title: kind.title, body: body, fallbackPreview: headerFallbackPreview)
    }

    private static let nonShellFileToolLeaves: Set<String> = [
        "read", "readfile", "read_file", "view_file", "viewfile", "list_dir", "listdir",
        "notebookread", "notebook_read",
        "edit", "editfile", "edit_file", "replace_file_content", "notebookedit", "notebook_edit",
        "apply_patch", "multiedit", "multi_edit", "multi_replace_file_content",
        "write", "writefile", "write_file", "write_to_file"
    ]

    private static let diagnosticErrorMarkers: [String] = [
        "error:", "error[", "fatal:", "panic", "failed", "exception",
        "traceback", "command not found", "permission denied", "no such file",
        "blocked", "[loop_readonly", "syntax error"
    ]

    static func isBenignProbeExitOne(text: String, toolName: String? = nil) -> Bool {
        if let toolName {
            let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let dotLeaf = lower.split(whereSeparator: { $0 == "." || $0 == ":" }).last.map(String.init) ?? lower
            let leaf = dotLeaf.components(separatedBy: "__").last ?? dotLeaf
            if nonShellFileToolLeaves.contains(leaf) {
                return false
            }
        }

        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var nonEmptyRaw: [String] = []
        for line in rawLines {
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                nonEmptyRaw.append(line)
            }
        }
        guard !nonEmptyRaw.isEmpty else { return false }

        var sawExitOne = false
        var startIndex = 0
        let firstTrimmed = nonEmptyRaw[0].trimmingCharacters(in: .whitespaces)
        let plainHeader = firstTrimmed.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        let lowerHeader = plainHeader.lowercased()
        if lowerHeader == "tool error" || lowerHeader.hasPrefix("tool error ·") ||
            lowerHeader == "tool result" || lowerHeader.hasPrefix("tool result ·") {
            if let headerExit = parseHeaderExitCode(from: plainHeader) {
                if headerExit != 1 { return false }
                sawExitOne = true
            }
            startIndex = 1
        }

        var payloadLines: [String] = []
        for raw in nonEmptyRaw[startIndex...] {
            var unquoted = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            let leadTrimmed = unquoted.trimmingCharacters(in: .whitespaces)
            if leadTrimmed.hasPrefix(">") {
                unquoted = leadTrimmed
                while unquoted.hasPrefix(">") {
                    unquoted.removeFirst()
                    if unquoted.hasPrefix(" ") {
                        unquoted.removeFirst()
                    }
                }
            }
            let trimmed = unquoted.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if isEnvelopeNoiseOrNoOutputLine(trimmed) { continue }
            if trimmed.hasPrefix("… (+") && trimmed.hasSuffix("more lines)") { continue }
            if let code = parseShellExitStatusLine(trimmed) {
                if code != 1 { return false }
                sawExitOne = true
                continue
            }
            payloadLines.append(unquoted)
        }

        guard sawExitOne else { return false }
        if payloadLines.isEmpty {
            return true
        }
        return isBenignDiffPayload(payloadLines)
    }

    private static func isFatalNonHunkDiffLine(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        for prefix in [
            "diff: ", "cmp: ", "error:", "error[", "fatal:", "bash:", "sh:", "zsh:",
            "traceback (most recent call last):", "assertionerror", "failed", "thread '"
        ] {
            if lower.hasPrefix(prefix) { return true }
        }
        return lower.contains(" panicked at ")
            || lower.contains(": command not found")
            || lower.contains(": no such file or directory")
            || lower.contains(": permission denied")
    }

    private static func isBriefDiffOrCmpLine(_ trimmed: String) -> Bool {
        if (trimmed.hasPrefix("Files ") || trimmed.hasPrefix("Binary files ")) && trimmed.hasSuffix(" differ") {
            return true
        }
        if trimmed.hasPrefix("Only in ") && trimmed.contains(": ") {
            return true
        }
        return (trimmed.contains(" differ: byte ") || trimmed.contains(" differ: char ")) && trimmed.contains(", line ")
    }

    private static func isBenignDiffPayload(_ lines: [String]) -> Bool {
        var sawMinusHeader = false
        var sawPlusHeader = false
        var sawUnifiedHunk = false
        var inHunk = false
        var allBriefOrCmp = true
        var nonEmptyCount = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("--- ") || trimmed.hasPrefix("--- ") {
                sawMinusHeader = true
                sawPlusHeader = false
                inHunk = false
                allBriefOrCmp = false
                nonEmptyCount += 1
                continue
            }
            if sawMinusHeader && (line.hasPrefix("+++ ") || trimmed.hasPrefix("+++ ")) {
                sawPlusHeader = true
                inHunk = false
                allBriefOrCmp = false
                nonEmptyCount += 1
                continue
            }
            if sawMinusHeader && sawPlusHeader &&
                trimmed.hasPrefix("@@ -") && trimmed.contains(" +") && trimmed.contains(" @@") {
                sawUnifiedHunk = true
                inHunk = true
                allBriefOrCmp = false
                nonEmptyCount += 1
                continue
            }
            if inHunk {
                if line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix(" ") || trimmed.hasPrefix("\\ No newline") {
                    continue
                }
                inHunk = false
            }
            if trimmed.isEmpty { continue }
            nonEmptyCount += 1
            if isFatalNonHunkDiffLine(trimmed) {
                return false
            }
            if !isBriefDiffOrCmpLine(trimmed) {
                allBriefOrCmp = false
            }
        }
        return nonEmptyCount > 0 && (sawUnifiedHunk || allBriefOrCmp)
    }

    private static func extractHeaderSuffix(_ header: String, prefix: String) -> String? {
        let rest = String(header.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: " ·:-\t"))
        return rest.isEmpty ? nil : rest
    }

    private static func parseHeaderExitCode(from plainHeader: String) -> Int? {
        let lower = plainHeader.lowercased()
        guard let range = lower.range(of: "exit ") else { return nil }
        let tail = lower[range.upperBound...].trimmingCharacters(in: .whitespaces)
        let token = tail.prefix { $0 == "-" || $0.isNumber }
        return Int(token)
    }

    private static func isEnvelopeNoiseOrNoOutputLine(_ line: String) -> Bool {
        if line.hasPrefix("Created At:") || line.hasPrefix("Completed At:") || line == "Command output:" {
            return true
        }
        switch line.lowercased() {
        case "(no output)", "[no output]", "no output", "no output.",
             "no output from the command.", "(no content)", "[no content]":
            return true
        default:
            return false
        }
    }

    private static func parseShellExitStatusLine(_ rawLine: String) -> Int? {
        var line = rawLine.trimmingCharacters(in: .whitespaces)
        for trailing in [
            "(No output from the command.)",
            "(no output from the command.)",
            "(no output)",
            "(No output)"
        ] {
            if line.hasSuffix(trailing) {
                line = String(line.dropLast(trailing.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        if line.hasSuffix(".") {
            line.removeLast()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        let lower = line.lowercased()
        for prefix in [
            "command exited with code ",
            "command failed with exit code ",
            "process exited with code ",
            "exit code: ",
            "exit code "
        ] {
            if lower.hasPrefix(prefix) {
                let rest = lower.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if let code = Int(rest) {
                    return code
                }
            }
        }
        return nil
    }

    private static func trailingBody(_ rows: [String], from headerIndex: Int) -> [String] {
        var body = Array(rows[(headerIndex + 1)...])
        while body.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeFirst() }
        while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
        return body
    }

    private static func summary(
        _ kind: Kind,
        title: String,
        body: [String],
        fallbackPreview: String? = nil
    ) -> ToolOutputSummary {
        let bodyText = body.joined(separator: "\n")
        let nonEmptyLines = body.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let chosenLine: String? = {
            if kind == .error {
                if let diagnostic = nonEmptyLines.first(where: { raw in
                    let clean = previewLine(raw).lowercased()
                    return diagnosticErrorMarkers.contains(where: { clean.contains($0) })
                }) {
                    return diagnostic
                }
            }
            return nonEmptyLines.first
        }()
        let preview = chosenLine.map { previewLine($0) } ?? fallbackPreview ?? "No output"
        return ToolOutputSummary(kind: kind, title: title, preview: preview,
                                 lineCount: max(body.count, 1),
                                 byteCount: bodyText.utf8.count)
    }

    private static func previewLine(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        while value.hasPrefix(">") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        value = value.replacingOccurrences(of: "**", with: "")
        value = value.replacingOccurrences(of: "`", with: "")
        let limit = ActivityContentPolicy.previewCharacterLimit
        if value.count > limit { value = String(value.prefix(limit)) + "…" }
        return value
    }
}

public struct ActivityPage: Codable, Sendable {
    public let schemaVersion: String
    public let taskRef: String
    public let executionRef: String
    public let observedAt: String
    public let source: String
    public let availability: String
    public let reason: String?
    public let items: [ActivityMessage]
    public let nextCursor: String?
    public let olderCursor: String?
    public let hasMore: Bool
    /// Optional attach metadata the unified engine adds to the activity envelope.
    public var executionMode: String? = nil
    public var tmuxSession: String? = nil
}

/// Optional read capability: synthetic/status-only sources explicitly lack a native feed.
public protocol ActivityServing: Sendable {
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage
    func activityStream(_ ref: String, execution: String, after: String?) async -> AsyncThrowingStream<ActivityPage, Error>?
}

public extension ActivityServing {
    func activityStream(_ ref: String, execution: String, after: String?) async -> AsyncThrowingStream<ActivityPage, Error>? {
        nil
    }
}

// MARK: - Task Plan & Step Progress (agy CLI / TodoWrite model)

enum PlanStepStatus: String, Equatable, Sendable {
    case completed
    case inProgress
    case pending
}

struct PlanStepItem: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
    let status: PlanStepStatus
}

struct TaskPlanSnapshot: Equatable, Sendable {
    let steps: [PlanStepItem]
    let isPartial: Bool

    var completedCount: Int {
        steps.filter { $0.status == .completed }.count
    }

    var totalCount: Int {
        steps.count
    }

    var activeStep: PlanStepItem? {
        steps.first(where: { $0.status == .inProgress })
            ?? steps.first(where: { $0.status == .pending })
    }

    var progressFractionText: String {
        "\(completedCount)/\(totalCount)\(isPartial ? "+" : "") steps"
    }

    /// When a turn completes cleanly (`PASS`), any final step left `inProgress` at exit
    /// (because the agent emitted its final answer right after finishing the last step)
    /// resolves to `.completed`.
    func resolved(turnCompletedCleanly: Bool) -> TaskPlanSnapshot {
        guard turnCompletedCleanly, !isPartial else { return self }
        let hasRemainingPending = steps.contains { $0.status == .pending }
        guard !hasRemainingPending else { return self }
        let mapped = steps.map { item in
            item.status == .inProgress
                ? PlanStepItem(id: item.id, title: item.title, status: .completed)
                : item
        }
        return TaskPlanSnapshot(steps: mapped, isPartial: false)
    }
}

enum TaskPlanParser {
    private static let planToolNames: Set<String> = [
        "update_steps", "todowrite", "todo_write", "update_plan"
    ]

    static func parse(_ rawText: String) -> TaskPlanSnapshot? {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let firstIdx = lines.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }

        let header = lines[firstIdx].trimmingCharacters(in: .whitespaces)
        let plainHeader = header
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)

        // 1. Structured `**Plan** · X/Y steps` block emitted by upgraded `projection.rs`
        if plainHeader == "Plan" || plainHeader.hasPrefix("Plan ·") || plainHeader.hasPrefix("Plan:") {
            var steps: [PlanStepItem] = []
            for rawLine in lines[(firstIdx + 1)...] {
                var line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix(">") {
                    line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                guard line.hasPrefix("- [") || line.hasPrefix("* [") else { continue }
                let rest = String(line.dropFirst(3))
                guard let closeIdx = rest.firstIndex(of: "]") else { continue }
                let marker = String(rest[..<closeIdx]).trimmingCharacters(in: .whitespaces).lowercased()
                let title = String(rest[rest.index(after: closeIdx)...])
                    .trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty else { continue }
                let status: PlanStepStatus
                switch marker {
                case "x", "✓", "done":
                    status = .completed
                case "/", "~", ">", "•", "●":
                    status = .inProgress
                default:
                    status = .pending
                }
                steps.append(PlanStepItem(id: steps.count, title: title, status: status))
            }
            return steps.isEmpty ? nil : TaskPlanSnapshot(steps: steps, isPartial: false)
        }

        // 2. Legacy `**Tool · update_steps**` / `**Tool · TodoWrite**` JSON snippet
        //    (including 180-char truncated JSON payloads before engine restart)
        let lowerHeader = plainHeader.lowercased()
        guard lowerHeader.hasPrefix("tool ·") || lowerHeader.hasPrefix("tool:") else { return nil }
        let rawName = plainHeader
            .components(separatedBy: CharacterSet(charactersIn: "·:"))
            .dropFirst()
            .joined(separator: ":")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        let leaf = rawName
            .components(separatedBy: CharacterSet(charactersIn: ".:"))
            .last?
            .components(separatedBy: "__")
            .last ?? rawName
        guard planToolNames.contains(leaf) else { return nil }

        let bodyLines = lines[(firstIdx + 1)...].compactMap { raw -> String? in
            var s = raw.trimmingCharacters(in: .whitespaces)
            while s.hasPrefix(">") {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            }
            return s.isEmpty ? nil : s
        }
        let body = bodyLines.joined(separator: "\n")
        guard !body.isEmpty else { return nil }
        return parseJSONPlan(body)
    }

    private static func parseJSONPlan(_ rawBody: String) -> TaskPlanSnapshot? {
        let wasClipped = rawBody.hasSuffix("…")
        let candidate = wasClipped ? String(rawBody.dropLast()) : rawBody

        if let data = candidate.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) {
            if let dict = root as? [String: Any] {
                for key in ["steps", "todos", "plan", "items"] {
                    if let arr = dict[key] as? [[String: Any]] {
                        let steps = extractSteps(from: arr)
                        if !steps.isEmpty {
                            return TaskPlanSnapshot(steps: steps, isPartial: false)
                        }
                    }
                }
            } else if let arr = root as? [[String: Any]] {
                let steps = extractSteps(from: arr)
                if !steps.isEmpty {
                    return TaskPlanSnapshot(steps: steps, isPartial: false)
                }
            }
        }

        // Partial JSON recovery: extract every balanced inner `{ ... }` step object
        let innerObjects = extractCompleteStepObjects(from: candidate)
        let steps = extractSteps(from: innerObjects)
        guard !steps.isEmpty else { return nil }
        return TaskPlanSnapshot(steps: steps, isPartial: true)
    }

    private static func extractSteps(from dicts: [[String: Any]]) -> [PlanStepItem] {
        var steps: [PlanStepItem] = []
        for dict in dicts {
            let title = ["title", "content", "step", "label", "description"]
                .compactMap { dict[$0] as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
            guard let title else { continue }
            let rawStatus = ((dict["status"] as? String) ?? (dict["state"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let status: PlanStepStatus
            switch rawStatus {
            case "completed", "done", "passed", "finished":
                status = .completed
            case "in_progress", "in-progress", "running", "active", "current", "working":
                status = .inProgress
            default:
                if (dict["completed"] as? Bool) == true || (dict["done"] as? Bool) == true {
                    status = .completed
                } else {
                    status = .pending
                }
            }
            steps.append(PlanStepItem(id: steps.count, title: title, status: status))
        }
        return steps
    }

    private static func extractCompleteStepObjects(from text: String) -> [[String: Any]] {
        var results: [[String: Any]] = []
        let chars = Array(text)
        var inString = false
        var escaped = false
        var stack: [Int] = []

        for (i, ch) in chars.enumerated() {
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                inString = true
            } else if ch == "{" {
                stack.append(i)
            } else if ch == "}", let start = stack.popLast() {
                let slice = String(chars[start...i])
                if let data = slice.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   obj["steps"] == nil, obj["todos"] == nil, obj["plan"] == nil {
                    results.append(obj)
                }
            }
        }
        return results
    }
}

// MARK: - agy-CLI-style Execution Timeline & Coalesced Action Feed

enum ExecutionStepKind: Equatable, Sendable {
    case thinking, read, search, edit, command, tool, plan, result, error

    var symbol: String {
        switch self {
        case .thinking: return "brain"
        case .read: return "doc.text"
        case .search: return "magnifyingglass"
        case .edit: return "pencil"
        case .command: return "terminal"
        case .tool: return "wrench.and.screwdriver"
        case .plan: return "checklist"
        case .result: return "text.alignleft"
        case .error: return "exclamationmark.triangle"
        }
    }
}

struct ExecutionStep: Identifiable, Equatable, Sendable {
    let id: String
    let kind: ExecutionStepKind
    let title: String
    let detail: String?
    let rawText: String
    let date: Date?
    var durationSeconds: Double? = nil
}

enum ExecutionActionCategory: Equatable, Sendable {
    case explore
    case search
    case command
    case edit
    case tool
    case error
}

enum ExecutionFeedRow: Identifiable, Equatable, Sendable {
    case thought(id: String, durationText: String?, summary: String)
    case action(
        id: String,
        category: ExecutionActionCategory,
        verb: String,
        countLabel: String?,
        detail: String?,
        rawCount: Int
    )

    var id: String {
        switch self {
        case .thought(let id, _, _): return "th:\(id)"
        case .action(let id, _, _, _, _, _): return "ac:\(id)"
        }
    }

    var isThought: Bool {
        if case .thought = self { return true }
        return false
    }
}

struct FoldedExecutionFeed: Equatable, Sendable {
    let headRows: [ExecutionFeedRow]
    let hiddenSummary: String?
    let tailRows: [ExecutionFeedRow]
    let allRows: [ExecutionFeedRow]
}

struct ExecutionActivityGroup: Identifiable, Equatable, Sendable {
    let id: String
    var steps: [ExecutionStep]
    var latestPlan: TaskPlanSnapshot? = nil
    var startedAt: Date?
    var endedAt: Date?
    var precomputedFoldedFeed: FoldedExecutionFeed? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id &&
            lhs.steps == rhs.steps &&
            lhs.latestPlan == rhs.latestPlan &&
            lhs.startedAt == rhs.startedAt &&
            lhs.endedAt == rhs.endedAt
    }

    mutating func prepareDisplayCache() {
        precomputedFoldedFeed = computeFoldedFeed()
    }

    var readCount: Int { steps.filter { $0.kind == .read || $0.kind == .search }.count }
    var editCount: Int { steps.filter { $0.kind == .edit }.count }
    var commandCount: Int { steps.filter { $0.kind == .command }.count }
    var otherToolCount: Int { steps.filter { $0.kind == .tool }.count }
    var errorCount: Int { steps.filter { $0.kind == .error }.count }

    var latestActionLabel: String {
        if let lastAction = steps.last(where: { $0.kind != .result && $0.kind != .plan }) {
            return lastAction.title
        }
        return steps.last?.title ?? "执行任务"
    }

    var summaryLine: String {
        var parts: [String] = []
        if readCount > 0 { parts.append("读取 \(readCount) 个文件") }
        if editCount > 0 { parts.append("修改 \(editCount) 个文件") }
        if commandCount > 0 { parts.append("执行 \(commandCount) 条命令") }
        if otherToolCount > 0 { parts.append("调用 \(otherToolCount) 次工具") }
        if errorCount > 0 { parts.append("\(errorCount) 项异常") }
        if parts.isEmpty {
            return "执行 \(max(steps.count, 1)) 项操作"
        }
        return parts.joined(separator: " · ")
    }

    var durationText: String? {
        guard let start = startedAt, let end = endedAt else { return nil }
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        guard seconds > 0 else { return nil }
        if seconds < 60 { return "\(seconds) 秒" }
        let mins = seconds / 60
        let rem = seconds % 60
        return rem == 0 ? "\(mins) 分" : "\(mins) 分 \(rem) 秒"
    }

    /// Coalesces consecutive fine-grained steps into `agy` CLI's clean visual bullets:
    /// `○ Thought for 19.8s (...)`, `● Explored 1 file (AGENTS.md)`, `● Ran 2 commands (...)`.
    var feedRows: [ExecutionFeedRow] {
        var rows: [ExecutionFeedRow] = []

        var runKind: ExecutionStepKind? = nil
        var runID: String = ""
        var runDetails: [String] = []
        var runCount: Int = 0

        func flushActionRun() {
            guard let kind = runKind, runCount > 0 else { return }
            defer {
                runKind = nil
                runID = ""
                runDetails = []
                runCount = 0
            }
            let nonEmpty = uniquePreservingOrder(runDetails.filter { !$0.isEmpty })
            switch kind {
            case .read:
                let countLabel = runCount == 1 ? "1 file" : "\(runCount) files"
                let detail = nonEmpty.isEmpty ? nil : nonEmpty.prefix(3).joined(separator: " · ")
                rows.append(.action(
                    id: runID,
                    category: .explore,
                    verb: "Explored",
                    countLabel: countLabel,
                    detail: detail,
                    rawCount: runCount
                ))
            case .search:
                let countLabel = runCount == 1 ? nil : "\(runCount) searches"
                let detail: String? = {
                    if !nonEmpty.isEmpty {
                        return nonEmpty.prefix(3).map { Self.clip($0, limit: runCount == 1 ? 84 : 42) }.joined(separator: " · ")
                    }
                    return runCount == 1 ? "codebase" : nil
                }()
                rows.append(.action(
                    id: runID,
                    category: .search,
                    verb: "Searched",
                    countLabel: countLabel,
                    detail: detail,
                    rawCount: runCount
                ))
            case .command:
                if runCount == 1 {
                    if let first = nonEmpty.first {
                        rows.append(.action(
                            id: runID,
                            category: .command,
                            verb: "Ran",
                            countLabel: nil,
                            detail: Self.clip(first, limit: 92),
                            rawCount: 1
                        ))
                    } else {
                        rows.append(.action(
                            id: runID,
                            category: .command,
                            verb: "Ran",
                            countLabel: "1 command",
                            detail: nil,
                            rawCount: 1
                        ))
                    }
                } else {
                    let detail = nonEmpty.isEmpty
                        ? nil
                        : nonEmpty.prefix(3).map { Self.clip($0, limit: 38) }.joined(separator: " · ")
                    rows.append(.action(
                        id: runID,
                        category: .command,
                        verb: "Ran",
                        countLabel: "\(runCount) commands",
                        detail: detail,
                        rawCount: runCount
                    ))
                }
            case .edit:
                let countLabel = runCount == 1 ? "1 file" : "\(runCount) files"
                let detail = nonEmpty.isEmpty ? nil : nonEmpty.prefix(3).joined(separator: " · ")
                rows.append(.action(
                    id: runID,
                    category: .edit,
                    verb: "Edited",
                    countLabel: countLabel,
                    detail: detail,
                    rawCount: runCount
                ))
            case .tool:
                if runCount == 1 {
                    let label = nonEmpty.first ?? "1 tool"
                    rows.append(.action(
                        id: runID,
                        category: .tool,
                        verb: "Used",
                        countLabel: label,
                        detail: nil,
                        rawCount: 1
                    ))
                } else {
                    let detail = nonEmpty.isEmpty ? nil : nonEmpty.prefix(3).joined(separator: " · ")
                    rows.append(.action(
                        id: runID,
                        category: .tool,
                        verb: "Used",
                        countLabel: "\(runCount) tools",
                        detail: detail,
                        rawCount: runCount
                    ))
                }
            case .error:
                if runCount == 1 {
                    rows.append(.action(
                        id: runID,
                        category: .error,
                        verb: "Error",
                        countLabel: nil,
                        detail: nonEmpty.first.map { Self.clip($0, limit: 96) },
                        rawCount: 1
                    ))
                } else {
                    let detail = nonEmpty.isEmpty
                        ? nil
                        : nonEmpty.prefix(2).map { Self.clip($0, limit: 46) }.joined(separator: " · ")
                    rows.append(.action(
                        id: runID,
                        category: .error,
                        verb: "\(runCount) errors",
                        countLabel: nil,
                        detail: detail,
                        rawCount: runCount
                    ))
                }
            default:
                break
            }
        }

        var pendingThoughtID: String? = nil
        var pendingThoughtSummary: String = ""
        var pendingThoughtDuration: Double = 0

        func flushThought() {
            guard let id = pendingThoughtID, !pendingThoughtSummary.isEmpty else {
                pendingThoughtID = nil
                pendingThoughtSummary = ""
                pendingThoughtDuration = 0
                return
            }
            let durText: String? = pendingThoughtDuration >= 1.0
                ? String(format: "%.1fs", pendingThoughtDuration)
                : nil
            rows.append(.thought(id: id, durationText: durText, summary: pendingThoughtSummary))
            pendingThoughtID = nil
            pendingThoughtSummary = ""
            pendingThoughtDuration = 0
        }

        for step in steps {
            switch step.kind {
            case .result, .plan:
                continue
            case .thinking:
                flushActionRun()
                if pendingThoughtID == nil {
                    pendingThoughtID = step.id
                }
                if let detail = step.detail, !detail.isEmpty {
                    pendingThoughtSummary = detail
                } else if !step.title.isEmpty {
                    pendingThoughtSummary = step.title
                }
                if let d = step.durationSeconds, d > 0 {
                    pendingThoughtDuration += d
                }
            case .read, .search, .command, .edit, .tool, .error:
                flushThought()
                let effectiveDetail: String? = {
                    if step.kind == .error {
                        return step.detail?.isEmpty == false ? step.detail : step.title
                    }
                    return step.detail
                }()
                if runKind == step.kind {
                    runCount += 1
                    if let d = effectiveDetail, !d.isEmpty {
                        runDetails.append(d)
                    }
                } else {
                    flushActionRun()
                    runKind = step.kind
                    runID = step.id
                    runCount = 1
                    if let d = effectiveDetail, !d.isEmpty {
                        runDetails = [d]
                    } else {
                        runDetails = []
                    }
                }
            }
        }

        flushThought()
        flushActionRun()
        return rows
    }

    /// Returns precomputed middle folding when available so scrolling never re-allocates
    /// or re-clips execution step strings.
    var foldedFeed: FoldedExecutionFeed {
        if let precomputedFoldedFeed { return precomputedFoldedFeed }
        return computeFoldedFeed()
    }

    private func computeFoldedFeed() -> FoldedExecutionFeed {
        let all = feedRows
        let headCount = (all.first?.isThought == true) ? 3 : 2
        let tailCount = 2
        guard all.count > headCount + tailCount + 1 else {
            return FoldedExecutionFeed(headRows: all, hiddenSummary: nil, tailRows: [], allRows: all)
        }
        let head = Array(all.prefix(headCount))
        let tail = Array(all.suffix(tailCount))
        let middle = Array(all[headCount..<(all.count - tailCount)])

        var reads = 0
        var searches = 0
        var commands = 0
        var edits = 0
        var tools = 0
        var errors = 0
        var thoughts = 0

        for item in middle {
            switch item {
            case .thought:
                thoughts += 1
            case .action(_, let category, _, _, _, let rawCount):
                switch category {
                case .explore: reads += rawCount
                case .search: searches += rawCount
                case .command: commands += rawCount
                case .edit: edits += rawCount
                case .tool: tools += rawCount
                case .error: errors += rawCount
                }
            }
        }

        var parts: [String] = []
        let totalReads = reads + searches
        if totalReads > 0 { parts.append("\(totalReads) read\(totalReads == 1 ? "" : "s")") }
        if commands > 0 { parts.append("\(commands) command\(commands == 1 ? "" : "s")") }
        if edits > 0 { parts.append("\(edits) edit\(edits == 1 ? "" : "s")") }
        if tools > 0 { parts.append("\(tools) tool\(tools == 1 ? "" : "s")") }
        if errors > 0 { parts.append("\(errors) error\(errors == 1 ? "" : "s")") }

        let totalActions = max(middle.count, totalReads + commands + edits + tools + errors + thoughts)
        let summary = parts.isEmpty
            ? "… \(totalActions) more actions …"
            : "… \(totalActions) more actions (\(parts.joined(separator: ", "))) …"

        return FoldedExecutionFeed(
            headRows: head,
            hiddenSummary: summary,
            tailRows: tail,
            allRows: all
        )
    }

    private func uniquePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    private static func clip(_ text: String, limit: Int) -> String {
        let single = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > limit else { return single }
        return String(single.prefix(max(1, limit - 1))) + "…"
    }
}

enum ChatTranscriptEntry: Identifiable, Equatable {
    case user(id: String, text: String, date: Date?)
    case executionGroup(ExecutionActivityGroup)
    case assistant(id: String, text: String, prepared: MarkdownContent?, date: Date?, isFinal: Bool, truncated: Bool)

    var id: String {
        switch self {
        case .user(let id, _, _): return "u:\(id)"
        case .executionGroup(let group): return "g:\(group.id)"
        case .assistant(let id, _, _, _, _, _): return "a:\(id)"
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.user(lId, lText, lDate), .user(rId, rText, rDate)):
            return lId == rId && lText == rText && lDate == rDate
        case let (.executionGroup(lGroup), .executionGroup(rGroup)):
            return lGroup == rGroup
        case let (.assistant(lId, lText, _, lDate, lFinal, lTrunc), .assistant(rId, rText, _, rDate, rFinal, rTrunc)):
            return lId == rId && lText == rText && lDate == rDate && lFinal == rFinal && lTrunc == rTrunc
        default:
            return false
        }
    }
}

enum QuestionToolParser {
    private static let questionToolNames: Set<String> = [
        "askuserquestion", "ask_user_question",
        "ask_question", "askquestion",
        "ask_questions", "askquestions",
        "loop_ask_user"
    ]

    static func isQuestionToolName(_ rawName: String?) -> Bool {
        guard let rawName else { return false }
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let dotLeaf = lower.components(separatedBy: CharacterSet(charactersIn: ".:")).last ?? lower
        let leaf = dotLeaf.components(separatedBy: "__").last ?? dotLeaf
        return questionToolNames.contains(leaf)
    }

    static func parse(_ msg: ActivityMessage) -> PendingQuestion? {
        if let itemType = msg.itemType, itemType != "tool_call" {
            return nil
        }
        let normalized = msg.text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let firstIdx = lines.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }

        let plainHeader = lines[firstIdx]
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)

        var matchedTool = isQuestionToolName(msg.toolName)
        if !matchedTool {
            let lowerHeader = plainHeader.lowercased()
            if lowerHeader.hasPrefix("tool ·") || lowerHeader.hasPrefix("tool:") {
                let headerTool = plainHeader
                    .components(separatedBy: CharacterSet(charactersIn: "·:"))
                    .dropFirst()
                    .joined(separator: ":")
                    .trimmingCharacters(in: .whitespaces)
                matchedTool = isQuestionToolName(headerTool)
            }
        }
        guard matchedTool else { return nil }

        let bodyLines = lines[(firstIdx + 1)...].compactMap { raw -> String? in
            var s = raw.trimmingCharacters(in: .whitespaces)
            while s.hasPrefix(">") {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            }
            return s.isEmpty ? nil : s
        }
        var candidate = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        let wasClipped = candidate.hasSuffix("…")
        if wasClipped {
            candidate.removeLast()
        }
        guard let data = candidate.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return buildPendingQuestion(from: dict, toolUseId: msg.toolUseId ?? msg.id, truncated: wasClipped)
    }

    private static func parseOptions(_ raw: Any?) -> [PendingQuestionOption] {
        guard let arr = raw as? [Any] else { return [] }
        var result: [PendingQuestionOption] = []
        for elem in arr {
            if let str = elem as? String {
                let label = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    result.append(PendingQuestionOption(label: label, description: nil))
                }
            } else if let obj = elem as? [String: Any] {
                let label = ["label", "text", "title", "value"]
                    .compactMap { obj[$0] as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty })
                guard let label else { continue }
                let desc = ["description", "detail"]
                    .compactMap { obj[$0] as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty })
                result.append(PendingQuestionOption(label: label, description: desc))
            }
        }
        return result
    }

    private static func parseMultiSelect(_ dict: [String: Any]) -> Bool {
        for key in ["multiSelect", "multi_select", "is_multi_select", "isMultiSelect"] {
            if let flag = dict[key] as? Bool { return flag }
        }
        return false
    }

    private static func parseQuestionItem(_ dict: [String: Any]) -> PendingQuestionItem? {
        let prompt = ["question", "prompt", "title"]
            .compactMap { dict[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let header = (dict["header"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHeader = (header?.isEmpty == false) ? header : nil
        let options = parseOptions(dict["options"])
        guard !prompt.isEmpty || !options.isEmpty else { return nil }
        return PendingQuestionItem(
            question: prompt,
            header: cleanHeader,
            options: options,
            multiSelect: parseMultiSelect(dict)
        )
    }

    private static func buildPendingQuestion(
        from dict: [String: Any],
        toolUseId: String?,
        truncated: Bool
    ) -> PendingQuestion? {
        var items: [PendingQuestionItem] = []
        if let rawList = dict["questions"] as? [[String: Any]] {
            items = rawList.compactMap(parseQuestionItem)
        }
        if items.isEmpty, let single = parseQuestionItem(dict) {
            items = [single]
        }
        guard let first = items.first else { return nil }
        return PendingQuestion(
            toolUseId: toolUseId,
            question: first.question,
            header: first.header,
            options: first.options,
            multiSelect: first.multiSelect,
            questions: items,
            truncated: truncated,
            source: "activity_tool_call"
        )
    }
}

struct ChatTranscriptSnapshot: Equatable {
    let entries: [ChatTranscriptEntry]
    let liveThinking: Bool
    let latestPlan: TaskPlanSnapshot?
    let liveActivityLabel: String
    var livePendingQuestion: PendingQuestion? = nil
}

enum ChatTranscriptBuilder {
    private enum Role {
        case noise(injectedPromptBytes: Int?)
        case thinking(String)
        case plan(TaskPlanSnapshot)
        case question(PendingQuestion)
        case user(String)
        case tool(ExecutionStepKind, title: String, detail: String?)
        case assistant(String, isFinal: Bool)
    }

    static func isPlanMessage(_ msg: ActivityMessage) -> Bool {
        if let itemType = msg.itemType, itemType != "tool_call" {
            return false
        }
        let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return TaskPlanParser.parse(trimmed) != nil
    }

    static func isQuestionMessage(_ msg: ActivityMessage) -> Bool {
        QuestionToolParser.parse(msg) != nil
    }

    static func isEphemeralExecutionMessage(_ msg: ActivityMessage, includePlan: Bool) -> Bool {
        if containsXMLNoiseMarker(msg.text) {
            return true
        }
        // Structured contract fast path: actionable errors, user prompts, assistant
        // prose, and final results are never evicted; empty-output `exit 1` probes remain ephemeral.
        if let itemType = msg.itemType {
            if msg.isEffectiveError { return false }
            switch itemType {
            case "message", "result", "error":
                return false
            case "reasoning", "tool_result":
                return true
            case "tool_call":
                if isPlanMessage(msg) || isQuestionMessage(msg) {
                    return includePlan
                }
                return true
            case "status":
                return msg.ephemeral ?? true
            default:
                return msg.ephemeral ?? false
            }
        }
        let lowerKind = msg.kind.lowercased()
        if lowerKind == "result" || lowerKind == "user" || lowerKind == "prompt" {
            return false
        }
        let role = classify(
            msg,
            expectUserPrompt: false,
            expectedInjectedBytes: nil,
            knownPrompt: nil,
            normalizedKnownPrompt: nil
        )
        switch role {
        case .thinking, .tool:
            return true
        case .plan, .question:
            return includePlan
        case .noise, .user, .assistant:
            return false
        }
    }

    static func isAssistantProseMessage(_ msg: ActivityMessage, knownPrompt: String? = nil) -> Bool {
        if let itemType = msg.itemType {
            if itemType == "result" { return true }
            if itemType == "message" && msg.role == "assistant" { return true }
            return false
        }
        let lowerKind = msg.kind.lowercased()
        if lowerKind == "result" { return true }
        if lowerKind == "user" || lowerKind == "prompt" { return false }
        let cleanKnown = knownPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normKnown = cleanKnown.map(normalizeForDedup)
        let role = classify(
            msg,
            expectUserPrompt: false,
            expectedInjectedBytes: nil,
            knownPrompt: cleanKnown,
            normalizedKnownPrompt: normKnown
        )
        if case .assistant = role { return true }
        return false
    }

    static func build(
        from messages: [ActivityMessage],
        knownUserPrompt: String? = nil,
        defaultPromptDate: Date? = nil,
        isTerminal: Bool = false
    ) -> ChatTranscriptSnapshot {
        let cleanKnownPrompt = knownUserPrompt?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKnownPrompt = cleanKnownPrompt.map(normalizeForDedup)

        var entries: [ChatTranscriptEntry] = []
        var pendingGroup: ExecutionActivityGroup?
        var pendingAssistant: (id: String, text: String, prepared: MarkdownContent?, date: Date?, isFinal: Bool, truncated: Bool)?
        var lastWasThinking = false
        var latestPlan: TaskPlanSnapshot? = nil
        var livePendingQuestion: PendingQuestion? = nil
        var activeQuestionToolUseID: String? = nil
        var questionToolUseIDs: Set<String> = []
        var liveActivityLabel = "Starting session..."
        var expectedInjectedBytes: Int? = nil
        var expectUserPromptNext = false

        func stampLastThinkingDuration(until nextDate: Date?) {
            guard let nextDate, var group = pendingGroup,
                  let idx = group.steps.indices.last,
                  group.steps[idx].kind == .thinking,
                  group.steps[idx].durationSeconds == nil,
                  let start = group.steps[idx].date else { return }
            let delta = nextDate.timeIntervalSince(start)
            if delta >= 0.8 && delta <= 600 {
                group.steps[idx].durationSeconds = delta
                pendingGroup = group
            }
        }

        func appendStep(_ step: ExecutionStep) {
            if var group = pendingGroup {
                group.steps.append(step)
                group.latestPlan = latestPlan
                if group.startedAt == nil { group.startedAt = step.date }
                if let d = step.date { group.endedAt = d }
                pendingGroup = group
            } else {
                pendingGroup = ExecutionActivityGroup(
                    id: step.id,
                    steps: [step],
                    latestPlan: latestPlan,
                    startedAt: step.date,
                    endedAt: step.date
                )
            }
        }

        func flushGroup() {
            if var group = pendingGroup {
                if !group.steps.isEmpty {
                    group.latestPlan = latestPlan
                    group.prepareDisplayCache()
                    entries.append(.executionGroup(group))
                }
                pendingGroup = nil
            }
        }

        func flushAssistant() {
            if let a = pendingAssistant {
                entries.append(.assistant(id: a.id, text: a.text, prepared: a.prepared, date: a.date, isFinal: a.isFinal, truncated: a.truncated))
                pendingAssistant = nil
            }
        }

        for msg in messages {
            if msg.eventKind == "provider.tmux.input_injected" ||
                msg.eventKind == "provider.engine.input_received" ||
                msg.eventKind == "provider.engine.waiting_input_cleared" {
                livePendingQuestion = nil
                activeQuestionToolUseID = nil
            }
            if msg.itemType == "tool_result" {
                if let tid = msg.toolUseId, questionToolUseIDs.contains(tid) {
                    if activeQuestionToolUseID == nil || activeQuestionToolUseID == tid {
                        livePendingQuestion = nil
                        activeQuestionToolUseID = nil
                    }
                    continue
                }
                if livePendingQuestion != nil && (msg.toolUseId == nil || activeQuestionToolUseID == nil) {
                    livePendingQuestion = nil
                    activeQuestionToolUseID = nil
                }
            }

            let role = classify(
                msg,
                expectUserPrompt: expectUserPromptNext,
                expectedInjectedBytes: expectedInjectedBytes,
                knownPrompt: cleanKnownPrompt,
                normalizedKnownPrompt: normalizedKnownPrompt
            )
            switch role {
            case .noise(let injectedBytes):
                if let injectedBytes {
                    expectUserPromptNext = true
                    expectedInjectedBytes = injectedBytes > 0 ? injectedBytes : nil
                }
                continue
            case .thinking(let summary):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                livePendingQuestion = nil
                activeQuestionToolUseID = nil
                stampLastThinkingDuration(until: msg.date)
                flushAssistant()
                lastWasThinking = true
                liveActivityLabel = "Thinking..."
                appendStep(ExecutionStep(
                    id: msg.id,
                    kind: .thinking,
                    title: "Thinking",
                    detail: summary,
                    rawText: msg.text,
                    date: msg.date
                ))
            case .plan(let snapshot):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                stampLastThinkingDuration(until: msg.date)
                flushAssistant()
                lastWasThinking = false
                latestPlan = snapshot
                if livePendingQuestion == nil {
                    liveActivityLabel = "Updating plan..."
                }
                appendStep(ExecutionStep(
                    id: msg.id,
                    kind: .plan,
                    title: "Plan · \(snapshot.progressFractionText)",
                    detail: snapshot.activeStep?.title,
                    rawText: msg.text,
                    date: msg.date
                ))
            case .question(let parsedQuestion):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                stampLastThinkingDuration(until: msg.date)
                flushAssistant()
                lastWasThinking = false
                livePendingQuestion = parsedQuestion
                if let tid = parsedQuestion.toolUseId, !tid.isEmpty {
                    activeQuestionToolUseID = tid
                    questionToolUseIDs.insert(tid)
                }
                liveActivityLabel = "等待你的选择…"
            case .user(let text):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                livePendingQuestion = nil
                activeQuestionToolUseID = nil
                stampLastThinkingDuration(until: msg.date)
                lastWasThinking = false
                flushGroup()
                flushAssistant()
                let normUser = normalizeForDedup(text)
                let alreadyEmitted = entries.contains { entry in
                    if case .user(_, let existing, _) = entry {
                        return normalizeForDedup(existing) == normUser
                    }
                    return false
                }
                if !alreadyEmitted {
                    entries.append(.user(id: msg.id, text: text, date: msg.date ?? defaultPromptDate))
                }
                liveActivityLabel = "Waiting for response..."
            case .tool(let kind, let title, let detail):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                if kind == .result && livePendingQuestion != nil {
                    livePendingQuestion = nil
                    activeQuestionToolUseID = nil
                    continue
                }
                stampLastThinkingDuration(until: msg.date)
                lastWasThinking = false
                flushAssistant()
                if livePendingQuestion == nil {
                    switch kind {
                    case .command: liveActivityLabel = "Running command..."
                    case .read: liveActivityLabel = "Reading files..."
                    case .search: liveActivityLabel = "Searching codebase..."
                    case .edit: liveActivityLabel = "Editing files..."
                    case .tool: liveActivityLabel = "Running tool..."
                    case .result: liveActivityLabel = "Analyzing output..."
                    case .error: liveActivityLabel = "Handling error..."
                    case .thinking: liveActivityLabel = "Thinking..."
                    case .plan: liveActivityLabel = "Updating plan..."
                    }
                }
                appendStep(ExecutionStep(
                    id: msg.id,
                    kind: kind,
                    title: title,
                    detail: detail,
                    rawText: msg.text,
                    date: msg.date
                ))
            case .assistant(let rawText, let isFinal):
                expectUserPromptNext = false
                expectedInjectedBytes = nil
                livePendingQuestion = nil
                activeQuestionToolUseID = nil
                stampLastThinkingDuration(until: msg.date)
                lastWasThinking = false
                liveActivityLabel = isFinal ? "Completed" : "Generating response..."
                let text = isFinal ? stripResultBannerHeader(rawText) : rawText
                guard !text.isEmpty else { continue }
                let normNext = normalizeForDedup(text)
                if isFinal {
                    if var current = pendingAssistant {
                        let normCurrent = normalizeForDedup(current.text)
                        if normNext == normCurrent || normCurrent.hasSuffix(normNext) || normCurrent.contains(normNext) {
                            current.isFinal = true
                            current.date = msg.date ?? current.date
                            pendingAssistant = current
                            continue
                        } else if normNext.contains(normCurrent) {
                            current.text = text
                            current.prepared = nil
                            current.isFinal = true
                            current.date = msg.date ?? current.date
                            pendingAssistant = current
                            continue
                        }
                    } else if let lastIdx = entries.lastIndex(where: { if case .assistant = $0 { return true }; return false }),
                              case .assistant(let prevID, let prevText, _, let prevDate, _, let prevTrunc) = entries[lastIdx] {
                        let normPrev = normalizeForDedup(prevText)
                        if normNext == normPrev || normPrev.hasSuffix(normNext) || normPrev.contains(normNext) {
                            continue
                        } else if normNext.contains(normPrev) {
                            entries[lastIdx] = .assistant(
                                id: prevID,
                                text: text,
                                prepared: nil,
                                date: msg.date ?? prevDate,
                                isFinal: true,
                                truncated: prevTrunc || msg.truncated
                            )
                            continue
                        }
                    }
                }
                pendingGroup = nil
                entries.removeAll {
                    if case .executionGroup = $0 { return true }
                    return false
                }
                if var current = pendingAssistant {
                    let normCurrent = normalizeForDedup(current.text)
                    if normNext == normCurrent || normCurrent.hasSuffix(normNext) || normCurrent.contains(normNext) {
                        current.isFinal = current.isFinal || isFinal
                        current.date = msg.date ?? current.date
                        pendingAssistant = current
                    } else if normNext.hasPrefix(normCurrent) || normNext.contains(normCurrent) {
                        current.text = text
                        current.prepared = msg.formattedText
                        current.date = msg.date ?? current.date
                        current.isFinal = current.isFinal || isFinal
                        current.truncated = current.truncated || msg.truncated
                        pendingAssistant = current
                    } else {
                        flushAssistant()
                        pendingAssistant = (
                            id: msg.id,
                            text: text,
                            prepared: msg.formattedText,
                            date: msg.date,
                            isFinal: isFinal,
                            truncated: msg.truncated
                        )
                    }
                } else {
                    pendingAssistant = (
                        id: msg.id,
                        text: text,
                        prepared: msg.formattedText,
                        date: msg.date,
                        isFinal: isFinal,
                        truncated: msg.truncated
                    )
                }
            }
        }

        if isTerminal || pendingAssistant != nil {
            pendingGroup = nil
            entries.removeAll {
                if case .executionGroup = $0 { return true }
                return false
            }
            flushAssistant()
        } else {
            flushGroup()
        }

        // Ensure the turn's known user prompt always leads in a left-aligned user bubble
        // even when the provider (such as Agy hooks or Claude fast-path) does not echo `provider.user.message`.
        if let cleanKnownPrompt, !cleanKnownPrompt.isEmpty {
            let hasUserEntry = entries.contains {
                if case .user = $0 { return true }
                return false
            }
            if !hasUserEntry {
                let firstDate = defaultPromptDate ?? messages.first?.date
                entries.insert(.user(id: "turn_prompt", text: cleanKnownPrompt, date: firstDate), at: 0)
            }
        }

        return ChatTranscriptSnapshot(
            entries: entries,
            liveThinking: lastWasThinking,
            latestPlan: latestPlan,
            liveActivityLabel: liveActivityLabel,
            livePendingQuestion: isTerminal ? nil : livePendingQuestion
        )
    }

    private static func stripResultBannerHeader(_ raw: String) -> String {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let firstNonEmpty = lines.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return "" }
        let plainFirst = lines[firstNonEmpty]
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        if plainFirst == "result · completed" ||
            plainFirst == "result · pass" ||
            plainFirst == "result · failed" ||
            plainFirst == "result · cancelled" ||
            plainFirst.hasPrefix("result · completed ") ||
            plainFirst.hasPrefix("result · pass ") {
            return lines[(firstNonEmpty + 1)...]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeForDedup(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseInjectedBytes(from line: String) -> Int {
        let parts = line.components(separatedBy: "·")
        if let tail = parts.last?.trimmingCharacters(in: .whitespacesAndNewlines),
           let value = Int(tail), value > 0 {
            return value
        }
        return 0
    }

    private static func extractThinkingSummary(_ trimmed: String, summary: ToolOutputSummary?) -> String {
        if let preview = summary?.preview, !preview.isEmpty, preview != "No output" {
            return preview
        }
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }
        let firstPlain = lines[0].replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        if firstPlain.lowercased().hasPrefix("thinking") {
            let inline = String(firstPlain.dropFirst("thinking".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " :·-"))
            if !inline.isEmpty { return inline }
            return lines.dropFirst().joined(separator: " ")
        }
        return lines.joined(separator: " ")
    }

    private static let xmlNoiseMarkers: [String] = [
        "<command-name>", "<command-message>", "<command-args>",
        "<local-command-stdout>", "<local-command-caveat>", "<system-reminder>",
        "<task-notification>", "<SYSTEM_MESSAGE>", "<EPHEMERAL_MESSAGE>"
    ]

    static func containsXMLNoiseMarker(_ text: String) -> Bool {
        xmlNoiseMarkers.contains(where: { text.contains($0) })
    }

    private static func shortToolLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let leaf = trimmed.components(separatedBy: "__").last ?? trimmed
        return leaf.isEmpty ? trimmed : leaf
    }

    private static func cleanErrorDetail(
        preview: String,
        headerLine: String,
        toolLabel: String?
    ) -> String {
        var candidate = (preview == "No output" || preview.isEmpty) ? headerLine : preview
        let lower = candidate.lowercased()
        if lower == "tool error" {
            candidate = ""
        } else if lower.hasPrefix("tool error") {
            candidate = String(candidate.dropFirst("tool error".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ·:-\t"))
        }
        if candidate.isEmpty {
            return toolLabel ?? "failed"
        }
        if candidate.lowercased().hasPrefix("exit "), let toolLabel, !toolLabel.isEmpty {
            return "\(toolLabel) · \(candidate)"
        }
        return candidate
    }

    private static func classifyStructured(
        _ msg: ActivityMessage,
        trimmed: String,
        knownPrompt: String?
    ) -> Role? {
        guard let itemType = msg.itemType else { return nil }
        let plainFirstLine = firstNonEmptyLine(trimmed)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch itemType {
        case "status":
            if msg.isEffectiveError {
                return .tool(.error, title: plainFirstLine, detail: trimmed)
            }
            return .noise(injectedPromptBytes: nil)
        case "error":
            return .tool(.error, title: plainFirstLine, detail: trimmed)
        case "reasoning":
            return .thinking(extractThinkingSummary(trimmed, summary: msg.toolOutput))
        case "tool_call":
            if let planSnapshot = TaskPlanParser.parse(trimmed) {
                return .plan(planSnapshot)
            }
            if let questionSnapshot = QuestionToolParser.parse(msg) {
                return .question(questionSnapshot)
            }
            if let parsed = parseInlineToolLine(plainFirstLine, fullText: trimmed) {
                return .tool(parsed.kind, title: parsed.title, detail: parsed.detail)
            }
            let toolLabel = msg.toolName ?? plainFirstLine
            let stepKind = inferToolKind(from: toolLabel + " " + plainFirstLine)
            let detail = msg.toolOutput?.preview ?? (plainFirstLine == toolLabel ? nil : plainFirstLine)
            return .tool(stepKind, title: toolLabel, detail: detail)
        case "tool_result":
            let preview = msg.toolOutput?.preview ?? plainFirstLine
            if msg.isEffectiveError {
                let cleanTool = msg.toolName.map(Self.shortToolLabel)
                let title = cleanTool.map { "\($0) error" } ?? plainFirstLine
                let detail = Self.cleanErrorDetail(
                    preview: preview,
                    headerLine: plainFirstLine,
                    toolLabel: cleanTool
                )
                return .tool(.error, title: title, detail: detail)
            }
            return .tool(.result, title: msg.toolName ?? preview, detail: preview)
        case "message":
            if msg.role == "user" {
                let clean = stripInjectedLoopPromptPrefix(unwrapUserEnvelope(trimmed) ?? trimmed)
                if let knownPrompt, !knownPrompt.isEmpty, clean.isEmpty {
                    return .user(knownPrompt)
                }
                return .user(clean)
            }
            // Explicit assistant prose: never misclassified as thinking/tool/user.
            return .assistant(trimmed, isFinal: false)
        case "result":
            return .assistant(trimmed, isFinal: true)
        default:
            return nil
        }
    }

    private static func classify(
        _ msg: ActivityMessage,
        expectUserPrompt: Bool,
        expectedInjectedBytes: Int?,
        knownPrompt: String?,
        normalizedKnownPrompt: String?
    ) -> Role {
        let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .noise(injectedPromptBytes: nil) }

        if containsXMLNoiseMarker(trimmed) {
            return .noise(injectedPromptBytes: nil)
        }

        if let structured = classifyStructured(msg, trimmed: trimmed, knownPrompt: knownPrompt) {
            return structured
        }

        let plainFirstLine = firstNonEmptyLine(trimmed)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerFirst = plainFirstLine.lowercased()
        let lifecycleCandidate = plainFirstLine
            .replacingOccurrences(of: "_", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if lifecycleCandidate.hasPrefix("prompt injected") {
            return .noise(injectedPromptBytes: parseInjectedBytes(from: lifecycleCandidate))
        }

        let lifecyclePrefixes = [
            "task started",
            "execution started",
            "tmux session started",
            "provider launched in tmux",
            "provider session resumed",
            "follow-up in the live pane",
            "fresh session with upstream context",
            "workspace trust accepted",
            "session ready",
            "session started",
            "session stopped",
            "session resumed",
            "cancel sent to tmux",
            "cancel requested",
            "tmux pane exited",
            "tmux unavailable",
            "result received",
            "prompt accepted",
            "waiting for operator input",
            "operator input injected",
            "operator input resolved",
        ]
        if lifecyclePrefixes.contains(where: { lifecycleCandidate.hasPrefix($0) }) {
            return .noise(injectedPromptBytes: nil)
        }

        if msg.toolOutput?.kind == .thinking || lowerFirst.hasPrefix("thinking") {
            return .thinking(extractThinkingSummary(trimmed, summary: msg.toolOutput))
        }

        let lowerKind = msg.kind.lowercased()

        // Structured plan updates (`**Plan**` or `**Tool · update_steps**` / `TodoWrite`)
        if lowerKind != "result", let planSnapshot = TaskPlanParser.parse(trimmed) {
            return .plan(planSnapshot)
        }
        if lowerKind != "result", let questionSnapshot = QuestionToolParser.parse(msg) {
            return .question(questionSnapshot)
        }

        if lowerKind == "user" || lowerKind == "prompt" {
            let clean = stripInjectedLoopPromptPrefix(unwrapUserEnvelope(trimmed) ?? trimmed)
            return .user(knownPrompt ?? clean)
        }

        if lowerKind != "result" && (
            trimmed.hasPrefix("[Loop Shared Memory") ||
            trimmed.hasPrefix("[Active Memory Capsule:") ||
            trimmed.hasPrefix("[Live Repo Facts") ||
            trimmed.hasPrefix("[Loop Runtime Capabilities]") ||
            trimmed.hasPrefix("[Upstream Task Context") ||
            (trimmed.contains("\n[Loop Runtime Capabilities]\n") && trimmed.contains("\n[User Task]\n"))
        ) {
            let clean = stripInjectedLoopPromptPrefix(unwrapUserEnvelope(trimmed) ?? trimmed)
            return .user(knownPrompt ?? clean)
        }

        if lowerKind != "result", let unwrapped = unwrapUserEnvelope(trimmed) {
            if let knownPrompt, !knownPrompt.isEmpty,
               let normalizedKnownPrompt, !normalizedKnownPrompt.isEmpty {
                let normUnwrapped = normalizeForDedup(unwrapped)
                if normUnwrapped == normalizedKnownPrompt ||
                    normalizedKnownPrompt.hasPrefix(normUnwrapped) ||
                    normUnwrapped.hasPrefix(normalizedKnownPrompt) ||
                    (unwrapped.hasPrefix("[Upstream Task Context]") && normUnwrapped.hasSuffix(normalizedKnownPrompt)) {
                    return .user(knownPrompt)
                }
            }
            return .user(unwrapped)
        }

        if let summary = msg.toolOutput {
            switch summary.kind {
            case .error:
                let detail = Self.cleanErrorDetail(
                    preview: summary.preview,
                    headerLine: plainFirstLine,
                    toolLabel: msg.toolName.map(Self.shortToolLabel)
                )
                return .tool(.error, title: plainFirstLine, detail: detail)
            case .result, .output:
                return .tool(.result, title: summary.preview, detail: summary.preview)
            case .toolCall:
                let kind = inferToolKind(from: summary.title + " " + summary.preview)
                let cleanName = cleanToolName(from: summary.title)
                return .tool(kind, title: summary.title, detail: cleanName)
            case .thinking:
                return .thinking(extractThinkingSummary(trimmed, summary: summary))
            case .longText:
                break
            }
        }

        if let parsed = parseInlineToolLine(plainFirstLine, fullText: trimmed) {
            return .tool(parsed.kind, title: parsed.title, detail: parsed.detail)
        }

        // Exact match against the turn's known user prompt (or upstream-context-wrapped prompt)
        if lowerKind != "result",
           let knownPrompt, !knownPrompt.isEmpty,
           let normalizedKnownPrompt, !normalizedKnownPrompt.isEmpty {
            let normCandidate = normalizeForDedup(trimmed)
            if normCandidate == normalizedKnownPrompt ||
                (trimmed.hasPrefix("[Upstream Task Context]") && normCandidate.hasSuffix(normalizedKnownPrompt)) {
                return .user(knownPrompt)
            }
            return .assistant(trimmed, isFinal: false)
        }

        // Fallback when prompt text has not yet backfilled: only treat the feedback message
        // immediately after `prompt injected` as user prompt if its byte count matches.
        if expectUserPrompt && lowerKind != "result" {
            if let expectedBytes = expectedInjectedBytes {
                if abs(trimmed.utf8.count - expectedBytes) <= 32 {
                    return .user(trimmed)
                }
            } else {
                return .user(trimmed)
            }
        }

        return .assistant(trimmed, isFinal: lowerKind == "result")
    }

    /// Unwraps `agy` CLI's `<USER_REQUEST>` envelope or Claude CLI's
    /// bracketed-paste `<pasted_content id="...">...</pasted_content...>` wrapper
    /// so pasted user prompts are never misclassified as assistant replies.
    private static func unwrapUserEnvelope(_ text: String) -> String? {
        if let pasted = unwrapPastedContent(text) {
            if let agy = unwrapAgyUserRequest(pasted) {
                return stripInjectedLoopPromptPrefix(agy)
            }
            return stripInjectedLoopPromptPrefix(pasted)
        }
        if let agy = unwrapAgyUserRequest(text) {
            return stripInjectedLoopPromptPrefix(agy)
        }
        return nil
    }

    static func stripInjectedLoopPromptPrefix(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if let closeRange = text.range(of: "</USER_REQUEST>") {
            text = String(text[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for stopTag in ["<ADDITIONAL_METADATA>", "<USER_SETTINGS_CHANGE>"] {
            if let r = text.range(of: stopTag) {
                text = String(text[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let lines = text.components(separatedBy: "\n")
        let hasInjectedHeader = text.hasPrefix("[Loop Shared Memory") ||
            text.hasPrefix("[Active Memory Capsule:") ||
            text.hasPrefix("[Live Repo Facts") ||
            text.hasPrefix("[Loop Runtime Capabilities]") ||
            lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "[Loop Runtime Capabilities]" })
        if hasInjectedHeader {
            let capIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Loop Runtime Capabilities]" }) ?? 0
            if let userTaskIdx = lines[capIdx...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[User Task]" }) {
                text = lines[(userTaskIdx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if text.hasPrefix("[Upstream Task Context") {
            let subLines = text.components(separatedBy: "\n")
            if let yourTaskIdx = subLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Your Task]" }) {
                text = subLines[(yourTaskIdx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return WebPreviewPromptFormatter.cleanUserPrompt(from: text)
    }

    private static func unwrapPastedContent(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<pasted_content"),
              let openEnd = trimmed.firstIndex(of: ">") else {
            return nil
        }
        var body = String(trimmed[trimmed.index(after: openEnd)...])
        if let closeRange = body.range(of: "</pasted_content", options: .backwards) {
            body = String(body[..<closeRange.lowerBound])
        }
        let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func unwrapAgyUserRequest(_ text: String) -> String? {
        let openTag = "<USER_REQUEST>"
        guard text.hasPrefix(openTag) else { return nil }
        var body = String(text.dropFirst(openTag.count))
        if let closeRange = body.range(of: "</USER_REQUEST>") {
            body = String(body[..<closeRange.lowerBound])
        } else {
            for trailingTag in ["<ADDITIONAL_METADATA>", "<USER_SETTINGS_CHANGE>"] {
                if let tagRange = body.range(of: trailingTag) {
                    body = String(body[..<tagRange.lowerBound])
                    break
                }
            }
        }
        let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func firstNonEmptyLine(_ text: String) -> String {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return line }
        }
        return text
    }

    private static func cleanToolName(from header: String) -> String {
        let stripped = header
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
        let afterPrefix: String
        if let range = stripped.range(of: "Tool ·", options: .caseInsensitive) {
            afterPrefix = String(stripped[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else if let range = stripped.range(of: "Tool:", options: .caseInsensitive) {
            afterPrefix = String(stripped[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else {
            afterPrefix = stripped
        }
        let leaf = afterPrefix
            .components(separatedBy: "__")
            .last ?? afterPrefix
        return leaf.trimmingCharacters(in: .whitespaces)
    }

    private static func inferToolKind(from text: String) -> ExecutionStepKind {
        let lower = text.lowercased()
        if lower.contains("grep") || lower.contains("glob") || lower.contains("search") || lower.contains("find_by_name") {
            return .search
        }
        if lower.contains("read") || lower.contains("view_file") || lower.contains("list_dir") || lower.contains("list") {
            return .read
        }
        if lower.contains("write") || lower.contains("edit") || lower.contains("replace_file") || lower.contains("patch") || lower.contains("create") {
            return .edit
        }
        if lower.contains("bash") || lower.contains("ran") || lower.contains("command") || lower.contains("shell") || lower.contains("exec") {
            return .command
        }
        return .tool
    }

    private static func stripActionPrefix(_ line: String, prefixes: [String]) -> String? {
        let lower = line.lowercased()
        for prefix in prefixes {
            if lower == prefix {
                return ""
            }
            if lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + ":") {
                let dropped = String(line.dropFirst(prefix.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " :"))
                return dropped
            }
        }
        return nil
    }

    /// Cleans path targets like `src/dataset.rs · from line 250` -> `dataset.rs`
    /// so coalesced pills read as `● Explored 1 file (dataset.rs)`.
    private static func cleanFileTarget(_ raw: String) -> String {
        let primary = raw.components(separatedBy: " · ").first?
            .trimmingCharacters(in: .whitespaces) ?? raw
        let withoutLineCount: String
        if let parenRange = primary.range(of: " (", options: .backwards),
           primary.hasSuffix("lines)") || primary.hasSuffix("line)") {
            withoutLineCount = String(primary[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        } else {
            withoutLineCount = primary
        }
        let parts = withoutLineCount.split(separator: "/").map(String.init)
        if parts.count >= 2 {
            let tail = parts.last ?? withoutLineCount
            return tail.count <= 28 ? tail : withoutLineCount
        }
        return withoutLineCount
    }

    private static func parseInlineToolLine(
        _ firstLine: String,
        fullText: String
    ) -> (kind: ExecutionStepKind, title: String, detail: String?)? {
        let lineCount = fullText.components(separatedBy: .newlines).count
        let lower = firstLine.lowercased()

        if lower.hasPrefix("tool ·") || lower.hasPrefix("tool:") {
            let kind = inferToolKind(from: firstLine)
            let name = cleanToolName(from: firstLine)
            return (kind, firstLine, name.isEmpty ? nil : name)
        }
        if lower.hasPrefix("tool result") {
            return (.result, firstLine, nil)
        }
        if lower.hasPrefix("tool error") {
            let detail = stripActionPrefix(firstLine, prefixes: ["tool error"])?
                .trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
            return (.error, firstLine, (detail?.isEmpty == false) ? detail : firstLine)
        }

        guard lineCount <= 6 else { return nil }

        if let cmd = stripActionPrefix(firstLine, prefixes: ["ran", "bash", "command"]) {
            return (.command, firstLine, cmd.isEmpty ? nil : cmd)
        }
        if let target = stripActionPrefix(firstLine, prefixes: ["searched", "grep", "glob"]) {
            return (.search, firstLine, target.isEmpty ? nil : target)
        }
        if let target = stripActionPrefix(firstLine, prefixes: ["read"]) {
            let cleaned = cleanFileTarget(target)
            return (.read, firstLine, cleaned.isEmpty ? nil : cleaned)
        }
        if let target = stripActionPrefix(firstLine, prefixes: ["edited", "wrote", "edit", "write"]) {
            let cleaned = cleanFileTarget(target)
            return (.edit, firstLine, cleaned.isEmpty ? nil : cleaned)
        }
        return nil
    }
}
