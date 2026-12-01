import SwiftUI

/// Renders the block-level Markdown Claude writes (headings, lists, tables, code blocks, quotes,
/// rules). Inline formatting goes through AttributedString's Markdown parser.
struct MarkdownView: View {
    let blocks: [MarkdownBlock]

    init(_ text: String) { blocks = MarkdownCache.blocks(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            Text(inline(text))
        case .heading(let level, let text):
            Text(inline(text))
                .font(level == 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                .padding(.top, 4)
        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.marker)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: item.ordered ? 22 : 12, alignment: .trailing)
                        Text(inline(item.text))
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                }
            }
        case .table(let table):
            MarkdownTable(table: table, inline: inline)
        case .code(let code, let nested):
            CodeBlock(code: code)
                .padding(.leading, nested ? 28 : 0)
        case .quote(let text):
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3)
                Text(inline(text)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        }
    }

    private func inline(_ s: String) -> AttributedString { MarkdownCache.inline(s) }
}

/// Parsing Markdown is slow enough that redoing it for every visible message on each redraw
/// stalls the main thread (and the keyboard with it), so results are kept by text.
@MainActor enum MarkdownCache {
    private static var blockCache: [String: [MarkdownBlock]] = [:]
    private static var inlineCache: [String: AttributedString] = [:]

    static func blocks(_ text: String) -> [MarkdownBlock] {
        if let b = blockCache[text] { return b }
        if blockCache.count > 500 { blockCache.removeAll() }
        let b = MarkdownBlock.parse(text)
        blockCache[text] = b
        return b
    }

    static func inline(_ s: String) -> AttributedString {
        if let a = inlineCache[s] { return a }
        if inlineCache.count > 3000 { inlineCache.removeAll() }
        let a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        inlineCache[s] = a
        return a
    }
}

struct MarkdownTable: View {
    let table: MarkdownBlock.Table
    let inline: (String) -> AttributedString

    private static let maxColumn: CGFloat = 240
    private static let padding: CGFloat = 10

    /// Each column is as wide as its longest cell, capped, so long cells wrap and rows grow to fit.
    private var widths: [CGFloat] {
        let body = UIFont.preferredFont(forTextStyle: .subheadline)
        let bold = UIFont.systemFont(ofSize: body.pointSize, weight: .semibold)
        return (0..<table.columns).map { i in
            var w: CGFloat = 0
            for (r, cells) in ([table.header] + table.rows).enumerated() where i < cells.count {
                let plain = String(inline(cells[i]).characters)
                let size = (plain as NSString).size(withAttributes: [.font: r == 0 ? bold : body])
                w = max(w, ceil(size.width))
            }
            return min(max(w, 16), Self.maxColumn) + Self.padding * 2
        }
    }

    var body: some View {
        let widths = widths
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                row(table.header, header: true, widths: widths)
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, cells in
                    Divider()
                    row(cells, header: false, widths: widths)
                }
            }
            .fixedSize()
            .background(Color(.secondarySystemBackground).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(.separator)))
        }
    }

    private func row(_ cells: [String], header: Bool, widths: [CGFloat]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<table.columns, id: \.self) { i in
                Text(inline(i < cells.count ? cells[i] : ""))
                    .font(header ? .subheadline.weight(.semibold) : .subheadline)
                    .multilineTextAlignment(table.alignment(i).text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Self.padding)
                    .padding(.vertical, 7)
                    .frame(width: widths[i], alignment: table.alignment(i).frame)
            }
        }
        .background(header ? Color(.tertiarySystemBackground) : .clear)
    }
}

enum MarkdownBlock {
    case paragraph(String)
    case heading(Int, String)
    case list([ListItem])
    case table(Table)
    /// `nested`: indented under a list item.
    case code(String, nested: Bool)
    case quote(String)
    case rule

    struct ListItem {
        let depth: Int
        let ordered: Bool
        let marker: String
        let text: String
    }

    enum Align {
        case leading, center, trailing
        var text: TextAlignment { self == .center ? .center : self == .trailing ? .trailing : .leading }
        var frame: Alignment { self == .center ? .center : self == .trailing ? .trailing : .leading }
    }

    struct Table {
        let header: [String]
        let rows: [[String]]
        let aligns: [Align]
        var columns: Int { max(header.count, rows.map(\.count).max() ?? 0) }
        func alignment(_ i: Int) -> Align { i < aligns.count ? aligns[i] : .leading }
    }

    static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var i = 0

        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty { flushParagraph(); i += 1; continue }

            // Fenced code block
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = String(trimmed.prefix(3))
                // A fence indented under a list item: drop that indent from its lines.
                let indent = line.prefix { $0 == " " || $0 == "\t" }.count
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    let l = lines[i]
                    let lead = min(indent, l.prefix { $0 == " " || $0 == "\t" }.count)
                    code.append(String(l.dropFirst(lead))); i += 1
                }
                i += 1
                blocks.append(.code(code.joined(separator: "\n"), nested: indent > 0))
                continue
            }

            // Table: a pipe row followed by a separator row
            if trimmed.hasPrefix("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                flushParagraph()
                let header = cells(trimmed)
                let aligns = cells(lines[i + 1]).map { c -> Align in
                    let s = c.trimmingCharacters(in: .whitespaces)
                    return s.hasPrefix(":") && s.hasSuffix(":") ? .center : s.hasSuffix(":") ? .trailing : .leading
                }
                var rows: [[String]] = []
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    rows.append(cells(lines[i])); i += 1
                }
                blocks.append(.table(Table(header: header, rows: rows, aligns: aligns)))
                continue
            }

            // Heading
            if let m = trimmed.firstMatch(of: /^(#{1,6})\s+(.*)$/) {
                flushParagraph()
                blocks.append(.heading(m.1.count, String(m.2)))
                i += 1; continue
            }

            // Rule
            if trimmed.firstMatch(of: /^([-*_])(\s*\1){2,}$/) != nil {
                flushParagraph()
                blocks.append(.rule)
                i += 1; continue
            }

            // Quote
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
                continue
            }

            // List (bullets and numbers, nested by indentation; wrapped lines join the item)
            if listItem(line) != nil {
                flushParagraph()
                var items: [ListItem] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("```") || t.hasPrefix("~~~") {
                        break // a code block inside the list; the list carries on after it
                    } else if let item = listItem(lines[i]) {
                        items.append(item)
                    } else if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                              lines[i].first == " " || lines[i].first == "\t", let last = items.popLast() {
                        items.append(ListItem(depth: last.depth, ordered: last.ordered, marker: last.marker,
                                              text: last.text + "\n" + lines[i].trimmingCharacters(in: .whitespaces)))
                    } else {
                        break
                    }
                    i += 1
                }
                blocks.append(.list(items))
                continue
            }

            paragraph.append(line)
            i += 1
        }
        flushParagraph()
        return blocks
    }

    private static func listItem(_ line: String) -> ListItem? {
        guard let m = line.firstMatch(of: /^(\s*)([-*+]|\d{1,3}[.)])\s+(.*)$/) else { return nil }
        let indent = m.1.replacingOccurrences(of: "\t", with: "    ").count
        let depth = min(indent / 2, 4)
        let raw = String(m.2)
        let ordered = raw.first?.isNumber == true
        let bullets = ["•", "◦", "▪︎"]
        let marker = ordered ? raw.replacingOccurrences(of: ")", with: ".") : bullets[depth % bullets.count]
        var text = String(m.3)
        // Task list checkboxes
        if text.hasPrefix("[ ] ") { text = "☐ " + text.dropFirst(4) }
        else if text.lowercased().hasPrefix("[x] ") { text = "☑︎ " + text.dropFirst(4) }
        return ListItem(depth: depth, ordered: ordered, marker: marker, text: text)
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-"), t.contains("|") || t.hasPrefix(":") else { return false }
        return t.allSatisfy { "|:- ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") && !t.hasSuffix("\\|") { t.removeLast() }
        // Split on pipes that aren't escaped
        var out: [String] = [], cur = "", prev: Character = " "
        for ch in t {
            if ch == "|" && prev != "\\" { out.append(cur); cur = "" }
            else if ch == "|" { cur.removeLast(); cur.append(ch) }
            else { cur.append(ch) }
            prev = ch
        }
        out.append(cur)
        return out.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

#if DEBUG
/// Launch with RCS_MARKDOWN_DEMO=1 to check rendering.
struct MarkdownDemoView: View {
    static let sample = """
    The final set is the five you picked, in store/screenshots/picks/. Each is 1320×2868, the iPhone 6.9" size App Store Connect asks for.

    | # | File | Shot |
    |---|---|---|
    | 1 | 1-title.png | Title screen: the logo and the glowing door |
    | 2 | 2-emberfall.png | Emberfall, partly built: "More lights in the windows" |
    | 3 | 3-hollow-king.png | Berserker vs the Hollow King: a 12-sword runed link through Hex junk, 377 damage |
    | 4 | 4-drowned.png | Drowned Catacombs at Tide 2: a potion link through the water |
    | 5 | 5-heroes.png | Hero select: all six heroes |

    There are two alternates in picks/alternates/:
    - frozen-vault.png: the Frozen Vault, an 8-sword link through four frozen tiles for 168 damage, with "Frost +2.0" in the readout. It's the only shot that includes the ice fix.
    - **second.png**: another one, with `code` and a [link](https://claude.ai)
      - nested point
        continued on a wrapped line

    ## Next steps
    1. Upload to App Store Connect
    2. Check the 6.5" fallback
    3) Submit

    > A quoted note.

    ---

    ```swift
    let x = 42
    ```
    """

    var body: some View {
        NavigationStack {
            ScrollView { MarkdownView(Self.sample).padding() }
                .navigationTitle("Markdown")
        }
    }
}
#endif

/// A fenced code block that scrolls sideways, with a copy button.
private struct CodeBlock: View {
    let code: String
    @State private var copied = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code)
                .font(.footnote.monospaced())
                .padding(10)
                .padding(.trailing, 30) // room for the copy button on short lines
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            Button {
                UIPasteboard.general.string = code
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.medium))
                    .frame(width: 30, height: 30)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            .padding(4)
            .accessibilityLabel(copied ? "Copied" : "Copy code")
        }
    }
}
