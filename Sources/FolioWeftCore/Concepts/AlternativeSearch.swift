import Foundation

/// A temporary wording works even when the vault has no concept notes.
package enum AlternativeInput: Equatable, Sendable, Encodable {
    case wording(String)
    case concept(ConceptCue)

    package var phrase: String {
        switch self {
        case .wording(let text): text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .concept(let cue): cue.proposed.text
        }
    }

    package var source: ConceptSource? {
        if case .concept(let cue) = self { cue.source } else { nil }
    }
}

package enum AlternativeMode: String, Sendable, CaseIterable {
    case replacement, combined
}

package struct SearchTrace: Equatable, Sendable, Encodable {
    package let input: AlternativeInput
    package let ordering: String
    package let otherHasSearchableWords: Bool
    package let otherTruncated: Bool
    package let otherLimited: Bool
}

package struct SearchContribution: Equatable, Sendable, Encodable {
    /// One-based ranks in the retrieved pools. Absence is inconclusive past a cutoff.
    package let original: Int?
    package let other: Int?
    package let source: ConceptSource?
}

/// An experimental policy can reorder the same eligible union. It receives
/// no note, identifier, relevance judgement, or index handle. The shipping
/// history entry point uses only the named default for combinedWords.
struct RankFusion: Sendable {
    let name: String
    let score: @Sendable (_ original: Int?, _ other: Int?) -> Double

    static let reciprocal = Self(name: "reciprocal-sum-v1") { original, other in
        (original.map { 1 / Double($0) } ?? 0) + (other.map { 1 / Double($0) } ?? 0)
    }

    func ordered(_ notes: [RelatedNote]) -> [RelatedNote] {
        // Input order is the tie break. Prefer the other search in its own
        // order, then previously unseen originals in their original order.
        notes.map { note in
            let value = score(note.contribution?.original, note.contribution?.other)
            return (note, value.isFinite ? value : -Double.infinity)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }
}

struct ComparisonBatches {
    let original: DiscoveryBatch
    let alternative: DiscoveryBatch
}

extension VaultIndex {
    /// Both searches share one SQLite snapshot, access policy, exclusions
    /// and preview budgets. Packing the right side includes its provenance.
    func comparisonBatches(to path: VaultPath, focus: String?, input: AlternativeInput, mode: AlternativeMode,
                           limit: Int, maxBytes: Int, fusion: RankFusion = .reciprocal) throws -> ComparisonBatches {
        guard limit >= 0 else { throw EvidenceError.invalidLimit }
        guard !input.phrase.isEmpty else { throw EvidenceError.unavailable }
        return try withEvidence(around: path) { db, node, check, restricted in
            guard node.kind == .note, try check(node.path, node.revision) else { throw EvidenceError.unavailable }
            if case .concept(let cue) = input {
                let allowed = try ConceptCatalog.choices(for: node, focus: focus, in: db, check: check)
                guard allowed.cues.contains(cue) else { throw EvidenceError.stale }
            }
            func search(_ question: String?) throws -> DiscoverySearch {
                try DiscoverySearch(db: db, anchor: node, focus: question, restricted: restricted, check: check)
            }
            let original = try search(focus).batch(check: check, scope: .comparison, limit: limit, maxBytes: maxBytes)
            try Task.checkCancellation()
            let other = try search(input.phrase)
            let candidates = try other.results(check: check, scope: .comparison)
            let combined = mode == .combined
            var remaining = Dictionary(uniqueKeysWithValues:
                original.pool.enumerated().map { ($1.path, $0 + 1) })
            var pool = candidates.pool.enumerated().map { index, note in
                note.attributed(.init(original: remaining.removeValue(forKey: note.path),
                                      other: index + 1, source: input.source))
            }
            if combined {
                for note in original.pool {
                    guard let rank = remaining[note.path] else { continue }
                    pool.append(note.attributed(.init(original: rank, other: nil, source: input.source)))
                }
                pool = fusion.ordered(pool)
            }
            let trace = SearchTrace(input: input, ordering: combined ? fusion.name : "focused-words-v1",
                                    otherHasSearchableWords: other.hasSearchableWords,
                                    otherTruncated: other.truncated,
                                    otherLimited: candidates.more)
            let alternative = try DiscoveryEvidence.pack(
                node, method: combined ? .combinedWords : .alternativeWords,
                terms: other.terms,
                truncated: other.truncated || (combined && original.evidence.inputTruncated),
                hasSearchableWords: trace.otherHasSearchableWords || (combined && original.hasSearchableWords == true),
                pool: pool, more: trace.otherLimited || (combined && original.evidence.hasMoreCandidates),
                comparison: trace, limit: limit, maxBytes: maxBytes
            )
            return ComparisonBatches(original: original, alternative: alternative)
        }
    }
}
