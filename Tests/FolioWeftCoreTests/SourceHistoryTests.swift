import Foundation
import Testing
@testable import FolioWeftCore

struct SourceHistoryTests {
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!

    @Test func legacyCatalogCountsChangesOnceAndKeepsIdenticalCopiesSeparate() throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let moves = try VaultMoves(root: root)
            let writer = try VaultWriter(root: root)
            let legacy = try Data(contentsOf: root.appending(path: ".folioweft/sources.json"))
            let original = try #require(try SourceCatalog.read(from: files).sources.first)
            let bytes = try #require(try files.read(pdf))
            let url = root.appending(path: pdf.value)
            #expect(try moves.reconcileSources().isEmpty)
            #expect(try files.read(VaultPath(".folioweft/sources.json")!) == legacy)
            #expect(try SourceCatalog.read(from: files).previousSHA256(for: original.id).isEmpty)

            let edited = bytes + Data("\n% annotation\n".utf8)
            try edited.write(to: url, options: .atomic)
            #expect(try moves.reconcileSources().isEmpty)
            #expect(try moves.reconcileSources().isEmpty)
            let refreshed = try SourceCatalog.read(from: files)
            #expect(refreshed.previousSHA256(for: original.id) == [original.sha256])
            #expect(refreshed.sources.first?.sha256 == SourceObservation.digest(of: edited))

            let copy = VaultPath("Sources/Copy.pdf")!
            try edited.write(to: root.appending(path: copy.value))
            let template = NoteTemplate.readingNote(source: copy, page: 1, bytes: edited)
            try writer.createNote(named: "Reading", in: nil, template: template)
            try bytes.write(to: url, options: .atomic)
            try writer.capture(source: pdf, page: 1, quote: "Observation", reason: "", capturedWith: nil)

            let renamed = VaultPath("Sources/Restored.pdf")!
            try FileManager.default.moveItem(at: url, to: root.appending(path: renamed.value))
            #expect(try moves.reconcileSources().isEmpty)
            let final = try SourceCatalog.read(from: files)
            let restored = try #require(final.sources.first { $0.id == original.id })
            #expect(restored.path == renamed && restored.sha256 == original.sha256)
            #expect(final.previousSHA256(for: original.id) == [original.sha256, SourceObservation.digest(of: edited)])
            let other = try #require(final.sources.first { $0.path == copy })
            #expect(final.previousSHA256(for: other.id).isEmpty)
        }
    }

    @Test func interruptedRenameAndExplicitReplacementRecordOnlyCommittedChanges() throws {
        enum Interruption: Error { case stopped }
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let moves = try VaultMoves(root: root)
            let original = try #require(try SourceCatalog.read(from: files).sources.first)
            let bytes = try #require(try files.read(pdf))
            let edited = bytes + Data("\n% revision\n".utf8)
            try edited.write(to: root.appending(path: pdf.value), options: .atomic)
            let renamed = VaultPath("Sources/Revised.pdf")!
            #expect(throws: Interruption.stopped) {
                try moves.renamePDF(pdf, to: renamed.name) { _ in throw Interruption.stopped }
            }
            let recovered = try VaultMoves(root: root)
            #expect(try recovered.reconcileSources().isEmpty)
            let afterRename = try SourceCatalog.read(from: files)
            #expect(afterRename.sources.first?.path == renamed)
            #expect(afterRename.previousSHA256(for: original.id) == [original.sha256])

            let replacement = VaultPath("Sources/Replacement.pdf")!
            let destination = root.appending(path: replacement.value)
            try FileManager.default.moveItem(at: root.appending(path: renamed.value), to: destination)
            try bytes.write(to: destination, options: .atomic)
            // Even a historical match needs a choice when it differs from the last registered bytes.
            let question = try #require(try recovered.reconcileSources().first)
            #expect(question.matchingPaths.isEmpty)
            #expect(try SourceCatalog.read(from: files) == afterRename)
            try recovered.resolveSource(question, to: replacement)
            let resolved = try SourceCatalog.read(from: files)
            #expect(resolved.sources.first?.path == replacement)
            #expect(resolved.previousSHA256(for: original.id) == [original.sha256, SourceObservation.digest(of: edited)])
        }
    }
}
