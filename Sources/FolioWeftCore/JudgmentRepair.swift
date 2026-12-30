import Foundation

/// Store a fingerprint and a range, never a second copy of the owner's words.
struct JudgmentClaim: Codable, Sendable {
    let range: NSRange
    let digest: String

    var valid: Bool {
        range.location >= 0 && range.length > 0 && range.location <= Int.max - range.length
    }

    init(range: NSRange, in note: NoteDocument) throws {
        let count = note.markdown.utf16.count
        guard range.location >= 0, range.location < count, range.length > 0, range.length <= count - range.location,
              let indices = Range(range, in: note.markdown), indices.lowerBound >= note.body.startIndex,
              note.markdown[indices].contains(where: { !$0.isWhitespace }) else { throw JudgmentError.invalidClaim }
        self.range = range
        digest = SourceObservation.digest(of: Data(note.markdown[indices].utf8))
    }

    /// Trusted repairs change front matter and link destinations. Giving
    /// plain notes a move ID can also prepend one blank line. Count from
    /// the end to stay on the reviewed lines, even for repeated paragraphs.
    func relocated(from old: NoteDocument, to new: NoteDocument) throws -> Self {
        guard try Self(range: range, in: old).digest == digest,
              let indices = Range(range, in: old.markdown) else { throw JudgmentError.invalidClaim }
        let before = old.body[..<indices.lowerBound]
        let after = old.body[indices.upperBound...]
        let line = before.lastIndex(where: \.isNewline).map { before.index(after: $0) } ?? before.startIndex
        let prefix = before[line...]
        let suffix = after.prefix { !$0.isNewline }
        let lines = new.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let end = lines.count - 1 - after.count(where: \.isNewline)
        let start = end - old.markdown[indices].count(where: \.isNewline)
        guard start >= 0, lines[start].hasPrefix(prefix), lines[end].hasSuffix(suffix) else {
            throw JudgmentError.invalidClaim
        }
        let lower = lines[start].dropFirst(prefix.count).startIndex
        let upper = lines[end].dropLast(suffix.count).endIndex
        guard lower < upper else { throw JudgmentError.invalidClaim }
        return try Self(range: NSRange(lower..<upper, in: new.markdown), in: new)
    }
}

extension OwnerJudgments {
    /// Include the receipt precondition even on a previously empty history.
    /// A concurrent confirmation need not have changed either Markdown file.
    static func repair(
        _ rewrites: [VaultLinkRepair.Rewrite], in files: VaultTransaction
    ) throws -> VaultTransaction.Change {
        let bytes = try files.read(path)
        let history = try Self(reading: { _ in bytes })
        let changes = history.carrying(rewrites)
        guard !changes.isEmpty else { return .init(path: path, expected: bytes, replacement: bytes) }
        return try history.appending(.init(id: UUID(), occurredAt: .now, action: .repair, changes: changes))
    }

    /// Migrate only receipts for the exact inputs of a link or property edit.
    /// An external edit before a move must not be certified by that move.
    func carrying(_ rewrites: [VaultLinkRepair.Rewrite], excluding reviewed: Pair? = nil) -> [Change] {
        guard !current.isEmpty else { return [] }
        let byPath = Dictionary(uniqueKeysWithValues: rewrites.map { ($0.oldPath, $0) })
        let destinations = Set(rewrites.filter { $0.newPath != $0.oldPath }.map(\.newPath))
        var cleared = [Change]()
        var carried = [Change]()
        for (pair, prior) in current where pair != reviewed {
            if destinations.contains(pair.from) || destinations.contains(pair.to) {
                // A former occupant at the destination has no authority over the arriving file.
                cleared.append(Change(pair: pair, receipt: nil))
                continue
            }
            let source = byPath[pair.from]
            let target = byPath[pair.to]
            guard source != nil || target != nil else { continue }
            let next = Pair(from: source?.newPath ?? pair.from, to: target?.newPath ?? pair.to)
            if next != pair { cleared.append(Change(pair: pair, receipt: nil)) }

            var receipt = prior
            if let source {
                let note = try? NoteDocument(path: source.newPath, bytes: source.bytes)
                let assertions = note?.metadata.reasoning.filter { $0.target == next.to } ?? []
                if SourceObservation.digest(of: source.originalBytes) != prior.fromRevision
                    || assertions.count != 1 || assertions.first?.kind.rawValue != receipt.kind.rawValue {
                    receipt.standing = .stale
                }
                receipt.fromRevision = SourceObservation.digest(of: source.bytes)
            } else if next.to != pair.to {
                receipt.standing = .stale
            }
            if let target {
                if SourceObservation.digest(of: target.originalBytes) != prior.toRevision {
                    receipt.standing = .stale
                } else if let claim = prior.claim {
                    receipt.claim = try? claim.relocated(from: NoteDocument(path: pair.to, bytes: target.originalBytes),
                                                        to: NoteDocument(path: next.to, bytes: target.bytes))
                    if receipt.claim == nil { receipt.standing = .stale }
                }
                receipt.toRevision = SourceObservation.digest(of: target.bytes)
            }
            if receipt.standing == .stale { receipt.claim = nil }
            carried.append(Change(pair: next, receipt: receipt))
        }
        return cleared + carried
    }
}
