import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct MarkdownFormattingTests {
    let path = VaultPath("Inbox/Note.md")!
    let citation = #"[Field Notes, p. 2](<../Sources/Field%20Notes.pdf#page=2> "Keep this title")"#

    private func selection(_ source: String, _ match: String, caret: Bool = false,
                           raw: Bool = false) throws -> MarkdownSelection {
        let view = MarkdownProjection(source, at: path, sourceMode: raw)
        var range = (view.visible as NSString).range(of: match, options: .literal)
        if caret { range.length = 0 }
        return try #require(MarkdownSelection(projection: view, visible: range))
    }

    private func run(_ command: MarkdownCommand, on item: MarkdownSelection) throws -> MarkdownSelection {
        let change = try #require(item.plan(command).change)
        let updated = try #require(item.applying(change, sourceMode: false))
        return try #require(MarkdownSelection(projection: updated, visible: updated.visibleRange(for: change.selection)))
    }

    @Test func inlineTogglesKeepUnicodeAndSourceRanges() throws {
        let body = "👨‍👩‍👧‍👦 Cafe\u{301} 🧪"
        let header = "\u{FEFF}---\r\nid: hello\r\n---\r\n"
        let initial = header + body + " by [Ada](../People/Ada.md#Intro)\r\nEnd"
        let item = try selection(initial, body)
        let bold = try run(.bold, on: item)
        #expect(bold.source.substring(with: bold.range) == body)
        #expect(bold.source as String == initial.replacingOccurrences(of: body, with: "**\(body)**"))
        #expect(bold.plan(.bold).state == .on)
        let both = try run(.italic, on: bold)
        #expect(both.plan(.bold).state == .on)
        #expect(both.plan(.italic).state == .on)
        let clean = try run(.clear, on: both)
        #expect(clean.syntax.document.markdown.utf8.elementsEqual(initial.utf8))
        let inner = try selection(bold.source as String, "afe", caret: true)
        let toggled = try run(.bold, on: inner)
        #expect(toggled.source as String == initial)
        #expect(toggled.range.location == inner.range.location - 2)

        let view = MarkdownProjection(initial, at: path, sourceMode: false)
        for offset in [1, 2, 4, body.utf16.count - 1, (body as NSString).range(of: "\u{301}", options: .literal).location] {
            #expect(MarkdownSelection(projection: view, visible: NSRange(location: offset, length: 0)) == nil)
        }
        #expect(MarkdownSelection(projection: view, visible: NSRange(location: NSNotFound, length: 3)) == nil)
    }

    /// Four marks in a row are literal text, so the second word has to join the first.
    @Test(arguments: MarkdownCommand.inline.filter { $0 != .clear })
    func aStyleGrowsOverTheWordNextToIt(command: MarkdownCommand) throws {
        for order in [["foo", "bar", "baz"], ["baz", "bar", "foo"], ["foo", "baz", "bar"]] {
            var item = try run(command, on: try selection("See foobarbaz.", order[0]))
            for word in order.dropFirst() {
                item = try run(command, on: try selection(item.source as String, word))
                #expect(item.source.substring(with: item.range) == word)
                #expect(item.plan(command).state == .on)
            }
            let mark = item.source.substring(with: NSRange(location: 4, length: item.source.range(of: "foo").location - 4))
            #expect(!mark.isEmpty && item.source as String == "See \(mark)foobarbaz\(mark).")
        }
    }

    /// Typing over the selection afterwards must not take one mark of a pair with it.
    @Test func theSelectionAfterJoiningHoldsNoMarks() throws {
        for (source, match, joined, word) in [("**Note**: check this", ": ", "**Note:** check this", ":"),
                                              ("a foot**Note** now", " foot", "a **footNote** now", "foot"),
                                              ("**Note**: due **today**", ": due **today**", "**Note: due today**", ": due today"),
                                              ("**Due** today**, Ada**", "**Due** today", "**Due today, Ada**", "Due today")] {
            let raw = MarkdownProjection(source, at: path, sourceMode: true)
            let range = (source as NSString).range(of: match, options: .literal)
            let item = try run(.bold, on: try #require(MarkdownSelection(projection: raw, visible: range)))
            #expect(item.source as String == joined, "\(source)")
            #expect(item.source.substring(with: item.range) == word, "\(source)")
            #expect(item.plan(.bold).state == .on)
        }
        // Over several lines every line keeps its own marks.
        let lines = try run(.bold, on: try selection("**One** two\nthree", " two\nthree"))
        #expect(lines.source as String == "**One** **two**\n**three**")
        #expect(lines.plan(.bold).state == .on)
    }

    /// Bold off for one word in a bold sentence means that word.
    @Test func takingAStyleOffPartOfTheTextLeavesTheRest() throws {
        for (command, source, word, expected) in [
            (MarkdownCommand.bold, "A **very important idea** here", "important", "A **very** important **idea** here"),
            (.bold, "A **very important** idea", "very", "A very **important** idea"),
            (.bold, "A **very important** idea", "important", "A **very** important idea"),
            (.bold, "**foobar**", "bar", "**foo**bar"),
            (.italic, "*Hamlet: A tragedy*", ": A tragedy", "*Hamlet*: A tragedy"),
            (.italic, "_one two three_", "two", "_one_ two _three_"),
            (.code, "`one two three`", "two", "`one` two `three`"),
            (.highlight, "==one two three==", "two", "==one== two ==three=="),
            (.strike, "~~one two~~", "two", "~~one~~ two"),
            // Marks inside the bold text stay whole.
            (.bold, "**one *two* three**", "two", "**one** *two* **three**"),
            // No place for a valid mark next to the word: the whole style goes, as before.
            (.bold, "**(one)two**", "two", "(one)two"),
            (.italic, "_foobar_", "bar", "foobar"),
            // Nor if this editor would read the result differently.
            (.italic, "_Hamlet: A tragedy_", ": A tragedy", "Hamlet: A tragedy"),
            (.bold, "*See **non-fiction** today*", "non-", "*See non-fiction today*"),
            (.highlight, "==x = y==", "y", "x = y"),
            (.bold, "- [ ] **one \\* two 🌊** end", "two", "- [ ] **one \\*** two **🌊** end"),
        ] {
            for raw in [false, true] {
                let item = try selection(source, word, raw: raw)
                #expect(item.plan(command).state == .on, "\(source)")
                let after = try run(command, on: item)
                #expect(after.source as String == expected, "\(source)")
                #expect(after.source.substring(with: after.range) == word, "\(source)")
                #expect(after.plan(command).state == .off, "\(source)")
            }
        }
        // On and off again gives back the first text.
        let first = "*Hamlet*: A tragedy"
        let on = try run(.italic, on: try selection(first, ": A tragedy"))
        #expect(on.source as String == "*Hamlet: A tragedy*")
        #expect(try run(.italic, on: on).source as String == first)
    }

    /// The preview hides the block ID, so the caret at the end of the text is the end of the line.
    @Test func returnKeepsTheBlockIDWithItsParagraph() throws {
        for (source, expected) in [("- Important finding ^ref\nEnd", "- Important finding ^ref\n- \nEnd"),
                                   ("- [x] Done ^ref", "- [x] Done ^ref\n- [ ] "),
                                   ("1. **Bold** ^ref", "1. **Bold** ^ref\n2. "),
                                   ("Important finding ^ref", "Important finding ^ref\n")] {
            for raw in [false, true] {
                let view = MarkdownProjection(source, at: path, sourceMode: raw)
                let caret = (view.visible as NSString).range(of: raw ? " ^ref" : source.contains("Bold") ? "Bold" : " ^ref", options: .literal)
                let at = !raw && source.contains("Bold") ? NSMaxRange(caret) : caret.location
                let item = try #require(MarkdownSelection(projection: view, visible: NSRange(location: at, length: 0)))
                let change = try #require(item.continuation(), "\(source)")
                #expect(change.applied(to: source) == expected)
                #expect(change.selection == NSRange(location: (expected as NSString).length - (source.hasSuffix("End") ? 4 : 0), length: 0))
            }
        }
    }

    @Test func returnBeforeAFinishedTaskAddsAnOpenOne() throws {
        for (source, expected) in [("- [x] Submit paper", "- [ ] \n- [x] Submit paper"),
                                   ("> 1. [X] **Submit** paper", "> 1. [ ] \n> 2. [X] **Submit** paper"),
                                   ("- [ ] Submit paper", "- [ ] \n- [ ] Submit paper")] {
            let item = try selection(source, "Submit", caret: true)
            let change = try #require(item.continuation())
            #expect(change.applied(to: source) == expected)
            let rest = (expected as NSString).substring(from: change.selection.location)
            #expect(rest.hasPrefix("Submit") || rest.hasPrefix("**Submit"))
        }
        // In the middle of the text the rest is a new, open task, as before.
        let middle = try #require(try selection("- [x] Submit paper", "paper", caret: true).continuation())
        #expect(middle.applied(to: "- [x] Submit paper") == "- [x] Submit \n- [ ] paper")
    }

    @Test func choosingAnotherFileKeepsTheOwnersWords() throws {
        var chosen = MarkdownLinkDraft(try selection("Read Methods first.", "Methods"), existing: nil)
        chosen.suggest(label: "Methods")
        chosen.suggest(label: "Protocol")
        #expect(chosen.label == "Methods")
        var empty = MarkdownLinkDraft(try selection("Read  first.", " first", caret: true), existing: nil)
        for label in ["Methods", "Protocol"] {
            empty.suggest(label: label)
            #expect(empty.label == label)
        }
        empty.label = "My words"
        empty.suggest(label: "Methods")
        #expect(empty.label == "My words")
    }

    @Test func caretPairsAreImmediatelyReversible() throws {
        for command in MarkdownCommand.inline {
            let item = try selection("A thought", "thought", caret: true)
            let pair = try run(command, on: item)
            let restored = try run(command, on: pair)
            #expect(restored.range == item.range)
            #expect(restored.source == item.source)
        }
    }

    @Test func mixedLinesSkipTrailingBoundaryAndToggleTogether() throws {
        let original = "## First\r\nplain\r\n\r\n  - [x] last\r\nuntouched"
        let all = try selection(original, String(original.dropLast(9)))
        #expect(all.plan(.heading(2)).state == .mixed)
        let heads = try run(.heading(2), on: all)
        #expect(heads.source as String == "## First\r\n## plain\r\n\r\n  ## last\r\nuntouched")
        let plain = try run(.paragraph, on: heads)
        #expect(plain.source as String == "First\r\nplain\r\n\r\n  last\r\nuntouched")
        let numbered = try run(.number, on: plain)
        #expect(numbered.source as String == "1. First\r\n2. plain\r\n\r\n  3. last\r\nuntouched")
        let mixed = try selection("**first**\nsecond\nthird", "**first**\nsecond\n")
        #expect(mixed.plan(.bold).state == .mixed)
        let bold = try run(.bold, on: mixed)
        #expect(bold.source as String == "**first**\n**second**\nthird")
        let cleared = try run(.bold, on: bold)
        #expect(cleared.source as String == "first\nsecond\nthird")
    }

    @Test func codeEscapesAndFencesStayLiteral() throws {
        let text = #"`value` and \*literal\* and *italic*"#
        let literal = try selection(text, "literal")
        #expect(literal.plan(.italic).state == .off)
        #expect(try selection(text, "value").plan(.bold).state.enabled == false)
        let code = try run(.code, on: selection("Use a`b here", "a`b"))
        #expect(code.source as String == "Use ``a`b`` here")
        #expect(try run(.code, on: code).source as String == "Use a`b here")
        let padded = try run(.code, on: selection("x `word", "`word"))
        #expect(padded.source as String == "x `` `word ``")
        #expect(try run(.code, on: padded).source as String == "x `word")
        let block = try run(.fence, on: selection("a\r\nb\r\nc", "a\r\nb"))
        #expect(block.source as String == "```\r\na\r\nb\r\n```\r\nc")
        #expect(try run(.fence, on: block).source as String == "a\r\nb\r\nc")
        for source in ["```swift\n*sample*\n```", "1. ~~~\n   sample\n   ~~~", "> ~~~\n> sample\n> ~~~", "    sample"] {
            let item = try selection(source, "sample")
            #expect(!item.plan(.italic).state.enabled)
            #expect(item.continuation() == nil)
        }
    }

    @Test func formattingNeverReclassifiesHeadersOrPassages() throws {
        let header = "---\r\nid: 6c6546c4-e470-4f48-ac62-669abaf70b50\r\ncaptured_at: 2026-12-09T08:24:00.000Z\r\n---\r\n"
        let original = header + "Reason\r\n\r\n> Exact quote\r\n\r\n" + citation + "\r\n\r\nComment 🗂"
        for raw in [false, true] {
            for match in ["Reason", "Exact quote", raw ? citation : "Field Notes, p. 2"] {
                let item = try selection(original, match, raw: raw)
                #expect(MarkdownCommand.all.allSatisfy { !item.plan($0).state.enabled })
            }
        }
        #expect(try !selection(original, "captured_at", raw: true).plan(.bullet).state.enabled)
        let bold = try run(.bold, on: selection(original, "Comment 🗂"))
        let parsed = bold.syntax.document
        #expect(parsed.reason == "Reason")
        #expect(parsed.quote == "Exact quote")
        #expect(parsed.primaryCitation?.pdfPage == 2)
        #expect(parsed.primaryCitation?.target.value == "Sources/Field Notes.pdf")
        #expect(parsed.metadata.id == UUID(uuidString: "6c6546c4-e470-4f48-ac62-669abaf70b50"))
        #expect(parsed.markdown.utf8.elementsEqual(original.replacingOccurrences(of: "Comment 🗂", with: "**Comment 🗂**").utf8))
        let noQuote = header + citation
        #expect(try !selection(noQuote, citation, raw: true).plan(.italic).state.enabled)
        let rule = try run(.divider, on: selection("\nreasoning:\n---\ntext", "\n", caret: true))
        #expect(rule.source.hasPrefix("***"))
        #expect(rule.syntax.document.frontMatter == nil)
    }

    @Test func aliasesAndLinksAreIndivisibleAndKeepTheirEncoding() throws {
        let link = #"[go](<../A%20B.md#Heading%202> "old title")"#
        let initial = "See \(link) 👋"
        let view = MarkdownProjection(initial, at: path, sourceMode: false)
        #expect(MarkdownSelection(projection: view, visible: NSRange(location: 5, length: 1)) == nil)
        let bold = try run(.bold, on: selection(initial, "go"))
        #expect(bold.source as String == "See **\(link)** 👋")
        #expect(bold.syntax.document.links.first?.fragment == "Heading%202")
        #expect(try !selection(initial, "Heading", raw: true).plan(.bold).state.enabled)
        #expect(try !selection("See [site](https://example.org/a_b)", "example").plan(.bold).state.enabled)
        #expect(try !selection("See [[name#part|alias]]", "part", raw: true).plan(.code).state.enabled)
        #expect(try !selection("See [[name#part|alias]]", "alias").plan(.code).state.enabled)
        let item = try selection(initial, "go")
        var dialog = MarkdownLinkDraft(item, existing: item.editableLink)
        dialog.label = "My [label]"
        let edit = try #require(dialog.change())
        let after = try #require(item.applying(edit, sourceMode: false, link: dialog))
        #expect(after.source == #"See [My \[label\]](<../A%20B.md#Heading%202> "old title") 👋"#)
        #expect(after.visible == "See My [label] 👋")
        let nested = try selection("  - \(link)", "go")
        if let indent = nested.plan(.indent).change {
            #expect(nested.applying(indent, sourceMode: false) == nil)
        }
    }

    @Test func explicitURLAndRelativeVaultDestinations() throws {
        let url = "https://example.org/a_(b)?q=x%20y#Intro"
        let item = try selection("Read " + url, url)
        var draft = MarkdownLinkDraft(item, existing: nil)
        #expect(draft.destination == url)
        draft.label = "Document"
        let webEdit = try #require(draft.change())
        let web = try #require(item.applying(webEdit, sourceMode: true, link: draft))
        #expect(web.source == "Read [Document](<\(url)>)")
        draft.destination = VaultPath("Notes/One & Two.md")!.relativeLink(from: path, fragment: "Intro")
        let localEdit = try #require(draft.change())
        let local = try #require(item.applying(localEdit, sourceMode: false, link: draft))
        #expect(local.source == "Read [Document](../Notes/One%20%26%20Two.md#Intro)")
        #expect(local.visible == "Read Document")
        draft.destination = "one\ntwo"
        #expect(draft.change() == nil)
    }

    @Test func repeatingAnActionOnSeveralLinesOrSpacesRemainsBalanced() throws {
        for original in ["one\ntwo", "one ", " one", "one\r\ntwo\r\n", "- one\n- two"] {
            let item = try selection(original, original)
            let bold = try run(.bold, on: item)
            #expect(bold.plan(.bold).state == .on)
            let plain = try run(.bold, on: bold)
            #expect(plain.source as String == original)
        }
        let mixed = try selection("_one_ and two", "_one_ and two")
        let uniform = try run(.italic, on: mixed)
        #expect(uniform.source as String == "*one and two*")
        #expect(try run(.italic, on: uniform).source as String == "one and two")
        let pair = try run(.bold, on: selection("hello", "hello", caret: true))
        #expect(pair.plan(.italic).state != .on)
    }

    @Test func literalExamplesImagesAndAddressesStayIntact() throws {
        let literal = "~~~~\n```\nsample\n```\n~~~~"
        #expect(try !selection(literal, "sample").plan(.fence).state.enabled)
        let two = "```\nx\n```\nplain\n```\ny\n```"
        #expect(try !selection(two, "x\n```\nplain\n```\ny").plan(.fence).state.enabled)
        let ticks = try selection("a``b\nordinary", "a``b")
        if let change = ticks.plan(.code).change { #expect(ticks.applying(change, sourceMode: false) == nil) }
        let image = try selection("![Photo](photo.png)", "[Photo](photo.png)")
        #expect(!image.plan(.bold).state.enabled)
        #expect(!image.plan(.link).state.enabled)
        let url = "https://example.org/a#Intro"
        #expect(try !selection(url, "example").plan(.bold).state.enabled)
        #expect(try !selection(url, url).plan(.quote).state.enabled)
        #expect(try selection(url, url).plan(.link).state.enabled)
    }

    @Test func returnLeavesClosingDelimitersWithTheFinishedItem() throws {
        for (text, anchor, expected) in [
            ("- **item**", "**\n", "- **item**\n- "),
            ("- ***item***", "***\n", "- ***item***\n- "),
            ("- **item**", "em", "- **it**\n- **em**"),
            ("1. `code`", "`\n", "1. `code`\n2. "),
            ("**line**", "**\n", "**line**\n")
        ] {
            let item = try selection(text + "\n", anchor, caret: true)
            let edit = try #require(item.continuation())
            #expect(edit.applied(to: text + "\n") == expected + "\n")
        }
    }

    @Test func wholeWrappersAndPartialSelectionsHavePredictableToggles() throws {
        for (start, add, remove, end) in [
            ("**word**", MarkdownCommand.italic, MarkdownCommand.italic, "**word**"),
            ("*word*", .bold, .italic, "**word**"),
            ("~~word~~", .bold, .strike, "**word**")
        ] {
            let item = try run(add, on: selection(start, start))
            #expect(item.plan(add).state == .on)
            #expect(item.plan(remove).state == .on)
            #expect(try run(remove, on: item).source as String == end)
        }
        let inside = try selection("**word**", "ord", caret: true)
        #expect(inside.plan(.bold).state == .on)
        #expect(!inside.plan(.italic).state.enabled)
        #expect(try run(.bold, on: inside).source as String == "word")
        let across = try selection("Read **this** next", "this** ne")
        #expect(!across.plan(.italic).state.enabled)
        #expect(!across.plan(.clear).state.enabled)
        #expect(try !selection("a``b", "a``b").plan(.code).state.enabled)
        #expect(try !selection(#"a \* b"#, "*").plan(.bold).state.enabled)
    }

    @Test func linkSheetDoesNotChangeUntouchedDestinationsOrAcceptStaleRequests() throws {
        let link = #"[old](  <../File(2).md#Heading> "title" )"#
        let item = try selection(link, link, raw: true)
        let request = MarkdownSelectionRequest(tab: UUID(), selection: item, sourceMode: true)
        let existing = try #require(item.editableLink)
        var draft = MarkdownLinkDraft(item, existing: existing)
        #expect(draft.change() == nil)
        draft.label = "new"
        let edit = try #require(draft.change())
        let result = try #require(item.applying(edit, sourceMode: true, link: draft))
        #expect(result.source == link.replacingOccurrences(of: "old", with: "new"))
        #expect(request.matches(item))
        #expect(try !request.matches(selection(result.source, result.source, raw: true)))
        #expect(try !request.matches(selection(link, "old", raw: true)))
        let url = "<https://example.org/a_b#two>"
        let address = try selection(url, url)
        let new = MarkdownLinkDraft(address, existing: nil)
        #expect(new.destination == "https://example.org/a_b#two")
        let newEdit = try #require(new.change())
        #expect(address.applying(newEdit, sourceMode: true, link: new)?.source ==
                "[https://example.org/a_b#two](https://example.org/a_b#two)")
    }

    @Test func listSplitsMoveWhitespaceOutsideTheDelimiters() throws {
        for (anchor, expected) in [
            (" two", "- **one**\n-  **two**"),
            ("two", "- **one** \n- **two**")
        ] {
            let item = try selection("- **one two**", anchor, caret: true)
            let change = try #require(item.continuation())
            let result = try #require(item.applying(change, sourceMode: false))
            #expect(result.source == expected)
            #expect(result.syntax?.inline.count == 2)
            #expect(change.selection.location == (expected as NSString).range(of: "two").location)
        }
    }

    @Test func editingOnlyALabelPreservesPathAndFragmentWhitespace() throws {
        let original = "See [old](< Notes.md#Topic >)"
        let item = try selection(original, "old")
        let existing = try #require(item.editableLink)
        var draft = MarkdownLinkDraft(item, existing: existing)
        #expect(draft.change() == nil)
        draft.label = "new"
        let update = try #require(draft.change())
        let after = try #require(item.applying(update, sourceMode: false, link: draft))
        #expect(after.source == "See [new](< Notes.md#Topic >)")
        guard case .file(let link) = after.links.first?.reference else {
            Issue.record("Expected an ordinary vault link.")
            return
        }
        #expect(link.target.value == "Inbox/ Notes.md")
        #expect(link.fragment == "Topic ")
    }

    @Test func unparsedDestinationsStayOutOfFormattingAndContinuation() throws {
        for source in ["\t- [map](Projects.md)", "\t- [[Projects#intro|details]]",
                       "See [map](Projects(1.md)", "See [map](Projects"] {
            let item = try selection(source, "Projects", caret: true, raw: true)
            #expect(MarkdownCommand.all.allSatisfy { !item.plan($0).state.enabled })
            #expect(item.continuation() == nil)
        }
        // Balanced parentheses belong to the destination, so this is a link like any other.
        let states = try ["Projects", "Projects(1)"].map { name in
            let item = try selection("See [map](\(name).md)", "Projects", caret: true, raw: true)
            #expect(item.links.count == 1)
            return MarkdownCommand.all.map { item.plan($0).state }
        }
        #expect(states[0] == states[1])
        let literal = try selection("`[map](Projects.md)`", "Projects")
        #expect(literal.plan(.code).state == .on)
        #expect(try selection("A [map](Projects.md)", "A").plan(.bold).state.enabled)
    }

    @Test func nestedEmphasisCanShareEitherEndOfAnOuterSpan() throws {
        for (start, add) in [("*one two*", MarkdownCommand.bold), ("**one two**", .italic)] {
            for word in ["one", "two"] {
                let item = try run(add, on: selection(start, word))
                #expect(item.plan(.bold).state == .on)
                #expect(item.plan(.italic).state == .on)
                let undone = try run(add, on: item)
                #expect(undone.source as String == start)
                #expect(undone.source.substring(with: undone.range) == word)
            }
        }
        let start = try selection("- ***item***", "item", caret: true)
        let change = try #require(start.continuation())
        #expect(change.applied(to: "- ***item***") == "- \n- ***item***")
    }

    @Test func finalEmptyLineInsideAnUnfinishedFenceIsStillLiteral() throws {
        for prefix in ["```swift\n", "~~~\r\nexample\r\n", "```\n\n"] {
            let view = MarkdownProjection(prefix, at: path, sourceMode: false)
            let item = try #require(MarkdownSelection(projection: view,
                visible: NSRange(location: view.visible.utf16.count, length: 0)))
            #expect(!item.plan(.bold).state.enabled)
            #expect(!item.plan(.task).state.enabled)
            #expect(item.continuation() == nil)
        }
        let closed = MarkdownProjection("```\nexample\n```\n", at: path, sourceMode: false)
        let outside = try #require(MarkdownSelection(projection: closed,
            visible: NSRange(location: closed.visible.utf16.count, length: 0)))
        #expect(outside.plan(.bold).state.enabled)
    }

    @Test func returnContinuesOrEndsOneItem() throws {
        for (initial, expected) in [
            ("  9) [X] Done", "  9) [X] Done\r\n  10) [ ] "),
            ("\t- item", "\t- item\r\n\t- "),
            ("- [ ] ", ""), ("> - ", "> "), ("> ", ""), ("2. ", "")
        ] {
            let item = try selection(initial + "\r\nNext", "\r\n", caret: true)
            let edit = try #require(item.continuation())
            #expect(edit.applied(to: item.source as String) == expected + "\r\nNext")
            #expect(edit.selection.location == expected.utf16.count)
        }
    }
}
