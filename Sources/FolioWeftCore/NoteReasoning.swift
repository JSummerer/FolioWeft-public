import Foundation

extension NoteDocument {
    /// Compare the declared fields with what the two parsers actually kept.
    /// Every non-comment child of reasoning must have produced one scalar
    /// on that line. Valid sibling assertions keep their original meaning.
    func managedFieldIssues(concept: ConceptDefinition?) -> [IndexIssue] {
        guard let header = frontMatter, header.contains("reasoning") || header.contains("folioweft_concept")
        else { return [] }
        var reasoningKeys = 0
        var reasoningLines = 0
        var inReasoning = false
        var declaresConcept = false
        for line in header.split(whereSeparator: \.isNewline) {
            let content = line.drop(while: \.isWhitespace)
            guard !content.isEmpty, content.first != "#" else { continue }
            if line.startIndex != content.startIndex {
                if inReasoning { reasoningLines += 1 }
                continue
            }
            inReasoning = false
            guard let colon = line.firstIndex(of: ":") else { continue }
            switch line[..<colon].trimmingCharacters(in: .whitespaces) {
            case "reasoning":
                reasoningKeys += 1
                inReasoning = true
            case "folioweft_concept": declaresConcept = true
            default: break
            }
        }
        var issues = [IndexIssue]()
        if reasoningKeys > 0, reasoningKeys != 1 || reasoningLines == 0 || reasoningLines != reasoningSpans.count
            || reasoningSpans.contains(where: {
                VaultPath($0.destination)?.isMetadata != false || !NoteRelationshipResolver.hasMarkdownExtension($0.destination)
            }) {
            issues.append(.init(path: path, reason: .malformedReasoning, destination: "reasoning", origin: .frontMatter))
        }
        if declaresConcept && concept == nil {
            issues.append(.init(path: path, reason: .malformedConcept, destination: "folioweft_concept", origin: .frontMatter))
        }
        return issues
    }
}

/// One scalar in the reserved, top-level reasoning list. The range excludes comments and padding.
struct NoteReasoningSpan: Sendable {
    let kind: NoteMetadata.ReasoningKind
    let destination: String
    let range: Range<String.Index>
    private let style: Style

    private enum Style { case plain, singleQuoted, doubleQuoted }

    private static let quotedScalar = try! NSRegularExpression(
        pattern: #"^(?:"(?:\\.|[^"\\])*"|'(?:''|[^'])*')"#
    )

    static func parse(_ lines: ArraySlice<Substring>) -> [Self] {
        var found = false
        var inReasoning = false
        var indent: Int?
        var pending: Self?
        var result: [Self] = []
        for line in lines {
            let content = line.drop(while: { $0 == " " || $0 == "\t" })
            guard !content.isEmpty, content.first != "#" else { continue }
            if content.startIndex == line.startIndex {
                if let pending { result.append(pending) }
                pending = nil
                inReasoning = false
                guard let colon = line.firstIndex(of: ":"),
                      line[..<colon].trimmingCharacters(in: .whitespaces) == "reasoning" else { continue }
                guard !found else { return [] }
                found = true
                let value = line[line.index(after: colon)...]
                inReasoning = value.isEmpty || startsCommentOrIsBlank(value)
                continue
            }
            guard inReasoning else { continue }
            let padding = line[..<content.startIndex]
            guard !padding.contains("\t") else {
                pending = nil
                continue
            }
            if indent == nil {
                guard content.hasPrefix("- ") else { break }
                indent = padding.count
            }
            guard padding.count == indent, content.hasPrefix("- ") else {
                // Nested or multi-line items fall outside the reserved single-pair format.
                pending = nil
                continue
            }
            if let pending { result.append(pending) }
            pending = entry(content.dropFirst(2))
        }
        if let pending { result.append(pending) }
        return result
    }

    func replacingDestination(with target: VaultPath) throws -> String {
        let value = target.value
        if value.contains(where: \.isNewline) {
            return try NoteDocument.quoteFrontMatterScalar(value, formatting: .withoutEscapingSlashes)
        }
        switch style {
        case .plain where Self.isPlain(value):
            return value
        case .singleQuoted:
            return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        case .plain, .doubleQuoted:
            return try NoteDocument.quoteFrontMatterScalar(value, formatting: .withoutEscapingSlashes)
        }
    }

    private static func entry(_ line: Substring) -> Self? {
        guard let colon = line.firstIndex(of: ":"),
              let kind = NoteMetadata.ReasoningKind(rawValue: line[..<colon].trimmingCharacters(in: .whitespaces)),
              let first = line[line.index(after: colon)...].first, first == " " || first == "\t" else { return nil }
        let raw = line[line.index(after: colon)...].drop(while: { $0.isWhitespace })
        guard let first = raw.first else { return nil }
        if first == "'" || first == "\"" {
            let string = String(raw)
            guard let match = quotedScalar.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
                  let range = Range(match.range, in: string) else { return nil }
            let token = string[range]
            let end = raw.index(raw.startIndex, offsetBy: token.count)
            let rest = raw[end...]
            guard rest.isEmpty || startsCommentOrIsBlank(rest) else { return nil }
            let decoded = NoteDocument.unquoteFrontMatterScalar(String(token))
            guard first == "'" || decoded != token else { return nil }
            return Self(kind: kind, destination: decoded, range: raw.startIndex..<end,
                        style: first == "'" ? .singleQuoted : .doubleQuoted)
        }
        let comment = raw.indices.first { index in
            raw[index] == "#" && (index == raw.startIndex || raw[raw.index(before: index)].isWhitespace)
        } ?? raw.endIndex
        let scalar = raw[..<comment]
        guard let last = scalar.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let range = raw.startIndex..<raw.index(after: last)
        let destination = String(raw[range])
        guard isPlain(destination) else { return nil }
        return Self(kind: kind, destination: destination, range: range, style: .plain)
    }

    private static func startsCommentOrIsBlank(_ rest: Substring) -> Bool {
        guard rest.first?.isWhitespace == true else { return false }
        let content = rest.drop(while: { $0.isWhitespace })
        return content.isEmpty || content.first == "#"
    }

    private static func isPlain(_ value: String) -> Bool {
        guard let first = value.first, !"[]{}#&*!|>'\"%@`".contains(first),
              !value.hasPrefix("- "), !value.hasPrefix("? "), !value.hasPrefix(": "),
              value.last?.isWhitespace == false, !first.isWhitespace, value.last != ":" else { return false }
        return value.indices.allSatisfy { index in
            let next = value.index(after: index)
            if value[index] == ":", next < value.endIndex, value[next].isWhitespace { return false }
            if value[index] == "#", index != value.startIndex, value[value.index(before: index)].isWhitespace {
                return false
            }
            return true
        }
    }
}
