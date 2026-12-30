import Foundation
import Testing
@testable import FolioWeftCore

struct MoveIndexTests {
    private let watcher = VaultPath("Watcher.md")!
    private let old = VaultPath("Projects/Quarry.md")!
    private let new = VaultPath("Thesis/Quarry.md")!
    private let folder = VaultPath("Thesis")!

    private func write(_ text: String, _ path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
    }

    private func checkRebuild(_ index: VaultIndex) throws {
        let graph = try index.graph()
        let issues = try index.issues()
        let matches = try index.search("DistinctiveHeading")
        let connections = try index.connections(of: watcher)
        try index.rebuild()
        #expect(try index.graph() == graph)
        #expect(try index.issues() == issues)
        #expect(try index.search("DistinctiveHeading") == matches)
        #expect(try index.connections(of: watcher) == connections)
    }

    @Test(arguments: ["./Thesis/Quarry/.", "./Thesis/Quarry/Child/.."])
    func aNewTargetResolvesANormalizedMissingWikiPath(_ destination: String) throws {
        try DisposableVaultFixture.withCopy { root in
            try write("[[\(destination)]]", watcher, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.issues(in: watcher).count == 1)
            try write("New target.", new, in: root)
            try index.refresh()
            #expect(try index.issues(in: watcher).isEmpty)
            #expect(try index.edges().contains { $0.from == watcher && $0.to == new })
            try checkRebuild(index)
        }
    }

    @Test func aDuplicateIdentityOutsideTheIncomingLinksStillRejectsMoveAndUndo() throws {
        try DisposableVaultFixture.withCopy { root in
            let id = UUID()
            let header = "---\nid: \(id)\n---\n"
            try write(header + "Original.", old, in: root)
            try write(header + "Unrelated duplicate.", watcher, in: root)
            let index = try VaultIndex(root: root)
            let moves = try VaultMoves(index: index)
            try index.rebuild()
            #expect(throws: VaultMovesError.unusableNoteID(old)) { try moves.move(old, to: folder) }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(new.value).path))
            try write("Unrelated.", watcher, in: root)
            try index.refresh()
            try moves.move(old, to: folder)
            let receipt = try #require(try moves.recentActivity().first)
            try index.refresh()
            try write(header + "Different duplicate.", watcher, in: root)
            try index.refresh()
            #expect(throws: VaultConventionError.noteMovedAgain) { try moves.undo(receipt.id) }
            #expect(try String(contentsOf: root.appendingPathComponent(new.value), encoding: .utf8) == header + "Original.")
        }
    }

    @Test func currentFilesOutrankAnOldPlanningSnapshot() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Original.", old, in: root)
            try write("Unrelated.", watcher, in: root)
            let index = try VaultIndex(root: root)
            let files = try VaultTransaction(root: root)
            try index.rebuild()
            let before = try files.inventory()
            #expect(try index.moveInputs(for: old, to: old, in: before) == [old])
            try VaultIndex(root: root).rebuild()
            #expect(try index.moveInputs(for: old, to: old, in: before) == nil)
            try index.refresh()
            #expect(try index.moveInputs(for: old, to: old, in: before) == [old])
            try write("[added elsewhere](Projects/Quarry.md)", watcher, in: root)
            #expect(try index.moveInputs(for: old, to: old, in: files.inventory()) == nil)
            let moves = try VaultMoves(index: index)
            try moves.move(old, to: folder)
            #expect(try String(contentsOf: root.appendingPathComponent(watcher.value), encoding: .utf8)
                    == "[added elsewhere](Thesis/Quarry.md)")
            try index.refresh()
            try checkRebuild(index)
        }
    }

    @Test(arguments: [true, false])
    func aChangeBetweenPlanningAndCommitCannotLeaveBrokenLinks(removeFolder: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Original.", old, in: root)
            let destination = VaultPath("Projects/Empty/Quarry.md")!
            let empty = root.appendingPathComponent("Projects/Empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            let files = try VaultTransaction(root: root)
            let before = try files.inventory()
            let bytes = try #require(try files.read(old))
            if removeFolder {
                try FileManager.default.removeItem(at: empty)
            } else {
                try write("[added late](Projects/Quarry.md)", watcher, in: root)
            }
            #expect(throws: VaultTransactionError.notesChanged) {
                try files.commit([
                    .init(path: destination, expected: nil, replacement: bytes),
                    .init(path: old, expected: bytes, replacement: nil),
                ], checkingInventory: before)
            }
            #expect(try files.read(old) == bytes)
            #expect(try files.read(destination) == nil)
            #expect(FileManager.default.fileExists(atPath: empty.path) != removeFolder)
        }
    }

    @Test(arguments: [true, false])
    func aPDFChangeDuringLinkPlanningInvalidatesTheEarlierInventory(added: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let source = VaultPath("Sources/Field Reading Notes.pdf")!
            let files = try VaultTransaction(root: root)
            let before = try files.inventory()
            let path = added ? VaultPath("Sources/Other.pdf")! : source
            let bytes = try #require(try files.read(source))
            try bytes.write(to: root.appendingPathComponent(path.value), options: .atomic)
            #expect(throws: VaultTransactionError.notesChanged) {
                try files.commit([
                    .init(path: watcher, expected: nil, replacement: Data("stale repair".utf8))
                ], checkingInventory: before)
            }
            #expect(try files.read(watcher) == nil)
        }
    }

    @Test func movingANoteCanCreateEdgesInUntouchedNotesAndChangeHistoricalContextSearch() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("# DistinctiveHeading\n[Checklist](../Reading%20checklist.md)", old, in: root)
            let waiting = """
                ---
                captured_with: "Projects/Quarry.md"
                reasoning:
                  - supports: "Thesis/Quarry.md"
                ---
                [[./Thesis/Quarry/Child/..]] [Next](Thesis/Quarry.md)
                """
            try write(waiting, watcher, in: root)
            try Data([0xff]).write(to: root.appendingPathComponent("Opaque.md"))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.issues(in: watcher).count == 3)
            #expect(try index.search("DistinctiveHeading").contains { $0.path == watcher })
            let inputs = try index.moveInputs(for: old, to: old, in: VaultTransaction(root: root).inventory())
            #expect(inputs == [old, watcher])
            let moves = try VaultMoves(index: index)
            let destination = try moves.move(old, to: folder)
            #expect(destination == new)
            try index.refresh()
            #expect(try index.issues(in: watcher).isEmpty)
            #expect(try index.edges().filter { $0.from == watcher && $0.to == new }.count == 3)
            #expect(try !index.search("DistinctiveHeading").contains { $0.path == watcher })
            #expect(try String(contentsOf: root.appendingPathComponent(watcher.value), encoding: .utf8) == waiting)
            let move = try #require(try moves.recentActivity().first)
            try moves.undo(move.id)
            try index.refresh()
            #expect(try index.edges().filter { $0.from == watcher && $0.to == old }.count == 3)
            #expect(try index.search("DistinctiveHeading").contains { $0.path == watcher })
            try checkRebuild(index)
        }
    }
}
