import AppKit
import Foundation
import Observation
@testable import FolioWeft
import FolioWeftCore
import Testing

@MainActor
struct EditorHardeningTests {
    private let path = VaultPath("Notes/Journal.md")!

    private final class StorageEditCounter: NSObject, NSTextStorageDelegate {
        var attributeEdits = 0
        var characterEdits = 0
        var attributeRanges: [NSRange] = []

        func reset() {
            attributeEdits = 0
            characterEdits = 0
            attributeRanges.removeAll()
        }

        func textStorage(
            _ textStorage: NSTextStorage,
            didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength delta: Int
        ) {
            if editedMask.contains(.editedAttributes) {
                attributeEdits += 1
                attributeRanges.append(editedRange)
            }
            if editedMask.contains(.editedCharacters) { characterEdits += 1 }
        }
    }

    private func lineMetrics(in textView: MarkdownTextView, atCharacter index: Int) throws -> (height: CGFloat, baseline: CGFloat, minY: CGFloat) {
        let layout = try #require(textView.layoutManager)
        let container = try #require(textView.textContainer)
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: index)
        let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = layout.location(forGlyphAt: glyph)
        return (rect.height, location.y, rect.minY)
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test(arguments: [14, 17, 20, 26])
    func typingAnyCharacterKeepsLineHeightAndBaselineLockedAcrossModesAndZoom(_ pointSize: Int) async throws {
        _ = NSApplication.shared
        let typography = EditorTypography.cached(pointSize)
        let expectedBodyHeight = typography.bodyLineHeight + typography.bodyParagraph.lineSpacing
        let expectedCodeHeight = typography.codeLineHeight + typography.codeParagraph.lineSpacing

        for sourceMode in [false, true] {
            let editor = MarkdownTabEditor()
            editor.acceptsEdit = { _ in true }
            editor.scrollView.setFrameSize(NSSize(width: 680, height: 500))
            editor.scrollView.layoutSubtreeIfNeeded()
            editor.sync(path: path, text: "Hello \nNext line", sourceMode: sourceMode, pointSize: pointSize)

            let view = editor.textView
            let expectedHeight = sourceMode ? expectedCodeHeight : expectedBodyHeight
            let expectedBaseline = sourceMode ? typography.codeBaseline : typography.bodyBaseline

            let initial = try lineMetrics(in: view, atCharacter: 0)
            #expect(abs(initial.height - expectedHeight) < 0.001)
            #expect(abs(initial.baseline - expectedBaseline) < 0.001)

            // Type ASCII, umlauts, math symbols, arrows, CJK and emoji one by one and verify
            // BOTH immediately after insertText (before deferred styling) AND after styling settles.
            for chunk in ["a", "g", "Ä", "é", "∀", "↠", "日本語", "🌊", " ", "z"] {
                let newline = (view.string as NSString).range(of: "\n").location
                view.setSelectedRange(NSRange(location: newline, length: 0))
                view.insertText(chunk, replacementRange: NSRange(location: NSNotFound, length: 0))

                let immediate = try lineMetrics(in: view, atCharacter: 0)
                #expect(abs(immediate.height - expectedHeight) < 0.001,
                        "Immediate height drift after \(chunk) in mode=\(sourceMode) size=\(pointSize): \(immediate.height) vs \(expectedHeight)")
                #expect(abs(immediate.baseline - expectedBaseline) < 0.001,
                        "Immediate baseline drift after \(chunk) in mode=\(sourceMode) size=\(pointSize): \(immediate.baseline) vs \(expectedBaseline)")

                let nextLineImmediate = try lineMetrics(in: view, atCharacter: (view.string as NSString).range(of: "Next").location)
                #expect(abs(nextLineImmediate.minY - expectedHeight) < 0.001)

                await flushMainQueue()
                let settled = try lineMetrics(in: view, atCharacter: 0)
                #expect(abs(settled.height - expectedHeight) < 0.001)
                #expect(abs(settled.baseline - expectedBaseline) < 0.001)
            }
        }
    }

    @Test func typingInStyledMarkdownContextsHasZeroImmediateFontOrHeightBounce() async throws {
        _ = NSApplication.shared
        let source = """
        # Main Title
        > Quoted thought
        - [ ] First task
        ```
        let x = 1
        ```
        `inline`
        **bold** and [link](Target.md) end
        """
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        editor.scrollView.setFrameSize(NSSize(width: 680, height: 600))
        editor.scrollView.layoutSubtreeIfNeeded()
        editor.sync(path: path, text: source, sourceMode: false, pointSize: 17)
        let view = editor.textView
        let typography = view.typography

        // 1. Inside H1 heading: typed character immediately gets H1 font and paragraph style.
        let titleEnd = (view.string as NSString).range(of: "Title").upperBound
        view.setSelectedRange(NSRange(location: titleEnd, length: 0))
        let hBefore = try lineMetrics(in: view, atCharacter: 2)
        view.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        let insertedHeadingFont = view.markdownStorage.attribute(.font, at: titleEnd, effectiveRange: nil) as? NSFont
        #expect(insertedHeadingFont == typography.headingFont(1))
        let hImmediate = try lineMetrics(in: view, atCharacter: 2)
        #expect(abs(hImmediate.height - hBefore.height) < 0.001)
        await flushMainQueue()

        // 2. Inside fenced code block: typed character immediately gets codeFont and codeParagraph (no +3pt bounce).
        let codeEnd = (view.string as NSString).range(of: "let x = 1").upperBound
        let codeLineStart = (view.string as NSString).range(of: "let x = 1").location
        let codeBefore = try lineMetrics(in: view, atCharacter: codeLineStart)
        view.setSelectedRange(NSRange(location: codeEnd, length: 0))
        view.insertText("0", replacementRange: NSRange(location: NSNotFound, length: 0))
        let codeImmediate = try lineMetrics(in: view, atCharacter: codeLineStart)
        #expect(abs(codeImmediate.height - codeBefore.height) < 0.001)
        #expect(view.markdownStorage.attribute(.font, at: codeEnd, effectiveRange: nil) as? NSFont == typography.codeFont)
        await flushMainQueue()

        // 3. Inside a line containing only inline code: line height matches body rhythm both before and after typing.
        let inlineStart = (view.string as NSString).range(of: "`inline`").location
        let expectedBodyHeight = typography.bodyLineHeight + typography.bodyParagraph.lineSpacing
        let inlineOnly = try lineMetrics(in: view, atCharacter: inlineStart)
        #expect(abs(inlineOnly.height - expectedBodyHeight) < 0.001)
        #expect(abs(inlineOnly.baseline - typography.bodyBaseline) < 0.001)

        // 4. Inside bold: typed character immediately gets boldFont; after closing ** it gets bodyFont.
        let boldInside = (view.string as NSString).range(of: "bold").upperBound
        view.setSelectedRange(NSRange(location: boldInside, length: 0))
        view.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.markdownStorage.attribute(.font, at: boldInside, effectiveRange: nil) as? NSFont == typography.boldFont)
        await flushMainQueue()

        let afterBold = (view.string as NSString).range(of: "**bolds**").upperBound
        view.setSelectedRange(NSRange(location: afterBold, length: 0))
        #expect(view.typingAttributes[.font] as? NSFont == typography.bodyFont)

        // 5. After a rendered link: typing never leaks .link, underline or accent color.
        let afterLink = (view.string as NSString).range(of: "link").upperBound
        view.setSelectedRange(NSRange(location: afterLink, length: 0))
        #expect(view.typingAttributes[.link] == nil)
        #expect(view.typingAttributes[.underlineStyle] == nil)
        #expect(view.typingAttributes[.foregroundColor] as? NSColor == WorkspaceTheme.textNS)

        // 6. Pressing Return at the end of a heading mid-document resets the new empty line immediately.
        let headingLineEnd = (view.string as NSString).range(of: "Titles").upperBound
        view.setSelectedRange(NSRange(location: headingLineEnd, length: 0))
        view.insertNewline(nil)
        let newEmptyLine = try lineMetrics(in: view, atCharacter: headingLineEnd + 1)
        #expect(abs(newEmptyLine.height - expectedBodyHeight) < 0.001)
        #expect(view.typingAttributes[.font] as? NSFont == typography.bodyFont)
        #expect(view.typingAttributes[.paragraphStyle] as? NSParagraphStyle == typography.bodyParagraph)
        await flushMainQueue()
        let settledEmptyLine = try lineMetrics(in: view, atCharacter: headingLineEnd + 1)
        #expect(abs(settledEmptyLine.height - expectedBodyHeight) < 0.001)
    }

    @Test func ordinaryTypingProducesZeroRedundantAttributeEditsOnRestyle() async throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        editor.sync(path: path, text: "First paragraph with plain words.\nSecond paragraph.\n", sourceMode: false)
        let view = editor.textView
        let counter = StorageEditCounter()
        view.markdownStorage.delegate = counter

        let at = (view.string as NSString).range(of: "words").upperBound
        view.setSelectedRange(NSRange(location: at, length: 0))
        view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        counter.attributeEdits = 0
        counter.characterEdits = 0

        await flushMainQueue()
        // Typing plain text already carries exact bodyAttributes; deferred restyle
        // must not wipe or mutate NSTextStorage attributes at all.
        #expect(counter.attributeEdits == 0)
        #expect(counter.characterEdits == 0)

        // Same guarantee in Source mode.
        editor.sync(path: path, text: editor.source!, sourceMode: true)
        let rawAt = (view.string as NSString).range(of: "wordsx").upperBound
        view.setSelectedRange(NSRange(location: rawAt, length: 0))
        view.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        counter.attributeEdits = 0
        counter.characterEdits = 0
        await flushMainQueue()
        #expect(counter.attributeEdits == 0)
        #expect(counter.characterEdits == 0)
    }

    @Test func bodyTypingDoesNotInvalidateSessionOrChromeObserversAfterFirstEdit() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
        let manager = FileManager.default
        let vault = manager.temporaryDirectory.appendingPathComponent("EditorHardening-\(UUID().uuidString)")
        try manager.copyItem(at: fixture, to: vault)
        defer { try? manager.removeItem(at: vault) }
        try Data().write(to: vault.appendingPathComponent(".folioweft/disposable"))

        let historyDirectory = manager.temporaryDirectory.appendingPathComponent("EditorHardeningHistory-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: historyDirectory) }
        let session = try await VaultSession.open(root: vault, model: nil, historyDirectory: historyDirectory)
        defer { session.stopRefreshing() }
        let activePath = try #require(session.activeTabPath)
        let tabID = try #require(session.tabID(for: activePath))
        let original = session.editorText

        final class Flag: @unchecked Sendable { var fired = false }

        // First edit flips clean -> dirty and notifies observers.
        let dirtyInvalidated = Flag()
        withObservationTracking {
            _ = session.isDirty(activePath)
            _ = session.tabID(for: activePath)
        } onChange: {
            dirtyInvalidated.fired = true
        }
        session.edit(original + "a", at: activePath, tab: tabID)
        #expect(dirtyInvalidated.fired)
        #expect(session.isDirty(activePath))

        // Subsequent live edits must NOT invalidate session tab/dirty/text observers.
        let subsequentInvalidated = Flag()
        withObservationTracking {
            _ = session.isDirty(activePath)
            _ = session.tabID(for: activePath)
            _ = session.editorText
        } onChange: {
            subsequentInvalidated.fired = true
        }
        session.edit(original + "ab", at: activePath, tab: tabID)
        session.edit(original + "abc", at: activePath, tab: tabID)
        #expect(!subsequentInvalidated.fired)
        #expect(session.editorText == original + "abc")

        // An external programmatic edit (e.g. property edit or Add Link) MUST still notify.
        let externalInvalidated = Flag()
        withObservationTracking {
            _ = session.editorText
        } onChange: {
            externalInvalidated.fired = true
        }
        session.editorText = original + "abcd"
        #expect(externalInvalidated.fired)

        // Undoing back to the saved bytes flips dirty -> clean and notifies observers.
        let cleanInvalidated = Flag()
        withObservationTracking {
            _ = session.isDirty(activePath)
        } onChange: {
            cleanInvalidated.fired = true
        }
        session.edit(original, at: activePath, tab: tabID)
        #expect(cleanInvalidated.fired)
        #expect(!session.isDirty(activePath))

        // MarkdownEditorConnection chrome observation stays silent across ordinary body edits,
        // and fires when front matter or PDF citations change.
        let connection = MarkdownEditorConnection()
        let doc1 = try NoteDocument(path: activePath, bytes: Data("---\ntags: [a]\n---\nHello\n".utf8))
        let doc2 = try NoteDocument(path: activePath, bytes: Data("---\ntags: [a]\n---\nHello world\n".utf8))
        let doc3 = try NoteDocument(path: activePath, bytes: Data("---\ntags: [a, b]\n---\nHello world\n".utf8))
        connection.present(doc1, in: tabID)

        let bodyChromeChanged = Flag()
        withObservationTracking {
            _ = connection.parsedDocument(for: tabID, path: activePath, text: doc1.markdown)
        } onChange: {
            bodyChromeChanged.fired = true
        }
        connection.present(doc2, in: tabID)
        #expect(!bodyChromeChanged.fired)
        #expect(connection.parsed?.document.markdown == doc2.markdown)

        let frontMatterChromeChanged = Flag()
        withObservationTracking {
            _ = connection.parsedDocument(for: tabID, path: activePath, text: doc2.markdown)
        } onChange: {
            frontMatterChromeChanged.fired = true
        }
        connection.present(doc3, in: tabID)
        #expect(frontMatterChromeChanged.fired)

        // When the workspace renders while a deferred parse is still behind editorText,
        // presenting the caught-up document notifies once so breadcrumb actions re-enable.
        let doc4 = try NoteDocument(path: activePath, bytes: Data("---\ntags: [a, b]\n---\nHello world!\n".utf8))
        let staleCatchUp = Flag()
        withObservationTracking {
            let fetched = connection.parsedDocument(for: tabID, path: activePath, text: doc4.markdown)
            #expect(fetched?.markdown == doc3.markdown)
        } onChange: {
            staleCatchUp.fired = true
        }
        connection.present(doc4, in: tabID)
        #expect(staleCatchUp.fired)

        // Turning a passage's standalone primary citation into inline prose updates DocumentChrome.
        let passagePath = VaultPath("Inbox/Capture.md")!
        let passageBefore = try NoteDocument(
            path: passagePath,
            bytes: Data("---\nid: 11111111-1111-1111-1111-111111111111\ncaptured_at: 2026-12-18T12:00:00Z\n---\nWhy\n\n> Quote\n\n[Book, p. 2](../Sources/Book.pdf#page=2)\n".utf8)
        )
        let passageAfter = try NoteDocument(
            path: passagePath,
            bytes: Data("---\nid: 11111111-1111-1111-1111-111111111111\ncaptured_at: 2026-12-18T12:00:00Z\n---\nWhy\n\n> Quote\n\n[Book, p. 2](../Sources/Book.pdf#page=2) note\n".utf8)
        )
        connection.present(passageBefore, in: tabID)
        let citationChromeChanged = Flag()
        withObservationTracking {
            _ = connection.parsedDocument(for: tabID, path: passagePath, text: passageBefore.markdown)
        } onChange: {
            citationChromeChanged.fired = true
        }
        connection.present(passageAfter, in: tabID)
        #expect(citationChromeChanged.fired)
    }

    @Test func completingALinkOrTypingAfterEmojiKeepsMinimalEditsAndCleanTypingFont() async throws {
        _ = NSApplication.shared
        let source = "First line with Cafe\u{301} 🌊.\nSecond line: [note](Target.md\nThird line."
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        editor.sync(path: path, text: source, sourceMode: false, pointSize: 17)
        let view = editor.textView

        // Caret right after emoji must keep canonical bodyFont, never AppleColorEmojiUI.
        let afterEmoji = (view.string as NSString).range(of: "🌊").upperBound
        view.setSelectedRange(NSRange(location: afterEmoji, length: 0))
        #expect(view.typingAttributes[.font] as? NSFont == view.typography.bodyFont)

        // Closing the link triggers minimal visible replacement ("[note](Target.md)" -> "note")
        // without touching the surrounding lines or splitting Unicode sequences.
        let counter = StorageEditCounter()
        view.markdownStorage.delegate = counter
        let beforeNewline = (view.string as NSString).range(of: "Target.md").upperBound
        view.setSelectedRange(NSRange(location: beforeNewline, length: 0))
        view.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
        await flushMainQueue()

        #expect(view.string == "First line with Cafe\u{301} 🌊.\nSecond line: note\nThird line.")
        #expect(view.links.count == 1)
        #expect(view.markdownStorage.attribute(.link, at: (view.string as NSString).range(of: "note").location, effectiveRange: nil) as? String == "[note](Target.md)")
        #expect(counter.characterEdits == 2) // 1 for typing ")", 1 for minimal link alias replacement

        // Non-typing reload changing a hidden destination alongside another visible edit updates .link.
        let reloaded = "First line with Cafe\u{301} 🌊.\nSecond line: [note](Moved.md)\nThird line edited."
        editor.sync(path: path, text: reloaded, sourceMode: false, pointSize: 17)
        let noteAt = (view.string as NSString).range(of: "note").location
        #expect(view.markdownStorage.attribute(.link, at: noteAt, effectiveRange: nil) as? String == "[note](Moved.md)")

        // Bare opening fence at EOF keeps code typing attributes; indented code at EOF exits to body.
        editor.sync(path: path, text: "```\n", sourceMode: false, pointSize: 17)
        view.setSelectedRange(NSRange(location: view.markdownStorage.length, length: 0))
        #expect(view.typingAttributes[.font] as? NSFont == view.typography.codeFont)
        #expect((view.typingAttributes[.paragraphStyle] as? NSParagraphStyle) === view.typography.codeParagraph)

        editor.sync(path: path, text: "    indented\n", sourceMode: false, pointSize: 17)
        view.setSelectedRange(NSRange(location: view.markdownStorage.length, length: 0))
        #expect(view.typingAttributes[.font] as? NSFont == view.typography.bodyFont)
        #expect((view.typingAttributes[.paragraphStyle] as? NSParagraphStyle) === view.typography.bodyParagraph)
    }

    @Test func largeStructuredDocumentEditsStayLocalizedAndMatchFreshStyling() async throws {
        _ = NSApplication.shared
        let sections = (0..<180).map { i in
            """
            ## Section \(i) — Überblick

            > [!note] Summary \(i)
            > Quoted observation with **bold**, *italic*, ==highlight== and `code_\(i)` referencing [Note \(i)](Notes/Ref\(i).md) and [[Topic \(i)]] → café 🌊.

            - [ ]
            - [ ] Task alpha \(i)
            - [x] Task beta \(i)
            1. Ordered step one for \(i)
            2. Ordered step two for \(i)

            | Metric | Value | Notes |
            | --- | --- | --- |
            | Latency | \(i) ms | Stable |
            | Rows | \(i + 10) | Aligned |

            ```swift
            func sample\(i)(_ n: Int) -> Int { n + \(i) }
            ```

            """
        }
        let document = sections.joined(separator: "\n")
        #expect(document.utf8.count > 65_536)

        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        editor.sync(path: path, text: document, sourceMode: false, pointSize: 17)
        let view = editor.textView
        let counter = StorageEditCounter()
        view.markdownStorage.delegate = counter

        // Pick a section deep in the middle of the document; edits here must never
        // touch attributes in the first or last sections.
        let targetHeader = (view.string as NSString).range(of: "## Section 70")
        let nextHeader = (view.string as NSString).range(of: "## Section 71")
        let untouchedBefore = NSRange(location: 0, length: targetHeader.location)
        let untouchedAfter = NSRange(location: nextHeader.location, length: view.markdownStorage.length - nextHeader.location)

        // 0. Empty task line mid-document ("- [ ]\n") still receives taskBox styling.
        let emptyTaskPos = (view.string as NSString).range(of: "- [ ]\n- [ ] Task alpha 70").location
        #expect(view.markdownStorage.attribute(MarkdownTextView.taskBox, at: emptyTaskPos, effectiveRange: nil) != nil)

        // 1. Toggle a task checkbox in Section 70 via selection + apply().
        let taskPos = (view.string as NSString).range(of: "Task alpha 70").location
        view.setSelectedRange(NSRange(location: taskPos, length: 0))
        let taskSelection = try #require(editor.selection())
        let taskChange = try #require(taskSelection.plan(.toggleTask).change)
        counter.reset()
        #expect(editor.apply(taskChange, to: taskSelection, name: MarkdownCommand.toggleTask.title))
        #expect(editor.source?.contains("- [x] Task alpha 70") == true)
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, untouchedBefore).length == 0 })
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, untouchedAfter).length == 0 })

        // 2. Toggle Bold on a word in Section 70 via command apply().
        let word = (view.string as NSString).range(of: "Ordered step one for 70")
        view.setSelectedRange(NSRange(location: word.location, length: 7))
        let boldSelection = try #require(editor.selection())
        let boldChange = try #require(boldSelection.plan(.bold).change)
        counter.reset()
        #expect(editor.apply(boldChange, to: boldSelection, name: MarkdownCommand.bold.title))
        let updatedNext = (view.string as NSString).range(of: "## Section 71")
        let updatedAfter = NSRange(location: updatedNext.location, length: view.markdownStorage.length - updatedNext.location)
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, untouchedBefore).length == 0 })
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, updatedAfter).length == 0 })

        // 3. Complete a wikilink by typing inside Section 70 and settling the parse.
        let insertAt = (view.string as NSString).range(of: "Task beta 70").upperBound
        view.setSelectedRange(NSRange(location: insertAt, length: 0))
        counter.reset()
        view.insertText(" [[FreshLink]]", replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = editor.selection()
        let finalNext = (view.string as NSString).range(of: "## Section 71")
        let finalAfter = NSRange(location: finalNext.location, length: view.markdownStorage.length - finalNext.location)
        #expect(view.string.contains("Task beta 70 FreshLink"))
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, untouchedBefore).length == 0 })
        #expect(counter.attributeRanges.allSatisfy { NSIntersectionRange($0, finalAfter).length == 0 })

        // 4. Verify exact font & paragraph parity on Section 70 against a freshly styled editor.
        let reference = MarkdownTabEditor()
        reference.sync(path: path, text: try #require(editor.source), sourceMode: false, pointSize: 17)
        let refStorage = reference.textView.markdownStorage
        #expect(view.string == reference.textView.string)
        let checkRange = NSRange(location: targetHeader.location, length: finalNext.location - targetHeader.location)
        var pos = checkRange.location
        while pos < NSMaxRange(checkRange) {
            var r1 = NSRange(), r2 = NSRange()
            let a1 = view.markdownStorage.attributes(at: pos, effectiveRange: &r1)
            let a2 = refStorage.attributes(at: pos, effectiveRange: &r2)
            #expect(a1[.font] as? NSFont == a2[.font] as? NSFont)
            #expect(a1[.paragraphStyle] as? NSParagraphStyle == a2[.paragraphStyle] as? NSParagraphStyle)
            #expect(a1[.link] as? String == a2[.link] as? String)
            pos = min(NSMaxRange(r1), NSMaxRange(r2))
        }
    }
}
