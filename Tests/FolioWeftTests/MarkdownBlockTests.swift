@testable import FolioWeft
import Testing

struct MarkdownBlockTests {
    @Test(arguments: 1...6)
    func headingChangesOnlyItsOwnMarker(level: Int) {
        let marks = String(repeating: "#", count: level)
        let block = MarkdownBlock(">  \(marks)\tTitle")
        #expect(block.kind == .heading(level))
        #expect(block.prefix == ">  \(marks)\t")
        #expect(block.setting(.heading(level), number: 1) == block.prefix)
        #expect(block.setting(.paragraph, number: 1) == ">  ")
        #expect(block.setting(.heading(7), number: 1) == nil)
        #expect(block.setting(.bullet, number: 1) == ">  - ")
        #expect(block.cleared == " ")
        #expect(block.continuation() == ">  ")
    }

    @Test func quotedTaskKeepsItsMarkersAndNeverConsumesTheBody() {
        let body = "[Cafe\u{301} 📖](../Sources/Field%20Notes.pdf#page=12)"
        let line = " > >   +\t[X]  " + body
        let block = MarkdownBlock(line)
        #expect(block.quoted)
        #expect(block.kind == .task)
        #expect(block.prefix == " > >   +\t[X]  ")
        #expect(line.utf8.dropFirst(block.prefix.utf8.count).elementsEqual(body.utf8))
        #expect(block.setting(.task, number: 1) == block.prefix)
        #expect(block.setting(.bullet, number: 1) == " > >   +\t")
        #expect(block.setting(.number, number: 7) == " > >   7. ")
        #expect(block.settingQuote(true) == block.prefix)
        #expect(block.settingQuote(false) == "   +\t[X]  ")
        #expect(block.continuation() == " > >   +\t[ ] ")
        #expect(block.cleared == "   ")
    }

    @Test func orderedTasksKeepTheNumberAndContinueUnchecked() {
        let item = MarkdownBlock("\t009)  Finish")
        #expect(item.kind == .number)
        #expect(item.setting(.number, number: 3) == item.prefix)
        #expect(item.setting(.task, number: 1) == "\t009)  [ ] ")
        #expect(item.continuation() == "\t010)  ")
        let task = MarkdownBlock("\t009)  [x] Finish")
        #expect(task.kind == .task)
        #expect(task.setting(.number, number: 3) == item.prefix)
        #expect(task.setting(.bullet, number: 1) == "\t- ")
        #expect(task.continuation() == "\t010)  [ ] ")
        #expect(MarkdownBlock("999999999. Last").continuation() == nil)
        #expect(MarkdownBlock("Start").setting(.number, number: -1) == nil)
    }

    @Test func checkboxesRequireACompleteToken() {
        let link = MarkdownBlock("- [x](File.md)")
        #expect(link.kind == .bullet)
        #expect(link.prefix == "- ")
        #expect(link.setting(.task, number: 1) == "- [ ] ")
        let bare = MarkdownBlock("[x] Done")
        #expect(bare.kind == .paragraph)
        #expect(bare.prefix.isEmpty)
        #expect(bare.setting(.task, number: 1) == "- ")
    }

    @Test func emptyItemCanEndTheListThenTheQuote() {
        let empty = MarkdownBlock("> * [ ] ")
        #expect(!empty.isBlank)
        #expect(empty.prefix == "> * [ ] ")
        #expect(empty.setting(.paragraph, number: 1) == "> ")
        #expect(MarkdownBlock("> ").cleared == "")
        #expect(MarkdownBlock("- [x]").cleared == "")
        #expect(MarkdownBlock("- ").cleared == "")
        #expect(MarkdownBlock(" \t ").isBlank)
        #expect(MarkdownBlock("").setting(.heading(2), number: 1) == "## ")
    }

    @Test func indentAndOutdentRespectQuoteAndListBoundaries() {
        let item = MarkdownBlock(">   - Item")
        #expect(item.indenting(true) == ">     - ")
        #expect(item.indenting(false) == "> - ")
        let nested = MarkdownBlock(">     - Item")
        #expect(!nested.isIndentedCode)
        #expect(nested.canOutdent)
        #expect(nested.indenting(false) == item.prefix)
        #expect(nested.setting(.paragraph, number: 1) == "> ")
        #expect(nested.cleared == "")
        #expect(MarkdownBlock("\t* Item").indenting(false) == "* ")
        #expect(MarkdownBlock("  Item").indenting(true) == nil)
        #expect(MarkdownBlock("Item").indenting(false) == nil)
        #expect(MarkdownBlock("  + Item").settingQuote(true) == ">   + ")
    }

    @Test(arguments: ["    code", "\t# Heading", ">     code", "  \tcode"])
    func indentedCodeIsProtected(line: String) {
        let block = MarkdownBlock(line)
        #expect(block.isIndentedCode)
        #expect(block.kind == .paragraph)
        #expect(block.indenting(false) == nil)
        #expect(block.setting(.bullet, number: 1) == nil)
        #expect(block.cleared == block.prefix)
    }

    @Test(arguments: ["---", "- - -", "  *\t* *  ", "> _ _ _", "- > Quote", "- 2. Nested", "+     code"])
    func ambiguousBlocksStayUntouched(line: String) {
        let block = MarkdownBlock(line)
        #expect(block.setting(.task, number: 1) == nil)
        #expect(block.settingQuote(false) == nil)
        #expect(block.continuation() == nil)
        #expect(block.cleared == block.prefix)
    }

    @Test(arguments: ["\\# Literal", "\\> Literal", "\\- Literal", "###Tag", "2.7", "*word*", "１２. Text"])
    func punctuationWithoutAMarkerRemainsBodyText(line: String) {
        let block = MarkdownBlock(line)
        #expect(block.kind == .paragraph)
        #expect(!block.quoted)
        #expect(block.prefix.isEmpty)
        #expect(block.setting(.task, number: 1) == "- [ ] ")
        #expect(block.continuation() == nil)
    }
}
