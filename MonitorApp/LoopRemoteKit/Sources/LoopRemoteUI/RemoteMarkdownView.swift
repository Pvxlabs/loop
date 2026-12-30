import Foundation
import LoopCore
import SwiftUI

/// Renders Markdown prose, headings, lists, code blocks, and Loop macOS-style
/// horizontally scrollable data tables with semantic numeric coloring.
/// Pre-parses and caches `AttributedString` blocks & table metrics in `NSCache`
/// so navigation push/pop transitions and live timer updates run in `O(1)` with zero re-parsing.
struct RemoteMarkdownView: View, Equatable {
    let markdown: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown
    }

    fileprivate struct ParsedTableCell {
        let attributed: AttributedString
        let semanticKind: CellSemanticKind
    }

    fileprivate enum CellSemanticKind {
        case firstColumn
        case success
        case error
        case warning
        case neutral

        var color: Color {
            switch self {
            case .firstColumn: return Color.primary
            case .success: return LoopPalette.success
            case .error: return LoopPalette.error
            case .warning: return LoopPalette.warning
            case .neutral: return Color.primary.opacity(0.86)
            }
        }
    }

    fileprivate struct ParsedTable {
        let headers: [AttributedString]
        let rows: [[ParsedTableCell]]
        let columnWidths: [CGFloat]
    }

    fileprivate enum Block: Identifiable {
        case heading(id: Int, level: Int, attributed: AttributedString)
        case paragraph(id: Int, attributed: AttributedString)
        case bulletList(id: Int, items: [AttributedString])
        case codeBlock(id: Int, language: String?, code: String)
        case table(id: Int, parsed: ParsedTable)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _),
                 .bulletList(let id, _),
                 .codeBlock(let id, _, _),
                 .table(let id, _):
                return id
            }
        }
    }

    private final class CachedDocumentBox: NSObject {
        let blocks: [Block]
        init(blocks: [Block]) {
            self.blocks = blocks
        }
    }

    private nonisolated(unsafe) static let documentCache: NSCache<NSString, CachedDocumentBox> = {
        let cache = NSCache<NSString, CachedDocumentBox>()
        cache.countLimit = 256
        return cache
    }()

    private static func cachedBlocks(for markdown: String) -> [Block] {
        guard !markdown.isEmpty else { return [] }
        let key = markdown as NSString
        if let hit = documentCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parseBlocks(markdown)
        documentCache.setObject(CachedDocumentBox(blocks: parsed), forKey: key)
        return parsed
    }

    var body: some View {
        let blocks = Self.cachedBlocks(for: markdown)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let attributed):
                    Text(attributed)
                        .font(.system(size: level <= 2 ? 17 : 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, 4)

                case .paragraph(_, let attributed):
                    Text(attributed)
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
                                Text(item)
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

                case .table(_, let parsed):
                    RemoteMarkdownTableView(table: parsed)
                }
            }
        }
        .textSelection(.enabled)
    }

    private static func inlineAttributed(_ raw: String) -> AttributedString {
        // Fast path: skip Foundation's Markdown C++ parser when no inline Markdown syntax markers exist.
        if !raw.utf8.contains(where: { $0 == 0x2A || $0 == 0x5F || $0 == 0x60 || $0 == 0x5B || $0 == 0x7E }) {
            return AttributedString(raw)
        }
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(raw)
    }

    // MARK: - Lightweight Markdown Block & Table Pre-Parser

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
                    blocks.append(.heading(id: bumpId(), level: hashes.count, attributed: inlineAttributed(rest)))
                    idx += 1
                    continue
                }
            }

            // Markdown table: header line with `|` followed by separator line `|---|`
            if trimmed.contains("|"), idx + 1 < lines.count, isTableSeparator(lines[idx + 1]) {
                let rawHeaders = splitTableRow(lines[idx])
                idx += 2
                var rawRows: [[String]] = []
                while idx < lines.count {
                    let rowLine = lines[idx].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    rawRows.append(splitTableRow(rowLine))
                    idx += 1
                }
                blocks.append(.table(id: bumpId(), parsed: buildParsedTable(headers: rawHeaders, rows: rawRows)))
                continue
            }

            // Bullet list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                var items: [AttributedString] = []
                while idx < lines.count {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("- ") || t.hasPrefix("* ") {
                        let rawItem = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        items.append(inlineAttributed(rawItem))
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
                blocks.append(.paragraph(id: bumpId(), attributed: inlineAttributed(paraLines.joined(separator: "\n"))))
            }
        }

        return blocks
    }

    private static func buildParsedTable(headers: [String], rows: [[String]]) -> ParsedTable {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else {
            return ParsedTable(headers: [], rows: [], columnWidths: [])
        }

        let widths: [CGFloat] = (0..<colCount).map { col in
            var maxWidth = estimateCellWidth(plainText(col < headers.count ? headers[col] : ""), fontSize: 11.5)
            for row in rows where col < row.count {
                maxWidth = max(maxWidth, estimateCellWidth(plainText(row[col]), fontSize: 12.5))
            }
            if colCount == 2 && col == 0 {
                return min(116, max(64, maxWidth + 20))
            }
            return min(220, max(76, maxWidth + 22))
        }

        let parsedHeaders: [AttributedString] = (0..<colCount).map { col in
            inlineAttributed(col < headers.count ? headers[col] : "")
        }

        let parsedRows: [[ParsedTableCell]] = rows.map { row in
            (0..<colCount).map { col in
                let raw = col < row.count ? row[col] : ""
                return ParsedTableCell(
                    attributed: inlineAttributed(raw),
                    semanticKind: classifyCellSemantic(plainText(raw), isFirstColumn: col == 0)
                )
            }
        }

        return ParsedTable(headers: parsedHeaders, rows: parsedRows, columnWidths: widths)
    }

    private static func plainText(_ raw: String) -> String {
        guard raw.contains("`") || raw.contains("*") || raw.contains("_") else { return raw }
        return raw
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
    }

    private static func estimateCellWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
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

    private static func classifyCellSemantic(_ raw: String, isFirstColumn: Bool) -> CellSemanticKind {
        if isFirstColumn { return .firstColumn }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper == "PASS" || upper == "GATE PASS" || upper == "OK" || upper == "BEST" {
            return .success
        }
        if upper == "FAIL" || upper == "NO_GO" || upper == "GATE FAIL" || upper == "ERROR" {
            return .error
        }
        if upper == "MARGINAL" || upper == "WARN" {
            return .warning
        }
        if trimmed.hasPrefix("+"), trimmed.count > 1 {
            return .success
        }
        if trimmed.hasPrefix("-"), trimmed.count > 1, trimmed.rangeOfCharacter(from: .decimalDigits) != nil {
            return .error
        }
        return .neutral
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

/// Styled Markdown table backed by pre-parsed `AttributedString` cells and pre-measured widths.
private struct RemoteMarkdownTableView: View {
    let table: RemoteMarkdownView.ParsedTable

    var body: some View {
        let widths = table.columnWidths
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
        let emptyCell = RemoteMarkdownView.ParsedTableCell(attributed: AttributedString(""), semanticKind: .neutral)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                headerCell(attributed: table.headers.first ?? AttributedString(""))
                    .frame(width: firstColumnWidth, alignment: .topLeading)
                headerCell(attributed: table.headers.count > 1 ? table.headers[1] : AttributedString(""))
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.75)

            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 0) {
                    bodyCell(cell: row.first ?? emptyCell, isFirstColumn: true)
                        .frame(width: firstColumnWidth, alignment: .topLeading)
                    bodyCell(cell: row.count > 1 ? row[1] : emptyCell, isFirstColumn: false)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))

                if rowIdx < table.rows.count - 1 {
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
        let emptyCell = RemoteMarkdownView.ParsedTableCell(attributed: AttributedString(""), semanticKind: .neutral)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<colCount, id: \.self) { col in
                    let attr = col < table.headers.count ? table.headers[col] : AttributedString("")
                    if col == colCount - 1 {
                        headerCell(attributed: attr)
                            .frame(minWidth: widths[col], maxWidth: .infinity, alignment: .topLeading)
                    } else {
                        headerCell(attributed: attr)
                            .frame(width: widths[col], alignment: .topLeading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.75)

            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { col in
                        let cell = col < row.count ? row[col] : emptyCell
                        if col == colCount - 1 {
                            bodyCell(cell: cell, isFirstColumn: col == 0)
                                .frame(minWidth: widths[col], maxWidth: .infinity, alignment: .topLeading)
                        } else {
                            bodyCell(cell: cell, isFirstColumn: col == 0)
                                .frame(width: widths[col], alignment: .topLeading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))

                if rowIdx < table.rows.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headerCell(attributed: AttributedString) -> some View {
        Text(attributed)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
    }

    private func bodyCell(cell: RemoteMarkdownView.ParsedTableCell, isFirstColumn: Bool) -> some View {
        Text(cell.attributed)
            .font(.system(size: 12.5, weight: isFirstColumn ? .medium : .regular).monospacedDigit())
            .foregroundStyle(cell.semanticKind.color)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
    }

    private var tableBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground).opacity(0.45)
        #else
        LoopPalette.surface
        #endif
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
