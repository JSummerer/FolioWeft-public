import Foundation
import GRDB

/// One parsed body link, including links that never made a resolved graph edge.
struct LinkOccurrence {
    let note: VaultPath
    let target: VaultPath?
    let origin: IndexedEdge.Origin
    let destination: String
    let page: Int?
    let isPage: Bool
    let invalidPage: Bool
    let lookup: String?
    let range: NSRange
    let block: NSRange
    let bodyStart: Int
    let capture: NSRange?
}

extension NoteRelationshipResolver.Reference {
    /// Only actual resolver ambiguities have candidate keys. A missing
    /// relative link elsewhere in the vault is no evidence for this file.
    func ambiguousLookup(from source: VaultPath) -> String? {
        guard ambiguous, origin == .wikilink else { return nil }
        let name = destination.precomposedStringWithCanonicalMapping
        if !name.contains("/") { return "name:" + name }
        let path = NoteRelationshipResolver.isRelativeWikiDestination(name)
            ? NoteRelationshipResolver.resolveRelativeWikiPath(name, from: source) : VaultPath(name)
        return path.map { "stem:" + $0.value.precomposedStringWithCanonicalMapping }
    }
}

extension NoteRelationshipResolver {
    static func ambiguousLookupKeys(for path: VaultPath) -> [String] {
        let name = path.name.precomposedStringWithCanonicalMapping
        var keys = ["name:" + name]
        if hasMarkdownExtension(name) {
            let stem = String(name.dropLast(3))
            if !hasMarkdownExtension(stem), !isPDF(stem) {
                keys.append("name:" + stem)
                keys.append("stem:" + String(path.value.dropLast(3)).precomposedStringWithCanonicalMapping)
            }
        }
        return keys
    }
}

/// A local reading view over one published index. Until a PDF's digest is
/// published, only links to the selected file can be attributed to it.
package struct SourceUses: Equatable, Sendable {
    package struct Capture: Equatable, Sendable {
        package let title: String
        package let revision: String
        package let reason: String?
        package let quote: String?
        package let source: VaultPath
        package let page: Int
        package let edition: QuoteEvidence.Edition
        /// Compares the receipt and citation only. Locating text on the page
        /// belongs to the reader when the passage is opened.
        package let match: QuoteEvidence.Match
    }

    package let digest: String?
    package let paths: [VaultPath]
    /// Observed byte changes to the selected registered file. This does
    /// not attribute any hand-written link to an earlier version.
    package let observedChanges: Int
    package let captures: [VaultPath: Capture]
    package let places: [SourceUse]
    package let unmatched: [SourceUse]
}

/// One paragraph, heading, list item or table row. All offsets are UTF-16
/// in the original Markdown, including front matter, at this revision.
package struct SourceUse: Equatable, Sendable {
    package enum Issue: Sendable { case ambiguous, invalidPage }

    package struct Route: Equatable, Sendable {
        package let range: NSRange
        package let origin: IndexedEdge.Origin
        package let destination: String
        package let source: VaultPath?
        package let page: Int?
        package let via: VaultPath?
        package let isCapture: Bool
        package let issue: Issue?
    }

    package let note: VaultPath
    package let title: String
    package let revision: String
    package let range: NSRange
    package let text: String
    package let routes: [Route]
}

extension NSString {
    /// node.body omits front matter. The stored block and jump coordinates
    /// include it, so normalize against the start of this revision's body.
    func referenceText(in block: NSRange, bodyStart: Int) throws -> String {
        guard bodyStart >= 0, block.location >= bodyStart else { throw VaultIndex.invalidRow }
        let start = block.location - bodyStart
        guard start <= length, block.length >= 0, block.length <= length - start else { throw VaultIndex.invalidRow }
        return substring(with: NSRange(location: start, length: block.length))
    }
}

extension VaultIndex {
    /// Owner-initiated local reading, like passages(for:). No model, discovery
    /// preview, PDF parsing or durable state change is involved in this query.
    package func sourceUses(of source: VaultPath) throws -> SourceUses {
        try readSnapshot { db in
            let selected = try Self.indexedPath(source, in: db)
            guard try Bool.fetchOne(db, sql: "SELECT kind = 'source' FROM node WHERE path = ?",
                                    arguments: [selected.value]) == true else { throw EvidenceError.stale }
            let files = try Row.fetchAll(db, sql: """
                SELECT path, digest, page_count FROM pdf_file JOIN pdf_text USING(digest)
                 WHERE digest = (SELECT digest FROM pdf_file WHERE path = ?)
                 ORDER BY path
                """, arguments: [selected.value])
            let digest: String? = try files.first?.decode(forColumn: "digest")
            let pageCount: Int? = try files.first?.decode(forColumn: "page_count")
            let paths = try files.isEmpty ? [selected] : files.map { try Self.path($0, "path") }
            var query = SourceUseQuery(pageCount: pageCount)
            try query.collect(linksTo: paths, throughPassages: false, in: db)
            try query.collect(linksTo: Array(query.saved.keys), throughPassages: true, in: db)
            return try query.result(index: self, selected: selected, paths: paths, digest: digest, in: db)
        }
    }
}

private struct SourceUseQuery {
    struct Position {
        let bodyStart: Int
        let block: NSRange
        let route: SourceUse.Route
    }

    let pageCount: Int?
    var saved = [VaultPath: PassageLocation.Page]()
    var positions = [VaultPath: [Position]]()

    /// Query each target index directly. Never join a note's entire Markdown
    /// body onto every occurrence. Keep under SQLite's bind parameter limit.
    private static func batches(_ keys: [String], db: Database, sql: String, visit: (Row) throws -> Void) throws {
        for start in stride(from: 0, to: keys.count, by: 500) {
            try Task.checkCancellation()
            let batch = keys[start...].prefix(500)
            let slots = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try Row.fetchCursor(db, sql: sql + " IN (\(slots))", arguments: StatementArguments(batch))
            while let row = try rows.next() {
                try Task.checkCancellation()
                try visit(row)
            }
        }
    }

    mutating func collect(linksTo paths: [VaultPath], throughPassages: Bool, in db: Database) throws {
        let keys = Set(paths.flatMap(NoteRelationshipResolver.ambiguousLookupKeys))
        for (column, values) in [("source", paths.map(\.value)), ("lookup", Array(keys))] {
            try Self.batches(values, db: db, sql: "SELECT * FROM citation_use WHERE " + column) { row in
                let note = try VaultIndex.path(row, "note")
                let destination: String = try row.decode(forColumn: "destination")
                let raw: String = try row.decode(forColumn: "origin")
                guard let origin = IndexedEdge.Origin(rawValue: raw) else { throw VaultIndex.invalidRow }
                let target: String? = try row.decode(forColumn: "source")
                let link = target.flatMap(VaultPath.init)
                // A section link within a capture doesn't cite the passage again.
                if throughPassages, link == note { return }
                let via = throughPassages ? link : nil
                let source = throughPassages ? via.flatMap { saved[$0]?.source } : link
                var page: Int? = try row.decode(forColumn: "page")
                if let via { page = saved[via]?.number }
                let capture: Bool = try row.decode(forColumn: "is_capture")
                if capture, let source, let page { saved[note] = .init(source: source, number: page) }

                let invalid: Bool = try row.decode(forColumn: "invalid_page")
                let issue: SourceUse.Issue?
                if link == nil {
                    // Report what the writer typed without choosing an edition.
                    if !throughPassages, let hash = destination.firstIndex(of: "#") {
                        let fragment = String(destination[destination.index(after: hash)...])
                        page = NoteLink.pageNumber(in: fragment) ?? NoteLink.selectionPage(in: fragment)
                    }
                    issue = .ambiguous
                } else if invalid || outsideDocument(page) {
                    issue = .invalidPage
                } else {
                    issue = nil
                }
                let range = try NSRange(location: row.decode(forColumn: "start"), length: row.decode(forColumn: "length"))
                let block = try NSRange(location: row.decode(forColumn: "block_start"),
                                        length: row.decode(forColumn: "block_length"))
                let route = SourceUse.Route(range: range, origin: origin, destination: destination, source: source,
                                            page: page, via: via, isCapture: capture, issue: issue)
                let start: Int = try row.decode(forColumn: "body_start")
                positions[note, default: []].append(Position(bodyStart: start, block: block, route: route))
            }
        }
    }

    private func outsideDocument(_ page: Int?) -> Bool {
        guard let page, let pageCount, pageCount > 0 else { return false }
        return page > pageCount
    }

    func result(index: VaultIndex, selected: VaultPath, paths: [VaultPath], digest: String?, in db: Database) throws -> SourceUses {
        var captures = [VaultPath: SourceUses.Capture]()
        var places = [SourceUse]()
        var unmatched = [SourceUse]()
        var history: VaultActivityLog?
        var ids = [VaultPath: UUID]()
        let files = try VaultTransaction(root: index.root)
        let catalog = try SourceCatalog.read(from: files)
        let observedChanges = catalog.sources.first { $0.path == selected && $0.sha256 == digest }
            .map { catalog.previousSHA256(for: $0.id).count } ?? 0
        if !saved.isEmpty {
            history = try index.captureHistory(for: files.read(VaultActivityFile.path) ?? Data())
            ids = Dictionary(uniqueKeysWithValues: catalog.sources.map { ($0.path, $0.id) })
        }
        let sql = """
            SELECT node.*, (SELECT count(*) FROM node AS other WHERE other.document_id = node.document_id) AS identities
              FROM node WHERE path
            """
        try Self.batches(positions.keys.sorted().map(\.value), db: db, sql: sql) { row in
            let node = try IndexedNode(row: row)
            if let citation = saved[node.path] {
                let count: Int = try row.decode(forColumn: "identities")
                let receipt = count == 1 ? node.documentID.flatMap { history?.captureReceipt($0) } : nil
                let evidence = QuoteEvidence.check(
                    receipt: receipt, noteID: node.documentID, capturedAt: node.capturedAt, quote: node.quote,
                    source: citation.source, sourceID: ids[citation.source], page: citation.number, digest: digest, pageText: nil)
                captures[node.path] = .init(title: node.title, revision: node.revision, reason: node.reason, quote: node.quote,
                                            source: citation.source, page: citation.number, edition: evidence.edition,
                                            match: evidence.match)
            }
            let body = node.body as NSString
            let groups = Dictionary(grouping: positions[node.path] ?? [], by: \.block)
            for (block, links) in groups {
                guard let first = links.first else { continue }
                let text = try body.referenceText(in: block, bodyStart: first.bodyStart)
                let routes = links.map(\.route).sorted { $0.range.location < $1.range.location }
                func place(_ routes: [SourceUse.Route]) -> SourceUse {
                    SourceUse(note: node.path, title: node.title, revision: node.revision, range: block, text: text,
                              routes: routes)
                }
                let matched = routes.filter { $0.issue == nil }
                let unknown = routes.filter { $0.issue != nil }
                if !matched.isEmpty { places.append(place(matched)) }
                if !unknown.isEmpty { unmatched.append(place(unknown)) }
            }
        }
        func order(_ lhs: SourceUse, _ rhs: SourceUse) -> Bool {
            lhs.note == rhs.note ? lhs.range.location < rhs.range.location : lhs.note < rhs.note
        }
        return SourceUses(digest: digest, paths: paths, observedChanges: observedChanges,
                          captures: captures, places: places.sorted(by: order),
                          unmatched: unmatched.sorted(by: order))
    }
}
