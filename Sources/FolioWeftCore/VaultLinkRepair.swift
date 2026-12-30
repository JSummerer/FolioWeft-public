import Foundation

/// Plans destination-only edits against the current bytes of vault notes.
public enum VaultLinkRepair {
    public struct Rewrite: Equatable, Sendable {
        public let oldPath: VaultPath
        public let newPath: VaultPath
        public let originalBytes: Data
        public let bytes: Data
    }

    /// The caller checks file occupancy and commits the plan. A PDF rename uses the same repair.
    public static func rewrites(
        in notes: [VaultPath: Data], relocating oldPath: VaultPath, to newPath: VaultPath,
        targetAliases: Set<VaultPath> = [], sources: Set<VaultPath> = []
    ) throws -> [Rewrite] {
        guard !oldPath.isMetadata, !newPath.isMetadata else { throw VaultConventionError.protectedVaultPath }
        guard oldPath != newPath else { return [] }
        guard notes[newPath] == nil else { throw VaultConventionError.occupiedDestination(newPath) }
        let documents = try notes.keys.sorted().map { try NoteDocument(path: $0, bytes: notes[$0]!) }
        let aliases = Dictionary(uniqueKeysWithValues: targetAliases.map { ($0, newPath) })
        return try rewrites(in: documents, bytes: notes, paths: Set(notes.keys).union(sources),
                            moves: [oldPath: newPath], aliases: aliases)
    }

    /// Reconstruct the namespaces on both sides of *all* the moves. Finder
    /// may have already installed several PDFs, including duplicate names.
    static func rewrites(
        in documents: [NoteDocument], bytes: [VaultPath: Data], paths: Set<VaultPath>,
        moves: [VaultPath: VaultPath], aliases: [VaultPath: VaultPath]
    ) throws -> [Rewrite] {
        let prior = NoteRelationshipResolver(notePaths: paths.subtracting(moves.values).union(moves.keys))
        let after = NoteRelationshipResolver(notePaths: paths.subtracting(moves.keys).union(moves.values))
        let markdownTargets = moves.merging(aliases) { path, _ in path }
        var risks = [ReferenceRisk]()
        let editsByNote = try documents.compactMap { note -> Rewrite? in
            let path = note.path
            let relocatedNote = moves[path] ?? path
            risks += note.referencesAtRisk(afterMovingTo: relocatedNote, prior: prior, after: after,
                                           moves: moves, markdownTargets: markdownTargets)
            var edits = markdownEdits(in: note, to: relocatedNote, targets: markdownTargets)
            edits += try wikiEdits(note.wikilinks, from: path, to: relocatedNote, using: (prior, after),
                                   relocatingTarget: { moves[$0] ?? $0 })
            edits += try note.reasoningSpans.compactMap { span in
                guard let target = prior.reasoningTarget(span.destination), let destination = moves[target] else { return nil }
                return (span.range, try span.replacingDestination(with: destination))
            }
            guard !edits.isEmpty || path != relocatedNote else { return nil }
            return Rewrite(oldPath: path, newPath: relocatedNote, originalBytes: bytes[path]!,
                           bytes: applying(edits, to: note.markdown))
        }
        guard risks.isEmpty else { throw VaultMovesError.atRiskReferences(risks) }
        return editsByNote
    }

    /// A draft copy keeps authored references to live vault notes and their original reasoning.
    static func copyBytes(
        _ bytes: Data, from original: VaultPath, to copy: VaultPath, notePaths: Set<VaultPath>
    ) throws -> Data {
        guard !original.isMetadata, !copy.isMetadata else { throw VaultConventionError.protectedVaultPath }
        let note = try NoteDocument(path: original, bytes: bytes)
        var edits = markdownEdits(in: note, to: copy, targets: [original: copy])
        if original.parent != copy.parent {
            let relative = note.wikilinks.filter { NoteRelationshipResolver.isRelativeWikiDestination($0.destination) }
            if !relative.isEmpty {
                let resolver = NoteRelationshipResolver(notePaths: notePaths)
                edits += try wikiEdits(relative, from: original, to: copy, using: (resolver, resolver),
                                      relocatingTarget: { $0 })
            }
        }
        return applying(edits, to: note.markdown)
    }

    private typealias Edit = (range: Range<String.Index>, value: String)

    private static func markdownEdits(
        in note: NoteDocument, to relocatedNote: VaultPath, targets: [VaultPath: VaultPath]
    ) -> [Edit] {
        note.links.compactMap { link in
            let target = targets[link.target] ?? link.target
            guard VaultPath.resolveLink(link.destination, from: relocatedNote)?.path != target else { return nil }
            return (link.destinationRange, target.relativeLink(from: relocatedNote, fragment: link.fragment))
        }
    }

    private static func wikiEdits(
        _ links: [WikiLinkSpan], from priorSource: VaultPath, to source: VaultPath,
        using resolvers: (old: NoteRelationshipResolver, new: NoteRelationshipResolver),
        relocatingTarget: (VaultPath) -> VaultPath
    ) throws -> [Edit] {
        try links.compactMap { link in
            guard let prior = resolvers.old.wikiTarget(link.destination, from: priorSource)?.target else { return nil }
            let target = relocatingTarget(prior)
            guard resolvers.new.wikiTarget(link.destination, from: source)?.target != target else { return nil }
            let destination = try wikiDestination(for: target, from: source, replacing: link.destination, using: resolvers.new)
            return (link.destinationRange, destination)
        }
    }

    private static func wikiDestination(
        for target: VaultPath, from source: VaultPath, replacing prior: String, using resolver: NoteRelationshipResolver
    ) throws -> String {
        let full: String
        if target.parent == nil || NoteRelationshipResolver.isRelativeWikiDestination(prior) {
            let relative = target.relativeLink(from: source).removingPercentEncoding!
            full = relative.hasPrefix("../") ? relative : "./" + relative
        } else {
            full = target.value
        }
        let options: [String]
        if NoteRelationshipResolver.isPDF(target.value) {
            options = prior.contains("/") ? [full, target.name] : [target.name, full]
        } else {
            // A plain name stays a plain name while it is unique.
            let named = NoteRelationshipResolver.hasMarkdownExtension(prior)
                ? [target.name] : [String(target.name.dropLast(3)), target.name]
            let located = NoteRelationshipResolver.hasMarkdownExtension(prior) ? [full] : [String(full.dropLast(3)), full]
            options = prior.contains("/") ? located + named : named + located
        }
        guard let safe = options.first(where: {
            WikiLinkSpan.canRepresent($0) && resolver.wikiTarget($0, from: source)?.target == target
        }) else { throw VaultMovesError.unrepresentableWikiTarget(target) }
        return safe
    }

    private static func applying(_ edits: [Edit], to markdown: String) -> Data {
        var updated = ""
        var previous = markdown.startIndex
        for (range, value) in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            updated += markdown[previous..<range.lowerBound]
            updated += value
            previous = range.upperBound
        }
        updated += markdown[previous...]
        return Data(updated.utf8)
    }
}

public struct VaultMove: Codable, Equatable, Sendable {
    public let noteID: UUID
    public let from: VaultPath
    public let to: VaultPath

    public init(noteID: UUID, from: VaultPath, to: VaultPath) {
        self.noteID = noteID
        self.from = from
        self.to = to
    }

    /// The note stayed in its folder.
    public var isRename: Bool { from.parent == to.parent }

    /// The write caller supplies the path of the current file with this note ID.
    public func undo(currentPath: VaultPath?, occupiedPaths: Set<VaultPath>) throws -> VaultMove {
        guard currentPath == to else { throw VaultConventionError.noteMovedAgain }
        guard !occupiedPaths.contains(from) else { throw VaultConventionError.occupiedDestination(from) }
        return VaultMove(noteID: noteID, from: to, to: from)
    }
}
