import AppKit
import FolioWeftCore
import Foundation
import Testing
@testable import FolioWeft

@MainActor
struct SearchAndTabsTests {
    private func withSession(_ files: [String: String], _ use: (VaultSession) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SearchAndTabs-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".folioweft"), withIntermediateDirectories: true)
        try Data().write(to: vault.appendingPathComponent(".folioweft/disposable"))
        for (name, text) in files { try Data(text.utf8).write(to: vault.appendingPathComponent(name)) }
        let session = try await VaultSession.open(root: vault, model: nil, historyDirectory: root.appendingPathComponent("History"))
        defer { session.stopRefreshing() }
        try await use(session)
    }

    @Test(arguments: [false, true])
    func findRefreshesMatchesAfterAnExternalRewrite(hasDraft: Bool) async throws {
        try await withWorkspaceCopy { fixture in
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let path = try #require(session.activeTabPath), tab = try #require(session.tabID(for: path))
            _ = NSApplication.shared
            let host = MarkdownEditorHost()
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [], backing: .buffered, defer: true)
            window.contentView = host
            defer { host.releaseEditor(); window.contentView = nil }
            @MainActor func display() {
                host.display(MarkdownEditor(id: tab, path: path, text: session.editorText, sourceMode: false,
                    focus: nil, textChanged: { session.edit($0, at: path, tab: tab) }, follow: { _ in },
                    connection: writing.main, isCurrent: { session.editorText.sameUTF8($0) }))
            }
            if hasDraft { session.editorText += "\nUnsaved changes" }
            display()
            writing.main.find(in: tab)
            let query = "neighboring"
            writing.main.findQuery = query
            try #require(writing.main.navigation?.results(query).count == 1)
            try Data("Revised wording".utf8).write(to: fixture.root.appending(path: path.value), options: .atomic)
            await session.refresh()
            if hasDraft {
                #expect(writing.main.navigation?.results("Unsaved").count == 1)
                try #require(session.reloadEditor())
            }
            display()
            try #require(session.editorText == "Revised wording" && session.tabID(for: path) == tab)
            let search = try #require(writing.main.navigation)
            #expect(writing.main.findQuery == query)
            #expect(search.results(query).isEmpty)
            #expect(search.results("Revised").count == 1)
        }
    }

    /// The match can be pages away from where the note opens.
    @Test func aSearchResultScrollsToItsParagraph() async throws {
        try await withWorkspaceCopy { fixture in
            let filler = (1...80).map { "Paragraph \($0) about something else.\n\n" }.joined()
            try Data(("The estuary at the start.\n\n" + filler + "The estuary at the end.\n").utf8)
                .write(to: fixture.root.appending(path: "Long.md"))
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let search = session.librarySearch
            search.query = "estuary"
            _ = await search.load(search.request)
            let match = try #require(search.rows.first), hit = try #require(match.hits.last)
            try #require(match.hits.count == 2)
            // This is what the search list does with a click.
            try #require(session.open(match.node))
            let tab = try #require(session.tabID(for: match.path))
            writing.main.navigation = NoteNavigation(tab: tab, projection: MarkdownProjection(session.editorText, at: match.path, sourceMode: false),
                                                     sourceMode: false, caret: 0)
            try #require(session.openSearchResult(match.node, at: hit.location))
            // Find in Note would keep the editor from going there.
            #expect(writing.main.navigation == nil)
            writing.main.focus(tab)
            #expect(writing.main.linkFocus?.paragraph == hit.location.range)
            // The next click replaces a place that was never shown.
            try #require(session.open(match.node))
            writing.main.focus(tab)
            #expect(writing.main.linkFocus?.tabID == tab && writing.main.linkFocus?.paragraph == nil)
        }
    }

    /// Keep a normal page snippet intact. A match far into a long note still has to be visible.
    @Test func aSearchRowShowsTheMatch() async throws {
        let page = "FIELD READING NOTES Recording what a reader can verify For each observation, record the sampling window"
        #expect(LibraryRow.preview(page, showing: ["sampling"]) == page)
        #expect(LibraryRow.preview(page, showing: ["sampling"], pdfTitle: "Field Reading Notes") == page)
        #expect(LibraryRow.preview("FIELD READING NOTES\n\nA talk.", showing: ["talk"],
                                   pdfTitle: "Field reading notes") == "A talk.")
        #expect(LibraryRow.preview("FIELD READING NOTES II\nA talk.", showing: ["talk"],
                                   pdfTitle: "Field reading notes") == "FIELD READING NOTES II A talk.")
        #expect(LibraryRow.preview("NOTES\n  ", showing: ["notes"], pdfTitle: "Notes") == "NOTES")
        #expect(LibraryRow.preview("…" + page, showing: ["sampl"]) == "…" + page)
        #expect(LibraryRow.preview("For each observation,\n record the sampling window", showing: ["sampling"])
            == "For each observation, record the sampling window")
        #expect(LibraryRow.preview(page, showing: ["absent"]) == page)
        #expect(LibraryRow.preview(page, showing: []) == page)
        #expect(LibraryRow.preview(String(repeating: "long ", count: 200) + "estuary", showing: ["estuary"]).hasSuffix("estuary"))
        #expect(LibraryRow.preview(String(repeating: "x", count: 160) + " estuary", showing: ["estuary"]) == "…estuary")

        try await withSession([:]) { session in
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "A thought\n\n" + String(repeating: "Something else entirely. ", count: 80) + "Then the estuary."
            try #require(session.saveQuickCapture())
            await session.refresh()
            session.librarySearch.query = "estuary"
            _ = await session.librarySearch.load(session.librarySearch.request)
            let match = try #require(session.librarySearch.rows.first)
            #expect(match.node.isTextCapture && match.excerpt?.contains("estuary") == true)
        }
    }

    /// A link in Quick Edit can lead to a heading of the note behind the graph.
    @Test func leavingTheGraphKeepsTheHeadingALinkAskedFor() async throws {
        try await withWorkspaceCopy { fixture in
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let tab = try #require(session.activeTabPath.flatMap(session.tabID))
            session.showGraph()
            let heading = EditorFocus(tabID: tab, fragment: "Heading")
            writing.main.linkFocus = heading
            session.revealReader()
            #expect(!session.graphTab.isSelected && writing.main.linkFocus == heading)
        }
    }

    /// The sheet hangs on the Quick Edit window and would go with it.
    @Test func returnToTabWaitsForAnOpenLinkSheet() async throws {
        try await withWorkspaceCopy { fixture in
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let path = try #require(session.activeTabPath), tab = try #require(session.tabID(for: path))
            writing.detached = tab
            let projection = MarkdownProjection(session.editorText, at: path, sourceMode: false)
            let selection = try #require(MarkdownSelection(projection: projection, visible: NSRange()))
            writing.quick.linkRequest = MarkdownSelectionRequest(tab: tab, selection: selection, sourceMode: false)
            #expect(!writing.returnToTab())
            #expect(writing.detached == tab && writing.quick.linkRequest != nil)
            writing.quick.linkRequest = nil
            #expect(writing.returnToTab() && writing.detached == nil)
        }
    }

    @Test func closingTabsSparesTheOneWithAnOpenLinkSheet() async throws {
        try await withSession(["A.md": "A", "B.md": "B", "C.md": "C"]) { session in
            let writing = WritingWindows(), paths = ["A.md", "B.md", "C.md"].map { VaultPath($0)! }
            for path in paths { try #require(session.open(try #require(session.graph.node(at: path)))) }
            let tab = try #require(session.tabID(for: paths[0]))
            writing.detached = tab
            #expect(!writing.holdsSheet(for: tab) && !writing.holdsSheet(for: nil))
            let selection = try #require(MarkdownSelection(projection: MarkdownProjection("A", at: paths[0], sourceMode: false), visible: NSRange()))
            writing.quick.linkRequest = MarkdownSelectionRequest(tab: tab, selection: selection, sourceMode: false)
            #expect(writing.holdsSheet(for: tab) && !writing.holdsSheet(for: session.tabID(for: paths[1])))
            #expect(session.closeOtherTabs(keeping: paths[2], sparing: writing.holdsSheet) == nil)
            #expect(session.tabID(for: paths[0]) == tab && session.tabID(for: paths[1]) == nil)
        }
    }

    @Test func closeOtherTabsGoesOnAfterADraft() async throws {
        try await withSession(["A.md": "A", "B.md": "B", "C.md": "C", "D.md": "D"]) { session in
            let paths = ["A.md", "B.md", "C.md", "D.md"].map { VaultPath($0)! }
            for path in paths { try #require(session.open(try #require(session.graph.node(at: path)))) }
            for path in paths[1...2] {
                session.selectTab(path)
                session.editorText += " and more"
            }
            #expect(session.closeOtherTabs(keeping: paths[0]) == paths[1])
            #expect(session.saveTab(paths[1]))
            #expect(session.closeOtherTabs(keeping: paths[0]) == paths[2])
            session.discardChangesAndCloseTab(paths[2])
            #expect(session.closeOtherTabs(keeping: paths[0]) == nil)
            #expect(session.tabPaths == [paths[0]] && session.activeTabPath == paths[0])
            #expect(try String(contentsOf: session.root.appendingPathComponent("B.md"), encoding: .utf8) == "B and more")
            #expect(try String(contentsOf: session.root.appendingPathComponent("C.md"), encoding: .utf8) == "C")
        }
    }

    /// The model and the picker never offer these two, so the note couldn't go there.
    @Test func aFolderThatCannotHoldTheNoteIsNotCreatedForIt() async throws {
        try await withSession(["A.md": "A"]) { session in
            for name in ["Sources", "Inbox"] {
                let error = #expect(throws: (any Error).self) { try session.createFolder(named: name, in: nil, forFiling: true) }
                #expect(error?.localizedDescription.contains(name) == true)
                #expect(!FileManager.default.fileExists(atPath: session.root.appendingPathComponent(name).path))
            }
            let reading = try session.createFolder(named: "Reading", in: nil, forFiling: true)
            let sources = try session.createFolder(named: "Sources", in: nil)
            #expect(reading.value == "Reading" && sources.value == "Sources")
        }
    }
}
