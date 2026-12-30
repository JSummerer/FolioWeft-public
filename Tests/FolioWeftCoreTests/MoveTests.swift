import Foundation
import PDFKit
import Testing
@testable import FolioWeftCore

struct MoveTests {
    private enum SimulatedInterruption: Error { case stopped }

    private let passage = VaultPath("Inbox/A recognizable observation.md")!
    private let secondPassage = VaultPath("Inbox/The sampling window.md")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let talk = VaultPath("Projects/Talk")!
    private let methods = VaultPath("Thesis/Methods")!

    @Test func aCaptureKeepsItsHistoryIDAfterItsCaptureDateIsRemoved() throws {
        try DisposableVaultFixture.withCopy { root in
            let note = try read(passage, in: root)
            let id = try #require(note.metadata.id)
            let updated = note.markdown.components(separatedBy: "\n")
                .filter { !$0.hasPrefix("captured_at:") }
                .joined(separator: "\n")
            try VaultWriter(root: root).saveMarkdown(at: passage, text: updated, expected: Data(note.markdown.utf8))
            #expect(try read(passage, in: root).metadata.capturedAt == nil)
            let history = try VaultMoves(root: root).workspaceHistory()
            #expect(history.noteIDs.contains(id))
            #expect(history.recentActivity.isEmpty)
        }
    }

    @Test func moveAndUndoRepairBothDirectionsAndKeepBytesEditedInFinder() throws {
        try DisposableVaultFixture.withCopy { root in
            let deeper = VaultPath("Projects/Talk/Selected examples")!
            try FileManager.default.createDirectory(at: url(deeper, in: root), withIntermediateDirectories: false)
            let vault = try VaultMoves(root: root)
            let original = try read(passage, in: root)
            let capture = try #require(original.metadata.id)
            let choice = VaultActivity(id: UUID(), occurredAt: .now, event: .filingChoice(
                noteID: capture, choice: .accepted(folder: deeper), suggestionWasShown: true
            ))
            let moved = try vault.move(passage, to: deeper, expectedMarkdown: original.markdown, recording: [choice])
            #expect(!FileManager.default.fileExists(atPath: url(passage, in: root).path))
            let filed = try read(moved, in: root)
            #expect(filed.links.first?.target == source)
            #expect(filed.links.first?.pdfPage == 1)
            #expect(filed.markdown.contains("../../../Sources/Field%20Reading%20Notes.pdf#page=1"))
            #expect(try read(outline, in: root).links.first?.target == moved)
            let log = try activity(in: root)
            #expect(log.contains { $0.id == choice.id && $0.event == choice.event })
            let move = try #require(try vault.recentActivity().first)

            let newLine = "\nAuswertung: cafe\u{301}\r\n"
            try Data((filed.markdown + newLine).utf8).write(to: url(moved, in: root), options: .atomic)

            let relaunched = try VaultMoves(root: root)
            #expect(try relaunched.undo(move.id) == passage)
            let restored = try read(passage, in: root)
            #expect(Data(restored.markdown.utf8) == Data((original.markdown + newLine).utf8))
            #expect(restored.links.first?.target == source)
            #expect(restored.links.first?.pdfPage == 1)
            #expect(try read(outline, in: root).links.first?.target == passage)
            let last = try #require(try relaunched.recentActivity().first)
            if case let .undo(moveID, reversal) = last.event {
                #expect(moveID == move.id)
                #expect(reversal.from == moved && reversal.to == passage)
            } else {
                Issue.record("Expected an undo event")
            }
        }
    }

    @Test func undoAfterFolderCaseChangeKeepsOneCopyAndReopens() throws {
        try DisposableVaultFixture.withCopy { root in
            let manager = FileManager.default
            let original = VaultPath("Drafts/A.md")!
            let lower = VaultPath("drafts/A.md")!
            for name in ["Drafts", "Archive"] {
                try manager.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            try Data("Original".utf8).write(to: url(original, in: root))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let moves = try VaultMoves(index: index)
            let moved = try moves.move(original, to: VaultPath("Archive")!)
            let receipt = try #require(try moves.recentActivity().first)
            try manager.moveItem(at: root.appendingPathComponent("Drafts"), to: root.appendingPathComponent("drafts"))
            let sensitive = try caseSensitive(root)
            if sensitive {
                try manager.createDirectory(at: root.appendingPathComponent("Drafts"), withIntermediateDirectories: false)
                try Data("Independent".utf8).write(to: url(lower, in: root))
            }
            try index.refresh()
            let expected = sensitive ? original : lower
            #expect(try moves.undo(receipt.id) == expected)
            let reopened = try VaultMoves(root: root)
            try index.refresh()
            #expect(try index.graph().node(at: expected)?.documentID != nil)
            #expect(!manager.fileExists(atPath: url(moved, in: root).path))
            if sensitive { #expect(try read(lower, in: root).markdown == "Independent") }
            #expect(try reopened.renameNote(expected, to: "Restored").name == "Restored.md")
        }
    }

    @Test func undoWithAMissingChildOfARenamedFolderLeavesNoJournal() throws {
        try DisposableVaultFixture.withCopy { root in
            let manager = FileManager.default
            let original = VaultPath("Drafts/Notes/A.md")!
            let folder = root.appendingPathComponent("Drafts/Notes")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("Original".utf8).write(to: url(original, in: root))
            let moves = try VaultMoves(root: root)
            try moves.move(original, to: talk)
            let receipt = try #require(try moves.recentActivity().first)
            try manager.removeItem(at: folder)
            try manager.moveItem(at: root.appendingPathComponent("Drafts"), to: root.appendingPathComponent("drafts"))
            let restored = try moves.undo(receipt.id)
            let expected = try caseSensitive(root) ? original : VaultPath("drafts/Notes/A.md")!
            #expect(restored == expected)
            #expect(try read(restored, in: root).body.contains("Original"))
            _ = try VaultMoves(root: root)
        }
    }

    @Test func noteMoveAndUndoRewriteOnlyLinksToTheSameFileAcrossCaseSpellings() throws {
        try DisposableVaultFixture.withCopy { root in
            let originalAlias = VaultPath("inbox/a recognizable observation.md")!
            let movedAlias = VaultPath("projects/talk/a recognizable observation.md")!
            let supportsCase = try caseSensitive(root)
            let unrelated = Data("# An independent note\n".utf8)
            if supportsCase {
                for alias in [originalAlias, movedAlias] {
                    let location = url(alias, in: root)
                    try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try unrelated.write(to: location)
                }
            }
            let inbound = try read(outline, in: root).markdown.replacingOccurrences(
                of: "../../Inbox/A%20recognizable%20observation.md", with: "../../inbox/a%20recognizable%20observation.md"
            )
            try Data(inbound.utf8).write(to: url(outline, in: root), options: .atomic)
            let original = try read(passage, in: root).markdown
            let selfLink = "\n[Earlier section](../inbox/a%20recognizable%20observation.md#earlier)\n"
            try Data((original + selfLink).utf8).write(to: url(passage, in: root), options: .atomic)

            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.edges().contains { $0.from == outline && $0.to == (supportsCase ? originalAlias : passage) })

            let vault = try VaultMoves(root: root)
            let moved = try vault.move(passage, to: talk)
            #expect(try read(outline, in: root).links.first?.target == (supportsCase ? originalAlias : moved))
            let movedNote = try read(moved, in: root)
            #expect(movedNote.links.first?.target == source && movedNote.links.first?.pdfPage == 1)
            #expect(movedNote.links.last?.target == (supportsCase ? originalAlias : moved))
            #expect(movedNote.links.last?.fragment == "earlier")
            try index.rebuild()
            #expect(try index.edges().contains { $0.from == outline && $0.to == (supportsCase ? originalAlias : moved) })

            let lateLink = "\n[Later section](../../projects/talk/a%20recognizable%20observation.md#later)\n"
            let filedOutline = try read(outline, in: root).markdown
            try Data((filedOutline + lateLink).utf8).write(to: url(outline, in: root), options: .atomic)
            try Data((movedNote.markdown + lateLink).utf8).write(to: url(moved, in: root), options: .atomic)
            let move = try #require(try vault.recentActivity().first)

            #expect(try vault.undo(move.id) == passage)
            let restored = try read(passage, in: root)
            #expect(restored.links.first?.target == source && restored.links.first?.pdfPage == 1)
            #expect(restored.links.last?.target == (supportsCase ? movedAlias : passage))
            #expect(restored.links.last?.fragment == "later")
            #expect(try read(outline, in: root).links.last?.target == (supportsCase ? movedAlias : passage))
            if supportsCase {
                #expect(try Data(contentsOf: url(originalAlias, in: root)) == unrelated)
                #expect(try Data(contentsOf: url(movedAlias, in: root)) == unrelated)
            }
        }
    }

    @Test func ordinaryNotesGetStableIDAndKeepAnOwnedNonUUIDFrontMatterID() throws {
        try DisposableVaultFixture.withCopy { root in
            let ordinary = VaultPath("Reading checklist.md")!
            let other = VaultPath("Legacy note.md")!
            let existingFrontMatter = Data("\u{FEFF}---\r\nid: owner-id\r\ntag: archived\r\n---\r\n\r\n# Legacy note\r\n".utf8)
            try existingFrontMatter.write(to: url(other, in: root))
            let vault = try VaultMoves(root: root)
            let plainMoved = try vault.move(ordinary, to: methods)
            let plain = try read(plainMoved, in: root)
            #expect(plain.metadata.id != nil)
            #expect(plain.markdown.hasPrefix("---\nid: "))
            #expect(plain.markdown.contains("# Reading checklist"))
            let legacyMoved = try vault.move(other, to: methods)
            let legacy = try read(legacyMoved, in: root)
            #expect(legacy.metadata.id != nil)
            #expect(legacy.markdown.hasPrefix("\u{FEFF}---\r\nfolioweft_id: "))
            #expect(legacy.markdown.contains("\r\nid: owner-id\r\ntag: archived\r\n"))
            let event = try #require(try vault.recentActivity().first)
            let edit = "\r\nAn owner edit.\r\n"
            try Data((legacy.markdown + edit).utf8).write(to: url(legacyMoved, in: root), options: .atomic)
            #expect(try vault.undo(event.id) == other)
            #expect(try read(other, in: root).markdown == legacy.markdown + edit)
        }
    }

    @Test func aRenameRefusesNamesThatWouldLoseOrHideTheNote() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let service = try FilingService(root: root, model: nil)
            if let review = try service.prepare(passage) { _ = try service.choose(.leaveInInbox, for: review) }
            let before = try Data(contentsOf: url(passage, in: root))
            for name in ["", "  ", ".hidden", "Folder/Name", "a:b", String(repeating: "ä", count: 127)] {
                #expect(throws: VaultWriterError.unsafeName) { try vault.renameNote(passage, to: name) }
            }
            #expect(throws: VaultConventionError.occupiedDestination(secondPassage)) {
                try vault.renameNote(passage, to: "The sampling window")
            }
            #expect(throws: VaultMovesError.missingNote(talk)) { try vault.renameNote(talk, to: "Name") }
            #expect(throws: VaultTransactionError.conflict(passage)) {
                try vault.renameNote(passage, to: "Name", expectedRevision: "Something older")
            }
            let upper = VaultPath("Inbox/A Recognizable Observation.md")!
            if try VaultTransaction(root: root).resolvedPath(at: upper) == passage {
                #expect(throws: VaultMovesError.sameNameInAnotherCase) {
                    try vault.renameNote(passage, to: "A Recognizable Observation")
                }
            }
            #expect(try vault.renameNote(passage, to: " A recognizable observation.md ") == passage)
            #expect(try vault.recentActivity().isEmpty)
            #expect(try Data(contentsOf: url(passage, in: root)) == before)

            // A draft anywhere among the affected notes keeps the file where it is.
            let drafts = [passage: String(decoding: before, as: UTF8.self) + "\nMore"]
            #expect(throws: VaultMovesError.unsavedLink(passage)) {
                try vault.protecting(drafts).renameNote(passage, to: "Name")
            }
            #expect(try vault.renameNote(passage, to: "Größe: nein".replacingOccurrences(of: ":", with: " –"))
                    == VaultPath("Inbox/Größe – nein.md"))
        }
    }

    @Test func confirmingTheOfferedNameChangesNothing() throws {
        for name in ["Plan.md", "Report.md.md", "Report.MD", "v1.2.md", "Größe.md", "Aൎ.md"] {
            let path = VaultPath("Inbox/\(name)")!
            #expect(try VaultMoves.renamed(path, to: VaultMoves.editableName(of: path)) == path, "\(name)")
        }
        #expect(VaultMoves.editableName(of: VaultPath("Inbox/v1.2.md")!) == "v1.2")
    }

    @Test func aRenameStopsIfAnotherFileTookThePlace() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let seen = SourceObservation.digest(of: try Data(contentsOf: url(passage, in: root)))
            let other = Data("Something unrelated".utf8)
            try other.write(to: url(passage, in: root))
            #expect(throws: VaultTransactionError.conflict(passage)) {
                try vault.renameNote(passage, to: "Name", expectedRevision: seen)
            }
            #expect(try Data(contentsOf: url(passage, in: root)) == other)
            #expect(try vault.renameNote(passage, to: "Name", expectedRevision: SourceObservation.digest(of: other)).name == "Name.md")
        }
    }

    /// A blind check protects every name its passage has had. A note, copy or capture that took
    /// over a former name would lose its suggestions and give the check away.
    @Test(arguments: [false, true])
    func aPassageHasToBeFiledBeforeItCanBeRenamed(blind: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { blind }), vault = try VaultMoves(root: root)
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "For the talk", capturedWith: nil)
            let before = try Data(contentsOf: url(path, in: root))
            #expect(throws: VaultMovesError.unfiledPassage(path)) { try vault.renameNote(path, to: "Renamed") }
            #expect(try vault.recentActivity().isEmpty)
            #expect(try Data(contentsOf: url(path, in: root)) == before)

            // A draft copy behaves the same whether its original is marked or not.
            // Its protection goes along with it and leaves no name behind.
            let copy = try writer.copyNote(markdown: String(decoding: before, as: UTF8.self) + "\nMore", from: path)
            #expect(try read(copy, in: root).metadata.requiresCopyRecord == blind)
            let next = VaultPath(path.value.replacingOccurrences(of: "p. 1", with: "p. 2"))!
            #expect(try vault.renameNote(copy, to: next.name) == next)
            #expect(try vault.undo(#require(vault.recentActivity().first).id) == copy)
            let second = try VaultWriter(root: root, chooseBlind: { false })
                .capture(source: source, page: 2, quote: "", reason: "For later", capturedWith: nil)
            #expect(second == next)
            let service = try FilingService(root: root, model: nil)
            #expect(try service.prepare(second) != nil)

            // The same for the free name of a passage that comes back from its folder.
            let filed = try service.choose(.folder(talk), for: #require(try service.prepare(second))).path
            let filing = try #require(try vault.recentActivity().first)
            #expect(try vault.renameNote(copy, to: next.name) == next)
            #expect(try EvidenceAccess(log: log(in: root)).allows(path: next, documentID: nil, isCapture: false) == !blind)
            #expect(try vault.undo(#require(vault.recentActivity().first).id) == copy)
            #expect(try EvidenceAccess(log: log(in: root)).allows(path: copy, documentID: nil, isCapture: false) == !blind)
            #expect(filed.parent == talk)
            #expect(try vault.undo(filing.id) == next)
            #expect(try EvidenceAccess(log: log(in: root)).allows(path: next, documentID: nil, isCapture: false))
            let back = try #require(try service.prepare(next))
            _ = try service.choose(.folder(talk), for: back)
            #expect(try EvidenceAccess(log: log(in: root)).allows(path: filed, documentID: nil, isCapture: false))

            _ = try service.choose(.leaveInInbox, for: #require(try service.prepare(path)))
            #expect(try vault.renameNote(path, to: "Renamed") == VaultPath("Inbox/Renamed.md"))

            // Quick captures never take part in a check.
            let text = try writer.captureText("A thought", capturedWith: nil)
            #expect(try vault.renameNote(text, to: "Thought") == VaultPath("Inbox/Thought.md"))
        }
    }

    /// The passage itself protects its first name, with or without a copy there.
    @Test func aCopyThatLeavesTheNameOfItsPassageDoesNotFreeIt() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true }), vault = try VaultMoves(root: root)
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "For the talk", capturedWith: nil)
            let copy = try writer.copyNote(markdown: read(path, in: root).markdown + "\nMore", from: path)
            try FileManager.default.moveItem(at: url(path, in: root), to: root.appendingPathComponent("Elsewhere.md"))
            #expect(try vault.renameNote(copy, to: path.name) == path)
            #expect(try vault.renameNote(path, to: "Copy") == VaultPath("Inbox/Copy.md"))
            let access = try EvidenceAccess(log: log(in: root))
            #expect(!access.allows(path: path, documentID: nil, isCapture: false))
            #expect(!access.allows(path: VaultPath("Inbox/Copy.md")!, documentID: nil, isCapture: false))
            #expect(access.allows(path: copy, documentID: nil, isCapture: false))
        }
    }

    /// A link that names several files stays as written after a rename, and so does its label.
    @Test func labelsOfFormerNamesOfACopyStayHeld() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true }), vault = try VaultMoves(root: root)
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "For the talk", capturedWith: nil)
            let copy = try writer.copyNote(markdown: read(path, in: root).markdown + "\nMore", from: path)
            let name = (copy.name as NSString).deletingPathExtension
            for folder in ["Projects", "Thesis"] {
                try Data("Other".utf8).write(to: root.appendingPathComponent("\(folder)/\(copy.name)"))
            }
            let link = Data("[[\(name)|Private answer]]".utf8), note = VaultPath("Projects/Links.md")!
            try link.write(to: url(note, in: root))
            _ = try vault.renameNote(copy, to: "Copy")
            #expect(try Data(contentsOf: url(note, in: root)) == link)
            let access = try EvidenceAccess(log: log(in: root))
            #expect(!access.allowsLinkLabels(in: link, at: note))
            #expect(access.allows(path: copy, documentID: nil, isCapture: false), "The name itself is free")

            // An old link comes back, and link repair takes its label along with the next note of that name.
            let old = VaultPath("Projects/Old.md")!
            try Data("[Private answer](<../\(copy.value)>)".utf8).write(to: url(old, in: root))
            #expect(try writer.createNote(named: name, in: copy.parent) == copy)
            let moved = try vault.move(copy, to: talk)
            let repaired = try Data(contentsOf: url(old, in: root))
            #expect(try read(old, in: root).links.map(\.target) == [moved])
            let later = try EvidenceAccess(log: log(in: root))
            #expect(!later.allowsLinkLabels(in: repaired, at: old))
            #expect(try later.allows(path: moved, documentID: read(moved, in: root).metadata.id, isCapture: false))
        }
    }

    /// Two copies of one passage have the same protection. What the second one left behind has to stay.
    @Test func aNameThatAnotherCopyUsedMeanwhileStaysProtected() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true }), vault = try VaultMoves(root: root)
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "For the talk", capturedWith: nil)
            let text = try read(path, in: root).markdown + "\nMore"
            let first = try writer.copyNote(markdown: text, from: path), parked = root.appendingPathComponent("Parked.md")
            try FileManager.default.moveItem(at: url(first, in: root), to: parked)
            #expect(try writer.copyNote(markdown: text, from: path) == first)
            _ = try vault.move(first, to: talk)
            try FileManager.default.moveItem(at: parked, to: url(first, in: root))
            _ = try vault.renameNote(first, to: "Copy")
            #expect(try !EvidenceAccess(log: log(in: root)).allows(path: first, documentID: nil, isCapture: false))
        }
    }

    /// Nobody can file a passage whose record no longer fits. It must not be stuck with its name.
    @Test(arguments: [false, true])
    func aPassageThatCannotBeFiledCanBeRenamed(blind: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { blind }), vault = try VaultMoves(root: root)
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "For the talk", capturedWith: nil)
            #expect(throws: VaultMovesError.unfiledPassage(path)) { try vault.renameNote(path, to: "Renamed") }
            let text = try read(path, in: root).markdown
            let time = try #require(text.firstRange(of: /captured_at: 20\d\d/))
            try Data(text.replacingCharacters(in: time, with: "captured_at: 1999").utf8).write(to: url(path, in: root))
            #expect(try FilingService(root: root, model: nil).prepare(path) == nil)
            #expect(try vault.renameNote(path, to: "Renamed") == VaultPath("Inbox/Renamed.md"))
        }
    }

    private func log(in root: URL) throws -> VaultActivityLog {
        try VaultActivityLog(bytes: Data(contentsOf: root.appendingPathComponent(".folioweft/activity.jsonl")))
    }

    @Test func undoDeclinesForTakenOldPathAndWhenFinderMovedTheNoteAgain() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let moved = try vault.move(passage, to: talk)
            let move = try #require(try vault.recentActivity().first)
            let occupied = Data("Owner's new file\n".utf8)
            try occupied.write(to: url(passage, in: root))
            #expect(throws: VaultConventionError.occupiedDestination(passage)) { try vault.undo(move.id) }
            #expect(try Data(contentsOf: url(passage, in: root)) == occupied)
            try FileManager.default.removeItem(at: url(passage, in: root))
            let movedAgain = VaultPath("Thesis/Methods/A recognizable observation.md")!
            try FileManager.default.moveItem(at: url(moved, in: root), to: url(movedAgain, in: root))
            #expect(throws: VaultConventionError.noteMovedAgain) { try vault.undo(move.id) }
            #expect(FileManager.default.fileExists(atPath: url(movedAgain, in: root).path))
        }
    }

    @Test func undoRequiresTheLatestEffectiveMoveForEachNoteEvenAfterRevisitingTheSameFolder() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let firstPath = try vault.move(passage, to: talk)
            let first = try #require(try vault.recentActivity().first)
            let secondPath = try vault.move(firstPath, to: methods)
            let second = try #require(try vault.recentActivity().first)
            #expect(try vault.move(secondPath, to: talk) == firstPath)
            let third = try #require(try vault.recentActivity().first)

            try vault.move(secondPassage, to: methods)
            let independent = try #require(try vault.recentActivity().first)
            #expect(throws: VaultConventionError.noteMovedAgain) { try vault.undo(first.id) }
            try #require(FileManager.default.fileExists(atPath: url(firstPath, in: root).path))
            #expect(try VaultMoves.undoableMoveIDs(inNewestFirst: vault.recentActivity()) == [third.id, independent.id])

            #expect(try vault.undo(third.id) == secondPath)
            #expect(try VaultMoves.undoableMoveIDs(inNewestFirst: vault.recentActivity()) == [second.id, independent.id])
            #expect(try vault.undo(second.id) == firstPath)
            #expect(try VaultMoves.undoableMoveIDs(inNewestFirst: vault.recentActivity()) == [first.id, independent.id])
            #expect(try vault.undo(first.id) == passage)
            #expect(try vault.undo(independent.id) == secondPassage)
            #expect(try VaultMoves.undoableMoveIDs(inNewestFirst: vault.recentActivity()).isEmpty)
        }
    }

    @Test func annotationsAndAppFinderRenamesKeepStablePDFIdentityAndCitedPage() throws {
        try DisposableVaultFixture.withCopy { root in
            let original = try #require(try catalog(in: root).sources.first)
            let vault = try VaultMoves(root: root)
            let bytes = try Data(contentsOf: url(source, in: root))
            #expect(try vault.reconcileSources().isEmpty)
            let annotation = bytes + Data("\n% This PDF changed at its recorded path.\n".utf8)
            try annotation.write(to: url(source, in: root), options: .atomic)
            #expect(try vault.reconcileSources().isEmpty)
            let refreshed = try #require(try catalog(in: root).sources.first)
            #expect(refreshed.id == original.id && refreshed.path == source)
            #expect(refreshed.sha256 != original.sha256)

            let renamed = try vault.renamePDF(source, to: "Reading Notes (app)")
            #expect(try Data(contentsOf: url(renamed, in: root)) == annotation)
            #expect(try read(passage, in: root).links.first?.target == renamed)
            let finder = VaultPath("Sources/Reading Notes (Finder).pdf")!
            try FileManager.default.moveItem(at: url(renamed, in: root), to: url(finder, in: root))
            let scan = try #require(try vault.inspectSources())
            // A draft can first appear while a scan is already in flight.
            #expect(throws: VaultMovesError.unsavedLink(passage)) {
                try scan.reconcile(protecting: [passage: "A new draft with the old link removed."])
            }
            #expect(try read(passage, in: root).links.first?.target == renamed)
            #expect(try scan.reconcile(protecting: [:]).isEmpty)
            let updated = try #require(try catalog(in: root).sources.first)
            #expect(updated.id == original.id && updated.path == finder)
            let pdf = try #require(PDFDocument(url: url(finder, in: root)))
            for (notePath, number) in [(passage, 1), (secondPassage, 2)] {
                let note = try read(notePath, in: root)
                let quote = try #require(note.quote)
                #expect(note.links.first?.target == finder)
                #expect(note.links.first?.pdfPage == number)
                #expect(pdf.page(at: number - 1)?.string?.contains(quote) == true)
            }
            #expect(try activity(in: root).filter { if case .sourceRenamed = $0.event { true } else { false } }.count == 2)
        }
    }

    @Test func appRenameRequiresTheReaderBytesAndCanRetryAfterReloading() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let old = try catalog(in: root)
            let oldActivity = try activity(in: root)
            let loaded = try Data(contentsOf: url(source, in: root))
            let updated = loaded + Data("\n% An external annotation.\n".utf8)
            try updated.write(to: url(source, in: root), options: .atomic)

            let destination = VaultPath("Sources/Renamed after reload.pdf")!
            #expect(throws: VaultTransactionError.conflict(source)) {
                try vault.renamePDF(source, to: destination.name, expectedSourceBytes: loaded)
            }
            #expect(try catalog(in: root) == old)
            #expect(try activity(in: root) == oldActivity)
            #expect(try read(passage, in: root).links.first?.target == source)
            #expect(try VaultTransaction(root: root).inventory().sources == [source])
            #expect(try Data(contentsOf: url(source, in: root)) == updated)

            #expect(try vault.renamePDF(source, to: destination.name, expectedSourceBytes: updated) == destination)
            #expect(try Data(contentsOf: url(destination, in: root)) == updated)
            #expect(try read(passage, in: root).links.first?.target == destination)
        }
    }

    @Test func appRenameRepairsAliasCitationsAndKeepsASeparateCaseSensitiveFile() throws {
        try DisposableVaultFixture.withCopy { root in
            let alias = VaultPath("Sources/field reading notes.pdf")!
            let existing = try read(secondPassage, in: root)
            let markdown = existing.markdown.replacingOccurrences(
                of: "Field%20Reading%20Notes.pdf", with: "field%20reading%20notes.pdf"
            )
            try Data(markdown.utf8).write(to: url(secondPassage, in: root), options: .atomic)
            let supportsCase = try caseSensitive(root)
            let original = try Data(contentsOf: url(source, in: root))
            if supportsCase { try original.write(to: url(alias, in: root)) }
            #expect(try Data(contentsOf: url(alias, in: root)) == original)

            let index = try VaultIndex(root: root)
            let linked = supportsCase ? alias : source
            try index.rebuild()
            let preview = try index.search("observation window").first { $0.path == secondPassage }
            #expect(preview?.source == linked && preview?.page == 2)
            #expect(try index.passages(for: linked).contains { $0.path == secondPassage && $0.page == 2 })

            let renamed = try VaultMoves(root: root).renamePDF(source, to: "Retitled")
            let result = try read(secondPassage, in: root)
            let destination = supportsCase ? alias : renamed
            #expect(result.links.first?.target == destination)
            #expect(result.links.first?.pdfPage == 2)
            let pdf = try #require(PDFDocument(url: url(destination, in: root)))
            let quote = try #require(result.quote)
            #expect(pdf.page(at: 1)?.string?.contains(quote) == true)
            #expect(try Data(contentsOf: url(renamed, in: root)) == original)
            if supportsCase { #expect(try Data(contentsOf: url(alias, in: root)) == original) }
            try index.rebuild()
            let updated = try index.search("observation window").first { $0.path == secondPassage }
            #expect(updated?.source == destination && updated?.page == 2)
            #expect(try index.passages(for: destination).contains { $0.path == secondPassage && $0.page == 2 })
        }
    }

    @Test func appCaseOnlyRenameUsesNewSpellingAndRefusesAnIndependentOccupant() throws {
        try DisposableVaultFixture.withCopy { root in
            let renamed = VaultPath("Sources/Field reading notes.pdf")!
            let vault = try VaultMoves(root: root)
            let before = try #require(try catalog(in: root).sources.first)
            let bytes = try Data(contentsOf: url(source, in: root))
            let otherEntry = VaultPath("Sources/Independent hard link.pdf")!
            try FileManager.default.linkItem(at: url(source, in: root), to: url(otherEntry, in: root))
            #expect(throws: VaultConventionError.occupiedDestination(otherEntry)) {
                try vault.renamePDF(source, to: otherEntry.name)
            }
            #expect(try Data(contentsOf: url(otherEntry, in: root)) == bytes)
            try FileManager.default.removeItem(at: url(otherEntry, in: root))
            if try caseSensitive(root) {
                try bytes.write(to: url(renamed, in: root))
                #expect(throws: VaultConventionError.occupiedDestination(renamed)) {
                    try vault.renamePDF(source, to: renamed.name)
                }
                #expect(try Data(contentsOf: url(source, in: root)) == bytes)
                #expect(try Data(contentsOf: url(renamed, in: root)) == bytes)
                try FileManager.default.removeItem(at: url(renamed, in: root))
            }

            #expect(try vault.renamePDF(source, to: renamed.name) == renamed)
            let after = try #require(try catalog(in: root).sources.first)
            #expect(after.id == before.id && after.path == renamed)
            #expect(try VaultTransaction(root: root).inventory().sources == [renamed])
            #expect(try Data(contentsOf: url(renamed, in: root)) == bytes)
            #expect(try read(secondPassage, in: root).links.first?.target == renamed)
            #expect(try read(secondPassage, in: root).links.first?.pdfPage == 2)
        }
    }

    @Test func finderRetitleRepairsMissingAliasOnlyWithCheckedInsensitiveDirectory() throws {
        try DisposableVaultFixture.withCopy { root in
            let alias = VaultPath("Sources/field reading notes.pdf")!
            let renamed = VaultPath("Sources/Retitled in Finder.pdf")!
            let existing = try read(secondPassage, in: root)
            let markdown = existing.markdown.replacingOccurrences(
                of: "Field%20Reading%20Notes.pdf", with: "field%20reading%20notes.pdf"
            )
            try Data(markdown.utf8).write(to: url(secondPassage, in: root), options: .atomic)
            let supportsCase = try caseSensitive(root)
            try FileManager.default.moveItem(at: url(source, in: root), to: url(renamed, in: root))
            #expect(try VaultMoves(root: root).reconcileSources().isEmpty)
            #expect(try read(passage, in: root).links.first?.target == renamed)
            let citation = try read(secondPassage, in: root).links.first
            #expect(citation?.target == (supportsCase ? alias : renamed))
            #expect(citation?.pdfPage == 2)
        }
    }

    @Test func finderCaseAliasWinsOverHashCopyWhenTheRecordedSpellingStillOpensIt() throws {
        try DisposableVaultFixture.withCopy { root in
            let renamed = VaultPath("Sources/Field reading notes.pdf")!
            let staging = VaultPath("Sources/Rename staging.pdf")!
            let duplicate = VaultPath("Sources/Other copy.pdf")!
            let manager = FileManager.default
            let before = try #require(try catalog(in: root).sources.first)
            let bytes = try Data(contentsOf: url(source, in: root))
            try manager.moveItem(at: url(source, in: root), to: url(staging, in: root))
            try manager.moveItem(at: url(staging, in: root), to: url(renamed, in: root))
            if try !caseSensitive(root) {
                try bytes.write(to: url(duplicate, in: root))
                try (bytes + Data("\n% This PDF was annotated after the Finder rename.\n".utf8))
                    .write(to: url(renamed, in: root), options: .atomic)
            }
            #expect(try VaultMoves(root: root).reconcileSources().isEmpty)
            let after = try #require(try catalog(in: root).sources.first)
            #expect(after.id == before.id && after.path == renamed)
            let citation = try read(secondPassage, in: root).links.first
            #expect(citation?.target == renamed)
            #expect(citation?.pdfPage == 2)
        }
    }

    @Test func caseOnlyRenameRecoversTheStagedOriginalAlongWithItsCitationsAndCatalog() throws {
        try DisposableVaultFixture.withCopy { root in
            let renamed = VaultPath("Sources/Field reading notes.pdf")!
            let original = try #require(try catalog(in: root).sources.first)
            let bytes = try Data(contentsOf: url(source, in: root))
            let inode = try FileManager.default.attributesOfItem(atPath: url(source, in: root).path)[.systemFileNumber] as? NSNumber
            let vault = try VaultMoves(root: root)
            #expect(throws: SimulatedInterruption.stopped) {
                try vault.renamePDF(source, to: renamed.name) { _ in throw SimulatedInterruption.stopped }
            }
            #expect(try VaultTransaction(root: root).inventory().sources.isEmpty)
            #expect(try catalog(in: root).sources.first == original)
            #expect(try read(secondPassage, in: root).links.first?.target == source)

            _ = try VaultMoves(root: root)
            _ = try VaultMoves(root: root)
            #expect(try VaultTransaction(root: root).inventory().sources == [renamed])
            #expect(try Data(contentsOf: url(renamed, in: root)) == bytes)
            let newInode = try FileManager.default.attributesOfItem(atPath: url(renamed, in: root).path)[.systemFileNumber] as? NSNumber
            #expect(inode != nil && newInode == inode)
            let after = try #require(try catalog(in: root).sources.first)
            #expect(after.id == original.id && after.path == renamed)
            #expect(try read(secondPassage, in: root).links.first?.target == renamed)
            #expect(try activity(in: root).filter { if case .sourceRenamed = $0.event { true } else { false } }.count == 1)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".folioweft/transaction.json").path))
        }
    }

    @Test func caseOnlyRenameRecoveryDoesNotMistakeAnIdenticalNewFileForTheOriginal() throws {
        try DisposableVaultFixture.withCopy { root in
            let renamed = VaultPath("Sources/Field reading notes.pdf")!
            let bytes = try Data(contentsOf: url(source, in: root))
            let prior = try #require(try catalog(in: root).sources.first)
            let vault = try VaultMoves(root: root)
            #expect(throws: SimulatedInterruption.stopped) {
                try vault.renamePDF(source, to: renamed.name) { _ in throw SimulatedInterruption.stopped }
            }
            try bytes.write(to: url(renamed, in: root))
            #expect(throws: VaultTransactionError.pendingRecovery(renamed)) {
                try VaultMoves(root: root)
            }
            #expect(try Data(contentsOf: url(renamed, in: root)) == bytes)
            #expect(try catalog(in: root).sources.first == prior)
            let metadata = root.appendingPathComponent(".folioweft", isDirectory: true)
            let staged = try FileManager.default.contentsOfDirectory(at: metadata, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "old" }
            #expect(staged.count == 1)
            let original = try #require(staged.first)
            #expect(try Data(contentsOf: original) == bytes)
        }
    }

    @Test func ambiguousFinderRenameAsksOnceAndTheChoiceSurvivesReopening() throws {
        try DisposableVaultFixture.withCopy { root in
            let original = try #require(try catalog(in: root).sources.first)
            let renamed = VaultPath("Sources/Finder renamed.pdf")!
            let identical = VaultPath("Sources/Other copy.pdf")!
            try FileManager.default.copyItem(at: url(source, in: root), to: url(identical, in: root))
            let once = try VaultMoves(root: root)
            #expect(try once.reconcileSources().isEmpty)
            try FileManager.default.moveItem(at: url(source, in: root), to: url(renamed, in: root))
            let first = try once.reconcileSources()
            #expect(first.count == 1)
            #expect(first.first?.matchingPaths == [renamed, identical])
            #expect(try read(passage, in: root).links.first?.target == source)
            #expect(try VaultMoves(root: root).reconcileSources() == first)
            #expect(try questionCount(in: root) == 1)

            try once.resolveSource(original.id, to: renamed)
            #expect(try VaultMoves(root: root).reconcileSources().isEmpty)
            #expect(try catalog(in: root).sources.first?.path == renamed)
            #expect(try catalog(in: root).sources.first?.id == original.id)
            #expect(try questionCount(in: root) == 1)
            #expect(try read(passage, in: root).links.first?.target == renamed)
            #expect(try read(passage, in: root).links.first?.pdfPage == 1)
            #expect(FileManager.default.fileExists(atPath: url(identical, in: root).path))
        }
    }

    @Test func changedPDFMatchRequiresAReviewedQuestionBeforeItCanBeRelinked() throws {
        try DisposableVaultFixture.withCopy { root in
            let first = VaultPath("Sources/Copy A.pdf")!
            let second = VaultPath("Sources/Copy B.pdf")!
            let third = VaultPath("Sources/Copy C.pdf")!
            let bytes = try Data(contentsOf: url(source, in: root))
            for path in [first, second, third] {
                try bytes.write(to: url(path, in: root))
            }
            try FileManager.default.removeItem(at: url(source, in: root))
            let vault = try VaultMoves(root: root)
            let question = try #require(try vault.reconcileSources().first)
            #expect(question.matchingPaths == [first, second, third])
            let oldActivity = try activity(in: root)
            let updated = bytes + Data("\n% This candidate changed after opening the question.\n".utf8)
            try updated.write(to: url(first, in: root), options: .atomic)

            #expect(throws: VaultMovesError.staleSourceQuestion(question.source.id)) {
                try vault.resolveSource(question, to: first)
            }
            #expect(throws: VaultMovesError.staleSourceQuestion(question.source.id)) {
                try vault.resolveSource(question.source.id, to: first)
            }
            #expect(try activity(in: root) == oldActivity)
            #expect(try catalog(in: root).sources == [question.source])
            #expect(try read(passage, in: root).links.first?.target == source)

            let refreshed = try #require(try vault.reconcileSources().first)
            #expect(refreshed.matchingPaths == [second, third])
            try vault.resolveSource(refreshed, to: first)
            #expect(try catalog(in: root).sources == [
                SourceRecord(id: question.source.id, observation: SourceObservation(path: first, bytes: updated)),
            ])
            #expect(try read(passage, in: root).links.first?.target == first)
            #expect(try read(passage, in: root).links.first?.pdfPage == 1)
            #expect(try Data(contentsOf: url(first, in: root)) == updated)
        }
    }

    @Test func returnedSourceInvalidatesTheOpenQuestion() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let bytes = try Data(contentsOf: url(source, in: root))
            try FileManager.default.removeItem(at: url(source, in: root))
            let question = try #require(try vault.reconcileSources().first)
            let oldActivity = try activity(in: root)
            try bytes.write(to: url(source, in: root))

            #expect(throws: VaultMovesError.staleSourceQuestion(question.source.id)) {
                try vault.resolveSource(question, to: nil)
            }
            #expect(try activity(in: root) == oldActivity)
            #expect(try catalog(in: root).sources == [question.source])
            #expect(try read(passage, in: root).links.first?.target == source)
            #expect(try vault.reconcileSources().isEmpty)
        }
    }

    @Test func decliningARefreshedQuestionKeepsItResolvedUntilTheMatchesChangeAgain() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let bytes = try Data(contentsOf: url(source, in: root))
            try FileManager.default.removeItem(at: url(source, in: root))
            let question = try #require(try vault.reconcileSources().first)
            #expect(question.matchingPaths.isEmpty)
            let first = VaultPath("Sources/Copy A.pdf")!
            let second = VaultPath("Sources/Copy B.pdf")!
            for path in [first, second] {
                try bytes.write(to: url(path, in: root))
            }

            #expect(throws: VaultMovesError.staleSourceQuestion(question.source.id)) {
                try vault.resolveSource(question, to: nil)
            }
            let refreshed = try #require(try vault.reconcileSources().first)
            #expect(refreshed.matchingPaths == [first, second])
            try vault.resolveSource(refreshed, to: nil)
            #expect(try VaultMoves(root: root).reconcileSources().isEmpty)
            #expect(try catalog(in: root).sources == [question.source])
        }
    }

    @Test func missingPDFCanBeDeclinedAndUnmatchedReplacementIsAnExplicitChoice() throws {
        try DisposableVaultFixture.withCopy { root in
            let original = try #require(try catalog(in: root).sources.first)
            let sourceBytes = try Data(contentsOf: url(source, in: root))
            try FileManager.default.removeItem(at: url(source, in: root))
            let vault = try VaultMoves(root: root)
            let first = try vault.reconcileSources()
            #expect(first.count == 1 && first.first?.matchingPaths.isEmpty == true)
            // A PDF whose bytes changed during the rename cannot be chosen automatically.
            let replacement = VaultPath("Sources/Annotated replacement.pdf")!
            try (sourceBytes + Data("\n% Changed during the rename.\n".utf8)).write(to: url(replacement, in: root))
            #expect(try vault.sourceAlternatives(excluding: original.id) == [replacement])
            try vault.resolveSource(original.id, to: replacement)
            #expect(try read(passage, in: root).links.first?.target == replacement)

            try FileManager.default.removeItem(at: url(replacement, in: root))
            #expect(try vault.reconcileSources().count == 1)
            try vault.resolveSource(original.id, to: nil)
            #expect(try VaultMoves(root: root).reconcileSources().isEmpty)
            #expect(try catalog(in: root).sources.first?.path == replacement)
            #expect(try questionCount(in: root) == 2)
        }
    }

    @Test func filingFoldersExcludeProtectedSubtreesAndStaleChoiceCannotMove() throws {
        try DisposableVaultFixture.withCopy { root in
            let manager = FileManager.default
            for path in ["Inbox/Queued", "Sources/Nested", "Projects/.Hidden/Inner", "Empty folder"] {
                try manager.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            try manager.createSymbolicLink(at: root.appendingPathComponent("Pointer"), withDestinationURL: url(talk, in: root))
            let vault = try VaultMoves(root: root)
            #expect(try vault.candidateFolders().map(\.value) == [
                "Empty folder", "Projects", "Projects/Talk", "Thesis", "Thesis/Methods",
            ])
            #expect(throws: VaultTransactionError.conflict(passage)) {
                try vault.move(passage, to: talk, expectedMarkdown: "stale")
            }
            #expect(try vault.recentActivity().isEmpty)
            #expect(FileManager.default.fileExists(atPath: url(passage, in: root).path))
            #expect(throws: VaultMovesError.unavailableFolder(VaultPath("Inbox/Queued")!)) {
                try vault.move(passage, to: VaultPath("Inbox/Queued")!)
            }
        }
    }

    @Test func filingMoveRejectsAnActivitySnapshotChangedAfterValidation() throws {
        try DisposableVaultFixture.withCopy { root in
            let vault = try VaultMoves(root: root)
            let files = try VaultTransaction(root: root)
            let note = try read(passage, in: root)
            let noteID = try #require(note.metadata.id)
            let originalLink = try files.read(outline)
            let reviewedActivity = try VaultActivityFile(reading: files.read)
            let competingChoice = VaultActivity(
                id: UUID(), occurredAt: .now,
                event: .filingChoice(noteID: noteID, choice: .leftInInbox, suggestionWasShown: false)
            )
            let updatedActivity = try reviewedActivity.change(appending: [competingChoice])
            try files.commit([updatedActivity])
            let filingChoice = VaultActivity(
                id: UUID(), occurredAt: .now,
                event: .filingChoice(noteID: noteID, choice: .choseAnother(folder: talk), suggestionWasShown: false)
            )

            #expect(throws: VaultTransactionError.conflict(VaultActivityFile.path)) {
                try vault.move(passage, to: talk, expectedMarkdown: note.markdown,
                               recording: [filingChoice], basedOn: reviewedActivity)
            }
            let destination = VaultPath(talk.value + "/" + passage.name)!
            #expect(try files.read(destination) == nil)
            #expect(try files.read(passage) == Data(note.markdown.utf8))
            #expect(try files.read(outline) == originalLink)
            #expect(try files.read(VaultActivityFile.path) == updatedActivity.replacement)
        }
    }

    private func questionCount(in root: URL) throws -> Int {
        try activity(in: root).filter { if case .sourceQuestion = $0.event { true } else { false } }.count
    }

    private func activity(in root: URL) throws -> [VaultActivity] {
        try VaultActivityLog(bytes: Data(contentsOf: root.appendingPathComponent(".folioweft/activity.jsonl"))).records
    }

    private func catalog(in root: URL) throws -> SourceCatalog {
        try JSONDecoder().decode(SourceCatalog.self, from: Data(contentsOf: root.appendingPathComponent(".folioweft/sources.json")))
    }

    private func caseSensitive(_ root: URL) throws -> Bool {
        let value = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        return try #require(value as Bool?)
    }

    private func url(_ path: VaultPath, in root: URL) -> URL {
        root.appendingPathComponent(path.value)
    }

    private func read(_ path: VaultPath, in root: URL) throws -> NoteDocument {
        try NoteDocument(path: path, bytes: Data(contentsOf: url(path, in: root)))
    }
}
