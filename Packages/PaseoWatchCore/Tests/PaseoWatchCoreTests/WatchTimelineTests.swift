import XCTest
@testable import PaseoWatchCore

final class WatchTimelineTests: XCTestCase {
    func testProjectedMessagesRetainMarkdownAndStableIDs() {
        let text = "# Heading\n\n**Bold**, *italic*, and `code`."
        let rows = WatchTimeline.project(["entries": .array([
            .object(["seqEnd": .integer(2), "item": .object(["type": .string("assistant_message"), "text": .string(text)])]),
            .object(["seqEnd": .integer(5), "item": .object(["type": .string("assistant_message"), "text": .string("Second")])]),
            .object(["seqEnd": .integer(6), "item": .object(["type": .string("error"), "message": .string("Failed")])]),
            .object(["seqEnd": .integer(7), "item": .object(["type": .string("tool_call"), "status": .string("running"), "name": .string("Shell")])]),
        ])])
        XCTAssertEqual(rows.map(\.id), ["history-2", "history-5", "history-6", "history-7"])
        XCTAssertEqual(rows.map(\.role), [.assistant, .assistant, .error, .tool])
        XCTAssertEqual(rows.map(\.text), [text, "Second", "Failed", "Running Shell"])
    }

    func testMarkdownBlocksAndInlineStyles() throws {
        let source = "# Title\n\n- **Bold**\n1. *Italic*\n\n```swift\n  let x = 1\n```\n\n[Link](https://example.com)"
        XCTAssertEqual(WatchMarkdown.blocks(source), [
            .heading("Title", level: 1), .listItem("**Bold**", marker: "•"),
            .listItem("*Italic*", marker: "1."), .code("  let x = 1"), .paragraph("[Link](https://example.com)"),
        ])
        let inline = try XCTUnwrap(WatchMarkdown.inline("**bold** *italic* `code` [link](https://example.com)"))
        XCTAssertTrue(inline.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(inline.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(inline.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertTrue(inline.runs.contains { $0.link?.host == "example.com" })
        XCTAssertEqual(WatchMarkdown.blocks("```\nunfinished"), [.code("unfinished")])
    }
}
