import Foundation

enum MarkdownTemplateError: LocalizedError, Equatable {
    case invalidFile, invalidName, duplicateName, empty, cursor, properties, reserved, link

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            "Couldn’t read .folioweft/templates.json. Check the file or restore a previous copy, then reopen New Note."
        case .invalidName:
            "Give the template a single-line name."
        case .duplicateName:
            "That template name is already in use. Choose another name."
        case .empty:
            "Add some Markdown to the template."
        case .cursor:
            "Use at most one {{cursor}} in the note body, outside links."
        case .properties:
            "Use simple properties or lists with unique names. Put --- on its own line before and after the properties, then start a new line."
        case .reserved:
            "Remove ID, capture, reasoning and FolioWeft fields from the template’s properties."
        case .link:
            "Write local links from the vault root, for example [Plan](Projects/Plan.md)."
        }
    }
}

private struct TemplateRecord: Codable, Sendable {
    let id: UUID
    let name: String
    let markdown: String
}

/// Only a validated choice from a saved library can be used to create a note.
public struct MarkdownTemplate: Identifiable, Sendable {
    public var id: UUID { record.id }
    public var name: String { record.name }
    public var markdown: String { record.markdown }

    fileprivate let record: TemplateRecord
    private let expected: Data
    private let text: String
    private let cursor: Int
    private let links: [NoteLink]

    var precondition: VaultTransaction.Change {
        .init(path: MarkdownTemplates.path, expected: expected, replacement: expected)
    }

    fileprivate init(_ record: TemplateRecord, expected: Data) throws {
        self.record = record
        self.expected = expected
        var text = record.markdown
        let marker = "{{cursor}}"
        let position = text.range(of: marker, options: .literal)
        let cursor = (position?.lowerBound ?? text.endIndex).utf16Offset(in: text)
        if let position {
            text.removeSubrange(position)
            guard !text.contains(marker) else { throw MarkdownTemplateError.cursor }
        }
        guard text.contains(where: { !$0.isWhitespace }), !text.utf8.contains(0) else {
            throw MarkdownTemplateError.empty
        }

        // Parse what will actually be written. Stripping the marker can expose
        // a header or join fragments of a reserved key.
        let note = try NoteDocument(path: VaultPath("Template.md")!, bytes: Data(text.utf8))
        try Self.validateProperties(note)
        guard cursor >= note.body.startIndex.utf16Offset(in: note.markdown) else {
            throw MarkdownTemplateError.cursor
        }
        if position != nil, record.markdown.contains("[") {
            // Removing the marker may complete a link or leave an empty destination.
            // Live Preview treats each link as a single unit, including its label.
            let marked = try NoteDocument(path: note.path, bytes: Data(record.markdown.utf8))
            guard !Self.insideLink(cursor, in: marked), !Self.insideLink(cursor, in: note) else {
                throw MarkdownTemplateError.cursor
            }
        }
        self.text = note.markdown
        self.cursor = cursor
        links = try Self.localLinks(in: note)
    }

    private static func insideLink(_ cursor: Int, in note: NoteDocument) -> Bool {
        func contains(_ span: NSRange) -> Bool { span.location < cursor && cursor < NSMaxRange(span) }
        return note.editorLinks.contains { contains($0.markup) }
            || note.wikilinks.contains { contains(NSRange($0.markupRange, in: note.markdown)) }
    }

    private static func validateProperties(_ note: NoteDocument) throws {
        guard let header = note.frontMatter else {
            // A pasted header with padding or a missing closing delimiter
            // should be fixed before its fields are copied into new notes.
            let first = note.markdown.drop { $0.isWhitespace || $0 == "\u{feff}" }.prefix { !$0.isNewline }
            if first.hasPrefix("---"), !EditableProperties(markdown: String(first), frontMatter: nil).canAddProperty {
                throw MarkdownTemplateError.properties
            }
            return
        }
        // The metadata reader also recognizes compact key:value spellings.
        // Require agreement with the editor's stricter YAML projection.
        let metadata = note.metadata
        guard metadata.id == nil, !metadata.isCapture, !metadata.requiresCopyRecord,
              metadata.capturedWith == nil, note.reasoningSpans.isEmpty else {
            throw MarkdownTemplateError.reserved
        }
        let properties = EditableProperties(frontMatter: header)
        guard properties.canAddProperty, !note.body.isEmpty || note.markdown.last?.isNewline == true else {
            throw MarkdownTemplateError.properties
        }
        var keys = Set<String>()
        for row in properties.rows {
            guard let name = row.name, EditableProperties.isSingleLine(name) else {
                throw MarkdownTemplateError.properties
            }
            let key = LibraryProperty.key(name.trimmingCharacters(in: .whitespaces))
            guard !key.hasPrefix("folioweft_"),
                  !["id", "capture_kind", "captured_at", "captured_with", "captured_with_id", "reasoning"].contains(key) else {
                throw MarkdownTemplateError.reserved
            }
            guard !key.isEmpty, keys.insert(key).inserted, row.canRemove else {
                throw MarkdownTemplateError.properties
            }
        }
    }

    private static func localLinks(in note: NoteDocument) throws -> [NoteLink] {
        guard !note.wikilinks.contains(where: { NoteRelationshipResolver.isRelativeWikiDestination($0.destination) })
        else { throw MarkdownTemplateError.link }
        let inline = note.editorLinks
        if inline.count != note.links.count {
            let source = note.markdown as NSString
            for link in inline {
                let raw = source.substring(with: link.destination)
                if raw.first == "#" || raw.firstMatch(of: #/^[a-zA-Z][a-zA-Z0-9+.\-]*:/#) != nil { continue }
                guard VaultPath.resolveLink(raw, from: note.path) != nil else { throw MarkdownTemplateError.link }
            }
        }
        return note.links.filter { !$0.destination.hasPrefix("#") }
    }

    func render(at destination: VaultPath) -> (markdown: String, offset: Int) {
        guard destination.parent != nil, !links.isEmpty else { return (text, cursor) }
        var result = ""
        var start = text.startIndex
        var offset = cursor
        for link in links {
            let range = link.destinationRange
            let replacement = link.target.relativeLink(from: destination, fragment: link.fragment)
            result += text[start..<range.lowerBound]
            result += replacement
            if range.upperBound.utf16Offset(in: text) <= cursor {
                offset += replacement.utf16.count - link.destination.utf16.count
            }
            start = range.upperBound
        }
        result += text[start...]
        return (result, offset)
    }
}

/// One snapshot per picker. Each choice shares the same copy-on-write bytes,
/// including for the read-only transaction check when creating a note.
package struct MarkdownTemplates: Sendable {
    package static let path = VaultPath(".folioweft/templates.json")!
    package let items: [MarkdownTemplate]
    private let expected: Data?

    private struct File: Codable {
        let version: Int
        let templates: [TemplateRecord]
    }

    init(reading files: VaultTransaction) throws {
        let bytes = try files.withStableRead { try $0(Self.path) }
        guard let bytes else {
            expected = nil
            items = []
            return
        }
        do {
            let file = try JSONDecoder().decode(File.self, from: bytes)
            guard file.version == 1 else { throw MarkdownTemplateError.invalidFile }
            items = try Self.validated(file.templates, bytes: bytes)
            expected = bytes
        } catch {
            throw MarkdownTemplateError.invalidFile
        }
    }

    private static func validated(_ records: [TemplateRecord], bytes: Data) throws -> [MarkdownTemplate] {
        var ids = Set<UUID>()
        var names: Set<String> = ["blank", "question", "linked idea", "reading note"]
        return try records.map { record in
            guard ids.insert(record.id).inserted else { throw MarkdownTemplateError.invalidFile }
            guard !record.name.isEmpty, EditableProperties.isSingleLine(record.name),
                  record.name == record.name.trimmingCharacters(in: .whitespaces) else {
                throw MarkdownTemplateError.invalidName
            }
            guard names.insert(LibraryProperty.key(record.name)).inserted else {
                throw MarkdownTemplateError.duplicateName
            }
            return try MarkdownTemplate(record, expected: bytes)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func saving(
        id: UUID?, name: String, markdown: String, using files: VaultTransaction
    ) throws -> (templates: Self, saved: MarkdownTemplate) {
        var records = items.map(\.record)
        let record = TemplateRecord(id: id ?? UUID(), name: name.trimmingCharacters(in: .whitespaces), markdown: markdown)
        if let id {
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw VaultTransactionError.conflict(Self.path)
            }
            records[index] = record
        } else {
            records.append(record)
        }
        let updated = try Self(writing: records, expected: expected, using: files)
        return (updated, updated.items.first { $0.id == record.id }!)
    }

    func deleting(id: UUID, using files: VaultTransaction) throws -> Self {
        let remaining = items.filter { $0.id != id }
        guard remaining.count < items.count else { throw VaultTransactionError.conflict(Self.path) }
        return try Self(writing: remaining.map(\.record), expected: expected, using: files)
    }

    private init(writing records: [TemplateRecord], expected: Data?, using files: VaultTransaction) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(File(version: 1, templates: records)) + Data([10])
        items = try Self.validated(records, bytes: bytes)
        self.expected = bytes
        try files.commit([.init(path: Self.path, expected: expected, replacement: bytes)])
    }
}
