import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct MarkdownBrushTests {
    private func selection(_ source: String, _ match: String, caret: Bool = false,
                           raw: Bool = false) throws -> MarkdownSelection {
        let view = MarkdownProjection(source, at: VaultPath("Inbox/Note.md")!, sourceMode: raw)
        var range = (view.visible as NSString).range(of: match, options: .literal)
        if caret { range.length = 0 }
        return try #require(MarkdownSelection(projection: view, visible: range))
    }

    private func paint(_ brush: MarkdownBrush, _ target: MarkdownSelection, expected: String) throws {
        let change = try #require(brush.plan(for: target).change)
        let result = try #require(target.applying(change, sourceMode: false))
        #expect(result.source.utf8.elementsEqual(expected.utf8))
        let selected = (result.source as NSString).substring(with: change.selection)
        #expect(selected.utf8.elementsEqual(target.source.substring(with: target.range).utf8))
        let next = try #require(MarkdownSelection(projection: result, visible: result.visibleRange(for: change.selection)))
        #expect(brush.plan(for: next).state.reason != nil)
        #expect(brush.plan(for: next).change == nil)
    }

    @Test func samplesStyleAloneFromCaretTextAndWholeWrappers() throws {
        for (sample, expected, title) in [
            ("__word__", "**new**", "Bold"), ("_word_", "*new*", "Italic"),
            ("~~word~~", "~~new~~", "Strikethrough"), ("==word==", "==new==", "Highlight"),
            ("`word`", "`new`", "Inline Code"), ("***word***", "***new***", "Bold + Italic")
        ] {
            let brush = try #require(MarkdownBrush(sampling: try selection(sample, "ord", caret: true)))
            #expect(brush.title == title)
            #expect(try MarkdownBrush(sampling: selection(sample, "word")) == brush)
            #expect(try MarkdownBrush(sampling: selection(sample, sample)) == brush)
            try paint(brush, selection("new", "new"), expected: expected)
        }
    }

    @Test func addsOnlyMissingStylesAndKeepsTargetLinksAndUnicode() throws {
        let brush = try #require(MarkdownBrush(sampling: try selection("***[old](Old.md)***", "old")))
        #expect(try MarkdownBrush(sampling: selection("***other***", "other")) == brush)
        let prefix = "\u{FEFF}---\r\nid: test\r\n---\r\n👩🏽‍💻 See "
        let phrase = #"Cafe\#u{301} [go](<../A%20B.md#Heading%202> "keep")"#
        let source = prefix + phrase + "\r\nuntouched"
        let expected = prefix + "***" + phrase + "***\r\nuntouched"
        try paint(brush, selection(source, "Cafe\u{301} go"), expected: expected)
        try paint(brush, selection(source, phrase, raw: true), expected: expected)
        for source in ["**more**", "*more*"] {
            try paint(brush, selection(source, "more"), expected: "***more***")
        }
    }

    @Test func headingIsAParagraphOperationAndInlineTakesPriority() throws {
        let heading = try #require(MarkdownBrush(sampling: try selection("### Topic", "pic", caret: true)))
        #expect(heading.title == "Heading 3")
        try paint(heading, selection("One\r\nNew title\r\nTwo", "title"), expected: "One\r\n### New title\r\nTwo")
        for source in ["- [x] item", "1. item", "## item", "item ^id"] {
            #expect(try heading.plan(for: selection(source, "item")).change == nil)
        }
        let bold = try #require(MarkdownBrush(sampling: try selection("### **Topic**", "Topic")))
        try paint(bold, selection("New title", "title"), expected: "New **title**")
    }

    @Test func declinesPartialMixedAndProtectedSamplesAndTargets() throws {
        let brush = try #require(MarkdownBrush(sampling: try selection("**sample**", "sample")))
        let capture = """
        ---
        id: 35bcb71c-4442-4c65-8317-bdc074b97d37
        captured_at: 2026-12-09T08:24:00.000Z
        ---
        **Reason**

        > **Quote**

        [Reading, p. 2](../Paper.pdf#page=2)
        """
        for (text, match) in [
            ("**one** two", "**one** two"), ("**one** two", "one** t"),
            ("**one *two* three**", "one *two* three"), ("one\ntwo", "one\ntwo"),
            ("**[link](Notes.md)**", "Notes"), ("---\nid: **one**\n---\nbody", "one"),
            ("```\n**one**\n```", "one"), ("    **one**", "one"),
            (capture, "Reason"), (capture, "Quote"),
            ("[one](../Sources/Book.pdf#page=2)", "[one](../Sources/Book.pdf#page=2)")
        ] {
            let target = try selection(text, match, raw: true)
            #expect(MarkdownBrush(sampling: target) == nil)
            let plan = brush.plan(for: target)
            #expect(plan.state.reason != nil)
            #expect(plan.change == nil)
        }
        #expect(try MarkdownBrush(sampling: selection("plain", "plain")) == nil)
        #expect(try brush.plan(for: selection("plain", "plain", caret: true)).change == nil)
        #expect(try brush.plan(for: selection("**one**two", "two")).change == nil)
        #expect(try brush.plan(for: selection(#"an \*escape"#, "*escape")).change == nil)
    }

    @Test func codePreservesBackticksAndCannotHideLinksOrOtherStyles() throws {
        let brush = try #require(MarkdownBrush(sampling: try selection("`sample`", "sample")))
        try paint(brush, selection("Use a`b", "a`b"), expected: "Use ``a`b``")
        try paint(brush, selection("Use `word", "`word"), expected: "Use `` `word ``")
        for source in ["[word](Notes.md)", "[[Notes|word]]", "**word**"] {
            #expect(try brush.plan(for: selection(source, "word")).change == nil)
        }
        #expect(try brush.plan(for: selection("a``b", "a``b")).change == nil)
        let highlight = try #require(MarkdownBrush(sampling: try selection("==one==", "one")))
        #expect(try highlight.plan(for: selection("a==b", "a==b")).change == nil)
    }
}
