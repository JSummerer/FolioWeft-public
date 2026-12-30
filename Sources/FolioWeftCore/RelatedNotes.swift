import Foundation
import GRDB

extension VaultIndex {
    /// Gather eligible candidates for one explicit request. Retrieval has no
    /// dependency on recording, whether to surface a result, or permission to act.
    func discoveryBatch(
        _ request: DiscoveryRequest, for path: VaultPath, limit: Int, maxBytes: Int
    ) throws -> DiscoveryBatch {
        switch request {
        case .words(let focus):
            return try wordBatch(to: path, focus: focus, limit: limit, maxBytes: maxBytes)
        case .meaning(let focus, let folder):
            return try semanticBatch(to: path, focus: focus, folder: folder, limit: limit, maxBytes: maxBytes)
        case .links(let match):
            guard match.anchor == path else { throw EvidenceError.stale }
            return try linkBatch(through: match, limit: limit, maxBytes: maxBytes)
        }
    }

    public func relatedNotes(to path: VaultPath, limit: Int) throws -> [RelatedNote] {
        try discoveryEvidence(to: path, limit: limit, maxBytes: .max).matches
    }

    /// Supplying a focus asks a narrower question. The anchor still defines
    /// eligibility and existing neighbours, but its URLs no longer take priority.
    public func discoveryEvidence(
        to path: VaultPath, focus: String? = nil, limit: Int, maxBytes: Int
    ) throws -> DiscoveryEvidence {
        try wordBatch(to: path, focus: focus, limit: limit, maxBytes: maxBytes).evidence
    }

    func wordBatch(to path: VaultPath, focus: String?, limit: Int, maxBytes: Int) throws -> DiscoveryBatch {
        guard limit >= 0 else { throw EvidenceError.invalidLimit }
        return try withEvidence(around: path) { db, node, check, restricted in
            guard node.kind == .note, try check(node.path, node.revision) else { throw EvidenceError.unavailable }
            let search = try DiscoverySearch(db: db, anchor: node, focus: focus, restricted: restricted, check: check)
            let count = Self.poolLimit(node, limit: limit, maxBytes: maxBytes)
            return try search.batch(check: check, scope: .preview(count), limit: limit, maxBytes: maxBytes)
        }
    }

    /// Expand only a chosen first result. A busy index note or a shared PDF
    /// must never silently fill the ordinary shortlist with its neighbours.
    public func linkedEvidence(through match: RelatedNote, limit: Int, maxBytes: Int) throws -> DiscoveryEvidence {
        try linkBatch(through: match, limit: limit, maxBytes: maxBytes).evidence
    }

    func linkBatch(through match: RelatedNote, limit: Int, maxBytes: Int) throws -> DiscoveryBatch {
        guard limit >= 0 else { throw EvidenceError.invalidLimit }
        guard match.witness == nil, match.contribution == nil else { throw EvidenceError.unavailable }
        return try withEvidence(around: match.anchor) { db, anchor, check, _ in
            try Self.validate(match, anchor: anchor, db: db, check: check)
            let capacity = Self.poolLimit(anchor, limit: limit, maxBytes: maxBytes)
            let rows = try Row.fetchCursor(db, sql: """
                SELECT \(DiscoverySearch.fields), edge.*
                FROM edge JOIN node ON node.path = CASE
                    WHEN edge.origin_path = :via THEN edge.target_path ELSE edge.origin_path END
                WHERE (edge.origin_path = :via OR edge.target_path = :via) AND node.path <> :via
                  AND \(DiscoverySearch.eligible)
                ORDER BY node.path, edge.kind, edge.origin_path, edge.origin, edge.fragment
                """, arguments: ["anchor": anchor.path.value, "via": match.path.value])
            var pool: [RelatedNote] = []
            var previous: VaultPath?
            while let row = try rows.next() {
                try Task.checkCancellation()
                let path = try Self.path(row, "path")
                guard path != previous else { continue }
                previous = path
                guard try check(path, row.decode(forColumn: "revision")) else { continue }
                let witness = RelatedNote.Witness(path: match.path, revision: match.revision, edge: try IndexedEdge(row: row))
                pool.append(try DiscoverySearch.match(row, anchor: anchor, basis: .linkedNote, witness: witness))
                if pool.count > capacity { break }
            }
            return try DiscoveryEvidence.pack(anchor, method: .linkedNotes, pool: pool,
                                              more: pool.count > capacity, limit: limit, maxBytes: maxBytes)
        }
    }

    public func validateMatch(_ match: RelatedNote) throws {
        try withEvidence(around: match.anchor) { db, anchor, check, _ in
            try Self.validate(match, anchor: anchor, db: db, check: check)
        }
    }

    private static func validate(_ match: RelatedNote, anchor: IndexedNode, db: Database, check: ProseCheck) throws {
        func verify(_ path: VaultPath, _ revision: String) throws {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM node WHERE path = :candidate AND revision = :revision
                  AND \(DiscoverySearch.eligible))
                """, arguments: ["anchor": anchor.path.value, "candidate": path.value, "revision": revision]) == true,
                  try check(path, revision)
            else { throw EvidenceError.stale }
        }
        guard anchor.revision == match.anchorRevision, try check(anchor.path, anchor.revision)
        else { throw EvidenceError.stale }
        try verify(match.path, match.revision)
        if let source = match.contribution?.source {
            guard try ConceptCatalog.contains(source, in: db, check: check) else { throw EvidenceError.stale }
        }
        if let witness = match.witness {
            try verify(witness.path, witness.revision)
            // A new ambiguous basename can invalidate a wikilink without changing its author's bytes.
            let edges = try IndexedEdge.fetchAll(db, sql: """
                SELECT * FROM edge WHERE origin_path = ? AND target_path = ?
                """, arguments: [witness.edge.from.value, witness.edge.to.value])
            guard edges.contains(witness.edge) else { throw EvidenceError.stale }
        }
    }

    // Every match repeats its anchor and both revision digests. Even a very
    // large requested count cannot fit more than this many in the byte budget.
    private static func poolLimit(_ node: IndexedNode, limit: Int, maxBytes: Int) -> Int {
        min(limit, max(0, maxBytes) / (node.path.value.utf8.count + 2 * node.revision.utf8.count))
    }

    /// The caller previews and commits this through the normal editor undo and save path.
    /// Both sides must still be the same eligible revisions the owner just reviewed.
    public func draftLink(to match: RelatedNote, in note: NoteDocument) throws -> String {
        guard note.path == match.anchor, match.path != note.path,
              SourceObservation.digest(of: Data(note.markdown.utf8)) == match.anchorRevision else {
            throw EvidenceError.stale
        }
        try validateMatch(match)
        let label = (match.path.name as NSString).deletingPathExtension
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        let newline = note.markdown.first(where: \.isNewline).map(String.init) ?? "\n"
        let separator = note.markdown.last?.isNewline == true ? newline : newline + newline
        let text = note.markdown + separator + "[\(label)](\(match.path.relativeLink(from: note.path)))" + newline
        // An open code fence can turn the proposed link into inert text.
        let edited = try NoteDocument(path: note.path, bytes: Data(text.utf8))
        guard edited.links.count == note.links.count + 1, edited.links.last?.target == match.path
        else { throw EvidenceError.cannotInsert }
        return text
    }
}
