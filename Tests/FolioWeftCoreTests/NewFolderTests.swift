import Foundation
import Testing
@testable import FolioWeftCore

struct NewFolderTests {
    @Test func aFolderIsCreatedOnceAndOffersItselfForFiling() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root), projects = VaultPath("Projects")!
            let top = try writer.createFolder(named: "  Reading group ", in: nil)
            let nested = try writer.createFolder(named: "Übung 1", in: projects)
            #expect(top == VaultPath("Reading group") && nested == VaultPath("Projects/Übung 1"))
            var isFolder: ObjCBool = false
            for path in [top, nested] {
                #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(path.value).path, isDirectory: &isFolder))
                #expect(isFolder.boolValue)
            }
            let offered = try VaultMoves(root: root).candidateFolders()
            #expect(offered.contains(top) && offered.contains(nested))
            let note = try writer.createNote(named: "First", in: nested)
            #expect(note.parent == nested)
            #expect(throws: VaultConventionError.occupiedDestination(top)) { try writer.createFolder(named: "Reading group", in: nil) }
            #expect(try VaultTransaction(root: root).read(note) != nil)
        }
    }

    @Test func namesThatHideOrConfuseAFolderAreRefused() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root), before = try VaultTransaction(root: root).inventory().folders
            for name in ["", "  ", ".hidden", ".folioweft", "..", "A/B", "A:B", "Note.md", "Paper.PDF", String(repeating: "ä", count: 128)] {
                #expect(throws: VaultWriterError.unsafeFolderName, "\(name)") { try writer.createFolder(named: name, in: nil) }
            }
            let missing = VaultPath("Projects/Gone")!
            #expect(throws: VaultWriterError.unavailableFolder(missing)) { try writer.createFolder(named: "New", in: missing) }
            #expect(throws: VaultWriterError.unavailableFolder(VaultPath(".folioweft")!)) {
                try writer.createFolder(named: "New", in: VaultPath(".folioweft")!)
            }
            #expect(try VaultTransaction(root: root).inventory().folders == before)
        }
    }

    /// Finder can put a file or a link where the folder should go.
    @Test func nothingIsReplacedOrFollowed() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root), files = FileManager.default
            try Data("Text".utf8).write(to: root.appendingPathComponent("Taken"))
            let outside = files.temporaryDirectory.appendingPathComponent("Outside-\(UUID())")
            try files.createDirectory(at: outside, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: outside) }
            try files.createSymbolicLink(at: root.appendingPathComponent("Linked"), withDestinationURL: outside)
            for name in ["Taken", "Linked"] {
                #expect(throws: VaultConventionError.occupiedDestination(VaultPath(name)!)) { try writer.createFolder(named: name, in: nil) }
            }
            #expect(throws: (any Error).self) { try writer.createFolder(named: "New", in: VaultPath("Linked")!) }
            #expect(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
            #expect(try Data(contentsOf: root.appendingPathComponent("Taken")) == Data("Text".utf8))
        }
    }
}
