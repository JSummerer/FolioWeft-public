import Foundation
import GRDB
import Testing
import os
@testable import FolioWeftCore

struct SuggestionHistoryTests {
    private let idea = VaultPath("Idea.md")!
    private let target = VaultPath("Record.md")!
    private let token = "ViolaObservatory"
    private let identity = UUID()
    private let phrase = "the blue heron returned to the marsh in the late afternoon"

    private func write(_ text: String, _ path: VaultPath, _ root: URL, id: UUID? = nil) throws {
        let header = id.map { "---\nid: \($0.uuidString)\n---\n" } ?? ""
        try Data((header + text).utf8).write(to: root.appendingPathComponent(path.value))
    }

    private func make(_ root: URL, now: @escaping @Sendable () -> Date = Date.init) throws -> SuggestionHistory {
        let index = try VaultIndex(root: root)
        try index.rebuild()
        return SuggestionHistory(index: index, directory: root.deletingLastPathComponent().appendingPathComponent("Local"),
                                 now: now)
    }

    private func choice(_ path: VaultPath, in history: SuggestionHistory) throws -> HistoryTarget {
        try #require(history.timeline().targets.first { $0.id == path })
    }

    /// Make the expected negatives reproducible in dense filters. Random
    /// per-vault keys can legitimately give an absent key a positive result.
    private func enableWithFixedKey(_ level: HistoryLevel, in history: SuggestionHistory) throws {
        try history.setLevel(level)
        let queue = try #require(try history.store.open())
        let fixed = HistorySettings(level: level, seed: Data(repeating: 7, count: 32))
        try queue.write { db in
            try db.execute(sql: "UPDATE settings SET value = ?", arguments: [try JSONEncoder().encode(fixed)])
        }
    }

    @Test func offAndAbandonedSearchesLeaveNoTraceAndClearingRejectsPendingWrites() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(token + " spectrometer", target, root)
            let history = try make(root)
            let off = try history.prepare(.words(nil), for: idea)
            #expect(try history.level() == .off)
            #expect(!off.canRecord)
            #expect(try !history.recordShown(off))
            #expect(!FileManager.default.fileExists(atPath: history.store.file.path))
            try history.setLevel(.shown)
            let answer = try history.prepare(.words(nil), for: idea)
            #expect(try answer.evidence.json() == off.evidence.json())
            #expect(try history.timeline().searches.isEmpty)
            #expect(try history.recordShown(answer))
            #expect(try history.recordShown(answer))
            let first = try #require(history.timeline().searches.first)
            #expect(try history.timeline().searches.count == 1)
            #expect(first.items.count == 1 && first.items.first?.correction == nil)
            try history.correct(first.id, rank: 1, correction: .wrongPage)
            #expect(try history.timeline().searches.first?.items.first?.correction == .wrongPage)
            try history.correct(first.id, rank: 1, correction: nil)
            #expect(try history.timeline().searches.first?.items.first?.correction == nil)
            let pending = try history.prepare(.words(nil), for: idea)
            try history.setLevel(.off)
            #expect(try !history.recordShown(pending))
            #expect(try history.timeline().searches.count == 1)
            try history.clear()
            try history.setLevel(.shown)
            #expect(try !history.recordShown(answer))
            #expect(try history.timeline().searches.isEmpty)
        }
    }

    /// The history has to name the page the owner was offered.
    @Test func aRecordedSuggestionNamesThePageItOpens() throws {
        try DisposableVaultFixture.withCopy { root in
            let cite = { (page: Int) in "[p. \(page)](Sources/Field%20Reading%20Notes.pdf#page=\(page))" }
            try write(token, idea, root)
            try write("About something else, \(cite(1)).\n\nThe \(token) is described on \(cite(2)).\n", target, root)
            let history = try make(root)
            try history.setLevel(.shown)
            let answer = try history.prepare(.words(nil), for: idea)
            let match = try #require(answer.evidence.matches.first { $0.path == target })
            #expect(match.location?.page?.number == 2 && match.page == 1)
            #expect(try history.recordShown(answer))
            let item = try #require(try history.timeline().searches.first?.items.first { $0.path == target })
            #expect(item.page == 2)
        }
    }

    @Test func omittedCandidatesAreDistinguishedWithoutSavingThePoolOrProse() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let paths = (0..<14).map { VaultPath(String(format: "Spectrometer %02d.md", $0))! }
            for path in paths { try write(token + " rareword", path, root) }
            try write(phrase, target, root)
            let history = try make(root)
            try enableWithFixedKey(.candidates, in: history)
            let answer = try history.prepare(.words(token + " otherFocusPrivate"), for: idea)
            let receipt = try #require(answer.pending?.receipt)
            #expect(receipt.items.count == 8)
            #expect(receipt.items.filter { $0.cut == nil }.count == 5)
            #expect(answer.evidence.matches.map(\.path) == Array(paths.prefix(5)))
            #expect(try history.recordShown(answer))
            let bytes = try Data(contentsOf: history.store.file)
            for value in [token, "otherFocusPrivate", "rareword", "Spectrometer", "Idea.md", phrase] {
                #expect(bytes.range(of: Data(value.utf8)) == nil)
            }
            #expect(try history.report(answer.id, target: choice(paths[5], in: history), passage: 0) == .previewLimit(rank: 6))
            #expect(try history.report(answer.id, target: choice(paths[13], in: history)) == .possibleCandidate)
            #expect(try history.report(answer.id, target: choice(target, in: history)) == .retrievalMiss)
            #expect(try history.report(answer.id, target: choice(paths[0], in: history)) == .shown(rank: 1))
            try history.index.rebuild()
            #expect(try history.report(answer.id, target: choice(target, in: history), passage: 0) == .unknownRevision)
            let miss = try #require(history.timeline().searches.first?.reports.first)
            try history.retract(miss.id, from: answer.id)
            #expect(try history.timeline().searches.first?.reports.count == 4)
            #expect(throws: EvidenceError.unavailable) {
                try history.correct(answer.id, rank: 6, correction: .wrongMatch)
            }
        }
    }

    @Test func emptySearchSurvivesReopeningAndSeparatesLateAdditionsFromTrueMisses() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root, id: identity)
            let late = VaultPath("Added later.md")!
            let history = try make(root)
            try history.setLevel(.passages)
            let answer = try history.prepare(.words(nil), for: idea)
            #expect(answer.evidence.matches.isEmpty)
            #expect(try history.recordShown(answer))
            let repeatSearch = try history.prepare(.words(nil), for: idea)
            #expect(try history.recordShown(repeatSearch))
            let queue = try #require(try history.store.open())
            let count = try history.timeline().targets.count
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == count)
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM period") } == count)
            try write(phrase, late, root, id: UUID())
            let moved = VaultPath("Thesis/Renamed.md")!
            try FileManager.default.moveItem(at: root.appendingPathComponent(target.value),
                                             to: root.appendingPathComponent(moved.value))
            try write("New introduction.\n\n" + phrase, moved, root, id: identity)
            let reopened = try make(root)
            #expect(try reopened.level() == .passages)
            let current = try reopened.prepare(.words(nil), for: idea)
            #expect(try reopened.recordShown(current))
            #expect(try reopened.report(answer.id, target: choice(moved, in: reopened), passage: 1) == .retrievalMiss)
            #expect(try reopened.report(answer.id, target: choice(late, in: reopened), passage: 0) == .outsideSnapshot)
            #expect(try reopened.report(current.id, target: choice(late, in: reopened), passage: 0) == .retrievalMiss)
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == count + 2)
        }
    }

    @Test func externalEditsStayUncertainEvenWhenARevisionLooksLikely() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let intro = "Site and weather\n\n"
            try write(intro + phrase, target, root, id: identity)
            let history = try make(root)
            try history.setLevel(.passages)
            let before = try history.prepare(.words(nil), for: idea)
            try history.recordShown(before)
            let old = try choice(target, in: history)
            let revised = phrase.replacingOccurrences(of: "returned", with: "did not return")
            try write(intro + revised, target, root, id: identity)
            try history.index.refresh()
            #expect(throws: EvidenceError.stale) { try history.report(before.id, target: old, passage: 1) }
            let possible = try history.report(before.id, target: choice(target, in: history), passage: 1)
            #expect(possible == .likelyRevision)
            #expect(possible.unresolved)
            #expect(try history.timeline().searches.first?.reports.first?.earlierNote == .retrievalMiss)
            try write(intro + phrase + "\n\n" + phrase, target, root, id: identity)
            try history.index.refresh()
            #expect(try history.report(before.id, target: choice(target, in: history), passage: 1) == .uncertainIdentity)
            try write(intro + "A new conclusion.", target, root, id: identity)
            try history.index.refresh()
            #expect(try history.report(before.id, target: choice(target, in: history), passage: 1) == .uncertainIdentity)
        }
    }

    @Test func aSurvivingOriginalMakesAnEditedCopyAmbiguousAfterRelaunch() throws {
        try DisposableVaultFixture.withCopy { root in
            let start = Date()
            let old = try make(root, now: { start })
            try write(token, idea, root)
            try write("Field trip\n\n" + phrase, target, root, id: identity)
            try old.index.refresh()
            try enableWithFixedKey(.passages, in: old)
            let search = try old.prepare(.words(nil), for: idea)
            try old.recordShown(search)
            let revised = phrase.replacingOccurrences(of: "returned", with: "did not return")
            try write("Field trip\n\n" + revised + "\n\nOriginal observations\n\n" + phrase, target, root, id: identity)
            let now = try make(root, now: { start.addingTimeInterval(35 * 86400) })
            let note = try choice(target, in: now)
            let copy = try now.report(search.id, target: note, passage: 1)
            #expect(copy == .uncertainIdentity)
            #expect(try now.timeline().searches.first?.reports.first?.earlierNote == .retrievalMiss)
            #expect(try now.report(search.id, target: note, passage: 3) == .retrievalMiss)
        }
    }

    @Test func aSharedNeighborCannotResolveSplitOrCombinedPassages() {
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let note = key.digest("note", "survey")
        let first = "Blue herons appeared during twelve visits in early spring."
        let second = "White storks migrated across the plain shortly after the snow melted."
        func passages(_ parts: [String]) -> SearchablePassages {
            SearchablePassages(parts.joined(separator: "\n\n"), note: note, key: key)
        }
        let combined = passages(["Field trip", first + " " + second, "Conclusions"])
        let split = passages(["Field trip", first, "Later observations", second, "End"])
        let firstPart = split.continuity(at: 1, with: combined.fingerprints)
        let merge = combined.continuity(at: 1, with: split.fingerprints)
        #expect(firstPart == .uncertain)
        #expect(merge == .uncertain)
    }

    @Test func aShortFragmentCanDisplaceANeighborWithoutProvidingWordSamples() {
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let note = key.digest("note", "survey")
        func passages(_ parts: [String]) -> SearchablePassages {
            SearchablePassages(parts.joined(separator: "\n\n"), note: note, key: key)
        }
        let combined = passages(["Intro", phrase + " again", "End"])
        let split = passages(["Intro", phrase, "again", "End"])
        #expect(split.continuity(at: 1, with: combined.fingerprints) == .uncertain)
        #expect(combined.continuity(at: 1, with: split.fingerprints) == .uncertain)
        #expect(combined.continuity(at: 1, with: [split.fingerprints[1]]) == .uncertain)
        let edited = passages(["Intro", phrase + " yesterday", "Revised conclusion"])
        #expect(edited.continuity(at: 1, with: combined.fingerprints) == .likelyRevision)
        let atEnd = passages(["Intro", phrase, "again"])
        let joined = passages(["Intro", phrase + " again"])
        #expect(atEnd.continuity(at: 1, with: joined.fingerprints) == .uncertain)
        #expect(joined.continuity(at: 1, with: atEnd.fingerprints) == .uncertain)
    }

    @Test func aMergeBesideAnotherEditCanHideTheLostParagraphBoundary() {
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let note = key.digest("note", "survey")
        func passages(_ parts: [String]) -> SearchablePassages {
            SearchablePassages(parts.joined(separator: "\n\n"), note: note, key: key)
        }
        // A short former paragraph leaves too little phrase evidence.
        // Its other neighbour has also been edited. Check both directions.
        let before = passages(["Intro", "Early report", "A crane and", phrase, "End"])
        let joined = passages(["Intro", "Later report", "A crane and " + phrase, "End"])
        #expect(joined.continuity(at: 2, with: before.fingerprints) == .uncertain)
        #expect(before.continuity(at: 3, with: joined.fingerprints) == .uncertain)
        let next = passages(["Intro", phrase, "and a crane", "Early report"])
        let appended = passages(["Intro", phrase + " and a crane", "Later report"])
        #expect(appended.continuity(at: 1, with: next.fingerprints) == .uncertain)
        #expect(next.continuity(at: 1, with: appended.fingerprints) == .uncertain)

        let intact = passages(["Intro", "Later report", "A crane with", phrase + " again", "End"])
        #expect(intact.continuity(at: 3, with: before.fingerprints) == .likelyRevision)
    }

    @Test func heldCapturesAndTheirReferrersNeverReachTheChooserOrLedger() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: VaultPath("Sources/Field Reading Notes.pdf")!, page: 1,
                                          quote: token, reason: "Secret", capturedWith: nil)
            try write(token, idea, root)
            try write("[\(token)](\(held.relativeLink(from: target)))", target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            #expect(result.evidence.matches.isEmpty)
            try history.recordShown(result)
            let options = try history.timeline().targets.map(\.id)
            #expect(!options.contains(held) && !options.contains(target))
            let queue = try #require(try history.store.open())
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == options.count)
            #expect(throws: EvidenceError.unavailable) { try history.prepare(.words(nil), for: held) }
        }
    }

    @Test func noUsableWordsAreNotEvidenceOfAFailedSearch() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("AI", idea, root)
            try write("AI", target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            for focus: String? in [nil, "AI"] {
                let result = try history.prepare(.words(focus), for: idea)
                #expect(result.evidence.terms.isEmpty && result.evidence.matches.isEmpty)
                try history.recordShown(result)
                let outcome = try history.report(result.id, target: choice(target, in: history))
                #expect(outcome == .noSearchableWords && outcome.unresolved)
            }
        }
    }

    @Test func replacingAnOpenVaultCannotReuseItsConsent() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let pending = try history.prepare(.words(nil), for: idea)
            let old = root.deletingLastPathComponent().appendingPathComponent("Original")
            try FileManager.default.moveItem(at: root, to: old)
            try FileManager.default.copyItem(at: old, to: root)
            try write("Different vault", idea, root)
            #expect((try? history.recordShown(pending)) != true)
            try history.index.refresh()
            let answer = try history.prepare(.words(nil), for: idea)
            #expect(!answer.canRecord)
            #expect((try? history.recordShown(answer)) != true)
            #expect((try? history.level()) != .passages)
            let replacement = try make(root)
            #expect(try replacement.level() == .off)
            #expect(replacement.store.file != history.store.file)
        }
    }

    @Test(arguments: [HistoryLevel.candidates, .passages])
    func observedDuplicateIDBreaksContinuityEvenWhenOnlyTheCopySurvives(start: HistoryLevel) throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root, id: identity)
            let history = try make(root)
            try history.setLevel(start)
            let first = try history.prepare(.words(nil), for: idea)
            try history.recordShown(first)
            #expect(try history.report(first.id, target: choice(target, in: history), passage: 0) == .retrievalMiss)
            let visible = try history.prepare(.words("heron"), for: idea)
            try history.recordShown(visible)
            let earlier = try #require(visible.evidence.matches.firstIndex { $0.path == target })
            try history.correct(visible.id, rank: earlier + 1, correction: .misleading)
            let copy = VaultPath("Copy.md")!
            try write(phrase, copy, root, id: identity)
            try history.index.refresh()
            try history.setLevel(.passages)
            try history.recordShown(history.prepare(.words(nil), for: idea))
            try write(phrase, target, root, id: UUID())
            try history.index.refresh()
            let report = try history.report(first.id, target: choice(copy, in: history), passage: 0)
            #expect(report == .uncertainIdentity)
            let shown = try #require(history.timeline().searches.first { $0.id == visible.id })
            #expect(!shown.items.contains { $0.path == copy })
            #expect(throws: EvidenceError.unavailable) {
                try history.correct(visible.id, rank: earlier + 1, correction: .wrongMatch)
            }
            let later = try history.prepare(.words("heron"), for: idea)
            try history.recordShown(later)
            let timeline = try history.timeline()
            #expect(timeline.searches.first?.items.contains { $0.path == copy && $0.correction == nil } == true)
            #expect(timeline.searches.first { $0.id == first.id }?.reports.first?.diagnosis == .uncertainIdentity)
            #expect(timeline.searches.first { $0.id == visible.id }?.items.contains { $0.path == copy } == false)
        }
    }

    @Test(arguments: [HistoryLevel.candidates, .passages])
    func aFocusCannotMissProseInAnAddressOnlyNote(level: HistoryLevel) throws {
        try DisposableVaultFixture.withCopy { root in
            let address = "https://research.example.org/magnetometer"
            try write(address, idea, root)
            try write(address, target, root)
            let history = try make(root)
            try history.setLevel(level)
            let focus = try history.prepare(.words("magnetometer"), for: idea)
            #expect(focus.evidence.matches.isEmpty)
            try history.recordShown(focus)
            #expect(try history.report(focus.id, target: choice(target, in: history)) == .uncertainScope)
            let exact = try history.prepare(.words(nil), for: idea)
            #expect(exact.evidence.matches.first?.basis == .sameWebAddress)
            try history.recordShown(exact)
            #expect(try history.report(exact.id, target: choice(target, in: history)) == .shown(rank: 1))
        }
    }

    @Test func removingAManagedNoteIDCannotReleaseAnExternallyRenamedCopy() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let source = VaultPath("Sources/Field Reading Notes.pdf")!
            let held = try writer.capture(source: source, page: 1, quote: token, reason: "Secret", capturedWith: nil)
            let copy = try writer.copyNote(markdown: token, from: held)
            let file = root.appendingPathComponent(target.value)
            try FileManager.default.moveItem(at: root.appendingPathComponent(copy.value), to: file)
            let old = try Data(contentsOf: file)
            let update = "# Heading\n" + String(decoding: old, as: UTF8.self)
            try write(token, idea, root)
            let history = try make(root)
            try history.setLevel(.passages)
            #expect(throws: VaultWriterError.self) {
                try writer.saveMarkdown(at: target, text: update, expected: old)
            }
            #expect(try Data(contentsOf: file) == old)
            try history.index.refresh()
            let result = try history.prepare(.words(nil), for: idea)
            #expect(result.evidence.matches.isEmpty)
            try history.recordShown(result)
            #expect(try !history.timeline().targets.contains { $0.id == target })
        }
    }

    @Test func aFailedVisibilityWriteLeavesExposureUnknown() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            for i in 0..<5 { try write(token, VaultPath("Row \(i).md")!, root, id: UUID()) }
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result, ranks: [1, 2])
            let fifth = try #require(result.evidence.matches.last?.path)
            let file = root.appendingPathComponent(fifth.value)
            var data = try Data(contentsOf: file)
            data.append(Data(" changed".utf8))
            try data.write(to: file)
            #expect(throws: EvidenceError.stale) { try history.recordShown(result, ranks: [5]) }
            try history.index.refresh()
            let answer = try history.report(result.id, target: choice(fifth, in: history))
            #expect(answer == .outsideView(rank: 5) && answer.unresolved)
        }
    }

    @Test func aPathReuseCannotRelabelAnOldCorrection() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(token, target, root)
            let history = try make(root)
            try history.setLevel(.candidates)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            try history.correct(result.id, rank: 1, correction: .misleading)
            try write(phrase, target, root)
            try history.index.refresh()
            #expect(try history.timeline().searches.first?.items.isEmpty == true)
            #expect(throws: EvidenceError.unavailable) {
                try history.correct(result.id, rank: 1, correction: .wrongMatch)
            }
        }
    }

    @Test func olderEmptyReceiptsDoNotInventWordCoverage() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            let note = try choice(target, in: history)
            #expect(try history.report(result.id, target: note) == .retrievalMiss)
            let queue = try #require(try history.store.open())
            try queue.write { db in
                let bytes = try #require(try Data.fetchOne(db, sql: "SELECT receipt FROM presentation"))
                var legacy = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                legacy.removeValue(forKey: "hasSearchableWords")
                legacy["policy"] = 1
                try db.execute(sql: "UPDATE presentation SET receipt = ?",
                               arguments: [try JSONSerialization.data(withJSONObject: legacy)])
            }
            let reopened = try make(root)
            #expect(try reopened.report(result.id, target: note) == .limitedSearch)
            #expect(try reopened.timeline().searches.first?.reports.first?.diagnosis == .limitedSearch)
        }
    }

    @Test func legacyPathOnlyDraftInheritsItsRecordedMoveIdentity() throws {
        let parent = UUID(), copy = UUID()
        let moved = VaultPath("Projects/Talk/Record.md")!
        let log = try VaultActivityLog()
        let first = try log.appending(.init(id: UUID(), occurredAt: .now,
                                            event: .protectedDraftCopy(path: target, captureIDs: [parent])))
        #expect(!String(decoding: first, as: UTF8.self).contains("noteID"))
        let record = VaultMove(noteID: copy, from: target, to: moved)
        let bytes = try VaultActivityLog(bytes: first).appending(.init(id: UUID(), occurredAt: .now, event: .move(record)))
        let access = try EvidenceAccess(log: VaultActivityLog(bytes: bytes))
        #expect(!access.allows(path: idea, documentID: copy, isCapture: false))
        #expect(access.allows(path: idea, documentID: UUID(), isCapture: false))
    }

    @Test(arguments: [false, true])
    func protectedDraftProvenanceSurvivesExternalRename(afterAppMove: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: VaultPath("Sources/Field Reading Notes.pdf")!, page: 1,
                                          quote: token, reason: "Secret", capturedWith: nil)
            let copy = try writer.copyNote(markdown: token, from: held)
            let current = try afterAppMove ? VaultMoves(root: root).move(copy, to: VaultPath("Projects/Talk")!) : copy
            try FileManager.default.moveItem(at: root.appendingPathComponent(current.value),
                                             to: root.appendingPathComponent(target.value))
            let renamed = try String(contentsOf: root.appendingPathComponent(target.value), encoding: .utf8)
            let metadata = try NoteDocument(path: target, bytes: Data(renamed.utf8)).metadata
            let copyID = try #require(metadata.id)
            #expect(!metadata.isCapture)
            #expect(try VaultMoves(root: root).workspaceHistory().noteIDs.contains(copyID))
            let second = try writer.copyNote(markdown: renamed, from: target)
            try write(token, idea, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            #expect(result.evidence.matches.isEmpty)
            try history.recordShown(result)
            let options = try history.timeline().targets.map(\.id)
            #expect(!options.contains(target) && !options.contains(second))
            #expect(throws: EvidenceError.unavailable) { try history.prepare(.words(nil), for: target) }
            let filing = try FilingService(root: root, model: nil)
            let review = try #require(try filing.prepare(held))
            _ = try filing.choose(.leaveInInbox, for: review)
            let later = try writer.copyNote(markdown: token, from: held)
            try history.index.refresh()
            let readable = try history.index.relatedNotes(to: idea, limit: 10).map(\.path)
            #expect(readable.contains(target) && readable.contains(second) && readable.contains(later))
            let after = try history.timeline().targets.map(\.id)
            #expect(!after.contains(target) && !after.contains(second) && !after.contains(later))
        }
    }

    @Test(arguments: [false, true])
    func protectedCopyStillRequiresEvidenceAfterLogLoss(entireLog: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: VaultPath("Sources/Field Reading Notes.pdf")!, page: 1,
                                          quote: token, reason: "", capturedWith: nil)
            let log = root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            let copy = try writer.copyNote(markdown: token, from: held)
            let copyFile = root.appendingPathComponent(copy.value)
            let original = try Data(contentsOf: copyFile)
            let draft = String(decoding: original, as: UTF8.self)
            try write(token, idea, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let index = history.index
            let service = try ExplanationService(index: index, model: ExplanationTests.MockExplanationModel())
            let pair = try service.selection(first: idea, second: copy)
            if entireLog { try FileManager.default.removeItem(at: log) } else { try before.write(to: log) }
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: "What do these share?", for: pair)
            }
            let another = try writer.copyNote(markdown: draft, from: copy)
            try index.refresh()
            let prepared = try history.prepare(.words(nil), for: idea)
            #expect(prepared.evidence.matches.isEmpty)
            try history.recordShown(prepared)
            let targets = try history.timeline().targets.map(\.id)
            #expect(!targets.contains(copy) && !targets.contains(another))
            #expect(try index.relatedNotes(to: idea, limit: 10).isEmpty)
            #expect(throws: VaultWriterError.managedIdentity(copy)) {
                try writer.saveMarkdown(at: copy, text: token, expected: original)
            }
        }
    }

    @Test func expiryRemovesOnlyUnreferencedFingerprintsEvenWhilePaused() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root)
            let clock = OSAllocatedUnfairLock(initialState: Date())
            let history = try make(root) { clock.withLock { $0 } }
            try history.setLevel(.passages)
            let first = try history.prepare(.words(nil), for: idea)
            try history.recordShown(first)
            clock.withLock { $0.addTimeInterval(30 * 86_400) }
            try write(phrase + " revised", target, root)
            try history.index.refresh()
            let next = try history.prepare(.words(nil), for: idea)
            try history.recordShown(next)
            try history.setLevel(.off)
            clock.withLock { $0.addTimeInterval(61 * 86_400) }
            #expect(try history.timeline().searches.map(\.id) == [next.id])
            let queue = try #require(try history.store.open())
            let count = try history.timeline().targets.count
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == count)
            clock.withLock { $0.addTimeInterval(30 * 86_400) }
            #expect(try history.timeline().searches.isEmpty)
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == 0)
        }
    }

    @Test func scrollingAddsVisibleRanksOnceAndPreservesExplicitCorrections() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            for i in 0..<6 { try write(token, VaultPath("Candidate \(i).md")!, root) }
            let history = try make(root)
            for level in [HistoryLevel.shown, .candidates, .passages] {
                try history.setLevel(level)
                let result = try history.prepare(.words(nil), for: idea)
                let hidden = result.evidence.matches[4].path
                try history.recordShown(result, ranks: [1, 2])
                try history.correct(result.id, rank: 2, correction: .misleading)
                let first = try #require(history.timeline().searches.first)
                #expect(first.items.map(\.id) == [1, 2])
                #expect(try history.report(first.id, target: choice(hidden, in: history)) ==
                        (level == .shown ? .noDiagnostics : .outsideView(rank: 5)))
                try history.recordShown(result, ranks: [2, 4])
                try history.recordShown(result, ranks: [1])
                let final = try #require(history.timeline().searches.first)
                #expect(first.id == final.id)
                #expect(final.items.map(\.id) == [1, 2, 4])
                #expect(final.items[1].correction == .misleading)
                let queue = try #require(try history.store.open())
                let bytes = try queue.read { try Data.fetchOne($0, sql: "SELECT receipt FROM presentation ORDER BY seq DESC") }
                let receipt = try JSONDecoder().decode(HistoryReceipt.self, from: #require(bytes))
                #expect(receipt.items.count == (level == .shown ? 3 : 6))
                #expect((receipt.candidates != nil) == level.includesCandidates)
            }
        }
    }

    @Test func aByteCutAndAStoppedSearchAreDifferentFromCompleteMisses() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root)
            for i in 0..<40 { try write(token, VaultPath("Candidate \(i).md")!, root) }
            let history = try make(root)
            try enableWithFixedKey(.passages, in: history)
            let all = try history.prepare(.words(token), for: idea)
            #expect(all.evidence.hasMoreCandidates)
            let first = try #require(all.evidence.matches.first)
            let tight = try history.prepare(.words(token), for: idea, maxBytes: 350)
            #expect(tight.evidence.matches.isEmpty)
            try history.recordShown(tight)
            #expect(try history.report(tight.id, target: choice(first.path, in: history)) == .byteLimit(rank: 1))
            #expect(try history.report(tight.id, target: choice(target, in: history)) == .limitedSearch)
        }
    }

    @Test func anExistingLinkCannotBeReportedAsARetrievalFailureEvenIfRemovedLater() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token + " [Direct](Record.md)", idea, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let answer = try history.prepare(.words(token), for: idea)
            try history.recordShown(answer)
            try write(token, idea, root)
            try history.index.refresh()
            #expect(try history.report(answer.id, target: choice(target, in: history)) == .uncertainScope)
        }
    }

    @Test func changingAccessBetweenPreparationDisplayAndReviewFailsClosed() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("recognizes", idea, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let answer = try history.prepare(.words(nil), for: idea)
            let path = VaultPath("Inbox/A recognizable observation.md")!
            #expect(answer.evidence.matches.contains { $0.path == path })
            try history.recordShown(answer)
            let pending = try history.prepare(.words(nil), for: idea)
            let before = try choice(path, in: history)
            let logURL = root.appendingPathComponent(VaultActivityFile.path.value)
            let activity = try VaultActivityLog(bytes: Data(contentsOf: logURL))
            let id = try #require(history.index.nodes().first { $0.path == path }?.documentID)
            try activity.appending(.init(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id))).write(to: logURL)
            #expect(throws: EvidenceError.stale) { try history.recordShown(pending) }
            #expect(try history.timeline().searches.isEmpty)
            #expect(throws: EvidenceError.stale) { try history.passages(in: before) }
            #expect(throws: EvidenceError.unavailable) { try history.correct(answer.id, rank: 1, correction: .wrongPage) }
        }
    }

    @Test func compactFilterHasNoFalseNegativesAndDoesNotRetainIdentifiers() {
        let key = HistoryKey(Data(repeating: 3, count: 32))
        let identifiers = (0..<128).map { key.digest("note", "\($0)") }
        let filter = MembershipFilter(identifiers)
        #expect(filter.bits.count == 256)
        #expect(identifiers.allSatisfy(filter.mayContain))
        #expect(!MembershipFilter([]).mayContain(identifiers[0]))
        #expect(!identifiers.contains(where: { filter.bits.range(of: $0) != nil }))
    }

    @Test(arguments: [HistoryLevel.shown, .candidates, .passages])
    func onlyPassageTrackingRetainsPhraseAndNeighborEvidence(level: HistoryLevel) throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let first = token + " " + phrase + String(repeating: " under clear skies", count: 15)
            let body = first + "\n\nA different paragraph outside the preview."
            try write(body, target, root, id: identity)
            let history = try make(root)
            try history.setLevel(level)
            let result = try history.prepare(.words(nil), for: idea)
            #expect(try history.recordShown(result, ranks: [1]))
            let queue = try #require(try history.store.open())
            try queue.read { db in
                let bytes = try #require(try Data.fetchOne(db, sql: "SELECT receipt FROM presentation"))
                let saved = try JSONDecoder().decode(HistoryReceipt.self, from: bytes)
                let mark = try #require(saved.items.first?.passage)
                #expect(!mark.exact.isEmpty)
                #expect(mark.samples.isEmpty)
                #expect(mark.before == nil && mark.after == nil)
                let versions = try Data.fetchAll(db, sql: "SELECT passages FROM revision")
                if level == .passages {
                    let stored = try versions.flatMap { try JSONDecoder().decode([PassageFingerprint].self, from: $0) }
                    let original = try #require(stored.first { $0.exact == mark.exact })
                    #expect(!original.samples.isEmpty && original.after != nil)
                } else {
                    #expect(versions.isEmpty)
                }
            }
            let same = try choice(target, in: history)
            #expect(try history.report(result.id, target: same, passage: 0) == .shown(rank: 1))
            try write(body.replacingOccurrences(of: "heron", with: "crane"), target, root, id: identity)
            let reopened = try make(root)
            let verdict = try reopened.report(result.id, target: choice(target, in: reopened), passage: 0)
            #expect(verdict == (level == .passages ? .likelyRevision : .uncertainIdentity))
            #expect(try reopened.timeline().searches.first?.reports.last?.earlierNote == .shown(rank: 1))
        }
    }

    @Test func earlierExcerptIsDistinctFromALaterParagraphInTheSameNote() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let first = token + String(repeating: " under clear skies", count: 15)
            try write(first + "\n\n" + phrase, target, root, id: identity)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            let note = try choice(target, in: history)
            #expect(try history.report(result.id, target: note, passage: 0) == .shown(rank: 1))
            #expect(try history.report(result.id, target: note, passage: 1) == .differentExcerpt(rank: 1))
            let reports = try #require(history.timeline().searches.first?.reports)
            #expect(reports.compactMap(\.paragraph) == [1, 2])
            #expect(try history.report(result.id, target: note, passage: 1) == .differentExcerpt(rank: 1))
            #expect(try history.timeline().searches.first?.reports.count == 2)
        }
    }

    @Test func addressesAndLinkExpansionKeepTheirOwnScopeAndNeverPretendToMatchProse() throws {
        try DisposableVaultFixture.withCopy { root in
            let address = "https://example.org/a-private-bookmark"
            let bridge = VaultPath("Bridge.md")!
            try write(address, idea, root)
            try write(address + "\n\n[Notes](Record.md)", bridge, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            let first = try #require(result.evidence.matches.first)
            #expect(first.basis == .sameWebAddress)
            #expect(try history.report(result.id, target: choice(bridge, in: history), passage: 0) == .noteOnly(rank: 1))
            let expanded = try history.prepare(.links(first), for: idea, parent: result.id)
            try history.recordShown(expanded)
            let review = try #require(history.timeline().searches.first)
            #expect(review.via == bridge && review.parent == result.id && review.method == .linkedNotes)
            #expect(try history.report(expanded.id, target: choice(target, in: history)) == .shown(rank: 1))
            #expect(try history.report(expanded.id, target: choice(target, in: history), passage: 0) == .noteOnly(rank: 1))
            let raw = try Data(contentsOf: history.store.file)
            #expect(raw.range(of: Data(address.utf8)) == nil)
        }
    }

    @Test(arguments: [HistoryLevel.shown, .candidates, .passages])
    func aMoveAndAnExactCopyDoNotInheritTheEarlierRank(level: HistoryLevel) throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let body = token + "\n\n" + phrase
            try write(body, target, root)
            let history = try make(root)
            try enableWithFixedKey(level, in: history)
            let search = try history.prepare(.words(nil), for: idea)
            #expect(search.evidence.matches.first?.path == target)
            try history.recordShown(search)

            let moved = VaultPath("Thesis/Changed address.md")!
            let copy = VaultPath("Another copy.md")!
            let changed = VaultPath("Also edited.md")!
            let file = root.appendingPathComponent(moved.value)
            try FileManager.default.moveItem(at: root.appendingPathComponent(target.value), to: file)
            try FileManager.default.copyItem(at: file, to: root.appendingPathComponent(copy.value))
            try write(body + "\n", changed, root)
            let reopened = try make(root)
            // Recording a later full search must not backfill an earlier lighter search.
            try reopened.setLevel(.passages)
            let later = try reopened.prepare(.words(nil), for: idea)
            try reopened.recordShown(later)
            for path in [moved, copy, changed, moved] {
                let found = try reopened.report(search.id, target: choice(path, in: reopened), passage: 1)
                #expect(found.unresolved)
            }
            let earlier = try #require(try reopened.timeline().searches.first { $0.id == search.id })
            #expect(earlier.reports.count == 3)
            #expect(earlier.reports.allSatisfy { $0.earlierNote == nil && $0.diagnosis.unresolved })
            let same = earlier.reports.filter(\.sameContentsElsewhere).map(\.path)
            #expect(same == (level == .passages ? [moved, copy] : []))
            let first = try #require(earlier.reports.first)
            try reopened.retract(first.id, from: search.id)
            try write(body + "!", copy, root)
            try reopened.index.refresh()
            let check = try #require(try reopened.timeline().searches.first { $0.id == search.id })
            #expect(check.reports.count == 2)
            #expect(check.reports.allSatisfy { !$0.sameContentsElsewhere })
        }
    }

    @Test func anUnmarkedMoveRequiresPermittedBytesAtTheTimeOfThatSearch() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let before = try history.prepare(.words(nil), for: idea)
            try history.recordShown(before)
            try FileManager.default.removeItem(at: root.appendingPathComponent(target.value))
            try history.index.refresh()
            let during = try history.prepare(.words(nil), for: idea)
            try history.recordShown(during)
            let later = VaultPath("New name.md")!
            try write(phrase, later, root)
            try history.index.refresh()
            let picked = try choice(later, in: history)
            for search in [before, during] {
                #expect(try history.report(search.id, target: picked) == .outsideSnapshot)
            }
            let reports = try history.timeline().searches.flatMap(\.reports)
            #expect(reports.map(\.sameContentsElsewhere) == [false, true])

            // With a hold we cannot establish access to a missing earlier path.
            let log = root.appendingPathComponent(VaultActivityFile.path.value)
            let activity = try VaultActivityLog(bytes: Data(contentsOf: log))
            let existing = VaultPath("Inbox/A recognizable observation.md")!
            let id = try #require(history.index.nodes().first { $0.path == existing }?.documentID)
            try activity.appending(.init(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id))).write(to: log)
            #expect(try history.report(before.id, target: picked, passage: 0) == .outsideSnapshot)
            let held = try history.timeline().searches.flatMap(\.reports)
            #expect(held.count == 3)
            #expect(held.allSatisfy { !$0.sameContentsElsewhere })
        }
    }

    @Test func blankNotesAndDuplicateIDsDoNotUseThePlainFileFallback() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root, id: identity)
            try write("", VaultPath("Empty.md")!, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let search = try history.prepare(.words(nil), for: idea)
            try history.recordShown(search)
            let duplicate = VaultPath("Duplicate.md")!
            let empty = VaultPath("Second blank.md")!
            try write(phrase, duplicate, root, id: identity)
            try write("", empty, root)
            try history.index.refresh()
            for path in [duplicate, empty] {
                #expect(try history.report(search.id, target: choice(path, in: history)) == .outsideSnapshot)
            }
            // Reports without a positive observation keep the earlier format.
            let queue = try #require(try history.store.open())
            let encoded = try queue.read { try #require(try Data.fetchOne($0, sql: "SELECT receipt FROM presentation")) }
            #expect(encoded.range(of: Data("sameContentsElsewhere".utf8)) == nil)
            let restored = try JSONDecoder().decode(HistoryReceipt.self, from: encoded)
            #expect(restored.reports.count == 2)
            #expect(restored.reports.allSatisfy { $0.sameContentsElsewhere == nil })
        }
    }

    @Test func plainMarkdownCanSuggestContinuityButCannotProveAnEditedIdentity() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write("Location\n\n" + phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            let changed = "Location\n\n" + phrase.replacingOccurrences(of: "marsh", with: "lake")
            try write(changed, target, root)
            try history.index.refresh()
            let updated = try choice(target, in: history)
            #expect(try history.report(result.id, target: updated, passage: 1) == .likelyRevision)
            #expect(try history.timeline().searches.first?.reports.first?.earlierNote == nil)
            #expect(try history.report(result.id, target: updated) == .uncertainIdentity)
            #expect(try Data(contentsOf: root.appendingPathComponent(target.value)) == Data(changed.utf8))
        }
    }

    @Test func aRevisedPassageCanCarryAnEarlierNoteRankWithoutBecomingAConfirmedOmission() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let before = token + "\n\n" + phrase
            try write(before, target, root, id: identity)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea, limit: 0)
            #expect(result.evidence.matches.isEmpty && result.evidence.omittedMatches == 1)
            try history.recordShown(result)
            try write(before.replacingOccurrences(of: "returned", with: "did not return"), target, root, id: identity)
            try history.index.refresh()
            let outcome = try history.report(result.id, target: choice(target, in: history), passage: 1)
            #expect(outcome == .likelyRevision && outcome.unresolved)
            #expect(try history.timeline().searches.first?.reports.first?.earlierNote == .previewLimit(rank: 1))
        }
    }

    @Test func softWrappingPreservesIdentityButReorderedPhrasesDoNotProveContinuity() {
        let key = HistoryKey(Data(repeating: 1, count: 32))
        let id = key.digest("note", "1")
        let old = SearchablePassages("Introduction\n\n> one two three four five six\n\nTail", note: id, key: key)
        let wrapped = SearchablePassages("Introduction\n\n> one two three\n> four five six\n\nTail", note: id, key: key)
        let changed = SearchablePassages("Introduction\n\n> four five six one two three\n\nTail", note: id, key: key)
        #expect(wrapped.fingerprints == old.fingerprints)
        #expect(changed.continuity(at: 1, with: old.fingerprints) == .uncertain)
    }

    @Test func lostUnrelatedResultDoesNotDestroyTheSearchOrRevealItsOldName() throws {
        try DisposableVaultFixture.withCopy { root in
            let unrelated = VaultPath("Disappearing.md")!
            try write(token, idea, root)
            try write(token, unrelated, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            try history.recordShown(result)
            try FileManager.default.removeItem(at: root.appendingPathComponent(unrelated.value))
            try history.index.refresh()
            let visible = try #require(history.timeline().searches.first)
            #expect(visible.items.isEmpty && visible.id == result.id)
            #expect(throws: EvidenceError.unavailable) {
                try history.correct(visible.id, rank: 1, correction: .wrongMatch)
            }
            #expect(try history.report(visible.id, target: choice(target, in: history), passage: 0) == .retrievalMiss)
        }
    }

    @Test func failedLedgerWriteRollsBackAndCanBeRetriedWithoutChangingTheVault() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            try write(phrase, target, root)
            let activity = root.appendingPathComponent(VaultActivityFile.path.value)
            let original = try Data(contentsOf: activity)
            let history = try make(root)
            try history.setLevel(.passages)
            let result = try history.prepare(.words(nil), for: idea)
            let queue = try #require(try history.store.open())
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER rejectFingerprint BEFORE INSERT ON period
                    BEGIN SELECT RAISE(ABORT, 'simulated failure'); END
                    """)
            }
            #expect(throws: DatabaseError.self) { try history.recordShown(result) }
            #expect(try history.timeline().searches.isEmpty)
            #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM revision") } == 0)
            try queue.write { db in try db.execute(sql: "DROP TRIGGER rejectFingerprint") }
            try history.recordShown(result)
            try history.recordShown(result)
            #expect(try history.timeline().searches.map(\.id) == [result.id])
            #expect(try Data(contentsOf: activity) == original)
            #expect(try history.index.discoveryEvidence(to: idea, limit: 5, maxBytes: 16_384) == result.evidence)
        }
    }

    @Test func multipleVaultsAndUnsafeHistoryLocations() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            let first = try make(root)
            try first.setLevel(.passages)
            let answer = try first.prepare(.words(nil), for: idea)
            try first.recordShown(answer)
            let folder = first.store.file.deletingLastPathComponent()
            try DisposableVaultFixture.withCopy { secondRoot in
                let index = try VaultIndex(root: secondRoot)
                try index.rebuild()
                let second = SuggestionHistory(index: index, directory: folder)
                #expect(try second.level() == .off)
                #expect(try second.timeline().searches.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: second.store.file.path))
            }
            let unsafe = SuggestionHistory(index: first.index, directory: root.appendingPathComponent("History"))
            #expect(throws: EvidenceError.unavailable) { try unsafe.setLevel(.shown) }
            #expect(!FileManager.default.fileExists(atPath: unsafe.store.file.path))
            let alias = folder.appendingPathComponent("Alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
            let redirected = SuggestionHistory(index: first.index, directory: alias)
            #expect(throws: EvidenceError.unavailable) { try redirected.setLevel(.shown) }
            #expect(try first.timeline().searches.count == 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_HISTORY_SEMANTIC"] == "1"))
    func onDeviceComparisonLogsOnlyTheBoundedResultsAndKeepsFolderScope() throws {
        try DisposableVaultFixture.withCopy { root in
            let folder = VaultPath("Projects")!
            let other = VaultPath("Projects/Waterfowl.md")!
            let privateQuery = "A large bird with a long neck returned to the wetland at dusk."
            try write("A short field study of birds and their habitats.", idea, root)
            try write(phrase, other, root)
            try write(phrase, target, root)
            let history = try make(root)
            try history.setLevel(.passages)
            let answer = try history.prepare(.meaning(privateQuery, folder: folder), for: idea)
            #expect(answer.evidence.method == .semantic)
            #expect(answer.evidence.matches.contains { $0.path == other })
            #expect(!answer.evidence.matches.contains { $0.path == target })
            try history.recordShown(answer)
            let review = try #require(history.timeline().searches.first)
            #expect(review.folderScoped)
            #expect(try history.report(answer.id, target: choice(target, in: history)) == .uncertainScope)
            let raw = try Data(contentsOf: history.store.file)
            for value in [privateQuery, phrase, "Projects", "Waterfowl"] { #expect(raw.range(of: Data(value.utf8)) == nil) }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_HISTORY_TIMING"] == "1"))
    func unchangedVaultCost() throws {
        try DisposableVaultFixture.withCopy { root in
            try write(token, idea, root)
            for i in 0..<1_000 {
                try write("Field entry \(i)\n\n" + phrase, VaultPath("Thesis/Sample \(i).md")!, root, id: UUID())
            }
            let history = try make(root)
            try history.setLevel(.passages)
            let clock = ContinuousClock()
            for i in 1...3 {
                let result = try history.prepare(.words(nil), for: idea)
                let record = try clock.measure { _ = try history.recordShown(result) }
                let review = try clock.measure { _ = try history.timeline() }
                let size = try history.store.file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                print("Search \(i) • record \(record) • review \(review) • \(size) bytes")
            }
        }
    }
}
