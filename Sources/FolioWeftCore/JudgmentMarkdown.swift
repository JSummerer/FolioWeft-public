import Foundation

extension NoteDocument {
    /// Use the same structural checks as Properties and the same scalar spans
    /// as link repair. Leave comments, unrelated YAML and the body byte-exact.
    func settingJudgment(_ kind: NoteMetadata.ReasoningKind?, to target: VaultPath) throws -> Data {
        let properties = EditableProperties(markdown: markdown, frontMatter: frontMatter)
        let declaresList = properties.rows.contains { $0.name?.lowercased() == "reasoning" }
        guard properties.canAddProperty, declaresList == !reasoningSpans.isEmpty,
              !managedFieldIssues(concept: nil).contains(where: { $0.reason == .malformedReasoning }),
              Set(metadata.reasoning.map(\.target)).count == reasoningSpans.count else { throw JudgmentError.ambiguous }

        let match = reasoningSpans.first { VaultPath($0.destination) == target }
        var result = markdown
        if let match, let kind {
            let line = markdown.lineRange(for: match.range)
            guard let token = markdown[line.lowerBound..<match.range.lowerBound].range(of: match.kind.rawValue)
            else { throw JudgmentError.ambiguous }
            result.replaceSubrange(token, with: kind.rawValue)
        } else if let kind {
            let newline = markdown.first(where: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }).map(String.init) ?? "\n"
            let path = try Self.quoteFrontMatterScalar(target.value, formatting: .withoutEscapingSlashes)
            let item = "- \(kind.rawValue): \(path)" + newline
            if let last = reasoningSpans.last {
                let line = markdown.lineRange(for: last.range)
                let indent = markdown[line].prefix { $0 == " " }
                result.insert(contentsOf: indent + item, at: line.upperBound)
            } else {
                let list = "reasoning:" + newline + "  " + item
                if let frontMatter {
                    result.insert(contentsOf: list, at: frontMatter.endIndex)
                } else {
                    let start = markdown.first == "\u{FEFF}" ? markdown.index(after: markdown.startIndex) : markdown.startIndex
                    result.insert(contentsOf: "---" + newline + list + "---" + newline, at: start)
                }
            }
        } else if let match, let frontMatter {
            let item = markdown.lineRange(for: match.range)
            let itemRemoval = removal(in: item, through: match.range.upperBound)
            result.removeSubrange(itemRemoval)
            if reasoningSpans.count == 1 {
                guard let header = frontMatter.split(whereSeparator: \.isNewline).first(where: {
                    $0.first?.isWhitespace == false
                        && $0.prefix(while: { $0 != ":" }).trimmingCharacters(in: .whitespaces) == "reasoning"
                }), let colon = header.firstIndex(of: ":") else { throw JudgmentError.ambiguous }
                let line = markdown.lineRange(for: header.startIndex..<header.endIndex)
                let removal = removal(in: line, through: markdown.index(after: colon))
                // Keep the delimiters if removing them could expose a second
                // YAML block, as in a Quick Capture containing pasted Markdown.
                if removal == line, line.lowerBound == frontMatter.startIndex, line.upperBound == item.lowerBound,
                   item.upperBound == frontMatter.endIndex, itemRemoval == item,
                   !body.hasPrefix("---"), !body.hasPrefix("\u{FEFF}---") {
                    result = (markdown.first == "\u{FEFF}" ? "\u{FEFF}" : "") + body
                } else {
                    result.removeSubrange(removal)
                }
            }
        } else {
            throw JudgmentError.ambiguous
        }

        let bytes = Data(result.utf8)
        let checked = try NoteDocument(path: path, bytes: bytes)
        var expected = metadata.reasoning.filter { $0.target != target }
        if let kind { expected.append(.init(kind: kind, target: target)) }
        let priorBody = frontMatter == nil && markdown.first == "\u{FEFF}" ? body.dropFirst() : body
        let newBody = checked.frontMatter == nil && checked.markdown.first == "\u{FEFF}" ? checked.body.dropFirst() : checked.body
        guard newBody.utf8.elementsEqual(priorBody.utf8),
              checked.metadata.reasoning.sorted(by: { $0.target < $1.target }) == expected.sorted(by: { $0.target < $1.target }),
              !checked.managedFieldIssues(concept: nil).contains(where: { $0.reason == .malformedReasoning })
        else { throw JudgmentError.ambiguous }
        return bytes
    }

    private func removal(in line: Range<String.Index>, through end: String.Index) -> Range<String.Index> {
        guard markdown[end..<line.upperBound].contains("#") else { return line }
        return markdown[line].drop(while: { $0.isWhitespace }).startIndex..<end
    }
}
