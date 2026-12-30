import Foundation
@testable import FolioWeft
import FolioWeftCore
import Testing

struct WikiCompletionTests {
    private let path = VaultPath("Journal/Today.md")!

    private func typed(_ text: String, raw: Bool, suffix: String = "") -> WikiCompletion? {
        let view = MarkdownProjection(text + suffix, at: path, sourceMode: raw)
        let open = (view.visible as NSString).range(of: "[[", options: .backwards)
        guard open.location != NSNotFound else { return nil }
        return WikiCompletion(projection: view, start: open.location,
                              caret: NSRange(location: view.visible.utf16.count - suffix.utf16.count, length: 0))
    }

    @Test(arguments: [false, true])
    func suggestionsAppearInNestedLists(_ raw: Bool) {
        #expect(typed("- a\n\t- b\n\t\t- see [[ca", raw: raw)?.query == "ca")
        #expect(typed("- a\n\n    see [[ca", raw: raw)?.query == "ca")
        #expect(typed("-\t see [[ca", raw: raw)?.query == "ca")
        #expect(typed("-\t  see [[ca", raw: raw) == nil)
        #expect(typed("-     see [[ca", raw: raw) == nil)
        #expect(typed("text\n\n\t- see [[ca", raw: raw) == nil)
    }

    @Test(arguments: [false, true])
    func duplicateNamesLeaveTheChosenPathAndSurroundingMarkdownIntact(_ raw: Bool) throws {
        let header = "---\r\ntitle: River\r\n---\r\n"
        let prefix = header + "🌿 [Log](Log.md) [Other](Other.md) [[Field#Time|10:30]] see "
        let item = try #require(typed(prefix + "[[cafe", raw: raw, suffix: ".\r\n"))
        #expect(item.query == "cafe")
        let west = VaultPath("West/Café.md")!, east = VaultPath("East/Café.md")!
        let files = Set([east, west, path, VaultPath(".folioweft/Index.md")!, VaultPath("Ambiguous#File.md")!,
                         VaultPath("Cafe/Bridge.md")!, VaultPath("Café tomorrow.md")!, VaultPath("Image.pdf")!])
        let results = WikiCompletion.noteChoices(from: files, excluding: path)
        #expect(results.count == 4)
        #expect(item.matches(in: results, limit: 3) == [.file(east), .file(west), .file(VaultPath("Café tomorrow.md")!)])
        let link = try #require(item.draft(for: .file(west)))
        let change = try #require(link.change())
        let after = try #require(item.selection.applying(change, sourceMode: raw, link: link))
        let markup = "[[West/Café.md|Café]]"
        #expect(after.source.utf8.elementsEqual((prefix + markup + ".\r\n").utf8))
        #expect(after.syntax?.document.editorWikiLink(at: prefix.utf16.count, files: files)?.target == west)
        #expect(after.visible.hasSuffix((raw ? markup : "Café") + ".\r\n"))
        #expect(after.visibleSelection(for: change.selection).location == after.visible.utf16.count - 3)
    }

    @Test(arguments: [false, true])
    func aLocalHeadingDoesNotNeedAnAliasOrANoteName(_ raw: Bool) throws {
        let text = "# My log\n\n## Trip 2\n\nRead "
        let item = try #require(typed(text + "[[#Tr", raw: raw))
        #expect(item.wantsHeadings)
        let targets = NoteNavigation.linkableHeadings(in: item.selection.syntax).map { WikiCompletion.Choice(.heading($0)) }
        #expect(item.matches(in: targets, limit: 5) == [.heading("Trip 2")])
        let draft = try #require(item.draft(for: .heading("Trip 2")))
        let change = try #require(draft.change())
        let after = try #require(item.selection.applying(change, sourceMode: raw, link: draft))
        #expect(after.source == text + "[[#Trip 2]]")
        #expect(NoteNavigation.anchor("Trip 2", in: after) != nil)
    }

    @Test(arguments: [false, true])
    func typedBracketsAreLiteralInExamplesExistingLinksEscapesAndProtectedText(_ raw: Bool) {
        for literal in ["```\n[[", "    [[", "![[", "\\[[", "[[[", "[[archive|", "[[other#",
                        "broken [[address then [[", "[[abc\nnext", "[a](xx) ![[", "[[name]"] {
            #expect(typed(literal, raw: raw) == nil)
        }
        let header = "---\nid: 6c6546c4-e470-4f48-ac62-669abaf70b50\ncaptured_at: 2026-12-09T08:24:00.000Z\n---\n"
        #expect(typed(header + "Reason [[", raw: raw, suffix: "\n\n> Quote\n\n[Page](../Study.pdf#page=2)\n") == nil)
        #expect(typed("`a [[", raw: raw, suffix: "`") == nil)
        #expect(typed("`literal\n[[", raw: raw, suffix: " example`") == nil)
        #expect(typed("    - [[", raw: raw) == nil)
        #expect(typed(">     1. [[", raw: raw) == nil)
        #expect(typed("| Log | [[", raw: raw, suffix: " |") == nil)
        #expect(typed("[[Field", raw: raw, suffix: "]]") == nil)
        #expect(typed("[[A", raw: raw, suffix: " reference]]") == nil)
        #expect(typed("[[", raw: raw) != nil)
    }

    @Test func aFullPathWinsEvenWhenManySubfoldersContainTheSameTitle() throws {
        let query = try #require(typed("[[West/Log.md", raw: false))
        let file = VaultPath("West/Log.md")!
        var files = Set((0..<18).map { VaultPath("A\($0)/West/Log.md")! })
        files.insert(file)
        let choices = WikiCompletion.noteChoices(from: files, excluding: path)
        #expect(query.matches(in: choices, limit: 5).first == .file(file))
        let stem = try #require(typed("[[West/Log", raw: true))
        #expect(stem.matches(in: choices, limit: 3).first == .file(file))
    }

    @Test func aLeadingSpaceInAFolderCannotRetargetTheLink() throws {
        let intended = VaultPath(" Studies/Foo.md")!, similar = VaultPath("Studies/Foo.md")!
        for from in [path, VaultPath("Journal.md")!] {
            let value = try #require(MarkdownLinkTarget.file(intended).address(.wiki, from: from))
            let text = "[[\(value)|Foo]]"
            let doc = try NoteDocument(path: from, bytes: Data(text.utf8))
            #expect(doc.editorWikiLink(at: 0, files: [intended, similar])?.target == intended)
        }
    }

    @Test func headingSuggestionsOnlyOfferUnambiguousInsertableTargets() throws {
        let query = try #require(typed("# Foo\n## [[Remote|Foo]]\n## https://example.com\n## A\\B\n## Valid\n\n[[#", raw: true))
        let options = NoteNavigation.linkableHeadings(in: query.selection.syntax).map { WikiCompletion.Choice(.heading($0)) }
        #expect(query.matches(in: options, limit: 5) == [.heading("Valid")])
    }

    @Test func neverInPropertiesOrOnRegularCommands() throws {
        #expect(typed("---\ntitle: [[", raw: true, suffix: "\n---\nBody") == nil)
        let view = MarkdownProjection("A [[query", at: path, sourceMode: false)
        let active = try #require(MarkdownSelection(projection: view, visible: NSRange(location: 9, length: 0)))
        #expect(!active.plan(.link).state.enabled)
        #expect(WikiCompletion(projection: view, start: 2, caret: NSRange(location: 8, length: 1)) == nil)
    }
}
