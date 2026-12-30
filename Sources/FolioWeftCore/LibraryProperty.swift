import Foundation
import GRDB

/// A front matter field in the owner's library. A nil filter value means
/// presence, so even an empty field or an empty list can be found.
package struct LibraryProperty: Hashable, Sendable {
    package let name: String
    package let value: String?

    package init(name: String, value: String? = nil) {
        self.name = name
        self.value = value
    }

    static func key(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    package var nameKey: String { Self.key(name) }
    package var valueKey: String? { value.map(Self.key) }

    private static let managed: Set<String> = [
        "folioweft_id", "folioweft_concept", "capture_kind", "captured_at", "captured_with",
        "captured_with_id", "reasoning"
    ]

    static func indexed(in document: NoteDocument) -> [Self] {
        guard let header = document.frontMatter, !document.metadata.requiresCopyRecord else { return [] }
        let fields = EditableProperties(frontMatter: header, historyID: document.metadata.id)
        guard !fields.uniqueNameKeys.isEmpty else { return [] }
        var properties: [Self] = []
        for row in fields.rows {
            guard let name = row.name, !name.trimmingCharacters(in: .whitespaces).isEmpty,
                  EditableProperties.isSingleLine(name) else { continue }
            let nameKey = key(name)
            guard fields.uniqueNameKeys.contains(nameKey), !managed.contains(nameKey) else { continue }
            let values: [String]
            switch row.value {
            case .scalar(let scalar): values = [scalar]
            case .list(let items): values = items
            case .source, .identity: continue
            }
            guard values.allSatisfy(EditableProperties.isSingleLine) else { continue }
            let tags = nameKey == "tags"
            for item in values.isEmpty ? [""] : values {
                let value = tags && item.hasPrefix("#") ? String(item.dropFirst()) : item
                properties.append(Self(name: tags ? "tags" : name, value: value.isEmpty ? nil : value))
            }
        }
        return properties
    }
}

extension VaultIndex {
    /// Fetch only the open picker's choices. Group by folded spelling but
    /// display an actual spelling from a note. User input is always bound.
    package func propertyChoices(named name: String?, matching query: String, limit: Int) throws -> [String] {
        let term = LibraryProperty.key(query)
        return try readSnapshot { db in
            if let name {
                return try String.fetchAll(db, sql: """
                    SELECT min(value) FROM note_property
                    WHERE name_key = ? AND value_key != '' AND instr(value_key, ?) > 0
                    GROUP BY value_key ORDER BY value_key LIMIT ?
                    """, arguments: [LibraryProperty.key(name), term, max(0, limit)])
            }
            return try String.fetchAll(db, sql: """
                SELECT min(name) FROM note_property WHERE instr(name_key, ?) > 0
                GROUP BY name_key ORDER BY name_key != 'tags', name_key LIMIT ?
                """, arguments: [term, max(0, limit)])
        }
    }
}
