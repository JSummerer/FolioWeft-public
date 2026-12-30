import Foundation

/// A projection of the current draft. Edits use source spans so they preserve
/// the surrounding front matter and Markdown body.
package struct EditableProperties {
    package enum Value: Equatable {
        case scalar(String)
        case identity(String)
        case list([String])
        case source(String)
    }

    package struct Row: Identifiable {
        package let id: Int
        package let name: String?
        package let value: Value
        package let canRemove: Bool
        package let canEditTags: Bool
    }

    package enum EditError: LocalizedError {
        case useSource
        case emptyName
        case invalidName
        case longName
        case reservedName
        case duplicateName
        case emptyTag
        case invalidTag
        case duplicateTag

        package var errorDescription: String? {
            switch self {
            case .useSource: "Edit this front matter in Source mode."
            case .emptyName: "Enter a property name."
            case .invalidName: "Use a single-line property name."
            case .longName: "This property name is too long for YAML."
            case .reservedName: "That property name is reserved."
            case .duplicateName: "This note already has a property with that name."
            case .emptyTag: "Enter a tag."
            case .invalidTag: "Use a single-line tag."
            case .duplicateTag: "This note already has that tag."
            }
        }
    }

    package let rows: [Row]
    package let canAddProperty: Bool
    let uniqueNameKeys: Set<String>
    private let draft: String
    private let frontMatter: Substring?
    private let entries: [Entry]
    private let historyID: UUID?

    package init(frontMatter: Substring, historyID: UUID? = nil) {
        self.init(markdown: frontMatter.base, frontMatter: frontMatter, historyID: historyID)
    }

    package init(markdown: String, frontMatter: Substring?, historyID: UUID? = nil) {
        self.historyID = historyID
        draft = markdown
        self.frontMatter = frontMatter
        let (groups, complete) = frontMatter.map(Self.groups(in:)) ?? ([], true)
        let entries = groups.map { Self.entry(for: $0, historyID: historyID) }
        self.entries = entries
        let names = groups.compactMap { $0.name.map(LibraryProperty.key) }
        let validHeader = complete && names.count == groups.count && !names.contains("<<")
            && (frontMatter.map(Self.hasYAMLDelimiters) ?? !Self.startsWithFrontMatterMarker(markdown[...]))
        // A collision blocks structural edits. Only the conflicting names need to be omitted from filters.
        let unique = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count == 1 }
        uniqueNameKeys = validHeader ? Set(unique.keys) : []
        let structuralEdits = validHeader && unique.count == names.count
        canAddProperty = structuralEdits
        rows = entries.enumerated().map { index, entry in
            let editable = structuralEdits && entry.content.isEditable
            return Row(
                id: index, name: entry.name, value: entry.content.value,
                canRemove: editable, canEditTags: editable && entry.name?.lowercased() == "tags"
            )
        }
    }

    package func addingProperty(named proposedName: String) throws -> String {
        guard canAddProperty else { throw EditError.useSource }
        let name = proposedName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw EditError.emptyName }
        let key = LibraryProperty.key(name)
        guard !["folioweft_id", "capture_kind", "reasoning", "<<"].contains(key) else { throw EditError.reservedName }
        guard Self.isSingleLine(proposedName) else { throw EditError.invalidName }
        guard !uniqueNameKeys.contains(key) else { throw EditError.duplicateName }

        let renderedName = key == "tags" ? "tags" : Self.renderText(name, in: .mapping)
        // YAML's implicit mapping keys may occupy at most 1,024 characters.
        guard renderedName.unicodeScalars.count <= 1024 else { throw EditError.longName }
        let newline = draft.first(where: Self.isYAMLNewline).map(String.init) ?? "\n"
        let declaration = renderedName + (key == "tags" ? ": []" : ":") + newline
        if let frontMatter {
            let index = frontMatter.endIndex
            return replacing(index..<index, with: declaration)
        }
        let start = Self.startAfterBOM(in: draft)
        return replacing(start..<start, with: "---" + newline + declaration + "---" + newline)
    }

    package func removingProperty(for row: Int) -> String? {
        guard rows.indices.contains(row), rows[row].canRemove else { return nil }
        let entry = entries[row]
        let first = entry.group.line
        let edits: [SourceEdit]
        switch entry.content {
        case .scalar(let scalar):
            edits = [removingLine(first, through: scalar.range.upperBound)]
        case .list(let items, .block):
            guard let value = Self.lineScalar(entry.group.first, context: .mapping) else { return nil }
            let header = removingLine(first, through: value.range.upperBound)
            let children = zip(entry.group.continuation, items).map { itemLine, item in
                removingLine(itemLine, through: item.range.upperBound)
            }
            edits = [header] + children
        case .list(_, .flow(let flow)):
            edits = [removingLine(first, through: draft.index(after: flow.close))]
        case .identity, .source:
            return nil
        }
        return droppingEmptyHeader(after: edits) ?? applying(edits)
    }

    package func addingTag(_ proposedTag: String, for row: Int) throws -> String {
        guard rows.indices.contains(row), rows[row].canEditTags else { throw EditError.useSource }
        let tag = proposedTag.trimmingCharacters(in: .whitespaces)
        guard !tag.isEmpty else { throw EditError.emptyTag }
        guard Self.isSingleLine(proposedTag) else { throw EditError.invalidTag }
        let entry = entries[row]
        switch entry.content {
        case .scalar(let scalar):
            guard scalar.value.caseInsensitiveCompare(tag) != .orderedSame else { throw EditError.duplicateTag }
            let existing = scalar.style == .plain ? Self.renderText(scalar.value, in: .flowList) : String(draft[scalar.range])
            let values = scalar.value.isEmpty ? [] : [existing]
            let tags = (values + [Self.renderText(tag, in: .flowList)]).joined(separator: ", ")
            return replacing(scalar.range, with: scalar.prefix + "[" + tags + "]" + scalar.suffix)
        case .list(let items, let style):
            guard !items.contains(where: { $0.value.caseInsensitiveCompare(tag) == .orderedSame })
            else { throw EditError.duplicateTag }
            switch style {
            case .flow(let flow):
                let newTag = Self.renderText(tag, in: .flowList)
                if let emptyItem = flow.emptyItem { return replacing(emptyItem.range, with: newTag) }
                guard let last = items.last else { throw EditError.useSource }
                let separator = if let previous = items.dropLast().last {
                    String(draft[previous.range.upperBound..<last.range.lowerBound])
                } else {
                    ", "
                }
                let index = last.range.upperBound
                return replacing(index..<index, with: separator + newTag)
            case .block:
                guard let line = entry.group.continuation.last, let newline = draft[line.endIndex...].first,
                      Self.isYAMLNewline(newline) else { throw EditError.useSource }
                let indent = line.prefix(while: Self.horizontalSpace)
                return replacing(
                    line.endIndex..<line.endIndex, with: String(newline) + indent + "- " + Self.renderText(tag, in: .blockList)
                )
            }
        case .identity, .source:
            throw EditError.useSource
        }
    }

    package func removingTag(at item: Int, for row: Int) -> String? {
        guard rows.indices.contains(row), rows[row].canEditTags else { return nil }
        let entry = entries[row]
        switch entry.content {
        case .scalar(let scalar):
            guard item == 0, !scalar.value.isEmpty else { return nil }
            return replacing(scalar.range, with: scalar.prefix + "[]" + scalar.suffix)
        case .list(let items, let style):
            guard items.indices.contains(item) else { return nil }
            let current = items[item].range
            switch style {
            case .flow(let flow):
                if items.indices.contains(item + 1) {
                    return replacing(current.lowerBound..<items[item + 1].range.lowerBound, with: "")
                }
                if item > 0 {
                    return replacing(items[item - 1].range.upperBound..<current.upperBound, with: "")
                }
                let end = flow.trailingComma.map { draft.index(after: $0) } ?? current.upperBound
                return replacing(current.lowerBound..<end, with: "")
            case .block:
                let removed = removingLine(entry.group.continuation[item], through: current.upperBound)
                guard items.count == 1 else { return applying([removed]) }
                guard let value = Self.lineScalar(entry.group.first, context: .mapping) else { return nil }
                return applying([(value.range, value.prefix + "[]" + value.suffix), removed])
            }
        case .identity, .source:
            return nil
        }
    }

    package func replacingValue(for row: Int, with value: String) -> String? {
        guard entries.indices.contains(row), case .scalar(let scalar) = entries[row].content else { return nil }
        // A UUID in an owner's id field takes precedence over a previously assigned folioweft_id.
        if entries[row].name == "id", let historyID, let proposed = UUID(uuidString: value), proposed != historyID {
            return nil
        }
        // Another note has another ID. Only emptied, because a row that goes would take the focus from the field being typed in.
        if entries[row].name == "captured_with", !scalar.value.utf8.elementsEqual(value.utf8),
           let known = entries.first(where: { $0.name == "captured_with_id" }), case .scalar(let id) = known.content {
            let edits: [SourceEdit] = [(scalar.range, scalar.prefix + scalar.render(value) + scalar.suffix),
                                       (id.range, id.prefix + id.render("") + id.suffix)]
            return applying(edits.sorted { $0.range.lowerBound < $1.range.lowerBound })
        }
        return replacing(scalar, with: value)
    }

    package func replacingListItem(at item: Int, for row: Int, with value: String) -> String? {
        guard entries.indices.contains(row), case .list(let items, let style) = entries[row].content else { return nil }
        if item == 0, case .flow(let flow) = style, let emptyItem = flow.emptyItem { return replacing(emptyItem, with: value) }
        guard items.indices.contains(item) else { return nil }
        return replacing(items[item], with: value)
    }

    private func replacing(_ scalar: Scalar, with value: String) -> String {
        if scalar.value.utf8.elementsEqual(value.utf8) { return draft }
        return replacing(scalar.range, with: scalar.prefix + scalar.render(value) + scalar.suffix)
    }

    private func replacing(_ range: Range<String.Index>, with replacement: String) -> String {
        var updated = draft
        updated.replaceSubrange(range, with: replacement)
        return updated
    }

    private typealias SourceEdit = (range: Range<String.Index>, replacement: String)

    private func applying(_ edits: [SourceEdit]) -> String {
        var updated = ""
        var start = draft.startIndex
        for edit in edits {
            updated += draft[start..<edit.range.lowerBound]
            updated += edit.replacement
            start = edit.range.upperBound
        }
        updated += draft[start...]
        return updated
    }

    private func droppingEmptyHeader(after edits: [SourceEdit]) -> String? {
        guard let frontMatter else { return nil }
        var index = frontMatter.startIndex
        for edit in edits {
            guard edit.range.lowerBound == index, edit.replacement.isEmpty else { return nil }
            index = edit.range.upperBound
        }
        guard index == frontMatter.endIndex else { return nil }
        let closing = draft[index...].prefix { !$0.isNewline }
        let body = draft[closing.endIndex...].dropFirst()
        guard !Self.startsWithFrontMatterMarker(body) else { return nil }
        return replacing(Self.startAfterBOM(in: draft)..<body.startIndex, with: "")
    }

    private func removingLine(_ line: Substring, through valueEnd: String.Index) -> SourceEdit {
        let tail = line[valueEnd...]
        if tail.drop(while: Self.horizontalSpace).unicodeScalars.first == "#" {
            // An inline comment can stay in place as a comment-only line.
            let start = line.drop(while: Self.horizontalSpace).startIndex
            let end = Self.trimTrailingSpace(line[..<valueEnd]).endIndex
            return (start..<end, "")
        }
        let end = line.endIndex == draft.endIndex ? line.endIndex : draft.index(after: line.endIndex)
        return (line.startIndex..<end, "")
    }

    private static func startAfterBOM(in markdown: String) -> String.Index {
        markdown.first == "\u{FEFF}" ? markdown.index(after: markdown.startIndex) : markdown.startIndex
    }

    private static func startsWithFrontMatterMarker(_ markdown: Substring) -> Bool {
        let content = markdown.first == "\u{FEFF}" ? markdown.dropFirst() : markdown
        let firstLine = content.prefix { !$0.isNewline }
        let marker = trimTrailingSpace(firstLine)
        return marker == "---" || marker.hasPrefix("--- #") || marker.hasPrefix("---\t#")
    }

    private static func isYAMLNewline(_ character: Character) -> Bool {
        character == "\n" || character == "\r\n" || character == "\r"
    }

    private static func hasYAMLDelimiters(_ frontMatter: Substring) -> Bool {
        let markdown = frontMatter.base
        let closing = markdown[frontMatter.endIndex...].prefix { !$0.isNewline }
        return markdown[..<frontMatter.startIndex].last.map(isYAMLNewline) == true
            && closing == "---"
            && (markdown[closing.endIndex...].first.map(isYAMLNewline) ?? true)
            && !frontMatter.contains { $0.isNewline && !isYAMLNewline($0) }
    }

    static func isSingleLine(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0 == "\t" || needsEscape($0) }
    }

    private static func renderText(_ value: String, in context: Scalar.Context) -> String {
        // Limit new plain tokens to text that stays a string across YAML readers.
        // This excludes document markers, numeric spellings and timestamps.
        guard value.unicodeScalars.first?.properties.isAlphabetic == true,
              !isImplicitType(value), !["y", "n"].contains(value.lowercased()),
              context != .flowList || !value.contains(":"),
              isPlain(value, inFlow: context == .flowList) else { return doubleQuoted(value) }
        return value
    }

    private struct Scalar {
        enum Style { case plain, singleQuoted, doubleQuoted }
        enum Context { case mapping, blockList, flowList }

        var value: String
        let range: Range<String.Index>
        let style: Style
        let context: Context
        var prefix = ""
        var suffix = ""

        func render(_ value: String) -> String {
            let listString = context != .mapping && EditableProperties.isImplicitType(value)
                && !EditableProperties.isImplicitType(self.value)
            // Some YAML readers only allow an unquoted colon in block values.
            let flowColon = context == .flowList && value.unicodeScalars.contains(":")
            if style == .plain, (value.isEmpty && context == .mapping
                || !listString && !flowColon && EditableProperties.isPlain(value, inFlow: context == .flowList)) {
                return value
            }
            if style == .singleQuoted, EditableProperties.separates("'", from: value),
               !value.unicodeScalars.contains(where: EditableProperties.needsEscape),
               !value.contains(where: { $0 != "'" && $0.unicodeScalars.contains("'") }) {
                return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
            }
            return EditableProperties.doubleQuoted(value)
        }
    }

    private struct FlowList {
        let close: String.Index
        let trailingComma: String.Index?
        let emptyItem: Scalar?
    }

    private enum ListStyle {
        case flow(FlowList)
        case block
    }

    private enum Content {
        case scalar(Scalar)
        case identity(String)
        case list([Scalar], ListStyle)
        case source(String)

        var value: Value {
            switch self {
            case .scalar(let scalar): .scalar(scalar.value)
            case .identity(let id): .identity(id)
            case .list(let items, _): .list(items.map(\.value))
            case .source(let raw): .source(raw)
            }
        }

        var isEditable: Bool {
            switch self {
            case .scalar, .list: true
            case .identity, .source: false
            }
        }
    }

    private struct Entry {
        let group: Group
        let content: Content

        var name: String? { group.name }
    }

    private struct Group {
        let name: String?
        let line: Substring
        let first: Substring
        var continuation: [Substring] = []

        var source: Content {
            let end = continuation.last?.endIndex ?? first.endIndex
            let raw = first.base[first.startIndex..<end].drop(while: EditableProperties.horizontalSpace)
            return .source(String(raw))
        }
    }

    private static func groups(in frontMatter: Substring) -> ([Group], complete: Bool) {
        var groups: [Group] = []
        var flow = FlowContinuation()
        var blockIndent: Int?
        for line in frontMatter.split(whereSeparator: \.isNewline) {
            let content = line.drop(while: horizontalSpace)
            let indent = line.distance(from: line.startIndex, to: content.startIndex)
            if flow.isOpen {
                groups[groups.count - 1].continuation.append(line)
                flow.scan(content)
                continue
            }
            if content.isEmpty { continue }
            if let blockIndent, indent > blockIndent {
                groups[groups.count - 1].continuation.append(line)
                continue
            }
            if content.unicodeScalars.first == "#" { continue }
            blockIndent = nil

            let token: Substring
            if let (key, value) = mapping(line) {
                groups.append(Group(name: key, line: line, first: value))
                token = nodeToken(in: value)
            } else {
                if !groups.isEmpty, indent > 0 || sequenceItem(in: content) != nil {
                    groups[groups.count - 1].continuation.append(line)
                } else {
                    groups.append(Group(name: nil, line: line, first: line))
                }
                token = nodeToken(in: content)
            }
            if token.first == "|" || token.first == ">" {
                blockIndent = indent
            } else {
                flow.scan(token)
            }
        }
        return (groups, !flow.isOpen)
    }

    private static func entry(for group: Group, historyID: UUID?) -> Entry {
        let content = parsedContent(in: group) ?? group.source
        if let historyID, group.name == "captured_at", case .scalar(let scalar) = content {
            let metadata = NoteDocument.captureMetadata(in: group.first.base)
            if metadata.id == historyID, metadata.isPassage {
                return Entry(group: group, content: .identity(scalar.value))
            }
        }
        if let historyID, group.name == "id" || group.name == "folioweft_id",
           case .scalar(let scalar) = content, UUID(uuidString: scalar.value) == historyID {
            return Entry(group: group, content: .identity(scalar.value))
        }
        return Entry(group: group, content: content)
    }

    private static func parsedContent(in group: Group) -> Content? {
        guard let name = group.name, name != "reasoning", name != "capture_kind", name != "<<" else { return nil }
        if group.continuation.isEmpty, let list = flowList(group.first) { return list }
        guard var scalar = lineScalar(group.first, context: .mapping) else { return nil }
        if group.continuation.isEmpty {
            if name.lowercased() == "tags", scalar.style == .plain, ["null", "~"].contains(scalar.value.lowercased()) {
                scalar.value = ""
            }
            return .scalar(scalar)
        }
        if scalar.range.isEmpty, let items = blockList(group.continuation) {
            return .list(items, .block)
        }
        return nil
    }

    // A block mapping separator has either separation whitespace or end of line after it.
    private static var propertyLine: Regex<(Substring, Substring, Substring)> {
        #/^("(?:\\.|[^"\\])*"|'(?:''|[^'])*'|[^\s#?{\["'!&*\]},%@`].*?):(?=[ \t]|$)(.*)$/#
    }

    private static var quotedToken: Regex<(Substring, Substring)> {
        #/^("(?:\\.|[^"\\])*"|'(?:''|[^'])*')/#
    }

    private static func mapping(_ line: Substring) -> (String, Substring)? {
        guard sequenceItem(in: line) == nil, let match = line.wholeMatch(of: propertyLine) else { return nil }
        let key = String(trimTrailingSpace(match.output.1))
        if let quote = key.first, quote == "'" || quote == "\"" {
            guard let decoded = decodeQuoted(key[...]) else { return nil }
            return (decoded.value, match.output.2)
        }
        guard isPlain(key, inFlow: false) else { return nil }
        return (key, match.output.2)
    }

    private static func lineScalar(_ line: Substring, context: Scalar.Context) -> Scalar? {
        let content = line.drop(while: horizontalSpace)
        let token: Substring
        if let quote = content.first, quote == "'" || quote == "\"" {
            guard let match = content.prefixMatch(of: quotedToken),
                  allowsComment(content[match.output.1.endIndex...]) else { return nil }
            token = match.output.1
        } else {
            token = trimTrailingSpace(beforeComment(content))
        }
        let hasComment = content.unicodeScalars.first == "#"
        if token.isEmpty, hasComment, line.distance(from: line.startIndex, to: content.startIndex) > 1 {
            // Reuse existing separation on both sides when a comment is already spaced.
            let insertion = line.index(before: content.startIndex)
            return scalar(line[insertion..<insertion], context: context)
        }
        guard var scalar = scalar(token, context: context) else { return nil }
        if token.isEmpty {
            if line.isEmpty { scalar.prefix = " " }
            if hasComment { scalar.suffix = " " }
        }
        return scalar
    }

    private static func scalar(_ token: Substring, context: Scalar.Context) -> Scalar? {
        let range = token.startIndex..<token.endIndex
        if let decoded = decodeQuoted(token) {
            return Scalar(value: decoded.value, range: range, style: decoded.style, context: context)
        }
        guard (token.isEmpty && context != .flowList) || isPlain(String(token), inFlow: context == .flowList)
        else { return nil }
        return Scalar(value: String(token), range: range, style: .plain, context: context)
    }

    private static func flowList(_ line: Substring) -> Content? {
        let content = line.drop(while: horizontalSpace)
        guard content.first == "[" else { return nil }
        var remainder = content.dropFirst().drop(while: horizontalSpace)
        if remainder.first == "]", allowsComment(remainder.dropFirst()) {
            let offset = content.index(after: content.startIndex)
            let firstItem = Scalar(value: "", range: offset..<offset, style: .plain, context: .flowList)
            return .list([], .flow(FlowList(close: remainder.startIndex, trailingComma: nil, emptyItem: firstItem)))
        }
        var items: [Scalar] = []
        var trailingComma: String.Index?
        while remainder.first != "]" {
            let token: Substring
            if let quote = remainder.first, quote == "'" || quote == "\"" {
                guard let match = remainder.prefixMatch(of: quotedToken) else { return nil }
                token = match.output.1
            } else {
                token = trimTrailingSpace(remainder.prefix { $0 != "," && $0 != "]" })
            }
            guard let item = scalar(token, context: .flowList) else { return nil }
            items.append(item)
            remainder = remainder[token.endIndex...].drop(while: horizontalSpace)
            if remainder.first == "]" { break }
            guard remainder.first == "," else { return nil }
            let comma = remainder.startIndex
            remainder = remainder.dropFirst().drop(while: horizontalSpace)
            if remainder.first == "]" { trailingComma = comma }
        }
        guard allowsComment(remainder.dropFirst()) else { return nil }
        return .list(items, .flow(FlowList(close: remainder.startIndex, trailingComma: trailingComma, emptyItem: nil)))
    }

    private static func blockList(_ lines: [Substring]) -> [Scalar]? {
        var indent: Int?
        var items: [Scalar] = []
        for line in lines {
            let node = line.drop(while: horizontalSpace)
            let depth = line.distance(from: line.startIndex, to: node.startIndex)
            guard (indent ?? depth) == depth, !line[..<node.startIndex].contains("\t"),
                  let item = sequenceItem(in: node), let parsed = lineScalar(item, context: .blockList) else { return nil }
            indent = depth
            items.append(parsed)
        }
        return items
    }

    private static func sequenceItem(in node: Substring) -> Substring? {
        guard node.first == "-" else { return nil }
        let tail = node.dropFirst()
        return tail.first.map(horizontalSpace) != false ? tail : nil
    }

    private static func horizontalSpace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    private static func trimTrailingSpace(_ text: Substring) -> Substring {
        guard let last = text.lastIndex(where: { !horizontalSpace($0) }) else { return text.prefix(0) }
        return text[...last]
    }

    private static func allowsComment(_ tail: Substring) -> Bool {
        if tail.isEmpty { return true }
        guard let first = tail.first, horizontalSpace(first) else { return false }
        let remainder = tail.drop(while: horizontalSpace)
        return remainder.isEmpty || remainder.unicodeScalars.first == "#"
    }

    private static func beforeComment(_ text: Substring) -> Substring {
        var atSeparator = true
        for index in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[index]
            if atSeparator, scalar == "#" { return text[..<index] }
            atSeparator = scalar == " " || scalar == "\t"
        }
        return text
    }

    private static func isPlain(_ value: String, inFlow: Bool) -> Bool {
        let scalars = value.unicodeScalars
        guard let first = scalars.first, let last = scalars.last,
              first != " ", first != "\t", last != " ", last != "\t", separates(" ", from: value),
              !",[]{}#&*!|>'\"%@`".unicodeScalars.contains(first),
              !value.unicodeScalars.contains(where: needsEscape),
              beforeComment(value[...]).endIndex == value.endIndex else { return false }
        if "-?:".unicodeScalars.contains(first),
           scalars.dropFirst().first.map({ $0 == " " || $0 == "\t" }) != false { return false }
        if inFlow, first == "?" || first == ":" || scalars.contains(where: { ",[]{}".unicodeScalars.contains($0) }) {
            return false
        }
        return last != ":" && !zip(scalars, scalars.dropFirst()).contains {
            $0.0 == ":" && ($0.1 == " " || $0.1 == "\t")
        }
    }

    private static func separates(_ delimiter: Character, from value: String) -> Bool {
        let wrapped = String(delimiter) + value + String(delimiter)
        return wrapped.first == delimiter && wrapped.last == delimiter
    }

    private static func isImplicitType(_ value: String) -> Bool {
        ["null", "~", "true", "false", "yes", "no", "on", "off", ".inf", "-.inf", "+.inf", ".nan"].contains(value.lowercased())
            || Double(value) != nil
    }

    private static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 && scalar != "\t"
            || (0x7f...0x9f).contains(scalar.value) || [0x2028, 0x2029, 0xfeff, 0xfffe, 0xffff].contains(scalar.value)
    }

    private static func doubleQuoted(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if needsEscape(scalar) || !scalar.isASCII && !separates("\"", from: String(scalar)) {
                    let format = scalar.value > 0xffff ? "\\U%08X" : "\\u%04X"
                    result += String(format: format, scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    private static func decodeQuoted(_ token: Substring) -> (value: String, style: Scalar.Style)? {
        guard token.count >= 2 else { return nil }
        switch token.first {
        case "'":
            guard token.last == "'" else { return nil }
            return (token.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'"), .singleQuoted)
        case "\"":
            guard let value = decodeDoubleQuoted(token) else { return nil }
            return (value, .doubleQuoted)
        default:
            return nil
        }
    }

    private static let yamlEscapes: [Unicode.Scalar: Unicode.Scalar] = [
        "0": "\u{0000}", "a": "\u{0007}", "b": "\u{0008}", "t": "\t", "n": "\n",
        "v": "\u{000B}", "f": "\u{000C}", "r": "\r", "e": "\u{001B}", " ": " ", "\t": "\t",
        "\"": "\"", "/": "/", "\\": "\\", "N": "\u{0085}", "_": "\u{00A0}",
        "L": "\u{2028}", "P": "\u{2029}",
    ]

    private static func decodeDoubleQuoted(_ token: Substring) -> String? {
        guard token.last == "\"" else { return nil }
        if let json = try? JSONDecoder().decode(String.self, from: Data(token.utf8)) { return json }

        var remainder = token.unicodeScalars.dropFirst().dropLast()
        var result = String.UnicodeScalarView()
        while let first = remainder.popFirst() {
            if first != "\\" {
                result.append(first)
                continue
            }
            guard let escape = remainder.popFirst() else { return nil }
            if let scalar = yamlEscapes[escape] {
                result.append(scalar)
            } else {
                let count = switch escape {
                case "x": 2
                case "u": 4
                case "U": 8
                default: 0
                }
                let digits = remainder.prefix(count)
                guard count > 0, digits.count == count,
                      digits.allSatisfy({ "0123456789abcdefABCDEF".unicodeScalars.contains($0) }),
                      let value = UInt32(String(digits), radix: 16),
                      let scalar = Unicode.Scalar(value) else { return nil }
                result.append(scalar)
                remainder = remainder.dropFirst(count)
            }
        }
        return String(result)
    }

    /// Find a node after a block indicator, key, tag or anchor. This matters when
    /// a quoted scalar or flow collection continues at the root indentation.
    private static func nodeToken(in line: Substring) -> Substring {
        var token = line.drop(while: horizontalSpace)
        while let first = token.first {
            if let (_, value) = mapping(token) {
                token = value.drop(while: horizontalSpace)
            } else if "-?:".contains(first), token.dropFirst().first.map(horizontalSpace) == true {
                token = token.dropFirst().drop(while: horizontalSpace)
            } else if first == "!" || first == "&" {
                token = token.drop(while: { !horizontalSpace($0) }).drop(while: horizontalSpace)
            } else {
                break
            }
        }
        return token
    }

    private struct FlowContinuation {
        private var closers: [Character] = []
        var isOpen: Bool { !closers.isEmpty }

        mutating func scan(_ text: Substring) {
            if !isOpen, text.first.map({ !"[{'\"".contains($0) }) != false { return }
            var index = text.startIndex
            var separated = true
            var startsNode = true
            var quotedNodeEnded = false
            while index < text.endIndex {
                let character = text[index]
                let next = text.index(after: index)
                let following = next < text.endIndex ? text[next] : nil
                if let quote = closers.last, quote == "\"" || quote == "'" {
                    if let following, quote == "\"" && character == "\\" || quote == "'" && character == "'" && following == "'" {
                        index = text.index(after: next)
                        continue
                    }
                    if character == quote {
                        closers.removeLast()
                        if !isOpen { return }
                        quotedNodeEnded = true
                    }
                } else {
                    if character.unicodeScalars.first == "#", separated { return }
                    if startsNode, character == "!" || character == "&" {
                        index = afterNodeProperty(text[index...])
                        separated = false
                        continue
                    }
                    if character == closers.last {
                        closers.removeLast()
                        if !isOpen { return }
                    } else if character == "[" || character == "{" {
                        closers.append(character == "[" ? "]" : "}")
                        startsNode = true
                    } else if startsNode, character == "'" || character == "\"" {
                        closers.append(character)
                        startsNode = false
                    } else if character == "," || character == ":" && (quotedNodeEnded || following.map(horizontalSpace) != false) {
                        startsNode = true
                    } else if !horizontalSpace(character) {
                        startsNode = false
                    }
                    if !horizontalSpace(character) { quotedNodeEnded = false }
                }
                separated = horizontalSpace(character)
                index = next
            }
        }

        private func afterNodeProperty(_ text: Substring) -> String.Index {
            if text.hasPrefix("!<") {
                return text.firstIndex(of: ">").map { text.index(after: $0) } ?? text.endIndex
            }
            return text.dropFirst().firstIndex { horizontalSpace($0) || ",[]{}".contains($0) } ?? text.endIndex
        }
    }
}
