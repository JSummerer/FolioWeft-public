import Foundation
import GRDB

/// No paths in the history database. UUIDs are only authoritative while unique.
/// Unidentified Markdown can still be checked at the same path and revision.
struct HistoryReference: Codable, Equatable, Sendable {
    let identity: Data
    let revision: Data
    let stable: Bool
}

struct HistoryNote: Sendable {
    let path: VaultPath
    let revision: String
    let reference: HistoryReference
    let hasDocumentID: Bool
    var lastAbsence: Int64 = 0

    func continuous(since seq: Int64) -> Bool { lastAbsence <= seq }

    func identifies(_ prior: HistoryReference, at seq: Int64) -> Bool {
        continuous(since: seq) && (reference == prior || (reference.stable && reference.identity == prior.identity))
    }
}

/// Bound to a single read-only SQLite snapshot. A label check on the current
/// file is mandatory when any protected note exists or before exposing text.
struct HistorySnapshot {
    let source: Database
    let files: VaultTransaction
    let access: EvidenceAccess
    let generation: UUID

    func verify(_ path: VaultPath, _ revision: String) throws -> Bool {
        guard let bytes = try files.read(path), SourceObservation.digest(of: bytes) == revision else {
            throw EvidenceError.stale
        }
        return access.allowsLinkLabels(in: bytes, at: path)
    }
}

/// Used only inside a stable, policy-checked read of the published index.
struct HistoryIndex {
    let db: Database
    let key: HistoryKey

    /// Only complete snapshots can witness an absence. A missing, restricted
    /// or ambiguous ID breaks continuity even on the first such snapshot,
    /// when earlier searches recorded ranks but no passage periods.
    static func lastAbsences(in db: Database, for notes: inout [Data: HistoryNote]) throws {
        let tracked = try Int64.fetchAll(db, sql: "SELECT seq FROM presentation WHERE tracked ORDER BY seq")
        guard let latest = tracked.last else { return }
        let preceding = Dictionary(uniqueKeysWithValues: zip(tracked.dropFirst(), tracked))
        // Walk each note's revisions backwards from its open period. An
        // ordinary edit ends at N-1 and starts again at N without a gap.
        var starts: [Data: Int64] = [:]
        let rows = try Row.fetchCursor(db, sql: "SELECT note, first, last FROM period ORDER BY note DESC, first DESC")
        while let row = try rows.next() {
            let id: Data = try row.decode(forColumn: "note")
            if let last: Int64 = try row.decode(forColumn: "last"), starts[id] != last + 1 { continue }
            starts[id] = try row.decode(forColumn: "first")
        }
        for id in notes.keys {
            // A period can start before all retained searches after expiry.
            notes[id]?.lastAbsence = starts[id].map { preceding[$0] ?? 0 } ?? latest
        }
    }

    func notes(only paths: Set<VaultPath>? = nil, check: VaultIndex.ProseCheck) throws -> [VaultPath: HistoryNote] {
        let paths = paths.map { $0.map(\.value) }
        let filter = paths.map { "AND path IN (" + Array(repeating: "?", count: $0.count).joined(separator: ",") + ")" } ?? ""
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT path, document_id, revision, document_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM node AS other WHERE other.document_id = node.document_id AND other.path <> node.path
            ) AS unique_id
            FROM node WHERE kind = 'note' AND eligible(path, document_id, (captured_at IS NOT NULL OR is_text_capture))
            \(filter)
            """, arguments: StatementArguments(paths ?? []))
        var result: [VaultPath: HistoryNote] = [:]
        while let row = try cursor.next() {
            try Task.checkCancellation()
            let path = try VaultIndex.path(row, "path")
            let revision: String = try row.decode(forColumn: "revision")
            guard try check(path, revision) else { continue }
            let stable: Bool = try row.decode(forColumn: "unique_id")
            let id: String? = try row.decode(forColumn: "document_id")
            let identity = stable ? key.digest("id", id ?? "") : key.digest("path", path.value)
            let ref = HistoryReference(identity: identity, revision: revisionKey(revision, in: identity),
                                       stable: stable)
            result[path] = HistoryNote(path: path, revision: revision, reference: ref, hasDocumentID: id != nil)
        }
        return result
    }

    private func revisionKey(_ fileDigest: String, in identity: Data) -> Data {
        key.digest("revision", fileDigest, in: identity)
    }

    /// Only on an explicit report whose plain path is absent from the old
    /// snapshot. Re-key the current whole-file digest in each earlier scope.
    /// Equal bytes cannot distinguish a move from a copy. Return no identity.
    func containsFile(_ fileDigest: String, at seq: Int64, in history: Database) throws -> Bool {
        let rows = try Row.fetchCursor(history, sql: """
            SELECT note, revision FROM period WHERE first <= ? AND (last IS NULL OR last >= ?)
            """, arguments: [seq, seq])
        while let row = try rows.next() {
            try Task.checkCancellation()
            let identity: Data = try row.decode(forColumn: "note")
            let previous: Data = try row.decode(forColumn: "revision")
            if revisionKey(fileDigest, in: identity) == previous { return true }
        }
        return false
    }

    func body(_ note: HistoryNote) throws -> String {
        guard let body = try String.fetchOne(db, sql: """
            SELECT search.body FROM node JOIN search ON search.rowid = node.rowid
            WHERE node.path = ? AND node.revision = ?
            """, arguments: [note.path.value, note.revision]) else { throw EvidenceError.stale }
        return body
    }

    func passages(_ note: HistoryNote) throws -> SearchablePassages {
        try SearchablePassages(body(note), note: note.reference.identity, key: key)
    }

    /// The note must be present in the shared revision history AND absent
    /// from this filter to establish historical eligibility. A false positive
    /// here can only move a report to the unresolved group.
    func directNeighbors(of anchor: VaultPath, permitted: [VaultPath: HistoryNote]) throws -> MembershipFilter {
        // The extra folder and bridge restrictions for meaning and follow-up
        // searches preclude a confirmed word retrieval miss on those routes.
        let links = try String.fetchAll(db, sql: """
            SELECT target_path FROM edge WHERE origin_path = ?
            UNION SELECT origin_path FROM edge WHERE target_path = ?
            """, arguments: [anchor.value, anchor.value])
        let direct = Set(links.compactMap(VaultPath.init)).union([anchor])
        return MembershipFilter(direct.compactMap { permitted[$0]?.reference.identity })
    }

    /// All presentations observing an unchanged note share a single open
    /// period. A removal ends the period even if the same bytes later return.
    func preserve(_ notes: [VaultPath: HistoryNote], at seq: Int64, in history: Database) throws {
        var current: [Data: Data] = [:]
        for row in try Row.fetchAll(history, sql: "SELECT note, revision FROM period WHERE last IS NULL") {
            current[try row.decode(forColumn: "note")] = try row.decode(forColumn: "revision")
        }
        func end(_ id: Data) throws {
            try history.execute(sql: "UPDATE period SET last = ? WHERE note = ? AND last IS NULL",
                                arguments: [seq - 1, id])
        }
        let insert = try history.makeStatement(sql: "INSERT INTO period(note, first, revision) VALUES (?,?,?)")
        let retain = try history.makeStatement(sql: "INSERT OR IGNORE INTO revision VALUES (?,?)")
        for note in notes.values {
            try Task.checkCancellation()
            let ref = note.reference
            if let prior = current.removeValue(forKey: ref.identity) {
                if prior == ref.revision { continue }
                try end(ref.identity)
            }
            let marks = try passages(note).fingerprints
            try retain.execute(arguments: [ref.revision, try JSONEncoder().encode(marks)])
            try insert.execute(arguments: [ref.identity, seq, ref.revision])
        }
        for id in current.keys { try end(id) }
    }
}
