import Foundation
import GRDB
import os

/// Search never depends on successful collection. Preparation makes a private
/// receipt, and the workspace commits it only when it renders this answer.
package final class SuggestionHistory: Sendable {
    let store: HistoryStore
    let index: VaultIndex
    private let serial = NSLock()
    private struct Directory: Sendable {
        let generation: UUID
        let epoch: UUID
        let notes: [VaultPath: HistoryNote]
    }
    private let directory = OSAllocatedUnfairLock<Directory?>(initialState: nil)
    private let version = OSAllocatedUnfairLock<(publication: UUID, policy: String, id: UUID)?>(initialState: nil)

    package init(index: VaultIndex, directory: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.index = index
        store = HistoryStore(root: index.root, directory: directory, now: now)
    }

    package func level() throws -> HistoryLevel {
        guard let queue = try store.open() else { return .off }
        return try queue.write { db in
            try store.expire(db)
            return try HistoryStore.settings(db)?.level ?? .off
        }
    }

    package func setLevel(_ level: HistoryLevel) throws {
        try store.configure(level)
        directory.withLock { $0 = nil }
    }

    package func clear() throws {
        try store.configure(.off, clear: true)
        directory.withLock { $0 = nil }
    }

    /// Do not hold the vault's exclusive write lock while fingerprinting an
    /// entire index or writing local history. Discard the transaction if the
    /// index or eligibility changed between the two short, stable reads.
    func transaction<T>(_ queue: DatabaseQueue,
                        _ work: (Database, HistorySnapshot) throws -> T) throws -> T {
        try serial.withLock {
            let files = try VaultTransaction(root: index.root)
            let (log, start) = try files.withStableRead { read in
                let bytes = try read(VaultActivityFile.path) ?? Data()
                return try (bytes, generation(log: bytes))
            }
            let access = try EvidenceAccess(log: VaultActivityLog(bytes: log), excludeAnsweredChecks: true)
            return try queue.write { db in
                try store.expire(db)
                let result = try index.read { source in
                    let gate = try VaultIndex.install(access, in: source)
                    return try work(db, HistorySnapshot(source: source, files: files, access: gate, generation: start))
                }
                try Task.checkCancellation()
                let end = try files.withStableRead { read in
                    try generation(log: read(VaultActivityFile.path) ?? Data())
                }
                guard start == end else { throw EvidenceError.stale }
                return result
            }
        }
    }

    /// Reuse only the permitted identifiers for this exact publication and
    /// policy. Never cache bodies, snippets, or the choice of search results.
    func permitted(_ snapshot: HistorySnapshot, settings: HistorySettings) throws -> [VaultPath: HistoryNote] {
        if let prior = directory.withLock({ $0 }), prior.generation == snapshot.generation,
           prior.epoch == settings.epoch { return prior.notes }
        let catalog = HistoryIndex(db: snapshot.source, key: settings.key)
        let notes = try catalog.notes { path, revision in
            if !snapshot.access.hasRestrictedPaths { return true }
            return try snapshot.verify(path, revision)
        }
        let latest = Directory(generation: snapshot.generation, epoch: settings.epoch, notes: notes)
        directory.withLock { $0 = latest }
        return notes
    }

    /// The random ID only proves an unchanged read within this process.
    /// After refresh or relaunch the historical revision ledger is needed.
    func generation(log: Data) throws -> UUID {
        try store.checkRoot()
        let publication = try index.verifiedPublication()
        let policy = SourceObservation.digest(of: log)
        return version.withLock { state in
            if let state, state.publication == publication, state.policy == policy { return state.id }
            let id = UUID()
            state = (publication, policy, id)
            return id
        }
    }

    private func start() throws -> (HistorySettings, UUID)? {
        guard let settings = try store.open()?.read(HistoryStore.settings), settings.level != .off else { return nil }
        return try VaultTransaction(root: index.root).withStableRead { read in
            try (settings, generation(log: read(VaultActivityFile.path) ?? Data()))
        }
    }

    private typealias Tracking = (state: (HistorySettings, UUID)?, unavailable: Bool)

    private func tracking() -> Tracking {
        do { return (try start(), false) }
        catch { return (nil, true) }
    }

    package func prepareComparison(
        for path: VaultPath, focus: String?, input: AlternativeInput, mode: AlternativeMode,
        limit: Int = 5, maxBytes: Int = 16_384
    ) throws -> SearchComparison {
        let recording = tracking()
        let pair = try index.comparisonBatches(to: path, focus: focus, input: input, mode: mode,
                                               limit: limit, maxBytes: maxBytes)
        let original = try presentation(pair.original, recording, parent: nil, via: nil, limit: limit, maxBytes: maxBytes)
        let alternative = try presentation(pair.alternative, recording, parent: original.id,
                                           via: input.source?.path, limit: limit, maxBytes: maxBytes)
        return SearchComparison(original: original, alternative: alternative)
    }

    package func prepare(
        _ request: DiscoveryRequest, for path: VaultPath, parent: UUID? = nil, limit: Int = 5, maxBytes: Int = 16_384
    ) throws -> DiscoveryPresentation {
        let recording = tracking()
        let batch = try index.discoveryBatch(request, for: path, limit: limit, maxBytes: maxBytes)
        return try presentation(batch, recording, parent: parent, via: request.via?.path,
                                limit: limit, maxBytes: maxBytes)
    }

    private func presentation(_ batch: DiscoveryBatch, _ recording: Tracking, parent: UUID?, via: VaultPath?,
                              limit: Int, maxBytes: Int) throws -> DiscoveryPresentation {
        var unavailable = recording.unavailable
        var pending: PendingPresentation?
        if let (settings, before) = recording.state {
            do {
                pending = try index.withEvidenceAccess(excludeAnsweredChecks: true) { db, check, _, log in
                    guard try generation(log: log) == before else { throw EvidenceError.stale }
                    let catalog = HistoryIndex(db: db, key: settings.key)
                    let receipt = try catalog.receipt(batch, level: settings.level, generation: before,
                                                      parent: parent, via: via, limit: limit,
                                                      maxBytes: maxBytes, check: check)
                    return PendingPresentation(epoch: settings.epoch, generation: before, via: via,
                                               receipt: receipt)
                }
            } catch {
                unavailable = true
            }
        }
        try Task.checkCancellation()
        return DiscoveryPresentation(id: UUID(), evidence: batch.evidence, hasSearchableWords: batch.hasSearchableWords,
                                     historyUnavailable: unavailable, pending: pending)
    }

    @discardableResult
    package func recordShown(_ presentation: DiscoveryPresentation, ranks: Set<Int>? = nil) throws -> Bool {
        guard let pending = presentation.pending, let queue = try store.open() else { return false }
        let created = store.now()
        return try transaction(queue) { db, snapshot in
            guard snapshot.generation == pending.generation else { throw EvidenceError.stale }
            let source = snapshot.source
            guard let settings = try HistoryStore.settings(db), settings.epoch == pending.epoch,
                  settings.level != .off else { return false }
            let id = presentation.id.uuidString
            var receipt = pending.receipt
            let catalog = HistoryIndex(db: source, key: settings.key)
            let full = settings.level == .passages
            let evidence = presentation.evidence
            if let source = evidence.comparison?.input.source {
                guard try snapshot.verify(source.path, source.revision) else { throw EvidenceError.unavailable }
            }
            if let ranks {
                for i in receipt.items.indices where receipt.items[i].cut == nil && !ranks.contains(receipt.items[i].rank) {
                    receipt.items[i].cut = .outsideView
                }
                if !settings.level.includesCandidates { receipt.items.removeAll { $0.cut != nil } }
            }
            // More rows can become visible as the owner scrolls. Never
            // overwrite an earlier correction or create another search.
            if let bytes = try Data.fetchOne(db, sql: "SELECT receipt FROM presentation WHERE id = ?", arguments: [id]) {
                var prior = try JSONDecoder().decode(HistoryReceipt.self, from: bytes)
                for item in receipt.items where item.cut == nil {
                    if prior.items.contains(where: { $0.rank == item.rank && $0.cut == nil }) { continue }
                    let match = evidence.matches[item.rank - 1]
                    guard try snapshot.verify(match.path, match.revision) else { throw EvidenceError.unavailable }
                    prior.items.removeAll { $0.rank == item.rank }
                    prior.items.append(item)
                }
                prior.items.sort { $0.rank < $1.rank }
                try db.execute(sql: "UPDATE presentation SET receipt = ? WHERE id = ?",
                               arguments: [try JSONEncoder().encode(prior), id])
                return true
            }
            var paths = Set(evidence.matches.map(\.path))
            paths.insert(evidence.anchor)
            if let via = pending.via { paths.insert(via) }
            let verified = try catalog.notes(only: paths, check: snapshot.verify)
            guard paths.count == verified.count else { throw EvidenceError.unavailable }
            var changed: [VaultPath: HistoryNote]?
            if full {
                let notes = try permitted(snapshot, settings: settings)
                receipt.excluded = try catalog.directNeighbors(of: evidence.anchor, permitted: notes)
                let last = try Data.fetchOne(db, sql: "SELECT receipt FROM presentation WHERE tracked ORDER BY seq DESC LIMIT 1")
                let prior = try last.map { try JSONDecoder().decode(HistoryReceipt.self, from: $0) }
                if prior?.generation != snapshot.generation { changed = notes }
            }
            try db.execute(sql: "INSERT INTO presentation (id, created, tracked, receipt) VALUES (?,?,?,?)",
                           arguments: [id, created.timeIntervalSince1970, full, try JSONEncoder().encode(receipt)])
            if let changed { try catalog.preserve(changed, at: db.lastInsertedRowID, in: db) }
            return true
        }
    }
}

extension HistoryIndex {
    func receipt(_ batch: DiscoveryBatch, level: HistoryLevel, generation: UUID, parent: UUID?, via: VaultPath?,
                 limit: Int, maxBytes: Int, check: VaultIndex.ProseCheck) throws -> HistoryReceipt {
        let answer = batch.evidence
        let candidates = level.includesCandidates ? batch.pool : answer.matches
        var paths = Set(candidates.map(\.path))
        paths.insert(answer.anchor)
        if let via { paths.insert(via) }
        let notes = try notes(only: paths, check: check)
        guard notes.count == paths.count, let anchor = notes[answer.anchor],
              anchor.revision == answer.revision else { throw EvidenceError.unavailable }
        if let source = answer.comparison?.input.source, notes[source.path]?.revision != source.revision {
            throw EvidenceError.stale
        }
        var keys: [Data] = []
        var items: [HistoryItem] = []
        for (offset, candidate) in candidates.enumerated() {
            guard let note = notes[candidate.path], note.revision == candidate.revision else { throw EvidenceError.stale }
            let passage = try candidate.excerpt.isEmpty ? nil : SearchablePassages.excerpt(
                candidate, in: body(note), note: note.reference.identity, key: key
            )
            if level.includesCandidates {
                keys.append(note.reference.revision)
                if let passage { keys.append(passage.exact) }
            }
            guard offset < answer.matches.count + 3 else { continue }
            let cut: HistoryItem.Cut? = offset < answer.matches.count ? nil : (offset >= limit ? .count : .bytes)
            let page = candidate.location == nil ? candidate.page : candidate.location?.page?.number
            items.append(HistoryItem(target: note.reference, rank: offset + 1, basis: candidate.basis, page: page,
                                     passage: passage, cut: cut))
        }
        return HistoryReceipt(policy: 2, parent: parent, anchor: anchor.reference,
                              bridge: via.flatMap { notes[$0]?.reference },
                              folder: answer.semantic?.folder.map { key.digest("folder", $0.value) },
                              generation: generation, method: answer.method, limit: limit, maxBytes: maxBytes,
                              inputTruncated: answer.inputTruncated, hasSearchableWords: batch.hasSearchableWords,
                              poolLimited: answer.hasMoreCandidates,
                              items: items, candidates: level.includesCandidates ? MembershipFilter(keys) : nil)
    }
}
