import Foundation
import GRDB

/// What the owner asked to explore. A temporary focus and a chosen link
/// are inputs to this read, never assertions about the note's purpose.
package enum DiscoveryRequest: Sendable, Equatable {
    case words(String?)
    case meaning(String?, folder: VaultPath?)
    case links(RelatedNote)

    package var via: RelatedNote? { if case .links(let match) = self { match } else { nil } }
}

/// Kept only until the preview and optional local receipt have been prepared.
/// Only the bounded evidence can be serialized or handed to the workspace.
struct DiscoveryBatch {
    let evidence: DiscoveryEvidence
    let pool: [RelatedNote]
    let hasSearchableWords: Bool?
}

/// A read-only answer about saved notes. Excerpts use projected prose.
/// Locations refer to the saved Markdown at this revision only.
public struct DiscoveryEvidence: Encodable, Equatable, Sendable {
    public enum Method: String, Codable, CaseIterable, Sendable {
        case wordsAndAddresses, focusedWords, semantic, linkedNotes, alternativeWords, combinedWords
    }

    public let version = 1
    public let anchor: VaultPath
    public let revision: String
    public let method: Method
    public let terms: [String]
    public let inputTruncated: Bool
    public let matches: [RelatedNote]
    /// Omissions from the retrieved pool. More eligible results can exist beyond it.
    public let omittedMatches: Int
    public let hasMoreCandidates: Bool
    public let semantic: SemanticScope?
    package let comparison: SearchTrace?

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func pack(
        _ anchor: IndexedNode, method: Method, terms: [String] = [], truncated: Bool = false, hasSearchableWords: Bool? = nil,
        pool: [RelatedNote], more: Bool = false, semantic: SemanticScope? = nil,
        comparison: SearchTrace? = nil, limit: Int, maxBytes: Int
    ) throws -> DiscoveryBatch {
        func answer(_ count: Int) -> Self {
            Self(anchor: anchor.path, revision: anchor.revision, method: method, terms: terms,
                 inputTruncated: truncated, matches: Array(pool.prefix(count)), omittedMatches: pool.count - count,
                 hasMoreCandidates: more, semantic: semantic, comparison: comparison)
        }
        let count = min(limit, pool.count)
        let result = answer(count)
        if try maxBytes == .max || result.json().count <= maxBytes {
            return DiscoveryBatch(evidence: result, pool: pool, hasSearchableWords: hasSearchableWords)
        }
        let preview = try answer(longestFittingPrefix(upTo: count, overflow: EvidenceError.insufficientBudget) {
            try answer($0).json().count <= maxBytes
        })
        return DiscoveryBatch(evidence: preview, pool: pool, hasSearchableWords: hasSearchableWords)
    }
}

/// A match carries no argument label, confidence or permission to write.
public struct RelatedNote: Encodable, Equatable, Sendable {
    public enum Basis: String, Codable, Sendable {
        case sameWebAddress, matchingWords, linkedNote, similarMeaning
    }

    public struct Witness: Encodable, Equatable, Sendable {
        public let path: VaultPath
        public let revision: String
        /// An actual recorded edge between the intermediate and result, never an inferred edge to the anchor.
        public let edge: IndexedEdge
    }

    public let basis: Basis
    public let anchor: VaultPath
    public let anchorRevision: String
    public let path: VaultPath
    public let revision: String
    public let title: String
    public let excerpt: String
    public let source: VaultPath?
    public let page: Int?
    public let witness: Witness?
    public private(set) var location: PassageLocation?
    package private(set) var contribution: SearchContribution?

    func located(using db: Database, range: NSRange, ordinal: Int) throws -> Self {
        var cursor = try VaultIndex.CitationCursor(path: path, db: db)
        var result = self
        result.location = cursor.location(range: range, paragraph: ordinal)
        return result
    }

    func attributed(_ contribution: SearchContribution) -> Self {
        var result = self
        result.contribution = contribution
        return result
    }
}
