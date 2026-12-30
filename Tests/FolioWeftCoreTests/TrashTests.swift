import Foundation
import Testing
@testable import FolioWeftCore

/// The system Trash belongs to whoever runs the tests. A folder stands in for it.
struct TrashTests {
    private let note = VaultPath("Projects/Talk/Opening outline.md")!

    private func withTrash(_ body: (URL, VaultMoves, @escaping (URL) throws -> Void, URL) throws -> Void) throws {
        try DisposableVaultFixture.withCopy { root in
            let trash = FileManager.default.temporaryDirectory.appendingPathComponent("Trash-\(UUID())")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: trash) }
            try body(root, VaultMoves(root: root), {
                try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent))
            }, trash)
        }
    }

    private func revision(_ path: VaultPath, in root: URL) throws -> String {
        SourceObservation.digest(of: try Data(contentsOf: root.appendingPathComponent(path.value)))
    }

    @Test func aNoteGoesToTheTrashUnchangedAndNothingElseIsTouched() throws {
        try withTrash { root, moves, trash, folder in
            let bytes = try Data(contentsOf: root.appendingPathComponent(note.value))
            let files = try VaultTransaction(root: root), before = try files.inventory()
            let log = try files.read(VaultActivityFile.path)
            try moves.trashNote(note, expectedRevision: revision(note, in: root), using: trash)
            #expect(try Data(contentsOf: folder.appendingPathComponent(note.name)) == bytes)
            let after = try files.inventory()
            #expect(after.notes == before.notes.filter { $0 != note } && after.sources == before.sources && after.folders == before.folders)
            #expect(before.noteStamps.filter { $0.key != note } == after.noteStamps)
            #expect(try files.read(VaultActivityFile.path) == log)
        }
    }

    @Test func aFileThatChangedOrIsNoNoteStaysWhereItIs() throws {
        try withTrash { root, moves, trash, folder in
            let known = try revision(note, in: root), url = root.appendingPathComponent(note.value)
            let edited = try Data(contentsOf: url) + Data("\nFrom another app.".utf8)
            try edited.write(to: url)
            #expect(throws: VaultTransactionError.conflict(note)) { try moves.trashNote(note, expectedRevision: known, using: trash) }
            #expect(try Data(contentsOf: url) == edited)
            let missing = VaultPath("Projects/Gone.md")!, pdf = VaultPath("Sources/Field Reading Notes.pdf")!
            #expect(throws: VaultMovesError.missingNote(missing)) { try moves.trashNote(missing, expectedRevision: known, using: trash) }
            #expect(throws: VaultMovesError.missingNote(pdf)) { try moves.trashNote(pdf, expectedRevision: revision(pdf, in: root), using: trash) }
            let log = VaultPath(".folioweft/activity.jsonl")!
            #expect(throws: (any Error).self) { try moves.trashNote(log, expectedRevision: revision(log, in: root), using: trash) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    /// A volume can lack a Trash. Then the note stays, it is never deleted for good.
    @Test func withoutATrashTheNoteStays() throws {
        try withTrash { root, moves, _, _ in
            let bytes = try Data(contentsOf: root.appendingPathComponent(note.value))
            #expect(throws: CocoaError.self) {
                try moves.trashNote(note, expectedRevision: revision(note, in: root)) { _ in throw CocoaError(.featureUnsupported) }
            }
            #expect(try Data(contentsOf: root.appendingPathComponent(note.value)) == bytes)
        }
    }

    /// An interrupted change can still need the file. Recovery comes first.
    @Test func aPendingRecoveryKeepsEveryNote() throws {
        try withTrash { root, moves, trash, _ in
            let known = try revision(note, in: root)
            try Data("{}".utf8).write(to: root.appendingPathComponent(".folioweft/transaction.json"))
            #expect(throws: (any Error).self) { try moves.trashNote(note, expectedRevision: known, using: trash) }
            #expect(try revision(note, in: root) == known)
        }
    }

    /// A passage that still waits for filing can go too, with or without a blind check, and looks the same either way.
    @Test(arguments: [false, true]) func anUnfiledPassageCanGo(marked: Bool) throws {
        try withTrash { root, moves, trash, folder in
            let writer = try VaultWriter(root: root, chooseBlind: { marked })
            let pdf = VaultPath("Sources/Field Reading Notes.pdf")!
            let passage = try writer.capture(source: pdf, page: 2, quote: "", reason: "", capturedWith: nil)
            try moves.trashNote(passage, expectedRevision: revision(passage, in: root), using: trash)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [passage.name])
            // The next passage from that page doesn't inherit the name.
            #expect(try writer.capture(source: pdf, page: 2, quote: "", reason: "", capturedWith: nil) != passage)
            _ = try VaultIndex(root: root).rebuild()
        }
    }
}
