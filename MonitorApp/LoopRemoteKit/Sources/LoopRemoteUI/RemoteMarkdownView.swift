import LoopCore
import SwiftUI

/// Renders Markdown prose, headings, lists, code blocks, and Loop macOS-style
/// horizontally scrollable data tables with semantic numeric coloring.
struct RemoteMarkdownView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bulletList(id: Int, items: [String])
        case codeBlock(id: Int, language: String?, code: String)
        case table(id: Int, headers: [String], rows: [[String]])

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _),
                 .bulletList(let id, _),
                 .codeBlock(let id, _, _),
                 .table(let id, _, _):
                return id
            }
        }
    }

    var body: some View {
        let blocks = Self.parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    Text(inlineAttributed(text))
                        .font(.system(size: level <= 2 ? 17 : 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, 4)

                case .paragraph(_, let text):
                    Text(inlineAttributed(text))
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary.opacity(0.88))
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)

                case .bulletList(_, let items):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(inlineAttributed(item))
                                    .font(.system(size: 15))
                                    .foregroundStyle(Color.primary.opacity(0.88))
                                    .lineSpacing(3.5)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                case .codeBlock(_, _, let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(Color.primary.opacity(0.9))
                            .padding(12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )

                case .table(_, let headers, let rows):
                    RemoteMarkdownTableView(headers: headers, rows: rows)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineAttributed(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(raw)
    }

    // MARK: - Lightweight Markdown Block Parser

    private static func parseBlocks(_ input: String) -> [Block] {
        let lines = input.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var idx = 0
        var nextId = 0

        func bumpId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                idx += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count && !lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[idx])
                    idx += 1
                }
                if idx < lines.count { idx += 1 }
                blocks.append(.codeBlock(id: bumpId(), language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Heading
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let rest = trimmed.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty && hashes.count <= 4 {
                    blocks.append(.heading(id: bumpId(), level: hashes.count, text: rest))
                    idx += 1
                    continue
                }
            }

            // Markdown table: header line with `|` followed by separator line `|---|`
            if trimmed.contains("|"), idx + 1 < lines.count, isTableSeparator(lines[idx + 1]) {
                let headers = splitTableRow(lines[idx])
                idx += 2
                var rows: [[String]] = []
                while idx < lines.count {
                    let rowLine = lines[idx].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    rows.append(splitTableRow(rowLine))
                    idx += 1
                }
                blocks.append(.table(id: bumpId(), headers: headers, rows: rows))
                continue
            }

            // Bullet list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                var items: [String] = []
                while idx < lines.count {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("- ") || t.hasPrefix("* ") {
                        items.append(String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                        idx += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bulletList(id: bumpId(), items: items))
                continue
            }

            // Paragraph
            var paraLines: [String] = []
            while idx < lines.count {
                let t = lines[idx].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("```") || t.hasPrefix("- ") || t.hasPrefix("* ") {
                    break
                }
                if t.contains("|"), idx + 1 < lines.count, isTableSeparator(lines[idx + 1]) {
                    break
                }
                paraLines.append(t)
                idx += 1
            }
            if !paraLines.isEmpty {
                blocks.append(.paragraph(id: bumpId(), text: paraLines.joined(separator: "\n")))
            }
        }

        return blocks
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|:- \t")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }
}

// MARK: - Loop macOS-Style Markdown Table (Full-Width 2-Col + Auto-Filling 3+ Col)

/// Styled Markdown table with inline Markdown rendering, full-width 2-column layout,
/// and horizontally scrollable 3+ column layout that never cuts off on the right edge.
struct RemoteMarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]

    private var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    private var columnWidths: [CGFloat] {
        let colCount = columnCount
        guard colCount > 0 else { return [] }
        return (0..<colCount).map { col in
            var maxWidth = estimateCellWidth(plainText(col < headers.count ? headers[col] : ""), fontSize: 11.5)
            for row in rows where col < row.count {
                maxWidth = max(maxWidth, estimateCellWidth(plainText(row[col]), fontSize: 12.5))
            }
            if colCount == 2 && col == 0 {
                return min(116, max(64, maxWidth + 20))
            }
            return min(220, max(76, maxWidth + 22))
        }
    }

    var body: some View {
        let widths = columnWidths
        let colCount = widths.count
        if colCount == 2 {
            twoColumnTable(firstColumnWidth: widths[0])
                .tableCardContainer(background: tableBackground)
        } else if colCount > 0 {
            let totalWidth = widths.reduce(0, +)
            ScrollView(.horizontal, showsIndicators: false) {
                multiColumnTable(widths: widths)
                    .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in
                        max(length, totalWidth)
                    }
            }
            .tableCardContainer(background: tableBackground)
        }
    }

    private func twoColumnTable(firstColumnWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                headerCell(text: headers.first ?? "")
                    .frame(width: firstColumnWidth, alignment: .topLeading)
                headerCell(text: headers.count > 1 ? headers[1] : "")
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.75)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 0) {
                    bodyCell(raw: row.first ?? "", isFirstColumn: true)
                        .frame(width: firstColumnWidth, alignment: .topLeading)
                    bodyCell(raw: row.count > 1 ? row[1] : "", isFirstColumn: false)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))

                if rowIdx < rows.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func multiColumnTable(widths: [CGFloat]) -> some View {
        let colCount = widths.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<colCount, id: \.self) { col in
                    let text = col < headers.count ? headers[col] : ""
                    if col == colCount - 1 {
                        headerCell(text: text)
                            .frame(minWidth: widths[col], maxWidth: .infinity, alignment: .topLeading)
                    } else {
                        headerCell(text: text)
                            .frame(width: widths[col], alignment: .topLeading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.75)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { col in
                        let raw = col < row.count ? row[col] : ""
                        if col == colCount - 1 {
                            bodyCell(raw: raw, isFirstColumn: col == 0)
                                .frame(minWidth: widths[col], maxWidth: .infinity, alignment: .topLeading)
                        } else {
                            bodyCell(raw: raw, isFirstColumn: col == 0)
                                .frame(width: widths[col], alignment: .topLeading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))

                if rowIdx < rows.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headerCell(text: String) -> some View {
        Text(inlineCellAttributed(text))
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
    }

    private func bodyCell(raw: String, isFirstColumn: Bool) -> some View {
        Text(inlineCellAttributed(raw))
            .font(.system(size: 12.5, weight: isFirstColumn ? .medium : .regular).monospacedDigit())
            .foregroundStyle(semanticColor(for: plainText(raw), isFirstColumn: isFirstColumn))
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
    }

    private func inlineCellAttributed(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(raw)
    }

    private func plainText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
    }

    private var tableBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground).opacity(0.45)
        #else
        LoopPalette.surface
        #endif
    }

    private func estimateCellWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        var total: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 {
                total += fontSize * 1.02
            } else {
                total += fontSize * 0.60
            }
        }
        return total
    }

    private func semanticColor(for raw: String, isFirstColumn: Bool) -> Color {
        if isFirstColumn { return Color.primary }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper == "PASS" || upper == "GATE PASS" || upper == "OK" || upper == "BEST" {
            return LoopPalette.success
        }
        if upper == "FAIL" || upper == "NO_GO" || upper == "GATE FAIL" || upper == "ERROR" {
            return LoopPalette.error
        }
        if upper == "MARGINAL" || upper == "WARN" {
            return LoopPalette.warning
        }
        if trimmed.hasPrefix("+"), trimmed.count > 1 {
            return LoopPalette.success
        }
        if trimmed.hasPrefix("-"), trimmed.count > 1, trimmed.rangeOfCharacter(from: .decimalDigits) != nil {
            return LoopPalette.error
        }
        return Color.primary.opacity(0.86)
    }
}

private extension View {
    func tableCardContainer(background: Color) -> some View {
        self
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(background)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
    }
}
