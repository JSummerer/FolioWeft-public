import Foundation
import GRDB
import os

/// Problems with the supported file and link formats. Never create a graph node for a guess.
public struct IndexIssue: Equatable, Sendable {
    public enum Reason: String, Sendable {
        case invalidUTF8, missing, ambiguous, unreadableTarget, unsupported
        case malformedReasoning, malformedConcept
    }

    public let path: VaultPath
    public let reason: Reason
    public let destination: String?
    public let origin: IndexedEdge.Origin?
}

extension VaultIndex {
    public func issues(in note: VaultPath? = nil) throws -> [IndexIssue] {
        try readSnapshot { db in
            try issueRows(in: db, path: note.map { try Self.indexedPath($0, in: db) })
        }
    }

    func issueRows(in db: Database, path: VaultPath?) throws -> [IndexIssue] {
        let filter = path == nil ? "" : "WHERE path = ?"
        let arguments: StatementArguments = path.map { [$0.value] } ?? []
        return try Row.fetchAll(db, sql: """
            SELECT * FROM issue \(filter) ORDER BY path, reason, destination, origin
            """, arguments: arguments).map { row in
                let reason: String = try row.decode(forColumn: "reason")
                let origin: String? = try row.decode(forColumn: "origin")
                guard let reason = IndexIssue.Reason(rawValue: reason) else { throw Self.invalidRow }
                return try IndexIssue(path: Self.path(row, "path"), reason: reason,
                                      destination: row.decode(forColumn: "destination"),
                                      origin: origin.flatMap(IndexedEdge.Origin.init(rawValue:)))
            }
    }

    public func skippedNotes() throws -> [VaultPath] {
        try readSnapshot { db in
            try Row.fetchAll(db, sql: "SELECT path FROM issue WHERE reason = 'invalidUTF8' ORDER BY path")
                .map { try Self.path($0, "path") }
        }
    }
}

/// The same projection builds a fresh database and replaces edited notes in a private copy.
/// Keep undecodable paths in the resolver's namespace to avoid silently rebinding a bare name.
struct VaultIndexSnapshot {
    struct Entry {
        let node: IndexedNode
        let concept: ConceptDefinition?
        let properties: [LibraryProperty]
        let requiresCopyRecord: Bool
        let text: NoteDocument.SearchText
        let sourceNames: String
        let capturedWithTitle: String
        var capturedWithID: UUID?
    }

    var entries: [Entry] = []
    var edges: [IndexedEdge] = []
    var citations: [LinkOccurrence] = []
    var issues: [IndexIssue] = []
    /// Small per-note invalidation hints. Only actual resolution creates edges.
    /// Keep guesses out of the graph and never retain the document's body here.
    struct NoteState {
        let title: String
        let id: UUID?
        var names: Set<String> = []
    }

    private(set) var notesByPath: [VaultPath: NoteState]
    let resolver: NoteRelationshipResolver?

    private struct ParsedNote: Sendable {
        let document: NoteDocument
        let revision: String
        let title: String
        let text: NoteDocument.SearchText
        let concept: ConceptDefinition?
        let properties: [LibraryProperty]

        init(path: VaultPath, read: (VaultPath) throws -> Data?) throws {
            guard let bytes = try read(path) else { throw VaultTransactionError.conflict(path) }
            document = try NoteDocument(path: path, bytes: bytes)
            revision = SourceObservation.digest(of: bytes)
            title = VaultIndexSnapshot.title(of: document)
            text = document.searchText
            concept = ConceptDefinition.parse(document.frontMatter)
            properties = LibraryProperty.indexed(in: document)
        }
    }

    /// Keep all reads inside the vault transaction. Only the independent
    /// per-file work overlaps. Consume failures and notes in inventory order.
    private static func parse(_ paths: ArraySlice<VaultPath>, read: @Sendable (VaultPath) throws -> Data?)
        -> [Result<ParsedNote, Error>] {
        @Sendable func one(_ path: VaultPath) -> Result<ParsedNote, Error> {
            Result { try ParsedNote(path: path, read: read) }
        }
        guard paths.count >= 16 else { return paths.map(one) }
        let workers = 4
        let parts = OSAllocatedUnfairLock(initialState: [[Result<ParsedNote, Error>]](repeating: [], count: workers))
        DispatchQueue.concurrentPerform(iterations: workers) { i in
            let start = paths.startIndex + paths.count * i / workers
            let end = paths.startIndex + paths.count * (i + 1) / workers
            let part = paths[start..<end].map(one)
            parts.withLock { $0[i] = part }
        }
        return parts.withLock { $0.flatMap { $0 } }
    }

    init(inventory: VaultTransaction.Inventory, read: @Sendable (VaultPath) throws -> Data?,
         resolve: (VaultPath) throws -> VaultPath?, replacing prior: [VaultPath: NoteState] = [:],
         editedPaths: Set<VaultPath>? = nil, resolver existingResolver: NoteRelationshipResolver? = nil,
         observer: VaultIndex.RebuildObserver? = nil) throws {
        notesByPath = prior
        let paths = editedPaths?.sorted() ?? inventory.notes
        var notes: [ParsedNote] = []
        notes.reserveCapacity(paths.count)
        // Bound the work between cancellation checks, even on a full rebuild.
        let batchSize = 64
        // Only report completed batches, at most once per percentage point.
        var nextReport = 0
        for start in stride(from: 0, to: paths.count, by: batchSize) {
            try Task.checkCancellation()
            if let observer, start >= nextReport {
                observer(.readingNotes(completed: start, total: paths.count))
                nextReport = start + (paths.count + 99) / 100
            }
            let batch = paths[start..<min(start + batchSize, paths.count)]
            let results = Self.parse(batch, read: read)
            try Task.checkCancellation()
            for result in results {
                do {
                    let parsed = try result.get()
                    notesByPath[parsed.document.path] = NoteState(title: parsed.title, id: parsed.document.metadata.id)
                    notes.append(parsed)
                } catch VaultConventionError.invalidUTF8(let path) where editedPaths == nil {
                    issues.append(IndexIssue(path: path, reason: .invalidUTF8, destination: nil, origin: nil))
                }
            }
        }

        observer?(.resolvingLinks)
        // A text-only edit leaves the name tables intact. Even one added,
        // removed or respelled filename invalidates the resolver for the batch.
        let needsResolver = notes.contains { !$0.document.wikilinks.isEmpty || !$0.document.reasoningSpans.isEmpty }
        resolver = existingResolver ?? (needsResolver
            ? NoteRelationshipResolver(notePaths: Set(inventory.notes).union(inventory.sources)) : nil)
        // Only resolve the links in this batch. Use the actual directory spelling
        // even when an equivalent Unicode spelling was used in the destination.
        var targets = [VaultPath: VaultPath]()
        func exactTarget(_ path: VaultPath) -> VaultPath? {
            if let i = notesByPath.index(forKey: path) { return notesByPath[i].key }
            if let i = inventory.sourceStamps.index(forKey: path) { return inventory.sourceStamps[i].key }
            return nil
        }
        try Task.checkCancellation()
        for path in Set(notes.lazy.flatMap { $0.document.links.lazy.map(\.target) }) {
            try Task.checkCancellation()
            if let target = exactTarget(path) { targets[path] = target }
            else if let resolved = try? resolve(path) { targets[path] = exactTarget(resolved) }
        }
        for parsed in notes {
            try Task.checkCancellation()
            let note = parsed.document
            issues += note.managedFieldIssues(concept: parsed.concept)
            let citation = note.primaryCitation { targets[$0] != nil }
            let capturedWith = note.metadata.capturedWith
            let node = IndexedNode(
                path: note.path, kind: .note, title: parsed.title,
                body: String(note.body), documentID: note.metadata.id, revision: parsed.revision,
                reason: note.reason, quote: note.quote, capturedAt: note.metadata.capturedAt,
                isTextCapture: note.metadata.isTextCapture,
                capturedWith: capturedWith, source: citation.flatMap { targets[$0.target] }, page: citation?.pdfPage
            )
            var sources = Set<VaultPath>()
            var seen = Set<IndexedEdge>()
            var names = Set<String>()
            let blocks = parsed.text.blocks
            let capture = note.captureScope(for: citation)
            let bodyStart = note.body.startIndex.utf16Offset(in: note.markdown)
            var remaining = blocks[...]
            // Both parsers deliver occurrences in document order. Walk the
            // block boundaries once for each, without copying any note text.
            func record(_ markup: Range<String.Index>, destination: String, target: VaultPath?,
                        origin: IndexedEdge.Origin, pdf: Bool, fragment: String?, page: Int?, lookup: String? = nil) {
                let range = NSRange(markup, in: note.markdown)
                while let first = remaining.first, NSMaxRange(first) <= range.location { remaining.removeFirst() }
                let block = remaining.first.flatMap { NSIntersectionRange($0, range) == range ? $0 : nil } ?? range
                var saved: NSRange?
                if origin == .markdown, let citation, let capture, markup.lowerBound >= citation.markupRange.lowerBound,
                   NSMaxRange(range) <= NSMaxRange(capture) { saved = capture }
                citations.append(LinkOccurrence(
                    note: note.path, target: target, origin: origin, destination: destination, page: page,
                    isPage: pdf && fragment?.hasPrefix("page=") == true,
                    invalidPage: pdf && fragment?.isEmpty == false && page == nil,
                    lookup: lookup, range: range, block: block, bodyStart: bodyStart, capture: saved
                ))
            }
            if let capturedWith { names.insert(Self.nameKey(capturedWith.name)) }
            for link in note.links {
                let pdf = NoteRelationshipResolver.isPDF(link.target.name)
                let markdown = NoteRelationshipResolver.hasMarkdownExtension(link.target.name)
                if markdown {
                    names.insert(Self.nameKey((targets[link.target] ?? link.target).name))
                }
                if pdf || markdown {
                    record(link.markupRange, destination: link.destination, target: targets[link.target],
                           origin: .markdown, pdf: pdf, fragment: link.fragment, page: link.editorPage)
                }
                guard let target = targets[link.target] else {
                    if ["md", "pdf"].contains((link.target.name as NSString).pathExtension.lowercased()) {
                        issues.append(.init(path: note.path, reason: inventory.noteStamps[link.target] != nil ? .unreadableTarget : .missing,
                                            destination: link.destination, origin: .markdown))
                    }
                    continue
                }
                if target.name.lowercased().hasSuffix(".pdf") { sources.insert(target) }
                let edge = IndexedEdge(from: note.path, to: target, kind: link.pdfPage == nil ? .ordinary : .citation,
                                       origin: .markdown, page: link.pdfPage, fragment: link.fragment)
                if seen.insert(edge).inserted { edges.append(edge) }
            }
            remaining = blocks[...]
            for reference in resolver?.references(in: note) ?? [] {
                if let name = reference.lookupName(from: note.path) {
                    names.insert(Self.nameKey(name))
                }
                if let markup = reference.markupRange {
                    let pdf = NoteRelationshipResolver.isPDF(reference.destination)
                    let page = pdf ? reference.page ?? NoteLink.selectionPage(in: reference.fragment) : nil
                    let address = note.markdown[markup].dropFirst(2).dropLast(2).prefix(while: { $0 != "|" })
                    record(markup, destination: String(address), target: reference.target.flatMap(exactTarget),
                           origin: reference.origin, pdf: pdf, fragment: reference.fragment, page: page,
                           lookup: reference.ambiguousLookup(from: note.path))
                }
                guard let target = reference.target, notesByPath[target] != nil || inventory.sourceStamps[target] != nil else {
                    let unreadable = reference.target.map { inventory.noteStamps[$0] != nil } ?? false
                    let reason: IndexIssue.Reason
                    if reference.ambiguous { reason = .ambiguous }
                    else if unreadable { reason = .unreadableTarget }
                    else if reference.destination.hasPrefix("/") { reason = .unsupported }
                    else { reason = .missing }
                    issues.append(.init(path: note.path, reason: reason,
                                        destination: reference.destination, origin: reference.origin))
                    continue
                }
                if inventory.sourceStamps[target] != nil { sources.insert(target) }
                let edge = IndexedEdge(from: note.path, to: target, kind: reference.kind, origin: reference.origin,
                                       page: reference.page, fragment: reference.fragment)
                if seen.insert(edge).inserted { edges.append(edge) }
            }
            names.formUnion(note.moveReferenceNames)
            notesByPath[note.path]?.names = names
            entries.append(Entry(node: node, concept: parsed.concept, properties: parsed.properties,
                                 requiresCopyRecord: note.metadata.requiresCopyRecord, text: parsed.text,
                                 sourceNames: sources.sorted().map(Self.fileTitle).joined(separator: " "),
                                 capturedWithTitle: capturedWith.map {
                                     Self.contextTitle($0, title: note.metadata.capturedWithID == nil ? notesByPath[$0]?.title : nil)
                                 } ?? "", capturedWithID: note.metadata.capturedWithID))
        }
        if editedPaths == nil {
            for path in inventory.sources {
                let node = IndexedNode(path: path, kind: .source, title: Self.fileTitle(path), body: "", documentID: nil,
                                       revision: "", reason: nil, quote: nil, capturedAt: nil, isTextCapture: false, capturedWith: nil,
                                       source: nil, page: nil)
                entries.append(Entry(node: node, concept: nil, properties: [], requiresCopyRecord: false, text: .init(words: ""),
                                     sourceNames: "", capturedWithTitle: ""))
            }
        }
    }

    static func nameKey(_ name: String) -> String {
        // An extensionless wikilink and a qualified Markdown target can name the same file.
        let leaf = NoteRelationshipResolver.hasMarkdownExtension(name) ? String(name.dropLast(3)) : name
        return leaf.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func contextTitle(_ path: VaultPath, title: String?) -> String {
        "\(title ?? "") \(fileTitle(path))"
    }

    private static func fileTitle(_ path: VaultPath) -> String {
        (path.name as NSString).deletingPathExtension
    }

    private static func title(of note: NoteDocument) -> String {
        // The first nonblank line must itself start with "# ". Don't
        // accidentally promote an indented heading or scan the whole body.
        let body = note.body
        guard let start = body.firstIndex(where: { !$0.isWhitespace }),
              start == body.startIndex || body[body.index(before: start)].isNewline,
              body[start...].hasPrefix("# ") else { return fileTitle(note.path) }
        let heading = body[start...].dropFirst(2).prefix(while: { !$0.isNewline })
            .trimmingCharacters(in: .whitespaces)
        return heading.isEmpty ? fileTitle(note.path) : heading
    }
}
