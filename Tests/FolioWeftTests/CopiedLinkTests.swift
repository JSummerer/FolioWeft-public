import AppKit
@testable import FolioWeft
import FolioWeftCore
import Testing

/// A relative link names a different file from another folder.
@MainActor
struct CopiedLinkTests {
    @MainActor private final class Note {
        let host = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 540, height: 380))
        let connection: MarkdownEditorConnection
        let path: VaultPath
        private let tab = UUID()
        private(set) var source: String

        init(_ path: String, _ source: String, _ connection: MarkdownEditorConnection, raw: Bool = false,
             files: [String] = []) throws {
            _ = NSApplication.shared
            self.path = try #require(VaultPath(path))
            self.source = source
            self.connection = connection
            host.display(MarkdownEditor(id: tab, path: self.path, text: source, sourceMode: raw, focus: nil,
                                        textChanged: { [weak self] in self?.source = $0 }, follow: { _ in },
                                        connection: connection, fileExists: { path in
                                            files.contains { $0.caseInsensitiveCompare(path.value) == .orderedSame }
                                        }))
        }

        var view: MarkdownTextView {
            get throws { try #require((host.subviews.first as? NSScrollView)?.documentView as? MarkdownTextView) }
        }

        func undo() -> Bool { host.performHistory(.undo, tabID: tab) }
    }

    private static let files = ["A/Paper.pdf", "A/My Paper.pdf", "A/A.pdf", "A/B.pdf", "A/C.pdf", "Plan.md"]

    /// What Copy in one note and Paste at the end of another leave behind.
    private func carry(_ text: String, selecting: [String]? = nil, from: String, to: String, raw: Bool = false,
                       literally: Bool = false, dragging: Bool = false, start: String = "Start. ", files: [String] = files,
                       meanwhile: (NSPasteboard) throws -> Void = { _ in }) throws -> String {
        let windows = WritingWindows(), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = try Note(from, text, windows.main, raw: raw), target = try Note(to, start, windows.quick, raw: raw, files: files)
        defer { source.host.releaseEditor(); target.host.releaseEditor() }
        let copied = try source.view, view = try target.view
        copied.selectedRanges = selecting?.map { (copied.string as NSString).range(of: $0) as NSValue }
            ?? [NSRange(location: 0, length: copied.string.utf16.count) as NSValue]
        #expect(copied.writeSelection(to: board, types: [.string]))
        if dragging {
            let drag = NSPasteboard.withUniqueName()
            defer { drag.releaseGlobally() }
            copied.setSelectedRange(NSRange(location: 0, length: 1))
            #expect(copied.writeSelection(to: drag, types: [.string]))
        }
        try meanwhile(board)
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        if literally { #expect(view.readLiterally(from: board)) }
        else { #expect(view.readSelection(from: board, type: .string)) }
        let result = target.source
        #expect(target.undo())
        #expect(target.source == start)
        return String(result.dropFirst(start.count))
    }

    @Test(arguments: [false, true])
    func aPastedLinkKeepsItsTarget(_ raw: Bool) throws {
        let citation = "Vgl. [Müller](Paper.pdf#page=2) und [Plan](../Plan.md \"Titel\"). 🌊"
        #expect(try carry(citation, from: "A/Notes.md", to: "B/Notes.md", raw: raw)
            == "Vgl. [Müller](../A/Paper.pdf#page=2) und [Plan](../Plan.md \"Titel\"). 🌊")
        #expect(try carry(citation, from: "A/Notes.md", to: "Top.md", raw: raw)
            == "Vgl. [Müller](A/Paper.pdf#page=2) und [Plan](Plan.md \"Titel\"). 🌊")
        #expect(try carry(citation, from: "A/Notes.md", to: "A/Other.md", raw: raw) == citation)
        #expect(try carry("[a](<My Paper.pdf>)", from: "A/Notes.md", to: "B/C/Notes.md", raw: raw)
            == "[a](<../../A/My%20Paper.pdf>)")
    }

    @Test(arguments: [
        "[here](#Methods)", "[[Plan]] [[A/Plan|plan]]", "<https://example.org> [w](https://example.org/A.pdf)",
        "`[x](Paper.pdf)`", "```\n[x](Paper.pdf)\n```", "[x](/Sources/A.pdf)", "plain", "[x](Paper.pdf",
    ])
    func everythingElseIsPastedAsItWas(_ text: String) throws {
        #expect(try carry(text, from: "A/Notes.md", to: "B/Notes.md") == text)
    }

    @Test func partsOfANoteAreCopiedWithTheirLinks() throws {
        let text = "One [a](A.pdf) two\n[b](B.pdf) three [c](C.pdf)"
        #expect(try carry(text, selecting: ["two\n[b](B.pdf) three"], from: "A/N.md", to: "B/N.md", raw: true)
            == "two\n[b](../A/B.pdf) three")
        #expect(try carry(text, selecting: ["(B.pdf)"], from: "A/N.md", to: "B/N.md", raw: true) == "(B.pdf)")
        // Two selections at once.
        #expect(try carry(text, selecting: ["[a](A.pdf)", "[c](C.pdf)"], from: "A/N.md", to: "B/N.md", raw: true)
            == "[a](../A/A.pdf)\n[c](../A/C.pdf)")
    }

    @Test func aLinkThatLeadsNowhereByNowStaysAsWritten() throws {
        // The PDF moved to B in the meantime, so the short address is right again.
        #expect(try carry("[a](A.pdf)", from: "A/N.md", to: "B/N.md", files: ["B/A.pdf"]) == "[a](A.pdf)")
        // Finder may spell a name differently.
        #expect(try carry("[a](a.pdf)", from: "A/N.md", to: "B/N.md") == "[a](../A/a.pdf)")
    }

    @Test(arguments: ["Start.\n\n```\n", "Start `code ", "Start.\n\n    "])
    func anExampleInCodeStaysAsWritten(_ start: String) throws {
        let link = "[a](A.pdf)` [b](B.pdf)"
        let expected = start.contains("`code") ? "[a](A.pdf)` [b](../A/B.pdf)" : link
        #expect(try carry(link, from: "A/N.md", to: "B/N.md", raw: true, start: start) == expected)
    }

    @Test func aDragDoesNotForgetTheClipboard() throws {
        #expect(try carry("[a](A.pdf)", from: "A/N.md", to: "B/N.md", dragging: true) == "[a](../A/A.pdf)")
    }

    @Test func pasteLiterallyAndOtherTextStayUntouched() throws {
        let link = "[a](A.pdf)"
        #expect(try carry(link, from: "A/N.md", to: "B/N.md", literally: true) == link)
        // The same words, but copied somewhere else in the meantime.
        #expect(try carry(link, from: "A/N.md", to: "B/N.md", meanwhile: { board in
            board.clearContents()
            board.setString(link, forType: .string)
        }) == link)
    }
}

private extension MarkdownTextView {
    /// "Paste and Match Style", without the clipboard of whoever runs the tests.
    func readLiterally(from board: NSPasteboard) -> Bool {
        literalPaste = true
        defer { literalPaste = false }
        return readSelection(from: board, type: .string)
    }
}
