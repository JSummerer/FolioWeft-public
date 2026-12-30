import AppKit
import FolioWeftCore
import Foundation
import PDFKit
import Testing
@testable import FolioWeft

/// Everyday sequences that used to lose a selection, a reason or a text.
@MainActor
struct LostWorkTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!

    private func withVault(_ use: (URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault")
        let root = files.temporaryDirectory.appendingPathComponent("LostWork-\(UUID())")
        try files.copyItem(at: example, to: root)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        try await use(root)
    }

    private func select(_ range: NSRange, page: Int, in session: VaultSession) throws -> String {
        let view = session.reader.view
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
        let selection = try #require(session.reader.document?.page(at: page - 1)?.selection(for: range))
        view.setCurrentSelection(selection, animate: false)
        return try #require(selection.string)
    }

    @Test func backBringsTheLatestSelectionOfAPage() async throws {
        try await withVault { root in
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            let book = try #require(session.graph.node(at: source))
            try #require(session.open(book, page: 1))
            try #require(session.open(book, page: 2))
            session.reader.go(to: 1)
            let phrase = try select(NSRange(location: 0, length: 10), page: 1, in: session)
            try #require(session.open(book, page: 2))
            session.navigate(.back)
            #expect(session.reader.page == 1)
            #expect(try session.reader.passage(selection: nil).quote == phrase)
        }
    }

    @Test(arguments: [false, true])
    func aSearchResultBringsItsOwnSelection(afterRename: Bool) async throws {
        try await withVault { root in
            let first = VaultPath("Notes/First.md")!, second = VaultPath("Notes/Second.md")!
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Notes"), withIntermediateDirectories: true)
            for note in [first, second] {
                try Data("[p. 1](../Sources/Field%20Reading%20Notes.pdf#page=1)\n".utf8).write(to: root.appendingPathComponent(note.value))
            }
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            @MainActor func node(_ path: VaultPath) throws -> IndexedNode { try #require(session.graph.node(at: path)) }
            try #require(session.openSearchResult(try node(second)))
            // The first passage enters the book in the catalog.
            try #require(session.reasonLocation?.sourceID != nil)
            let own = try select(NSRange(location: 20, length: 12), page: 1, in: session)
            session.captureReason = "For the second note"
            try #require(session.openSearchResult(try node(first)))
            _ = try select(NSRange(location: 0, length: 10), page: 1, in: session)
            if afterRename { session.renameCurrentPDF(to: "Renamed") }
            try #require(session.openSearchResult(try node(second)))
            #expect(session.captureReason == "For the second note")
            #expect(try session.reader.passage(selection: nil).quote == own)

            // Source uses jumps between open notes in the same way.
            let other = try select(NSRange(location: 40, length: 9), page: 1, in: session)
            let place = ReviewedPlace(note: first, revision: try node(first).revision, place: nil,
                                      pdf: try #require(session.reader.source), page: 1, digest: try #require(session.reader.digest))
            try session.showReviewedPlace(place)
            #expect(session.activeTabPath == first)
            #expect(try session.reader.passage(selection: nil).quote != other)
        }
    }

    /// The first rename or passage enters the PDF in the catalog. A reason that waits on another page has to follow.
    @Test(arguments: [false, true])
    func aWaitingReasonFollowsItsPDFIntoTheCatalog(renaming: Bool) async throws {
        try await withVault { root in
            let added = VaultPath("Sources/Added in Finder.pdf")!
            try (Data(contentsOf: root.appendingPathComponent(source.value)) + Data("\n% Another book".utf8))
                .write(to: root.appendingPathComponent(added.value))
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            let tab = session.activeTabPath
            try #require(session.open(try #require(session.graph.node(at: added)), page: 1))
            try #require(session.reasonLocation?.unregisteredPath == added)
            session.captureReason = "For my talk"
            if renaming {
                session.renameCurrentPDF(to: "Renamed")
                #expect(session.reader.source?.name == "Renamed.pdf")
            } else {
                session.reader.go(to: 2)
                session.capture()
                await session.refresh()
                session.selectTab(try #require(tab))
                session.reader.go(to: 1)
            }
            #expect(session.error == nil)
            #expect(session.reasonLocation?.sourceID != nil)
            #expect(session.captureReason == "For my talk")
        }
    }

    @Test func firstCaptureFollowsFinderRename() async throws {
        try await withVault { root in
            let added = VaultPath("Sources/Added.pdf")!, renamed = VaultPath("Sources/Renamed.pdf")!
            let file = root.appending(path: added.value)
            try (Data(contentsOf: root.appending(path: source.value)) + Data("\n% Another book".utf8)).write(to: file)
            let note = VaultPath("Plain.md")!
            try Data("No ID or links.".utf8).write(to: root.appending(path: note.value))
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            try #require(session.open(try #require(session.graph.node(at: note))))
            try #require(session.open(try #require(session.graph.node(at: added)), page: 2))
            try #require(session.reasonLocation?.unregisteredPath == added)
            let range = NSRange(location: 20, length: 12)
            let phrase = try select(range, page: 2, in: session)
            session.capture()
            try #require(session.activeNote?.metadata.isPassage == true)
            await session.refresh()
            await session.filing.preparation?.value
            try FileManager.default.moveItem(at: file, to: root.appending(path: renamed.value))
            await session.refresh()
            try #require(session.reader.source == renamed)
            let registered = try #require(session.reasonLocation?.sourceID)
            #expect(session.navigationTarget(.back)?.reader?.location.sourceID == registered)
            session.selectTab(note)
            #expect(session.activeTabPath == note)
            #expect(session.error == nil)
            #expect(session.reader.source == renamed && session.reader.page == 2)
            #expect(session.reader.currentSelection?.string == phrase)
            #expect(try session.reader.passage(selection: nil).range == range)
        }
    }

    /// Other tabs and Back know such a PDF by its name only.
    @Test(arguments: ["tab", "search", "back", "refresh"])
    func anUnregisteredPDFIsFoundAfterItsRename(way: String) async throws {
        try await withVault { root in
            let added = VaultPath("Sources/Added.pdf")!, first = VaultPath("Notes/First.md")!, second = VaultPath("Notes/Second.md")!
            try (Data(contentsOf: root.appendingPathComponent(source.value)) + Data("\n% Another book".utf8))
                .write(to: root.appendingPathComponent(added.value))
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Notes"), withIntermediateDirectories: true)
            for note in [first, second] {
                try Data("[p. 1](../Sources/Added.pdf#page=1)\n".utf8).write(to: root.appendingPathComponent(note.value))
            }
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            @MainActor func node(_ path: VaultPath) throws -> IndexedNode { try #require(session.graph.node(at: path)) }
            try #require(session.openSearchResult(try node(first)))
            try #require(session.reasonLocation?.unregisteredPath == added)
            let phrase = try select(NSRange(location: 20, length: 12), page: 1, in: session)
            if way != "refresh" { try #require(session.openSearchResult(try node(second))) }
            session.renameCurrentPDF(to: "Renamed")
            switch way {
            case "tab": session.selectTab(first)
            case "search": try #require(session.openSearchResult(try node(first)))
            case "refresh": await session.refresh()
            default: session.navigate(.back)
            }
            #expect(session.activeTabPath == first && session.error == nil)
            #expect(session.reader.source?.name == "Renamed.pdf")
            #expect(try session.reader.passage(selection: nil).quote == phrase)
        }
    }

    /// Quit relies on the answer and then drops the recovery drafts.
    @Test func saveAllDoesNotCallItDoneWhenAnotherOpenNoteHasVanished() async throws {
        try await withVault { root in
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            let first = VaultPath("Reading checklist.md")!, second = VaultPath("Projects/Talk/Opening outline.md")!
            try #require(session.open(try #require(session.graph.node(at: second))))
            try #require(session.open(try #require(session.graph.node(at: first))))
            session.editorText += "\nOne more line.\n"
            try FileManager.default.removeItem(at: root.appendingPathComponent(second.value))
            #expect(!session.saveAllEditors())
            #expect(try String(contentsOf: root.appendingPathComponent(first.value), encoding: .utf8).hasSuffix("One more line.\n"))
            #expect(session.hasUnsavedChanges && session.isDirty(second))
            #expect(session.activeTabPath == second)
            #expect(session.error?.contains("Opening outline") == true)
        }
    }
}
