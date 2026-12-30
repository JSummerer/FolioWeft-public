import AppKit
@testable import FolioWeftCore
import Foundation
import PDFKit
import Testing
@testable import FolioWeft

@MainActor
struct PDFReaderTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!

    private var example: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault")
    }

    private func fixture() throws -> Data {
        try Data(contentsOf: example.appendingPathComponent(source.value))
    }

    private func withVault(_ use: (URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ReaderTests-\(UUID())")
        try files.copyItem(at: example, to: root)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        try await use(root)
    }

    @Test func returningFromAPlainTabOrAnotherBookSavesOnlyTheSelectedPhrase() async throws {
        try await withVault { root in
            let second = VaultPath("Sources/Other.pdf")!
            try (fixture() + Data("\n% Another book".utf8)).write(to: root.appendingPathComponent(second.value))
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            let anchor = try #require(session.activeTabPath)
            let other = try #require(session.graph.node(at: VaultPath("Projects/Talk/Opening outline.md")!))
            try #require(session.open(other))
            session.selectTab(anchor)
            try #require(session.open(try #require(session.graph.node(at: source)), page: 1))
            let view = session.reader.view
            view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
            let range = NSRange(location: 0, length: 10)
            let selection = try #require(session.reader.document?.page(at: 0)?.selection(for: range))
            let phrase = try #require(selection.string)
            view.setCurrentSelection(selection, animate: false)
            session.captureReason = "One phrase"

            session.selectTab(other.path)
            #expect(session.reader.source == nil && session.reader.currentSelection == nil)
            session.selectTab(anchor)
            #expect(session.reader.currentSelection?.string == phrase)
            session.selectTab(other.path)
            try #require(session.open(try #require(session.graph.node(at: second)), page: 2))
            #expect(session.reader.currentSelection == nil)
            session.selectTab(anchor)
            let passage = try session.reader.passage(selection: session.reader.currentSelection)
            #expect(passage.source == source && passage.page == 1 && passage.range == range)
            #expect(passage.quote == phrase && session.captureReason == "One phrase")
            session.capture()
            #expect(session.activeNote?.quote == phrase.trimmingCharacters(in: .whitespacesAndNewlines))
            await session.refresh()
            let evidence = try await session.verifyCurrentQuote()
            #expect(evidence?.edition == .unchanged && evidence?.match == .located && evidence?.range == range)
            let citation = try #require(session.activeNote?.primaryCitation)
            let mount = session.reader.mountID
            let annotated = try #require(PDFDocument(data: try fixture()))
            let page = try #require(annotated.page(at: 0))
            let annotation = PDFAnnotation(bounds: NSRect(x: 25, y: 25, width: 15, height: 15),
                                           forType: .text, withProperties: nil)
            annotation.contents = "A marginal comment."
            page.addAnnotation(annotation)
            let edited = try #require(annotated.dataRepresentation())
            try edited.write(to: root.appendingPathComponent(source.value), options: .atomic)
            session.openCitation(citation)
            #expect(mount != session.reader.mountID)
            let changed = try await session.verifyCurrentQuote()
            #expect(changed?.edition == .changed && changed?.match == .located)
            #expect(changed?.capturedSHA256 == evidence?.capturedSHA256)
            #expect(changed?.currentSHA256 != evidence?.currentSHA256)
            #expect(session.reader.currentSelection == nil)
        }
    }

    @Test(arguments: [false, true])
    func dirtyPassageWarnsWhenItsPDFChanges(blind: Bool) async throws {
        try await withVault { root in
            let writer = try VaultWriter(root: root, chooseBlind: { blind })
            let path = try writer.capture(source: source, page: 2, quote: "Recording", reason: "", capturedWith: nil)
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            try #require(session.open(try #require(session.graph.node(at: path))))
            try #require(session.reader.source == source)
            session.editorText += "\nMy unsaved comment."
            let draft = session.editorText
            await session.refresh()
            #expect(session.error == nil)
            let changed = try fixture() + Data("\n% another edition".utf8)
            try changed.write(to: root.appending(path: source.value), options: .atomic)
            await session.refresh()
            #expect(session.error == "The PDF changed on disk. Check the passage against the new PDF before saving.")
            #expect(session.quotePage == nil)
            #expect(session.isDirty(path) && session.editorText == draft)
            session.error = nil
            await session.refresh()
            #expect(session.error == nil)
        }
    }

    @Test func aReplacedBookIsRecheckedForBothActiveAndDormantCaptures() async throws {
        try await withVault { root in
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            let home = try #require(session.activeTabPath)
            let path = VaultPath("Inbox/The sampling window.md")!
            try #require(session.open(try #require(session.graph.node(at: path))))
            let file = root.appendingPathComponent(source.value)
            let view = session.reader.view
            view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
            for inactive in [false, true] {
                let selection = try #require(session.reader.document?.page(at: 1)?.selection(for: NSRange(location: 0, length: 10)))
                view.setCurrentSelection(selection, animate: false)
                if inactive { session.selectTab(home) }
                let changed = try fixture() + Data("\n% new file \(inactive)".utf8)
                try changed.write(to: file, options: .atomic)
                session.selectTab(path)
                let status = try #require(try await session.verifyCurrentQuote())
                #expect(status.currentSHA256 == SourceObservation(path: source, bytes: changed).sha256)
                #expect(session.reader.needsPageConfirmation)
                #expect(throws: ReaderError.self) { try session.reader.passage(selection: nil) }
            }
        }
    }

    // withVault creates its copy on the temporary volume. Only test aliases where they resolve.
    private nonisolated static var citations: [String] {
        let volume = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return volume?.volumeSupportsCaseSensitiveNames == true ? ["Paper.pdf"] : ["Paper.pdf", "paper.pdf"]
    }

    private func withSelectedPhrase(cited: String, _ use: (VaultSession, VaultPath) async throws -> Void) async throws {
        try await withVault { root in
            try fixture().write(to: root.appendingPathComponent("Sources/Paper.pdf"))
            let note = VaultPath("Projects/Cites.md")!
            try Data("# Cites\n\nSee [p. 1](../Sources/\(cited)#page=1).\n".utf8).write(to: root.appendingPathComponent(note.value))
            let session = try await VaultSession.open(root: root, model: nil)
            defer { session.stopRefreshing() }
            try #require(session.open(try #require(session.graph.node(at: note))))
            session.reader.view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
            let selection = try #require(session.reader.document?.page(at: 0)?.selection(for: NSRange(location: 0, length: 10)))
            session.reader.view.setCurrentSelection(selection, animate: false)
            let phrase = try #require(selection.string)
            try await use(session, note)
            #expect(try session.reader.passage(selection: nil).quote == phrase)
        }
    }

    /// Without its selection, Save would take the whole page.
    @Test(arguments: PDFReaderTests.citations, ["New.pdf", "PAPER.pdf"])
    func aSelectionSurvivesTheRenameOfItsPDF(cited: String, name: String) async throws {
        try await withSelectedPhrase(cited: cited) { session, _ in
            session.renameCurrentPDF(to: name)
            #expect(session.error == nil && session.reader.source == VaultPath("Sources/\(name)"))
            await session.refresh()
            #expect(session.reader.source == VaultPath("Sources/\(name)"))
        }
    }

    @Test(arguments: PDFReaderTests.citations)
    func aSelectionIsStillThereBackFromItsCapture(cited: String) async throws {
        try await withSelectedPhrase(cited: cited) { session, note in
            session.capture()
            await session.refresh()
            try #require(session.error == nil && session.activeTabPath != note)
            session.selectTab(note)
            await session.refresh()
            #expect(session.activeTabPath == note)
        }
    }

    @Test func persistedSelectionRequiresTheSameEditionPageRangesAndDigest() async throws {
        try await withVault { root in
            let files = try VaultTransaction(root: root)
            let workspace = WorkspaceReader(files: files)
            try workspace.open(source, page: 2)
            let view = workspace.pdf.view
            view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
            let range = NSRange(location: 50, length: 20)
            let selection = try #require(workspace.pdf.document?.page(at: 1)?.selection(for: range))
            let text = try #require(selection.string)
            view.setCurrentSelection(selection, animate: false)
            let data = try JSONEncoder().encode(try #require(workspace.placement))
            #expect(data.range(of: Data(text.utf8)) == nil)
            let saved = try JSONDecoder().decode(ReaderPlacement.self, from: data)
            #expect(saved.selection?.ranges == [range])
            let reopened = WorkspaceReader(files: files)
            try reopened.restore(saved, fallbackToFirstPage: false, switchingTabs: true)
            #expect(try reopened.pdf.passage(selection: reopened.pdf.currentSelection).quote == text)
            #expect(reopened.pdf.view.currentSelection?.string == text)
            reopened.pdf.view.clearSelection()
            #expect(reopened.placement?.selection == nil)

            var stale = saved
            stale.selection = .init(ranges: [NSRange(location: 51, length: 20)], digest: try #require(saved.selection?.digest))
            try reopened.restore(stale, fallbackToFirstPage: false, switchingTabs: true)
            #expect(reopened.pdf.needsPageConfirmation && reopened.pdf.currentSelection == nil)
            #expect(throws: ReaderError.self) { try reopened.pdf.passage(selection: nil) }
            let page = try reopened.pdf.passage(selection: nil, confirmingWholePage: true)
            #expect(page.quote == reopened.pdf.document?.page(at: 1)?.string)
            reopened.pdf.go(to: 1)
            #expect(!reopened.pdf.needsPageConfirmation && reopened.placement?.selection == nil)

            try workspace.restore(nil, fallbackToFirstPage: false, switchingTabs: true)
            try (fixture() + Data("\n% changed".utf8)).write(to: root.appendingPathComponent(source.value))
            try workspace.restore(saved, fallbackToFirstPage: false, switchingTabs: true)
            #expect(workspace.pdf.source == nil)
            #expect(throws: ReaderError.self) { try workspace.pdf.passage(selection: nil) }
            try workspace.restore(saved, fallbackToFirstPage: false, switchingTabs: false)
            #expect(workspace.pdf.needsPageConfirmation)
            #expect(throws: ReaderError.self) { try workspace.pdf.passage(selection: nil) }
        }
    }

    @Test func pageHighlightsNeverBecomeTheCaptureSelection() throws {
        _ = NSApplication.shared
        let reader = PDFReader()
        try reader.open(source, bytes: fixture(), page: 2)
        let view = reader.view
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 630)
        let page = try #require(reader.document?.page(at: 1))
        reader.highlightSearch(terms: ["recording"])
        #expect(view.highlightedSelections?.first?.string?.lowercased() == "recording")
        #expect(reader.currentSelection == nil)
        let selection = try #require(page.selection(for: NSRange(location: 0, length: 10)))
        view.setCurrentSelection(selection, animate: false)
        let range = NSRange(location: 50, length: 10)
        #expect(reader.highlightQuote(range: range))
        #expect(view.highlightedSelections?.first?.string == page.selection(for: range)?.string)
        #expect(try reader.passage(selection: reader.currentSelection).quote == selection.string)
        #expect(!reader.highlightQuote(range: NSRange(location: NSNotFound, length: 12)))
        reader.go(to: 1)
        #expect(view.highlightedSelections?.isEmpty != false && reader.currentSelection == nil)
    }

    @Test func aHiddenPageCannotBeCapturedAndOnlyResumesForTheSameFile() throws {
        let reader = PDFReader()
        let bytes = try fixture()
        try reader.open(source, bytes: bytes, page: 2)
        let document = try #require(reader.document)
        let selection = try #require(document.page(at: 1)?.selection(for: NSRange(location: 0, length: 10)))
        reader.hide()
        reader.go(to: 2)
        #expect(reader.source == nil && reader.bytes == nil && reader.digest == nil)
        #expect(reader.document == nil && reader.pageCount == 0 && reader.page == 1)
        #expect(throws: ReaderError.self) { try reader.passage(selection: selection) }
        try reader.open(source, bytes: bytes, page: 2)
        #expect(reader.document === document && reader.page == 2)

        reader.hide()
        let changed = bytes + Data("\n% revised edition\n".utf8)
        try reader.open(source, bytes: changed, page: 2)
        let replacement = try #require(reader.document)
        #expect(replacement !== document)
        #expect(reader.digest == SourceObservation(path: source, bytes: changed).sha256)
        #expect(throws: ReaderError.self) { try reader.passage(selection: selection) }

        reader.hide()
        let copy = VaultPath("Sources/Copy.pdf")!
        try reader.open(copy, bytes: changed, page: 2)
        let copied = try #require(reader.document)
        #expect(copied !== replacement)
        reader.clear()
        try reader.open(copy, bytes: changed, page: 2)
        #expect(reader.document !== copied)
    }

    @Test func checkingAnAdvertisedPageLeavesTheCurrentReaderAloneUntilShown() throws {
        let reader = PDFReader()
        let bytes = try fixture()
        try reader.open(source, bytes: bytes, page: 2)
        let original = try #require(reader.document)
        #expect(throws: ReaderError.self) { try reader.prepare(source, bytes: bytes, page: 0) }
        #expect(throws: ReaderError.self) { try reader.prepare(source, bytes: Data(), page: 1) }
        let next = try reader.prepare(source, bytes: bytes, page: 99, fallbackToFirstPage: true)
        #expect(reader.document === original && reader.page == 2)
        reader.show(next)
        #expect(reader.document === original && reader.page == 1)
    }
}
