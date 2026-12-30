import Foundation
import GRDB

/// Attach the review to its directed link in both exports. Offsets refer to
/// the saved target file, never to the model's shortened, link-stripped body.
struct EvidenceLink: Codable, Equatable, Sendable {
    struct Judgment: Codable, Equatable, Sendable {
        let author: String
        let ownerConfirmed: Bool
        let standing: JudgmentStatus.Standing
        let targetScope: String?
        let targetMarkdownUTF16: NSRange?

        init(_ status: JudgmentStatus) {
            standing = status.standing
            author = standing == .ownerSet ? "owner" : "unknown"
            ownerConfirmed = standing == .ownerSet || standing == .confirmed
            targetScope = ownerConfirmed ? (status.claimRange == nil ? "note" : "passage") : nil
            targetMarkdownUTF16 = status.claimRange
        }
    }

    let edge: IndexedEdge
    let judgment: Judgment?

    init(_ edge: IndexedEdge, status: JudgmentStatus?) {
        self.edge = edge
        judgment = edge.origin == .frontMatter ? Judgment(status ?? .unknown) : nil
    }

    private enum CodingKeys: String, CodingKey { case judgment }

    init(from decoder: any Decoder) throws {
        edge = try IndexedEdge(from: decoder)
        judgment = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Judgment.self, forKey: .judgment)
    }

    func encode(to encoder: any Encoder) throws {
        try edge.encode(to: encoder)
        if let judgment {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(judgment, forKey: .judgment)
        }
    }
}

/// A one-hop query over eligible *recorded* edges. No prose, suggestions, logs or graph display state.
public struct RelationshipEvidence: Codable, Equatable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case incoming, outgoing, both
    }

    public struct Count: Codable, Equatable, Sendable {
        public let kind: IndexedEdge.Kind
        public let direction: Direction
        public let links: Int
        /// Two pages of one PDF have one target. Distinct paths do not imply independent sources.
        public let distinctNeighbors: Int
        /// Counts published byte identities only. Nil for non-citations.
        public let distinctIndexedPDFs: Int?
        public let unindexedPDFPaths: Int?
    }

    public let version: Int
    public let anchor: VaultPath
    public let revision: String?
    public let direction: Direction
    public let kinds: [IndexedEdge.Kind]
    public let counts: [Count]
    let details: [EvidenceLink]
    public var links: [IndexedEdge] { details.map(\.edge) }
    public let omittedLinks: Int

    private enum CodingKeys: String, CodingKey {
        case version, anchor, revision, direction, kinds, counts, details = "links", omittedLinks
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public enum EvidenceError: LocalizedError, Equatable {
    case unavailable
    case invalidLimit
    case insufficientBudget
    case stale
    case cannotInsert

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Evidence is unavailable for this selection."
        case .insufficientBudget: "The evidence summary exceeds the byte limit."
        case .invalidLimit: "Choose a nonnegative result limit."
        case .stale: "The notes changed. Refresh the vault and review the current notes."
        case .cannotInsert: "A link could not be added safely. Check the note in Source mode."
        }
    }
}

extension VaultIndex {
    /// Counts precede both limits. Only eligible edges participate, including when a hidden note
    /// sorts before all visible ones. Each result is one consistent SQLite read.
    public func relationshipEvidence(
        around anchor: VaultPath, direction: RelationshipEvidence.Direction = .both,
        kinds: Set<IndexedEdge.Kind> = Set(IndexedEdge.Kind.allCases),
        limit: Int, maxBytes: Int
    ) throws -> RelationshipEvidence {
        guard limit >= 0 else { throw EvidenceError.invalidLimit }
        return try withEvidenceFiles(around: anchor) { db, node, check, _, read in
            let anchor = node.path
            let orderedKinds = kinds.sorted { $0.rawValue < $1.rawValue }
            let filter: String
            switch direction {
            case .incoming: filter = "edge.target_path = :path"
            case .outgoing: filter = "edge.origin_path = :path"
            case .both: filter = "(edge.origin_path = :path OR edge.target_path = :path)"
            }
            // Only enum literals are interpolated. The path is always a bound value.
            let literals = orderedKinds.map { "'\($0.rawValue)'" }.joined(separator: ",")
            let neighbors = """
                FROM edge JOIN node AS other ON other.path = CASE
                    WHEN edge.origin_path = :path THEN edge.target_path ELSE edge.origin_path END
                LEFT JOIN pdf_file ON edge.kind = 'citation' AND pdf_file.path = edge.target_path
                WHERE \(filter) AND edge.kind IN (\(literals))
                    AND eligible(other.path, other.document_id, (other.captured_at IS NOT NULL OR other.is_text_capture))
                """
            let rows = try Row.fetchAll(db, sql: """
                SELECT edge.kind, CASE WHEN edge.origin_path = :path AND edge.target_path = :path THEN 'both'
                    WHEN edge.origin_path = :path THEN 'outgoing' ELSE 'incoming' END AS direction,
                    COUNT(*) AS links, COUNT(DISTINCT other.path) AS neighbors,
                    COUNT(DISTINCT pdf_file.digest) AS pdfs,
                    COUNT(DISTINCT CASE WHEN pdf_file.digest IS NULL AND edge.kind = 'citation'
                                        THEN edge.target_path END) AS unindexed
                \(neighbors)
                GROUP BY edge.kind, direction ORDER BY edge.kind, direction
                """, arguments: ["path": anchor.value])
            let counts = try rows.map { row -> RelationshipEvidence.Count in
                guard let kind = IndexedEdge.Kind(rawValue: try row.decode(forColumn: "kind")),
                      let direction = RelationshipEvidence.Direction(rawValue: try row.decode(forColumn: "direction"))
                else { throw Self.invalidRow }
                return try .init(kind: kind, direction: direction, links: row.decode(forColumn: "links"),
                                 distinctNeighbors: row.decode(forColumn: "neighbors"),
                                 distinctIndexedPDFs: kind == .citation ? row.decode(forColumn: "pdfs") : nil,
                                 unindexedPDFPaths: kind == .citation ? row.decode(forColumn: "unindexed") : nil)
            }
            let total = counts.reduce(0) { $0 + $1.links }
            // Every serialized edge contains its anchor. Bound the sort, then stop
            // decoding rows once even the raw paths and fragments exceed the budget.
            // JSON below remains the authority on the exact prefix that fits.
            let cap = min(total, limit, max(0, maxBytes) / anchor.value.utf8.count)
            var links: [EvidenceLink] = []
            if cap > 0 {
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT edge.*, other.revision AS other_revision \(neighbors)
                    ORDER BY edge.kind, edge.origin_path, edge.target_path, edge.page, edge.fragment, edge.origin
                    LIMIT :limit
                    """, arguments: ["path": anchor.value, "limit": cap])
                var remaining = maxBytes
                var judgments: OwnerJudgments?
                while let row = try rows.next() {
                    let edge = try IndexedEdge(row: row)
                    remaining -= edge.from.value.utf8.count + edge.to.value.utf8.count + (edge.fragment?.utf8.count ?? 0)
                    guard remaining >= 0 else { break }
                    var status: JudgmentStatus?
                    if edge.origin == .frontMatter {
                        if judgments == nil { judgments = try OwnerJudgments(reading: read) }
                        let revision: String = try row.decode(forColumn: "other_revision")
                        _ = try check(edge.from == anchor ? edge.to : edge.from, revision)
                        status = judgments?.status(for: edge, fromRevision: edge.from == anchor ? node.revision : revision,
                                                   toRevision: edge.to == anchor ? node.revision : revision)
                    }
                    links.append(EvidenceLink(edge, status: status))
                }
            }

            func prefix(_ count: Int) -> RelationshipEvidence {
                RelationshipEvidence(version: 2, anchor: anchor, revision: node.kind == .note ? node.revision : nil,
                                     direction: direction, kinds: orderedKinds, counts: counts,
                                     details: Array(links.prefix(count)), omittedLinks: total - count)
            }
            let full = prefix(links.count)
            if try full.json().count <= maxBytes { return full }
            let kept = try longestFittingPrefix(upTo: links.count, overflow: EvidenceError.insufficientBudget) { count in
                try prefix(count).json().count <= maxBytes
            }
            return prefix(kept)
        }
    }

    /// The activity log supplies a gate only. It never becomes query text or an output field.
    typealias ProseCheck = (VaultPath, String) throws -> Bool

    func withEvidence<T>(
        around path: VaultPath, _ operation: (Database, IndexedNode, ProseCheck, Bool) throws -> T
    ) throws -> T {
        try withEvidenceFiles(around: path) { db, node, check, restricted, _ in
            try withoutActuallyEscaping(check) { try operation(db, node, $0, restricted) }
        }
    }

    private typealias EvidenceRead = (VaultPath) throws -> Data?

    private func withEvidenceFiles<T>(
        around path: VaultPath, _ operation: (Database, IndexedNode, ProseCheck, Bool, EvidenceRead) throws -> T
    ) throws -> T {
        try withEvidenceFiles { db, check, restricted, _, read in
            let path = try Self.indexedPath(path, in: db)
            guard let node = try IndexedNode.fetchOne(db, sql: """
                SELECT * FROM node WHERE path = ?
                AND eligible(path, document_id, (captured_at IS NOT NULL OR is_text_capture))
                """, arguments: [path.value]) else { throw EvidenceError.unavailable }
            if node.kind == .note { _ = try check(path, node.revision) }
            return try withoutActuallyEscaping(check) { check in
                try withoutActuallyEscaping(read) { try operation(db, node, check, restricted, $0) }
            }
        }
    }

    /// History applies the same label and revision checks, and also excludes
    /// answered blind checks. Neither the log nor its digest goes into a receipt.
    func withEvidenceAccess<T>(
        excludeAnsweredChecks: Bool = false,
        _ operation: (Database, ProseCheck, Bool, Data) throws -> T
    ) throws -> T {
        try withEvidenceFiles(excludeAnsweredChecks: excludeAnsweredChecks) { db, check, restricted, log, _ in
            try withoutActuallyEscaping(check) { try operation(db, $0, restricted, log) }
        }
    }

    private func withEvidenceFiles<T>(
        excludeAnsweredChecks: Bool = false,
        _ operation: (Database, ProseCheck, Bool, Data, EvidenceRead) throws -> T
    ) throws -> T {
        let files = try VaultTransaction(root: root)
        return try files.withStableRead { readFile in
            let log = try readFile(VaultActivityFile.path) ?? Data()
            let access = try excludeAnsweredChecks
                ? EvidenceAccess(log: VaultActivityLog(bytes: log), excludeAnsweredChecks: true)
                : evidenceAccess(for: log)
            return try read { db in
                let proseAccess = try Self.install(access, in: db)
                // A permitted note may itself name a held note in a heading, alias
                // or link label. Check the original bytes before exposing any prose.
                return try withoutActuallyEscaping(readFile) { read in
                    try operation(db, { path, revision in
                        guard let bytes = try read(path), SourceObservation.digest(of: bytes) == revision
                        else { throw EvidenceError.stale }
                        return proseAccess.allowsLinkLabels(in: bytes, at: path)
                    }, proseAccess.hasRestrictedPaths, log, read)
                }
            }
        }
    }

    /// Preparation, invocation and inspection all need current permissions,
    /// including renamed or ambiguous targets that have no graph edge.
    @discardableResult
    func checkExplanationAccess(
        to material: IndexedExplanation, expecting prior: ExplanationEvidence? = nil
    ) throws -> ExplanationEvidence {
        do {
            return try withEvidenceFiles { db, check, _, history, read in
                let eligible = try db.makeStatement(sql: """
                    SELECT 1 FROM node WHERE path = ? AND revision = ? AND kind = 'note'
                    AND eligible(path, document_id, (captured_at IS NOT NULL OR is_text_capture))
                    """)
                func verify(_ path: VaultPath, _ revision: String, includesProse: Bool) throws {
                    guard try Int.fetchOne(eligible, arguments: [path.value, revision]) == 1 else {
                        throw ExplanationError.unavailableForSelection
                    }
                    let labelsAllowed = try check(path, revision)
                    if includesProse && !labelsAllowed { throw ExplanationError.unavailableForSelection }
                }
                for selected in [material.first, material.second] {
                    try verify(selected.path, selected.revision, includesProse: true)
                }
                // Neighbors contribute no prose. Selected notes can still
                // expose their names in either comparison arm.
                for endpoint in material.endpoints.values where endpoint.kind == IndexedNode.Kind.note.rawValue {
                    try verify(endpoint.path, endpoint.revision, includesProse: false)
                }
                // A new namesake can make a link ambiguous without changing
                // either note or its old target. Recheck just these incidences
                // in selection order, ignoring unrelated publications.
                let first = material.first.path.value, second = material.second.path.value
                let current = try IndexedEdge.fetchCursor(db, sql: """
                    SELECT DISTINCT * FROM edge
                    WHERE origin_path IN (?, ?) OR target_path IN (?, ?)
                    ORDER BY origin_path, target_path, kind, origin, page, fragment
                    """, arguments: [first, second, first, second])
                for edge in material.links {
                    guard try current.next() == edge else { throw EvidenceError.stale }
                }
                guard try current.next() == nil else { throw EvidenceError.stale }
                guard try quoteInputs(for: material, db: db, history: history) == material.quoteInputs else {
                    throw ExplanationError.unavailableForSelection
                }
                // Confirmation and undo can leave both Markdown files unchanged.
                // Compare only statements in this selection, never a global log digest.
                var evidence = ExplanationEvidence()
                let assertions = material.links.filter { $0.origin == .frontMatter }
                if !assertions.isEmpty {
                    let judgments = try OwnerJudgments(reading: read)
                    func revision(_ path: VaultPath) throws -> String {
                        if path == material.first.path { return material.first.revision }
                        if path == material.second.path { return material.second.revision }
                        guard let endpoint = material.endpoints[path] else { throw Self.invalidRow }
                        return endpoint.revision
                    }
                    for edge in assertions {
                        evidence.judgments[edge] = try judgments.status(
                            for: edge, fromRevision: revision(edge.from), toRevision: revision(edge.to))
                    }
                }
                let files = try VaultTransaction(root: root)
                if let prior {
                    guard evidence.judgments == prior.judgments else { throw EvidenceError.stale }
                    for (path, stamp) in prior.pdfStamps {
                        guard try files.fileStamp(at: path) == stamp else { throw EvidenceError.stale }
                    }
                    return prior
                }
                // QuoteVerifier checks the selected passages directly. Other
                // paths get a byte identity only from a current publication.
                let quoted = Set(material.quoteInputs.values.compactMap(\.source))
                let sources = material.endpoints.values.filter {
                    $0.kind == IndexedNode.Kind.source.rawValue && !quoted.contains($0.path)
                }
                if !sources.isEmpty, (try? verifiedPublication()) != nil {
                    let digest = try db.makeStatement(sql: "SELECT digest FROM pdf_file WHERE path = ?")
                    for source in sources {
                        guard let stamp = publishedSourceStamp(for: source.path), stamp.supportsReuse,
                              let hash = try String.fetchOne(digest, arguments: [source.path.value]),
                              try files.fileStamp(at: source.path) == stamp else { continue }
                        evidence.pdfStamps[source.path] = stamp
                        evidence.pdfDigests[source.path] = hash
                    }
                }
                return evidence
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExplanationError.unavailableForSelection
        }
    }

    /// Call inside one read of the published node and edge tables.
    static func install(_ initial: EvidenceAccess, in db: Database) throws -> EvidenceAccess {
        var access = initial
        let drafts = try Row.fetchCursor(db, sql: "SELECT path, document_id FROM node WHERE requires_copy_record")
        while let row = try drafts.next() {
            let raw: String? = try row.decode(forColumn: "document_id")
            access.verifyDraft(at: try path(row, "path"), id: raw.flatMap(UUID.init(uuidString:)))
        }
        db.add(function: DatabaseFunction("eligible", argumentCount: 3, pure: true) { [access] values in
            guard let raw = String.fromDatabaseValue(values[0]), let path = VaultPath(raw),
                  let isCapture = Bool.fromDatabaseValue(values[2]) else { return false }
            let id = String.fromDatabaseValue(values[1]).flatMap(UUID.init(uuidString:))
            return access.allows(path: path, documentID: id, isCapture: isCapture)
        })
        var proseAccess = access
        let blocked = try String.fetchCursor(db, sql: """
            SELECT path FROM node WHERE kind = 'note'
            AND (document_id IS NOT NULL OR captured_at IS NOT NULL OR is_text_capture)
            AND NOT eligible(path, document_id, (captured_at IS NOT NULL OR is_text_capture))
            """)
        while let raw = try blocked.next() {
            guard let path = VaultPath(raw) else { throw Self.invalidRow }
            proseAccess.protectLinkTarget(path)
        }
        return proseAccess
    }
}
