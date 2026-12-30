import Foundation
import Testing
@testable import FolioWeftCore

/// Replies in the shape LM Studio 0.4.31 sends them.
struct LocalModelAnswerTests {
    private func reply(_ content: String, thinking: String = "", finished: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["choices": [[
            "index": 0, "finish_reason": finished,
            "message": ["role": "assistant", "content": content, "reasoning_content": thinking],
        ]]])
    }

    @Test func aFinishedAnswerIsUsed() throws {
        #expect(try ChatCompletions.answer(from: reply("Both cite page 2.", thinking: "Let me see.", finished: "stop")) == "Both cite page 2.")
    }

    /// A model that thinks first can use up its allowance. The owner should learn that another model would help.
    @Test(arguments: ["", "Both cite pa"])
    func anAnswerThatRanOutOfRoomSaysSo(content: String) throws {
        let data = try reply(content, thinking: "Let me see.", finished: "length")
        let error = #expect(throws: LocalModelError.answerCutOff) { try ChatCompletions.answer(from: data) }
        #expect(error?.localizedDescription.contains("ran out of room") == true)
    }

    @Test func anEmptyOrUnreadableReplyIsInvalid() throws {
        #expect(throws: LocalModelError.invalidResponse) { try ChatCompletions.answer(from: reply("", finished: "stop")) }
        #expect(throws: LocalModelError.invalidResponse) { try ChatCompletions.answer(from: Data("{}".utf8)) }
        #expect(throws: LocalModelError.invalidResponse) { try ChatCompletions.answer(from: Data(#"{"choices":[]}"#.utf8)) }
    }
}
