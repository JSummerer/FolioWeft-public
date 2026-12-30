import AppKit
@testable import FolioWeft
import FolioWeftCore
import Testing

@MainActor
struct MarkdownEditorTests {
    @Test func aPreparedDocumentMustMatchTheDraftBytesAndTheDirectory() throws {
        _ = NSApplication.shared
        let host = MarkdownEditorHost()
        let id = UUID()
        let path = VaultPath("Notes/One.md")!
        let text = "[E\u{301}lan](Two.md)"
        for (folder, supplied) in [("Other", text), ("Notes", "[Élan](Two.md)"), ("Notes", text)] {
            let prepared = try NoteDocument(path: VaultPath("\(folder)/One.md")!, bytes: Data(supplied.utf8))
            let connection = MarkdownEditorConnection()
            host.display(MarkdownEditor(
                id: id, path: path, text: text, sourceMode: false, focus: nil,
                textChanged: { _ in }, follow: { _ in }, connection: connection, openedDocument: prepared
            ))
            let scroll = try #require(host.subviews.first as? NSScrollView)
            let editor = try #require(scroll.documentView as? MarkdownTextView)
            #expect(editor.string.utf8.elementsEqual("E\u{301}lan".utf8))
            let first = try #require(editor.links.first)
            #expect(editor.resolve(first)?.target == VaultPath("Notes/Two.md"))
            host.releaseEditor()
        }
    }

    @Test func aLateInspectorRefreshCannotEraseLinkUndoOrRedo() throws {
        _ = NSApplication.shared
        let host = MarkdownEditorHost()
        let tab = UUID()
        let saved = "Question\n"
        let linked = saved + "\n[Evidence](Paper.md)\n"
        var current = saved
        func display(_ text: String, active: Bool = true) {
            host.display(MarkdownEditor(
                id: tab, path: VaultPath("Idea.md")!, text: text,
                sourceMode: true, focus: nil, textChanged: { current = $0 }, follow: { _ in },
                isActive: active,
                isCurrent: { current.utf8.elementsEqual($0.utf8) }
            ))
        }
        display(saved)
        let scroll = try #require(host.subviews.first as? NSScrollView)
        let editor = try #require(scroll.documentView as? NSTextView)
        host.updateDraft(tabID: tab, before: saved, after: linked, group: UUID(), name: "Add Link")
        current = linked
        display(saved) // SwiftUI refresh queued before Connections closed
        #expect(editor.string == linked)
        display(saved, active: false)
        #expect(editor.string == linked)
        display(linked)
        #expect(host.performHistory(.undo, tabID: tab))
        #expect(current == saved)
        display(linked)
        display(saved)
        #expect(host.performHistory(.redo, tabID: tab))
        #expect(current == linked)

        current = "External revision\n"
        editor.insertText("Stale", replacementRange: NSRange(location: 0, length: 0))
        #expect(current == "External revision\n")
        #expect(editor.string == linked)
        display(current)
        #expect(editor.string == current)
        #expect(!editor.validateMenuItem(NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "")))
    }

    @Test func pruningOneTabBeforeTheOtherWindowUpdatesLeavesOnlyTheNewEditor() throws {
        _ = NSApplication.shared
        let windows = WritingWindows()
        let reader = MarkdownEditorHost()
        let quick = MarkdownEditorHost()
        let first = UUID(), second = UUID(), floating = UUID()
        var bodies = [first: "First", second: "Second", floating: "Third"]
        func display(_ id: UUID, in host: MarkdownEditorHost) {
            host.display(MarkdownEditor(
                id: id, path: VaultPath(id.uuidString + ".md")!, text: bodies[id]!, sourceMode: false,
                focus: nil, textChanged: { bodies[id] = $0 }, follow: { _ in },
                connection: host === quick ? windows.quick : windows.main
            ))
        }
        display(first, in: reader)
        display(floating, in: quick)
        let old = try #require((reader.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        windows.keep([second, floating])
        display(floating, in: quick)
        display(second, in: reader)
        #expect(reader.subviews.count == 1)
        #expect(quick.subviews.count == 1)
        let current = try #require((reader.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        #expect(current !== old)
        old.insertText("Late", replacementRange: NSRange(location: 0, length: 0))
        #expect(bodies[first] == "First")
        current.insertText("Live ", replacementRange: NSRange(location: 0, length: 0))
        #expect(bodies[second] == "Live Second")
        display(floating, in: quick)
        #expect(reader.performHistory(.undo, tabID: second))
        #expect(bodies[second] == "Second")
        #expect(bodies[floating] == "Third")
    }

    @Test func nativeTypingAndUndoWorkAcrossEditorModes() throws {
        let header = "---\ntags: [reading]\n---\n"
        let body = "\n[Reading, p. 2](Paper.pdf#page=2)\n"
        let note = try OpenNote(header + body)

        note.editor.insertText("New ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(note.source == header + "New " + body)
        #expect(note.editor.string == "New \nReading, p. 2\n")

        note.display(sourceMode: true)
        #expect(note.editor.string == note.source)
        #expect(note.editor.tryToPerform(NSSelectorFromString("undo:"), with: nil))
        #expect(note.source == header + body)
        let undo = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "")
        #expect(!note.editor.validateMenuItem(undo))
        #expect(note.editor.string == note.source)

        note.display(sourceMode: false)
        #expect(note.editor.tryToPerform(NSSelectorFromString("redo:"), with: nil))
        #expect(note.source == header + "New " + body)
        #expect(note.editor.string == "New \nReading, p. 2\n")

        #expect(note.editor.tryToPerform(NSSelectorFromString("undo:"), with: nil))
        #expect(note.source == header + body)
    }

    @Test(arguments: [false, true])
    func plainReturnPreservesTheLocalLineEnding(_ raw: Bool) throws {
        let header = "---\r\nkey: keep\r\n---\r\n"
        let note = try OpenNote(header + "Café 🌊\r\nFrom [here](River.md) to there.")
        note.display(sourceMode: raw)
        let range = (note.editor.string as NSString).range(of: "to there.")
        note.editor.setSelectedRange(NSRange(location: range.location, length: 0))
        note.editor.insertNewline(nil)
        let expected = header + "Café 🌊\r\nFrom [here](River.md) \r\nto there."
        #expect(note.source.utf8.elementsEqual(expected.utf8))
        #expect(note.performHistory(.undo))
        #expect(note.source.utf8.elementsEqual((header + "Café 🌊\r\nFrom [here](River.md) to there.").utf8))
        #expect(note.performHistory(.redo))
        #expect(note.source.utf8.elementsEqual(expected.utf8))
    }

    @Test func returnUsesTheVisibleParagraphOrTheHiddenHeaderAndOnlyChecksRealCandidates() throws {
        let header = "---\r\nkey: keep\r\n---\r\n"
        let note = try OpenNote(header + "One")
        note.editor.setSelectedRange(NSRange(location: 3, length: 0))
        note.editor.insertNewline(nil)
        #expect(note.source.utf8.elementsEqual((header + "One\r\n").utf8))
        let mixed = try OpenNote("First\nSecond\r\nLast")
        mixed.editor.setSelectedRange(NSRange(location: 7, length: 2))
        mixed.editor.insertNewline(nil)
        #expect(mixed.source == "First\nS\r\nond\r\nLast")
        for (text, offset, expected) in [("First", 5, false), ("1. First", 8, true),
                                         ("**Here**", 6, true), ("==There==", 7, true),
                                         ("> Quote", 7, true), ("  - [ ] Task", 12, true)] {
            let next = try OpenNote(text)
            let editor = try #require(next.editor as? MarkdownTextView)
            var checked = false
            editor.continueList = { checked = true; return true }
            editor.setSelectedRange(NSRange(location: offset, length: 0))
            editor.insertNewline(nil)
            #expect(checked == expected)
        }
    }

    @Test func markedTextOwnsItsSelectionUntilCommitted() throws {
        let note = try OpenNote("- draft")
        let view = try #require(note.editor as? MarkdownTextView)
        view.setSelectedRange(NSRange(location: 2, length: 0))
        let unspecified = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: unspecified)
        #expect(view.isComposing)
        #expect(view.hasMarkedText())
        #expect(view.formattingStatus?()[.bold].enabled == false)
        #expect(!note.performHistory(.undo))
        view.setMarkedText("日本", selectedRange: NSRange(location: 0, length: 2), replacementRange: unspecified)
        #expect(view.string == "- 日本draft")
        #expect(view.selectedRange() == NSRange(location: 2, length: 2))
        #expect(!note.performHistory(.redo))
        view.insertText("日本語", replacementRange: unspecified)
        #expect(!view.isComposing)
        #expect(note.source == "- 日本語draft")
        #expect(view.formattingStatus?()[.bold].enabled == true)
        #expect(note.performHistory(.undo))
        #expect(note.source == "- draft")
    }

    @Test func livePreviewDrawsEmphasisAndLeavesCodeLiteral() throws {
        let source = "***both*** and ~~past~~ and `**code**`\n    **literal**\n```\n**example**\n```\n"
        let note = try OpenNote(source)
        let storage = try #require(note.editor.textStorage)
        func attribute(_ name: NSAttributedString.Key, _ substring: String) -> Any? {
            let at = (storage.string as NSString).range(of: substring).location
            return storage.attribute(name, at: at, effectiveRange: nil)
        }
        let font = try #require(attribute(.font, "both") as? NSFont)
        let traits = NSFontManager.shared.traits(of: font)
        #expect(traits.contains(.boldFontMask))
        #expect(traits.contains(.italicFontMask))
        #expect(attribute(.strikethroughStyle, "past") as? Int == NSUnderlineStyle.single.rawValue)
        for word in ["code", "literal", "example"] {
            let codeFont = try #require(attribute(.font, word) as? NSFont)
            #expect(codeFont.isFixedPitch)
            #expect(!NSFontManager.shared.traits(of: codeFont).contains(.boldFontMask))
        }
        note.display(sourceMode: true)
        #expect(attribute(.strikethroughStyle, "past") == nil)
        let rawFont = try #require(attribute(.font, "both") as? NSFont)
        #expect(rawFont.isFixedPitch)
        #expect(note.source == source)
    }

    @Test func disjointSelectionsCannotTriggerASingleFormattingChange() throws {
        let note = try OpenNote("one two three")
        let view = try #require(note.editor as? MarkdownTextView)
        view.selectedRanges = [NSValue(range: NSRange(location: 0, length: 3)),
                               NSValue(range: NSRange(location: 8, length: 5))]
        #expect(view.selectedRanges.count == 2)
        #expect(view.formattingStatus?()[.bold].enabled == false)
        #expect(view.formattingStatus?()[.link].enabled == false)
        #expect(!view.editHistory.canUndo)
    }

    @Test func switchingModesNeverSelectsExtraLinkMarkupForReplacement() throws {
        let header = "---\nid: quiet\n---\n"
        let link = "[alias](A.md#Section)"
        let original = header + "See " + link + " next"
        let note = try OpenNote(original)
        for word in ["quiet", "Section", "alias"] {
            note.display(sourceMode: true)
            let fragment = (original as NSString).range(of: word)
            note.editor.setSelectedRange(fragment)
            note.display(sourceMode: false)
            #expect(note.editor.selectedRange().length == 0)
            note.display(sourceMode: true)
            #expect(note.editor.selectedRange() == fragment)
        }

        note.display(sourceMode: false)
        let part = (note.editor.string as NSString).range(of: "lia")
        note.editor.setSelectedRange(part)
        note.display(sourceMode: true)
        #expect(note.editor.selectedRange().length == 0)
        note.display(sourceMode: false)
        #expect(note.editor.selectedRange() == part)
        note.display(sourceMode: true)
        note.editor.setSelectedRange((original as NSString).range(of: "Section"))
        note.display(sourceMode: false)
        note.editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(note.source == header + "See " + link + "! next")
        note.display(sourceMode: true)
        #expect(note.editor.selectedRange().length == 0)
        #expect(note.performHistory(.undo))
        #expect(note.source == original)

        note.editor.setSelectedRange((original as NSString).range(of: link))
        note.display(sourceMode: false)
        #expect(note.editor.selectedRange() == (note.editor.string as NSString).range(of: "alias"))
        note.editor.setSelectedRange(NSRange(location: 0, length: 0))
        note.display(sourceMode: true)
        #expect(note.editor.selectedRange() == NSRange(location: header.utf16.count, length: 0))
    }

    @Test func privatePasteboardKeepsURLsAndCopiesTheEntireMarkdownLink() throws {
        let header = "---\r\ntags: [url]\r\n---\r\n"
        let markup = "[proof](Field%20Notes.pdf#page=2)"
        let note = try OpenNote(header + markup + "\r\n")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        note.editor.setSelectedRange(NSRange(location: 0, length: 5))
        #expect(note.editor.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? String == markup)
        #expect(note.editor.writeSelection(to: board, type: .string))
        #expect(board.string(forType: .string) == markup)
        let url = "https://example.org/a_(b)?value=x%20y#Intro"
        board.clearContents()
        #expect(board.setString(url, forType: .string))
        note.editor.setSelectedRange(NSRange(location: note.editor.string.utf16.count, length: 0))
        #expect(note.editor.readSelection(from: board, type: .string))
        #expect(note.source.utf8.elementsEqual((header + markup + "\r\n" + url).utf8))
        let view = try #require(note.editor as? MarkdownTextView)
        view.setSelectedRange((view.string as NSString).range(of: url))
        #expect(view.formattingStatus?()[.link].enabled == true)
        #expect(view.formattingStatus?()[.bold].enabled == false)
        #expect(note.performHistory(.undo))
        #expect(note.source.utf8.elementsEqual((header + markup + "\r\n").utf8))
    }

    @Test(arguments: [false, true])
    func pastingAWebAddressOverProseMakesOneUndoableMarkdownLink(_ raw: Bool) throws {
        let header = "---\r\ntags: [url]\r\n---\r\n"
        let source = header + "Read this article.\r\n"
        let note = try OpenNote(source)
        note.display(sourceMode: raw)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let address = "https://example.org/a_(b)?value=x%20y#Intro"
        #expect(board.setString(address, forType: .string))
        let selected = (note.editor.string as NSString).range(of: "this article")
        note.editor.setSelectedRange(selected)
        #expect(note.editor.readSelection(from: board, type: .string))
        let changed = header + "Read [this article](<\(address)>).\r\n"
        #expect(note.source.utf8.elementsEqual(changed.utf8))
        #expect(note.performHistory(.undo))
        #expect(note.source.utf8.elementsEqual(source.utf8))
        #expect(note.editor.selectedRange() == selected)
        note.display(sourceMode: !raw)
        #expect(note.performHistory(.redo))
        #expect(note.source.utf8.elementsEqual(changed.utf8))
    }

    @Test func copyingAWikiAliasKeepsItsAddressAndDeletingItNeedsIntent() throws {
        let link = "[[Field log#^bank-4|écho]]"
        let note = try OpenNote("See " + link + ".")
        let view = try #require(note.editor as? MarkdownTextView)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(view.string == "See écho.")
        #expect(view.markdownStorage.attribute(.link, at: 4, effectiveRange: nil) as? String == link)
        view.setSelectedRange(NSRange(location: 5, length: 1))
        #expect(view.writeSelection(to: board, type: .string))
        #expect(board.string(forType: .string) == link)
        view.insertText("x", replacementRange: view.selectedRange())
        #expect(note.source == "See " + link + ".")
        #expect(view.selectedRange() == NSRange(location: 4, length: 4))
        view.deleteBackward(nil)
        #expect(note.source == "See .")
        #expect(note.performHistory(.undo))
        #expect(note.source == "See " + link + ".")
        #expect(view.selectedRange() == NSRange(location: 4, length: 4))
    }

    @Test func nativeBackspaceSelectsAnAliasBeforeDeletingItsSource() throws {
        let markdown = "[x](Paper.pdf#page=2)!"
        let note = try OpenNote(markdown)
        note.editor.setSelectedRange(NSRange(location: 1, length: 0))

        note.editor.deleteBackward(nil)
        #expect(note.source == markdown)
        #expect(note.editor.selectedRange() == NSRange(location: 0, length: 1))
        note.editor.deleteBackward(nil)
        #expect(note.source == "!")
    }

    @Test func propertyEditsShareTheTabUndoHistoryWithBodyAndSourceEdits() throws {
        let note = try OpenNote("---\ntitle: Original\n---\nBody\n")
        note.editor.insertText("New ", replacementRange: NSRange(location: NSNotFound, length: 0))
        let bodyEdit = note.source
        note.display(sourceMode: true)
        let titleRange = (note.source as NSString).range(of: "Original")
        note.editor.insertText("Draft", replacementRange: titleRange)
        let sourceEdit = note.source

        note.display(sourceMode: false)
        let group = UUID()
        note.changeProperties(to: "---\ntitle: Re\n---\nNew Body\n", group: group)
        let updated = "---\ntitle: Revised\n---\nNew Body\n"
        note.changeProperties(to: updated, group: group)
        note.display(sourceMode: true)
        #expect(note.editor.string == updated)

        #expect(note.performHistory(.undo))
        #expect(note.source == sourceEdit)
        #expect(note.editor.tryToPerform(NSSelectorFromString("undo:"), with: nil))
        #expect(note.source == bodyEdit)
        #expect(note.editor.tryToPerform(NSSelectorFromString("undo:"), with: nil))
        #expect(note.source == "---\ntitle: Original\n---\nBody\n")

        for expected in [bodyEdit, sourceEdit] {
            #expect(note.editor.tryToPerform(NSSelectorFromString("redo:"), with: nil))
            #expect(note.source == expected)
        }
        #expect(note.performHistory(.redo))
        #expect(note.source == updated)
    }

    @MainActor
    private final class OpenNote {
        private let host = MarkdownEditorHost()
        private let tab = UUID()
        private(set) var source: String
        var editor: NSTextView {
            // Init verifies this host has attached one scroll view with an editor.
            (host.subviews[0] as! NSScrollView).documentView as! NSTextView
        }

        init(_ source: String) throws {
            _ = NSApplication.shared
            self.source = source
            display(sourceMode: false)
            let scroll = try #require(host.subviews.first as? NSScrollView)
            _ = try #require(scroll.documentView as? NSTextView)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
        }

        func display(sourceMode: Bool) {
            host.display(MarkdownEditor(
                id: tab, path: VaultPath("Note.md")!, text: source, sourceMode: sourceMode,
                focus: nil, textChanged: { [weak self] in self?.source = $0 }, follow: { _ in }
            ))
        }

        func changeProperties(to updated: String, group: UUID) {
            host.updateDraft(tabID: tab, before: source, after: updated, group: group, name: "Edit Property")
            source = updated
        }

        func performHistory(_ action: MarkdownHistoryAction) -> Bool {
            host.performHistory(action, tabID: tab)
        }
    }
}
