import CrewKit
import SwiftUI
import UIKit

/// Renders Markdown blocks (headings, paragraphs, nested lists, task
/// checklists, fenced code blocks with Copy, blockquotes, tables, horizontal
/// rules) or inline-only Markdown using `CrewKit.MarkdownParser`.
struct MarkdownView: View {
    let text: String
    var font: Font? = nil
    var inlineOnly: Bool = false
    var lineLimit: Int? = nil

    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var inlineCodeSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .body) private var h1Size: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var h2Size: CGFloat = 18
    @ScaledMetric(relativeTo: .body) private var h3Size: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var h4Size: CGFloat = 14.5
    @ScaledMetric(relativeTo: .body) private var bulletDotSize: CGFloat = 5
    @ScaledMetric(relativeTo: .body) private var firstLineHeight: CGFloat = 20.5
    @ScaledMetric(relativeTo: .body) private var orderedMarkerSize: CGFloat = 14.5

    private var resolvedBodyFont: Font {
        font ?? .system(size: bodySize)
    }

    private var resolvedCodeFontSize: CGFloat {
        // Explicit smaller contexts (e.g. DecisionRow `.callout`, EventRow `.caption`)
        // use proportionally smaller inline code than default 16pt chat prose.
        if font == .caption { return 11 }
        if font == .callout { return 13 }
        return inlineCodeSize
    }

    private var bodyLineSpacing: CGFloat {
        font == .caption ? 2 : 4.5
    }

    var body: some View {
        if inlineOnly {
            Text(Self.attributed(MarkdownParser.parseInline(text), codeFontSize: resolvedCodeFontSize))
                .font(resolvedBodyFont)
                .lineSpacing(bodyLineSpacing)
                .lineLimit(lineLimit)
                .tint(.crewAccent)
        } else {
            let blocks = MarkdownParser.parseBlocks(text)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                    let prev = idx > 0 ? blocks[idx - 1] : nil
                    blockView(block)
                        .padding(.top, Self.topSpacing(for: block, after: prev))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Editorial vertical rhythm between consecutive blocks: headings attach
    /// tightly to the content below them and breathe generously above; lead-in
    /// paragraphs stay close to their following list; framed blocks get air.
    static func topSpacing(for current: MarkdownBlock, after previous: MarkdownBlock?) -> CGFloat {
        guard let previous else { return 0 }

        if case .heading(let level, _) = current {
            if case .heading = previous { return 6 }
            if case .rule = previous { return 10 }
            switch level {
            case 1: return 18
            case 2: return 16
            default: return 14
            }
        }

        if case .heading = previous {
            switch current {
            case .code, .table, .blockquote: return 7
            default: return 5
            }
        }

        if case .rule = current { return 12 }
        if case .rule = previous { return 12 }

        switch (previous, current) {
        case (.paragraph, .list):
            return 7
        case (.list, .paragraph):
            return 12
        case (.code, _), (_, .code), (.table, _), (_, .table), (.blockquote, _), (_, .blockquote):
            return 12
        default:
            return 11
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let inlines):
            Text(Self.attributed(inlines, codeFontSize: resolvedCodeFontSize))
                .font(resolvedBodyFont)
                .lineSpacing(bodyLineSpacing)
                .tint(.crewAccent)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .heading(let level, let inlines):
            Text(Self.attributed(inlines, codeFontSize: resolvedCodeFontSize, baseBold: true))
                .font(headingFont(level))
                .foregroundStyle(level >= 4 ? .secondary : .primary)
                .tracking(level <= 2 ? -0.15 : 0)
                .lineSpacing(2.5)
                .tint(.crewAccent)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .list(let items):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    listRow(item)
                        .padding(.top, idx == 0 ? 0 : (item.indent > 0 ? 5 : 7.5))
                }
            }

        case .code(let language, let code):
            CodeBlockView(language: language, code: code)

        case .blockquote(let inlines):
            HStack(alignment: .top, spacing: 11) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 2.5)
                Text(Self.attributed(inlines, codeFontSize: resolvedCodeFontSize))
                    .font(resolvedBodyFont)
                    .lineSpacing(bodyLineSpacing)
                    .foregroundStyle(.secondary)
                    .tint(.crewAccent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 10)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, codeFontSize: max(11, resolvedCodeFontSize - 1.5))

        case .rule:
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func listRow(_ item: MarkdownListItem) -> some View {
        let indentInset = 2 + CGFloat(item.indent) * 18
        if let checked = item.checked {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(checked ? Color.crewAccent : Color.secondary.opacity(0.75))
                    .frame(width: 16, height: firstLineHeight, alignment: .center)
                Text(Self.attributed(item.inlines, codeFontSize: resolvedCodeFontSize))
                    .font(resolvedBodyFont)
                    .lineSpacing(bodyLineSpacing)
                    .foregroundStyle(checked ? .secondary : .primary)
                    .tint(.crewAccent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indentInset)
        } else if item.ordered {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(item.marker)
                    .font(.system(size: orderedMarkerSize, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 22, alignment: .trailing)
                Text(Self.attributed(item.inlines, codeFontSize: resolvedCodeFontSize))
                    .font(resolvedBodyFont)
                    .lineSpacing(bodyLineSpacing)
                    .tint(.crewAccent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(item.indent) * 18)
        } else {
            HStack(alignment: .top, spacing: 8) {
                unorderedBullet(depth: item.indent)
                    .frame(width: 12, height: firstLineHeight, alignment: .center)
                Text(Self.attributed(item.inlines, codeFontSize: resolvedCodeFontSize))
                    .font(resolvedBodyFont)
                    .lineSpacing(bodyLineSpacing)
                    .tint(.crewAccent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indentInset)
        }
    }

    @ViewBuilder
    private func unorderedBullet(depth: Int) -> some View {
        switch depth % 3 {
        case 0:
            Circle()
                .fill(Color.secondary.opacity(0.85))
                .frame(width: bulletDotSize, height: bulletDotSize)
        case 1:
            Circle()
                .strokeBorder(Color.secondary.opacity(0.80), lineWidth: 1.1)
                .frame(width: bulletDotSize, height: bulletDotSize)
        default:
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Color.secondary.opacity(0.70))
                .frame(width: max(3.5, bulletDotSize - 0.5), height: max(3.5, bulletDotSize - 0.5))
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: h1Size, weight: .bold)
        case 2: return .system(size: h2Size, weight: .semibold)
        case 3: return .system(size: h3Size, weight: .semibold)
        default: return .system(size: h4Size, weight: .semibold)
        }
    }

    static func attributed(
        _ inlines: [MarkdownInline],
        codeFontSize: CGFloat = 13.5,
        baseBold: Bool = false
    ) -> AttributedString {
        var result = AttributedString()
        for node in inlines {
            append(
                node,
                to: &result,
                bold: baseBold,
                italic: false,
                strike: false,
                link: nil,
                codeFontSize: codeFontSize
            )
        }
        return result
    }

    private static func append(
        _ node: MarkdownInline,
        to result: inout AttributedString,
        bold: Bool,
        italic: Bool,
        strike: Bool,
        link: URL?,
        codeFontSize: CGFloat
    ) {
        switch node {
        case .text(let s):
            var piece = AttributedString(s)
            applyStyle(&piece, bold: bold, italic: italic, strike: strike, link: link)
            result.append(piece)

        case .lineBreak:
            result.append(AttributedString("\n"))

        case .bold(let children):
            for child in children {
                append(child, to: &result, bold: true, italic: italic, strike: strike, link: link, codeFontSize: codeFontSize)
            }

        case .italic(let children):
            for child in children {
                append(child, to: &result, bold: bold, italic: true, strike: strike, link: link, codeFontSize: codeFontSize)
            }

        case .boldItalic(let children):
            for child in children {
                append(child, to: &result, bold: true, italic: true, strike: strike, link: link, codeFontSize: codeFontSize)
            }

        case .strikethrough(let children):
            for child in children {
                append(child, to: &result, bold: bold, italic: italic, strike: true, link: link, codeFontSize: codeFontSize)
            }

        case .code(let code):
            var piece = AttributedString("\u{2009}\(code)\u{2009}")
            piece.font = .system(size: codeFontSize, weight: bold ? .semibold : .regular, design: .monospaced)
            piece.backgroundColor = Color.primary.opacity(0.075)
            if strike {
                piece.strikethroughStyle = .single
            }
            if let link {
                piece.link = link
                piece.foregroundColor = .crewAccent
            }
            result.append(piece)

        case .link(let label, let url):
            for child in label {
                append(child, to: &result, bold: bold, italic: italic, strike: strike, link: url, codeFontSize: codeFontSize)
            }
        }
    }

    private static func applyStyle(
        _ piece: inout AttributedString,
        bold: Bool,
        italic: Bool,
        strike: Bool,
        link: URL?
    ) {
        if bold && italic {
            piece.inlinePresentationIntent = [.stronglyEmphasized, .emphasized]
        } else if bold {
            piece.inlinePresentationIntent = .stronglyEmphasized
        } else if italic {
            piece.inlinePresentationIntent = .emphasized
        }
        if strike {
            piece.strikethroughStyle = .single
        }
        if let link {
            piece.link = link
            piece.foregroundColor = .crewAccent
            piece.underlineStyle = .single
        }
    }
}

private struct MarkdownTableView: View {
    let headers: [[MarkdownInline]]
    let rows: [[[MarkdownInline]]]
    let codeFontSize: CGFloat

    private var needsHorizontalScroll: Bool { headers.count > 3 }

    var body: some View {
        Group {
            if needsHorizontalScroll {
                ScrollView(.horizontal, showsIndicators: true) {
                    tableGrid(minColumnWidth: 112)
                }
            } else {
                tableGrid(minColumnWidth: nil)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    private func tableGrid(minColumnWidth: CGFloat?) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(Array(headers.enumerated()), id: \.offset) { _, cell in
                    Text(MarkdownView.attributed(cell, codeFontSize: codeFontSize, baseBold: true))
                        .font(.footnote.weight(.semibold))
                        .lineSpacing(2)
                        .frame(minWidth: minColumnWidth, maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.5)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Text(MarkdownView.attributed(cell, codeFontSize: codeFontSize))
                            .font(.footnote)
                            .lineSpacing(2.5)
                            .textSelection(.enabled)
                            .frame(minWidth: minColumnWidth, maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))

                if rowIdx + 1 < rows.count {
                    Rectangle()
                        .fill(Color.primary.opacity(0.07))
                        .frame(height: 0.5)
                }
            }
        }
    }
}

private struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    @ScaledMetric(relativeTo: .footnote) private var codeSize: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.035))

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: codeSize, design: .monospaced))
                    .lineSpacing(3.5)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
