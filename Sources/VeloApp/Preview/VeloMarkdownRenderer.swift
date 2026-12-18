import AppKit
import Foundation

// MARK: - Full Native CommonMark + GFM Markdown Renderer (Zero WebViews)

public struct VeloMarkdownHeading: Sendable, Equatable {
    public let level: Int
    public let title: String
    public let utf16Offset: Int
}

public struct VeloMarkdownRenderOutput {
    public let attributedString: NSAttributedString
    public let headings: [VeloMarkdownHeading]
}

@MainActor
public enum VeloMarkdownRenderer {

    public static func render(
        markdown raw: String,
        baseURL: URL? = nil,
        maxImageWidth: CGFloat = 380
    ) -> VeloMarkdownRenderOutput {
        let out = NSMutableAttributedString()
        var headings: [VeloMarkdownHeading] = []

        // Normalize CRLF -> LF
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Blank line
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 2. Fenced Code Block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fenceChar: Character = trimmed.hasPrefix("```") ? "`" : "~"
                let fenceLen = trimmed.prefix(while: { $0 == fenceChar }).count
                let lang = String(trimmed.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces)
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.prefix(while: { $0 == fenceChar }).count >= fenceLen &&
                        t.drop(while: { $0 == fenceChar }).trimmingCharacters(in: .whitespaces).isEmpty {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                appendCodeBlock(codeLines.joined(separator: "\n"), language: lang, to: out)
                continue
            }

            // 3. Display Math Block ($$ ... $$)
            if trimmed.hasPrefix("$$") {
                var mathLines: [String] = []
                let restFirst = String(trimmed.dropFirst(2))
                if restFirst.hasSuffix("$$") && restFirst.count >= 2 {
                    mathLines.append(String(restFirst.dropLast(2)))
                    i += 1
                } else {
                    if !restFirst.isEmpty { mathLines.append(restFirst) }
                    i += 1
                    while i < lines.count {
                        let t = lines[i].trimmingCharacters(in: .whitespaces)
                        if t.hasSuffix("$$") {
                            let pre = String(t.dropLast(2))
                            if !pre.isEmpty { mathLines.append(pre) }
                            i += 1
                            break
                        }
                        mathLines.append(lines[i])
                        i += 1
                    }
                }
                appendMathBlock(mathLines.joined(separator: "\n"), to: out)
                continue
            }

            // 4. Horizontal Rule (---, ***, ___)
            if isHorizontalRule(trimmed) {
                appendHorizontalRule(to: out)
                i += 1
                continue
            }

            // 5. ATX Heading (# .. ######)
            if let (level, title) = parseATXHeading(trimmed) {
                let offset = out.length
                headings.append(VeloMarkdownHeading(level: level, title: stripInlineSyntax(title), utf16Offset: offset))
                appendHeading(title, level: level, baseURL: baseURL, to: out)
                i += 1
                continue
            }

            // 6. Setext Heading (Title \n === or ---)
            if i + 1 < lines.count {
                let nextTrim = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if !nextTrim.isEmpty && (nextTrim.allSatisfy({ $0 == "=" }) || nextTrim.allSatisfy({ $0 == "-" })) && nextTrim.count >= 3 && !trimmed.hasPrefix(">") && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("*") && !trimmed.hasPrefix("|") {
                    let level = nextTrim.first == "=" ? 1 : 2
                    let offset = out.length
                    headings.append(VeloMarkdownHeading(level: level, title: stripInlineSyntax(trimmed), utf16Offset: offset))
                    appendHeading(trimmed, level: level, baseURL: baseURL, to: out)
                    i += 2
                    continue
                }
            }

            // 7. GFM Table (header row + |---|---| delimiter row)
            if i + 1 < lines.count && isTableRow(trimmed) && isTableDelimiterRow(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                let headerCells = parseTableCells(trimmed)
                let alignments = parseTableAlignments(lines[i + 1].trimmingCharacters(in: .whitespaces))
                i += 2
                var bodyRows: [[String]] = []
                while i < lines.count {
                    let rt = lines[i].trimmingCharacters(in: .whitespaces)
                    if rt.isEmpty || !isTableRow(rt) { break }
                    bodyRows.append(parseTableCells(rt))
                    i += 1
                }
                appendGFMTable(headers: headerCells, alignments: alignments, rows: bodyRows, baseURL: baseURL, to: out)
                continue
            }

            // 8. Blockquote & GitHub Callout Alerts (> [!NOTE], > [!TIP], > [!IMPORTANT], > [!WARNING], > [!CAUTION])
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    if qt.hasPrefix(">") {
                        var content = String(qt.dropFirst())
                        if content.hasPrefix(" ") { content.removeFirst() }
                        quoteLines.append(content)
                        i += 1
                    } else if qt.isEmpty {
                        break
                    } else {
                        break
                    }
                }
                appendBlockquoteOrAlert(quoteLines, baseURL: baseURL, to: out)
                continue
            }

            // 9. Footnote Definition ([^id]: text)
            if trimmed.hasPrefix("[^"), let closeColon = trimmed.range(of: "]:") {
                let fnID = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<closeColon.lowerBound])
                let fnText = String(trimmed[closeColon.upperBound...]).trimmingCharacters(in: .whitespaces)
                appendFootnoteDefinition(id: fnID, text: fnText, baseURL: baseURL, to: out)
                i += 1
                continue
            }

            // 10. Unordered, Ordered, and Task Lists (with arbitrary indentation nesting)
            if let firstList = parseListItem(line) {
                var listItems: [ParsedListItem] = [firstList]
                i += 1
                while i < lines.count {
                    if let nextItem = parseListItem(lines[i]) {
                        listItems.append(nextItem)
                        i += 1
                    } else if lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        // Look ahead one line for loose list continuation
                        if i + 1 < lines.count, parseListItem(lines[i + 1]) != nil {
                            i += 1
                            continue
                        }
                        break
                    } else if lines[i].hasPrefix("  ") || lines[i].hasPrefix("\t") {
                        // Continuation line of previous list item
                        if var last = listItems.popLast() {
                            last.text += " " + lines[i].trimmingCharacters(in: .whitespaces)
                            listItems.append(last)
                        }
                        i += 1
                    } else {
                        break
                    }
                }
                appendList(listItems, baseURL: baseURL, maxImageWidth: maxImageWidth, to: out)
                continue
            }

            // 11. Standalone Block Image (`![alt](path)`)
            if let (alt, imgPath) = parseStandaloneImage(trimmed) {
                appendImageBlock(alt: alt, path: imgPath, baseURL: baseURL, maxWidth: maxImageWidth, to: out)
                i += 1
                continue
            }

            // 12. Paragraph (coalesce contiguous plain text lines)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextLine = lines[i]
                let nt = nextLine.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty ||
                    nt.hasPrefix("#") ||
                    nt.hasPrefix("```") || nt.hasPrefix("~~~") ||
                    nt.hasPrefix("$$") ||
                    nt.hasPrefix(">") ||
                    isHorizontalRule(nt) ||
                    parseListItem(nextLine) != nil ||
                    (i + 1 < lines.count && isTableRow(nt) && isTableDelimiterRow(lines[i + 1].trimmingCharacters(in: .whitespaces))) {
                    break
                }
                // Check Setext heading underline for next line
                if i + 1 < lines.count {
                    let nn = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if nn.count >= 3 && (nn.allSatisfy({ $0 == "=" }) || nn.allSatisfy({ $0 == "-" })) {
                        break
                    }
                }
                paraLines.append(nextLine)
                i += 1
            }

            let joined = paraLines.enumerated().map { idx, rawLn -> String in
                if idx < paraLines.count - 1 && (rawLn.hasSuffix("  ") || rawLn.hasSuffix("\\")) {
                    let stripped = rawLn.hasSuffix("\\") ? String(rawLn.dropLast()) : rawLn.trimmingCharacters(in: .whitespaces)
                    return stripped + "\n"
                }
                return rawLn.trimmingCharacters(in: .whitespaces) + (idx < paraLines.count - 1 ? " " : "")
            }.joined()

            appendParagraph(joined, baseURL: baseURL, maxImageWidth: maxImageWidth, to: out)
        }

        return VeloMarkdownRenderOutput(attributedString: out, headings: headings)
    }

    // MARK: - Block Builders

    private static func appendHeading(_ text: String, level: Int, baseURL: URL?, to out: NSMutableAttributedString) {
        let sizes: [CGFloat] = [21, 17, 14.5, 13, 12, 11.5]
        let weights: [NSFont.Weight] = [.bold, .semibold, .semibold, .semibold, .semibold, .medium]
        let idx = max(0, min(5, level - 1))
        let font = NSFont.systemFont(ofSize: sizes[idx], weight: weights[idx])
        let color: NSColor = (level == 6) ? .secondaryLabelColor : .labelColor

        let para = NSMutableParagraphStyle()
        para.paragraphSpacingBefore = out.length == 0 ? 2 : (level <= 2 ? 14 : 10)
        para.paragraphSpacing = level <= 2 ? 6 : 4
        para.lineSpacing = 2

        if level <= 2 {
            let block = NSTextBlock()
            block.setValue(100, type: .percentageValueType, for: .width)
            block.setWidth(0.75, type: .absoluteValueType, for: .border, edge: .maxY)
            block.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
            block.setBorderColor(NSColor.separatorColor.withAlphaComponent(0.55), for: .maxY)
            para.textBlocks = [block]
        }

        let inline = renderInline(text, baseFont: font, baseColor: color, baseURL: baseURL)
        inline.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: inline.length))
        inline.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: para]))
        out.append(inline)
    }

    private static func appendParagraph(_ text: String, baseURL: URL?, maxImageWidth: CGFloat, to out: NSMutableAttributedString) {
        let baseFont = NSFont.systemFont(ofSize: 13)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.5
        para.paragraphSpacing = 8

        let inline = renderInline(text, baseFont: baseFont, baseColor: .labelColor, baseURL: baseURL, maxImageWidth: maxImageWidth)
        inline.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: inline.length))
        inline.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
        out.append(inline)
    }

    private static func appendHorizontalRule(to out: NSMutableAttributedString) {
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(1.0, type: .absoluteValueType, for: .border, edge: .maxY)
        block.setWidth(6, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .margin, edge: .maxY)
        block.setBorderColor(NSColor.separatorColor.withAlphaComponent(0.75), for: .maxY)

        let para = NSMutableParagraphStyle()
        para.textBlocks = [block]
        out.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 2),
            .paragraphStyle: para
        ]))
    }

    private static func appendCodeBlock(_ code: String, language: String, to out: NSMutableAttributedString) {
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0)
        block.setBorderColor(NSColor.separatorColor.withAlphaComponent(0.5))
        block.setWidth(0.75, type: .absoluteValueType, for: .border)
        block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxY)
        block.setWidth(11, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(11, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .margin, edge: .maxY)

        let para = NSMutableParagraphStyle()
        para.textBlocks = [block]
        para.lineSpacing = 2.0

        if !language.isEmpty {
            let hdrPara = NSMutableParagraphStyle()
            hdrPara.textBlocks = [block]
            hdrPara.paragraphSpacing = 4
            out.append(NSAttributedString(
                string: language.uppercased() + "\n",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: hdrPara
                ]
            ))
        }

        let highlighted = highlightCode(code, language: language)
        highlighted.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: highlighted.length))
        highlighted.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .paragraphStyle: para
        ]))
        out.append(highlighted)
    }

    private static func appendMathBlock(_ latex: String, to out: NSMutableAttributedString) {
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.07)
        block.setBorderColor(NSColor.controlAccentColor.withAlphaComponent(0.35), for: .minX)
        block.setWidth(2.5, type: .absoluteValueType, for: .border, edge: .minX)
        block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxY)
        block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .margin, edge: .maxY)

        let para = NSMutableParagraphStyle()
        para.textBlocks = [block]
        para.alignment = .center
        para.lineSpacing = 3

        let mathFont = NSFont(name: "Times New Roman Italic", size: 14.5)
            ?? NSFontManager.shared.convert(NSFont.systemFont(ofSize: 14), toHaveTrait: .italicFontMask)
        let pretty = beautifyLatexMath(latex.trimmingCharacters(in: .whitespacesAndNewlines))
        out.append(NSAttributedString(string: pretty + "\n", attributes: [
            .font: mathFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para
        ]))
    }

    private static func appendBlockquoteOrAlert(_ lines: [String], baseURL: URL?, to out: NSMutableAttributedString) {
        guard !lines.isEmpty else { return }

        struct AlertStyle {
            let badge: String
            let color: NSColor
            let bodyLines: [String]
        }

        let firstTrim = lines[0].trimmingCharacters(in: .whitespaces)
        var alert: AlertStyle? = nil
        let alertDefs: [(String, String, NSColor)] = [
            ("[!NOTE]", "ℹ️  NOTE", .systemBlue),
            ("[!TIP]", "💡  TIP", .systemGreen),
            ("[!IMPORTANT]", "⚡  IMPORTANT", .systemPurple),
            ("[!WARNING]", "⚠️  WARNING", .systemOrange),
            ("[!CAUTION]", "🛑  CAUTION", .systemRed)
        ]
        for (tag, badge, color) in alertDefs {
            if firstTrim.uppercased().hasPrefix(tag) {
                let remainder = String(firstTrim.dropFirst(tag.count)).trimmingCharacters(in: .whitespaces)
                var body = Array(lines.dropFirst())
                if !remainder.isEmpty { body.insert(remainder, at: 0) }
                alert = AlertStyle(badge: badge, color: color, bodyLines: body)
                break
            }
        }

        let accentColor = alert?.color ?? NSColor.secondaryLabelColor
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.backgroundColor = alert != nil
            ? accentColor.withAlphaComponent(0.10)
            : NSColor(calibratedWhite: 0.14, alpha: 0.55)
        block.setBorderColor(accentColor.withAlphaComponent(0.85), for: .minX)
        block.setWidth(3.0, type: .absoluteValueType, for: .border, edge: .minX)
        block.setWidth(7, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(7, type: .absoluteValueType, for: .padding, edge: .maxY)
        block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(8, type: .absoluteValueType, for: .margin, edge: .maxY)

        if let alert {
            let hdrPara = NSMutableParagraphStyle()
            hdrPara.textBlocks = [block]
            hdrPara.paragraphSpacing = 4
            out.append(NSAttributedString(string: alert.badge + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: alert.color,
                .paragraphStyle: hdrPara
            ]))
        }

        let bodyLines = alert?.bodyLines ?? lines
        let joined = bodyLines.joined(separator: "\n")
        let bodyFont = alert != nil
            ? NSFont.systemFont(ofSize: 12.5)
            : NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12.5), toHaveTrait: .italicFontMask)
        let bodyColor: NSColor = alert != nil ? .labelColor : .secondaryLabelColor
        let para = NSMutableParagraphStyle()
        para.textBlocks = [block]
        para.lineSpacing = 3

        let inline = renderInline(joined, baseFont: bodyFont, baseColor: bodyColor, baseURL: baseURL)
        inline.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: inline.length))
        inline.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: para]))
        out.append(inline)
    }

    private static func appendGFMTable(
        headers: [String],
        alignments: [NSTextAlignment],
        rows: [[String]],
        baseURL: URL?,
        to out: NSMutableAttributedString
    ) {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 1)
        guard colCount > 0 else { return }

        let table = NSTextTable()
        table.numberOfColumns = colCount
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setValue(100, type: .percentageValueType, for: .width)
        table.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        table.setWidth(10, type: .absoluteValueType, for: .margin, edge: .maxY)

        let borderColor = NSColor.separatorColor.withAlphaComponent(0.65)
        let headerBg = NSColor(calibratedWhite: 0.19, alpha: 1.0)
        let evenBg = NSColor(calibratedWhite: 0.11, alpha: 0.7)
        let oddBg = NSColor(calibratedWhite: 0.14, alpha: 0.7)

        func appendCell(row: Int, col: Int, text: String, isHeader: Bool) {
            let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: col, columnSpan: 1)
            cell.backgroundColor = isHeader ? headerBg : (row % 2 == 1 ? evenBg : oddBg)
            cell.setBorderColor(borderColor)
            cell.setWidth(0.75, type: .absoluteValueType, for: .border)
            cell.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
            cell.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)
            cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
            cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)

            let para = NSMutableParagraphStyle()
            para.textBlocks = [cell]
            para.alignment = col < alignments.count ? alignments[col] : .left
            para.lineSpacing = 2

            let font = isHeader
                ? NSFont.systemFont(ofSize: 12, weight: .semibold)
                : NSFont.systemFont(ofSize: 12, weight: .regular)
            let content = renderInline(text, baseFont: font, baseColor: .labelColor, baseURL: baseURL)
            if content.length == 0 {
                content.append(NSAttributedString(string: " ", attributes: [.font: font]))
            }
            content.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: content.length))
            content.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: para]))
            out.append(content)
        }

        for c in 0..<colCount {
            let txt = c < headers.count ? headers[c] : ""
            appendCell(row: 0, col: c, text: txt, isHeader: true)
        }
        for (rIdx, row) in rows.enumerated() {
            for c in 0..<colCount {
                let txt = c < row.count ? row[c] : ""
                appendCell(row: rIdx + 1, col: c, text: txt, isHeader: false)
            }
        }
    }

    private struct ParsedListItem {
        let indentLevel: Int
        let orderedNumber: String?
        let taskChecked: Bool?
        var text: String
    }

    private static func appendList(
        _ items: [ParsedListItem],
        baseURL: URL?,
        maxImageWidth: CGFloat,
        to out: NSMutableAttributedString
    ) {
        let bullets = ["•", "◦", "▪", "▫"]
        let baseFont = NSFont.systemFont(ofSize: 13)

        for (idx, item) in items.enumerated() {
            let level = min(item.indentLevel, 5)
            let leftIndent = CGFloat(level) * 18.0 + 10.0
            let bodyIndent = leftIndent + 18.0

            let para = NSMutableParagraphStyle()
            para.firstLineHeadIndent = leftIndent
            para.headIndent = bodyIndent
            para.tabStops = [NSTextTab(textAlignment: .left, location: bodyIndent)]
            para.lineSpacing = 2.5
            para.paragraphSpacing = (idx == items.count - 1) ? 8 : 3

            let markerStr: String
            let markerColor: NSColor
            if let checked = item.taskChecked {
                markerStr = checked ? "☑\t" : "☐\t"
                markerColor = checked ? .systemGreen : .secondaryLabelColor
            } else if let num = item.orderedNumber {
                markerStr = "\(num).\t"
                markerColor = .secondaryLabelColor
            } else {
                markerStr = "\(bullets[level % bullets.count])\t"
                markerColor = .controlAccentColor
            }

            let lineAttr = NSMutableAttributedString(string: markerStr, attributes: [
                .font: NSFont.systemFont(ofSize: item.taskChecked != nil ? 13.5 : 13, weight: .medium),
                .foregroundColor: markerColor,
                .paragraphStyle: para
            ])

            let textColor: NSColor = (item.taskChecked == true) ? .secondaryLabelColor : .labelColor
            let inline = renderInline(item.text, baseFont: baseFont, baseColor: textColor, baseURL: baseURL, maxImageWidth: maxImageWidth)
            if item.taskChecked == true {
                inline.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: inline.length))
            }
            inline.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: inline.length))
            lineAttr.append(inline)
            lineAttr.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
            out.append(lineAttr)
        }
    }

    private static func appendFootnoteDefinition(id: String, text: String, baseURL: URL?, to out: NSMutableAttributedString) {
        let font = NSFont.systemFont(ofSize: 11.5)
        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = 6
        para.headIndent = 24
        para.paragraphSpacing = 4

        let attr = NSMutableAttributedString(string: "[\(id)] ", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.controlAccentColor,
            .paragraphStyle: para
        ])
        let body = renderInline(text, baseFont: font, baseColor: .secondaryLabelColor, baseURL: baseURL)
        body.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: body.length))
        attr.append(body)
        attr.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: para]))
        out.append(attr)
    }

    private static func appendImageBlock(alt: String, path: String, baseURL: URL?, maxWidth: CGFloat, to out: NSMutableAttributedString) {
        if let attachmentAttr = makeImageAttachment(path: path, baseURL: baseURL, maxWidth: maxWidth) {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.paragraphSpacingBefore = 6
            para.paragraphSpacing = 4
            let mut = NSMutableAttributedString(attributedString: attachmentAttr)
            mut.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: mut.length))
            mut.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: para]))
            out.append(mut)
            if !alt.isEmpty {
                let capPara = NSMutableParagraphStyle()
                capPara.alignment = .center
                capPara.paragraphSpacing = 8
                out.append(NSAttributedString(string: alt + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: capPara
                ]))
            }
            return
        }

        // Fallback badge for remote/missing images (zero network fetch!)
        let para = NSMutableParagraphStyle()
        para.paragraphSpacing = 6
        out.append(NSAttributedString(string: "🖼 \(alt.isEmpty ? path : alt) (\(path))\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para
        ]))
    }

    private static func makeImageAttachment(path: String, baseURL: URL?, maxWidth: CGFloat) -> NSAttributedString? {
        if path.hasPrefix("http://") || path.hasPrefix("https://") { return nil }
        let resolved: URL
        if path.hasPrefix("/") {
            resolved = URL(fileURLWithPath: path)
        } else if let baseURL {
            resolved = baseURL.appendingPathComponent(path)
        } else {
            return nil
        }

        // Never materialize SF_DATALESS cloud stubs!
        var st = stat()
        guard lstat(resolved.path, &st) == 0,
              (st.st_flags & UInt32(SF_DATALESS)) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        guard let img = NSImage(contentsOf: resolved), img.size.width > 0, img.size.height > 0 else {
            return nil
        }
        let scale = min(1.0, maxWidth / img.size.width)
        let targetSize = NSSize(width: floor(img.size.width * scale), height: floor(img.size.height * scale))
        let scaled = NSImage(size: targetSize)
        scaled.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .copy, fraction: 1.0)
        scaled.unlockFocus()

        let att = NSTextAttachment()
        att.image = scaled
        return NSAttributedString(attachment: att)
    }

    // MARK: - Complete Inline CommonMark + GFM Parser

    private static func renderInline(
        _ input: String,
        baseFont: NSFont,
        baseColor: NSColor,
        baseURL: URL?,
        maxImageWidth: CGFloat = 320
    ) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        let chars = Array(input)
        let n = chars.count
        var i = 0
        var plainBuf = ""

        func flushPlain() {
            guard !plainBuf.isEmpty else { return }
            out.append(NSAttributedString(string: plainBuf, attributes: [
                .font: baseFont,
                .foregroundColor: baseColor
            ]))
            plainBuf.removeAll(keepingCapacity: true)
        }

        while i < n {
            let c = chars[i]

            // 1. Backslash escape
            if c == "\\" && i + 1 < n {
                let next = chars[i + 1]
                if "\\`*_{}[]()#+-.!|~<>".contains(next) {
                    plainBuf.append(next)
                    i += 2
                    continue
                }
            }

            // 2. Inline code span (`...` or ``...``)
            if c == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let closeIdx = findClosingTicks(chars, from: i + ticks, tickCount: ticks) {
                    flushPlain()
                    var codeStr = String(chars[(i + ticks)..<closeIdx])
                    if codeStr.hasPrefix(" ") && codeStr.hasSuffix(" ") && codeStr.count >= 2 && !codeStr.allSatisfy({ $0 == " " }) {
                        codeStr.removeFirst()
                        codeStr.removeLast()
                    }
                    let codeFont = NSFont.monospacedSystemFont(ofSize: max(10.5, baseFont.pointSize - 1.0), weight: .regular)
                    out.append(NSAttributedString(string: " \(codeStr) ", attributes: [
                        .font: codeFont,
                        .foregroundColor: NSColor.systemTeal,
                        .backgroundColor: NSColor(calibratedWhite: 0.17, alpha: 0.9)
                    ]))
                    i = closeIdx + ticks
                    continue
                }
            }

            // 3. Inline image `![alt](url)`
            if c == "!" && i + 1 < n && chars[i + 1] == "[" {
                if let (alt, urlStr, endIdx) = parseBracketParen(chars, from: i + 1) {
                    flushPlain()
                    if let att = makeImageAttachment(path: urlStr, baseURL: baseURL, maxWidth: maxImageWidth) {
                        out.append(att)
                    } else {
                        out.append(NSAttributedString(string: "[🖼 \(alt.isEmpty ? urlStr : alt)]", attributes: [
                            .font: baseFont,
                            .foregroundColor: NSColor.secondaryLabelColor
                        ]))
                    }
                    i = endIdx
                    continue
                }
            }

            // 4. Footnote ref `[^id]`
            if c == "[" && i + 1 < n && chars[i + 1] == "^" {
                if let close = chars[(i + 2)...].firstIndex(of: "]") {
                    flushPlain()
                    let fid = String(chars[(i + 2)..<close])
                    out.append(NSAttributedString(string: "[\(fid)]", attributes: [
                        .font: NSFont.systemFont(ofSize: max(9, baseFont.pointSize - 3.5), weight: .semibold),
                        .foregroundColor: NSColor.controlAccentColor,
                        .baselineOffset: 4
                    ]))
                    i = close + 1
                    continue
                }
            }

            // 5. Link `[label](url)`
            if c == "[" {
                if let (label, urlStr, endIdx) = parseBracketParen(chars, from: i) {
                    flushPlain()
                    let linkAttr = renderInline(label, baseFont: baseFont, baseColor: .linkColor, baseURL: baseURL, maxImageWidth: maxImageWidth)
                    let fullRange = NSRange(location: 0, length: linkAttr.length)
                    linkAttr.addAttribute(.foregroundColor, value: NSColor.linkColor, range: fullRange)
                    linkAttr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: fullRange)
                    if let url = URL(string: urlStr) {
                        linkAttr.addAttribute(.link, value: url, range: fullRange)
                    } else if let baseURL {
                        linkAttr.addAttribute(.link, value: baseURL.appendingPathComponent(urlStr), range: fullRange)
                    }
                    out.append(linkAttr)
                    i = endIdx
                    continue
                }
            }

            // 6. Autolink `<https://...>`
            if c == "<" {
                if let close = chars[(i + 1)...].firstIndex(of: ">") {
                    let inner = String(chars[(i + 1)..<close])
                    if inner.hasPrefix("http://") || inner.hasPrefix("https://") || inner.contains("@") {
                        flushPlain()
                        let linkURL = inner.contains("@") && !inner.hasPrefix("http") ? URL(string: "mailto:\(inner)") : URL(string: inner)
                        var attrs: [NSAttributedString.Key: Any] = [
                            .font: baseFont,
                            .foregroundColor: NSColor.linkColor,
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ]
                        if let linkURL { attrs[.link] = linkURL }
                        out.append(NSAttributedString(string: inner, attributes: attrs))
                        i = close + 1
                        continue
                    }
                }
            }

            // 7. Bold + Italic `***...***` or `___...___`
            if (c == "*" || c == "_") && i + 2 < n && chars[i + 1] == c && chars[i + 2] == c {
                if let close = findClosingDelim(chars, from: i + 3, delim: c, count: 3) {
                    flushPlain()
                    let inner = String(chars[(i + 3)..<close])
                    let biFont = NSFontManager.shared.convert(
                        NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask),
                        toHaveTrait: .italicFontMask
                    )
                    out.append(renderInline(inner, baseFont: biFont, baseColor: baseColor, baseURL: baseURL, maxImageWidth: maxImageWidth))
                    i = close + 3
                    continue
                }
            }

            // 8. Bold `**...**` or `__...__`
            if (c == "*" || c == "_") && i + 1 < n && chars[i + 1] == c {
                if let close = findClosingDelim(chars, from: i + 2, delim: c, count: 2) {
                    flushPlain()
                    let inner = String(chars[(i + 2)..<close])
                    let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
                    out.append(renderInline(inner, baseFont: boldFont, baseColor: baseColor, baseURL: baseURL, maxImageWidth: maxImageWidth))
                    i = close + 2
                    continue
                }
            }

            // 9. Strikethrough `~~...~~`
            if c == "~" && i + 1 < n && chars[i + 1] == "~" {
                if let close = findClosingDelim(chars, from: i + 2, delim: "~", count: 2) {
                    flushPlain()
                    let inner = String(chars[(i + 2)..<close])
                    let struck = renderInline(inner, baseFont: baseFont, baseColor: .secondaryLabelColor, baseURL: baseURL, maxImageWidth: maxImageWidth)
                    struck.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: struck.length))
                    out.append(struck)
                    i = close + 2
                    continue
                }
            }

            // 10. Italic `*...*` or `_..._` (avoid breaking `snake_case_identifiers`!)
            if c == "*" || (c == "_" && (i == 0 || !chars[i - 1].isLetter && !chars[i - 1].isNumber)) {
                if i + 1 < n && !chars[i + 1].isWhitespace,
                   let close = findClosingDelim(chars, from: i + 1, delim: c, count: 1) {
                    let validEnd = (c == "*") || (close + 1 >= n || (!chars[close + 1].isLetter && !chars[close + 1].isNumber))
                    if validEnd && close > i + 1 && !chars[close - 1].isWhitespace {
                        flushPlain()
                        let inner = String(chars[(i + 1)..<close])
                        let italFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
                        out.append(renderInline(inner, baseFont: italFont, baseColor: baseColor, baseURL: baseURL, maxImageWidth: maxImageWidth))
                        i = close + 1
                        continue
                    }
                }
            }

            // 11. Inline Math `$...$`
            if c == "$" && i + 1 < n && chars[i + 1] != "$" && !chars[i + 1].isWhitespace {
                if let close = findClosingDelim(chars, from: i + 1, delim: "$", count: 1),
                   close > i + 1 && !chars[close - 1].isWhitespace {
                    flushPlain()
                    let inner = String(chars[(i + 1)..<close])
                    let mathFont = NSFont(name: "Times New Roman Italic", size: baseFont.pointSize + 0.5)
                        ?? NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
                    out.append(NSAttributedString(string: beautifyLatexMath(inner), attributes: [
                        .font: mathFont,
                        .foregroundColor: NSColor.systemIndigo
                    ]))
                    i = close + 1
                    continue
                }
            }

            // 12. Bare https:// autolink
            if c == "h" && i + 8 < n {
                let rem = String(chars[i..<min(n, i + 8)])
                if rem.hasPrefix("https://") || rem.hasPrefix("http://") {
                    var end = i
                    while end < n && !chars[end].isWhitespace && !")]}>,\"".contains(chars[end]) {
                        end += 1
                    }
                    let urlStr = String(chars[i..<end])
                    if let url = URL(string: urlStr) {
                        flushPlain()
                        out.append(NSAttributedString(string: urlStr, attributes: [
                            .font: baseFont,
                            .foregroundColor: NSColor.linkColor,
                            .underlineStyle: NSUnderlineStyle.single.rawValue,
                            .link: url
                        ]))
                        i = end
                        continue
                    }
                }
            }

            plainBuf.append(c)
            i += 1
        }

        flushPlain()
        return out
    }

    // MARK: - Syntax Highlighting for Fenced Code Blocks

    private static func highlightCode(_ code: String, language: String) -> NSMutableAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let out = NSMutableAttributedString(string: code, attributes: [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1.0)
        ])
        let ns = code as NSString
        let full = NSRange(location: 0, length: ns.length)
        let lang = language.lowercased()

        func paint(_ pattern: String, color: NSColor, options: NSRegularExpression.Options = [.anchorsMatchLines]) {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            rx.enumerateMatches(in: code, options: [], range: full) { m, _, _ in
                if let r = m?.range { out.addAttribute(.foregroundColor, value: color, range: r) }
            }
        }

        // Numbers
        paint("\\b(?:0x[0-9a-fA-F_]+|[0-9][0-9_]*(?:\\.[0-9_]+)?)\\b", color: .systemOrange)
        // Types / Capitalized identifiers
        paint("\\b[A-Z][A-Za-z0-9_]*\\b", color: .systemCyan)
        // Language keywords
        let kwPattern: String
        switch lang {
        case "json", "jsonl":
            kwPattern = "\\b(?:true|false|null)\\b"
        case "python", "py":
            kwPattern = "\\b(?:def|class|import|from|as|return|if|elif|else|for|while|with|try|except|finally|yield|async|await|lambda|pass|break|continue|in|not|and|or|is|None|True|False)\\b"
        case "bash", "sh", "zsh", "shell":
            kwPattern = "\\b(?:if|then|else|elif|fi|for|do|done|while|case|esac|function|export|local|return|echo|exit)\\b"
        case "sql":
            kwPattern = "\\b(?:SELECT|FROM|WHERE|JOIN|LEFT|RIGHT|INNER|OUTER|ON|GROUP|BY|ORDER|LIMIT|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|INDEX|VIEW|PRIMARY|KEY|NOT|NULL|INTEGER|TEXT|REAL|BLOB|AS|AND|OR)\\b"
        default:
            kwPattern = "\\b(?:import|struct|class|enum|protocol|extension|func|let|var|public|private|internal|fileprivate|final|static|override|mutating|async|await|throws|throw|try|catch|guard|if|else|switch|case|default|for|while|repeat|return|break|continue|defer|where|in|self|Self|nil|true|false|typedef|const|volatile|sizeof|uint32_t|uint64_t|int32_t|int64_t|size_t|void|char|bool|int|float|double|fn|pub|mod|use|match|impl|trait|type|interface|export|function|new)\\b"
        }
        paint(kwPattern, color: .systemPink)
        // Attributes / Preprocessor
        paint("(?:@[A-Za-z_][A-Za-z0-9_]*|^\\s*#[a-z]+)", color: .systemPurple)
        // Strings
        paint("\"(?:[^\"\\\\]|\\\\.)*\"|'(?:[^'\\\\]|\\\\.)*'", color: .systemGreen, options: [])
        // JSON keys
        if lang == "json" || lang == "jsonl" {
            paint("\"(?:[^\"\\\\]|\\\\.)*\"(?=\\s*:)", color: .systemTeal, options: [])
        }
        // Comments (last so they override keywords inside comments)
        paint("//.*$|#[^!\\[\\{].*$", color: .systemGray)
        paint("/\\*[\\s\\S]*?\\*/", color: .systemGray, options: [])
        return out
    }

    // MARK: - Parsing Utilities

    private static func parseATXHeading(_ trimmed: String) -> (Int, String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard !hashes.isEmpty && hashes.count <= 6 else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("#") { title.removeLast() }
        return (hashes.count, title.trimmingCharacters(in: .whitespaces))
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, (first == "-" || first == "*" || first == "_") else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableRow(_ trimmed: String) -> Bool {
        trimmed.contains("|") && !trimmed.hasPrefix("```")
    }

    private static func isTableDelimiterRow(_ trimmed: String) -> Bool {
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let cells = parseTableCells(trimmed)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard s.contains("-") else { return false }
            return s.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func parseTableCells(_ trimmed: String) -> [String] {
        var s = trimmed
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }
        var cells: [String] = []
        var cur = ""
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && chars[i + 1] == "|" {
                cur.append("|")
                i += 2
            } else if chars[i] == "|" {
                cells.append(cur.trimmingCharacters(in: .whitespaces))
                cur = ""
                i += 1
            } else {
                cur.append(chars[i])
                i += 1
            }
        }
        cells.append(cur.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseTableAlignments(_ trimmed: String) -> [NSTextAlignment] {
        parseTableCells(trimmed).map { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            let left = s.hasPrefix(":")
            let right = s.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            return .left
        }
    }

    private static func parseListItem(_ rawLine: String) -> ParsedListItem? {
        var leadingSpaces = 0
        for c in rawLine {
            if c == " " { leadingSpaces += 1 }
            else if c == "\t" { leadingSpaces += 4 }
            else { break }
        }
        let indent = leadingSpaces / 2
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }

        // Unordered (`- `, `* `, `+ `) + GFM Task List (`- [x] `, `- [ ] `)
        if (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ")) {
            let body = String(trimmed.dropFirst(2))
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
                return ParsedListItem(indentLevel: indent, orderedNumber: nil, taskChecked: true, text: String(body.dropFirst(4)))
            }
            if body.hasPrefix("[ ] ") {
                return ParsedListItem(indentLevel: indent, orderedNumber: nil, taskChecked: false, text: String(body.dropFirst(4)))
            }
            return ParsedListItem(indentLevel: indent, orderedNumber: nil, taskChecked: nil, text: body)
        }

        // Ordered (`1. `, `23) `)
        let digits = trimmed.prefix(while: { $0.isNumber })
        if !digits.isEmpty && digits.count <= 4 {
            let afterDigits = trimmed.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                return ParsedListItem(
                    indentLevel: indent,
                    orderedNumber: String(digits),
                    taskChecked: nil,
                    text: String(afterDigits.dropFirst(2))
                )
            }
        }
        return nil
    }

    private static func parseStandaloneImage(_ trimmed: String) -> (String, String)? {
        guard trimmed.hasPrefix("![") else { return nil }
        let chars = Array(trimmed)
        if let (alt, url, endIdx) = parseBracketParen(chars, from: 1), endIdx == chars.count {
            return (alt, url)
        }
        return nil
    }

    private static func findClosingTicks(_ chars: [Character], from start: Int, tickCount: Int) -> Int? {
        var i = start
        while i + tickCount <= chars.count {
            if chars[i] == "`" {
                var run = 0
                while i + run < chars.count && chars[i + run] == "`" { run += 1 }
                if run == tickCount { return i }
                i += run
                continue
            }
            i += 1
        }
        return nil
    }

    private static func findClosingDelim(_ chars: [Character], from start: Int, delim: Character, count: Int) -> Int? {
        var i = start
        while i + count <= chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            var ok = true
            for k in 0..<count where chars[i + k] != delim {
                ok = false
                break
            }
            if ok { return i }
            i += 1
        }
        return nil
    }

    private static func parseBracketParen(_ chars: [Character], from openBracket: Int) -> (String, String, Int)? {
        guard openBracket < chars.count && chars[openBracket] == "[" else { return nil }
        var depth = 1
        var i = openBracket + 1
        while i < chars.count && depth > 0 {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == "[" { depth += 1 }
            else if chars[i] == "]" { depth -= 1 }
            if depth == 0 { break }
            i += 1
        }
        guard depth == 0, i + 1 < chars.count, chars[i + 1] == "(" else { return nil }
        let label = String(chars[(openBracket + 1)..<i])
        var pDepth = 1
        var j = i + 2
        while j < chars.count && pDepth > 0 {
            if chars[j] == "\\" { j += 2; continue }
            if chars[j] == "(" { pDepth += 1 }
            else if chars[j] == ")" { pDepth -= 1 }
            if pDepth == 0 { break }
            j += 1
        }
        guard pDepth == 0 else { return nil }
        var dest = String(chars[(i + 2)..<j]).trimmingCharacters(in: .whitespaces)
        // Strip optional title `"title"` after URL
        if let sp = dest.firstIndex(of: " ") {
            dest = String(dest[..<sp])
        }
        if dest.hasPrefix("<") && dest.hasSuffix(">") && dest.count >= 2 {
            dest = String(dest.dropFirst().dropLast())
        }
        return (label, dest, j + 1)
    }

    private static func stripInlineSyntax(_ s: String) -> String {
        s.replacingOccurrences(of: "**", with: "")
         .replacingOccurrences(of: "__", with: "")
         .replacingOccurrences(of: "`", with: "")
         .replacingOccurrences(of: "~~", with: "")
    }

    private static func beautifyLatexMath(_ raw: String) -> String {
        var s = raw
        let repl: [(String, String)] = [
            ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"),
            ("\\epsilon", "ε"), ("\\theta", "θ"), ("\\lambda", "λ"), ("\\mu", "μ"),
            ("\\pi", "π"), ("\\sigma", "σ"), ("\\omega", "ω"), ("\\Omega", "Ω"),
            ("\\Sigma", "∑"), ("\\sum", "∑"), ("\\prod", "∏"), ("\\int", "∫"),
            ("\\infty", "∞"), ("\\le", "≤"), ("\\leq", "≤"), ("\\ge", "≥"), ("\\geq", "≥"),
            ("\\ne", "≠"), ("\\neq", "≠"), ("\\approx", "≈"), ("\\equiv", "≡"),
            ("\\to", "→"), ("\\rightarrow", "→"), ("\\leftarrow", "←"), ("\\Rightarrow", "⇒"),
            ("\\times", "×"), ("\\cdot", "·"), ("\\pm", "±"), ("\\sqrt", "√"),
            ("\\in", "∈"), ("\\notin", "∉"), ("\\subset", "⊂"), ("\\forall", "∀"), ("\\exists", "∃")
        ]
        for (k, v) in repl {
            s = s.replacingOccurrences(of: k, with: v)
        }
        return s
    }
}
