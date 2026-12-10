import XCTest
@testable import PaseoWatchCore

final class WatchTimelineTests: XCTestCase {
    typealias Object = PaseoWireMessages.Object

    func testProjectedRowsKeepSequenceIdentityWithinSameTurnAndMessage() {
        var timeline = WatchTimeline()
        timeline.applyPage([
            "epoch": .string("e"),
            "entries": .array([
                pageRow(2, assistant("First", id: "shared")),
                pageRow(5, assistant("Second", id: "shared")),
                pageRow(6, ["type": .string("error"), "message": .string("Build failed\nCheck logs")]),
                pageRow(7, tool(status: "running")),
                pageRow(8, ["type": .string("tool_call"), "status": .string("completed"), "name": .string("Read")]),
            ]),
        ])

        XCTAssertEqual(timeline.messages.map(\.id), ["history-2", "history-5", "history-6", "history-7"])
        XCTAssertEqual(timeline.messages.map(\.role), [.assistant, .assistant, .error, .tool])
        XCTAssertEqual(timeline.messages.map(\.text), ["First", "Second", "Build failed Check logs", "Running Shell command"])
    }

    func testStreamMergesOnlyIntoLastAssistantRowAndStopsAtTools() {
        var timeline = WatchTimeline()
        timeline.applyPage(["epoch": .string("e"), "entries": .array([pageRow(2, assistant("A", id: "shared"))])])
        timeline.applyStream(event(3, assistant(" B")))
        timeline.applyStream(event(6, assistant(" C", id: "shared")))
        XCTAssertEqual(timeline.messages.map(\.text), ["A B C"])

        timeline.applyStream(event(7, tool(status: "running")))
        timeline.applyStream(event(8, tool(status: "completed")))
        timeline.applyStream(event(9, assistant("D", id: "shared")))
        timeline.applyStream(event(12, assistant("E", id: "other")))
        timeline.applyStream(event(13, ["type": .string("user_message"), "text": .string("Wait")]))
        timeline.applyStream(event(14, assistant("F", id: "other")))
        XCTAssertEqual(timeline.messages.map(\.text), ["A B C", "D", "E", "Wait", "F"])
        XCTAssertEqual(timeline.messages.first?.id, "history-2")
    }

    private func pageRow(_ seq: Int64, _ item: Object) -> PaseoWireMessages.Value {
        .object(["seqEnd": .integer(seq), "turnId": .string("same-turn"), "item": .object(item)])
    }

    private func event(_ seq: Int64, _ item: Object) -> Object {
        [
            "seq": .integer(seq), "epoch": .string("e"),
            "event": .object(["type": .string("timeline"), "item": .object(item)]),
        ]
    }

    private func assistant(_ text: String, id: String? = nil) -> Object {
        var item: Object = ["type": .string("assistant_message"), "text": .string(text)]
        if let id { item["messageId"] = .string(id) }
        return item
    }

    private func tool(status: String) -> Object {
        [
            "type": .string("tool_call"), "status": .string(status),
            "callId": .string("tool"), "name": .string("Shell\ncommand"),
        ]
    }
}
