import AppKit
import FolioWeftCore
import Foundation
import PDFKit
import Testing
@testable import FolioWeft

@MainActor
struct PassageNavigationTests {
    private let anchor = VaultPath("Reading checklist.md")!
    private let note = VaultPath("Two citations.md")!
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!

    @Test func aReplacedPDFRevokesTheAlreadyDisplayedJSONBeforeExport() async throws {
        struct Mock: LocalModelProvider {
            let modelID = "local-mock"
            let budget = ModelContextBudget(contextTokens: 4096)
            func complete(_ request: PreparedModelRequest) async throws -> String { "Test response" }
        }
        try await withSession { session in
            let capture = VaultPath("Inbox/The sampling window.md")!
            let service = try ExplanationService(root: session.root, model: Mock())
            let pair = try service.selection(first: capture, second: anchor)
            let request = try service.prepare(question: ExplanationService.compareUseQuestion, for: pair)
            _ = try await service.explain(request)
            let displayed = try #require(await request.lastAttemptedRequest)
            let inspection = ModelRequestInspection(request: displayed, reread: { await request.lastAttemptedRequest },
                                                    isCurrent: { true })
            #expect(await inspection.authorized())
            let url = session.root.appending(path: pdf.value)
            try (Data(contentsOf: url) + Data("\n% new bytes\n".utf8)).write(to: url, options: .atomic)
            #expect(await !inspection.authorized())
        }
    }

    @Test func returnBeforeThePDFSearchCompletesStillOpensTheMatch() async throws {
        try await withSession { session in
            let search = session.librarySearch
            search.query = "recording"
            let old = search.request
            #expect(search.submit() == nil)
            search.pagesAvailable(finishing: true)
            #expect(search.request == old)
            let row = await search.load(search.request)
            #expect(row?.path == pdf)
            #expect(await search.load(search.request) == nil)
        }
    }

    private func withSession(prepare: (URL) throws -> Void = { _ in },
                             _ check: (VaultSession) async throws -> Void) async throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Examples/Reading Vault")
        let folder = files.temporaryDirectory.appending(path: "PassageNavigation-\(UUID())")
        let root = folder.appending(path: "Vault")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        try files.copyItem(at: fixture, to: root)
        try Data().write(to: root.appending(path: ".folioweft/disposable"))
        try prepare(root)
        let session = try await VaultSession.open(root: root, model: nil, historyDirectory: folder.appending(path: "History"))
        defer { session.stopRefreshing() }
        await session.waitForPDFSearch()
        try await check(session)
    }

    @Test(arguments: [false, true])
    func passageOverridesTheOpenTabsPageAndUncitedProseClearsIt(discovery: Bool) async throws {
        let text = """
        Opening 🐚 [Shore](Sources/Field%20Reading%20Notes.pdf#page=1)

        Sediment levels varied.

        Bathymetry at the inlet. [Inlet](Sources/Field%20Reading%20Notes.pdf#page=2)
        """
        try await withSession(prepare: { try Data(text.utf8).write(to: $0.appending(path: note.value)) }) { session in
            let target = try #require(session.graph.node(at: note))
            try #require(target.page == 1 && session.tabID(for: note) == nil)
            var tab: UUID?

            // First open the note, then repeat with the tab parked on its primary page.
            for term in ["Bathymetry", "Bathymetry", "Sediment"] {
                session.selectTab(anchor)
                let location: PassageLocation
                if discovery {
                    let result = try await session.discover(.words(term), for: anchor)
                    let match = try #require(result.evidence.matches.first { $0.path == note })
                    location = try #require(match.location)
                    try #require(session.openMatch(match))
                } else {
                    let search = session.librarySearch
                    search.query = term
                    await search.load(search.request)
                    let row = try #require(search.rows.first { $0.path == note })
                    location = try #require(row.location)
                    try #require(search.open(row.node, from: search.request, using: session.openSearchResult))
                }
                #expect(session.activeTabPath == note)
                let opened = try #require(session.tabID(for: note))
                if let tab { #expect(opened == tab) }
                let range = try #require(location.range.flatMap { Range($0, in: text) })
                #expect(text[range].contains(term))
                if term == "Bathymetry" {
                    #expect(location.page?.number == 2 && !location.ambiguous)
                    #expect(session.reader.source == pdf && session.reader.page == 2)
                    #expect(session.error == nil)
                    if tab == nil {
                        tab = opened
                        session.reader.go(to: 1)
                        try #require(session.reader.page == 1)
                    }
                } else {
                    #expect(location.pageIssue == nil && location.page == nil)
                    #expect(session.reader.source == nil)
                    #expect(session.error == nil)
                }
            }
        }
    }

    @Test func selectionLinksOpenTheirPageAndBrokenLinksNeverBorrowAnotherPage() async throws {
        let body = """
        Overview [Shore](Sources/Field%20Reading%20Notes.pdf#page=1)

        Erosion [Wrong](Sources/Missing.pdf#page=2)

        Tributary [[Missing.pdf#page=2|Lost reference]]

        Sounding [[Field Reading Notes.pdf#page=2&selection=1,2,3,4|Depth]]

        Shoreline [Sand](Sources/Field%20Reading%20Notes.pdf#page=0)
        """
        try await withSession(prepare: { try Data(body.utf8).write(to: $0.appending(path: note.value)) }) { session in
            for term in ["Sounding", "Erosion", "Tributary", "Shoreline", "Overview"] {
                session.error = nil
                let search = session.librarySearch
                search.query = term
                await search.load(search.request)
                let row = try #require(search.rows.first { $0.path == note })
                try #require(session.openSearchResult(row.node, at: row.location))
                if term == "Overview" || term == "Sounding" {
                    #expect(session.reader.source == pdf)
                    #expect(session.reader.page == (term == "Sounding" ? 2 : 1))
                    #expect(session.error == nil)
                } else {
                    #expect(row.location?.pageIssue == .unresolved && session.reader.source == nil)
                    #expect(session.error?.contains("citation") == true)
                }
            }
        }
    }

    @Test func stalePDFHitLeavesTheDraftAndMountedPageIntact() async throws {
        try await withSession { session in
            let search = session.librarySearch
            search.query = "Recording"
            await search.load(search.request)
            let row = try #require(search.rows.first { $0.path == pdf })
            try #require(row.location?.page?.number == 2)
            session.editorText += "\nUnsaved observation"
            try #require(session.isDirty(anchor))
            let drafts = session.pendingDrafts
            try #require(search.open(row.node, from: search.request, using: session.openSearchResult))
            #expect(session.reader.source == pdf && session.reader.page == 2)
            #expect(session.reader.currentSelection == nil)
            let shown = try #require(session.reader.document)
            session.reader.go(to: 1)
            try #require(session.reader.page == 1)

            // Same readable pages, different file fingerprint.
            let url = session.root.appending(path: pdf.value)
            let replacement = try Data(contentsOf: url) + Data("\n% Another edition\n".utf8)
            try replacement.write(to: url, options: .atomic)
            try #require(PDFDocument(url: url)?.pageCount == 2)
            #expect(!search.open(row.node, from: search.request, using: session.openSearchResult))
            #expect(session.error != nil)
            #expect(session.reader.document === shown && session.reader.page == 1)
            #expect(session.activeTabPath == anchor && session.pendingDrafts == drafts)
        }
    }

    @Test func finderRenameWarnsAtOpenAndDefersHardLinkedCitationRepair() async throws {
        let files = FileManager.default
        let renamed = VaultPath("Sources/Fieldwork.pdf")!
        let text = Data("[[Field Reading Notes.pdf#page=2]]".utf8)
        try await withSession(prepare: { root in
            let file = root.appending(path: note.value)
            try text.write(to: file)
            try files.linkItem(at: file, to: root.appending(path: "Alias.txt"))
            try files.moveItem(at: root.appending(path: pdf.value), to: root.appending(path: renamed.value))
        }) { session in
            let file = session.root.appending(path: note.value)
            let alias = session.root.appending(path: "Alias.txt")
            #expect(session.error == VaultTransactionError.hardLinked(note).localizedDescription)
            #expect(try Data(contentsOf: file) == text)
            #expect(try Data(contentsOf: alias) == text)

            try text.write(to: alias, options: .atomic)
            session.error = nil
            await session.refresh()
            #expect(session.error == nil)
            #expect(session.graph.pdfReferences(to: renamed, page: 2).links.contains { $0.note.path == note })
            #expect(try Data(contentsOf: alias) == text)
        }
    }
}
