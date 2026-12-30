import Foundation
import GRDB

/// Graph edges describe relationships. Each occurrence describes a particular
/// place in the saved Markdown, including repetitions of an identical link.
package struct CitationOccurrence: Equatable, Sendable {
    package let note: VaultPath
    // Keep an unresolved address at its original offset. Dropping it would
    // let another paragraph's working link silently claim this passage.
    package let source: VaultPath?
    package let page: Int?
    package let origin: IndexedEdge.Origin
    package let range: NSRange
    let capture: NSRange?

    var destination: PassageLocation.Page? {
        guard let source, let page else { return nil }
        return .init(source: source, number: page)
    }
}

public struct PassageLocation: Encodable, Equatable, Sendable {
    public struct Page: Encodable, Equatable, Hashable, Sendable {
        public let source: VaultPath
        public let number: Int
    }

    /// The range is valid only for the result's note revision. Direct PDF hits
    /// carry the PDF digest instead. No paragraph text travels in this object.
    public let range: NSRange?
    public let paragraph: Int?
    public let page: Page?
    public enum PageIssue: String, Encodable, Sendable {
        case multiple, unresolved
    }
    public let pageIssue: PageIssue?
    public var ambiguous: Bool { pageIssue != nil }
    public let pdfDigest: String?
}

package struct PassageHit: Sendable {
    package let location: PassageLocation
    package let excerpt: String
    var inCapture = false
}

extension VaultIndex {
    package func citationOccurrences(in note: VaultPath) throws -> [CitationOccurrence] {
        try readSnapshot { db in
            try Self.occurrences(of: Self.indexedPath(note, in: db), in: db)
        }
    }

    private static func occurrences(of path: VaultPath, in db: Database) throws -> [CitationOccurrence] {
        try Row.fetchAll(db, sql: """
            SELECT source, page, origin, start, length, capture_start, capture_length
              FROM citation_use WHERE note = ? AND is_page ORDER BY start
            """, arguments: [path.value]).map { row in
            let raw: String = try row.decode(forColumn: "origin")
            guard let origin = IndexedEdge.Origin(rawValue: raw) else { throw invalidRow }
            let source: String? = try row.decode(forColumn: "source")
            let start: Int? = try row.decode(forColumn: "capture_start")
            let capture = try start.map { try NSRange(location: $0, length: row.decode(forColumn: "capture_length")) }
            return try CitationOccurrence(note: path, source: source.flatMap(VaultPath.init),
                                          page: row.decode(forColumn: "page"), origin: origin,
                                          range: NSRange(location: row.decode(forColumn: "start"),
                                                         length: row.decode(forColumn: "length")), capture: capture)
        }
    }

    static func wordPattern(_ terms: [String], prefixes: Bool) -> String {
        terms.map { word in
            let exact = "\"\(word)\""
            // Keep short initials literal. Reward whole words via their
            // additional exact match, including compounds such as Lernziel.
            return prefixes && word.count >= 3 ? "\(exact) OR \(exact)*" : exact
        }.joined(separator: " OR ")
    }

    /// One FTS search per type and page of file results. Repeating MATCH
    /// once per result rescans a common word's posting list for every book.
    static func passageHits(
        notes: [VaultPath], sources: [VaultPath], terms: [String], pattern: String, db: Database
    ) throws -> [VaultPath: [PassageHit]] {
        var result: [VaultPath: [PassageHit]] = [:]
        // Keep within SQLite's parameter limit even after many Show More actions.
        let batch = 500
        for start in stride(from: 0, to: sources.count, by: batch) {
            let paths = sources[start...].prefix(batch).map(\.value)
            let slots = Array(repeating: "?", count: paths.count).joined(separator: ",")
            let rows = try Row.fetchCursor(db, sql: """
                SELECT pdf_file.path, pdf_page.digest, number, snippet(pdf_fts, 0, '', '', '…', 18) AS excerpt
                  FROM pdf_file JOIN pdf_page USING(digest) JOIN pdf_fts ON pdf_fts.rowid = pdf_page.id
                 WHERE pdf_file.path IN (\(slots)) AND pdf_fts MATCH ?
                 ORDER BY bm25(pdf_fts), number
                """, arguments: StatementArguments(paths) + [pattern])
            while let row = try rows.next() {
                try Task.checkCancellation()
                let path = try path(row, "path")
                let page = try PassageLocation.Page(source: path, number: row.decode(forColumn: "number"))
                let location = try PassageLocation(range: nil, paragraph: nil, page: page, pageIssue: nil,
                                                   pdfDigest: row.decode(forColumn: "digest"))
                result[path, default: []].append(try PassageHit(location: location, excerpt: row.decode(forColumn: "excerpt")))
            }
        }
        for start in stride(from: 0, to: notes.count, by: batch) {
            let paths = notes[start...].prefix(batch).map(\.value)
            let hits = try noteHits(paths, pattern: pattern, terms: terms, db: db)
            result.merge(hits) { first, _ in first }
        }
        return result
    }

    /// Both search surfaces route the *winning paragraph* by its own citations.
    /// A capture's standalone citation may sit just below the quoted paragraph.
    struct CitationCursor {
        private let citations: [CitationOccurrence]
        private let capture: CitationOccurrence?
        private var cursor = 0

        init(path: VaultPath, db: Database) throws {
            citations = try occurrences(of: path, in: db)
            capture = citations.first { $0.capture != nil }
        }

        func inCapture(_ range: NSRange) -> Bool {
            guard let scope = capture?.capture else { return false }
            return NSIntersectionRange(scope, range) == range
        }

        /// Ranges must arrive in document order.
        mutating func location(range: NSRange, paragraph: Int) -> PassageLocation {
            var pages = Set<PassageLocation.Page?>()
            while cursor < citations.endIndex, citations[cursor].range.location < NSMaxRange(range) {
                let use = citations[cursor]
                if use.range.location >= range.location {
                    pages.insert(use.destination)
                }
                cursor += 1
            }
            if pages.isEmpty, let capture, inCapture(range) {
                pages.insert(capture.destination)
            }
            let issue: PassageLocation.PageIssue? = pages.contains(nil) ? .unresolved : pages.count > 1 ? .multiple : nil
            return PassageLocation(range: range, paragraph: paragraph, page: issue == nil ? pages.first ?? nil : nil,
                                   pageIssue: issue, pdfDigest: nil)
        }
    }

    private static func noteHits(
        _ paths: [String], pattern: String, terms: [String], db: Database
    ) throws -> [VaultPath: [PassageHit]] {
        let tokenizer = try db.makeTokenizer(.unicode61())
        let slots = Array(repeating: "?", count: paths.count).joined(separator: ",")
        let rows = try Row.fetchCursor(db, sql: """
            SELECT path, ordinal, start, length, linked, snippet(paragraph_fts, 0, ?, '', '…', 14) AS excerpt
              FROM paragraph JOIN paragraph_fts ON paragraph_fts.rowid = paragraph.id
             WHERE paragraph.path IN (\(slots)) AND paragraph_fts MATCH ?
             ORDER BY path, ordinal
            """, arguments: [LinkNames.matchMark] + StatementArguments(paths) + [pattern])
        var ranked: [VaultPath: [(hit: PassageHit, score: Int)]] = [:]
        var cursor: CitationCursor?
        var current: VaultPath?
        while let row = try rows.next() {
            try Task.checkCancellation()
            let path = try path(row, "path")
            if path != current {
                cursor = try CitationCursor(path: path, db: db)
                current = path
            }
            let marked: String = try row.decode(forColumn: "excerpt")
            let excerpt = LinkNames.withoutMatches(marked)
            let tokens = Set(try tokenizer.tokenize(document: excerpt).map(\.token))
            let score = terms.reduce(0) { partial, word in
                if tokens.contains(word) { return partial + 2 }
                return partial + (word.count >= 3 && tokens.contains { $0.hasPrefix(word) } ? 1 : 0)
            }
            let range = try NSRange(location: row.decode(forColumn: "start"), length: row.decode(forColumn: "length"))
            guard let location = try cursor?.location(range: range, paragraph: row.decode(forColumn: "ordinal"))
            else { throw invalidRow }
            // The score above must not see the names, or a link could change the order.
            let linked: String? = try row.decode(forColumn: "linked")
            let shown = linked.map { LinkNames.restored(in: marked, from: $0) } ?? excerpt
            let hit = PassageHit(location: location, excerpt: shown, inCapture: cursor?.inCapture(range) == true)
            ranked[path, default: []].append((hit, score))
        }
        return ranked.mapValues { $0.sorted { $0.score > $1.score }.map(\.hit) }
    }
}
