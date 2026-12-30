import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct MarkdownTableTests {
    private let path = VaultPath("Inbox/Note.md")!

    private func caret(_ marked: String, raw: Bool) throws -> MarkdownSelection {
        let location = (marked as NSString).range(of: "¦").location
        let text = marked.replacingOccurrences(of: "¦", with: "")
        let view = MarkdownProjection(text, at: path, sourceMode: raw)
        let visible = view.visibleRange(for: NSRange(location: location, length: 0))
        return try #require(MarkdownSelection(projection: view, visible: visible))
    }

    @Test(arguments: [false, true])
    func insertsAfterProseAndSelectsFirstHeadingInBothViews(raw: Bool) throws {
        let header = "\u{FEFF}---\r\nid: sample\r\n---\r\n"
        let before = header + "[Map](../Map%20A.md#Section%202)\r\n\r\n👩‍🔬 Cafe\u{301} "
        let after = "\r\n\r\n[Reading, p. 2](../Paper.pdf#page=2)"
        let item = try caret(before + "fi¦ndings" + after, raw: raw)
        let plan = item.tablePlan(columns: 2, rows: 2)
        #expect(plan.state == .off)
        let edit = try #require(plan.change)
        #expect(edit.range == NSRange(location: (before + "findings").utf16.count, length: 0))
        let updated = try #require(item.applying(edit, sourceMode: raw))
        let table = "| Column 1 | Column 2 |\r\n| --- | --- |\r\n|   |   |\r\n|   |   |"
        let expected = before + "findings\r\n\r\n" + table + after
        #expect(updated.source.utf8.elementsEqual(expected.utf8))
        let visible = updated.visibleSelection(for: edit.selection)
        #expect((updated.visible as NSString).substring(with: visible) == "Column 1")
        #expect(updated.sourceSelection(for: visible) == edit.selection)
        let selected = try #require(MarkdownSelection(projection: updated, visible: visible))
        #expect(!selected.tablePlan(columns: 2, rows: 2).state.enabled)
    }

    @Test(arguments: [false, true])
    func blankLinesSeparateTheTableFromBothNeighbors(raw: Bool) throws {
        let table = "| Column 1 |\n| --- |\n|   |"
        for (marked, expected) in [
            ("¦", table),
            ("¦\nNext", table + "\n\nNext"),
            ("First\n¦\nNext", "First\n\n" + table + "\n\nNext"),
            ("First\n\n¦\n\nNext", "First\n\n" + table + "\n\nNext"),
            ("First\n    ¦\nNext", "First\n    \n" + table + "\n\nNext"),
            ("First¦", "First\n\n" + table),
            ("First\n¦", "First\n\n" + table)
        ] {
            let item = try caret(marked, raw: raw)
            let edit = try #require(item.tablePlan(columns: 1, rows: 1).change)
            let updated = try #require(item.applying(edit, sourceMode: raw))
            #expect(updated.source == expected)
            #expect(edit.selection == (expected as NSString).range(of: "Column 1"))
        }
    }

    @Test(arguments: [false, true])
    func protectsPassageAndAllowsCommentBelowCitation(raw: Bool) throws {
        let header = "---\nid: 35bcb71c-4442-4c65-8317-bdc074b97d37\ncaptured_at: 2026-12-09T08:24:00.000Z\n---\n"
        let body = "Purpose\n\n> Exact quote\n\n[Reading, p. 2](../Paper.pdf#page=2)"
        let reason = try caret(header + "¦" + body, raw: raw)
        #expect(!reason.tablePlan(columns: 2, rows: 1).state.enabled)
        let comment = try caret(header + body + "\n\n¦", raw: raw)
        let change = try #require(comment.tablePlan(columns: 8, rows: 8).change)
        let updated = try #require(comment.applying(change, sourceMode: raw))
        #expect(updated.syntax?.document.reason == "Purpose")
        #expect(updated.syntax?.document.quote == "Exact quote")
        #expect(updated.syntax?.document.primaryCitation?.pdfPage == 2)
        #expect(change.replacement.contains("Column 8 |"))
        #expect(change.replacement.split(separator: "\n").count == 10)
    }

    @Test func refusesAmbiguousLocationsSelectionsAndInvalidDimensions() throws {
        for marked in [
            "---\nid: ¦abc\n---\nBody", "[Page](../Paper.pdf#pa¦ge=2)", "See [Map](../A¦.md)",
            "See [[Map#¦Heading|Alias]]", "[ref]: htt¦ps://example.org", "https://example.¦org",
            "~~~\n¦literal\n~~~", "```\n¦", "    co¦de", "    first\n¦\n    second",
            "> [!note] Title\n> ¦Body", "- [ ] Ta¦sk", "- One\n¦\n- Two", "1. ¦Item",
            "Prose¦ ^abc", "Paragraph¦\n\n^ref", "First¦\nsecond", "Title¦\n---",
            "| A | ¦B |\n| --- | --- |", "A | B\n--- | ---\nC ¦| D"
        ] {
            let item = try caret(marked, raw: true)
            let plan = item.tablePlan(columns: 2, rows: 2)
            #expect(plan.state.reason != nil, "Expected refusal in \(marked)")
            #expect(plan.change == nil)
        }
        let view = MarkdownProjection("Plain", at: path, sourceMode: true)
        let selected = try #require(MarkdownSelection(projection: view, visible: NSRange(location: 0, length: 5)))
        #expect(!selected.tablePlan(columns: 2, rows: 2).state.enabled)
        let empty = try caret("¦", raw: true)
        for size in [Int.min, 0, 9, Int.max] {
            #expect(empty.tablePlan(columns: size, rows: 1).change == nil)
            #expect(empty.tablePlan(columns: 1, rows: size).change == nil)
        }
    }
}
