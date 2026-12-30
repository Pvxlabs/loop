import Foundation

/// Layer 3 fallback parser: detects structured multi-choice confirmation lists in a
/// completed assistant Markdown message (for example `1. 标题\n- A (推荐): ...\n- B: ...`)
/// and projects them into a `PendingQuestion(source: "markdown_fallback")` so `Loop.app`
/// can render a one-click interactive confirmation card even when the CLI returned plain text.
public enum StructuredOptionParser {
    public static let fallbackSource = "markdown_fallback"

    /// Returns `true` when an option label or description carries an explicit recommendation tag.
    public static func isRecommended(_ option: PendingQuestionOption) -> Bool {
        let combined = "\(option.label) \(option.description ?? "")".lowercased()
        return combined.contains("(推荐)")
            || combined.contains("（推荐）")
            || combined.contains("(recommended)")
            || combined.contains("[recommended]")
            || combined.contains("recommended)")
            || combined.contains("推荐）")
    }

    private static let codeFenceBreakSentinel = "\u{001F}LOOP_CODE_FENCE_BREAK\u{001F}"

    private struct CandidateGroup {
        let header: String?
        let question: String
        let options: [PendingQuestionOption]
        let surroundingContext: String
    }

    private final class CachedParseBox: NSObject {
        let value: PendingQuestion?
        init(_ value: PendingQuestion?) {
            self.value = value
        }
    }

    private nonisolated(unsafe) static let parseCache: NSCache<NSString, CachedParseBox> = {
        let cache = NSCache<NSString, CachedParseBox>()
        cache.countLimit = 512
        return cache
    }()

    /// Parses structured lettered choice groups (`A`, `B`, `C`...) from an assistant reply.
    /// Returns `nil` for ordinary technical summaries, changelogs, or code blocks.
    public static func parse(_ markdown: String) -> PendingQuestion? {
        guard !markdown.isEmpty else { return nil }
        let cacheKey = markdown as NSString
        if let cached = parseCache.object(forKey: cacheKey) {
            return cached.value
        }
        let parsed = parseUncached(markdown)
        parseCache.setObject(CachedParseBox(parsed), forKey: cacheKey)
        return parsed
    }

    private static func parseUncached(_ markdown: String) -> PendingQuestion? {
        let cleaned = stripFencedCodeBlocks(markdown)
        let lines = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        var candidates: [CandidateGroup] = []
        var pendingHeading: String? = nil
        var recentProseLines: [String] = []
        var messageConfirmationLeadIn = false

        var currentQuestion: String? = nil
        var currentHeader: String? = nil
        var currentContextLines: [String] = []
        var currentOptions: [(letter: Character, option: PendingQuestionOption)] = []

        func flushCurrentGroup(trailingLine: String?) {
            defer {
                currentQuestion = nil
                currentHeader = nil
                currentContextLines = []
                currentOptions = []
            }
            guard currentOptions.count >= 2, currentOptions.count <= 6 else { return }
            // Must start at 'A' and increment sequentially ('A', 'B', 'C'...) to avoid false positives.
            let expectedLetters: [Character] = ["A", "B", "C", "D", "E", "F"]
            for (idx, entry) in currentOptions.enumerated() {
                guard idx < expectedLetters.count, entry.letter == expectedLetters[idx] else { return }
            }
            let qText = (currentQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let headerText = currentHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
            let contextParts = currentContextLines + (trailingLine.map { [$0] } ?? [])
            candidates.append(CandidateGroup(
                header: (headerText?.isEmpty == false) ? headerText : nil,
                question: qText.isEmpty ? "请选择一项" : qText,
                options: currentOptions.map(\.option),
                surroundingContext: contextParts.joined(separator: "\n")
            ))
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }

            if trimmed == codeFenceBreakSentinel {
                if !currentOptions.isEmpty {
                    flushCurrentGroup(trailingLine: nil)
                }
                pendingHeading = nil
                recentProseLines.removeAll()
                continue
            }

            if let parsedOption = parseLetteredOption(trimmed) {
                if currentOptions.isEmpty {
                    let heading = pendingHeading ?? ""
                    let (header, question) = splitQuestionHeading(heading)
                    currentHeader = header
                    currentQuestion = question
                    currentContextLines = Array(recentProseLines.suffix(2))
                } else if parsedOption.letter == "A" {
                    // Starting a new A/B group immediately without an intervening heading
                    flushCurrentGroup(trailingLine: nil)
                    let heading = pendingHeading ?? ""
                    let (header, question) = splitQuestionHeading(heading)
                    currentHeader = header
                    currentQuestion = question
                    currentContextLines = Array(recentProseLines.suffix(2))
                }
                currentOptions.append(parsedOption)
                continue
            }

            // Any non-option line ends an active option group.
            if !currentOptions.isEmpty {
                flushCurrentGroup(trailingLine: trimmed)
            }

            if hasExplicitLeadInIntent(trimmed) {
                messageConfirmationLeadIn = true
            }
            recentProseLines.append(trimmed)
            if recentProseLines.count > 4 {
                recentProseLines.removeFirst(recentProseLines.count - 4)
            }

            // Track candidate question heading lines (numbered items, markdown headings, bold lines, or prompt lines).
            if let heading = extractHeadingCandidate(trimmed) {
                pendingHeading = heading
            }
        }
        flushCurrentGroup(trailingLine: nil)

        let items: [PendingQuestionItem] = candidates.compactMap { group in
            let hasIntent = messageConfirmationLeadIn || hasChoiceIntent(
                header: group.header,
                question: group.question,
                options: group.options,
                surroundingContext: group.surroundingContext
            )
            guard hasIntent else { return nil }
            return PendingQuestionItem(
                question: group.question,
                header: group.header,
                options: group.options,
                multiSelect: false
            )
        }

        guard !items.isEmpty else { return nil }

        // Stable lightweight identifier so SwiftUI card state stays anchored to this reply.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in markdown.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let first = items[0]
        return PendingQuestion(
            toolUseId: "md_\(String(hash, radix: 16))",
            question: first.question,
            header: first.header,
            options: first.options,
            multiSelect: first.multiSelect,
            questions: items,
            truncated: false,
            source: fallbackSource
        )
    }

    // MARK: - Internal Helpers

    private static func stripFencedCodeBlocks(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var out: [String] = []
        var inFence = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !inFence {
                    out.append(codeFenceBreakSentinel)
                }
                inFence.toggle()
                continue
            }
            if !inFence {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private static func stripInlineEmphasis(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripInlineMarkdown(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("#") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        return stripInlineEmphasis(s)
    }

    /// Matches lines such as:
    /// - `- A (推荐): ~/Developer/Tradox`
    /// - `* **B**：不检查 p620，直接提交`
    /// - `A. Push to main`
    /// - `C) 暂不删除`
    /// Markdown headings (`# ...`, `#### A. ...`) are never treated as interactive choices.
    private static func parseLetteredOption(_ trimmedLine: String) -> (letter: Character, option: PendingQuestionOption)? {
        guard !trimmedLine.hasPrefix("#") else { return nil }
        var s = trimmedLine
        // Strip leading markdown bullet (`- `, `* `, `• `)
        for prefix in ["- ", "* ", "• ", "+ "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard !s.hasPrefix("#") else { return nil }
        // Strip leading bold markers around the letter/tag without stripping '#'
        let clean = stripInlineEmphasis(s)
        guard clean.count >= 3 else { return nil }

        // Regex: ^([A-F])\s*(\([^)]{1,20}\)|（[^）]{1,20}）)?\s*[:：.)）]\s*(.+)$
        guard let regex = letteredOptionRegex,
              let match = regex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
              let letterRange = Range(match.range(at: 1), in: clean),
              let bodyRange = Range(match.range(at: 3), in: clean) else {
            return nil
        }

        guard let letter = clean[letterRange].first else { return nil }
        let tag: String? = {
            let r = match.range(at: 2)
            guard r.location != NSNotFound, let swiftRange = Range(r, in: clean) else { return nil }
            return String(clean[swiftRange]).trimmingCharacters(in: .whitespaces)
        }()
        let body = String(clean[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }

        let badge = tag.map { "\(letter) \($0)" } ?? String(letter)
        // If body is short, keep it inline in the label; if long, split concise label + description.
        if body.count <= 72 {
            return (letter, PendingQuestionOption(label: "\(badge): \(body)", description: nil))
        }
        return (letter, PendingQuestionOption(label: badge, description: body))
    }

    private static let letteredOptionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([A-F])\s*(\([^)]{1,20}\)|（[^）]{1,20}）)?\s*[:：.)）]\s*(.+)$"#
    )

    private static let numberedHeadingRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(\d{1,2})\s*[.、)）]\s*(.+)$"#
    )

    private static func extractHeadingCandidate(_ trimmedLine: String) -> String? {
        let clean = stripInlineMarkdown(trimmedLine)
        guard !clean.isEmpty, clean.count <= 160 else { return nil }
        // Ignore pure list items that are not numbered headings
        if trimmedLine.hasPrefix("- ") || trimmedLine.hasPrefix("* ") || trimmedLine.hasPrefix("• ") {
            return nil
        }
        return clean
    }

    private static func splitQuestionHeading(_ heading: String) -> (header: String?, question: String) {
        let clean = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return (nil, "") }
        if let regex = numberedHeadingRegex,
           let match = regex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let numRange = Range(match.range(at: 1), in: clean),
           let titleRange = Range(match.range(at: 2), in: clean) {
            let num = String(clean[numRange])
            let title = String(clean[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            return ("第 \(num) 项", title)
        }
        return (nil, clean)
    }

    private static let choiceIntentTokens: [String] = [
        "?", "？", "推荐", "recommended", "请选择", "请确认", "需要确认", "请回复",
        "确认", "方案", "选项", "是否", "还是", "选择", "选哪", "哪个", "哪项", "哪种",
        "choose", "select", "option", "confirm", "prefer", "which "
    ]

    private static let explicitLeadInTokens: [String] = [
        "需要确认", "请确认", "请选择", "请回复", "全按推荐",
        "please confirm", "please choose", "please select"
    ]

    private static func hasExplicitLeadInIntent(_ line: String) -> Bool {
        let lower = line.lowercased()
        return explicitLeadInTokens.contains { lower.contains($0) }
    }

    private static func hasChoiceIntent(
        header: String?,
        question: String,
        options: [PendingQuestionOption],
        surroundingContext: String
    ) -> Bool {
        if options.contains(where: { isRecommended($0) }) {
            return true
        }
        let headingText = [header, question == "请选择一项" ? nil : question]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        if choiceIntentTokens.contains(where: { headingText.contains($0) }) {
            return true
        }
        let contextLower = surroundingContext.lowercased()
        return choiceIntentTokens.contains(where: { contextLower.contains($0) })
    }
}
