import Foundation

/// A statement in Markdown is evidence of its wording, never of its author.
package struct JudgmentStatus: Codable, Hashable, Sendable {
    package enum Standing: String, Codable, Sendable {
        case unknown
        /// The owner wrote this assertion using the app's judgment action.
        case ownerSet
        /// The owner confirmed existing wording. Its original author is unknown.
        case confirmed
        /// An old receipt no longer describes the current pair.
        case stale
    }

    package let standing: Standing
    /// Absolute UTF-16 coordinates in the reviewed target revision only.
    package let claimRange: NSRange?
    package static let unknown = Self(standing: .unknown, claimRange: nil)
    static let stale = Self(standing: .stale, claimRange: nil)
}

enum JudgmentError: LocalizedError {
    case ambiguous, invalidClaim, damagedHistory, expiredUndo

    var errorDescription: String? {
        switch self {
        case .ambiguous:
            "Check the note’s properties in Source mode. Use one reasoning list with one assertion per target."
        case .invalidClaim:
            "Select text in the saved claim note or choose the whole note."
        case .damagedHistory:
            "The judgment history could not be verified. Preserve .folioweft/judgments.jsonl and check it before editing."
        case .expiredUndo:
            "The vault or judgment history has changed. Review the current assertion before editing it."
        }
    }
}

/// Read once per graph or request. Only the latest entry for a directed pair
/// can attest to the current file. A withdrawal supersedes every older match.
package struct OwnerJudgments: Sendable {
    static let path = VaultPath(".folioweft/judgments.jsonl")!

    struct Pair: Codable, Hashable, Sendable {
        let from: VaultPath
        let to: VaultPath
    }

    struct Receipt: Codable, Sendable {
        let kind: IndexedEdge.Kind
        var standing: JudgmentStatus.Standing
        var fromRevision: String
        var toRevision: String
        var claim: JudgmentClaim?
    }

    /// The first change on an owner action is the reviewed pair. Any others
    /// carry already confirmed relationships through a trusted file rewrite.
    struct Change: Codable, Sendable {
        let pair: Pair
        let receipt: Receipt?  // nil clears the pair, including on undo
    }

    struct Event: Codable, Sendable {
        enum Action: Codable, Sendable {
            case set, confirm, withdraw, repair, undo(UUID)
        }

        let id: UUID
        let occurredAt: Date
        let action: Action
        let changes: [Change]
    }

    private let bytes: Data?
    private(set) var current: [Pair: Receipt] = [:]

    package init() { bytes = nil }

    package func isSame(as other: Self) -> Bool { bytes == other.bytes }

    package func canUndo(_ undo: JudgmentUndo, in graph: IndexedGraph) -> Bool {
        guard let bytes, let source = graph.node(at: undo.from), let target = graph.node(at: undo.to),
              source.path.value.utf8.elementsEqual(undo.from.value.utf8),
              target.path.value.utf8.elementsEqual(undo.to.value.utf8),
              source.revision == undo.sourceRevision, target.revision == undo.targetRevision else { return false }
        return SourceObservation.digest(of: bytes) == undo.historyDigest
    }

    package init(root: URL) throws {
        self = try VaultTransaction(root: root).withStableRead { try Self(reading: $0) }
    }

    package init(reading read: (VaultPath) throws -> Data?) throws {
        bytes = try read(Self.path)
        guard let bytes, !bytes.isEmpty else { return }
        guard bytes.last == 10 else { throw JudgmentError.damagedHistory }
        let decoder = VaultActivityLog.decoder()
        var ids = Set<UUID>()
        for line in bytes.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            guard let event = try? decoder.decode(Event.self, from: Data(line)),
                  ids.insert(event.id).inserted, !event.changes.isEmpty else { throw JudgmentError.damagedHistory }
            for change in event.changes {
                if let receipt = change.receipt {
                    guard receipt.kind == .supports || receipt.kind == .contradicts,
                          receipt.standing != .unknown, receipt.claim?.valid != false else {
                        throw JudgmentError.damagedHistory
                    }
                }
                current[change.pair] = change.receipt
            }
        }
    }

    package func status(for edge: IndexedEdge, fromRevision: String, toRevision: String) -> JudgmentStatus {
        guard edge.origin == .frontMatter, edge.kind == .supports || edge.kind == .contradicts,
              let receipt = current[Pair(from: edge.from, to: edge.to)] else { return .unknown }
        guard receipt.kind == edge.kind, receipt.standing != .stale, receipt.fromRevision == fromRevision,
              receipt.toRevision == toRevision else { return .stale }
        return JudgmentStatus(standing: receipt.standing, claimRange: receipt.claim?.range)
    }

    func appending(_ event: Event) throws -> VaultTransaction.Change {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var updated = bytes ?? Data()
        updated.append(try encoder.encode(event))
        updated.append(10)
        return .init(path: Self.path, expected: bytes, replacement: updated)
    }

    /// Call only from an explicit owner action. Passing nil removes the
    /// assertion from Markdown. Confirming existing wording leaves it intact.
    package static func apply(
        root: URL, from: IndexedNode, to: IndexedNode, kind: NoteMetadata.ReasoningKind?,
        claimRange: NSRange? = nil
    ) throws -> JudgmentUndo {
        guard from.kind == .note, to.kind == .note, from.path != to.path else { throw JudgmentError.ambiguous }
        let files = try VaultTransaction(root: root)
        guard let vault = VaultWriteGate.localIdentifier(root) else { throw JudgmentError.expiredUndo }
        let source = try checkedNote(from.path, revision: from.revision, in: files)
        let target = try checkedNote(to.path, revision: to.revision, in: files)
        let note = try NoteDocument(path: from.path, bytes: source)
        let updated = try note.settingJudgment(kind, to: to.path)
        let pair = Pair(from: from.path, to: to.path)
        let history = try Self(reading: files.read)
        let receipt: Receipt?
        let action: Event.Action
        if let kind {
            let claim = try claimRange.map { try JudgmentClaim(range: $0, in: NoteDocument(path: to.path, bytes: target)) }
            let edge = IndexedEdge(from: from.path, to: to.path, kind: kind == .supports ? .supports : .contradicts,
                                   origin: .frontMatter, page: nil, fragment: nil)
            let previous = history.status(for: edge, fromRevision: from.revision, toRevision: to.revision)
            let wrote = updated != source
            action = wrote ? .set : .confirm
            receipt = Receipt(kind: edge.kind, standing: wrote || previous.standing == .ownerSet ? .ownerSet : .confirmed,
                              fromRevision: SourceObservation.digest(of: updated), toRevision: to.revision, claim: claim)
        } else {
            guard claimRange == nil else { throw JudgmentError.invalidClaim }
            action = .withdraw
            receipt = nil
        }

        var changes = [Change(pair: pair, receipt: receipt)]
        if updated != source {
            let rewrite = VaultLinkRepair.Rewrite(oldPath: from.path, newPath: from.path, originalBytes: source, bytes: updated)
            changes += history.carrying([rewrite], excluding: pair)
        }
        let event = Event(id: UUID(), occurredAt: .now, action: action, changes: changes)
        let log = try history.appending(event)
        guard let next = log.replacement else { throw JudgmentError.damagedHistory }
        try files.commit([
            .init(path: from.path, expected: source, replacement: updated),
            .init(path: to.path, expected: target, replacement: target),
            log,
        ])
        return JudgmentUndo(from: from.path, to: to.path, vault: vault, original: source,
                            sourceRevision: SourceObservation.digest(of: updated), targetRevision: to.revision,
                            historyDigest: SourceObservation.digest(of: next), eventID: event.id,
                            previous: changes.map { Change(pair: $0.pair, receipt: history.current[$0.pair]) })
    }

    fileprivate static func checkedNote(_ path: VaultPath, revision: String, in files: VaultTransaction) throws -> Data {
        guard !path.isMetadata, NoteRelationshipResolver.hasMarkdownExtension(path.value) else {
            throw VaultTransactionError.unsafePath(path)
        }
        let entry = try files.readEntry(at: path)
        guard entry.path.value.utf8.elementsEqual(path.value.utf8), let bytes = entry.bytes,
              SourceObservation.digest(of: bytes) == revision else { throw VaultTransactionError.conflict(path) }
        try files.checkSingleLink(path)
        return bytes
    }
}

/// Session-local undo keeps the previous text in memory only. History stores
/// a reversal, so replay can never revive a confirmation that was taken back.
package struct JudgmentUndo: Sendable {
    package let from: VaultPath
    package let to: VaultPath
    fileprivate let vault: String
    fileprivate let original: Data
    fileprivate let sourceRevision: String
    fileprivate let targetRevision: String
    fileprivate let historyDigest: String
    fileprivate let eventID: UUID
    fileprivate let previous: [OwnerJudgments.Change]

    package func apply(root: URL) throws {
        let files = try VaultTransaction(root: root)
        guard VaultWriteGate.localIdentifier(root) == vault,
              let log = try files.read(OwnerJudgments.path), SourceObservation.digest(of: log) == historyDigest
        else { throw JudgmentError.expiredUndo }
        let history = try OwnerJudgments(reading: { _ in log })
        let source = try OwnerJudgments.checkedNote(from, revision: sourceRevision, in: files)
        let target = try OwnerJudgments.checkedNote(to, revision: targetRevision, in: files)
        let event = OwnerJudgments.Event(id: UUID(), occurredAt: .now, action: .undo(eventID), changes: previous)
        try files.commit([
            .init(path: from, expected: source, replacement: original),
            .init(path: to, expected: target, replacement: target),
            try history.appending(event),
        ])
    }
}
