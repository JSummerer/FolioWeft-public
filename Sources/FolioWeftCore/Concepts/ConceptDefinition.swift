import Foundation

/// A designation belongs to one scheme release. The file that declared it
/// can move or change without becoming the identity of the concept.
package struct ConceptKey: Hashable, Codable, Sendable {
    package let scheme: String
    package let id: String
    package let version: String
    package let language: String

    // Components are validated scalars, which cannot contain control characters.
    var indexKey: String {
        [scheme, id, version, language].map(\.precomposedStringWithCanonicalMapping).joined(separator: "\u{1f}")
    }
}

package struct ConceptTerm: Hashable, Codable, Sendable {
    package enum Role: String, Codable, Sendable {
        case preferred, alias, narrower, related, historical
    }

    package let text: String
    package let role: Role
}

package struct ConceptSource: Hashable, Encodable, Sendable {
    package let path: VaultPath
    package let revision: String
}

/// This is a proposed query, never an assertion about a matching note.
package struct ConceptCue: Hashable, Encodable, Sendable {
    package let key: ConceptKey
    package let source: ConceptSource
    package let label: String
    package let scope: String?
    package let matched: ConceptTerm
    package let proposed: ConceptTerm
    package let through: Int?
}

struct ConceptDefinition: Codable, Equatable, Sendable {
    let key: ConceptKey
    let label: String
    let scope: String?
    let terms: [ConceptTerm]
    let through: Int?

    /// One explicitly reserved mapping. A malformed block contributes no
    /// rules. Neither the file's aliases nor its body become declarations.
    static func parse(_ header: Substring?) -> Self? {
        guard let header, header.contains("folioweft_concept") else { return nil }
        var active = false
        var seen = false
        var fields: [String: String] = [:]
        let names: Set<String> = ["scheme", "id", "version", "language", "label", "scope",
                                  "aliases", "narrower", "related", "earlier", "through"]
        for line in header.split(whereSeparator: \.isNewline) {
            let item = line.drop(while: \.isWhitespace)
            guard !item.isEmpty, item.first != "#" else { continue }
            if item.startIndex == line.startIndex {
                active = false
                guard let colon = item.firstIndex(of: ":"),
                      item[..<colon].trimmingCharacters(in: .whitespaces) == "folioweft_concept" else { continue }
                guard !seen, item[item.index(after: colon)...].allSatisfy(\.isWhitespace) else { return nil }
                active = true
                seen = true
                continue
            }
            guard active else { continue }
            guard line[..<item.startIndex] == "  ", let colon = item.firstIndex(of: ":"),
                  item.utf8.count <= 4_096 else { return nil }
            let name = String(item[..<colon])
            let value = item[item.index(after: colon)...]
            guard names.contains(name), fields[name] == nil, value.first?.isWhitespace == true else { return nil }
            fields[name] = value.trimmingCharacters(in: .whitespaces)
        }

        guard let scheme = scalar(fields["scheme"]), let id = scalar(fields["id"]),
              let version = scalar(fields["version"]), let language = scalar(fields["language"]),
              let label = scalar(fields["label"]) else { return nil }
        let scope = scalar(fields["scope"])
        if fields["scope"] != nil && scope == nil { return nil }
        let key = ConceptKey(scheme: scheme, id: id, version: version, language: language.lowercased())
        var terms = [ConceptTerm(text: label, role: .preferred)]
        for (field, role) in [("aliases", ConceptTerm.Role.alias), ("narrower", .narrower), ("related", .related)] {
            guard let raw = fields[field] else { continue }
            if let values = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
                guard values.allSatisfy(valid) else { return nil }
                terms += values.map { ConceptTerm(text: $0, role: role) }
            } else if let value = scalar(raw) {
                terms.append(ConceptTerm(text: value, role: role))
            } else {
                return nil
            }
        }
        var through: Int?
        if fields["earlier"] != nil || fields["through"] != nil {
            guard let text = scalar(fields["earlier"]), let raw = scalar(fields["through"]),
                  raw.count == 4, let year = Int(raw), (1000...9999).contains(year) else { return nil }
            terms.append(.init(text: text, role: .historical))
            through = year
        }
        guard terms.count > 1, Set(terms.map { normalized($0.text) }).count == terms.count else { return nil }
        return Self(key: key, label: label, scope: scope, terms: terms, through: through)
    }

    static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func word(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    static func words(_ input: String) -> [Substring] {
        input.split { !word($0) }
    }

    /// One required token per term. The longest generally admits fewer
    /// false candidates. Exact phrase and direction are checked at lookup.
    var lookupTokens: Set<String> {
        Set(terms.lazy.filter { $0.role != .historical }.map { term in
            let words = Self.words(Self.normalized(term.text))
            return String(words.max { $0.count < $1.count } ?? "")
        })
    }

    private static func valid(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 256 && text == text.trimmingCharacters(in: .whitespaces)
            && !text.contains(where: \.isNewline) && text.rangeOfCharacter(from: .controlCharacters) == nil
            && !text.contains("[") && !text.contains("]") && !text.contains("://")
    }

    private static func scalar(_ raw: String?) -> String? {
        guard let raw, let first = raw.first else { return nil }
        let value: String
        if first == "\"" || first == "'" {
            value = NoteDocument.unquoteFrontMatterScalar(raw)
            guard value != raw else { return nil }
        } else {
            guard !"[]{}#&*!|>%@".contains(first), !raw.hasPrefix("- "), !raw.contains(" #"),
                  !raw.contains(": ") else { return nil }
            value = raw
        }
        return valid(value) ? value : nil
    }
}
