import Foundation
import GRDB
import NaturalLanguage

/// An optional, in-process comparison. The app never downloads a model or
/// substitutes a remote provider. Different languages have different vector spaces.
public struct SemanticScope: Encodable, Equatable, Sendable {
    public let folder: VaultPath?
    public let query: String
    public let encoder: String
    public let passages: Int
}

enum SemanticError: LocalizedError {
    case unavailable, empty, tooLarge

    var errorDescription: String? {
        switch self {
        case .unavailable: "No usable on-device sentence model for this text. Try a more specific phrase or search by words."
        case .empty: "Enter a phrase to compare by meaning."
        case .tooLarge: "Too much text for an on-demand comparison. Choose a smaller folder or search by words."
        }
    }
}

private struct SemanticInput: Equatable {
    struct Document: Equatable {
        let note: RelatedNote
        let passages: [String]
    }

    let anchor: IndexedNode
    let query: String
    let truncated: Bool
    let documents: [Document]

    // Small contiguous windows keep a late subject from being averaged out.
    // These are temporary units of comparison. The file stays whole.
    static func nextPassage(_ text: inout Substring) -> String {
        var prefix = text.prefix(320)
        if prefix.endIndex != text.endIndex, let cut = prefix.lastIndex(where: \.isWhitespace), cut > text.startIndex {
            prefix = prefix[..<cut]
        }
        text = text[prefix.endIndex...].drop(while: \.isWhitespace)
        return String(prefix)
    }
}

extension VaultIndex {
    /// Compare a phrase (or the start of the saved note) against eligible passages.
    /// No lock is held during vector work. Reject any changed input before returning.
    public func semanticEvidence(
        to path: VaultPath, focus: String? = nil, folder: VaultPath? = nil, limit: Int, maxBytes: Int
    ) throws -> DiscoveryEvidence {
        try semanticBatch(to: path, focus: focus, folder: folder, limit: limit, maxBytes: maxBytes).evidence
    }

    func semanticBatch(
        to path: VaultPath, focus: String?, folder: VaultPath?, limit: Int, maxBytes: Int
    ) throws -> DiscoveryBatch {
        guard limit >= 0 else { throw EvidenceError.invalidLimit }
        let input = try semanticInput(path, focus: focus, folder: folder)
        guard let language = NLLanguageRecognizer.dominantLanguage(for: input.query),
              let model = NLEmbedding.sentenceEmbedding(for: language) else { throw SemanticError.unavailable }
        guard let query = model.vector(for: input.query).flatMap(PassageVectors.unit) else { throw SemanticError.unavailable }
        let encoder = "NLEmbedding/\(language.rawValue)/\(model.revision)"
        let vectors = try passageVectors.vectors(for: Set(input.documents.flatMap(\.passages)), encoder: encoder) {
            guard let own = NLEmbedding.sentenceEmbedding(for: language), own.revision == model.revision
            else { throw SemanticError.unavailable }
            return { own.vector(for: $0) }
        }
        var compared = 0
        var ranked = [(note: RelatedNote, score: Double)]()
        for document in input.documents {
            var best = -Double.infinity
            var excerpt = ""
            for passage in document.passages {
                guard let vector = vectors[passage], vector.count == query.count else { continue }
                compared += 1
                let cosine = zip(query, vector).reduce(0.0) { $0 + $1.0 * $1.1 }
                if cosine > best { best = cosine; excerpt = passage }
            }
            guard best.isFinite else { continue }
            let note = document.note
            let hit = RelatedNote(basis: .similarMeaning, anchor: note.anchor, anchorRevision: note.anchorRevision,
                                  path: note.path, revision: note.revision, title: note.title, excerpt: excerpt,
                                  source: note.source, page: note.page, witness: nil)
            ranked.append((hit, best))
        }
        guard compared > 0 || input.documents.isEmpty else { throw SemanticError.unavailable }
        guard try semanticInput(path, focus: focus, folder: folder) == input else { throw EvidenceError.stale }
        let scope = SemanticScope(folder: folder, query: input.query, encoder: encoder, passages: compared)
        return try DiscoveryEvidence.pack(
            input.anchor, method: .semantic, truncated: input.truncated,
            pool: ranked.sorted { $0.score > $1.score }.map(\.note), semantic: scope, limit: limit, maxBytes: maxBytes
        )
    }

    private func semanticInput(_ path: VaultPath, focus: String?, folder: VaultPath?) throws -> SemanticInput {
        try withEvidence(around: path) { db, node, check, _ in
            guard node.kind == .note, try check(node.path, node.revision) else { throw EvidenceError.unavailable }
            let source = try focus ?? String.fetchOne(db, sql: """
                SELECT body FROM search WHERE rowid = (SELECT rowid FROM node WHERE path = ?)
                """, arguments: [node.path.value]) ?? ""
            var text = source[...].drop(while: \.isWhitespace)
            guard !text.isEmpty else { throw SemanticError.empty }
            let query = SemanticInput.nextPassage(&text)
            let prefix = folder.map { $0.value + "/" } ?? ""
            let rows = try Row.fetchCursor(db, sql: """
                SELECT \(DiscoverySearch.fields), search.body AS words
                FROM node JOIN search ON search.rowid = node.rowid
                WHERE \(DiscoverySearch.eligible) AND substr(node.path, 1, length(:prefix)) = :prefix
                ORDER BY node.path
                """, arguments: ["anchor": node.path.value, "prefix": prefix])
            var documents: [SemanticInput.Document] = []
            // On-demand work budget, never an alphabetical prefix presented as a full scan.
            var remaining = 2_048
            while let row = try rows.next() {
                try Task.checkCancellation()
                let note = try DiscoverySearch.match(row, anchor: node, basis: .similarMeaning)
                let body: String = try row.decode(forColumn: "words")
                var rest = body[...].drop(while: \.isWhitespace)
                guard !rest.isEmpty, try check(note.path, note.revision) else { continue }
                var passages = [String]()
                while !rest.isEmpty {
                    guard remaining > 0 else { throw SemanticError.tooLarge }
                    passages.append(SemanticInput.nextPassage(&rest))
                    remaining -= 1
                }
                documents.append(.init(note: note, passages: passages))
            }
            return SemanticInput(anchor: node, query: query, truncated: !text.isEmpty, documents: documents)
        }
    }
}
