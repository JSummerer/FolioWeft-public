import Foundation
import Testing
@testable import FolioWeftCore

struct CopiedMarkdownTests {
    private let a = VaultPath("Projects/Talk/A.md")!
    private let c = VaultPath("Projects/Talk/C.md")!
    private let paper = VaultPath("Projects/Talk/Paper.pdf")!
    private let origin = VaultPath("Projects/Talk/From.md")!
    private let destination = VaultPath("Inbox/To.md")!

    private func carry(_ text: String, from: VaultPath? = nil, to: VaultPath? = nil, after start: String = "",
                       before: (VaultMoves, URL) throws -> Void = { _, _ in },
                       meanwhile: (VaultMoves, URL) throws -> Void) throws -> String {
        var result = text
        try DisposableVaultFixture.withCopy { root in
            let moves = try VaultMoves(root: root)
            for path in [a, c] {
                try Data("# Note".utf8).write(to: root.appending(path: path.value))
            }
            try Data("PDF fixture".utf8).write(to: root.appending(path: paper.value))
            try before(moves, root)
            let note = try NoteDocument(path: from ?? origin, bytes: Data(text.utf8))
            let selection = NSRange(location: 0, length: text.utf16.count)
            let copy = try #require(CopiedMarkdown([selection], of: note, history: try moves.workspaceHistory()))
            try meanwhile(moves, root)
            let caret = NSRange(location: start.utf16.count, length: 0)
            result = copy.text(replacing: caret, in: start, of: to ?? destination,
                               history: try moves.workspaceHistory()) {
                FileManager.default.fileExists(atPath: root.appending(path: $0.value).path)
            } ?? text
        }
        return result
    }

    @Test func renamedNoteKeepsHeadingAndTitle() throws {
        let result = try carry("[a](A.md#Section \"title\")") { moves, _ in
            try moves.renameNote(a, to: "New name")
        }
        #expect(result == "[a](../Projects/Talk/New%20name.md#Section \"title\")")
    }

    @Test func movedNoteFollowsItsNewFolder() throws {
        let result = try carry("[a](A.md)") { moves, _ in
            try moves.move(a, to: VaultPath("Thesis/Methods")!)
        }
        #expect(result == "[a](../Thesis/Methods/A.md)")
    }

    @Test func renamedPDFKeepsPageDespiteNewFileAtOldPath() throws {
        let result = try carry("[paper](Paper.pdf#page=3)") { moves, root in
            try moves.renamePDF(paper, to: "New")
            try Data("Other PDF".utf8).write(to: root.appending(path: paper.value))
        }
        #expect(result == "[paper](../Projects/Talk/New.pdf#page=3)")
    }

    @Test func twoRenamesKeepTheTwoTargetsDistinct() throws {
        let result = try carry("[a](A.md) [c](C.md)") { moves, _ in
            try moves.renameNote(a, to: "B")
            try moves.renameNote(c, to: "A")
        }
        #expect(result == "[a](../Projects/Talk/B.md) [c](../Projects/Talk/A.md)")
    }

    @Test func undoRestoresTheCopiedTarget() throws {
        let result = try carry("[a](A.md)") { moves, _ in
            try moves.renameNote(a, to: "B")
            try moves.undo(try #require(moves.recentActivity().first).id)
        }
        #expect(result == "[a](../Projects/Talk/A.md)")
    }

    @Test func copyAfterRenameFollowsOnlyTheUndo() throws {
        let result = try carry("[b](B.md)", before: { moves, _ in try moves.renameNote(a, to: "B") }) { moves, _ in
            try moves.undo(try #require(moves.recentActivity().first).id)
        }
        #expect(result == "[b](../Projects/Talk/A.md)")
    }

    @Test func movingTheOriginMovesOnlyItsExplicitSelfLink() throws {
        let result = try carry("[self](A.md#Here) [other](C.md) [here](#Here)", from: a) { moves, _ in
            try moves.move(a, to: VaultPath("Thesis/Methods")!)
        }
        #expect(result == "[self](../Thesis/Methods/A.md#Here) [other](../Projects/Talk/C.md) [here](#Here)")
    }

    @Test func renameThenMoveUpdatesAnAddressSharedByBothFolders() throws {
        let result = try carry("[a](../Projects/Talk/A.md)", from: VaultPath("Sources/From.md")) { moves, _ in
            let renamed = try moves.renameNote(a, to: "B")
            try moves.move(renamed, to: VaultPath("Thesis/Methods")!)
        }
        #expect(result == "[a](../Thesis/Methods/B.md)")
    }

    @Test func earlierRenameDoesNotClaimANewOccupant() throws {
        let result = try carry("[a](A.md)", before: { moves, _ in
            try moves.renameNote(a, to: "B")
            try moves.renameNote(c, to: "A")
        }) { moves, _ in
            try moves.renameNote(a, to: "D")
        }
        #expect(result == "[a](../Projects/Talk/D.md)")
    }

    @Test(arguments: [false, true])
    func recordedFinderRenameKeepsTheCataloguedPDF(copyThenDelete: Bool) throws {
        let result = try carry("[b](B.pdf#page=1)", before: { moves, _ in try moves.renamePDF(paper, to: "B") }) { moves, root in
            let old = root.appending(path: "Projects/Talk/B.pdf")
            let new = root.appending(path: "Sources/C.pdf")
            if copyThenDelete {
                try FileManager.default.copyItem(at: old, to: new)
                try FileManager.default.removeItem(at: old)
            } else {
                try FileManager.default.moveItem(at: old, to: new)
            }
            _ = try moves.reconcileSources()
        }
        #expect(result == "[b](../Sources/C.pdf#page=1)")
    }

    /// Preview replaces the file when it saves an annotation. It is still the same PDF.
    @Test func anAnnotatedPDFStaysTheTarget() throws {
        let result = try carry("[paper](Paper.pdf#page=2)") { _, root in
            try Data("Annotated PDF".utf8).write(to: root.appending(path: paper.value), options: .atomic)
        }
        #expect(result == "[paper](../Projects/Talk/Paper.pdf#page=2)")
    }

    @Test func aLinkInOtherCapitalsFollowsToo() throws {
        let result = try carry("[paper](paper.pdf#page=2)") { moves, _ in try moves.renamePDF(paper, to: "New") }
        #expect(result == "[paper](../Projects/Talk/New.pdf#page=2)")
    }

    /// The catalog learns late that a PDF has another name. The link was copied with that name.
    @Test func aRenameFoundLaterLeavesALinkToTheNewNameAlone() throws {
        let result = try carry("[paper](Found.pdf#page=2)", to: c, before: { moves, root in
            try moves.renamePDF(paper, to: "Known")
            try FileManager.default.moveItem(at: root.appending(path: "Projects/Talk/Known.pdf"),
                                             to: root.appending(path: "Projects/Talk/Found.pdf"))
        }) { moves, _ in
            let count = try moves.workspaceHistory().log.records.count
            _ = try moves.reconcileSources()
            #expect(try moves.workspaceHistory().log.records.count == count + 1)
        }
        #expect(result == "[paper](Found.pdf#page=2)")
    }

    @Test func aRenameThatRepairsABrokenLinkLeavesItAlone() throws {
        #expect(try carry("[b](B.md)", to: c) { moves, _ in try moves.renameNote(a, to: "B") } == "[b](B.md)")
        #expect(try carry("[b](B.md)") { moves, _ in try moves.renameNote(a, to: "B") } == "[b](../Projects/Talk/B.md)")
    }

    @Test func aRenameTakenBackInFinderDoesNotCount() throws {
        let result = try carry("[a](A.md)") { moves, root in
            try moves.renameNote(a, to: "B")
            try FileManager.default.moveItem(at: root.appending(path: "Projects/Talk/B.md"), to: root.appending(path: a.value))
        }
        #expect(result == "[a](../Projects/Talk/A.md)")
    }

    @Test func aRenameInFinderTakenBackInTheAppLeavesTheLinkAlone() throws {
        let result = try carry("[a](A.md)", to: c) { moves, root in
            try FileManager.default.moveItem(at: root.appending(path: a.value), to: root.appending(path: "Projects/Talk/B.md"))
            try moves.renameNote(VaultPath("Projects/Talk/B.md")!, to: "A")
        }
        #expect(result == "[a](A.md)")
    }

    /// Sync can put a log in place that knows nothing of the copy.
    @Test func anotherLogFromSyncMovesNothing() throws {
        let b = VaultPath("Projects/Talk/B.md")!
        let result = try carry("[a](A.md)", to: c, before: { moves, _ in
            try moves.renameNote(a, to: "B")
            try moves.renameNote(b, to: "A")
        }) { moves, root in
            let log = root.appending(path: ".folioweft/activity.jsonl")
            let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            try Data((lines.dropLast().joined(separator: "\n") + "\n").utf8).write(to: log)
            try moves.renameNote(a, to: "B")
            try moves.undo(try #require(moves.recentActivity().first).id)
        }
        #expect(result == "[a](A.md)")
    }

    @Test func filingMovesTheLinkedPassage() throws {
        let result = try carry("[passage](../../Inbox/A%20recognizable%20observation.md)") { _, root in
            let service = try FilingService(root: root, model: nil)
            let review = try #require(try service.prepare(VaultPath("Inbox/A recognizable observation.md")!))
            _ = try service.choose(.folder(VaultPath("Thesis/Methods")!), for: review)
        }
        #expect(result == "[passage](../Thesis/Methods/A%20recognizable%20observation.md)")
    }

    @Test func plainTextNeverChecksFiles() throws {
        let text = "plain text"
        let note = try NoteDocument(path: origin, bytes: Data(text.utf8))
        let copy = try #require(CopiedMarkdown([NSRange(location: 0, length: text.utf16.count)], of: note))
        let change = copy.text(replacing: NSRange(location: 0, length: 0), in: "", of: destination) { _ in
            Issue.record("Unexpected file lookup")
            return false
        }
        #expect(change == nil)
    }

    @Test func aRenameCountsInTheSameFolderToo() throws {
        #expect(try carry("[a](A.md)", to: c) { moves, _ in try moves.renameNote(a, to: "B") } == "[a](B.md)")
        #expect(try carry("[a](A.md)", to: c) { _, _ in } == "[a](A.md)")
        #expect(try carry("[a](A.md)", after: "```\n") { moves, _ in try moves.renameNote(a, to: "B") } == "[a](A.md)")
    }
}
