import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct PortableFormattingTests {
    private let path = VaultPath("Inbox/Portable.md")!

    private func select(_ source: String, _ match: String? = nil, raw: Bool,
                        caret: Bool = false) throws -> MarkdownSelection {
        let view = MarkdownProjection(source, at: path, sourceMode: raw)
        var range = match.map { (view.visible as NSString).range(of: $0, options: .literal) }
            ?? NSRange(location: 0, length: view.visible.utf16.count)
        if caret { range.length = 0 }
        return try #require(MarkdownSelection(projection: view, visible: range))
    }

    private func apply(_ command: MarkdownCommand, to item: MarkdownSelection,
                       raw: Bool, expecting expected: String) throws -> MarkdownSelection {
        let change = try #require(item.plan(command).change)
        let view = try #require(item.applying(change, sourceMode: raw))
        #expect(view.source.utf8.elementsEqual(expected.utf8))
        return try #require(MarkdownSelection(projection: view, visible: view.visibleRange(for: change.selection)))
    }

    @Test(arguments: [false, true])
    func addingAPassageCommentUsesTheExistingNewlinesAndProtectsTheSource(raw: Bool) throws {
        let capture = """
        ---
        id: 35bcb71c-4442-4c65-8317-bdc074b97d37
        captured_at: 2026-12-09T08:24:00.000Z
        ---
        Retain this observation.

        > Exactly 15 mm.

        [Reading, p. 2](../Paper.pdf#page=2)
        """
        for newline in ["\r\n", "\n"] {
            for existing in 0...3 {
                let base = capture.replacingOccurrences(of: "\n", with: newline)
                let original = base + String(repeating: newline, count: existing)
                let view = MarkdownProjection(original, at: path, sourceMode: raw)
                let edit = try #require(view.commentStart)
                let expected = base + String(repeating: newline, count: max(2, existing))
                #expect(edit.selection == NSRange(location: expected.utf16.count, length: 0))
                if existing >= 2 {
                    #expect(edit.replacement.isEmpty)
                    continue
                }
                let end = NSRange(location: view.visible.utf16.count, length: 0)
                let item = try #require(MarkdownSelection(projection: view, visible: end))
                let changed = try #require(item.applying(edit, sourceMode: raw))
                #expect(changed.source.utf8.elementsEqual(expected.utf8))
                #expect(changed.syntax?.document.primaryCitation?.fragment == "page=2")
                #expect(changed.syntax?.document.quote == "Exactly 15 mm.")
                #expect(changed.syntax?.document.reason == "Retain this observation.")
            }
        }
        let openFence = MarkdownProjection(capture + "\n\n~~~swift\n", at: path, sourceMode: raw)
        #expect(openFence.commentStart == nil)
        #expect(MarkdownProjection("An ordinary note", at: path, sourceMode: raw).commentStart == nil)
    }

    @Test(arguments: [false, true])
    func highlightKeepsCharactersAndSupportsAnEmptyTypingPosition(raw: Bool) throws {
        let words = "👩‍🔬 Cafe\u{301}"
        let prefix = "\u{FEFF}---\r\nid: sample\r\n---\r\nA "
        let suffix = " [Map](../Map%20A.md#Heading%202)\r\n"
        let original = prefix + words + suffix
        let selected = try select(original, words, raw: raw)
        let marked = try apply(.highlight, to: selected, raw: raw, expecting: prefix + "==\(words)==" + suffix)
        #expect(marked.source.substring(with: marked.range) == words)
        #expect(marked.plan(.highlight).state == .on)
        _ = try apply(.highlight, to: marked, raw: raw, expecting: original)
        _ = try apply(.clear, to: marked, raw: raw, expecting: original)

        let caret = try select("A thought", "thought", raw: raw, caret: true)
        let empty = try apply(.highlight, to: caret, raw: raw, expecting: "A == ==thought")
        #expect(empty.source.substring(with: empty.range) == " ")
        #expect(empty.plan(.highlight).state == .on)
        let restored = try apply(.highlight, to: empty, raw: raw, expecting: "A thought")
        #expect(restored.range == caret.range)
        _ = try apply(.clear, to: empty, raw: raw, expecting: "A thought")
    }

    @Test(arguments: [false, true])
    func highlightDistinguishesLiteralEqualsAndMixedSelections(raw: Bool) throws {
        let literal = [
            "a == b", "a==b && c==d", "====", "===example===", #"\==escaped\=="#,
            "`==literal==`", "```\n==literal==\n```", "    ==indented==",
            "[label](<../==not a highlight==.md>)"
        ].joined(separator: "\n")
        let item = try select(literal, raw: raw)
        #expect(!item.marks.contains { $0.command == .highlight })
        let comparison = try select("**a==b && c==d**", raw: raw)
        #expect(comparison.plan(.bold).state == .on)
        #expect(!comparison.plan(.highlight).state.enabled)
        _ = try apply(.clear, to: comparison, raw: raw, expecting: "a==b && c==d")
        #expect(try !select(literal, "literal", raw: raw).plan(.highlight).state.enabled)
        #expect(try !select("a=word", "word", raw: raw).plan(.highlight).state.enabled)
        let mixed = try select("==one== and two", raw: raw)
        #expect(mixed.plan(.highlight).state == .mixed)
        let marked = try apply(.highlight, to: mixed, raw: raw, expecting: "==one and two==")
        _ = try apply(.highlight, to: marked, raw: raw, expecting: "one and two")
    }

    @Test(arguments: [false, true])
    func taskListKeepsLeadingCitationToggleable(raw: Bool) throws {
        let line = "[1] Müller lesen"
        let task = try apply(.task, to: select(line, raw: raw), raw: raw, expecting: "- [ ] " + line)
        let done = try apply(.toggleTask, to: task, raw: raw, expecting: "- [x] " + line)
        _ = try apply(.toggleTask, to: done, raw: raw, expecting: "- [ ] " + line)
        _ = try apply(.task, to: select("[X] Done", raw: raw), raw: raw, expecting: "- [X] Done")
        let custom = try select("- " + line, raw: raw)
        #expect(!custom.plan(.toggleTask).state.enabled)
        #expect(!custom.plan(.task).state.enabled)
    }

    @Test(arguments: [false, true])
    func taskCompletionChangesOnlyStandardStatusCharacters(raw: Bool) throws {
        let selected = "  09) [X]\tDone\r\n> - [ ] 👩‍🔬\r\n- [?] Maybe\r\n[ ] Just text\r\n"
        let rest = "- [ ] Outside"
        let mixed = try select(selected + rest, selected, raw: raw)
        #expect(mixed.plan(.toggleTask).state == .mixed)
        let done = selected.replacingOccurrences(of: "> - [ ]", with: "> - [x]")
        let completed = try apply(.toggleTask, to: mixed, raw: raw, expecting: done + rest)
        #expect(completed.range == mixed.range)
        #expect(completed.plan(.toggleTask).state == .on)
        let undone = done.replacingOccurrences(of: "[X]", with: "[ ]").replacingOccurrences(of: "[x]", with: "[ ]")
        let open = try apply(.toggleTask, to: completed, raw: raw, expecting: undone + rest)
        #expect(open.plan(.toggleTask).state == .off)

        let inBox = try select("- [ ] Write", " ]", raw: raw, caret: true)
        #expect(inBox.plan(.task).state == .on)
        let checked = try apply(.toggleTask, to: inBox, raw: raw, expecting: "- [x] Write")
        #expect(checked.range == inBox.range)
        _ = try apply(.task, to: checked, raw: raw, expecting: "Write")
        let custom = try select("- [/] In progress", raw: raw)
        for action in [MarkdownCommand.toggleTask, .task, .bullet, .paragraph, .clear, .fence] {
            #expect(!custom.plan(action).state.enabled)
        }
        _ = try apply(.bold, to: custom, raw: raw, expecting: "- [/] **In progress**")
        for line in ["- [*] Starred*", "1. [`] Literal`", "> + [*] Action*"] {
            let marker = try select(line, raw: raw)
            #expect(!marker.plan(.clear).state.enabled)
            #expect(!marker.plan(.toggleTask).state.enabled)
        }
    }

    @Test(arguments: [false, true])
    func noteCalloutsKeepParagraphsLinksLineEndingsAndTitleSelection(raw: Bool) throws {
        let empty = try select("", raw: raw)
        let title = try apply(.callout, to: empty, raw: raw, expecting: "> [!note] Title")
        #expect(title.source.substring(with: title.range) == "Title")
        #expect(title.plan(.callout).state == .on)
        _ = try apply(.callout, to: title, raw: raw, expecting: "Title")
        let text = "Title 👋\r\nSee [Map](../Map%20A.md#Intro)\r\n\r\n  End  "
        let expected = "> [!note] Title 👋\r\n> See [Map](../Map%20A.md#Intro)\r\n> \r\n>   End  "
        let start = try select(text, raw: raw)
        let quoted = try apply(.callout, to: start, raw: raw, expecting: expected)
        let restored = try apply(.callout, to: quoted, raw: raw, expecting: text)
        #expect(restored.range == start.range)

        let line = try select("> [!note] My title\r\nNext", "\r\n", raw: raw, caret: true)
        let split = try #require(line.continuation())
        #expect(split.applied(to: line.source as String) == "> [!note] My title\r\n> \r\nNext")
    }

    @Test(arguments: [false, true])
    func partialOrCustomCalloutsOnlyExposeTheirText(raw: Bool) throws {
        for marker in ["> [!note] ", "> [!note]+ ", "> [!warning]- ", "> [!plugin|red] "] {
            let original = marker + "Title\n> Body"
            for word in ["Title", "Body"] {
                let part = try select(original, word, raw: raw)
                for action in [MarkdownCommand.callout, .quote, .heading(2), .paragraph, .task, .fence] {
                    #expect(!part.plan(action).state.enabled)
                }
            }
            let first = try select(original, "Title", raw: raw)
            let styled = try apply(.highlight, to: first, raw: raw, expecting: marker + "==Title==\n> Body")
            _ = try apply(.clear, to: styled, raw: raw, expecting: original)
            if marker != "> [!note] " {
                let whole = try select(original, raw: raw)
                #expect(!whole.plan(.callout).state.enabled)
                #expect(!whole.plan(.clear).state.enabled)
            }
        }
    }

    @Test(arguments: [false, true])
    func blockReferencesAndEmbedsStayIntact(raw: Bool) throws {
        let suffix = " \t^abc-123  "
        let whole = try select("Prose" + suffix, raw: raw)
        let marked = try apply(.highlight, to: whole, raw: raw, expecting: "==Prose==" + suffix)
        _ = try apply(.clear, to: marked, raw: raw, expecting: "Prose" + suffix)
        _ = try apply(.code, to: whole, raw: raw, expecting: "`Prose`" + suffix)
        for action in [MarkdownCommand.callout, .quote, .heading(2), .link, .task, .fence] {
            #expect(!whole.plan(action).state.enabled)
        }
        let anchor = try select("^only-id", raw: raw, caret: true)
        #expect(!anchor.plan(.highlight).state.enabled)
        #expect(!anchor.plan(.link).state.enabled)
        let embed = try select("Keep ![[Map#^abc-123|400]] here", raw: raw)
        #expect(MarkdownCommand.all.allSatisfy { !embed.plan($0).state.enabled })
    }

    @Test(arguments: [false, true])
    func mixedLongSelectionKeepsEveryLinkAndNestedMark(raw: Bool) throws {
        let lines = (0..<300).map { "**Word \($0)** [map](../Map.md#Heading%20\($0))" }
        let highlighted = lines.map { "==\($0)==" }.joined(separator: "\n")
        let initial = lines.enumerated().map { $0.offset.isMultiple(of: 3) ? "==\($0.element)==" : $0.element }
        let all = try select(initial.joined(separator: "\n"), raw: raw)
        #expect(all.plan(.highlight).state == .mixed)
        let marked = try apply(.highlight, to: all, raw: raw, expecting: highlighted)
        #expect(marked.plan(.highlight).state == .on)
        _ = try apply(.highlight, to: marked, raw: raw, expecting: lines.joined(separator: "\n"))
    }
}
