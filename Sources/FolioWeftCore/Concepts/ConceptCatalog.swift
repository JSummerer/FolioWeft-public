import Foundation
import GRDB

package struct ConceptChoices: Equatable, Sendable {
    package let cues: [ConceptCue]
    package let omitted: Int
    package let conflictingKeys: Int
    package let truncated: Bool
}

extension VaultIndex {
    /// An explicit request for terminology. Reading the ordinary matches never
    /// expands the query or consults the optional vocabulary.
    package func conceptChoices(for path: VaultPath, focus: String?) throws -> ConceptChoices {
        try withEvidence(around: path) { db, anchor, check, _ in
            guard anchor.kind == .note, try check(anchor.path, anchor.revision) else {
                throw EvidenceError.unavailable
            }
            return try ConceptCatalog.choices(for: anchor, focus: focus, in: db, check: check)
        }
    }
}

/// A projection of *permitted* declaration notes in one SQLite read. In
/// particular a hidden namesake cannot create ambiguity or displace a cue.
struct ConceptCatalog {
    private struct Record {
        let source: ConceptSource
        let definition: ConceptDefinition
    }

    private var records = [Record]()
    private var conflicts = Set<ConceptKey>()

    private init(db: Database, check: VaultIndex.ProseCheck, identities: String, arguments: StatementArguments) throws {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT node.path, node.revision, concept.declaration
            FROM concept JOIN node USING(path)
            WHERE concept.identity IN (\(identities))
              AND eligible(node.path, node.document_id, (node.captured_at IS NOT NULL OR node.is_text_capture))
            ORDER BY node.path
            """, arguments: arguments)
        var keys = Set<ConceptKey>()
        while let row = try rows.next() {
            try Task.checkCancellation()
            let source = try ConceptSource(path: VaultIndex.path(row, "path"), revision: row.decode(forColumn: "revision"))
            guard try check(source.path, source.revision) else { continue }
            let definition = try JSONDecoder().decode(ConceptDefinition.self, from: row.decode(forColumn: "declaration"))
            if !keys.insert(definition.key).inserted { conflicts.insert(definition.key) }
            records.append(Record(source: source, definition: definition))
        }
    }

    static func contains(_ source: ConceptSource, in db: Database, check: VaultIndex.ProseCheck) throws -> Bool {
        let catalog = try Self(db: db, check: check, identities: "SELECT identity FROM concept WHERE path = ?",
                               arguments: [source.path.value])
        return catalog.records.count == 1 && catalog.records.first?.source == source
    }

    static func choices(for anchor: IndexedNode, focus: String?, in db: Database,
                        check: VaultIndex.ProseCheck) throws -> ConceptChoices {
        let text = try focus ?? String.fetchOne(db, sql: """
            SELECT search.body FROM search JOIN node ON node.rowid = search.rowid WHERE node.path = ?
            """, arguments: [anchor.path.value]) ?? ""
        // Bound work on long saved documents. Avoid inventing a word at the cut.
        let prefix = text.prefix(8192)
        let truncated = prefix.endIndex != text.endIndex
        let end = truncated ? prefix.lastIndex(where: \.isWhitespace) ?? prefix.startIndex : prefix.endIndex
        let input = ConceptDefinition.normalized(String(prefix[..<end]))
        // Include all declarations of each candidate identity, even when a
        // duplicate uses entirely different words. The empty key admits
        // punctuation-only labels. JSON avoids a SQL variable per input word.
        let tokens = Set(ConceptDefinition.words(input).map(String.init)).union([""])
        let json = String(decoding: try JSONEncoder().encode(tokens), as: UTF8.self)
        let catalog = try Self(db: db, check: check, identities: """
            SELECT concept.identity FROM concept_token
            JOIN concept USING(path) JOIN node USING(path)
            WHERE token IN (SELECT value FROM json_each(?))
              AND eligible(node.path, node.document_id, (node.captured_at IS NOT NULL OR node.is_text_capture))
            """, arguments: [json])
        return try catalog.matches(in: input, truncated: truncated)
    }

    private func matches(in input: String, truncated: Bool) throws -> ConceptChoices {
        var cues: [ConceptCue] = []
        var ambiguous = Set<ConceptKey>()
        var omitted = 0
        for record in records where !input.isEmpty {
            try Task.checkCancellation()
            let definition = record.definition
            let matches = definition.terms.filter { term in
                term.role != .historical && Self.contains(term.text, in: input)
            }
            guard !matches.isEmpty else { continue }
            if conflicts.contains(definition.key) {
                ambiguous.insert(definition.key)
                continue
            }
            // Only a direct relation to the preferred term. Never compose
            // two related terms into an equivalence or reverse a dated route.
            for term in definition.terms where !matches.contains(term) {
                let from = term.role == .preferred ? matches.first : matches.first { $0.role == .preferred }
                guard let from else { continue }
                guard cues.count < 24 else { omitted += 1; continue }
                cues.append(ConceptCue(key: definition.key, source: record.source, label: definition.label,
                                       scope: definition.scope, matched: from, proposed: term,
                                       through: term.role == .historical ? definition.through : nil))
            }
        }
        return ConceptChoices(cues: cues, omitted: omitted, conflictingKeys: ambiguous.count, truncated: truncated)
    }

    private static func contains(_ label: String, in text: String) -> Bool {
        let word = ConceptDefinition.word
        let label = ConceptDefinition.normalized(label)
        var start = text.startIndex
        while let range = text.range(of: label, options: .literal, range: start..<text.endIndex) {
            if (range.lowerBound == text.startIndex || !word(text[text.index(before: range.lowerBound)])) &&
               (range.upperBound == text.endIndex || !word(text[range.upperBound])) {
                return true
            }
            start = text.index(after: range.lowerBound)
        }
        return false
    }
}
