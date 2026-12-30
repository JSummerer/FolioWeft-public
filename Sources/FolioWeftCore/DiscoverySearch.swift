import Foundation
import GRDB

/// Two-stage search. Let the existing inverted index find candidate notes,
/// then compare the evidence concentrated in their best short passages.
struct DiscoverySearch {
    static let rankingWindow = 32

    /// An ordinary preview reads only the needed URL matches plus one for
    /// omission reporting. Comparisons use a fixed pool before either preview.
    enum Scope {
        case preview(Int)
        case comparison
    }

    static let fields = """
        node.path, node.revision, coalesce(node.reason, node.title) AS title,
        node.source_path, node.page AS primary_page
        """
    static let eligible = """
        node.kind = 'note' AND node.path <> :anchor
        AND eligible(node.path, node.document_id, (node.captured_at IS NOT NULL OR node.is_text_capture))
        AND node.path NOT IN (
            SELECT target_path FROM edge WHERE origin_path = :anchor
            UNION ALL
            SELECT origin_path FROM edge WHERE target_path = :anchor
        )
        """
    private static let peers = """
        SELECT other.path FROM web_reference AS own
        JOIN web_reference AS other ON other.digest = own.digest
        WHERE own.path = :anchor
        """
    private let db: Database
    private let anchor: IndexedNode
    private let includeAddresses: Bool
    private let restricted: Bool
    let terms: [String]
    let truncated: Bool
    // A valid word absent from the vocabulary is evidence of no overlap.
    // Filtering every token away (e.g. "AI") does not establish that.
    let hasSearchableWords: Bool
    private let weights: [String: Double]

    init(db: Database, anchor: IndexedNode, focus: String?, restricted: Bool, check: VaultIndex.ProseCheck) throws {
        self.db = db
        self.anchor = anchor
        self.restricted = restricted
        includeAddresses = focus == nil
        guard let body = try focus ?? String.fetchOne(db, sql: """
            SELECT body FROM search WHERE rowid = (SELECT rowid FROM node WHERE path = ?)
            """, arguments: [anchor.path.value]) else { throw VaultIndex.invalidRow }
        (terms, truncated, weights, hasSearchableWords) =
            try Self.queryTerms(body, db: db, anchor: anchor.path, fromAnchor: focus == nil,
                                restricted: restricted, check: check)
    }

    /// Prefer vocabulary specific to the capture. A repeated template line is
    /// weak evidence when the capture also supplies distinct shared words.
    private static func queryTerms(_ body: String, db: Database, anchor: VaultPath, fromAnchor: Bool,
                                   restricted: Bool, check: VaultIndex.ProseCheck) throws
        -> ([String], Bool, [String: Double], Bool) {
        let tokenizer = try db.makeTokenizer(.unicode61())
        let budget = 65_536
        let sampled = body.utf8.count > budget
        let text: String
        if sampled {
            // Cover the body at regular intervals, trimming partial words at cuts.
            let bytes = body.utf8
            let width = budget / 8
            text = (0..<8).map { i in
                let offset = (bytes.count - width) * i / 7
                var part = String(decoding: bytes.dropFirst(offset).prefix(width), as: UTF8.self)[...]
                if i > 0 { part = part.drop(while: { !$0.isWhitespace }) }
                if i < 7 { part = part[..<(part.lastIndex(where: \.isWhitespace) ?? part.startIndex)] }
                return part
            }.joined(separator: "\n")
        } else {
            text = body
        }
        let tokens = try tokenizer.tokenize(query: text.precomposedStringWithCanonicalMapping)
        var words = [String]()
        var counts: [String: Int] = [:]
        for (word, _) in tokens where word.utf8.count <= 96 && word.count >= 3
            && word.contains(where: \.isLetter) && !VaultIndex.questionWords.contains(word) {
            if counts[word] == nil { words.append(word) }
            counts[word, default: 0] += 1
        }
        let limit = 12
        if words.isEmpty { return ([], sampled, [:], false) }
        // Restrict term planning work even for a document of all unique identifiers.
        // Querying fts5vocab by equality avoids scanning the vocabulary.
        let maxTerms = 512
        var candidates = words
        if words.count > maxTerms {
            candidates = (0..<maxTerms).map { words[$0 * (words.count - 1) / (maxTerms - 1)] }
        }
        // A guessed term must never expose the vocabulary of a held note.
        // When the question is long, spend the twelve slots on words that
        // actually occur in eligible, verified prose.
        if restricted {
            let weights = counts.mapValues { 1 / Double($0) }
            let ordered = candidates.sorted { weights[$0, default: 0] > weights[$1, default: 0] }
            guard ordered.count > limit else { return (ordered, sampled, weights, true) }
            let statement = try db.makeStatement(sql: """
                SELECT node.path, node.revision FROM paragraph_fts
                JOIN paragraph ON paragraph.id = paragraph_fts.rowid JOIN node ON node.path = paragraph.path
                WHERE paragraph_fts MATCH :pattern AND \(eligible)
                """)
            var permissions = [VaultPath: Bool]()
            var selected = [String]()
            for term in ordered {
                try Task.checkCancellation()
                let rows = try Row.fetchCursor(statement, arguments: ["anchor": anchor.value, "pattern": "\"\(term)\""])
                while let row = try rows.next() {
                    let path = try VaultIndex.path(row, "path")
                    if permissions[path] == nil { permissions[path] = try check(path, row.decode(forColumn: "revision")) }
                    if permissions[path] == true { selected.append(term); break }
                }
                if selected.count == limit { break }
            }
            return (selected, true, weights, true)
        }
        let placeholders = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        let rows = try Row.fetchAll(db, sql: """
            SELECT term, doc FROM search_vocabulary WHERE term IN (\(placeholders)) AND col = 'body'
            """, arguments: StatementArguments(candidates))
        var frequency: [String: Int] = [:]
        for row in rows {
            frequency[try row.decode(forColumn: "term")] = try row.decode(forColumn: "doc")
        }
        let minimum = fromAnchor ? 2 : 1
        let shared = candidates.filter { frequency[$0, default: 0] >= minimum }
        let n = try Double.fetchOne(db, sql: "SELECT count(*) FROM node") ?? 0
        var weights: [String: Double] = [:]
        for word in shared {
            // Same inverse document frequency convention as FTS5. Count each term
            // once per passage and damp repetition in the incoming note.
            let df = Double(frequency[word, default: 0])
            let idf = max(1e-6, log((n - df + 0.5) / (df + 0.5)))
            weights[word] = idf / Double(counts[word, default: 1])
        }
        let selected = shared.sorted { weights[$0, default: 0] > weights[$1, default: 0] }.prefix(limit)
        return (Array(selected), sampled || words.count > maxTerms || selected.count < shared.count, weights, true)
    }

    static func match(_ row: Row, anchor: IndexedNode, basis: RelatedNote.Basis, excerpt: String = "",
                      witness: RelatedNote.Witness? = nil) throws -> RelatedNote {
        let source: String? = try row.decode(forColumn: "source_path")
        return try RelatedNote(basis: basis, anchor: anchor.path, anchorRevision: anchor.revision,
                               path: VaultIndex.path(row, "path"), revision: row.decode(forColumn: "revision"),
                               title: row.decode(forColumn: "title"), excerpt: excerpt,
                               source: source.flatMap(VaultPath.init), page: row.decode(forColumn: "primary_page"),
                               witness: witness)
    }

    func batch(check: VaultIndex.ProseCheck, scope: Scope,
               limit: Int, maxBytes: Int) throws -> DiscoveryBatch {
        let result = try results(check: check, scope: scope)
        return try DiscoveryEvidence.pack(
            anchor, method: includeAddresses ? .wordsAndAddresses : .focusedWords,
            terms: terms, truncated: truncated, hasSearchableWords: hasSearchableWords,
            pool: result.pool, more: result.more, limit: limit, maxBytes: maxBytes
        )
    }

    func results(check: VaultIndex.ProseCheck, scope: Scope) throws -> (pool: [RelatedNote], more: Bool) {
        let limit = switch scope {
        case .preview(let count): count
        case .comparison: Self.rankingWindow
        }
        var addresses = [RelatedNote]()
        if includeAddresses {
            let peers = try Row.fetchCursor(db, sql: """
                SELECT \(Self.fields) FROM node WHERE node.path IN (\(Self.peers)) AND \(Self.eligible)
                ORDER BY node.path
                """, arguments: ["anchor": anchor.path.value])
            while addresses.count <= limit, let row = try peers.next() {
                try Task.checkCancellation()
                let result = try Self.match(row, anchor: anchor, basis: .sameWebAddress)
                if try check(result.path, result.revision) { addresses.append(result) }
            }
        }
        // The extra row signals a cutoff. Exclude it from both inputs to rank fusion.
        let moreAddresses = addresses.count > limit
        if case .comparison = scope, moreAddresses { addresses.removeLast() }
        guard !terms.isEmpty else { return (addresses, moreAddresses) }

        let literals = terms.map { "\"\($0)\"" }
        let pattern = literals.joined(separator: " OR ")
        let wordsOnly = addresses.isEmpty ? "" : "AND node.path NOT IN (\(Self.peers))"
        let capacity = max(Self.rankingWindow, limit)
        let fetch = capacity == .max ? capacity : capacity + 1
        // Score every matching passage before clipping. With held prose, even
        // using global BM25 to break a tie could reveal hidden vocabulary.
        let rank = restricted ? "" : "bm25(paragraph_fts),"
        let sql = """
            SELECT \(Self.fields), paragraph.ordinal, paragraph.start, paragraph.length,
                   snippet(paragraph_fts, 0, '‹', '›', '…', 24) AS excerpt
            FROM paragraph_fts JOIN paragraph ON paragraph.id = paragraph_fts.rowid
            JOIN node ON node.path = paragraph.path
            WHERE paragraph_fts MATCH :pattern AND \(Self.eligible) \(wordsOnly)
            ORDER BY \(rank) node.path, paragraph.ordinal
            """
        let tokenizer = try db.makeTokenizer(.unicode61())
        var ranked: [(match: RelatedNote, coverage: Double, range: NSRange, ordinal: Int)] = []
        var verified = [VaultPath: Bool]()
        let rows = try Row.fetchCursor(db, sql: sql, arguments: ["pattern": pattern, "anchor": anchor.path.value])
        while let row = try rows.next() {
            try Task.checkCancellation()
            let excerpt: String = try row.decode(forColumn: "excerpt")
            let tokens = Set(try tokenizer.tokenize(document: excerpt).map(\.token))
            let coverage = terms.filter(tokens.contains).reduce(0.0) { $0 + weights[$1, default: 0] }
            // Only verified rows can occupy a slot or signal an omission. On
            // ties the earlier SQL row wins, so a loser needs no file read.
            if ranked.count == fetch, let last = ranked.last, coverage <= last.coverage { continue }
            let result = try Self.match(row, anchor: anchor, basis: .matchingWords, excerpt: excerpt)
            if verified[result.path] == nil { verified[result.path] = try check(result.path, result.revision) }
            guard verified[result.path] == true else { continue }
            if let prior = ranked.firstIndex(where: { $0.match.path == result.path }) {
                guard coverage > ranked[prior].coverage else { continue }
                ranked.remove(at: prior)
            }
            if ranked.count == fetch { ranked.removeLast() }
            let range = try NSRange(location: row.decode(forColumn: "start"), length: row.decode(forColumn: "length"))
            ranked.append((result, coverage, range, try row.decode(forColumn: "ordinal")))
            if ranked.count == fetch {
                ranked.sort { $0.coverage > $1.coverage }
                // Every match has the same coverage for a single cue.
                if terms.count == 1 { break }
            }
        }
        if ranked.count < fetch { ranked.sort { $0.coverage > $1.coverage } }
        let moreWords = ranked.count > capacity
        if case .comparison = scope, moreWords { ranked.removeLast() }
        let words = try ranked.map { try $0.match.located(using: db, range: $0.range, ordinal: $0.ordinal) }
        if let first = words.first {
            addresses.insert(first, at: min(1, addresses.count))
            addresses.append(contentsOf: words.dropFirst())
        }
        return (addresses, moreAddresses || moreWords)
    }
}
