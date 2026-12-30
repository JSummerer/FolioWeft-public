@testable import FolioWeft
import FolioWeftCore
import Foundation
import Testing

@MainActor
struct LibrarySearchTests {
    @Test func aVisiblePriorQueryCannotOpenTheWrongPageOfTheSameFile() async throws {
        try await withWorkspaceCopy { fixture in
            let note = fixture.root.appending(path: "Survey.md")
            let text = """
            Westward at low tide. [West](Sources/Field%20Reading%20Notes.pdf#page=1)

            Eastward at high tide. [East](Sources/Field%20Reading%20Notes.pdf#page=2)
            """
            try Data(text.utf8).write(to: note)
            let session = try await fixture.open()
            defer { session.stopRefreshing() }
            let search = session.librarySearch
            search.query = "westward"
            await search.load(search.request)
            let old = try #require(search.selectedMatch)
            #expect(old.location?.page?.number == 1)
            search.query = "east"
            search.query = "eastward"
            let previous = try #require(search.previous)
            #expect(previous.rows.first?.path == old.path && previous.terms == ["westward"])
            #expect(search.rows.isEmpty && search.submit() == nil)
            let stale: (IndexedNode) -> Bool = { _ in
                Issue.record("A stale search result reached the reader.")
                return true
            }
            for id in [previous.id, search.request] {
                #expect(!search.open(old.node, from: id, using: stale))
            }
            let fresh = try #require(await search.load(search.request))
            #expect(search.previous == nil && fresh.path == old.path)
            #expect(!search.open(old.node, from: previous.id, using: stale))
            #expect(search.selectedLocation?.page?.number == 2)
            #expect(search.open(fresh, from: search.request, using: session.openSearchResult))
            #expect(session.reader.page == 2)
        }
    }

    @Test func onlyTypingCanRetainAResultAndShortWordsStillMatchExactly() async throws {
        try await withWorkspaceCopy { fixture in
            try Data("# AI\n\nOne short word".utf8).write(to: fixture.root.appending(path: "AI.md"))
            let session = try await fixture.open()
            defer { session.stopRefreshing() }
            let search = session.librarySearch
            for reset in [search.dismiss, search.invalidate, { search.filter = .savedPassages },
                          { search.addProperty(.init(name: "tags")) }] {
                search.clearFilters()
                search.query = "AI"
                await search.load(search.request)
                #expect(search.selectedMatch?.path.value == "AI.md")
                search.query = "aim"
                #expect(search.previous != nil)
                reset()
                #expect(search.previous == nil)
            }
        }
    }

    @Test func dismissingWhileWaitingForResultsCancelsAnEarlyReturn() async throws {
        try await withWorkspaceCopy { fixture in
            let session = try await fixture.open()
            defer { session.stopRefreshing() }
            let search = session.librarySearch
            search.query = "talk"
            let request = search.request
            search.move(1)
            #expect(search.submit() == nil)
            search.endNavigation()

            let destination = await search.load(request)
            #expect(destination == nil)
            try #require(search.rows.count >= 2)
            #expect(search.selection == search.rows[0].path)
            #expect(search.submit()?.path == search.rows[0].path)
        }
    }

    @Test func returnUsesTheLastSuccessfulClickAcrossPanelAndIndexChanges() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("LibrarySearch-\(UUID())", isDirectory: true)
        let metadata = root.appendingPathComponent(".folioweft", isDirectory: true)
        try files.createDirectory(at: metadata, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: metadata.appendingPathComponent("disposable"))
        for name in ["First.md", "Second.md"] {
            try Data("Tidepools".utf8).write(to: root.appendingPathComponent(name))
        }

        let session = try await VaultSession.open(root: root, model: nil)
        defer { session.stopRefreshing() }
        let search = session.librarySearch
        search.query = "Tidepools"
        let request = search.request
        await search.load(request)
        let first = try #require(search.rows.first?.node)
        let second = try #require(search.rows.dropFirst().first?.node)
        #expect(search.submit()?.path == first.path)
        try #require(search.open(second, from: request, using: session.openSearchResult))
        search.endNavigation()
        #expect(search.submit()?.path == second.path)

        search.invalidate()
        await search.load(search.request)
        #expect(search.selection == second.path)
        #expect(!search.open(first, from: request, using: session.openSearchResult))
        #expect(session.activeTabPath == second.path)

        try Data("Changed on disk".utf8).write(to: root.appendingPathComponent(first.path.value))
        #expect(!search.open(first, from: search.request, using: session.openSearchResult))
        #expect(session.activeTabPath == second.path)
        #expect(search.submit()?.path == second.path)
        search.query = "Unmatched"
        await search.load(search.request)
        #expect(search.selection == nil && search.submit() == nil)
    }
}
