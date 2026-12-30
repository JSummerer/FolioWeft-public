import AppKit
import FolioWeftCore
@testable import FolioWeft
import Testing

struct AdvancedToolbarTests {
    private let path = VaultPath("Journal.md")!

    private func selection(_ text: String, _ match: String, _ raw: Bool) throws -> MarkdownSelection {
        let view = MarkdownProjection(text, at: path, sourceMode: raw)
        let range = (view.visible as NSString).range(of: match)
        return try #require(MarkdownSelection(projection: view, visible: range))
    }

    @Test(arguments: [false, true])
    func scriptAndLinksSurviveAllCalloutTypes(_ raw: Bool) throws {
        let header = "---\r\nid: unmapped\r\n---\r\n\r\n"
        let body = "Café 👩🏾‍🔬\r\nSee [log](River%20log.md#Water) and [[Scope|sampling]]."
        let quoted = body.replacingOccurrences(of: "\r\n", with: "\r\n> ")
        let original = header + body
        let view = MarkdownProjection(original, at: path, sourceMode: raw)
        let visible = view.visible as NSString
        let first = visible.range(of: "Café").location
        let item = try #require(MarkdownSelection(projection: view, visible: NSRange(location: first,
                                                                                    length: visible.length - first)))
        for kind in CalloutKind.allCases {
            let edit = try #require(item.chooseCallout(kind).change)
            let result = try #require(item.applying(edit, sourceMode: raw))
            #expect(result.source.utf8.elementsEqual((header + kind.marker + quoted).utf8))
            let pick = try #require(MarkdownSelection(projection: result, visible: result.visibleRange(for: edit.selection)))
            #expect(pick.calloutKind == kind)
            #expect(pick.chooseCallout(kind).change == nil)
            let status = FormattingStatus(tab: UUID(), selection: pick)
            #expect(status.canRemoveCallout)
            let remove = try #require(pick.plan(.callout, kind: kind).change)
            #expect(pick.applying(remove, sourceMode: raw)?.source.utf8.elementsEqual(original.utf8) == true)
        }
    }

    @Test(arguments: [false, true])
    func retagOnlyTheSelectedHeaderAndKeepItsFoldFlag(_ raw: Bool) throws {
        let text = "> [!WARNING]-  River 🌁  ^release\r\n> [map](notes/map.md)\r\n"
        let title = try selection(text, "River 🌁", raw)
        #expect(title.calloutKind == .warning)
        let edit = try #require(title.chooseCallout(.tip).change)
        let updated = try #require(title.applying(edit, sourceMode: raw))
        #expect(updated.source == text.replacingOccurrences(of: "WARNING", with: "tip"))
        #expect((updated.source as NSString).substring(with: edit.selection) == "River 🌁")
        #expect(!FormattingStatus(tab: UUID(), selection: title).canRemoveCallout)
        #expect(try selection(text, "map", raw).chooseCallout(.success).change == nil)
    }

    @Test(arguments: [false, true])
    func customCalloutsQuotationsAndCodeStayIntact(_ raw: Bool) throws {
        for text in ["> [!special|red] label", "> > [!note] label", "> [!note](Notes.md) label",
                     "```\n> [!note] label\n```", "> [!note] label\n> [!tip] label"] {
            let item = try selection(text, text.contains("label\n>") ? "label\n> [!tip] label" : "label", raw)
            #expect(item.calloutKind == nil)
            #expect(item.chooseCallout(.warning).change == nil)
        }
    }

    @Test(arguments: [false, true])
    func aNewTableProtectsItsColumnsAndStillAllowsEmphasis(_ raw: Bool) throws {
        let view = MarkdownProjection("", at: path, sourceMode: raw)
        let empty = try #require(MarkdownSelection(projection: view, visible: NSRange()))
        let change = try #require(empty.tablePlan(columns: 2, rows: 1).change)
        let table = try #require(empty.applying(change, sourceMode: raw))
        let cell = try #require(MarkdownSelection(projection: table, visible: table.visibleSelection(for: change.selection)))
        let state = FormattingStatus(tab: UUID(), selection: cell)
        #expect(!state.wikiLink.enabled)
        var draft = MarkdownLinkDraft(cell, existing: nil)
        draft.style = .wiki
        draft.destination = "./Map.md"
        #expect(draft.change() == nil)
        draft.style = .markdown
        draft.label = "West | East"
        #expect(draft.change() == nil)
        draft.label = "Column 1"
        let link = try #require(draft.change())
        #expect(cell.applying(link, sourceMode: raw, link: draft) != nil)
        let heading = try #require(MarkdownBrush(sampling: selection("## Title", "Title", raw)))
        #expect(heading.plan(for: cell).change == nil)
        #expect(cell.chooseCallout(.tip).change == nil)
        #expect(cell.plan(.number).change == nil)
        #expect(cell.plan(.bold).change != nil)
        let crossing = try selection(table.source, "Column 1 | Column 2", raw)
        #expect(crossing.plan(.bold).change == nil)
        #expect(crossing.plan(.link).state.reason != nil)
        let rule = try selection(table.source, "| --- | --- |", raw)
        #expect(rule.plan(.italic).change == nil)
    }

    @Test(arguments: [false, true])
    func wikiButtonDistinguishesEditingFromInsertingAndProtectsOrdinaryLinks(_ raw: Bool) throws {
        for (text, label, expected) in [("[[River#Tide|water]]", "water", MarkdownState.on),
                                        ("see water", "water", MarkdownState.off)] {
            let item = try selection(text, raw && expected == .on ? text : label, raw)
            let status = FormattingStatus(tab: UUID(), selection: item)
            #expect(status.wikiLink == expected)
            #expect(status.wikiTitle == (expected == .on ? "Edit Wikilink…" : "Insert Wikilink…"))
        }
        let text = "[water](River.md#Tide)"
        let file = try selection(text, raw ? text : "water", raw)
        let status = FormattingStatus(tab: UUID(), selection: file)
        #expect(!status.wikiLink.enabled)
        #expect(status[.link] == .on)
    }

    @Test(arguments: [false, true])
    func paintingCodeCannotCaptureASuffixOutsideTheSelection(_ raw: Bool) throws {
        let brush = try #require(MarkdownBrush(sampling: selection("`sample`", "sample", raw)))
        let destination = try selection("`x suffix``", "x", raw)
        #expect(brush.plan(for: destination).change == nil)
    }

    @Test(arguments: [false, true])
    func blankCellsAreEditableButTheSeparatorRowIsProtected(_ raw: Bool) throws {
        let text = "| A | B |\n| --- | --- |\n|   |   |"
        let view = MarkdownProjection(text, at: path, sourceMode: raw)
        for (row, editable) in [("| ---", false), ("|   |", true)] {
            let at = (text as NSString).range(of: row).location + 2
            let cell = try #require(MarkdownSelection(projection: view, visible: NSRange(location: at, length: 0)))
            #expect(cell.plan(.bold).state.enabled == editable)
        }
    }

    @Test(arguments: [false, true])
    func aBlankCalloutMustNotTakeThePreviousBlocksID(_ raw: Bool) throws {
        for ending in ["\n", "\r\n"] {
            let text = "First" + ending + ending + " ^ref"
            let view = MarkdownProjection(text, at: path, sourceMode: raw)
            let at = NSRange(location: 5 + ending.utf16.count, length: 0)
            let blank = try #require(MarkdownSelection(projection: view, visible: at))
            #expect(blank.chooseCallout(.tip).change == nil)
        }
    }

    @Test(arguments: [false, true])
    func softWrappedLiteralCodeRemainsLiteral(_ raw: Bool) throws {
        let brush = try #require(MarkdownBrush(sampling: selection("**sample**", "sample", raw)))
        for text in ["`literal\nword example`", "``literal\r\nword\r\nliteral``", "`word\nexample`",
                     "Use `C:\\` and `multi\nword` and `D:\\`."] {
            let target = try selection(text, "word", raw)
            #expect(brush.plan(for: target).change == nil)
            #expect(target.chooseCallout(.tip).change == nil)
        }
        let separate = try selection("`literal\n\nword example`", "word", raw)
        #expect(brush.plan(for: separate).change != nil)
    }

    @MainActor @Test func aBrushCancelsOnTypingSwitchingModeAndLosingTheView() throws {
        _ = NSApplication.shared
        let text = "**Source** and destination"
        let brush = try #require(MarkdownBrush(sampling: selection(text, "Source", false)))
        let editor = MarkdownTabEditor()
        editor.acceptsEdit = { _ in true }
        editor.sync(path: path, text: text, sourceMode: false)
        let view = editor.textView
        let id = UUID()
        view.setSelectedRange((text as NSString).range(of: "Source"))
        view.beginPaint(brush)
        #expect(!ToolbarState(tab: id, view: view).canApply)
        view.setSelectedRange((text as NSString).range(of: "destination"))
        #expect(ToolbarState(tab: id, view: view).canApply)
        #expect(editor.source == text)
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(view.brush == nil)
        view.beginPaint(brush)
        editor.sync(path: path, text: text, sourceMode: true)
        #expect(view.brush == nil)
        view.beginPaint(brush)
        view.insertText("Word", replacementRange: view.selectedRange())
        #expect(view.brush == nil)
        #expect(editor.source == "**Source** and Word")
        #expect(ToolbarState(tab: id, view: view).undo != nil)
        view.undo(nil)
        #expect(editor.source == text)
        #expect(ToolbarState(tab: id, view: view).redo != nil)
        view.beginPaint(brush)
        editor.releaseCallbacks()
        #expect(view.brush == nil)
        #expect(view.paintSelection == nil)
    }
}
