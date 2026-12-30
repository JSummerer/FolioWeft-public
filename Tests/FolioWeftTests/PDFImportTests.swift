import AppKit
@testable import FolioWeft
import FolioWeftCore
import Foundation
import Testing

@MainActor
struct PDFImportTests {
    private let home = VaultPath("Home.md")!
    private let reading = VaultPath("Reading.md")!
    private let imported = VaultPath("Sources/First.pdf")!
    private let existing = VaultPath("Sources/Second.pdf")!

    private func withVault(_ use: (VaultSession, URL) async throws -> Void) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("PDFImport-\(UUID())", isDirectory: true)
        let root = folder.appendingPathComponent("Vault", isDirectory: true)
        let input = folder.appendingPathComponent(imported.name)
        try files.createDirectory(at: root.appendingPathComponent(".folioweft"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        try files.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: false)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Examples/Reading Vault/Sources/Field Reading Notes.pdf")
        try files.copyItem(at: fixture, to: input)
        try files.copyItem(at: fixture, to: root.appendingPathComponent(existing.value))
        try Data("Home".utf8).write(to: root.appendingPathComponent(home.value))
        let links = "[First](Sources/First.pdf#page=2)\n[Second](Sources/Second.pdf#page=1)"
        try Data(links.utf8).write(to: root.appendingPathComponent(reading.value))
        let session = try await VaultSession.open(root: root, model: nil)
        try #require(session.activeTabPath == home)
        try await use(session, input)
    }

    // Observe the import's own pass. Calling refresh here would hide a missing
    // publication request and exercise source reconciliation instead.
    private func settle(_ session: VaultSession) async throws {
        await session.waitForPDFImport()
        let deadline = ContinuousClock.now + .seconds(10)
        while session.isRefreshing && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!session.isRefreshing)
    }

    @Test func importOpensBeforePublicationAndDoesNotRedirectALaterVisit() async throws {
        try await withVault { session, input in
            let before = try #require(session.graph.node(at: reading))
            let homeID = try #require(session.tabID(for: home))
            try #require(before.source == existing)
            session.addPDF(input)
            #expect(session.isImportingPDF)
            await session.waitForPDFImport()
            #expect(session.isRefreshing && session.indexingEdits.contains(imported))
            #expect(session.reader.source == imported && session.reader.page == 1)
            #expect(try Data(contentsOf: input) == session.reader.bytes)
            #expect(session.graph.node(at: imported) == nil)
            session.reader.go(to: 2)
            try #require(session.open(before))
            try #require(session.reader.source == existing)
            session.reader.go(to: 2)
            session.editorText += "\nReading draft"
            session.edit("Saved at home", at: home, tab: homeID)
            try #require(session.saveAndContinueEditing(home))
            session.edit("Still typing", at: home, tab: homeID)
            let drafts = session.pendingDrafts
            try await settle(session)

            #expect(session.error == nil && session.indexingEdits.isEmpty)
            #expect(session.graph.node(at: reading)?.source == imported)
            #expect(session.graph.pdfReferences(to: imported, page: 2).links.map(\.note.path) == [reading])
            #expect(session.pendingDrafts == drafts)
            #expect(try String(contentsOf: session.root.appendingPathComponent(home.value), encoding: .utf8) == "Saved at home")
            #expect(session.activeTabPath == reading && session.reader.source == existing && session.reader.page == 2)
            session.navigate(.back)
            #expect(session.activeTabPath == home && session.reader.source == imported && session.reader.page == 2)
            session.navigate(.forward)
            #expect(session.activeTabPath == reading && session.reader.source == existing && session.reader.page == 2)
            #expect(!session.openSearchResult(before))
        }
    }

    @Test func severalPDFsAreAddedAndTheFirstOneOpens() async throws {
        try await withVault { session, input in
            let folder = input.deletingLastPathComponent()
            let broken = ["Broken.pdf", "Torn.pdf"].map(folder.appendingPathComponent)
            let last = folder.appendingPathComponent("Last.pdf")
            for file in broken { try Data("Invalid PDF".utf8).write(to: file) }
            try FileManager.default.copyItem(at: input, to: last)
            let homeID = try #require(session.tabID(for: home))
            session.edit("Saved meanwhile", at: home, tab: homeID)
            session.addPDFs([broken[0], input, broken[1], last])
            try #require(session.isImportingPDF)
            try #require(session.saveAndContinueEditing(home))
            #expect(await session.waitForPDFImport() == false, "Two of the files are missing")
            try await settle(session)
            #expect(session.reader.source == imported)
            #expect(session.graph.node(at: imported) != nil)
            #expect(session.graph.node(at: VaultPath("Sources/Last.pdf")!) != nil)
            #expect(session.graph.node(at: VaultPath("Sources/Broken.pdf")!) == nil)
            let message = try #require(session.error)
            #expect(["Broken.pdf", "Torn.pdf"].allSatisfy(message.contains) && !message.contains("Last.pdf"))
            #expect(try String(contentsOf: session.root.appendingPathComponent(home.value), encoding: .utf8) == "Saved meanwhile")
        }
    }

    @Test func importProblemsDoNotHideAFailedSaveOrAnotherMessage() async throws {
        try await withVault { session, input in
            let folder = input.deletingLastPathComponent()
            let broken = (1...4).map { folder.appendingPathComponent("Broken \($0).pdf") }
            for file in broken { try Data("Invalid PDF".utf8).write(to: file) }
            let homeID = try #require(session.tabID(for: home))
            session.edit("My draft", at: home, tab: homeID)
            session.addPDFs(broken)
            try #require(session.saveAndContinueEditing(home))
            try Data("Changed outside".utf8).write(to: session.root.appendingPathComponent(home.value))
            session.error = "Something else"
            #expect(await session.waitForPDFImport() == false)
            let lines = try #require(session.error).split(separator: "\n")
            #expect(lines.first == "Something else")
            #expect(lines.dropFirst().first?.contains("changed on disk") == true)
            #expect(lines.contains { $0.contains("Broken 1.pdf") } && lines.last == "And 2 more.")
        }
    }

    @Test func nothingIsAddedWhileAnotherVaultOpens() async throws {
        try await withVault { session, input in
            session.holdsImports = true
            #expect(!session.canAddPDFs)
            session.addPDFs([input])
            #expect(!session.isImportingPDF)
            session.holdsImports = false
            session.addPDFs([input])
            #expect(session.isImportingPDF && !session.canAddPDFs)
            try await settle(session)
            #expect(session.graph.node(at: imported) != nil)
        }
    }

    /// The text view takes drags before the window does and would insert the file's path.
    @Test func aPDFDroppedOnANoteIsAddedAndLeavesTheTextAlone() throws {
        _ = NSApplication.shared
        let editor = MarkdownTextView()
        editor.string = "A note"
        var added: [[URL]] = [], hovering = false, ready = true
        editor.pdfDrop = PDFDrop(hover: { hovering = $0 && ready; return hovering }, add: { added.append($0) })
        let first = URL(fileURLWithPath: "/tmp/A b.pdf"), second = URL(fileURLWithPath: "/tmp/C.PDF")

        let drag = Drag([first, second])
        defer { drag.pasteboard.releaseGlobally() }
        #expect(editor.draggingEntered(drag) == .copy && hovering)
        #expect(editor.draggingUpdated(drag) == .copy && editor.prepareForDragOperation(drag))
        #expect(editor.performDragOperation(drag))
        editor.concludeDragOperation(drag)
        #expect(added == [[first, second]] && !hovering)
        #expect(editor.string == "A note")

        #expect(editor.draggingEntered(drag) == .copy && hovering)
        editor.draggingExited(drag)
        #expect(!hovering)

        ready = false
        #expect(editor.draggingEntered(drag) == [] && !editor.performDragOperation(drag))
        #expect(added.count == 1 && editor.string == "A note")

        for other in [[first, URL(fileURLWithPath: "/tmp/D.txt")], [URL(string: "https://example.org/a.pdf")!]] {
            let drag = Drag(other)
            defer { drag.pasteboard.releaseGlobally() }
            #expect(PDFDrop.files(on: drag.draggingPasteboard) == nil)
        }
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let pasteboard = NSPasteboard(name: .init("PDFImport-\(UUID())"))
        init(_ urls: [URL]) {
            super.init()
            pasteboard.clearContents()
            pasteboard.writeObjects(urls.map { $0 as NSURL })
        }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .every }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    @Test func aLateImportKeepsTheNewReaderAndDoesNotInterruptTyping() async throws {
        try await withVault { session, input in
            session.addPDF(input)
            try #require(session.isImportingPDF)
            try #require(session.open(try #require(session.graph.node(at: reading))))
            session.reader.go(to: 2)
            session.editorText += "\nDo not switch me back."
            try await settle(session)
            #expect(session.activeTabPath == reading && session.reader.source == existing && session.reader.page == 2)
            #expect(session.editorText.hasSuffix("Do not switch me back."))
            #expect(session.graph.node(at: imported) != nil)
            #expect(!session.isImportingPDF && session.error == nil)
            session.navigate(.back)
            #expect(session.activeTabPath == home && session.reader.source == nil)
        }
    }

    @Test func backDuringImportKeepsForwardAndTheEarlierReadingPosition() async throws {
        try await withVault { session, input in
            session.addPDF(input)
            try #require(session.open(try #require(session.graph.node(at: reading))))
            session.reader.go(to: 2)
            session.navigate(.back)
            try #require(session.activeTabPath == home && session.reader.source == nil)
            await session.refresh()
            try await settle(session)
            #expect(session.error == nil && session.graph.node(at: reading)?.source == imported)
            #expect(session.activeTabPath == home && session.reader.source == nil)
            session.navigate(.forward)
            #expect(session.activeTabPath == reading && session.reader.source == existing && session.reader.page == 2)
            session.selectTab(home)
            session.selectTab(reading)
            #expect(session.reader.source == existing && session.reader.page == 2)
        }
    }

    @Test func failedImportAndFailedOpenHaveDifferentOutcomes() async throws {
        try await withVault { session, input in
            let bytes = try Data(contentsOf: input)
            try Data("Invalid PDF".utf8).write(to: input)
            session.addPDF(input)
            let mayLeave = await session.waitForPDFImport()
            #expect(!mayLeave)
            #expect(session.error?.contains("Couldn’t add") == true)
            #expect(!session.isRefreshing && session.indexingEdits.isEmpty)
            session.error = nil

            // Lose access between the real writer's commit and the reader's
            // first read. Restore it before the worker gets the main actor.
            try bytes.write(to: input)
            let path = try VaultWriter(root: session.root).importPDF(from: input)
            let saved = session.root.appendingPathComponent(path.value)
            try FileManager.default.removeItem(at: saved)
            session.presentImportedPDF(path, input: try VaultWriter.PDFImport(reading: input), reveal: true)
            #expect(session.error?.contains("saved to") == true)
            #expect(session.reader.source == nil && session.navigationTarget(.back) == nil)
            try bytes.write(to: saved)
            try await settle(session)
            #expect(session.graph.node(at: reading)?.source == imported)
            #expect(session.reader.source == nil && session.indexingEdits.isEmpty)
        }
    }

    @Test func saveDuringImportCommitsOnlyTheRequestedTextEvenIfThePDFFails() async throws {
        try await withVault { session, input in
            let file = session.root.appending(path: home.value)
            try Data("Invalid PDF".utf8).write(to: input)
            session.addPDF(input)
            session.editorText = "First save"
            try #require(session.saveAndContinueEditing(home))
            session.editorText = "Second save"
            try #require(session.saveAndContinueEditing(home))
            session.editorText = "Unsubmitted"
            #expect(session.isDirty(home) && session.isImportingPDF)
            try await settle(session)
            #expect(session.error?.contains("Couldn’t add") == true)
            #expect(try Data(contentsOf: file) == Data("Second save".utf8))
            #expect(session.editorText == "Unsubmitted" && session.isDirty(home))
        }
    }

    @Test func queuedSaveCannotOverwriteAnExternalEditOrFollowAClosedTab() async throws {
        try await withVault { session, input in
            let file = session.root.appending(path: home.value)
            session.addPDF(input)
            session.editorText = "Discard this"
            try #require(session.saveAndContinueEditing(home))
            session.discardChangesAndCloseTab(home)
            try #require(session.open(try #require(session.graph.node(at: home))))
            try await settle(session)
            #expect(session.editorText == "Home" && !session.isDirty(home))
            session.addPDF(input)
            session.editorText = "Protected"
            try #require(session.saveAndContinueEditing(home))
            try Data("External".utf8).write(to: file)
            let mayLeave = await session.waitForPDFImport()
            try await settle(session)
            #expect(!mayLeave && session.editorConflict && session.editorText == "Protected")
            #expect(try Data(contentsOf: file) == Data("External".utf8))
        }
    }

    @Test func aFailedPublicationCanRetryWithoutReimportingOrReopening() async throws {
        try await withVault { session, input in
            let sidecar = session.root.appendingPathComponent(VaultIndex.relativeDatabasePath + "-wal")
            try Data().write(to: sidecar)
            session.addPDF(input)
            try await settle(session)
            #expect(session.error?.contains("PDF was saved") == true)
            #expect(session.indexingEdits.contains(imported))
            #expect(session.graph.node(at: imported) == nil)
            #expect(session.reader.source == imported)
            session.closePDF()
            try FileManager.default.removeItem(at: sidecar)
            session.error = nil
            await session.refresh()
            #expect(session.error == nil && session.indexingEdits.isEmpty)
            #expect(session.reader.source == nil)
            #expect(session.graph.node(at: reading)?.source == imported)
        }
    }

    @Test func replacingAnImportedEditionCannotCaptureStaleText() async throws {
        try await withVault { session, input in
            session.addPDF(input)
            await session.waitForPDFImport()
            session.captureReason = "Original edition"
            let replacement = try Data(contentsOf: input) + Data("\n% Another edition\n".utf8)
            try replacement.write(to: session.root.appendingPathComponent(imported.value), options: .atomic)
            session.capture(selection: nil)
            #expect(session.error?.contains("Couldn’t save the passage") == true)
            #expect(session.tabPaths == [home])
            session.error = nil
            try await settle(session)
            #expect(session.reader.bytes == replacement && session.captureReason.isEmpty)
            #expect(session.graph.pdfReferences(to: imported).passages.isEmpty)
        }
    }

    @Test func leavingCancelsPublicationButKeepsTheCommittedFile() async throws {
        try await withVault { session, input in
            session.addPDF(input)
            await session.waitForPDFImport()
            try #require(session.isRefreshing)
            session.stopRefreshing()
            try await settle(session)
            #expect(session.error == nil && session.graph.node(at: imported) == nil)
            let reopened = try await VaultSession.open(root: session.root, model: nil)
            #expect(reopened.graph.node(at: reading)?.source == imported)
        }
    }
}
