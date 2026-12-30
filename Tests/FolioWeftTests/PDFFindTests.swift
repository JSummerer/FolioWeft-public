import AppKit
import FolioWeftCore
import PDFKit
import Testing
@testable import FolioWeft

@MainActor
struct PDFFindTests {
    private let source = VaultPath("Sources/Find.pdf")!

    private func pdf(_ pages: [String]) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 500)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(string), CFRange(),
                                                 CGPath(rect: box.insetBy(dx: 40, dy: 40), transform: nil), nil), context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func open(_ pages: [String], page: Int = 1) throws -> PDFReader {
        _ = NSApplication.shared
        let reader = PDFReader()
        try reader.open(source, bytes: pdf(pages), page: page)
        reader.view.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        reader.openFind()
        return reader
    }

    private func marked(_ reader: PDFReader) -> [String] {
        (reader.view.highlightedSelections ?? []).compactMap { $0.string?.replacingOccurrences(of: "\n", with: " ") }
    }

    @Test func findsAPhraseAcrossLinesWhateverItsCaseAndAccents() async throws {
        let reader = try open(["Nothing here", "The Sampling\nwindow opens. A résumé of the sampling   window.", "SAMPLING WINDOW"])
        let find = try #require(reader.find)
        find.query = "  sampling window "
        await reader.runFind()
        #expect(find.matches.map(\.page) == [2, 2, 3])
        for match in find.matches {
            let text = try #require(reader.document?.page(at: match.page - 1)?.selection(for: match.range)?.string)
            #expect(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() == "sampling window")
        }
        find.query = "resume"
        await reader.runFind()
        #expect(find.matches.map(\.page) == [2])
        find.query = "Resumption"
        await reader.runFind()
        #expect(find.matches.isEmpty && find.status == "No matches")
        find.query = " "
        await reader.runFind()
        #expect(find.matches.isEmpty && find.status == nil)
    }

    @Test func stepsStartAtTheVisiblePageAndWrapAround() async throws {
        let reader = try open(["gauge one", "nothing", "gauge two and gauge three", "nothing"], page: 2)
        let find = try #require(reader.find)
        find.query = "gauge"
        await reader.runFind()
        #expect(reader.page == 2 && find.status == "3 matches", "Typing alone turns no page")
        reader.stepFind(1)
        #expect(reader.page == 3 && find.status == "2 of 3" && marked(reader) == ["gauge", "gauge"])
        reader.stepFind(1)
        #expect(reader.page == 3 && find.status == "3 of 3")
        reader.stepFind(1)
        #expect(reader.page == 1 && find.status == "1 of 3" && marked(reader) == ["gauge"])
        reader.stepFind(-1)
        #expect(reader.page == 3 && find.status == "3 of 3")
        // A page turned by hand is the new starting point.
        reader.go(to: 1)
        #expect(marked(reader) == ["gauge"] && find.status == "3 matches")
        reader.stepFind(1)
        #expect(find.status == "1 of 3")
        reader.go(to: 4)
        #expect(marked(reader).isEmpty)
        reader.stepFind(-1)
        #expect(find.status == "3 of 3")
    }

    @Test func returnBeforeTheSearchIsDoneGoesToItsFirstMatch() async throws {
        let reader = try open(["nothing", "station", "station"])
        let find = try #require(reader.find)
        find.query = "station"
        reader.stepFind(1)
        #expect(reader.page == 1)
        await reader.runFind()
        #expect(reader.page == 2 && find.status == "1 of 2")
        // The words changed after Return, so nobody asked to go there.
        find.query = "stat"
        reader.stepFind(1)
        find.query = "nothing"
        await reader.runFind()
        #expect(reader.page == 2 && find.status == "1 match")
    }

    /// Otherwise the jump would drop a selection made meanwhile, and Save would take the whole page.
    @Test func selectingOrTurningThePageCallsOffAJumpThatIsStillWaiting() async throws {
        let reader = try open(["A reason to read", "nothing", "station"])
        let find = try #require(reader.find)
        find.query = "station"
        reader.stepFind(1)
        reader.view.setCurrentSelection(reader.document?.page(at: 0)?.selection(for: NSRange(location: 2, length: 6)), animate: false)
        reader.selectionChanged()
        await reader.runFind()
        #expect(reader.page == 1 && find.status == "1 match")
        #expect(try reader.passage(selection: reader.currentSelection).quote == "reason")
        find.query = "stat"
        reader.stepFind(1)
        reader.go(to: 2)
        await reader.runFind()
        #expect(reader.page == 2)
    }

    /// Two tabs can show the same page of the same file.
    @Test func anotherTabWithTheSamePageCallsOffTheJump() async throws {
        let pages = ["A reason to read", "station"], bytes = try pdf(pages)
        let reader = PDFReader()
        try reader.open(source, bytes: bytes, page: 1)
        reader.view.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        reader.openFind()
        let find = try #require(reader.find)
        find.query = "station"
        reader.stepFind(1)
        reader.show(try reader.prepare(source, bytes: bytes, page: 1), restoring: .unavailable)
        #expect(reader.find === find && reader.needsPageConfirmation)
        await reader.runFind()
        #expect(reader.page == 1 && reader.needsPageConfirmation)
        #expect(throws: ReaderError.self) { try reader.passage(selection: nil) }
    }

    @Test func textKeepsItsPlaceWhateverTheSpacesAroundIt() {
        let string = " \n  A\u{1F30D} river \n\n gauge  "
        let text = PageText(string)
        #expect(!PageText("  A").isEmpty)
        #expect(!text.isEmpty && PageText("").isEmpty && PageText(" \n ").isEmpty)
        for (words, expected) in [("river gauge", "river \n\n gauge"), ("\u{1F30D} r", "\u{1F30D} r"), ("a", "A")] {
            #expect(text.ranges(of: words).first.map { (string as NSString).substring(with: $0) } == expected)
        }
        #expect(text.ranges(of: "a").count == 2)
    }

    @Test func anEmptySearchLeavesOtherHighlightsAlone() async throws {
        let reader = try open(["The river gauge", "elsewhere"])
        reader.closeFind()
        reader.highlightSearch(terms: ["gauge"])
        reader.openFind()
        await reader.runFind()
        #expect(marked(reader) == ["gauge"])
        reader.closeFind()
        #expect(marked(reader) == ["gauge"])
        reader.openFind()
        reader.find?.query = "elsewhere"
        await reader.runFind()
        #expect(marked(reader) == ["gauge"] && reader.find?.status == "1 match", "Only on the next page")
        reader.find?.query = "river"
        await reader.runFind()
        #expect(marked(reader) == ["river"])
        reader.find?.query = ""
        await reader.runFind()
        #expect(marked(reader).isEmpty)
    }

    @Test func matchesNeverReplaceTheSelectionForSavePassage() async throws {
        let reader = try open(["A reason to read the river gauge", "river"])
        let find = try #require(reader.find)
        let phrase = try #require(reader.document?.page(at: 0)?.selection(for: NSRange(location: 2, length: 6)))
        reader.view.setCurrentSelection(phrase, animate: false)
        find.query = "river"
        await reader.runFind()
        reader.stepFind(1)
        #expect(reader.page == 1 && marked(reader) == ["river"])
        #expect(try reader.passage(selection: reader.currentSelection).quote == "reason")
        reader.stepFind(1)
        #expect(reader.page == 2 && reader.currentSelection == nil && !reader.hasSelection)
        reader.closeFind()
        #expect(reader.find == nil && marked(reader).isEmpty && reader.page == 2)
    }

    @Test func findBelongsToTheOpenDocument() async throws {
        let bytes = try pdf(["river", "river"]), other = VaultPath("Sources/Other.pdf")!
        let reader = PDFReader()
        reader.openFind()
        #expect(reader.find == nil, "Nothing is open")
        try reader.open(source, bytes: bytes, page: 1)
        reader.openFind()
        let find = try #require(reader.find)
        find.query = "river"
        await reader.runFind()
        try reader.open(source, bytes: bytes, page: 2)
        #expect(reader.find === find && marked(reader) == ["river"], "A link to another page of the same file")
        try reader.open(other, bytes: pdf(["river"]), page: 1)
        #expect(reader.find == nil && marked(reader).isEmpty)
        reader.openFind()
        reader.hide()
        #expect(reader.find == nil)
    }

    @Test func aPDFWithoutTextSaysSo() async throws {
        let reader = try open(["", ""])
        let find = try #require(reader.find)
        find.query = "river"
        await reader.runFind()
        #expect(find.status == "No text in this PDF")
    }
}
