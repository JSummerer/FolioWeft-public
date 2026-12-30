import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct NoteNavigationTests {
    private let path = VaultPath("Journal/Observations.md")!

    private func view(_ markdown: String, raw: Bool = false) -> NoteNavigation {
        NoteNavigation(tab: UUID(), projection: MarkdownProjection(markdown, at: path, sourceMode: raw),
                       sourceMode: raw, caret: 0)
    }

    @Test(arguments: [false, true])
    func uniqueAnchorsSkipExamplesAndProperties(_ raw: Bool) throws {
        let text = """
        ---
        title: Original
        # Hidden
        ---
        # River 🌊
        ## C#   ###
        A first observation. ^a9-01

        ```swift
        ## C#
        citation ^a9-01
        ```
            ## C#
            Example ^a9-01

        ### Same
        ## Same
        Second ^double
        Third ^double

        A sentence containing ^middle and more.
        """
        let search = view(text.replacingOccurrences(of: "\n", with: "\r\n"), raw: raw)
        let display = search.projection.visible as NSString
        let headings = search.results("")
        #expect(headings.map { display.substring(with: $0.range) } == ["River 🌊", "C#", "Same", "Same"])
        #expect(headings.map(\.level) == [1, 2, 3, 2])
        #expect(NoteNavigation.anchor("c#", in: search.projection) == headings[1].range)
        let block = try #require(NoteNavigation.anchor("^a9-01", in: search.projection))
        #expect(block == display.range(of: "^a9-01"))
        for fragment in ["Hidden", "Same", "^double", "^middle", ""] {
            #expect(NoteNavigation.anchor(fragment, in: search.projection) == nil)
        }
    }

    @Test func findUsesVisibleLiteralRangesAndSafeExcerpts() throws {
        let markdown = "---\nid: private-property\n---\nA.+ café 🧑🏾‍🔬\n[[Notes#Title|Shown]]\n*A.+*"
        let search = view(markdown)
        let text = search.projection.visible as NSString
        let hits = search.results("a.+")
        try #require(hits.count == 2)
        #expect(text.substring(with: hits[0].range) == "A.+")
        #expect(search.snippet(hits[0]).0.isEmpty)
        #expect(search.snippet(hits[0]).2 == " café 🧑🏾‍🔬")
        #expect(search.results("private-property").isEmpty)
        #expect(search.results("Notes").isEmpty)
        #expect(search.results("🧑").isEmpty)
        #expect(search.results("🧑🏾‍🔬").count == 1)
        #expect(search.results("Shown").count == 1)
        let source = view(markdown, raw: true)
        #expect(source.results("private-property").count == 1)
        #expect(source.results("Notes").count == 1)
        let end = view("last")
        let only = try #require(end.results("last").first)
        #expect(end.snippet(only).0.isEmpty && end.snippet(only).2.isEmpty)
    }

    @Test func aliasesMapToExactBytesWithoutChoosingAnAmbiguousFile() throws {
        let reference = "[[Field log#A title|é 👩‍💻]]"
        let source = "Read \(reference), [then](../B.md#heading) [[#Next]] and [[../C|C]].\n![[image.png|50]]"
        let preview = view(source).projection
        #expect(preview.visible == "Read é 👩‍💻, then Next and C.\n![[image.png|50]]")
        let span = try #require(preview.links.first)
        let part = NSRange(location: span.visibleRange.location, length: 1)
        #expect(preview.sourceText(for: part) == reference)
        #expect(preview.applying([.init(range: part, replacement: "")]) == nil)
        #expect(preview.visibleSelection(for: span.sourceRange) == span.visibleRange)
        let document = try #require(preview.syntax?.document)
        let first = VaultPath("North/Field log.md")!
        let second = VaultPath("South/Field log.md")!
        let c = VaultPath("C.md")!
        let files = Set([first, second, c, path])
        let offset = span.sourceRange.location
        #expect(document.editorWikiLink(at: offset, files: files) == nil)
        let unique = try #require(document.editorWikiLink(at: offset, files: [first]))
        #expect(unique.target == first && unique.fragment == "A title" && unique.label == "é 👩‍💻")
        let local = (source as NSString).range(of: "[[#Next]]").location
        #expect(document.editorWikiLink(at: local, files: files)?.target == path)
        let relative = (source as NSString).range(of: "[[../C").location
        #expect(document.editorWikiLink(at: relative, files: files)?.target == c)
        let raw = view(source, raw: true).projection
        #expect(raw.visible.utf8.elementsEqual(source.utf8))
        #expect(raw.links.map(\.sourceRange) == preview.links.map(\.sourceRange))
    }

    @Test func pageReferencesKeepCoordinatesAndRemainStandalone() throws {
        let pdf = VaultPath("Sources/Water notes.pdf")!
        let source = "[[Sources/Water notes.pdf#page=2&selection=32,0,32,14|water]]"
        let projection = view(source).projection
        let doc = try #require(projection.syntax?.document)
        let link = try #require(doc.editorWikiLink(at: 0, files: [pdf]))
        #expect(link.editorPage == 2)
        #expect(link.fragment == "page=2&selection=32,0,32,14")
        let selection = try #require(MarkdownSelection(projection: projection, visible: NSRange(location: 0, length: 5)))
        #expect(!selection.plan(.bold).state.enabled)
        #expect(projection.sourceText(for: NSRange(location: 0, length: 5)) == source)
        for fragment in ["page=0", "page=2&selection=", "page=3&selection=2,x,0,7", "page=1&selection=0,0,0"] {
            let item = view("[[Water notes.pdf#\(fragment)]]").projection
            let bad = try #require(item.syntax?.document.editorWikiLink(at: 0, files: [pdf]))
            #expect(bad.editorPage == nil)
        }
        let other = VaultPath("Elsewhere/Water notes.pdf")!
        let item = view("[[Water notes.pdf#page=1]]").projection
        #expect(item.syntax?.document.editorWikiLink(at: 0, files: [pdf, other]) == nil)
    }

    @Test(arguments: [false, true])
    func editingAWikiAliasOnlyChangesTheAlias(_ raw: Bool) throws {
        let address = "North/Cafe\u{301} log#^bank-2"
        let source = "Read [[\(address)|logbook]] and [map](Map.md#%5Eeast).\r\n"
        let projection = view(source, raw: raw).projection
        let first = try #require(projection.links.first)
        let selection = try #require(MarkdownSelection(projection: projection, visible: first.visibleRange))
        #expect(selection.plan(.link).state == .on)
        var draft = MarkdownLinkDraft(selection, existing: selection.editableLink)
        #expect(draft.style == .wiki)
        #expect(draft.label == "logbook")
        #expect(draft.destination.utf8.elementsEqual(address.utf8))
        #expect(draft.change() == nil)
        draft.label = "🌊 diary"
        let edit = try #require(draft.change())
        let result = try #require(selection.applying(edit, sourceMode: raw, link: draft))
        let expected = source.replacingOccurrences(of: "|logbook", with: "|🌊 diary")
        #expect(result.source.utf8.elementsEqual(expected.utf8))
        draft.label = "close]]"
        #expect(draft.change() == nil)
        draft.style = .markdown
        #expect(draft.change() == nil)
        let noAlias = view("See [[#Morning]] and [[Log|]].", raw: raw).projection
        for span in noAlias.links {
            let item = try #require(MarkdownSelection(projection: noAlias, visible: span.visibleRange))
            let unedited = MarkdownLinkDraft(item, existing: nil)
            #expect(unedited.change() == nil)
        }
    }

    @Test func pickedPagesFilesAndHeadingsResolveInBothNotations() throws {
        let source = "# Tide report\nDetails here\n## Low water\n## Repeat\n## REPEAT\n## A [map](Map.md)\n"
        let selection = try #require(MarkdownSelection(projection: view(source).projection,
                                       visible: (source as NSString).range(of: "Details")))
        #expect(NoteNavigation.linkableHeadings(in: selection.syntax) == ["Tide report", "Low water"])
        let pdf = VaultPath("Sources/Water notes.pdf")!
        let root = VaultPath("Index.md")!
        let files = Set([root, VaultPath("Other/Index.md")!, pdf, path])
        for choice in [MarkdownLinkTarget.file(root), .page(pdf, 2), .heading("Low water")] {
            for style in [MarkdownLinkDraft.Style.markdown, .wiki] {
                var draft = MarkdownLinkDraft(selection, existing: nil)
                draft.style = style
                draft.destination = try #require(choice.address(style, from: path))
                let change = try #require(draft.change())
                let result = try #require(selection.applying(change, sourceMode: false, link: draft))
                let doc = try #require(result.syntax?.document)
                let link = try #require(style == .wiki
                    ? doc.editorWikiLink(at: change.range.location, files: files) : doc.links.first)
                switch choice {
                case .file: #expect(link.target == root)
                case .page: #expect(link.target == pdf && link.editorPage == 2)
                case .heading:
                    #expect(link.target == path)
                    let name = try #require(link.fragment?.removingPercentEncoding)
                    #expect(NoteNavigation.anchor(name, in: result) != nil)
                }
            }
        }
        let special = MarkdownLinkTarget.file(VaultPath("Notes/A#B.md")!)
        #expect(special.address(.wiki, from: path) == nil)
        #expect(special.address(.markdown, from: path) == "../Notes/A%23B.md")
    }

    @Test(arguments: [false, true])
    func boldKeepsHeadingLinksWorking(_ raw: Bool) throws {
        let initial = view("## Ergebnisse\nSiehe hier", raw: raw).projection
        let label = try #require(MarkdownSelection(projection: initial,
            visible: (initial.visible as NSString).range(of: "hier")))
        let title = try #require(NoteNavigation.linkableHeadings(in: label.syntax).first)
        for style in [MarkdownLinkDraft.Style.markdown, .wiki] {
            var draft = MarkdownLinkDraft(label, existing: nil)
            draft.style = style
            draft.destination = try #require(MarkdownLinkTarget.heading(title).address(style, from: path))
            let insert = try #require(draft.change())
            let linked = try #require(label.applying(insert, sourceMode: raw, link: draft))
            let heading = try #require(MarkdownSelection(projection: linked,
                visible: (linked.visible as NSString).range(of: title)))
            let bold = try #require(heading.plan(.bold).change)
            let result = try #require(heading.applying(bold, sourceMode: raw))
            let syntax = try #require(result.syntax)
            let doc = syntax.document
            let span = try #require(result.links.first)
            let link = try #require(style == .wiki
                ? doc.editorWikiLink(at: span.sourceRange.location, files: [path]) : doc.links.first)
            let fragment = try #require(link.editorAnchor)
            let range = (result.visible as NSString).range(of: "**Ergebnisse**")
            #expect(fragment == title)
            #expect(NoteNavigation.anchor(fragment, in: result) == range)
            #expect(NoteNavigation.anchor("**Ergebnisse**", in: result) == range)
            #expect(NoteNavigation.linkableHeadings(in: syntax) == [title])
        }
    }

    @Test(arguments: [false, true])
    func formattedHeadingsRespectAliasesLiteralsAndAmbiguity(_ raw: Bool) throws {
        let projection = view("## Same\n## **SAME**\n## **A *map* of [[River|Köln]]**\n## `a*b*`", raw: raw).projection
        let syntax = try #require(projection.syntax)
        #expect(NoteNavigation.anchor("Same", in: projection) == nil)
        #expect(NoteNavigation.linkableHeadings(in: syntax).isEmpty)
        let headings = NoteNavigation.headings(in: projection)
        try #require(headings.count == 4)
        #expect(NoteNavigation.anchor("**SAME**", in: projection) == headings[1].range)
        for name in ["A map of Köln", "**A *map* of Köln**", "**A *map* of [[River|Köln]]**"] {
            #expect(NoteNavigation.anchor(name, in: projection) == headings[2].range)
        }
        #expect(NoteNavigation.anchor("a*b*", in: projection) == headings[3].range)
        #expect(NoteNavigation.anchor("ab", in: projection) == nil)
    }

    @Test func wikiFragmentsAreLiteralWhileMarkdownFragmentsAreDecodedOnce() throws {
        let text = "# A%20B\n\n[[#A%20B|Wiki]]\n\n[Markdown](#A%2520B)"
        let projection = view(text).projection
        let document = try #require(projection.syntax?.document)
        let link = try #require(document.editorWikiLink(at: (text as NSString).range(of: "Wiki").location,
                                                       files: [document.path]))
        #expect(link.editorAnchor == "A%20B")
        #expect(document.links.first?.editorAnchor == link.editorAnchor)
        #expect(NoteNavigation.anchor("A%20B", in: projection) != nil)
    }

    @Test func editsDoNotSplitExtendedCharactersOrAcceptInvalidRanges() throws {
        let projection = view("🌊e\u{301} [é](Other.md) [[#Next]]").projection
        for range in [NSRange(location: 0, length: -1), NSRange(location: -1, length: 0),
                      NSRange(location: 1, length: 0), NSRange(location: 2, length: 1),
                      NSRange(location: NSNotFound, length: 1)] {
            #expect(projection.applying([.init(range: range, replacement: "x")]) == nil)
        }
        let edited = try #require(projection.applying([.init(range: NSRange(location: 0, length: 2), replacement: "Hi")]))
        #expect(edited.source == "Hie\u{301} [é](Other.md) [[#Next]]")
        #expect(edited.visible == "Hie\u{301} é Next")
    }
}
