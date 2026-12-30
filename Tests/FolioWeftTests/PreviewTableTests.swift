import AppKit
import FolioWeftCore
@testable import FolioWeft
import Testing

struct PreviewTableTests {
    private let path = VaultPath("Journal.md")!
    private let table = "| Column 1 | Column 2 |\r\n| --- | --- |\r\n|   |   |\r\n| Long observation | ê 👩🏾‍🔬 |"

    @Test func literalRowsAndUnrelatedContentDoNotClaimTab() {
        let valid = MarkdownProjection(table, at: path, sourceMode: false)
        for offset in [-1, table.utf16.count, NSNotFound] { #expect(PreviewTable(valid, at: offset) == nil) }
        for text in ["| a | b |\r\n| c | d |", "| A | B |\n| --- | --- |\n| | |", "```\n" + table + "\n```",
                     table.replacingOccurrences(of: "---", with: "x"),
                     table.replacingOccurrences(of: "Column 1", with: "a\\|b"),
                     table.replacingOccurrences(of: "Column 1", with: "[[link|alias]]"),
                     table.replacingOccurrences(of: "Column 1", with: "`a|b`")] {
            let item = MarkdownProjection(text, at: path, sourceMode: false)
            let at = (item.visible as NSString).range(of: "|").location
            #expect(PreviewTable(item, at: at) == nil)
        }
    }

    @Test(arguments: [false, true])
    func destinationsUseTheCurrentModesVisibleRangesAndSkipTheRule(_ raw: Bool) throws {
        let prologue = "---\r\nid: unrelated\r\n---\r\n[Log](Log.md)\r\n\r\n"
        let view = MarkdownProjection(prologue + table, at: path, sourceMode: raw)
        let text = view.visible as NSString
        let first = try #require(MarkdownSelection(projection: view, visible: text.range(of: "Column 1")))
        let start = try #require(FormattingStatus(tab: UUID(), selection: first).tableCell)
        #expect(start.address == "A1")
        #expect(start.headings == ["Column 1", "Column 2"])
        let b1 = try #require(MarkdownSelection(projection: view, visible: start.destinations[1])?.tableCell)
        #expect(b1.address == "B1")
        #expect(text.substring(with: b1.header) == "Column 2")
        #expect(b1.first.length == 0)
        let end = try #require(MarkdownSelection(projection: view, visible: b1.last)?.tableCell)
        #expect(end.address == "B3")
        #expect(end.header == b1.header)
        #expect(end.detail == "Body row 2 of 2, column 2 of 2")
        #expect(end.last.location == NSMaxRange(text.range(of: "👩🏾‍🔬")))
        #expect(MarkdownSelection(projection: view, visible: text.range(of: "--- |"))?.tableCell == nil)
    }

    @MainActor @Test func tabNavigatesPlaceholdersAndPreservesCRLFAndEditedCells() throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        let header = "---\r\nid: unrelated\r\n---\r\n[Log](Log.md)\r\n\r\n"
        editor.sync(path: path, text: header + table, sourceMode: false)
        let view = editor.textView
        let first = (view.string as NSString).range(of: "Column 1")
        let second = (view.string as NSString).range(of: "Column 2")
        view.setSelectedRange(first)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.selectedRange() == second)
        view.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        #expect(view.selectedRange() == first)
        #expect(!view.editHistory.canUndo)
        view.insertText("Site", replacementRange: first)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.selectedRange() == (view.string as NSString).range(of: "Column 2"))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        let empty = (view.string as NSString).range(of: "|   |").location + 1
        #expect(view.selectedRange() == NSRange(location: empty + 1, length: 0))
        view.insertText("🌲", replacementRange: view.selectedRange())
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        view.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        #expect(view.selectedRange() == NSRange(location: empty + 3, length: 0))
        let edited = table.replacingOccurrences(of: "Column 1", with: "Site")
            .replacingOccurrences(of: "|   |   |", with: "| 🌲  |   |")
        #expect(editor.source?.utf8.elementsEqual((header + edited).utf8) == true)
        view.undo(nil)
        view.undo(nil)
        #expect(editor.source == header + table)
        editor.sync(path: path, text: header + table, sourceMode: true)
        view.setSelectedRange((view.string as NSString).range(of: "Column 1"))
        #expect(view.moveTableCell?(false) == false)
    }

    @MainActor @Test func tabOnSyntaxOrACrossCellSelectionNeverReplacesTheGrid() throws {
        _ = NSApplication.shared
        for match in ["---", "1 | Column", "| --- | --- |", "Column 1 | Column 2"] {
            let editor = MarkdownTabEditor()
            editor.acceptsEdit = { _ in true }
            editor.sync(path: path, text: table, sourceMode: false)
            let view = editor.textView
            let region = (table as NSString).range(of: match)
            view.setSelectedRange(region)
            view.doCommand(by: #selector(NSResponder.insertTab(_:)))
            #expect(editor.source == table)
            #expect(view.selectedRange() != region)
            #expect(!view.editHistory.canUndo)
        }
    }

    @MainActor @Test func previewAlignsTheActualSeparatorsWithoutPaddingTheFile() throws {
        _ = NSApplication.shared
        let editor = MarkdownTabEditor()
        let view = editor.textView
        view.setFrameSize(NSSize(width: 720, height: 420))
        editor.sync(path: path, text: table, sourceMode: false)
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        layout.ensureLayout(for: container)
        let projection = try #require(editor.projection)
        let parsed = try #require(PreviewTable(projection, at: 4))
        for column in 0..<2 {
            let xs = parsed.rows.map { row in
                let glyph = layout.glyphIndexForCharacter(at: NSMaxRange(row[column]))
                return layout.location(forGlyphAt: glyph).x
            }
            #expect((xs.max()! - xs.min()!) <= 2, "Separator x positions \(xs)")
        }
        #expect(view.string.utf8.elementsEqual(table.utf8))
        let shaded = parsed.rows[3][1].location
        #expect(view.markdownStorage.attribute(.backgroundColor, at: shaded, effectiveRange: nil) != nil)
        #expect(view.markdownStorage.attribute(.backgroundColor, at: parsed.rows[2][1].location, effectiveRange: nil) == nil)
        editor.sync(path: path, text: table, sourceMode: true)
        #expect(view.markdownStorage.attribute(.backgroundColor, at: shaded, effectiveRange: nil) == nil)
        #expect(view.markdownStorage.attribute(.kern, at: 10, effectiveRange: nil) == nil)
    }
}
