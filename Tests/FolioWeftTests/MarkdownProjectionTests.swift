@testable import FolioWeft
import FolioWeftCore
import Foundation
import Testing

struct MarkdownProjectionTests {
    private let path = VaultPath("Inbox/Passage.md")!
    private let header = "\u{FEFF}---\r\ntags: [reading, draft]\r\nunknown: 'leave as entered'\r\n---\r\n"
    private let first = #"[Café 📖 \[printed\], p. 12](../Sources/Field%20Notes.PDF#page=12 "Original title")"#
    private let second = "[](../Sources/Field%20Notes.PDF#page=2)"

    @Test func previewUsesAliasesAndRecognizedHeaderWhileSourceKeepsAllBytes() throws {
        let body = "\r\n\(first) — \(second) — [Other note](Other.md)\r\n"
        let source = header + body
        let preview = MarkdownProjection(source, at: path, sourceMode: false)
        let raw = MarkdownProjection(source, at: path, sourceMode: true)

        #expect(preview.visible == "\r\nCafé 📖 [printed], p. 12 — Field Notes, p. 2 — Other note\r\n")
        #expect(raw.visible.utf8.elementsEqual(source.utf8))
        let pages = preview.links.map { span -> Int? in
            guard case .file(let link) = span.reference else { return nil }
            return link.pdfPage
        }
        #expect(pages == [12, 2, nil])
        #expect(preview.links.map(\.isRendered) == [true, true, true])
        #expect(raw.links.map(\.isRendered) == [false, false, false])

        let firstAlias = try #require(preview.links.first)
        let labelRange = firstAlias.visibleRange
        let sourceRange = preview.sourceRange(for: labelRange)
        #expect(preview.visibleRange(for: sourceRange) == labelRange)
        #expect(preview.sourceText(for: labelRange).utf8.elementsEqual(first.utf8))
        #expect(preview.sourceRange(for: NSRange(location: 0, length: 0)).location == header.utf16.count)
        #expect(raw.visibleBodyStart == header.utf16.count)
    }

    @Test func switchingAnUnchangedDraftReusesOnlySourceCoordinates() throws {
        let body = "\(first)\r\n[[Other#Chapter|Other section]]\r\n\(second)"
        let source = header + body
        let original = MarkdownProjection(source, at: path, sourceMode: false)
        let raw = MarkdownProjection(try #require(original.syntax), sourceMode: true)
        let preview = MarkdownProjection(try #require(raw.syntax), sourceMode: false)
        #expect(raw.visible.utf8.elementsEqual(source.utf8))
        #expect(raw.links.map(\.visibleRange) == original.links.map(\.sourceRange))
        #expect(preview.visible.utf8.elementsEqual(original.visible.utf8))
        #expect(preview.links.count == 3)
        #expect(preview.links.map(\.visibleRange) == original.links.map(\.visibleRange))
        #expect(preview.hiddenPrefix == header.utf16.count)
        let edit = MarkdownProjection.Edit(range: NSRange(location: 0, length: 0), replacement: "A")
        #expect(try #require(preview.applying([edit])).syntax == nil)
    }

    @Test func editingAroundCitationsKeepsTheOriginalHeaderMarkupAndUnicode() throws {
        let body = "Here: \(first), and \(second)."
        let preview = MarkdownProjection(header + body, at: path, sourceMode: false)
        let display = preview.visible as NSString
        let edited = try #require(preview.applying([
            .init(range: display.range(of: "Here"), replacement: "Opening 🎉"),
            .init(range: display.range(of: ", and "), replacement: " — then "),
            .init(range: NSRange(location: display.length, length: 0), replacement: " End"),
        ]))

        let expected = header + "Opening 🎉: \(first) — then \(second). End"
        #expect(edited.source.utf8.elementsEqual(expected.utf8))
        let rebuilt = MarkdownProjection(edited.source, at: path, sourceMode: false)
        #expect(edited.visible == rebuilt.visible)
        #expect(edited.links.map(\.visibleRange) == rebuilt.links.map(\.visibleRange))
        #expect(edited.links.map(\.sourceRange) == rebuilt.links.map(\.sourceRange))
    }

    @Test func renderedCitationIsAnAtomicEditAndCopyRange() throws {
        let preview = MarkdownProjection("A \(first) B", at: path, sourceMode: false)
        let citation = try #require(preview.links.first)
        let inner = NSRange(location: citation.visibleRange.location + 2, length: 1)
        #expect(preview.expandingLinkSelection(inner) == citation.visibleRange)
        #expect(preview.applying([.init(range: inner, replacement: "")]) == nil)
        #expect(preview.sourceText(for: inner) == first)
        let removed = try #require(preview.applying([.init(range: citation.visibleRange, replacement: "")]))
        #expect(removed.source == "A  B")
        #expect(removed.links.isEmpty)
        #expect(preview.acceptingUnreportedChange(to: "An unrelated assignment") == nil)
    }

    @Test func codeAndImageEmbedsKeepLiteralMarkdown() {
        let body = """
        `\(first)`
        ~~~md
        \(first)
        ~~~
            \(first)

        > ```md
        > \(first)
        > ```

        !\(first)
        \(first)
        """
        let preview = MarkdownProjection(body, at: path, sourceMode: false)
        #expect(preview.links.count == 1)
        #expect(preview.visible.components(separatedBy: first).count == 6)
        #expect(preview.visible.hasSuffix("Café 📖 [printed], p. 12"))
    }

    @Test func unreportedReplacementRequiresAnUnambiguousLinkBoundary() throws {
        let oneCharacter = "[x](../Sources/Field.pdf#page=1)"
        for source in [oneCharacter + "x", "x" + oneCharacter] {
            let preview = MarkdownProjection(source, at: path, sourceMode: false)
            #expect(preview.visible == "xx")
            #expect(preview.acceptingUnreportedChange(to: "x") == nil)
            #expect(preview.acceptingUnreportedChange(to: "xxx") == nil)
            let rendered = try #require(preview.links.first)
            #expect(preview.includesRenderedLink(rendered.visibleRange))
            let intentional = try #require(preview.applying([.init(range: rendered.visibleRange, replacement: "")]))
            #expect(intentional.source == "x")
        }

        let preview = MarkdownProjection(oneCharacter + " zz", at: path, sourceMode: false)
        #expect(preview.acceptingUnreportedChange(to: "x z")?.source == oneCharacter + " z")
    }

    @Test func previewCanAddTheFirstBodyTextAfterAHeaderWithoutATrailingNewline() throws {
        let source = String(header.dropLast())
        let preview = MarkdownProjection(source, at: path, sourceMode: false)
        #expect(preview.visible.isEmpty)
        let edited = try #require(preview.applying([.init(range: NSRange(location: 0, length: 0), replacement: "理由")]))
        #expect(edited.source.utf8.elementsEqual((header + "理由").utf8))
        #expect(edited.sourceRange(for: NSRange(location: 2, length: 0)).location == header.utf16.count + 2)
        #expect(MarkdownProjection(edited.source, at: path, sourceMode: false).visible == "理由")
    }
}
