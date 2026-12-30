import AppKit
@testable import FolioWeft
import FolioWeftCore
import Testing

@MainActor
struct EditorReflowTests {
    private let path = VaultPath("Journal.md")!

    @Test func listParagraphsUseBodyStylesAndAllowFormatting() throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        let text = "- one\n\n    second\n\n    - two\n\n        nested **bold**\n\n          example\n\nEnd\n\n    outside"
        editor.sync(path: path, text: text, sourceMode: false)
        let view = editor.textView
        for word in ["second", "nested", "example", "outside"] {
            let range = (view.string as NSString).range(of: word)
            let code = word == "example" || word == "outside"
            let attributes = view.markdownStorage.attributes(at: range.location, effectiveRange: nil)
            let font = code ? view.typography.codeFont : view.typography.bodyFont
            let paragraph = code ? view.typography.codeParagraph : view.typography.bodyParagraph
            #expect(attributes[.font] as? NSFont == font, "\(word)")
            #expect(attributes[.paragraphStyle] as? NSParagraphStyle == paragraph, "\(word)")
            view.setSelectedRange(range)
            let item = try #require(editor.selection())
            #expect(item.plan(.bold).state.enabled == !code, "\(word)")
            #expect(item.plan(.bullet).state.enabled == !code, "\(word)")
        }
        view.setSelectedRange((view.string as NSString).range(of: "bold"))
        #expect(editor.selection()?.plan(.bold).state == .on)
    }

    @Test(arguments: [false, true], ["first", "[first](Old.md)"])
    func addingAndRemovingABulletRestylesOnlyTheAffectedList(raw: Bool, first: String) throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        let prefix = "---\r\ntitle: Note\r\n---\r\nSee [🌊](Water.md)\r\n\r\n"
        let tail = String(repeating: "- later\r\n\r\n    unrelated\r\n\r\n", count: 650)
        let text = prefix + "one\r\n\r\n    \(first)\r\n\r\n\tlast\r\n\r\nEnd\r\n\r\n" + tail
        editor.sync(path: path, text: text, sourceMode: raw)
        let view = editor.textView
        let start = (view.string as NSString).range(of: "one").location
        for adding in [true, false] {
            let before = try #require(editor.projection)
            view.insertText(adding ? "- " : "", replacementRange: NSRange(location: start, length: adding ? 0 : 2))
            _ = editor.selection()
            let after = try #require(editor.projection)
            #expect(after.links.count == (adding && first.hasPrefix("[") ? 2 : 1))
            let visible = view.string as NSString
            let edited = NSRange(location: start, length: adding ? 2 : 0)
            let repaint = try #require(MarkdownReflow.affected(from: before, to: after, editedVisible: edited))
            #expect(repaint.encloses(visible.range(of: "last")))
            #expect(NSMaxRange(repaint) <= visible.range(of: "End").location)
            let font = view.markdownStorage.attribute(.font, at: visible.range(of: "last").location, effectiveRange: nil)
            #expect(font as? NSFont == (adding && !raw ? view.typography.bodyFont : view.typography.codeFont))
        }
    }

    @Test func closingTheLastTabReleasesBothWindowsSnapshotsAndNativeHistory() async throws {
        _ = NSApplication.shared
        let windows = WritingWindows()
        let reader = MarkdownEditorHost()
        let quick = MarkdownEditorHost()
        let tab = UUID()
        let text = String(repeating: "See [entry](Log.md) for a comparison.\n", count: 1_000)
        let document = try NoteDocument(path: path, bytes: Data(text.utf8))
        weak var previous: MarkdownTextView?
        weak var owner: MarkdownTabEditor?
        try autoreleasepool {
            @MainActor func display(_ host: MarkdownEditorHost, _ connection: MarkdownEditorConnection) {
                host.display(MarkdownEditor(id: tab, path: path, text: text, sourceMode: false,
                                            focus: nil, textChanged: { _ in }, follow: { _ in },
                                            connection: connection, openedDocument: document))
                connection.present(document, in: tab)
            }
            display(reader, windows.main)
            reader.releaseEditor()
            display(quick, windows.quick)
            let editor = try #require((quick.subviews.first as? NSScrollView)?.documentView as? MarkdownTextView)
            previous = editor
            owner = try #require(editor.delegate as? MarkdownTabEditor)
            editor.insertText("Edited ", replacementRange: NSRange(location: 0, length: 0))
            try #require(editor.editHistory.canUndo)
            windows.keep([])
            quick.releaseEditor()
        }
        // AppKit briefly retains even standalone text views after editing.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while previous != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(windows.main.parsed?.tab == nil)
        #expect(windows.quick.parsed?.tab == nil)
        #expect(owner == nil)
        #expect(previous == nil)
    }

    @Test func aQuotedLinkWhoseLabelStartsWithAnExclamationIsNotACallout() throws {
        _ = NSApplication.shared
        let text = "> [!note](Notes.md)"
        let preview = MarkdownProjection(text, at: path, sourceMode: false)
        try #require(preview.visible == "> !note")
        let block = MarkdownBlock(text)
        try #require(!block.isCallout)
        let editor = MarkdownTextView()
        editor.string = preview.visible
        editor.styleMarkdown(preview, sourceMode: false)
        #expect(editor.markdownStorage.attribute(.link, at: 2, effectiveRange: nil) as? String == "[!note](Notes.md)")
        #expect(MarkdownBlock("> [!note] [Link](Notes.md)").isCallout)
    }

    @Test func aTypingGroupKeepsTheChangeAndRestoresExactUnicodeBytes() throws {
        let start = String(repeating: "Check [this](Notes.md).\r\n", count: 15_000)
        let caret = NSRange(location: 12, length: 0)
        let revision = MarkdownRevision(selections: [caret])
        var text = start
        var position = caret
        for letter in ["à", " ", "🌊", "e", "\u{301}", "!", "\r\n"] {
            let after = (text as NSString).replacingCharacters(in: position, with: letter)
            revision.record(position, before: text, after: after)
            text = after
            position.location += letter.utf16.count
        }
        try #require(revision.changes.count == 1)
        #expect(revision.changes[0].text.isEmpty)
        let (undo, redo) = try #require(revision.restoring(text, selections: [position]))
        #expect(undo.utf8.elementsEqual(start.utf8))
        #expect(redo.selections == [position])
        let (result, _) = try #require(redo.restoring(undo, selections: [caret]))
        #expect(result.utf8.elementsEqual(text.utf8))
    }

    @Test func groupedBackspaceForwardDeleteAndCompositionReverseInOrder() throws {
        let start = "A café and a flower 🌻 at dawn"
        let group = MarkdownRevision(selections: [])
        var buffer = start
        for (find, replace) in [("🌻", ""), ("flower ", ""), (" at", "に"), ("に", "日本"),
                                ("日本", "日本語"), ("café", ""), (" and", "")] {
            let range = (buffer as NSString).range(of: find)
            try #require(range.location != NSNotFound)
            let after = (buffer as NSString).replacingCharacters(in: range, with: replace)
            group.record(range, before: buffer, after: after)
            buffer = after
        }
        let (restored, redo) = try #require(group.restoring(buffer, selections: []))
        #expect(restored == start)
        let (reapplied, _) = try #require(redo.restoring(restored, selections: []))
        #expect(reapplied == buffer)
        #expect(group.restoring("", selections: []) == nil)
    }

    @Test func aLargeSelectionPublishesOnlyWhileItsRangeIsCurrent() async throws {
        _ = NSApplication.shared
        let text = String(repeating: "Follow [the reading](Reading.md) today.\n", count: 520)
        let item = MarkdownTabEditor()
        item.sync(path: path, text: text, sourceMode: false)
        let tab = UUID()
        let all = NSRange(location: 0, length: item.textView.markdownStorage.length)
        item.textView.setSelectedRange(all)
        var result: FormattingStatus?
        let old = try #require(item.inspectLongSelection(in: tab) { result = $0 })
        item.textView.setSelectedRange(NSRange(location: 0, length: 0))
        await old.value
        #expect(result == nil)
        #expect(item.inspectLongSelection(in: tab) { result = $0 } == nil)
        item.textView.setSelectedRange(all)
        let latest = try #require(item.inspectLongSelection(in: tab) { result = $0 })
        await latest.value
        #expect(result == FormattingStatus(tab: tab, selection: item.selection()))
    }

    @Test func popOutStaysOnTheReaderDisplayAndAvoidsThePageIfEitherSideFits() {
        let size = NSSize(width: 620, height: 480)
        for origin in [NSPoint.zero, NSPoint(x: -1_728, y: 1_000)] {
            let display = NSRect(origin: origin, size: NSSize(width: 1_728, height: 1_030))
            for x in [340, 744] {
                let pane = NSRect(x: origin.x + CGFloat(x), y: origin.y + 46, width: 744, height: 900)
                let start = QuickEditPlacement.origin(for: size, beside: pane, visible: display)
                let window = NSRect(origin: start, size: size)
                #expect(display.contains(window))
                #expect(!pane.intersects(window))
                #expect(window.maxY <= pane.maxY - 40)
            }
        }
    }

    @Test func returningToADraftRestoresTheParagraphBeforeFocusAndKeepsItsHistory() throws {
        _ = NSApplication.shared
        let host = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 750, height: 310))
        defer { host.releaseEditor() }
        let connection = MarkdownEditorConnection()
        let note = UUID(), other = UUID()
        let otherPath = VaultPath("Other.md")!
        let original = (1...180).map {
            "Sample \($0) reading taken on the north bank of the river before sunrise.\n"
        }.joined()
        var draft = original
        var selected = note
        func displayNote() {
            host.display(MarkdownEditor(id: note, path: path, text: draft, sourceMode: false,
                                        focus: nil, textChanged: { draft = $0 }, follow: { _ in },
                                        connection: connection, isCurrent: { selected == note && $0 == draft }))
        }
        displayNote()
        let updated = "---\ntitle: Draft\n---\n" + original
        host.updateDraft(tabID: note, before: draft, after: updated, group: UUID(), name: "Edit Property")
        draft = updated
        let scroll = try #require(host.subviews.first as? MarkdownScrollView)
        let editor = try #require(scroll.documentView as? MarkdownTextView)
        scroll.layoutSubtreeIfNeeded()
        let selection = NSRange(location: 2, length: 3)
        editor.setSelectedRange(selection)
        let anchor = (editor.string as NSString).range(of: "Sample 140 ").location
        scroll.restoreTop(at: anchor, offset: 3)
        let before = try #require(scroll.location())
        try #require(before.firstCharacter == anchor && before.visibleSelection == nil)

        selected = other
        #expect(!host.performHistory(.undo, tabID: note))
        host.display(MarkdownEditor(id: other, path: otherPath, text: "Other", sourceMode: false,
                                    focus: nil, textChanged: { _ in }, follow: { _ in }, connection: connection))
        connection.present(try NoteDocument(path: otherPath, bytes: Data("Other".utf8)), in: other)
        host.setFrameSize(NSSize(width: 380, height: 310))
        selected = note
        #expect(connection.parsedDocument(for: note, path: path, text: draft)?.markdown == updated)
        #expect(connection.parsedDocument(for: note, path: otherPath, text: draft) == nil)
        #expect(connection.parsedDocument(for: note, path: path, text: original) == nil)
        displayNote()
        // The host has no window. The reading location cannot depend on becoming first responder.
        let after = try #require(scroll.location())
        #expect(host.subviews.count == 1 && host.subviews.first === scroll)
        #expect(after.size.width < before.size.width && after.origin.y > before.origin.y)
        #expect(after.firstCharacter == anchor && abs(after.lineOffset - before.lineOffset) < 1)
        #expect(editor.selectedRange() == selection && !editor.isSelectionVisible)
        #expect(host.performHistory(.undo, tabID: note))
        #expect(draft == original)
    }

    @Test(arguments: [false, true])
    func reopeningRestoresAnInactiveTabsParagraphAcrossReflowAndAnotherQuit(_ raw: Bool) throws {
        _ = NSApplication.shared
        let text = "---\ntitle: Notes\n---\n" + (1...180).map {
            "Sample \($0) [reading](Records/Bank.md) on the north bank of the river before sunrise. 🌊\n"
        }.joined()
        let tab = UUID()
        let writing = WritingWindows()
        writing.sourceMode(tab).wrappedValue = raw
        func display(_ host: MarkdownEditorHost, _ windows: WritingWindows) {
            host.display(MarkdownEditor(id: tab, path: path, text: text,
                                        sourceMode: windows.sourceMode(tab).wrappedValue, focus: nil,
                                        textChanged: { _ in Issue.record("Restoring a position edited the draft") },
                                        follow: { _ in }, connection: windows.main))
        }
        let old = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 750, height: 310))
        display(old, writing)
        let scroll = try #require(old.subviews.first as? MarkdownScrollView)
        let view = try #require(scroll.documentView as? MarkdownTextView)
        scroll.layoutSubtreeIfNeeded()
        let caret = (view.string as NSString).range(of: "Sample 3 ")
        view.setSelectedRange(caret)
        let top = (view.string as NSString).range(of: "Sample 140 ").location
        scroll.restoreTop(at: top, offset: 3)
        try #require(scroll.location()?.firstCharacter == top && !view.isSelectionVisible)
        old.releaseEditor()
        let position = try #require(writing.readingPosition(for: tab))
        #expect(position.firstCharacter == (text as NSString).range(of: "Sample 140 ").location)
        let encoded = try JSONEncoder().encode(position)
        let reopened = WritingWindows()
        let other = UUID()
        reopened.restorePositions([tab: try JSONDecoder().decode(EditorReadingPosition.self, from: encoded), other: position])
        reopened.keep([tab])
        #expect(reopened.readingPosition(for: other) == nil)
        #expect(reopened.readingPosition(for: tab) == position)

        let next = WritingWindows()
        next.restorePositions([tab: try #require(reopened.readingPosition(for: tab))])
        #expect(next.sourceMode(tab).wrappedValue == raw)
        let host = MarkdownEditorHost(frame: .zero)
        defer { host.releaseEditor() }
        display(host, next)
        #expect(next.readingPosition(for: tab) == position)
        host.setFrameSize(NSSize(width: 380, height: 310))
        let resumed = try #require(host.subviews.first as? MarkdownScrollView)
        resumed.layoutSubtreeIfNeeded()
        let after = try #require(resumed.location())
        let editor = try #require(resumed.documentView as? MarkdownTextView)
        #expect(after.firstCharacter == top && abs(after.lineOffset - 3) < 1)
        #expect(editor.selectedRange() == NSRange(location: caret.location, length: 0))
        #expect(!editor.isSelectionVisible && !editor.editHistory.canUndo)
    }

    @Test func reopeningRejectsChangedBytesAndUnsafeOffsets() throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        let text = "🌊 🌊"
        editor.sync(path: path, text: text, sourceMode: false)
        let digest = SourceObservation(path: path, bytes: Data(text.utf8)).sha256
        let corrupt = EditorReadingPosition(sha256: digest, sourceMode: false, firstCharacter: .max,
                                            lineOffset: .infinity, caret: 1)
        let location = try #require(editor.resume(corrupt))
        #expect(location.firstCharacter == nil && location.lineOffset == 0)
        #expect(editor.textView.selectedRange() == NSRange(location: 0, length: 0))
        let valid = EditorReadingPosition(sha256: digest, sourceMode: false, firstCharacter: 3,
                                          lineOffset: 3, caret: 2)
        editor.sync(path: path, text: "🌊 🌻", sourceMode: false)
        #expect(editor.resume(valid) == nil)
        #expect(editor.textView.selectedRange() == NSRange(location: 0, length: 0))
    }

    @Test(arguments: [false, true])
    func switchingViewsKeepsTheParagraphWhenReadingAwayFromTheCaret(_ raw: Bool) throws {
        _ = NSApplication.shared
        let text = "---\ntitle: Notes\n---\n" + (1...240).map { line in
            "Sample \(line) [reading](Records/Sampling%20points%20on%20the%20north%20bank.md#\(line)) at noon.\n"
        }.joined()
        let item = MarkdownTabEditor()
        let scroll = item.scrollView
        let editor = item.textView
        scroll.setFrameSize(NSSize(width: 460, height: 310))
        scroll.layoutSubtreeIfNeeded()
        item.sync(path: path, text: text, sourceMode: raw)
        let layout = try #require(editor.layoutManager)
        let container = try #require(editor.textContainer)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        func topOfSample() throws -> CGFloat {
            scroll.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            let at = (editor.string as NSString).range(of: "Sample 175 ").location
            try #require(at != NSNotFound)
            let glyph = layout.glyphIndexForCharacter(at: at)
            return editor.textContainerOrigin.y + layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        }
        let y = try topOfSample() + 3
        scroll.scrollDocument(to: NSPoint(x: 0, y: y))
        try #require(abs(scroll.contentView.bounds.minY - y) < 1)
        try #require(!editor.isSelectionVisible)
        for mode in [!raw, raw] {
            item.sync(path: path, text: text, sourceMode: mode)
            let expected = try topOfSample() + 3
            #expect(abs(scroll.contentView.bounds.minY - expected) < 1)
            #expect(!editor.isSelectionVisible)
        }
    }

    @Test(arguments: [false, true])
    func pastingAPassageAndSwitchingModesImmediatelyPreservesEveryByte(_ raw: Bool) async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let front = "---\r\nid: 71\r\ntags: [river]\r\n---\r\n# Observations\r\n"
        let tail = "\r\nKeep [[Archive#^bank-4|the record]] and [p. 2](Field%20notes.pdf#page=2).\r\n"
        let original = front + "insert observations" + tail
        let longLine = String(repeating: "Low water at dawn. Café e\u{301} 🌊. ", count: 1_200)
        let rows = String(repeating: "- [ ] Read [the notes](Trip%20notes.md#stop) before [[Archive#North|leaving]].\r\n", count: 512)
        let pasted = longLine + "\r\n\r\n" + rows
        let expected = front + pasted + tail
        try #require(board.setString(pasted, forType: .string))
        let tab = UUID()
        let connection = MarkdownEditorConnection()
        let host = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 540, height: 380))
        defer { host.releaseEditor() }
        var draft = original
        func display(_ mode: Bool) {
            host.display(MarkdownEditor(id: tab, path: path, text: draft, sourceMode: mode,
                                        focus: nil, textChanged: { draft = $0 }, follow: { _ in },
                                        connection: connection))
        }
        display(raw)
        let view = try #require((host.subviews.first as? NSScrollView)?.documentView as? MarkdownTextView)
        let selected = (view.string as NSString).range(of: "insert observations")
        view.setSelectedRange(selected)
        try #require(view.readSelection(from: board, type: .string))
        try #require(draft.utf8.elementsEqual(expected.utf8))
        display(!raw)
        try #require(host.performHistory(.undo, tabID: tab))
        #expect(draft.utf8.elementsEqual(original.utf8))
        #expect((view.string as NSString).substring(with: view.selectedRange()) == "insert observations")
        try #require(host.performHistory(.redo, tabID: tab))
        display(raw)
        try await waitForParse(connection, bytes: expected)
        #expect(draft.utf8.elementsEqual(expected.utf8))
        let fresh = MarkdownProjection(expected, at: path, sourceMode: raw)
        #expect(view.string.utf8.elementsEqual(fresh.visible.utf8))
        #expect(view.links.count == 1_026)
        #expect(view.selectedRange() == fresh.visibleSelection(
            for: NSRange(location: (front + pasted).utf16.count, length: 0)))
    }

    /// Drive real NSTextStorage changes before the previous projection has
    /// settled. Compare the incremental result with a freshly opened editor.
    @Test(arguments: [false, true])
    func overlappingEditsAndCancellationMatchAFreshEditor(_ raw: Bool) async throws {
        _ = NSApplication.shared
        let header = "---\r\ntitle: Morning\r\n---\r\n"
        let lines = String(repeating: "Check [the archive](Archive.md#day) for 🌊 readings.\r\n", count: 780)
        let text = header + "# Tide\r\nTwo **words**\r\n- [ ] First task\r\n" + lines
            + "Tail [[Journal#Tide|landing]]\r\nLast observation\r\n"
        let tab = UUID()
        let connection = MarkdownEditorConnection()
        let host = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 680, height: 600))
        var draft = text
        func display(_ mode: Bool) {
            host.display(MarkdownEditor(id: tab, path: path, text: draft,
                                        sourceMode: mode, focus: nil, textChanged: { draft = $0 },
                                        follow: { _ in }, connection: connection))
        }
        display(raw)
        let scroll = try #require(host.subviews.first as? NSScrollView)
        let editor = try #require(scroll.documentView as? MarkdownTextView)
        func replace(_ phrase: String, _ replacement: String) throws {
            let region = (editor.string as NSString).range(of: phrase, options: .literal)
            try #require(region.location != NSNotFound)
            editor.insertText(replacement, replacementRange: region)
            #expect(draft.contains(replacement))
        }
        try replace("Two", "More")
        try replace("Last observation", "==Shore==")
        try replace("[ ]", "[x]")
        try replace("**words**", "*notes*")
        try replace("# Tide", "## High tide")
        let typed = draft
        try await waitForParse(connection, bytes: draft)
        try compare(editor, bytes: draft, raw: raw)
        try replace("More", "```\r\nMore")
        try await waitForParse(connection, bytes: draft)
        try compare(editor, bytes: draft, raw: raw)
        #expect(host.performHistory(.undo, tabID: tab))
        #expect(draft.utf8.elementsEqual(typed.utf8))
        try replace("More", "First")
        await Task.yield()
        try replace("First *notes*", "First [visit](North.md)")
        display(!raw)
        #expect(host.performHistory(.undo, tabID: tab))
        #expect(host.performHistory(.redo, tabID: tab))
        try await waitForParse(connection, bytes: draft)
        try compare(editor, bytes: draft, raw: !raw)
        host.releaseEditor()
    }

    private func waitForParse(_ connection: MarkdownEditorConnection, bytes: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while connection.parsed?.document.markdown.utf8.elementsEqual(bytes.utf8) != true,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(connection.parsed?.document.markdown.utf8.elementsEqual(bytes.utf8) == true)
    }

    private func compare(_ editor: MarkdownTextView, bytes: String, raw: Bool) throws {
        let fresh = MarkdownProjection(bytes, at: path, sourceMode: raw)
        try #require(editor.string.utf8.elementsEqual(fresh.visible.utf8))
        #expect(editor.links.map(\.visibleRange) == fresh.links.map(\.visibleRange))
        let other = MarkdownTextView()
        other.string = fresh.visible
        other.styleMarkdown(fresh, sourceMode: raw)
        let left = editor.markdownStorage, right = other.markdownStorage
        // Compare semantic styling and links independently of AppKit's
        // temporary system attributes, such as spelling and dictation.
        for key in [NSAttributedString.Key.font, .foregroundColor, .backgroundColor, .link,
                    .strikethroughStyle, .paragraphStyle, MarkdownTextView.taskBox] {
            var offset = 0
            while offset < left.length {
                var a = NSRange(), b = NSRange()
                let x = left.attribute(key, at: offset, effectiveRange: &a) as? NSObject
                let y = right.attribute(key, at: offset, effectiveRange: &b) as? NSObject
                try #require(x == y, "Attribute \(key.rawValue) at \(offset)")
                offset = min(NSMaxRange(a), NSMaxRange(b))
            }
        }
    }
}
