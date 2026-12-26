import XCTest
@testable import CrewKit

final class MarkdownTests: XCTestCase {
    func testInlineFormattingAndSnakeCasePreservation() {
        let inlines = MarkdownParser.parseInline(
            "Use **bold**, *italic*, ***both***, ~~old~~, `snake_code` and plain_snake_case."
        )
        XCTAssertTrue(inlines.contains(.bold([.text("bold")])))
        XCTAssertTrue(inlines.contains(.italic([.text("italic")])))
        XCTAssertTrue(inlines.contains(.boldItalic([.text("both")])))
        XCTAssertTrue(inlines.contains(.strikethrough([.text("old")])))
        XCTAssertTrue(inlines.contains(.code("snake_code")))
        // Underscores inside identifiers must stay literal text, not italic.
        XCTAssertTrue(inlines.contains(.text(" and plain_snake_case.")))
    }

    func testLinksBareUrlsAndUnsafeSchemeRejection() {
        let inlines = MarkdownParser.parseInline(
            "See [Crew](https://github.com/mhudack/crew), [bad](javascript:alert(1)), and https://example.com/a_(b)."
        )
        XCTAssertTrue(inlines.contains(.link(label: [.text("Crew")], url: URL(string: "https://github.com/mhudack/crew")!)))
        XCTAssertTrue(inlines.contains(.link(label: [.text("https://example.com/a_(b)")], url: URL(string: "https://example.com/a_(b)")!)))
        // javascript: link is downgraded to plain text label.
        XCTAssertFalse(inlines.contains {
            if case .link(_, let u) = $0 { return u.scheme == "javascript" }
            return false
        })
    }

    func testNestedListsHeadingsCodeBlocksQuotesAndTables() {
        let md = """
        ### Summary
        - **Top item**
          - Child with `code`
            - Deep child
        1. First step
        2. Second step

        > Quote with **bold**

        ```bash
        cmake --build build -j8
        ```

        | Agent | State |
        | --- | --- |
        | `Mac!` | **idle** |
        """
        let blocks = MarkdownParser.parseBlocks(md)
        XCTAssertEqual(blocks.count, 5)

        if case .heading(let level, let inlines) = blocks[0] {
            XCTAssertEqual(level, 3)
            XCTAssertEqual(inlines, [.text("Summary")])
        } else {
            XCTFail("Expected heading block")
        }

        if case .list(let items) = blocks[1] {
            XCTAssertEqual(items.count, 5)
            XCTAssertEqual(items[0].indent, 0)
            XCTAssertEqual(items[0].marker, "•")
            XCTAssertEqual(items[1].indent, 1)
            XCTAssertEqual(items[1].marker, "◦")
            XCTAssertEqual(items[2].indent, 2)
            XCTAssertEqual(items[2].marker, "▪")
            XCTAssertTrue(items[3].ordered)
            XCTAssertEqual(items[3].marker, "1.")
            XCTAssertEqual(items[4].marker, "2.")
        } else {
            XCTFail("Expected list block")
        }

        if case .blockquote(let inlines) = blocks[2] {
            XCTAssertTrue(inlines.contains(.bold([.text("bold")])))
        } else {
            XCTFail("Expected blockquote block")
        }

        if case .code(let lang, let code) = blocks[3] {
            XCTAssertEqual(lang, "bash")
            XCTAssertEqual(code, "cmake --build build -j8")
        } else {
            XCTFail("Expected code block")
        }

        if case .table(let headers, let rows) = blocks[4] {
            XCTAssertEqual(headers.count, 2)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows[0][0], [.code("Mac!")])
        } else {
            XCTFail("Expected table block")
        }
    }

    func testUnclosedStreamingCodeFence() {
        let blocks = MarkdownParser.parseBlocks("Working:\n```swift\nlet x = 1")
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[1], .code(language: "swift", code: "let x = 1"))
    }

    func testTaskListCheckboxes() {
        let md = """
        - [x] Shipped build
          - [ ] Verify on phone
        - [X] Uppercase X
        - [not a box] Keep literal
        """
        let blocks = MarkdownParser.parseBlocks(md)
        XCTAssertEqual(blocks.count, 1)
        if case .list(let items) = blocks[0] {
            XCTAssertEqual(items.count, 4)
            XCTAssertEqual(items[0].checked, true)
            XCTAssertEqual(items[0].inlines, [.text("Shipped build")])
            XCTAssertEqual(items[1].indent, 1)
            XCTAssertEqual(items[1].checked, false)
            XCTAssertEqual(items[1].inlines, [.text("Verify on phone")])
            XCTAssertEqual(items[2].checked, true)
            XCTAssertNil(items[3].checked)
            XCTAssertEqual(items[3].inlines, [.text("[not a box] Keep literal")])
        } else {
            XCTFail("Expected list block")
        }
    }
}
