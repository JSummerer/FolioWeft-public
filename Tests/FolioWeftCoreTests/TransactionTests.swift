import Darwin
import Foundation
import Testing
@testable import FolioWeftCore

struct TransactionTests {
    private let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
    private let note = VaultPath("Inbox/Interruption example.md")!
    private let activity = VaultPath(".folioweft/activity.jsonl")!
    private let checklist = VaultPath("Reading checklist.md")!
    private let journal = VaultPath(".folioweft/transaction.json")!

    private enum SimulatedInterruption: Error { case stopped }

    @Test func anIndependentVaultLockStillStopsReadersAndWriters() throws {
        try withDisposableCopy { root in
            let writer = try VaultTransaction(root: root)
            let marker = open(root.appendingPathComponent(".folioweft/disposable").path, O_RDONLY | O_CLOEXEC)
            try #require(marker >= 0)
            defer { close(marker) }
            try #require(flock(marker, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: VaultTransactionError.busy) { try writer.withStableRead { _ in () } }
            let change = VaultTransaction.Change(path: note, expected: nil, replacement: Data("Deferred".utf8))
            #expect(throws: VaultTransactionError.busy) { try writer.commit([change]) }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(journal.value).path))
            #expect(try writer.read(note) == nil)
            try #require(flock(marker, LOCK_UN) == 0)
            try writer.commit([change])
        }
    }

    @Test func resumesCaptureAfterAnInterruptionAndKeepsLaterOwnerEdits() throws {
        try withDisposableCopy { root in
            let writer = try VaultTransaction(root: root)
            let before = try #require(try writer.read(activity))
            let original = Data("Why I saved this.\n\n> Example passage.\n".utf8)
            let ownerEdit = original + Data("\nA later annotation.\n".utf8)
            let capture = VaultActivity(
                id: UUID(), occurredAt: .now,
                event: .capture(noteID: UUID(), path: note, originalMarkdown: String(decoding: original, as: UTF8.self))
            )
            let recorded = try VaultActivityLog(bytes: before).appending(capture)
            let writes = [
                VaultTransaction.Change(path: note, expected: nil, replacement: original),
                VaultTransaction.Change(path: activity, expected: before, replacement: recorded),
            ]
            #expect(throws: SimulatedInterruption.stopped) {
                try writer.commit(writes) { _ in throw SimulatedInterruption.stopped }
            }
            #expect(try writer.read(note) == original)
            #expect(try writer.read(activity) == before)
            try ownerEdit.write(to: root.appendingPathComponent(note.value), options: .atomic)

            let relaunched = try VaultTransaction(root: root)
            try relaunched.recover()
            try relaunched.recover()
            #expect(try relaunched.read(note) == ownerEdit)
            #expect(try relaunched.read(activity) == recorded)
            #expect(try VaultActivityLog(bytes: recorded).records.last?.id == capture.id)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(journal.value).path))
        }
    }

    @Test(arguments: [true, false], [true, false])
    func interruptedMoveKeepsOriginalUntilTheDestinationIsVerified(
        removeDestination: Bool, stopAfterRemovingSource: Bool
    ) throws {
        try withDisposableCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(checklist))
            let id = UUID()
            let moved = Data("---\nid: \(id.uuidString)\n---\n".utf8) + original
            let before = try #require(try files.read(activity))
            let move = VaultMove(noteID: id, from: checklist, to: note)
            let receipt = VaultActivity(id: UUID(), occurredAt: Date(), event: .move(move))
            let recorded = try VaultActivityLog(bytes: before).appending(receipt)
            let changes: [VaultTransaction.Change] = [
                .init(path: note, expected: nil, replacement: moved),
                .init(path: checklist, expected: original, replacement: nil),
                .init(path: activity, expected: before, replacement: recorded),
            ]
            let stop = stopAfterRemovingSource ? checklist : note
            #expect(throws: SimulatedInterruption.stopped) {
                try files.commit(changes) { if $0 == stop { throw SimulatedInterruption.stopped } }
            }
            let url = root.appendingPathComponent(note.value)
            let foreign = Data("An unrelated file.".utf8)
            if removeDestination {
                try FileManager.default.removeItem(at: url)
            } else {
                try foreign.write(to: url, options: .atomic)
            }
            let relaunched = try VaultTransaction(root: root)
            for _ in 0..<2 {
                #expect(throws: VaultTransactionError.pendingRecovery(note)) { try relaunched.recover() }
                let report = try relaunched.inspectRecovery()
                #expect(report.pendingTransaction && !report.damagedHistory)
                let conflict = try #require(report.files.first { $0.path == note })
                #expect(conflict.versions.contains { Data($0.text.utf8) == moved })
                #expect(conflict.versions.contains { Data($0.text.utf8) == foreign } == !removeDestination)
                #expect(try files.read(note) == (removeDestination ? nil : foreign))
                #expect(try files.read(activity) == before)
                let metadata = root.appendingPathComponent(".folioweft")
                let contents = try FileManager.default.contentsOfDirectory(at: metadata, includingPropertiesForKeys: nil)
                #expect(contents.contains { $0.lastPathComponent == "transaction.json" })
                if stopAfterRemovingSource {
                    let backup = try #require(contents.first { $0.pathExtension == "old" })
                    #expect(try Data(contentsOf: backup) == original)
                    let row = try #require(report.files.first { $0.path.name == backup.lastPathComponent })
                    #expect(row.versions.first.map { Data($0.text.utf8) } == original)
                } else {
                    #expect(try files.read(checklist) == original)
                }
            }

            // After the owner restores the intended version, retry is safe and idempotent.
            try moved.write(to: url, options: .atomic)
            try relaunched.recover()
            try relaunched.recover()
            #expect(try files.read(note) == moved)
            #expect(try files.read(checklist) == nil)
            #expect(try files.read(activity) == recorded)
        }
    }

    @Test func damagedHistoryStopsReplayAndNeverShowsPrivateRowsOrHeldVersions() throws {
        try withDisposableCopy { root in
            let files = try VaultTransaction(root: root)
            let capture = VaultPath("Inbox/A recognizable observation.md")!
            let original = try #require(try files.read(capture))
            let identity = try #require(try NoteDocument(path: capture, bytes: original).metadata.id)
            let before = try #require(try files.read(activity))
            let hold = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: identity))
            let held = try VaultActivityLog(bytes: before).appending(hold)
            let history = root.appendingPathComponent(activity.value)
            try held.write(to: history, options: .atomic)
            let revised = original + Data("\nPrivate draft.\n".utf8)
            #expect(throws: SimulatedInterruption.stopped) {
                try files.commit([.init(path: capture, expected: original, replacement: revised)],
                                 beforeSwap: { _ in throw SimulatedInterruption.stopped }, afterApplying: { _ in })
            }
            let pending = try files.inspectRecovery()
            #expect(pending.needsRecovery && !pending.damagedHistory)
            #expect(pending.files.allSatisfy { $0.versions.isEmpty })

            let damaged = before + Data("<<<<<<< local\n".utf8) + held.dropFirst(before.count)
            try damaged.write(to: history, options: .atomic)
            let metadata = root.appendingPathComponent(".folioweft")
            func snapshot() throws -> [URL: Data] {
                let names = try FileManager.default.contentsOfDirectory(at: metadata, includingPropertiesForKeys: nil)
                return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: $0)) })
            }
            let first = try snapshot()
            #expect(throws: DecodingError.self) { try files.prepareForOpening() }
            let report = try files.inspectRecovery()
            #expect(report.pendingTransaction && report.damagedHistory)
            #expect(report.files.first { $0.path == activity }?.status.contains("line 3") == true)
            #expect(report.files.allSatisfy { $0.versions.isEmpty })
            #expect(try files.read(capture) == original)
            #expect(try snapshot() == first)

            try held.write(to: history, options: .atomic)
            try files.prepareForOpening()
            #expect(try files.read(capture) == revised)
            #expect(try files.read(activity) == held)
        }
    }

    @Test func aDifferentValidHistoryCannotAuthorizeReplayOrPreviews() throws {
        try withDisposableCopy { root in
            let files = try VaultTransaction(root: root)
            let capture = VaultPath("Inbox/A recognizable observation.md")!
            let original = try #require(try files.read(capture))
            let before = try #require(try files.read(activity))
            let log = try VaultActivityLog(bytes: before)
            let choice = VaultActivity(id: UUID(), occurredAt: .now, event: .sourceChoice(sourceID: UUID(), chosenPath: nil))
            let identity = try #require(try NoteDocument(path: capture, bytes: original).metadata.id)
            let hold = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: identity))
            let held = try log.appending(hold)
            let changes: [VaultTransaction.Change] = [
                .init(path: capture, expected: original, replacement: original + Data("\nAnnotation.".utf8)),
                .init(path: activity, expected: before, replacement: try log.appending(choice)),
            ]
            #expect(throws: SimulatedInterruption.stopped) {
                try files.commit(changes, beforeSwap: { _ in throw SimulatedInterruption.stopped }, afterApplying: { _ in })
            }
            try held.write(to: root.appendingPathComponent(activity.value), options: .atomic)
            #expect(throws: VaultTransactionError.pendingRecovery(activity)) { try files.prepareForOpening() }
            let report = try files.inspectRecovery()
            #expect(report.files.allSatisfy { $0.versions.isEmpty })
            #expect(try files.read(capture) == original)
            #expect(try files.read(activity) == held)
        }
    }

    @Test func anUnreadableJournalNeverConsumesOrPreviewsItsBackups() throws {
        try withDisposableCopy { root in
            let files = try VaultTransaction(root: root)
            let secret = Data("private review payload".utf8)
            let names = ["transaction.json", "transaction.progress", "transaction.tmp", "transaction-unknown-0.old"]
            let urls = names.map { root.appendingPathComponent(".folioweft/" + $0) }
            for url in urls { try secret.write(to: url) }
            #expect(throws: VaultTransactionError.invalidJournal) { try files.prepareForOpening() }
            let report = try files.inspectRecovery()
            #expect(report.needsRecovery)
            #expect(Set(names).isSubset(of: Set(report.files.map { $0.path.name })))
            #expect(report.files.allSatisfy { $0.versions.isEmpty })
            for url in urls { #expect(try Data(contentsOf: url) == secret) }
        }
    }

    @Test func destinationCanDisappearDuringAMoveWithoutAnAppRestart() throws {
        try withDisposableCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(checklist))
            #expect(throws: VaultTransactionError.pendingRecovery(note)) {
                try files.commit([
                    .init(path: note, expected: nil, replacement: original),
                    .init(path: checklist, expected: original, replacement: nil),
                ]) { path in
                    if path == note { try FileManager.default.removeItem(at: root.appendingPathComponent(path.value)) }
                }
            }
            #expect(try files.read(checklist) == original)
        }
    }

    @Test func stalePreconditionsPreventAnyTransactionWrite() throws {
        try withDisposableCopy { root in
            let writer = try VaultTransaction(root: root)
            let owner = try #require(try writer.read(checklist))
            let untouched = Data("Untouched\n".utf8)
            #expect(throws: VaultTransactionError.conflict(checklist)) {
                try writer.commit([
                    .init(path: note, expected: nil, replacement: untouched),
                    .init(path: checklist, expected: Data("stale".utf8), replacement: nil),
                ])
            }
            #expect(try writer.read(note) == nil)
            #expect(try writer.read(checklist) == owner)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(journal.value).path))
        }
    }

    @Test func conflictingRecoveryKeepsTheUnappliedOwnerFile() throws {
        try withDisposableCopy { root in
            let writer = try VaultTransaction(root: root)
            let owner = try #require(try writer.read(checklist))
            let first = Data("Already installed\n".utf8)
            #expect(throws: SimulatedInterruption.stopped) {
                try writer.commit([
                    .init(path: note, expected: nil, replacement: first),
                    .init(path: checklist, expected: owner, replacement: nil),
                ]) { _ in throw SimulatedInterruption.stopped }
            }
            let ownerEdit = owner + Data("\nLatest owner text.\n".utf8)
            try ownerEdit.write(to: root.appendingPathComponent(checklist.value), options: .atomic)
            #expect(throws: VaultTransactionError.pendingRecovery(checklist)) { try writer.recover() }
            #expect(try writer.read(note) == first)
            #expect(try writer.read(checklist) == ownerEdit)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(journal.value).path))
        }
    }

    @Test func replacementsAndRemovalsRecoverWithNestedDestinations() throws {
        try withDisposableCopy { root in
            let writer = try VaultTransaction(root: root)
            let original = try #require(try writer.read(checklist))
            let destination = VaultPath("Projects/Talk/New folder/Reading checklist.md")!
            #expect(throws: SimulatedInterruption.stopped) {
                try writer.commit([
                    .init(path: checklist, expected: original, replacement: nil),
                    .init(path: destination, expected: nil, replacement: original),
                ]) { _ in throw SimulatedInterruption.stopped }
            }
            #expect(try writer.read(checklist) == nil)
            #expect(try writer.read(destination) == nil)
            try writer.recover()
            #expect(try writer.read(checklist) == nil)
            #expect(try writer.read(destination) == original)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(journal.value).path))
        }
    }

    @Test func pathSymlinksAndARevokedMarkerAreRejected() throws {
        try withDisposableCopy { root in
            try withDisposableCopy { second in
                let manager = FileManager.default
                let outside = second.appendingPathComponent(checklist.value)
                let before = try Data(contentsOf: outside)
                try manager.createSymbolicLink(at: root.appendingPathComponent("linked.md"), withDestinationURL: outside)
                try manager.createSymbolicLink(at: root.appendingPathComponent("linked-directory"), withDestinationURL: second)
                let writer = try VaultTransaction(root: root)
                #expect(try writer.fileStamp(at: checklist) == writer.inventory().noteStamps[checklist])
                #expect(try writer.fileStamp(at: note) == nil)
                for path in [VaultPath("linked.md")!, VaultPath("linked-directory/Reading checklist.md")!] {
                    #expect(throws: VaultTransactionError.unsafePath(path)) { try writer.read(path) }
                    #expect(throws: VaultTransactionError.unsafePath(path)) { try writer.fileStamp(at: path) }
                    #expect(throws: VaultTransactionError.unsafePath(path)) {
                        try writer.commit([.init(path: path, expected: nil, replacement: Data())])
                    }
                }
                #expect(try Data(contentsOf: outside) == before)
                try manager.removeItem(at: root.appendingPathComponent(".folioweft/disposable"))
                #expect(throws: VaultConventionError.missingDisposableMarker) {
                    try writer.commit([.init(path: note, expected: nil, replacement: Data())])
                }
            }
        }
    }

    private func withDisposableCopy(_ use: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("folioweft-test-\(UUID().uuidString)", isDirectory: true)
        try manager.copyItem(at: fixture, to: root)
        defer { try? manager.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        try use(root)
    }
}
