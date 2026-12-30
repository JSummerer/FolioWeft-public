import Foundation

package struct DiscoveryPresentation: Sendable {
    package let id: UUID
    package let evidence: DiscoveryEvidence
    package let hasSearchableWords: Bool?
    package let historyUnavailable: Bool
    let pending: PendingPresentation?

    package var canRecord: Bool { pending != nil }
}

package struct SearchComparison: Sendable {
    package let original: DiscoveryPresentation
    package let alternative: DiscoveryPresentation
}

/// Only exists until the preview is presented. Paths and the access stamp
/// stay in memory, and never enter the encoded receipt.
struct PendingPresentation: Sendable {
    let epoch: UUID
    let generation: UUID
    let via: VaultPath?
    let receipt: HistoryReceipt
}

package enum SuggestionCorrection: String, Codable, CaseIterable, Sendable {
    case wrongMatch = "Wrong match"
    case wrongPage = "Wrong page"
    case misleading = "Misleading reason"
}

package enum MissDiagnosis: Codable, Equatable, Sendable {
    case shown(rank: Int)
    case outsideView(rank: Int)
    case previewLimit(rank: Int)
    case byteLimit(rank: Int)
    case retrievalMiss
    case possibleCandidate
    case possibleNote
    case differentExcerpt(rank: Int)
    case noteOnly(rank: Int)
    case likelyRevision
    case uncertainIdentity
    case unknownRevision
    case outsideSnapshot
    case uncertainScope
    case limitedSearch
    case noSearchableWords
    case noDiagnostics

    package var unresolved: Bool {
        switch self {
        case .shown, .previewLimit, .byteLimit, .retrievalMiss, .differentExcerpt: false
        default: true
        }
    }
}

struct HistoryItem: Codable, Sendable {
    enum Cut: String, Codable { case count, bytes, outsideView }

    let target: HistoryReference
    let rank: Int
    let basis: RelatedNote.Basis
    let page: Int?
    let passage: PassageFingerprint?
    var cut: Cut?
    var correction: SuggestionCorrection?
}

struct ReportedMiss: Codable, Sendable {
    let id: UUID
    let target: HistoryReference
    let passage: Data?
    let paragraph: Int?
    let diagnosis: MissDiagnosis
    let earlierNote: MissDiagnosis?
    // Missing in earlier records and when there is no affirmative evidence.
    let sameContentsElsewhere: Bool?
}

/// Persist only this allowlist. In particular, never encode DiscoveryEvidence
/// or RelatedNote here. Both carry private excerpts and other display text.
struct HistoryReceipt: Codable, Sendable {
    let policy: Int
    let parent: UUID?
    let anchor: HistoryReference
    let bridge: HistoryReference?
    let folder: Data?
    let generation: UUID
    let method: DiscoveryEvidence.Method
    let limit: Int
    let maxBytes: Int
    let inputTruncated: Bool
    let hasSearchableWords: Bool?
    let poolLimited: Bool
    var items: [HistoryItem]
    let candidates: MembershipFilter?
    var excluded: MembershipFilter?
    var reports: [ReportedMiss] = []
}

/// Resolved for the current review only. The paths come from today's eligible notes.
package struct SuggestionReview: Identifiable, Sendable {
    package struct Item: Identifiable, Sendable {
        package let id: Int
        package let path: VaultPath
        package let basis: RelatedNote.Basis
        package let page: Int?
        package let changed: Bool
        package let correction: SuggestionCorrection?
    }

    package struct Report: Identifiable, Sendable {
        package let id: UUID
        package let path: VaultPath
        package let paragraph: Int?
        package let changed: Bool
        package let diagnosis: MissDiagnosis
        package let earlierNote: MissDiagnosis?
        package let sameContentsElsewhere: Bool
    }

    package let id: UUID
    package let created: Date
    package let anchor: VaultPath
    package let anchorChanged: Bool
    package let parent: UUID?
    package let via: VaultPath?
    package let folderScoped: Bool
    package let method: DiscoveryEvidence.Method
    package let limited: Bool
    package let level: HistoryLevel
    package let wasEmpty: Bool
    package let items: [Item]
    package let reports: [Report]
}

package struct HistoryTarget: Identifiable, Sendable, Hashable {
    package let id: VaultPath
    let revision: Data
}

package struct SuggestionTimeline: Sendable {
    package let searches: [SuggestionReview]
    package let targets: [HistoryTarget]
}
