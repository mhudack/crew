import Foundation

/// A single inline run parsed from Markdown.
public enum MarkdownInline: Equatable, Sendable {
    case text(String)
    case bold([MarkdownInline])
    case italic([MarkdownInline])
    case boldItalic([MarkdownInline])
    case strikethrough([MarkdownInline])
    case code(String)
    case link(label: [MarkdownInline], url: URL)
    case lineBreak
}

/// One item inside a Markdown list block, with normalized nesting level (`0...4`).
public struct MarkdownListItem: Equatable, Sendable {
    public let indent: Int
    public let ordered: Bool
    public let marker: String
    public let checked: Bool?
    public let inlines: [MarkdownInline]

    public init(
        indent: Int,
        ordered: Bool,
        marker: String,
        checked: Bool? = nil,
        inlines: [MarkdownInline]
    ) {
        self.indent = indent
        self.ordered = ordered
        self.marker = marker
        self.checked = checked
        self.inlines = inlines
    }
}

/// A block-level Markdown element rendered in the Supervisor stream.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, inlines: [MarkdownInline])
    case paragraph([MarkdownInline])
    case list([MarkdownListItem])
    case code(language: String, code: String)
    case blockquote([MarkdownInline])
    case table(headers: [[MarkdownInline]], rows: [[[MarkdownInline]]])
    case rule
}

/// Pure-Swift Markdown block and inline parser shared by iOS views and CrewKit tests.
public enum MarkdownParser {
    private static let safeSchemes: Set<String> = ["http", "https", "file", "mailto"]

    public static func safeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              safeSchemes.contains(scheme) else {
            return nil
        }
        return url
    }

    public static func parseInline(_ text: String) -> [MarkdownInline] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return parseInlineRange(Array(normalized), depth: 0)
    }

    public static func parseBlocks(_ text: String) -> [MarkdownBlock] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~), resilient to unclosed streaming fences.
            if let fence = matchFenceStart(line) {
                i += 1
                var codeLines: [String] = []
                while i < lines.count && !matchFenceEnd(lines[i], char: fence.char, count: fence.count) {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.code(language: fence.lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. Heading.
            if let heading = matchHeading(line) {
                blocks.append(.heading(level: heading.level, inlines: parseInline(heading.text)))
                i += 1
                continue
            }

            // 3. Horizontal rule.
            if isHorizontalRule(line) {
                blocks.append(.rule)
                i += 1
                continue
            }

            // 4. Blockquote.
            if line.trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                var quoted: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var q = String(t.dropFirst())
                    if q.hasPrefix(" ") { q = String(q.dropFirst()) }
                    quoted.append(q)
                    i += 1
                }
                blocks.append(.blockquote(parseInline(quoted.joined(separator: "\n"))))
                continue
            }

            // 5. Pipe table.
            if i + 1 < lines.count, line.contains("|"), isTableSeparator(lines[i + 1]) {
                let rawHeaders = splitTableRow(line)
                let headers = rawHeaders.map { parseInline($0) }
                i += 2
                var rows: [[[MarkdownInline]]] = []
                while i < lines.count,
                      !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                      lines[i].contains("|") {
                    let rawCells = splitTableRow(lines[i])
                    let row = (0..<rawHeaders.count).map { idx -> [MarkdownInline] in
                        let cell = idx < rawCells.count ? rawCells[idx] : ""
                        return parseInline(cell)
                    }
                    rows.append(row)
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // 6. Nested unordered / ordered list.
            if matchListItem(line) != nil {
                var rawItems: [(spaces: Int, ordered: Bool, marker: String, checked: Bool?, text: String)] = []
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        if i + 1 < lines.count, matchListItem(lines[i + 1]) != nil {
                            i += 1
                            continue
                        }
                        break
                    }
                    if let lm = matchListItem(lines[i]) {
                        rawItems.append((lm.spaces, lm.ordered, lm.marker, lm.checked, lm.content))
                        i += 1
                    } else if let last = rawItems.last,
                              leadingSpaces(lines[i]) >= last.spaces + 2,
                              !startsSpecialBlock(lines, at: i) {
                        rawItems[rawItems.count - 1].text += "\n" + lines[i].trimmingCharacters(in: .whitespaces)
                        i += 1
                    } else {
                        break
                    }
                }
                var indentStack: [Int] = []
                let items: [MarkdownListItem] = rawItems.map { item in
                    while let top = indentStack.last, item.spaces < top {
                        indentStack.removeLast()
                    }
                    if indentStack.isEmpty || item.spaces > indentStack.last! {
                        indentStack.append(item.spaces)
                    }
                    let depth = min(indentStack.count - 1, 4)
                    let marker = item.ordered ? item.marker : bullet(for: depth)
                    return MarkdownListItem(
                        indent: depth,
                        ordered: item.ordered,
                        marker: marker,
                        checked: item.checked,
                        inlines: parseInline(item.text)
                    )
                }
                blocks.append(.list(items))
                continue
            }

            // 7. Paragraph.
            var paraLines = [line]
            i += 1
            while i < lines.count, !startsSpecialBlock(lines, at: i) {
                paraLines.append(lines[i])
                i += 1
            }
            blocks.append(.paragraph(parseInline(paraLines.joined(separator: "\n"))))
        }

        return blocks
    }

    // MARK: - Inline parsing

    private static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    private static func appendText(_ s: String, to out: inout [MarkdownInline]) {
        guard !s.isEmpty else { return }
        if case .text(let existing) = out.last {
            out[out.count - 1] = .text(existing + s)
        } else {
            out.append(.text(s))
        }
    }

    private static func matches(_ chars: [Character], at i: Int, _ delim: [Character]) -> Bool {
        guard i + delim.count <= chars.count else { return false }
        for k in 0..<delim.count where chars[i + k] != delim[k] { return false }
        return true
    }

    private static func findClosing(_ chars: [Character], from: Int, delim: [Character], requireBoundary: Bool = false) -> Int? {
        let n = chars.count
        let dlen = delim.count
        var i = from
        while i <= n - dlen {
            if chars[i] == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let end = findTicks(chars, from: i + ticks, count: ticks) {
                    i = end + ticks
                    continue
                }
            }
            if matches(chars, at: i, delim) {
                if i > from && !chars[i - 1].isWhitespace {
                    if !requireBoundary || i + dlen >= n || !isWordChar(chars[i + dlen]) {
                        return i
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func findTicks(_ chars: [Character], from: Int, count: Int) -> Int? {
        let n = chars.count
        var i = from
        while i <= n - count {
            var ok = true
            for k in 0..<count where chars[i + k] != "`" { ok = false; break }
            if ok { return i }
            i += 1
        }
        return nil
    }

    private static func matchLink(_ chars: [Character], at pos: Int) -> (label: [Character], url: String, end: Int)? {
        let n = chars.count
        var bracketDepth = 0
        var closeBracket: Int?
        var i = pos
        while i < n {
            if chars[i] == "\\" && i + 1 < n { i += 2; continue }
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let end = findTicks(chars, from: i + ticks, count: ticks) {
                    i = end + ticks
                    continue
                }
            }
            if chars[i] == "[" {
                bracketDepth += 1
            } else if chars[i] == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    closeBracket = i
                    break
                }
            }
            i += 1
        }
        guard let cb = closeBracket, cb + 1 < n, chars[cb + 1] == "(" else { return nil }
        var parenDepth = 0
        var closeParen: Int?
        var j = cb + 1
        while j < n {
            if chars[j] == "\\" && j + 1 < n { j += 2; continue }
            if chars[j] == "\n" { return nil }
            if chars[j] == "(" {
                parenDepth += 1
            } else if chars[j] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    closeParen = j
                    break
                }
            }
            j += 1
        }
        guard let cp = closeParen else { return nil }
        let label = Array(chars[(pos + 1)..<cb])
        var urlStr = String(chars[(cb + 2)..<cp]).trimmingCharacters(in: .whitespaces)
        if urlStr.hasPrefix("<") && urlStr.hasSuffix(">") && urlStr.count >= 2 {
            urlStr = String(urlStr.dropFirst().dropLast())
        }
        guard !label.isEmpty, !urlStr.isEmpty else { return nil }
        return (label, urlStr, cp + 1)
    }

    private static func parseInlineRange(_ chars: [Character], depth: Int) -> [MarkdownInline] {
        if depth > 8 { return [.text(String(chars))] }
        var out: [MarkdownInline] = []
        let n = chars.count
        var i = 0

        while i < n {
            let c = chars[i]

            if c == "\\" && i + 1 < n && chars[i + 1].isPunctuation {
                appendText(String(chars[i + 1]), to: &out)
                i += 2
                continue
            }

            if c == "\n" {
                out.append(.lineBreak)
                i += 1
                continue
            }

            if c == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let end = findTicks(chars, from: i + ticks, count: ticks), end > i + ticks {
                    var code = String(chars[(i + ticks)..<end])
                    if code.count >= 2 && code.hasPrefix(" ") && code.hasSuffix(" ")
                        && !code.trimmingCharacters(in: .whitespaces).isEmpty {
                        code = String(code.dropFirst().dropLast())
                    }
                    out.append(.code(code))
                    i = end + ticks
                    continue
                }
                appendText(String(repeating: "`", count: ticks), to: &out)
                i += ticks
                continue
            }

            if c == "[", let link = matchLink(chars, at: i) {
                let labelInlines = parseInlineRange(link.label, depth: depth + 1)
                if let url = safeURL(link.url) {
                    out.append(.link(label: labelInlines, url: url))
                } else {
                    out.append(contentsOf: labelInlines)
                }
                i = link.end
                continue
            }

            // Bare http:// or https:// URL.
            if (c == "h" || c == "H") && (i == 0 || !isWordChar(chars[i - 1])) {
                let tail8 = i + 8 <= n ? String(chars[i..<(i + 8)]).lowercased() : ""
                let tail7 = i + 7 <= n ? String(chars[i..<(i + 7)]).lowercased() : ""
                if tail8 == "https://" || tail7 == "http://" {
                    var end = i
                    while end < n && !chars[end].isWhitespace && chars[end] != "<" && chars[end] != ">" {
                        end += 1
                    }
                    while end > i {
                        let last = chars[end - 1]
                        if ".,;:!?\"']".contains(last) {
                            end -= 1
                        } else if last == ")" {
                            let slice = chars[i..<end]
                            let opens = slice.filter { $0 == "(" }.count
                            let closes = slice.filter { $0 == ")" }.count
                            if closes > opens { end -= 1 } else { break }
                        } else {
                            break
                        }
                    }
                    let raw = String(chars[i..<end])
                    if let url = safeURL(raw) {
                        out.append(.link(label: [.text(raw)], url: url))
                    } else {
                        appendText(raw, to: &out)
                    }
                    i = end
                    continue
                }
            }

            // ***bold italic***
            if matches(chars, at: i, Array("***")), i + 3 < n, !chars[i + 3].isWhitespace,
               let end = findClosing(chars, from: i + 3, delim: Array("***")), end > i + 3 {
                out.append(.boldItalic(parseInlineRange(Array(chars[(i + 3)..<end]), depth: depth + 1)))
                i = end + 3
                continue
            }

            // **bold** or __bold__
            if (matches(chars, at: i, Array("**")) || matches(chars, at: i, Array("__"))),
               i + 2 < n, !chars[i + 2].isWhitespace {
                let underscore = c == "_"
                if !underscore || i == 0 || !isWordChar(chars[i - 1]) {
                    let delim = [c, c]
                    if let end = findClosing(chars, from: i + 2, delim: delim, requireBoundary: underscore), end > i + 2 {
                        out.append(.bold(parseInlineRange(Array(chars[(i + 2)..<end]), depth: depth + 1)))
                        i = end + 2
                        continue
                    }
                }
            }

            // ~~strikethrough~~
            if matches(chars, at: i, Array("~~")), i + 2 < n, !chars[i + 2].isWhitespace,
               let end = findClosing(chars, from: i + 2, delim: Array("~~")), end > i + 2 {
                out.append(.strikethrough(parseInlineRange(Array(chars[(i + 2)..<end]), depth: depth + 1)))
                i = end + 2
                continue
            }

            // *italic* or _italic_
            if (c == "*" || c == "_"), i + 1 < n, chars[i + 1] != c, !chars[i + 1].isWhitespace {
                let underscore = c == "_"
                if !underscore || i == 0 || !isWordChar(chars[i - 1]) {
                    if let end = findClosing(chars, from: i + 1, delim: [c], requireBoundary: underscore), end > i + 1 {
                        out.append(.italic(parseInlineRange(Array(chars[(i + 1)..<end]), depth: depth + 1)))
                        i = end + 1
                        continue
                    }
                }
            }

            appendText(String(c), to: &out)
            i += 1
        }
        return out
    }

    // MARK: - Block helpers

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for c in line {
            if c == " " { count += 1 }
            else if c == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func matchFenceStart(_ line: String) -> (char: Character, count: Int, lang: String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let ch = t.first, ch == "`" || ch == "~" else { return nil }
        let count = t.prefix(while: { $0 == ch }).count
        guard count >= 3 else { return nil }
        let rest = String(t.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if ch == "`" && rest.contains("`") { return nil }
        let lang = rest.split(separator: " ").first.map(String.init) ?? ""
        return (ch, count, lang)
    }

    private static func matchFenceEnd(_ line: String, char: Character, count: Int) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= count && t.allSatisfy { $0 == char }
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3 else { return false }
        var mark: Character?
        var count = 0
        for c in t where !c.isWhitespace {
            guard c == "-" || c == "*" || c == "_" else { return false }
            if let m = mark, m != c { return false }
            mark = c
            count += 1
        }
        return count >= 3
    }

    private static func matchHeading(_ line: String) -> (level: Int, text: String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        let hashes = t.prefix(while: { $0 == "#" }).count
        guard hashes >= 1, hashes <= 6 else { return nil }
        let after = t.dropFirst(hashes)
        guard let first = after.first, first.isWhitespace else { return nil }
        var content = String(after).trimmingCharacters(in: .whitespaces)
        while content.hasSuffix("#") { content.removeLast() }
        content = content.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        return (min(hashes, 4), content)
    }

    private static func matchListItem(_ line: String) -> (spaces: Int, ordered: Bool, marker: String, checked: Bool?, content: String)? {
        if isHorizontalRule(line) { return nil }
        let spaces = leadingSpaces(line)
        let rest = String(line.drop(while: { $0 == " " || $0 == "\t" }))
        guard rest.count >= 2 else { return nil }
        let chars = Array(rest)
        if (chars[0] == "-" || chars[0] == "*" || chars[0] == "+") && (chars[1] == " " || chars[1] == "\t") {
            let rawContent = String(chars.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let (checked, content) = parseTaskPrefix(rawContent)
            return (spaces, false, "", checked, content)
        }
        var digits = 0
        while digits < chars.count && digits < 4 && chars[digits].isWholeNumber { digits += 1 }
        if digits > 0, digits + 1 < chars.count,
           (chars[digits] == "." || chars[digits] == ")"),
           (chars[digits + 1] == " " || chars[digits + 1] == "\t") {
            let marker = String(chars[0..<digits]) + "."
            let content = String(chars[(digits + 2)...]).trimmingCharacters(in: .whitespaces)
            return (spaces, true, marker, nil, content)
        }
        return nil
    }

    private static func parseTaskPrefix(_ content: String) -> (Bool?, String) {
        if content.hasPrefix("[ ] ") {
            return (false, String(content.dropFirst(4)).trimmingCharacters(in: .whitespaces))
        }
        if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
            return (true, String(content.dropFirst(4)).trimmingCharacters(in: .whitespaces))
        }
        return (nil, content)
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("|") && t.contains("-") else { return false }
        return t.allSatisfy { $0 == "|" || $0 == "-" || $0 == ":" || $0.isWhitespace }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func startsSpecialBlock(_ lines: [String], at idx: Int) -> Bool {
        let line = lines[idx]
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        if matchFenceStart(line) != nil { return true }
        if matchHeading(line) != nil { return true }
        if isHorizontalRule(line) { return true }
        if line.trimmingCharacters(in: .whitespaces).hasPrefix(">") { return true }
        if matchListItem(line) != nil { return true }
        if idx + 1 < lines.count, line.contains("|"), isTableSeparator(lines[idx + 1]) { return true }
        return false
    }

    private static func bullet(for depth: Int) -> String {
        switch depth % 3 {
        case 0: return "•"
        case 1: return "◦"
        default: return "▪"
        }
    }
}
