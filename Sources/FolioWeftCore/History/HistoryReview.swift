import Foundation
import GRDB

extension SuggestionHistory {
    package func timeline() throws -> SuggestionTimeline {
        guard let queue = try store.open(),
              try queue.read({ try Int.fetchOne($0, sql: "SELECT 1 FROM presentation LIMIT 1") }) != nil else {
            return SuggestionTimeline(searches: [], targets: [])
        }
        return try review { db, _, notes, snapshot in
            var searches: [SuggestionReview] = []
            let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM presentation ORDER BY seq")
            var available = Set<UUID>()
            while let row = try cursor.next() {
                try Task.checkCancellation()
                let receipt = try JSONDecoder().decode(HistoryReceipt.self, from: row.decode(forColumn: "receipt"))
                let seq: Int64 = try row.decode(forColumn: "seq")
                guard let anchor = notes[receipt.anchor.identity], anchor.continuous(since: seq),
                      receipt.permitted(in: notes, restricted: snapshot.access.hasRestrictedPaths),
                      let id = UUID(uuidString: try row.decode(forColumn: "id")) else { continue }
                let items = receipt.items.compactMap { item -> SuggestionReview.Item? in
                    guard item.cut == nil, let note = notes[item.target.identity],
                          note.identifies(item.target, at: seq) else { return nil }
                    return .init(id: item.rank, path: note.path, basis: item.basis, page: item.page,
                                 changed: note.reference != item.target, correction: item.correction)
                }
                let reports = receipt.reports.compactMap { report -> SuggestionReview.Report? in
                    guard let note = notes[report.target.identity] else { return nil }
                    let continuous = note.identifies(report.target, at: seq)
                    let outcome = continuous || report.diagnosis == .outsideSnapshot
                        ? receipt.checked(report.diagnosis) : .uncertainIdentity
                    let sameContents = report.sameContentsElsewhere == true && outcome == .outsideSnapshot
                        && note.reference == report.target && !snapshot.access.hasRestrictedPaths
                    return .init(id: report.id, path: note.path, paragraph: report.paragraph,
                                 changed: note.reference != report.target, diagnosis: outcome,
                                 earlierNote: continuous ? report.earlierNote.map(receipt.checked) : nil,
                                 sameContentsElsewhere: sameContents)
                }
                let created = try Date(timeIntervalSince1970: row.decode(forColumn: "created"))
                searches.append(.init(id: id, created: created, anchor: anchor.path,
                                      anchorChanged: anchor.reference != receipt.anchor,
                                      parent: receipt.parent.flatMap { available.contains($0) ? $0 : nil },
                                      via: receipt.bridge.flatMap { ref in
                                          guard let note = notes[ref.identity], note.identifies(ref, at: seq) else { return nil }
                                          if receipt.method != .linkedNotes && note.reference != ref { return nil }
                                          return note.path
                                      }, folderScoped: receipt.folder != nil,
                                      method: receipt.method, limited: receipt.poolLimited || receipt.inputTruncated,
                                      level: receipt.excluded != nil ? .passages : receipt.candidates != nil ? .candidates : .shown,
                                      wasEmpty: !receipt.items.contains { $0.cut == nil },
                                      items: items, reports: reports))
                available.insert(id)
            }
            let targets = notes.values.map { HistoryTarget(id: $0.path, revision: $0.reference.revision) }
            return SuggestionTimeline(searches: searches.reversed(), targets: targets.sorted { $0.id < $1.id })
        }
    }

    /// The chooser displays today's permitted prose only. A replacement at the
    /// same path while this sheet is open must invalidate the selection.
    package func passages(in target: HistoryTarget) throws -> [String] {
        try review { _, catalog, notes, snapshot in
            guard let note = notes.values.first(where: { $0.matches(target) }),
                  try snapshot.verify(note.path, note.revision) else { throw EvidenceError.stale }
            return try catalog.passages(note).text
        }
    }

    package func correct(_ id: UUID, rank: Int, correction: SuggestionCorrection?) throws {
        try update(id) { receipt, seq, _, _, notes, _ in
            guard let i = receipt.items.firstIndex(where: { $0.rank == rank && $0.cut == nil }),
                  let note = notes[receipt.items[i].target.identity],
                  note.identifies(receipt.items[i].target, at: seq) else {
                throw EvidenceError.unavailable
            }
            receipt.items[i].correction = correction
        }
    }

    package func retract(_ report: UUID, from id: UUID) throws {
        try update(id) { receipt, _, _, _, _, _ in
            receipt.reports.removeAll { $0.id == report }
        }
    }

    @discardableResult
    package func report(_ id: UUID, target: HistoryTarget, passage: Int? = nil) throws -> MissDiagnosis {
        try update(id) { receipt, seq, db, catalog, notes, snapshot in
            guard let note = notes.values.first(where: { $0.matches(target) }),
                  let anchor = notes[receipt.anchor.identity], try snapshot.verify(note.path, note.revision)
            else { throw EvidenceError.stale }
            let paragraphs = try catalog.passages(note)
            if let passage, !paragraphs.text.indices.contains(passage) { throw EvidenceError.stale }
            let key = passage.map { paragraphs.fingerprints[$0].exact }
            let paragraph = passage.map { $0 + 1 }
            if let previous = receipt.reports.first(where: {
                $0.target == note.reference && $0.passage == key && $0.paragraph == paragraph
            }) {
                return note.continuous(since: seq) || previous.diagnosis == .outsideSnapshot
                    ? receipt.checked(previous.diagnosis) : .uncertainIdentity
            }
            func diagnose(_ index: Int?) throws -> MissDiagnosis {
                try receipt.diagnose(note: note, passage: index, current: paragraphs, anchor: anchor,
                                     seq: seq, db: db, catalog: catalog, generation: snapshot.generation)
            }
            let outcome = try diagnose(passage)
            // A stable note can have a known rank even when the passage in it
            // was rewritten. Keep that fact out of confirmed passage counts.
            var earlierNote: MissDiagnosis?
            if passage != nil, note.reference.stable, outcome == .likelyRevision || outcome == .uncertainIdentity {
                let context = try diagnose(nil)
                if !context.unresolved { earlierNote = context }
            }
            // Only a full observation can witness prior bytes. With protected
            // paths we cannot re-check access to the unidentified old file.
            var sameContents: Bool?
            if outcome == .outsideSnapshot, receipt.excluded != nil, !note.hasDocumentID,
               !paragraphs.text.isEmpty, !snapshot.access.hasRestrictedPaths,
               try catalog.containsFile(note.revision, at: seq, in: db) {
                sameContents = true
            }
            receipt.reports.append(.init(id: UUID(), target: note.reference, passage: key,
                                         paragraph: paragraph, diagnosis: outcome, earlierNote: earlierNote,
                                         sameContentsElsewhere: sameContents))
            return outcome
        }
    }

    private typealias Permitted = [Data: HistoryNote]

    private func review<T>(_ operation: (Database, HistoryIndex, Permitted, HistorySnapshot) throws -> T) throws -> T {
        guard let queue = try store.open() else { throw EvidenceError.unavailable }
        return try transaction(queue) { db, snapshot in
            guard let settings = try HistoryStore.settings(db) else { throw EvidenceError.unavailable }
            let catalog = HistoryIndex(db: snapshot.source, key: settings.key)
            var notes: Permitted = [:]
            for note in try permitted(snapshot, settings: settings).values {
                guard notes.updateValue(note, forKey: note.reference.identity) == nil else {
                    throw EvidenceError.unavailable
                }
            }
            try HistoryIndex.lastAbsences(in: db, for: &notes)
            return try operation(db, catalog, notes, snapshot)
        }
    }

    private func update<T>(_ id: UUID,
        _ change: (inout HistoryReceipt, Int64, Database, HistoryIndex, Permitted, HistorySnapshot) throws -> T
    ) throws -> T {
        try review { db, catalog, notes, snapshot in
            guard let row = try Row.fetchOne(db, sql: "SELECT seq, receipt FROM presentation WHERE id = ?",
                                             arguments: [id.uuidString]) else { throw EvidenceError.unavailable }
            var receipt = try JSONDecoder().decode(HistoryReceipt.self, from: row.decode(forColumn: "receipt"))
            let seq: Int64 = try row.decode(forColumn: "seq")
            guard notes[receipt.anchor.identity]?.continuous(since: seq) == true,
                  receipt.permitted(in: notes, restricted: snapshot.access.hasRestrictedPaths) else {
                throw EvidenceError.unavailable
            }
            let result = try change(&receipt, seq, db, catalog, notes, snapshot)
            try db.execute(sql: "UPDATE presentation SET receipt = ? WHERE id = ?",
                           arguments: [try JSONEncoder().encode(receipt), id.uuidString])
            return result
        }
    }
}

private extension HistoryNote {
    func matches(_ target: HistoryTarget) -> Bool {
        path == target.id && reference.revision == target.revision
    }
}

private extension HistoryReceipt {
    /// Old receipts did not distinguish an empty vocabulary lookup from a
    /// rejected query. Keep historical observations, qualify their interpretation.
    func checked(_ result: MissDiagnosis) -> MissDiagnosis {
        guard result == .retrievalMiss else { return result }
        if hasSearchableWords == false { return .noSearchableWords }
        if hasSearchableWords == nil && !items.contains(where: { $0.basis == .matchingWords }) {
            return .limitedSearch
        }
        return result
    }

    func permitted(in notes: [Data: HistoryNote], restricted: Bool) -> Bool {
        guard notes[anchor.identity] != nil, bridge.map({ notes[$0.identity] != nil }) ?? true else { return false }
        // A deleted or unidentifiable result should not erase the other
        // observations. With protected paths, even a rank gap may disclose one.
        if !restricted { return true }
        return items.allSatisfy { $0.cut != nil || notes[$0.target.identity] != nil }
            && reports.allSatisfy { notes[$0.target.identity] != nil }
    }

    func diagnose(note: HistoryNote, passage: Int?, current: SearchablePassages, anchor: HistoryNote,
                  seq: Int64, db: Database, catalog: HistoryIndex, generation now: UUID) throws -> MissDiagnosis {
        let ref = note.reference
        let hit = items.first { $0.target.identity == ref.identity }
        var original = hit?.target.revision
        var previous = hit?.passage.map { [$0] } ?? []
        if excluded != nil {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT period.revision, revision.passages FROM period JOIN revision ON revision.key = period.revision
                WHERE note = ? AND first <= ? AND (last IS NULL OR last >= ?)
                """, arguments: [ref.identity, seq, seq]) else { return .outsideSnapshot }
            original = try row.decode(forColumn: "revision")
            previous = try JSONDecoder().decode([PassageFingerprint].self, from: row.decode(forColumn: "passages"))
        } else if generation == now {
            original = ref.revision
        }

        guard note.continuous(since: seq) else { return .uncertainIdentity }
        if let passage, original != nil {
            let comparison = original == ref.revision ? current.fingerprints : previous
            switch current.continuity(at: passage, with: comparison) {
            case .likelyRevision: return .likelyRevision
            case .uncertain: return .uncertainIdentity
            case .exact: break
            }
        }
        // A path alone never proves that an edited file is the same note.
        // Strong phrase and context evidence above can still suggest a revision.
        if let original, original != ref.revision && !ref.stable { return .uncertainIdentity }
        if let hit {
            if let passage {
                guard let excerpt = hit.passage else { return .noteOnly(rank: hit.rank) }
                if excerpt.exact != current.fingerprints[passage].exact { return .differentExcerpt(rank: hit.rank) }
            }
            switch hit.cut {
            case .count: return .previewLimit(rank: hit.rank)
            case .bytes: return .byteLimit(rank: hit.rank)
            case .outsideView: return .outsideView(rank: hit.rank)
            case nil: return .shown(rank: hit.rank)
            }
        }

        guard let candidates else { return .noDiagnostics }
        if let passage, candidates.mayContain(current.fingerprints[passage].exact) {
            return .possibleCandidate
        }
        if candidates.mayContain(original ?? ref.revision) {
            return passage == nil ? .possibleCandidate : .possibleNote
        }
        guard original != nil else { return .unknownRevision }
        guard !poolLimited && !inputTruncated else { return .limitedSearch }
        // Meaning enumerates all eligible nonempty notes. Following a link
        // enumerates eligible neighbours. Neither is a failed word retrieval.
        // A combined preview cannot tell which input failed to find a note.
        if method == .semantic || method == .linkedNotes || method == .combinedWords { return .uncertainScope }
        if let excluded {
            guard !excluded.mayContain(ref.identity) else { return .uncertainScope }
        } else {
            // The very same index and access policy are still available.
            guard generation == now, try Bool.fetchOne(catalog.db, sql: """
                SELECT EXISTS(SELECT 1 FROM node WHERE path = :candidate AND \(DiscoverySearch.eligible))
                """, arguments: ["anchor": anchor.path.value, "candidate": note.path.value]) == true else {
                return .uncertainScope
            }
        }
        // A standalone address or an empty note contributes no indexed
        // prose. Only an observed exact-address hit establishes its rank.
        guard excluded != nil ? !previous.isEmpty : !current.text.isEmpty else { return .uncertainScope }
        return checked(.retrievalMiss)
    }
}
