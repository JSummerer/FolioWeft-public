import Foundation
import GRDB

/// One saved passage, with the evidence needed to reject a stale navigation.
/// Equality includes intermediate capture revisions as well as both endpoints.
package struct ReopenPassage: Equatable, Sendable {
    package enum Reason: String, Sendable { case changedPDF, samePage }

    package let anchor: VaultPath
    package let anchorRevision: String
    package let note: VaultPath
    package let revision: String
    package let range: NSRange
    package let source: VaultPath
    package let page: Int
    package let pdfDigest: String
    package let excerpt: String
    package let reason: Reason
    let anchorID: UUID?
    let noteID: UUID?
    fileprivate let via: VaultPath?
    fileprivate let dependencies: [VaultPath: String]

    package var witnesses: [VaultPath] { dependencies.keys.sorted() }

    package var explanation: String {
        switch reason {
        case .changedPDF: "PDF changed since this quote was saved · p. \(page)"
        case .samePage where via != nil: "Another note links to a passage on p. \(page)"
        case .samePage: "Another note cites this PDF · p. \(page)"
        }
    }
}

extension VaultIndex {
    /// Called only on opening a saved note, and again to validate an explicit
    /// jump. Neither word matches nor graph distance are a reason to interrupt.
    package func reopenPassage(for anchor: VaultPath, revision: String) throws -> ReopenPassage? {
        try Task.checkCancellation()
        let publication = try verifiedPublication()
        // Most notes have no indexed route at all. Check only for a link on
        // the anchor itself before loading the policy. Never inspect a linked
        // note, its content or its purpose here.
        let linked = try read { db in
            let path = try Self.indexedPath(anchor, in: db)
            return try Int.fetchOne(db, sql: """
                SELECT 1 FROM citation_use WHERE note = ? AND source IS NOT NULL LIMIT 1
                """, arguments: [path.value]) != nil
        }
        guard linked else { return nil }
        try Task.checkCancellation()
        let result = try withEvidenceAccess { db, check, _, history -> ReopenPassage? in
            let path = try Self.indexedPath(anchor, in: db)
            let files = try VaultTransaction(root: root)
            let query = ReopenQuery(index: self, db: db, files: files, anchor: path)
            return try query.passage(revision: revision, history: history, check: check)
        }
        guard try verifiedPublication() == publication else { throw EvidenceError.stale }
        return result
    }
}

private struct ReopenQuery {
    let index: VaultIndex
    let db: Database
    let files: VaultTransaction
    let anchor: VaultPath

    /// Two paths to identical bytes on the same physical page are one source.
    private struct Page: Hashable {
        let digest: String
        let number: Int
    }

    private struct Route {
        let note: VaultPath
        let bodyStart: Int
        let range: NSRange
        let source: VaultPath
        let page: Page
        let capture: VaultPath?
        let captureRange: NSRange?

        init(_ row: Row) throws {
            note = try VaultIndex.path(row, "note")
            bodyStart = try row.decode(forColumn: "body_start")
            source = try VaultIndex.path(row, "source")
            page = try Page(digest: row.decode(forColumn: "digest"), number: row.decode(forColumn: "page"))
            range = try NSRange(location: row.decode(forColumn: "start"), length: row.decode(forColumn: "length"))
            let path: String? = try row.decode(forColumn: "capture")
            capture = path.flatMap(VaultPath.init)
            captureRange = try capture.map { _ in
                try NSRange(location: row.decode(forColumn: "capture_start"),
                            length: row.decode(forColumn: "capture_length"))
            }
        }
    }

    /// Walk out from one note or back from one indexed page. No LIMIT here.
    /// A hidden route must neither displace a permitted result nor count as
    /// another observation. Only a capture's own citation can be a bridge.
    private func routes(on page: Page? = nil) throws -> RowCursor {
        let filter: String
        var args: StatementArguments = ["anchor": anchor.value]
        if let page {
            filter = "pdf.digest = :digest AND c.page = :page"
            args += ["digest": page.digest, "page": page.number]
        } else {
            filter = "c.note IN (SELECT :anchor UNION SELECT source FROM citation_use WHERE note = :anchor)"
        }
        let comparison = page == nil ? "=" : "<>"
        return try Row.fetchCursor(db, sql: """
            WITH direct AS (
                SELECT c.note, c.body_start, c.source, pdf.digest, c.page,
                       CASE WHEN c.is_capture THEN c.note END AS capture, c.capture_start, c.capture_length,
                       CASE WHEN c.is_capture THEN c.capture_start ELSE c.block_start END AS start,
                       CASE WHEN c.is_capture THEN c.capture_length ELSE c.block_length END AS length
                  FROM citation_use c JOIN pdf_file pdf ON pdf.path = c.source JOIN pdf_text t ON t.digest = pdf.digest
                 WHERE \(filter) AND c.is_page AND c.page BETWEEN 1 AND t.page_count
            )
            SELECT d.*, CASE WHEN capture IS NOT NULL THEN 0 ELSE 2 END AS priority
              FROM direct d WHERE d.note \(comparison) :anchor
            UNION ALL
            SELECT link.note, link.body_start, d.source, d.digest, d.page, d.capture, d.capture_start, d.capture_length,
                   link.block_start, link.block_length, \(page == nil ? 1 : 3)
              FROM direct d JOIN citation_use link ON link.source = d.capture
             WHERE d.capture IS NOT NULL AND link.note \(comparison) :anchor AND link.note <> d.capture
            ORDER BY priority, note, start, source, page, capture
            """, arguments: args)
    }

    func passage(revision: String, history: Data, check: VaultIndex.ProseCheck) throws -> ReopenPassage? {
        let statement = try db.makeStatement(sql: """
            SELECT * FROM node WHERE path = ? AND kind = 'note'
            AND eligible(path, document_id, (captured_at IS NOT NULL OR is_text_capture))
            AND NOT EXISTS (SELECT 1 FROM node other WHERE other.document_id = node.document_id AND other.path <> node.path)
            """)
        var allowed: [VaultPath: IndexedNode] = [:]
        var blocked = Set<VaultPath>()
        func permitted(_ path: VaultPath) throws -> IndexedNode? {
            if let node = allowed[path] { return node }
            guard !blocked.contains(path), let node = try IndexedNode.fetchOne(statement, arguments: [path.value]),
                  try check(path, node.revision) else {
                blocked.insert(path)
                return nil
            }
            allowed[path] = node
            return node
        }
        guard let origin = try permitted(anchor), origin.revision == revision else { return nil }
        var log: VaultActivityLog?
        var sourceIDs = [VaultPath: UUID]()
        func evidence(_ capture: IndexedNode, on route: Route) throws -> QuoteEvidence? {
            guard let id = capture.documentID else { return nil }
            if log == nil {
                log = try index.captureHistory(for: history)
                let catalog = try SourceCatalog.read(from: files)
                sourceIDs = Dictionary(uniqueKeysWithValues: catalog.sources.map { ($0.path, $0.id) })
            }
            guard let receipt = log?.captureReceipt(id) else { return nil }
            let evidence = QuoteEvidence.check(
                receipt: receipt, noteID: id, capturedAt: capture.capturedAt, quote: capture.quote,
                source: route.source, sourceID: sourceIDs[route.source],
                page: route.page.number, digest: route.page.digest, pageText: nil)
            // A copied ID, changed capture time or legacy receipt without
            // a fingerprint cannot vouch for a quote or a route through it.
            guard evidence.edition == .unchanged || evidence.edition == .changed,
                  evidence.match != .citationChanged, evidence.match != .edited else { return nil }
            return evidence
        }

        var visited = Set<Page>()
        var pages = [Route]()
        var linked = Set<VaultPath>()
        var quotes = Set<String>()
        let own = try routes()
        while let row = try own.next() {
            try Task.checkCancellation()
            let route = try Route(row)
            if let path = route.capture {
                guard let capture = try permitted(path) else { continue }
                linked.insert(path)
                if let quote = capture.quote { quotes.insert(quote) }
                guard let version = try evidence(capture, on: route) else { continue }
                if version.edition == .changed {
                    guard let quote = capture.quote, !quote.allSatisfy(\.isWhitespace),
                          let span = route.captureRange else { continue }
                    try verifySource(route)
                    return result(origin, capture, route, range: span, text: quote, reason: .changedPDF)
                }
            }
            if visited.insert(route.page).inserted { pages.append(route) }
        }

        for start in pages {
            let others = try routes(on: start.page)
            while let row = try others.next() {
                try Task.checkCancellation()
                let route = try Route(row)
                guard !linked.contains(route.note), let target = try permitted(route.note) else { continue }
                var dependencies = [VaultPath: String]()
                if let via = start.capture, via != anchor { dependencies[via] = allowed[via]?.revision }
                if let via = route.capture {
                    guard let witness = try permitted(via), let version = try evidence(witness, on: route),
                          version.edition != .changed else { continue }
                    if via != target.path, via != anchor { dependencies[via] = witness.revision }
                }
                let text: String
                if route.capture == target.path {
                    guard let quote = NoteDocument.explanationQuote(target.body), !quotes.contains(quote) else { continue }
                    text = quote
                } else {
                    text = try excerpt(in: target, route: route)
                }
                guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                try verifySource(start)
                if route.source != start.source { try verifySource(route) }
                return result(origin, target, route, range: route.range, text: text,
                              reason: .samePage, dependencies: dependencies)
            }
        }
        return nil
    }

    private func result(_ origin: IndexedNode, _ target: IndexedNode, _ route: Route, range: NSRange,
                        text: String, reason: ReopenPassage.Reason,
                        dependencies: [VaultPath: String] = [:]) -> ReopenPassage {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return ReopenPassage(anchor: anchor, anchorRevision: origin.revision, note: target.path,
                             revision: target.revision, range: range, source: route.source, page: route.page.number,
                             pdfDigest: route.page.digest, excerpt: line.count > 160 ? String(line.prefix(159)) + "…" : line,
                             reason: reason, anchorID: origin.documentID, noteID: target.documentID,
                             via: route.capture == target.path ? nil : route.capture, dependencies: dependencies)
    }

    private func verifySource(_ route: Route) throws {
        guard let stamp = index.publishedSourceStamp(for: route.source),
              try files.fileStamp(at: route.source) == stamp else { throw EvidenceError.stale }
        if !stamp.supportsReuse {
            guard let bytes = try files.read(route.source), SourceObservation.digest(of: bytes) == route.page.digest
            else { throw EvidenceError.stale }
        }
    }

    /// Offsets refer to full Markdown. Remove all links, including their
    /// labels, so a bare citation cannot masquerade as an authored passage.
    private func excerpt(in note: IndexedNode, route: Route) throws -> String {
        let block = try (note.body as NSString).referenceText(in: route.range, bodyStart: route.bodyStart)
        let document = try NoteDocument(path: note.path, bytes: Data(block.utf8))
        let links = document.editorLinks.map(\.markup) + document.editorWikiLinks
        let text = NSMutableString(string: block)
        for link in links.sorted(by: { $0.location > $1.location }) {
            text.replaceCharacters(in: link, with: " ")
        }
        return text as String
    }
}
