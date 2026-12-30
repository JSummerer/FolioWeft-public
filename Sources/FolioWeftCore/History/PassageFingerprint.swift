import CryptoKit
import Foundation

/// A random key per history. It limits cross-vault comparisons. The database
/// contains the key, so the file itself still needs access protection.
struct HistoryKey: Sendable {
    private let key: SymmetricKey

    init(_ bytes: Data) { key = SymmetricKey(data: bytes) }

    func digest(_ domain: String, _ value: String, in scope: Data = Data()) -> Data {
        var input = Data(domain.utf8)
        input.append(0)
        input.append(scope) // fixed-size note identifier, or empty
        input.append(contentsOf: value.precomposedStringWithCanonicalMapping.utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: input, using: key).prefix(16))
    }
}

/// Takes keyed identifiers. Never use a positive as proof of retrieval.
struct MembershipFilter: Codable, Sendable {
    private(set) var bits: Data

    init(_ keys: [Data]) {
        // A small floor avoids a surprisingly high collision rate in tiny
        // pools, especially a single excluded anchor.
        bits = Data(count: keys.isEmpty ? 0 : max(32, 2 * keys.count))
        for key in keys {
            for position in positions(for: key) {
                bits[position / 8] |= 1 << (position % 8)
            }
        }
    }

    func mayContain(_ key: Data) -> Bool {
        !bits.isEmpty && positions(for: key).allSatisfy { bits[$0 / 8] & (1 << ($0 % 8)) != 0 }
    }

    private func positions(for key: Data) -> [Int] {
        // Use 11 samples from two SHA-256 blocks. Double hashing with a small
        // composite modulus can repeat very short cycles.
        var result: [Int] = []
        for block: UInt8 in [0, 1] {
            var bytes = key
            bytes.append(block)
            let hash = Data(SHA256.hash(data: bytes))
            for offset in stride(from: 0, to: 32, by: 4) {
                let value = hash[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
                result.append(value % (8 * bits.count))
                if result.count == 11 { return result }
            }
        }
        return result
    }
}

struct PassageFingerprint: Codable, Equatable, Sendable {
    let exact: Data
    let samples: [Data]
    let before: Data?
    let after: Data?
}

/// Fingerprint the indexed prose, never the transient highlighting or offsets.
struct SearchablePassages {
    let text: [String]
    let fingerprints: [PassageFingerprint]
    private let key: HistoryKey
    private let note: Data

    init(_ body: String, note: Data, key: HistoryKey) {
        self.key = key
        self.note = note
        let text = Self.paragraphs(body)
        self.text = text
        let exact = text.map { key.digest("paragraph", $0, in: note) }
        fingerprints = text.indices.map { i in
            let words = text[i].split(whereSeparator: \.isWhitespace)
            let count = min(5, words.count / 3)
            var samples: [Data] = []
            if count >= 2 {
                for j in 0..<count {
                    let start = (words.count - 3) * j / (count - 1)
                    let phrase = words[start..<(start + 3)].joined(separator: " ")
                    samples.append(key.digest("phrase", phrase, in: note))
                }
            }
            return PassageFingerprint(exact: exact[i], samples: samples, before: i > 0 ? exact[i - 1] : nil,
                                      after: i + 1 < exact.count ? exact[i + 1] : nil)
        }
    }

    /// A preview can cross a paragraph boundary. Bind it only if the
    /// unhighlighted fragment resolves to one identifiable passage. A rank
    /// receipt never needs phrase samples or the text on either side.
    static func excerpt(_ match: RelatedNote, in body: String, note: Data, key: HistoryKey) -> PassageFingerprint? {
        let text = paragraphs(body)
        var snippet = match.excerpt
        if match.basis == .matchingWords {
            guard !text.contains(where: { $0.contains("‹") || $0.contains("›") }) else { return nil }
            snippet = snippet.replacingOccurrences(of: "‹", with: "").replacingOccurrences(of: "›", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        }
        let parts = Self.paragraphs(snippet)
        guard parts.count == 1 else { return nil }
        let possible = text.indices.filter { text[$0].contains(parts[0]) }
        guard possible.count == 1, let index = possible.first else { return nil }
        let exact = key.digest("paragraph", text[index], in: note)
        return PassageFingerprint(exact: exact, samples: [], before: nil, after: nil)
    }

    enum Continuity: Equatable {
        case exact, likelyRevision, uncertain
    }

    func continuity(at index: Int, with previous: [PassageFingerprint]) -> Continuity {
        let target = fingerprints[index]
        guard fingerprints.filter({ $0.exact == target.exact }).count == 1 else { return .uncertain }
        let exact = previous.filter { $0.exact == target.exact }
        if !exact.isEmpty { return exact.count == 1 ? .exact : .uncertain }

        func sharesNeighbor(_ old: PassageFingerprint) -> Bool {
            (old.before != nil && old.before == target.before) || (old.after != nil && old.after == target.after)
        }
        guard previous.contains(where: sharesNeighbor) else { return .uncertain }

        // A shared neighbour supports a revision, but cannot resolve a split,
        // merge or copy. Check competing phrase matches even across a move.
        let positions = phrasePositions(in: text[index])
        let possible = previous.indices.filter { previous[$0].matches(positions) }
        guard possible.count == 1, let priorIndex = possible.first else { return .uncertain }
        let old = previous[priorIndex]
        let current = Set(fingerprints.map(\.exact))
        guard sharesNeighbor(old), !current.contains(old.exact) else { return .uncertain }

        let retained = Set(previous.map(\.exact))
        // A short fragment may have no samples, and the next paragraph
        // may also have changed. Walk both editions to the first surviving
        // paragraph or note boundary. A different distance suggests a split,
        // merge or insertion. An old single-excerpt receipt cannot check it.
        func aligned(step: Int) -> Bool {
            guard previous.count > 1 else { return false }
            var earlier = priorIndex + step
            var now = index + step
            while previous.indices.contains(earlier), fingerprints.indices.contains(now) {
                let a = previous[earlier].exact
                let b = fingerprints[now].exact
                if a == b { return true }
                if current.contains(a) || retained.contains(b) { return false }
                earlier += step
                now += step
            }
            return !previous.indices.contains(earlier) && !fingerprints.indices.contains(now)
        }
        guard old.before == target.before || aligned(step: -1),
              old.after == target.after || aligned(step: 1) else { return .uncertain }

        // Only changed paragraphs can be new successors. Skip unchanged
        // paragraphs of a long note when we have the full history snapshot.
        for i in text.indices where i != index && !retained.contains(fingerprints[i].exact) {
            if old.matches(phrasePositions(in: text[i])) { return .uncertain }
        }
        return .likelyRevision
    }

    /// Ephemeral first and last starts of each three-word phrase, used only
    /// when reviewing an edited passage. Never added to the stored samples.
    private func phrasePositions(in paragraph: String) -> [Data: ClosedRange<Int>] {
        let words = paragraph.split(whereSeparator: \.isWhitespace)
        guard words.count >= 6 else { return [:] }
        var positions: [Data: ClosedRange<Int>] = [:]
        for start in 0...(words.count - 3) {
            let phrase = words[start..<(start + 3)].joined(separator: " ")
            let digest = key.digest("phrase", phrase, in: note)
            positions[digest] = (positions[digest]?.lowerBound ?? start)...start
        }
        return positions
    }

    private static func paragraphs(_ body: String) -> [String] {
        var parts: [String] = []
        var lines: [String] = []
        func flush() {
            if !lines.isEmpty { parts.append(lines.joined(separator: " ")); lines.removeAll() }
        }
        var quoting = false
        for raw in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.allSatisfy(\.isWhitespace) || line == ">" { flush(); quoting = false; continue }
            if line.hasPrefix("> "), !line.hasSuffix("  "), !line.hasSuffix("\\") {
                if !quoting { flush() }
                lines.append(quoting ? String(line.dropFirst(2)) : line)
                quoting = true
                continue
            }
            if quoting { flush(); quoting = false }
            // Only join plain prose wraps. Preserve Markdown structure and hard breaks.
            if let first = line.first, first.isWhitespace || "#>-*+|\u{60}~".contains(first)
                || line.hasSuffix("  ") || line.hasSuffix("\\") {
                flush()
                parts.append(line)
            } else {
                lines.append(line)
            }
        }
        flush()
        return parts
    }
}

private extension PassageFingerprint {
    /// Two different sampled phrases must occur in their original order
    /// without overlap. Each stored list has at most five entries.
    func matches(_ positions: [Data: ClosedRange<Int>]) -> Bool {
        for (i, first) in samples.enumerated() {
            guard let start = positions[first]?.lowerBound else { continue }
            for second in samples.dropFirst(i + 1) where second != first {
                if let end = positions[second]?.upperBound, end >= start + 3 { return true }
            }
        }
        return false
    }
}
