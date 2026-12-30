import Darwin
import Foundation
import GRDB
import os

public struct IndexedNode: Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case note
        case source
    }

    public let path: VaultPath
    public let kind: Kind
    public let title: String
    public let body: String
    public let documentID: UUID?
    /// SHA-256 of the entire original Markdown, including relationship annotations.
    public let revision: String
    public let reason: String?
    public let quote: String?
    public let capturedAt: Date?
    public let isTextCapture: Bool
    public let capturedWith: VaultPath?
    public let source: VaultPath?
    public let page: Int?

    public var isCapture: Bool { capturedAt != nil || isTextCapture }
    public var isPassage: Bool { capturedAt != nil && !isTextCapture }
}

public struct IndexedEdge: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case ordinary
        case citation
        case supports
        case contradicts
    }

    public enum Origin: String, Codable, Sendable {
        case markdown
        case wikilink
        case frontMatter
    }

    public let from: VaultPath
    public let to: VaultPath
    public let kind: Kind
    public let origin: Origin
    public let page: Int?
    public let fragment: String?
}

public struct IndexedConnection: Equatable, Sendable {
    public enum Kind: Sendable {
        case outgoing
        case incoming
        case sharedSource
    }

    public let node: IndexedNode
    public let kind: Kind
    public let edge: IndexedEdge?
    public let sharedSource: VaultPath?
}

struct IndexedExplanation: Sendable {
    struct Endpoint: Sendable {
        let path: VaultPath
        let kind: String
        let revision: String
    }

    let first: IndexedNode
    let second: IndexedNode
    let links: [IndexedEdge]
    let endpoints: [VaultPath: Endpoint]
    let sharedSources: [IndexedNode]
    // Display groups only. A model request verifies current files separately.
    var indexedPDFs: [VaultPath: String] = [:]
    var quoteInputs: [VaultPath: QuoteInput] = [:]
    var quotes: [VaultPath: QuoteEvidence] = [:]
}

public enum VaultIndexError: LocalizedError, Equatable {
    case unsafeDatabase(URL)

    public var errorDescription: String? {
        switch self {
        case .unsafeDatabase(let url): "An unexpected file at .folioweft/\(url.lastPathComponent) blocks the vault index."
        }
    }
}

/// A rebuildable snapshot of the current vault. Every query reads the same node and edge tables.
public final class VaultIndex: Sendable {
    public static let relativeDatabasePath = ".folioweft/index.sqlite3"

    let root: URL
    let passageVectors = PassageVectors()
    private let baseline = OSAllocatedUnfairLock<Baseline?>(initialState: nil)

    private struct AccessSnapshot {
        let digest: String
        let access: EvidenceAccess
        let history: VaultActivityLog
    }

    private let lastAccess = OSAllocatedUnfairLock<AccessSnapshot?>(initialState: nil)

    /// Read the actual history inside the caller’s stable read. A file stamp or the index
    /// generation alone cannot distinguish new blind marks, a rollback, or a replaced log.
    func evidenceAccess(for bytes: Data) throws -> EvidenceAccess {
        try accessSnapshot(for: bytes).access
    }

    func captureHistory(for bytes: Data) throws -> VaultActivityLog {
        try accessSnapshot(for: bytes).history
    }

    private func accessSnapshot(for bytes: Data) throws -> AccessSnapshot {
        let digest = SourceObservation.digest(of: bytes)
        if let cached = lastAccess.withLock({ $0 }), cached.digest == digest { return cached }
        let history = try VaultActivityLog(bytes: bytes)
        let snapshot = AccessSnapshot(digest: digest, access: EvidenceAccess(log: history), history: history)
        lastAccess.withLock { $0 = snapshot }
        return snapshot
    }

    /// An in-process display cache key. Call refresh first to detect external changes.
    public var publicationID: UUID? { baseline.withLock { $0?.id } }

    func publishedSourceStamp(for path: VaultPath) -> VaultTransaction.FileStamp? {
        baseline.withLock { $0?.inventory.sourceStamps[path] }
    }

    /// Before following a saved route, check for changes outside the app too.
    /// A new namesake can make yesterday's unique wikilink ambiguous even when
    /// neither endpoint has changed. Only an explicit jump pays for this scan.
    package func verifyPublishedReferences() throws {
        try VaultTransaction(root: root).withIndexAccess { current, _, _ in
            let id = try verifiedPublication()
            guard let prior = baseline.withLock({ $0 }), prior.id == id,
                  current.hasSameNotes(as: prior.inventory),
                  current.hasSameSources(as: prior.inventory) else { throw EvidenceError.stale }
        }
    }

    /// A second instance can replace the database without updating our in-memory
    /// publication. History must never join results from two different indexes.
    func verifiedPublication() throws -> UUID {
        guard let prior = baseline.withLock({ $0 }),
              try checkedDatabase().stamp == prior.database else { throw EvidenceError.stale }
        return prior.id
    }

    public init(root: URL) throws {
        self.root = try VaultWriteGate.verifiedRoot(root)
    }

    package enum RebuildPhase: Sendable {
        case readingNotes(completed: Int, total: Int)
        case resolvingLinks
        case preparingSearch
    }

    /// Called serially inside the index transaction. Observers should enqueue
    /// UI updates without blocking or calling back into the vault.
    package typealias RebuildObserver = @Sendable (RebuildPhase) -> Void

    /// Unconditionally reconstruct from files, even if a cached index exists.
    @discardableResult
    public func rebuild() throws -> [VaultPath] {
        let folders = try rebuild(reporting: nil)
        try finishPDFIndex()
        return folders
    }

    package func rebuild(reporting observer: RebuildObserver?) throws -> [VaultPath] {
        try publish(allowReuse: false, observer: observer)
    }

    /// Only the private workspace on this Mac may supply a checkpoint.
    /// A rebuild requested for recovery always bypasses it.
    package func openNotes(reusingPDFs checkpoint: String?, reporting observer: RebuildObserver?) throws -> [VaultPath] {
        do {
            return try publish(allowReuse: false, observer: observer, checkpoint: checkpoint)
        } catch VaultTransactionError.notesChanged where checkpoint != nil {
            // An external writer changed a file during the rebuild. Discard
            // the clone and take a new inventory before scheduling extraction.
            return try publish(allowReuse: false, observer: observer)
        }
    }

    package var pdfCheckpoint: String? {
        guard let prior = baseline.withLock({ $0 }), prior.pendingPDFs.isEmpty else { return nil }
        return PDFTextIndex.checkpoint(prior.database, prior.inventory)
    }

    /// Reuse only this instance's previously published file. Rebuild whenever the
    /// namespace could change the resolution of an existing reference.
    @discardableResult
    public func refresh() throws -> [VaultPath] {
        let folders = try refreshNotes()
        try finishPDFIndex()
        return folders
    }

    /// The workspace can start reading and writing before page extraction finishes.
    package func refreshNotes() throws -> [VaultPath] {
        try publish(allowReuse: true)
    }

    private struct RefreshChanges {
        var edited: Set<VaultPath>
        var removed: VaultPath?
        let sameNames: Bool
    }

    private struct Baseline {
        let id = UUID()
        var database: VaultTransaction.FileStamp
        var pendingPDFs: Set<VaultPath>
        let inventory: VaultTransaction.Inventory
        let notes: [VaultPath: VaultIndexSnapshot.NoteState]
        let resolver: NoteRelationshipResolver?
        /// A single readable edit or addition, with no other affected origin.
        /// Never advance a display across a missed publication.
        let singleEdit: (previous: UUID, path: VaultPath)?

        func hasSamePDFWork(as other: Self) -> Bool {
            pendingPDFs == other.pendingPDFs && inventory.hasSameSources(as: other.inventory)
        }

        static func stamp(_ url: URL) -> VaultTransaction.FileStamp? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            return VaultTransaction.FileStamp(info)
        }

        func changes(in current: VaultTransaction.Inventory, at url: URL) -> RefreshChanges? {
            // Swift equates canonically equivalent spellings. SQLite stores the actual path bytes.
            func samePath(_ lhs: VaultPath, _ rhs: VaultPath) -> Bool {
                lhs.value.utf8.elementsEqual(rhs.value.utf8)
            }
            guard Self.stamp(url) == database,
                  current.sources.elementsEqual(inventory.sources, by: samePath) else { return nil }
            var removed: VaultPath?
            for prior in inventory.notes {
                if let i = current.noteStamps.index(forKey: prior) {
                    guard samePath(prior, current.noteStamps[i].key) else { return nil }
                } else {
                    guard removed == nil, notes[prior] != nil else { return nil }
                    removed = prior
                }
            }
            var changed = Set(current.notes.filter {
                current.noteStamps[$0]?.supportsReuse != true || current.noteStamps[$0] != inventory.noteStamps[$0]
            })
            let additions = changed.filter { inventory.noteStamps[$0] == nil }
            // In addition to edits and new notes, handle a single move or rename.
            // Other removals take the complete rebuild path.
            if let removed {
                // Without a plain ".md" a note's list of names may miss its links.
                guard additions.count == 1, (additions + [removed]).allSatisfy({
                    NoteRelationshipResolver.hasMarkdownExtension($0.name)
                }) else { return nil }
            }
            if !additions.isEmpty {
                let names = Set((additions + [removed].compactMap(\.self)).map { VaultIndexSnapshot.nameKey($0.name) })
                for (path, note) in notes where path != removed && !names.isDisjoint(with: note.names) {
                    changed.insert(path)
                }
            }
            return RefreshChanges(edited: changed, removed: removed, sameNames: additions.isEmpty && removed == nil)
        }
    }

    /// The caller has verified the reviewed note's bytes. A copy can appear before
    /// the next index refresh, so reuse IDs only for unchanged files.
    func hasUniqueIdentity(
        _ id: UUID, at path: VaultPath, in inventory: VaultTransaction.Inventory,
        read: (VaultPath) throws -> Data?
    ) throws -> Bool {
        guard let slot = inventory.noteStamps.index(forKey: path),
              inventory.noteStamps[slot].key.value.utf8.elementsEqual(path.value.utf8) else { return false }
        let prior = baseline.withLock { $0 }
        for other in inventory.notes where other != path {
            try Task.checkCancellation()
            if let prior, let stamp = inventory.noteStamps[other], stamp.supportsReuse,
               prior.inventory.noteStamps[other] == stamp {
                if prior.notes[other]?.id == id { return false }
            } else {
                guard let bytes = try read(other) else { return false }
                // As in the index, non-UTF-8 files have no readable note identity.
                guard let markdown = String(data: bytes, encoding: .utf8) else { continue }
                if NoteDocument.captureMetadata(in: markdown).id == id { return false }
            }
        }
        return true
    }

    /// The caller still reads all selected notes from disk, resolves against the complete
    /// namespace and checks the inventory under the write lock. Nil means scan everything.
    func moveInputs(
        for path: VaultPath, to destination: VaultPath, undoing id: UUID? = nil, in current: VaultTransaction.Inventory
    ) throws -> Set<VaultPath>? {
        guard let prior = baseline.withLock({ $0 }), let source = prior.notes[path],
              current.noteStamps.values.allSatisfy(\.supportsReuse), prior.inventory.hasSameNotes(as: current),
              try checkedDatabase().stamp == prior.database,
              [path, destination].allSatisfy({ NoteRelationshipResolver.hasMarkdownExtension($0.name) }) else { return nil }
        // A link that already uses the new name could change its target as well.
        let names = Set([path, destination].map { VaultIndexSnapshot.nameKey($0.name) })
        let identity = id ?? source.id
        var paths: Set<VaultPath> = [path]
        for (origin, note) in prior.notes {
            if !names.isDisjoint(with: note.names) || (identity != nil && note.id == identity) {
                paths.insert(origin)
            }
        }
        return paths
    }

    private func publish(allowReuse: Bool, observer: RebuildObserver? = nil, checkpoint: String? = nil) throws -> [VaultPath] {
        try Task.checkCancellation()
        let storage = try VaultTransaction(root: root)
        return try storage.withIndexAccess { inventory, read, resolve in
            let (destination, stamp) = try checkedDatabase()
            let prior = allowReuse ? baseline.withLock { $0 } : nil
            let changes = prior?.changes(in: inventory, at: destination)
            if changes?.edited.isEmpty == true, prior?.inventory.sourceStamps == inventory.sourceStamps,
               inventory.sourceStamps.values.allSatisfy(\.supportsReuse) {
                return inventory.folders
            }
            let folder = destination.deletingLastPathComponent()
                .appendingPathComponent("index-build-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let scratch = folder.appendingPathComponent("index.sqlite3")

            // No writer ever opens the published file. If copy-on-write is unavailable
            // or a note changed readability, fall back to the full recovery path.
            var snapshot: VaultIndexSnapshot?
            if let prior, let changes, changes.edited.allSatisfy({
                prior.notes[$0] != nil || prior.inventory.noteStamps[$0] == nil
            }) {
                do {
                    var retained = prior.notes
                    if let removed = changes.removed { retained.removeValue(forKey: removed) }
                    let edits = try VaultIndexSnapshot(inventory: inventory, read: read, resolve: resolve,
                                                       replacing: retained, editedPaths: changes.edited,
                                                       resolver: changes.sameNames ? prior.resolver : nil)
                    if Baseline.stamp(destination) == prior.database,
                       clonefile(destination.path, scratch.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                        guard Baseline.stamp(destination) == prior.database else { throw VaultTransactionError.notesChanged }
                        snapshot = edits
                    }
                } catch VaultConventionError.invalidUTF8 {
                    // Inbound links to an unreadable note must also be reconsidered.
                }
            }

            let incremental = snapshot != nil
            // A rename can invalidate every note link. Keep page text for
            // unchanged PDFs even when we need a fresh note projection.
            var cloned = incremental
            if !cloned, let prior, !inventory.sources.isEmpty, Baseline.stamp(destination) == prior.database,
               clonefile(destination.path, scratch.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                guard Baseline.stamp(destination) == prior.database else { throw VaultTransactionError.notesChanged }
                cloned = true
            }
            var pending = Set(inventory.sources)
            var stale: [VaultPath] = []
            if !cloned, let checkpoint, let stamp,
               (try? destination.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
               PDFTextIndex.checkpoint(stamp, inventory) == checkpoint,
               clonefile(destination.path, scratch.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                guard Baseline.stamp(destination) == stamp else { throw VaultTransactionError.notesChanged }
                // Still rebuild every note, edge, hold and alias from the vault.
                cloned = true
                pending.removeAll()
            } else if cloned, let prior {
                for path in prior.inventory.sources {
                    if let key = inventory.sourceStamps.index(forKey: path),
                       inventory.sourceStamps[key].key.value.utf8.elementsEqual(path.value.utf8),
                       inventory.sourceStamps[key].value.supportsReuse,
                       inventory.sourceStamps[key].value == prior.inventory.sourceStamps[path] {
                        if !prior.pendingPDFs.contains(path) { pending.remove(path) }
                    } else {
                        stale.append(path)
                    }
                }
            }
            let update = try snapshot ?? VaultIndexSnapshot(inventory: inventory, read: read, resolve: resolve,
                                                            observer: observer)
            try Task.checkCancellation()
            observer?(.preparingSearch)
            try Self.write(update, to: scratch, incremental: incremental,
                           removed: incremental ? changes?.removed : nil, cloned: cloned, stalePDFs: stale)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scratch.path)
            if cloned, checkpoint != nil {
                // The transaction excludes other app writers, not external
                // edits while reconstructing Markdown and the search index.
                let current = try storage.inventory()
                guard current.hasSameSources(as: inventory), current.hasSameNotes(as: inventory)
                else { throw VaultTransactionError.notesChanged }
            }
            try Task.checkCancellation()
            _ = try checkedDatabase()
            guard Darwin.rename(scratch.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var singleEdit: (previous: UUID, path: VaultPath)?
            if incremental, changes?.removed == nil, update.entries.count == 1, let prior {
                singleEdit = (prior.id, update.entries[0].node.path)
            }
            let next = Baseline.stamp(destination).map {
                Baseline(database: $0, pendingPDFs: pending, inventory: inventory,
                         notes: update.notesByPath, resolver: update.resolver,
                         singleEdit: singleEdit)
            }
            baseline.withLock { $0 = next }
            return inventory.folders
        }
    }

    package var pendingPDFCount: Int { baseline.withLock { $0?.pendingPDFs.count ?? 0 } }

    /// Prepare a private successor without holding the write gate. If Save
    /// publishes first, rebase only the verified page rows onto that snapshot.
    /// This does not change note identities, graph versions or filing reviews.
    package func finishPDFIndex(
        serializingWith gate: NSLock? = nil, extractor: any PDFTextExtractor = PDFKitTextExtractor(),
        progress: (@Sendable (Int) -> Void)? = nil
    ) throws {
        let storage = try VaultTransaction(root: root)
        while let prior = baseline.withLock({ $0 }), !prior.pendingPDFs.isEmpty {
            try Task.checkCancellation()
            let jobs = prior.pendingPDFs.sorted().prefix(12)
            let paths = jobs.compactMap { path in prior.inventory.sourceStamps[path].map { (path, $0) } }
            guard paths.count == jobs.count else { throw EvidenceError.stale }
            let prepared: [PDFTextIndex.Prepared]
            do {
                prepared = try PDFTextIndex.prepare(paths, in: storage, index: self, extractor: extractor)
            } catch EvidenceError.stale {
                // A concurrent refresh may have replaced a later book in the
                // batch. Retry only when a new inventory actually exists.
                let latest = try storage.withStableRead { _ in baseline.withLock { $0 } }
                guard let latest, !latest.hasSamePDFWork(as: prior) else { throw EvidenceError.stale }
                continue
            }
            while true {
                try Task.checkCancellation()
                // A prepared duplicate may borrow an existing digest from a
                // different path. Re-plan if that copy disappeared in a refresh.
                guard let current = baseline.withLock({ $0 }), current.hasSamePDFWork(as: prior) else { break }
                let (url, stamp) = try checkedDatabase()
                guard stamp == current.database else {
                    if try storage.withStableRead({ _ in baseline.withLock { $0?.database } }) != current.database {
                        continue
                    }
                    throw EvidenceError.stale
                }
                let folder = url.deletingLastPathComponent().appendingPathComponent("index-build-\(UUID())")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: folder) }
                let scratch = folder.appendingPathComponent("index.sqlite3")
                if clonefile(url.path, scratch.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try FileManager.default.copyItem(at: url, to: scratch)
                }
                guard Baseline.stamp(url) == current.database else {
                    if try storage.withStableRead({ _ in baseline.withLock { $0?.database } }) != current.database {
                        continue
                    }
                    throw EvidenceError.stale
                }
                try PDFTextIndex.write(prepared, to: scratch)
                gate?.lock()
                defer { gate?.unlock() }
                try Task.checkCancellation()
                if baseline.withLock({ $0?.database }) != current.database { continue }
                let published = try storage.withStableRead { read in
                    guard baseline.withLock({ $0?.database }) == current.database else { return false }
                    guard try checkedDatabase().stamp == current.database else { throw EvidenceError.stale }
                    for item in prepared {
                        guard try storage.fileStamp(at: item.path) == item.stamp else { throw EvidenceError.stale }
                        if !item.stamp.supportsReuse {
                            guard try read(item.path).map(SourceObservation.digest) == item.digest else {
                                throw EvidenceError.stale
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard Darwin.rename(scratch.path, url.path) == 0, let stamp = Baseline.stamp(url) else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    baseline.withLock { state in
                        state?.database = stamp
                        state?.pendingPDFs.subtract(prepared.map(\.path))
                    }
                    return true
                }
                guard published else { continue }
                progress?(pendingPDFCount)
                break
            }
        }
    }

    public func nodes() throws -> [IndexedNode] {
        try readSnapshot { try fetchNodes($0, includingBodies: true) }
    }

    func notes(withID id: UUID) throws -> [IndexedNode] {
        try readSnapshot { db in
            try IndexedNode.fetchAll(db, sql: """
                SELECT * FROM node WHERE document_id = ? AND kind = 'note' LIMIT 2
                """, arguments: [id.uuidString])
        }
    }

    public func edges() throws -> [IndexedEdge] {
        try readSnapshot(fetchEdges)
    }

    /// Display-only graphs can leave body strings empty. Note revisions and labels remain available.
    public func graph(includingBodies: Bool = true) throws -> IndexedGraph {
        try readSnapshot { db in
            IndexedGraph(nodes: try fetchNodes(db, includingBodies: includingBodies), edges: try fetchEdges(db))
        }
    }

    /// Fetch just the display rows replaced in the last transaction. The
    /// database remains authoritative, including for the order of parallel links.
    package func updatingDisplayGraph(_ graph: IndexedGraph, from oldID: UUID, to newID: UUID) throws
        -> (graph: IndexedGraph, inserted: VaultPath?)? {
        guard let current = baseline.withLock({ $0 }), current.id == newID,
              let edit = current.singleEdit, edit.previous == oldID else { return nil }
        let result: IndexedGraph? = try readSnapshot { db in
            guard let node = try IndexedNode.fetchOne(db, sql: """
                SELECT \(Self.displayColumns()) FROM node WHERE path = ?
                """, arguments: [edit.path.value]) else { return nil }
            let edges = try IndexedEdge.fetchAll(db, sql: """
                SELECT * FROM edge WHERE origin_path = ? ORDER BY rowid
                """, arguments: [edit.path.value])
            return graph.updating(node, outgoing: edges)
        }
        guard let result, (try? verifiedPublication()) == newID else { return nil }
        return (result, graph.node(at: edit.path) == nil ? edit.path : nil)
    }

    /// Reuse one light projection for navigation. Only text captures use
    /// the beginning of a body as their preview in the library.
    private static func displayColumns(textCaptures: Bool = false) -> String {
        let body = textCaptures ? "CASE WHEN node.is_text_capture THEN node.body ELSE '' END" : "''"
        return """
            node.path, node.kind, node.title, \(body) AS body, node.document_id, node.revision,
            node.reason, node.quote, node.captured_at, node.is_text_capture, node.captured_with,
            node.source_path, node.page
            """
    }

    private func fetchNodes(_ db: Database, includingBodies: Bool) throws -> [IndexedNode] {
        let columns = includingBodies ? "node.*" : Self.displayColumns()
        return try IndexedNode.fetchAll(db, sql: "SELECT \(columns) FROM node ORDER BY path")
    }

    private func fetchEdges(_ db: Database) throws -> [IndexedEdge] {
        try IndexedEdge.fetchAll(db, sql: "SELECT * FROM edge ORDER BY origin_path, rowid")
    }

    public func search(_ query: String, limit: Int? = nil) throws -> [IndexedNode] {
        try search(query, limit: limit, display: false).rows.map(\.node)
    }

    /// Keep a file's primary citation separate from the page beside a hit.
    /// Search previews never use protected drafts or the activity log.
    package struct LibraryMatch: Sendable {
        package let node: IndexedNode
        package let hits: [PassageHit]
        package var path: VaultPath { node.path }
        /// Only a hit inside the saved passage should fall back to its quote.
        package var excerpt: String? {
            guard let hit = hits.first, !hit.inCapture else { return nil }
            return hit.excerpt
        }
        package var location: PassageLocation? { hits.first?.location }
    }

    package typealias LibraryPage = (rows: [LibraryMatch], terms: Set<String>)

    package func searchLibrary(
        _ query: String, limit: Int, filter: LibraryFilter = .all, properties: [LibraryProperty] = []
    ) throws -> LibraryPage {
        try search(query, limit: limit, display: true, filter: filter, properties: properties)
    }

    func search(
        _ query: String, limit: Int?, display: Bool, filter: LibraryFilter = .all,
        properties: [LibraryProperty] = [], includingPrefixes: Bool = true
    ) throws -> LibraryPage {
        let rowLimit = limit.map { max(0, $0) } ?? -1
        return try readSnapshot { db in
            let columns = display ? Self.displayColumns(textCaptures: true) : "node.*"
            let browsing = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            var predicate = filter.predicate(browsing: browsing && properties.isEmpty)
            var arguments: StatementArguments = []
            for property in properties {
                predicate += " AND node.path IN (SELECT path FROM note_property WHERE name_key = ?"
                arguments += [property.nameKey]
                if let value = property.valueKey {
                    predicate += " AND value_key = ?"
                    arguments += [value]
                }
                predicate += ")"
            }
            arguments += [rowLimit]
            if browsing {
                let rows = try IndexedNode.fetchAll(db, sql: """
                    SELECT \(columns) FROM node WHERE \(predicate)
                    ORDER BY captured_at DESC, path LIMIT ?
                    """, arguments: arguments)
                return (rows.map { LibraryMatch(node: $0, hits: []) }, [])
            }
            let terms = try Self.matchTerms(for: query, in: db)
            guard !terms.isEmpty else { return ([], []) }
            let words = terms.sorted()
            let pattern = Self.wordPattern(words, prefixes: includingPrefixes)
            // Collapse to one ranked entry per file before paging. The
            // strongest page represents a PDF, not the sum of all its pages.
            let rows = try Row.fetchAll(db, sql: """
                WITH matches AS MATERIALIZED (
                    SELECT search.rowid AS id, bm25(search, 12, 8, 5, 12, 4, 3, 1, 1) AS score
                      FROM search WHERE search MATCH ?
                    UNION ALL
                    SELECT node.rowid, bm25(pdf_fts)
                      FROM pdf_fts JOIN pdf_page ON pdf_page.id = pdf_fts.rowid
                      JOIN pdf_file USING(digest) JOIN node ON node.path = pdf_file.path
                     WHERE pdf_fts MATCH ?
                )
                SELECT \(columns), node.requires_copy_record AS protected
                  FROM (SELECT id, min(score) AS score FROM matches GROUP BY id) AS hit
                  JOIN node ON node.rowid = hit.id
                 WHERE \(predicate)
                 ORDER BY hit.score * CASE WHEN node.captured_at IS NOT NULL AND NOT node.is_text_capture
                                           THEN 1.15 ELSE 1.0 END, node.captured_at DESC, node.path LIMIT ?
                """, arguments: [pattern, pattern] + arguments)
            let nodes = try rows.map(IndexedNode.init(row:))
            guard display else { return (nodes.map { LibraryMatch(node: $0, hits: []) }, terms) }
            var notes: [VaultPath] = [], sources: [VaultPath] = []
            for (row, node) in zip(rows, nodes) {
                try Task.checkCancellation()
                let protected: Bool = try row.decode(forColumn: "protected")
                guard !protected else { continue }
                if node.kind == .source { sources.append(node.path) }
                else { notes.append(node.path) }
            }
            let matches = try Self.passageHits(notes: notes, sources: sources, terms: words, pattern: pattern, db: db)
            return (nodes.map { LibraryMatch(node: $0, hits: matches[$0.path] ?? []) }, terms)
        }
    }

    /// Swift considers canonically equivalent spellings equal. SQLite uses the bytes of
    /// the directory entry. Resolve only that difference, inside the same read as the query.
    static func indexedPath(_ requested: VaultPath, in db: Database) throws -> VaultPath {
        let key = requested.value.precomposedStringWithCanonicalMapping
        let actual = try String.fetchOne(db, sql: "SELECT path FROM spelling WHERE key = ?", arguments: [key])
        guard let path = VaultPath(actual ?? key), path == requested else { throw invalidRow }
        return path
    }

    public func passages(for source: VaultPath, includingBodies: Bool = true) throws -> [IndexedNode] {
        let columns = includingBodies ? "node.*" : Self.displayColumns()
        return try readSnapshot { db in
            try IndexedNode.fetchAll(db, sql: """
                SELECT \(columns) FROM node
                WHERE node.captured_at IS NOT NULL AND NOT node.is_text_capture AND node.source_path = ?
                ORDER BY node.captured_at DESC, node.path
                """, arguments: [Self.indexedPath(source, in: db).value])
        }
    }

    public func connections(of path: VaultPath) throws -> [IndexedConnection] {
        try connections(of: path, includingBodies: true)
    }

    /// The note inspector needs labels, paths and every edge, but loading
    /// a large neighbouring note's body once per backlink can exhaust memory
    /// before the editor even opens. Keep the full-content API unchanged.
    package func connections(of path: VaultPath, includingBodies: Bool) throws -> [IndexedConnection] {
        try readSnapshot { db in
            try connections(at: Self.indexedPath(path, in: db), in: db, includingBodies: includingBodies)
        }
    }

    /// The inspector should never combine links from one publication with
    /// unresolved destinations from another.
    package func inspection(of path: VaultPath, using graph: IndexedGraph, publication id: UUID?) throws
        -> (connections: [IndexedConnection], issues: [IndexIssue]) {
        let current = id != nil && (try? verifiedPublication()) == id
        return try readSnapshot { db in
            let path = try Self.indexedPath(path, in: db)
            let issues = try issueRows(in: db, path: path)
            // Both checks bracket opening this database. Never join cached
            // edges to a file replaced by another index or another process.
            if current, (try? verifiedPublication()) == id {
                return (graph.directConnections(of: path) + graph.sharedSourceConnections(of: path), issues)
            }
            return (try connections(at: path, in: db, includingBodies: false), issues)
        }
    }

    private func connections(at path: VaultPath, in db: Database, includingBodies: Bool) throws -> [IndexedConnection] {
        let columns = includingBodies ? "node.*" : Self.displayColumns()
        let direct = try Row.fetchAll(db, sql: """
            SELECT \(columns), edge.origin_path, edge.target_path,
                edge.kind AS edge_kind, edge.origin, edge.page AS edge_page, edge.fragment
            FROM edge JOIN node ON node.path = CASE
                WHEN edge.origin_path = ? THEN edge.target_path
                ELSE edge.origin_path
            END
            WHERE (edge.origin_path = ? OR edge.target_path = ?) AND node.path <> ?
            ORDER BY node.path, edge.origin_path, edge.rowid
            """, arguments: [path.value, path.value, path.value, path.value])
        return try direct.map { row in
            let edge = try IndexedEdge(row: row, kindColumn: "edge_kind", pageColumn: "edge_page")
            return IndexedConnection(node: try IndexedNode(row: row), kind: edge.from == path ? .outgoing : .incoming,
                                     edge: edge, sharedSource: nil)
        } + sharedSources(at: path, in: db, columns: columns)
    }

    private func sharedSources(at path: VaultPath, in db: Database, columns: String) throws -> [IndexedConnection] {
        let shared = try Row.fetchAll(db, sql: """
            SELECT DISTINCT \(columns), other.target_path AS shared_source
            FROM edge AS own
            JOIN edge AS other ON other.target_path = own.target_path
            JOIN node ON node.path = other.origin_path
            WHERE own.origin_path = ? AND other.origin_path <> ?
                AND own.kind = 'citation' AND other.kind = 'citation'
            ORDER BY node.path, shared_source
            """, arguments: [path.value, path.value])

        return try shared.map { row in
            IndexedConnection(node: try IndexedNode(row: row), kind: .sharedSource, edge: nil,
                              sharedSource: try Self.path(row, "shared_source"))
        }
    }

    /// Both selected notes, their incident links, and the shared-source fact come from one SQLite read.
    func explanation(first: VaultPath, second: VaultPath) throws -> IndexedExplanation {
        guard first != second else { throw ExplanationError.sameNote }
        return try readSnapshot { db in
            let first = try Self.indexedPath(first, in: db)
            let second = try Self.indexedPath(second, in: db)
            let arguments: StatementArguments = [first.value, second.value]
            let notes = try IndexedNode.fetchAll(db, sql: """
                SELECT * FROM node WHERE kind = 'note' AND path IN (?, ?)
                """, arguments: arguments)
            guard let primary = notes.first(where: { $0.path == first }) else {
                throw ExplanationError.missingNote(first)
            }
            guard let secondary = notes.first(where: { $0.path == second }) else {
                throw ExplanationError.missingNote(second)
            }
            if let id = primary.documentID, id == secondary.documentID { throw ExplanationError.sameNote }

            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT edge.*, source.kind AS from_kind,
                                source.revision AS from_revision, target.revision AS to_revision,
                                target.kind AS to_kind, pdf_file.digest AS pdf_digest
                FROM edge
                JOIN node AS source ON source.path = edge.origin_path
                JOIN node AS target ON target.path = edge.target_path
                LEFT JOIN pdf_file ON pdf_file.path = edge.target_path
                WHERE edge.origin_path IN (?, ?) OR edge.target_path IN (?, ?)
                ORDER BY edge.origin_path, edge.target_path, edge.kind, edge.origin, edge.page, edge.fragment
                """, arguments: [first.value, second.value, first.value, second.value])
            var endpoints: [VaultPath: IndexedExplanation.Endpoint] = [:]
            var pdfs = [VaultPath: String]()
            var links: [IndexedEdge] = []
            for row in rows {
                let edge = try IndexedEdge(row: row)
                links.append(edge)
                if let digest: String = try row.decode(forColumn: "pdf_digest") { pdfs[edge.to] = digest }
                for (path, prefix) in [(edge.from, "from"), (edge.to, "to")] where
                    path != first && path != second && endpoints[path] == nil {
                    endpoints[path] = try .init(
                        path: path, kind: row.decode(forColumn: prefix + "_kind"),
                        revision: row.decode(forColumn: prefix + "_revision")
                    )
                }
            }
            let shared = try IndexedNode.fetchAll(db, sql: """
                SELECT node.* FROM node
                JOIN edge ON edge.target_path = node.path AND edge.kind = 'citation'
                WHERE node.kind = 'source' AND edge.origin_path IN (?, ?)
                GROUP BY node.path HAVING count(DISTINCT edge.origin_path) = 2
                ORDER BY node.path
                """, arguments: arguments)
            var selection = IndexedExplanation(first: primary, second: secondary, links: links,
                                               endpoints: endpoints, sharedSources: shared, indexedPDFs: pdfs)
            selection.quoteInputs = try self.quoteInputs(for: selection, db: db)
            return selection
        }
    }

    /// Publishing a replacement can invalidate an open SQLite file on macOS.
    /// Restart a pure query once, only if the verified file actually changed.
    func readSnapshot<Value>(_ fetch: (Database) throws -> Value) throws -> Value {
        let source = try checkedDatabase()
        do {
            return try Self.read(from: source.url, fetch)
        } catch let error as DatabaseError where error.extendedResultCode == .SQLITE_IOERR_VNODE {
            try Task.checkCancellation()
            let replacement = try checkedDatabase()
            guard let before = source.stamp, let after = replacement.stamp,
                  before.device != after.device || before.inode != after.inode else { throw error }
            return try Self.read(from: replacement.url, fetch)
        }
    }

    /// Evidence and history transactions own their snapshot and must run only once.
    func read<Value>(_ body: (Database) throws -> Value) throws -> Value {
        try Self.read(from: checkedDatabase().url, body)
    }

    private static func read<Value>(from url: URL, _ body: (Database) throws -> Value) throws -> Value {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        return try queue.read(body)
    }

    private func checkedDatabase() throws -> (url: URL, stamp: VaultTransaction.FileStamp?) {
        let verified = try VaultWriteGate.verifiedRoot(root)
        guard verified == root else { throw VaultConventionError.protectedVaultPath }
        let url = verified.appendingPathComponent(Self.relativeDatabasePath)
        let stamp = try Self.requireSafeItem(at: url, allowRegularFile: true)
        // This index is published in rollback-journal mode with the connection closed.
        // A sidecar at the published path did not come from this write path.
        for suffix in ["-journal", "-wal", "-shm"] {
            _ = try Self.requireSafeItem(at: URL(fileURLWithPath: url.path + suffix), allowRegularFile: false)
        }
        return (url, stamp)
    }

    static func requireSafeItem(at url: URL, allowRegularFile: Bool) throws -> VaultTransaction.FileStamp? {
        var attributes = stat()
        var attempts = 0
        repeat {
            guard Darwin.lstat(url.path, &attributes) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            attempts += 1
            // Without a link the file has just been replaced. Look at its successor.
        } while attributes.st_nlink == 0 && attempts < 100
        guard allowRegularFile, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1 else {
            throw VaultIndexError.unsafeDatabase(url)
        }
        return VaultTransaction.FileStamp(attributes)
    }

    private static func createSchema(_ db: Database) throws {
        try PDFTextIndex.createSchema(db)
        try db.execute(sql: """
            CREATE TABLE spelling (key TEXT PRIMARY KEY, path TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE node (
                path TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, title TEXT NOT NULL,
                body TEXT NOT NULL, document_id TEXT, revision TEXT NOT NULL, reason TEXT, quote TEXT,
                captured_at REAL, is_text_capture INTEGER NOT NULL, captured_with TEXT, context_key TEXT,
                context_id TEXT, source_path TEXT, page INTEGER, requires_copy_record INTEGER NOT NULL
            );
            CREATE INDEX draft_identity ON node(document_id, path) WHERE requires_copy_record;
            CREATE INDEX note_identity ON node(document_id) WHERE document_id IS NOT NULL;
            CREATE INDEX capture_context ON node(context_key) WHERE context_key IS NOT NULL;
            CREATE INDEX capture_context_id ON node(context_id) WHERE context_id IS NOT NULL;
            CREATE TABLE issue (
                path TEXT NOT NULL, reason TEXT NOT NULL, destination TEXT, origin TEXT
            );
            CREATE INDEX issue_path ON issue(path, reason);
            CREATE TABLE web_reference (
                path TEXT NOT NULL REFERENCES node(path), digest BLOB NOT NULL, PRIMARY KEY (path, digest)
            ) WITHOUT ROWID;
            CREATE INDEX web_by_address ON web_reference (digest, path);
            CREATE TABLE note_property (
                path TEXT NOT NULL REFERENCES node(path), name_key TEXT NOT NULL, value_key TEXT NOT NULL,
                name TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (path, name_key, value_key)
            ) WITHOUT ROWID;
            CREATE INDEX property_lookup ON note_property (name_key, value_key, path);
            CREATE TABLE concept (
                path TEXT PRIMARY KEY REFERENCES node(path), identity TEXT NOT NULL, declaration BLOB NOT NULL
            ) WITHOUT ROWID;
            CREATE INDEX concept_by_identity ON concept (identity);
            CREATE TABLE concept_token (
                path TEXT NOT NULL REFERENCES concept(path) ON DELETE CASCADE, token TEXT NOT NULL,
                PRIMARY KEY (path, token)
            ) WITHOUT ROWID;
            CREATE INDEX concept_by_token ON concept_token (token);
            CREATE TABLE edge (
                origin_path TEXT NOT NULL REFERENCES node(path), target_path TEXT NOT NULL REFERENCES node(path),
                kind TEXT NOT NULL, origin TEXT NOT NULL, page INTEGER, fragment TEXT
            );
            CREATE INDEX edge_outgoing ON edge (origin_path, kind, target_path);
            CREATE INDEX edge_incoming ON edge (target_path, kind, origin_path);
            CREATE VIRTUAL TABLE search USING fts5(reason, title, source_names, captured_with_title, folder, quote, body, addresses);
            CREATE VIRTUAL TABLE search_vocabulary USING fts5vocab(search, 'col');
            CREATE TABLE paragraph (
                id INTEGER PRIMARY KEY, path TEXT NOT NULL REFERENCES node(path), ordinal INTEGER NOT NULL,
                start INTEGER NOT NULL, length INTEGER NOT NULL, linked TEXT, UNIQUE(path, ordinal)
            );
            CREATE VIRTUAL TABLE paragraph_fts USING fts5(words);
            CREATE TABLE citation_use (
                note TEXT NOT NULL REFERENCES node(path), source TEXT REFERENCES node(path),
                page INTEGER, origin TEXT NOT NULL, start INTEGER NOT NULL, length INTEGER NOT NULL,
                destination TEXT NOT NULL, lookup TEXT, is_page INTEGER NOT NULL, invalid_page INTEGER NOT NULL,
                block_start INTEGER NOT NULL, block_length INTEGER NOT NULL, body_start INTEGER NOT NULL,
                is_capture INTEGER NOT NULL, capture_start INTEGER, capture_length INTEGER,
                PRIMARY KEY(note, start)
            ) WITHOUT ROWID;
            CREATE INDEX citations_by_page ON citation_use(source, page);
            CREATE INDEX ambiguous_links ON citation_use(lookup) WHERE lookup IS NOT NULL;
            """)
    }

    private static func write(
        _ snapshot: VaultIndexSnapshot, to url: URL, incremental: Bool, removed: VaultPath?,
        cloned: Bool, stalePDFs: [VaultPath]
    ) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            if cloned { try PDFTextIndex.invalidate(stalePDFs, in: db) }
            if incremental {
                // Remove every affected origin first. The foreign key to the old node
                // remains enforced, so an overlooked inbound edge cannot be published.
                var replaced = snapshot.entries.map(\.node.path)
                if let removed { replaced.append(removed) }
                for path in replaced {
                    try Task.checkCancellation()
                    try db.execute(sql: "DELETE FROM citation_use WHERE note = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM paragraph_fts WHERE rowid IN (SELECT id FROM paragraph WHERE path = ?)",
                                   arguments: [path.value])
                    try db.execute(sql: "DELETE FROM paragraph WHERE path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM edge WHERE origin_path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM issue WHERE path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM web_reference WHERE path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM note_property WHERE path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM concept WHERE path = ?", arguments: [path.value])
                    try db.execute(sql: "DELETE FROM search WHERE rowid = (SELECT rowid FROM node WHERE path = ?)",
                                   arguments: [path.value])
                }
                if let removed {
                    try db.execute(sql: "DELETE FROM node WHERE path = ?", arguments: [removed.value])
                    try db.execute(sql: "DELETE FROM spelling WHERE key = ?",
                                   arguments: [removed.value.precomposedStringWithCanonicalMapping])
                }
            } else if cloned {
                // Only the content-addressed PDF tables survive this rebuild.
                for table in ["edge", "issue", "web_reference", "note_property", "concept", "citation_use",
                              "paragraph_fts", "paragraph", "search", "node", "spelling"] {
                    try db.execute(sql: "DELETE FROM \(table)")
                }
            } else {
                try createSchema(db)
            }
            // Only exceptions to NFC need storage. Invalid UTF-8 files have issues but no node.
            func recordSpelling(_ path: VaultPath) throws {
                let key = path.value.precomposedStringWithCanonicalMapping
                guard !key.utf8.elementsEqual(path.value.utf8) else { return }
                try db.execute(sql: "INSERT OR REPLACE INTO spelling (key, path) VALUES (?, ?)",
                               arguments: [key, path.value])
            }
            let upsertNode = try db.makeStatement(sql: """
                INSERT INTO node
                (path, kind, title, body, document_id, revision, reason, quote, captured_at, is_text_capture,
                    captured_with, context_key, context_id, source_path, page, requires_copy_record)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    title=excluded.title, body=excluded.body, document_id=excluded.document_id,
                    revision=excluded.revision, reason=excluded.reason, quote=excluded.quote,
                    captured_at=excluded.captured_at, is_text_capture=excluded.is_text_capture,
                    captured_with=excluded.captured_with, context_key=excluded.context_key,
                    context_id=excluded.context_id,
                    source_path=excluded.source_path, page=excluded.page,
                    requires_copy_record=excluded.requires_copy_record
                """)
            let insertProperty = try db.makeStatement(sql: """
                INSERT OR IGNORE INTO note_property (path, name_key, value_key, name, value) VALUES (?, ?, ?, ?, ?)
                """)
            let insertSearch = try db.makeStatement(sql: """
                INSERT INTO search (rowid, reason, title, source_names, captured_with_title, folder, quote, body, addresses)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let insertParagraph = try db.makeStatement(sql: """
                INSERT INTO paragraph (path, ordinal, start, length, linked) VALUES (?, ?, ?, ?, ?)
                """)
            let insertWords = try db.makeStatement(sql: "INSERT INTO paragraph_fts (rowid, words) VALUES (?, ?)")
            for entry in snapshot.entries {
                try Task.checkCancellation()
                let node = entry.node
                try recordSpelling(node.path)
                try upsertNode.execute(arguments: [
                    node.path.value, node.kind.rawValue, node.title, node.body, node.documentID?.uuidString, node.revision,
                    node.reason, node.quote, node.capturedAt?.timeIntervalSince1970, node.isTextCapture, node.capturedWith?.value,
                    entry.capturedWithID == nil ? node.capturedWith?.value.precomposedStringWithCanonicalMapping : nil,
                    entry.capturedWithID?.uuidString, node.source?.value, node.page,
                    entry.requiresCopyRecord,
                ])
                let rowID = try incremental
                    ? Int64.fetchOne(db, sql: "SELECT rowid FROM node WHERE path = ?", arguments: [node.path.value])
                    : db.lastInsertedRowID
                for (offset, paragraph) in entry.text.paragraphs.enumerated() {
                    try Task.checkCancellation()
                    try insertParagraph.execute(arguments: [
                        node.path.value, offset + 1, paragraph.range.location, paragraph.range.length,
                        paragraph.linked.map(Self.searchText)
                    ])
                    try insertWords.execute(arguments: [db.lastInsertedRowID, Self.searchText(paragraph.words)])
                }
                for property in entry.properties {
                    try insertProperty.execute(arguments: [
                        node.path.value, property.nameKey, property.valueKey ?? "", property.name, property.value ?? ""
                    ])
                }
                if let definition = entry.concept {
                    try db.execute(sql: "INSERT INTO concept (path, identity, declaration) VALUES (?, ?, ?)",
                                   arguments: [node.path.value, definition.key.indexKey, try JSONEncoder().encode(definition)])
                    for token in definition.lookupTokens {
                        try db.execute(sql: "INSERT INTO concept_token (path, token) VALUES (?, ?)",
                                       arguments: [node.path.value, token])
                    }
                }
                for key in entry.text.webAddressKeys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    try db.execute(sql: "INSERT INTO web_reference (path, digest) VALUES (?, ?)",
                                   arguments: [node.path.value, key])
                }
                try insertSearch.execute(arguments: [
                    rowID, node.reason.map(Self.searchText), Self.searchText("\(node.title) \(node.path.name)"),
                    Self.searchText(entry.sourceNames), Self.searchText(entry.capturedWithTitle),
                    node.path.parent.map { Self.searchText($0.value) }, node.quote.map(Self.searchText),
                    Self.searchText(entry.text.words), Self.searchText(entry.text.addresses),
                ])
            }
            if incremental {
                for entry in snapshot.entries {
                    try Task.checkCancellation()
                    let node = entry.node
                    try db.execute(sql: """
                        UPDATE search SET captured_with_title = ?
                        WHERE rowid IN (SELECT rowid FROM node WHERE context_key = ?)
                        """, arguments: [Self.searchText(VaultIndexSnapshot.contextTitle(node.path, title: node.title)),
                                         node.path.value.precomposedStringWithCanonicalMapping])
                }
            }
            try nameContexts(in: db)
            let insertCitation = try db.makeStatement(sql: """
                INSERT INTO citation_use(note, source, page, origin, start, length,
                    destination, lookup, is_page, invalid_page, block_start, block_length, body_start,
                    is_capture, capture_start, capture_length)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for citation in snapshot.citations {
                try Task.checkCancellation()
                try insertCitation.execute(arguments: [
                    citation.note.value, citation.target?.value, citation.page, citation.origin.rawValue,
                    citation.range.location, citation.range.length, citation.destination, citation.lookup,
                    citation.isPage, citation.invalidPage, citation.block.location, citation.block.length, citation.bodyStart,
                    citation.capture != nil, citation.capture?.location, citation.capture?.length
                ])
            }
            let insertIssue = try db.makeStatement(sql: """
                INSERT INTO issue (path, reason, destination, origin) VALUES (?, ?, ?, ?)
                """)
            for issue in snapshot.issues {
                try Task.checkCancellation()
                if issue.reason == .invalidUTF8 { try recordSpelling(issue.path) }
                try insertIssue.execute(arguments: [
                    issue.path.value, issue.reason.rawValue, issue.destination, issue.origin?.rawValue,
                ])
            }
            let insertEdge = try db.makeStatement(sql: """
                INSERT INTO edge (origin_path, target_path, kind, origin, page, fragment)
                VALUES (?, ?, ?, ?, ?, ?)
                """)
            for edge in snapshot.edges {
                try Task.checkCancellation()
                try insertEdge.execute(arguments: [
                    edge.from.value, edge.to.value, edge.kind.rawValue, edge.origin.rawValue, edge.page, edge.fragment,
                ])
            }
        }
        try queue.close()
    }

    static let questionWords: Set<String> = [
        "a", "an", "and", "are", "can", "could", "did", "do", "find", "for", "how", "i", "in", "is",
        "it", "me", "my", "of", "on", "passage", "please", "save", "saved", "show", "that", "the", "to",
        "was", "were", "what", "when", "where", "which", "with", "would",
    ]

    /// FTS5 can tokenize canonically equivalent strings differently, including
    /// accented Greek. Apply NFC to the search projection and query only. The
    /// indexed node, note revisions and web references retain the original bytes.
    private static func searchText(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
    }

    private static func matchTerms(for query: String, in db: Database) throws -> Set<String> {
        let tokens = try db.makeTokenizer(.unicode61()).tokenize(query: searchText(query)).map(\.token)
        let keywords = tokens.filter { !questionWords.contains($0) }
        return Set(keywords.isEmpty ? tokens : keywords)
    }

    /// A capture that knows the ID of the note open beside it is found by that note's
    /// present title too, wherever the note is now. If two notes share the ID, the one at the recorded path counts.
    private static func nameContexts(in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT capture.rowid AS id, capture.captured_with AS former, search.captured_with_title AS known,
                note.path AS path, note.title AS title
            FROM node AS capture JOIN search ON search.rowid = capture.rowid
                LEFT JOIN node AS note ON note.document_id = capture.context_id
            WHERE capture.context_id IS NOT NULL
            """)
        for (id, notes) in Dictionary(grouping: rows, by: { $0["id"] as Int64 }) {
            let capture = notes[0], former = try path(capture, "former")
            let note = notes.count == 1 ? capture : notes.first { ($0["path"] as String?) == former.value }
            let current = (note?["path"] as String?).flatMap(VaultPath.init).map { VaultIndexSnapshot.contextTitle($0, title: note?["title"]) }
            let words = searchText([current, VaultIndexSnapshot.contextTitle(former, title: nil)].compactMap(\.self).joined(separator: " "))
            guard words != capture["known"] as String? else { continue }
            try db.execute(sql: "UPDATE search SET captured_with_title = ? WHERE rowid = ?", arguments: [words, id])
        }
    }

    static func path(_ row: Row, _ column: String) throws -> VaultPath {
        let raw: String = try row.decode(forColumn: column)
        guard let path = VaultPath(raw) else { throw invalidRow }
        return path
    }

    static var invalidRow: DatabaseError {
        DatabaseError(message: "Invalid data in the FolioWeft index. Rebuild the index from the vault.")
    }
}

extension IndexedNode: FetchableRecord {
    public init(row: Row) throws {
        let rawKind: String = try row.decode(forColumn: "kind")
        guard let kind = Kind(rawValue: rawKind) else { throw VaultIndex.invalidRow }
        let documentID: String? = try row.decode(forColumn: "document_id")
        let capturedAt: Double? = try row.decode(forColumn: "captured_at")
        let capturedWith: String? = try row.decode(forColumn: "captured_with")
        let source: String? = try row.decode(forColumn: "source_path")
        self.init(
            path: try VaultIndex.path(row, "path"), kind: kind, title: try row.decode(forColumn: "title"),
            body: try row.decode(forColumn: "body"), documentID: documentID.flatMap(UUID.init(uuidString:)),
            revision: try row.decode(forColumn: "revision"), reason: try row.decode(forColumn: "reason"), quote: try row.decode(forColumn: "quote"),
            capturedAt: capturedAt.map(Date.init(timeIntervalSince1970:)),
            isTextCapture: try row.decode(forColumn: "is_text_capture"),
            capturedWith: capturedWith.flatMap(VaultPath.init), source: source.flatMap(VaultPath.init),
            page: try row.decode(forColumn: "page")
        )
    }
}

extension IndexedEdge: FetchableRecord {
    public init(row: Row) throws {
        try self.init(row: row, kindColumn: "kind", pageColumn: "page")
    }

    fileprivate init(row: Row, kindColumn: String, pageColumn: String) throws {
        let rawKind: String = try row.decode(forColumn: kindColumn)
        let rawOrigin: String = try row.decode(forColumn: "origin")
        guard let kind = Kind(rawValue: rawKind), let origin = Origin(rawValue: rawOrigin) else {
            throw VaultIndex.invalidRow
        }
        self.init(from: try VaultIndex.path(row, "origin_path"), to: try VaultIndex.path(row, "target_path"),
                  kind: kind, origin: origin, page: try row.decode(forColumn: pageColumn),
                  fragment: try row.decode(forColumn: "fragment"))
    }
}
