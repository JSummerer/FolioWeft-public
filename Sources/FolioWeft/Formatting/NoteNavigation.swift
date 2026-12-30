import Foundation

/// Locations belong to one displayed draft. Find never searches hidden text,
/// while the outline and inbound fragments use actual Markdown line markers.
struct NoteNavigation: Identifiable {
    struct Result: Equatable {
        let range: NSRange
        var level: Int?
    }

    let id = UUID()
    let tab: UUID
    let projection: MarkdownProjection
    let sourceMode: Bool
    let caret: Int

    private static let titles = try! NSRegularExpression(
        pattern: #"^ {0,3}(#{1,6})[ \t]+(.+)$"#,
        options: .anchorsMatchLines)
    private static let blockIDs = try! NSRegularExpression(
        pattern: #"(?:^|[ \t])(\^[a-zA-Z0-9-]+)[ \t]*$"#, options: .anchorsMatchLines)

    static func headings(in projection: MarkdownProjection) -> [Result] {
        guard let syntax = projection.syntax else { return [] }
        return sourceHeadings(in: syntax).map { Result(range: projection.visibleRange(for: $0.range), level: $0.level) }
    }

    private static func sourceHeadings(in syntax: MarkdownSyntax) -> [Result] {
        let source = syntax.document.markdown
        let text = source as NSString
        let body = NSRange(location: syntax.bodyStart, length: source.utf16.count - syntax.bodyStart)
        return titles.matches(in: source, range: body).compactMap { match in
            guard !syntax.fences.contains(match.range.location) else { return nil }
            let title = match.range(at: 2)
            let raw = text.substring(with: title)
            // Closing hashes require whitespace. Preserve e.g. a heading about C#.
            let trimmed = raw.drop(while: { $0 == " " || $0 == "\t" })
            let last = trimmed.lastIndex(where: { $0 != " " && $0 != "\t" })
            guard let last else { return nil }
            var name = trimmed[...last]
            if name.last == "#" {
                guard let end = name.lastIndex(where: { $0 != "#" }) else { return nil }
                if name[end] == " " || name[end] == "\t" {
                    guard let end = name[...end].lastIndex(where: { $0 != " " && $0 != "\t" }) else { return nil }
                    name = name[...end]
                }
            }
            let length = name.utf16.count
            guard length > 0 else { return nil }
            return Result(range: NSRange(location: title.location, length: length), level: match.range(at: 1).length)
        }
    }

    private struct Heading {
        let range: NSRange
        let raw, preview, title: String

        // Existing links can use either editor's spelling. Count each heading only once.
        var keys: Set<String> {
            Set([raw, preview, title].map { $0.folding(options: .caseInsensitive, locale: nil) })
        }
    }

    private static func namedHeadings(in syntax: MarkdownSyntax) -> [Heading] {
        let view = MarkdownProjection(syntax, sourceMode: false)
        let source = view.source as NSString, visible = view.visible as NSString
        return sourceHeadings(in: syntax).map { heading in
            let range = heading.range
            let displayed = view.visibleRange(for: range)
            let preview = visible.substring(with: displayed)
            let title = NSMutableString(string: preview)
            let spans = MarkdownSelection.overlapping(syntax.inline, with: range) { $0.range }
            // Nested styles close inside out. Delete parsed delimiters from right to left.
            let marks = spans.filter { range.encloses($0.range) }.flatMap { [$0.opening, $0.closing] }
            for mark in marks.sorted(by: { $0.location > $1.location }) {
                let offset = view.visibleRange(for: mark).location - displayed.location
                title.deleteCharacters(in: NSRange(location: offset, length: mark.length))
            }
            return Heading(range: range, raw: source.substring(with: range), preview: preview, title: title as String)
        }
    }

    static func linkableHeadings(in syntax: MarkdownSyntax) -> [String] {
        let headings = namedHeadings(in: syntax)
        let counts = Dictionary(grouping: headings.flatMap(\.keys), by: { $0 })
        return headings.compactMap { heading in
            let title = heading.title
            guard counts[title.folding(options: .caseInsensitive, locale: nil)]?.count == 1,
                  !heading.raw.contains("["), !title.isEmpty, !title.hasPrefix("^"),
                  !title.contains(where: { "[]|#*~\u{60}".contains($0) }),
                  MarkdownLinkTarget.heading(title).address(.wiki, from: syntax.document.path) != nil else { return nil }
            return title
        }
    }

    /// Reject ambiguous targets rather than silently landing at another passage.
    static func anchor(_ fragment: String, in projection: MarkdownProjection) -> NSRange? {
        guard let syntax = projection.syntax, !fragment.isEmpty else { return nil }
        if fragment.first == "^" {
            let text = projection.source
            let original = text as NSString
            let scope = NSRange(location: syntax.bodyStart, length: text.utf16.count - syntax.bodyStart)
            let matches = blockIDs.matches(in: text, range: scope).compactMap { match -> NSRange? in
                let range = match.range(at: 1)
                guard !syntax.fences.contains(range.location),
                      original.substring(with: range) == fragment else { return nil }
                let line = original.lineRange(for: range)
                let block = MarkdownBlock(original.substring(with: line),
                                          indentedListText: syntax.indentedListText.contains(line.location))
                guard !block.isIndentedCode else { return nil }
                return projection.visibleRange(for: range)
            }
            return matches.count == 1 ? matches[0] : nil
        }
        let key = fragment.folding(options: .caseInsensitive, locale: nil)
        let matches = namedHeadings(in: syntax).filter { $0.keys.contains(key) }
        return matches.count == 1 ? projection.visibleRange(for: matches[0].range) : nil
    }

    func results(_ query: String) -> [Result] {
        if query.isEmpty { return Self.headings(in: projection) }
        let text = projection.visible as NSString
        var found: [Result] = []
        let literal = NSRegularExpression.escapedPattern(for: query)
        guard let search = try? NSRegularExpression(pattern: literal, options: .caseInsensitive) else { return [] }
        search.enumerateMatches(in: projection.visible, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            if let range = match?.range, range.length > 0, range.valid(inUTF16: text) {
                found.append(Result(range: range))
            }
        }
        return found
    }

    func snippet(_ item: Result) -> (String, String, String) {
        let text = projection.visible as NSString
        let hit = item.range
        let match = text.substring(with: hit)
        if item.level != nil { return ("", match, "") }
        let line = text.lineRange(for: hit)
        let start = max(line.location, hit.location - 18)
        let prefix = NSRange(location: start, length: hit.location - start)
        let end = NSMaxRange(hit)
        let suffix = NSRange(location: end, length: min(70, NSMaxRange(line) - end))
        var left = prefix.length == 0 ? "" : text.substring(with: text.rangeOfComposedCharacterSequences(for: prefix))
        if start > line.location {
            left = "…" + left.drop(while: { !$0.isWhitespace })
        }
        let right = suffix.length == 0 ? "" : text.substring(with: text.rangeOfComposedCharacterSequences(for: suffix))
            .trimmingCharacters(in: .newlines)
        return (left, match, right)
    }
}
