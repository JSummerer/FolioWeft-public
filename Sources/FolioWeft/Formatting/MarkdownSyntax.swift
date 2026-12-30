import FolioWeftCore
import Foundation

/// A read-only view over the note parser's source ranges. Link labels and
/// destinations are opaque to the emphasis scanner, even with punctuation.
struct MarkdownSyntax {
    let document: NoteDocument
    let links: [NoteDocument.EditorLink]
    let wikiLinks: [NSRange]
    let protectedLinks: [NSRange]
    let fences: IndexSet
    let blocks: [NoteDocument.EditorFence]
    let indentedListText: IndexSet
    let inline: [InlineSpan]
    let multilineCode: IndexSet
    let passageEnd: Int?
    let bodyStart: Int

    init(_ document: NoteDocument) {
        self.document = document
        bodyStart = document.body.startIndex.utf16Offset(in: document.markdown)
        passageEnd = document.passageEnd
        links = document.editorLinks
        wikiLinks = document.editorWikiLinks
        let text = document.markdown as NSString
        let ordinary = links.map { link in
            let range = link.markup
            return MarkdownProjection.isImage(range, in: text)
                ? NSRange(location: range.location - 1, length: range.length + 1) : range
        }
        protectedLinks = wikiLinks.isEmpty ? ordinary : (ordinary + wikiLinks).sorted { $0.location < $1.location }
        let parsed = document.editorBlocks
        blocks = parsed.fences
        indentedListText = parsed.indentedListText
        var fenced = IndexSet()
        for block in blocks {
            // Line enumeration omits the empty line after a trailing newline.
            // At EOF the caret still belongs to an unfinished block.
            let openAtEnd = !block.closed && NSMaxRange(text.lineRange(for: block.end)) == text.length
            let end = openAtEnd ? text.length : NSMaxRange(block.end)
            fenced.insert(integersIn: block.opening.location...end)
        }
        fences = fenced
        let scan = InlineSpan.scan(document, skipping: protectedLinks, fences: fences, indentedListText: indentedListText)
        var literal = IndexSet()
        if scan.unpairedTicks {
            for span in document.editorMultilineCode {
                literal.insert(integersIn: span.location..<NSMaxRange(span))
            }
        }
        multilineCode = literal
        inline = literal.isEmpty ? scan.marks : scan.marks.filter { mark in
            !literal.intersects(integersIn: mark.range.location..<NSMaxRange(mark.range))
        }
    }

    /// Check parsed relationships as well as edited bytes. For example, four
    /// spaces can turn an unmodified link into a code sample.
    func preservesContent(of old: Self, change: MarkdownChange,
                          editingLink: NSRange? = nil, newLink: NSRange? = nil) -> Bool {
        let oldText = old.document.markdown
        let newText = document.markdown
        let header = oldText[..<old.document.body.startIndex]
        let current = newText[..<document.body.startIndex]
        guard current.utf8.elementsEqual(header.utf8) else { return false }
        // A run of inline backticks at a line start can otherwise swallow the
        // remaining note as an unterminated code block.
        guard blocks.count == old.blocks.count + change.fenceDelta,
              multilineCode.count == old.multilineCode.count else { return false }
        if old.document.metadata.isPassage {
            guard document.reason == old.document.reason, document.quote == old.document.quote,
                  document.primaryCitation?.target == old.document.primaryCitation?.target,
                  document.primaryCitation?.fragment == old.document.primaryCitation?.fragment else { return false }
        }
        let before = old.protectedLinks.filter { $0 != editingLink }
        let after = protectedLinks.filter { $0 != newLink }
        guard before.count == after.count,
              newLink == nil || links.contains(where: { $0.markup == newLink }) || wikiLinks.contains(where: { $0 == newLink }) else {
            return false
        }
        let original = oldText as NSString, updated = newText as NSString
        func unchanged(_ from: NSRange, _ to: NSRange) -> Bool {
            original.substring(with: from).utf8.elementsEqual(updated.substring(with: to).utf8)
        }
        return zip(before, after).allSatisfy(unchanged) &&
            zip(old.multilineCode.rangeView, multilineCode.rangeView).allSatisfy { unchanged(NSRange($0), NSRange($1)) }
    }
}

struct InlineSpan {
    let command: MarkdownCommand
    let opening: NSRange
    let closing: NSRange
    var range: NSRange { NSUnionRange(opening, closing) }
    var content: NSRange {
        NSRange(location: NSMaxRange(opening), length: closing.location - NSMaxRange(opening))
    }

    // Work on one line at a time. Pair equal-length backtick runs before
    // pairing emphasis, so literal asterisks in code never become commands.
    private static let tokens = try! NSRegularExpression(pattern: #"\\[^\r\n]|`+|\*+|_+|~{2,}|={2,}"#)

    // At least one edge should be a word boundary. Otherwise comparisons
    // like a==b && c==d can become a single highlight.
    static func acceptsHighlight(in text: NSString, from start: Int, to end: Int) -> Bool {
        let left = start > 0 ? text.character(at: start - 1) : 32
        let right = end < text.length ? text.character(at: end) : 32
        func isWord(_ unit: unichar) -> Bool {
            Unicode.Scalar(unit).map { CharacterSet.alphanumerics.contains($0) } ?? false
        }
        return left != 61 && right != 61 && !(isWord(left) && isWord(right))
    }

    static func scan(_ document: NoteDocument, skipping links: [NSRange], fences: IndexSet, indentedListText: IndexSet)
        -> (marks: [Self], unpairedTicks: Bool) {
        let body = document.body
        guard body.utf8.contains(where: { $0 == 42 || $0 == 61 || $0 == 95 || $0 == 96 || $0 == 126 })
        else { return ([], false) }
        var unpairedTicks = false
        let source = document.markdown as NSString
        let matches = tokens.matches(in: document.markdown, range: NSRange(body.startIndex..<body.endIndex,
                                                                            in: document.markdown))
        var spans = [Self]()
        var link = 0
        var lineEnd = 0
        var skipUntil = 0
        var line = [NSRange]()
        func finishLine() {
            if !line.isEmpty { spans.append(contentsOf: parse(line, in: source, unpairedTicks: &unpairedTicks)) }
            line.removeAll(keepingCapacity: true)
        }
        for match in matches {
            let at = match.range.location
            while link < links.count, NSMaxRange(links[link]) <= at { link += 1 }
            if fences.contains(at) { continue }
            let character = source.character(at: at)
            if character == 92 {
                // In literal code a backslash can precede a closing tick.
                // The paragraph parser decides if the run is an escape.
                if source.character(at: at + 1) == 96 { unpairedTicks = true }
                continue
            }
            if link < links.count, NSLocationInRange(at, links[link]) {
                if character == 96 { unpairedTicks = true }
                continue
            }
            if at >= lineEnd {
                finishLine()
                let extent = source.lineRange(for: match.range)
                lineEnd = NSMaxRange(extent)
                let start = source.character(at: extent.location)
                let possibleList = (48...57).contains(start) ||
                    ([42, 43, 45].contains(start) && extent.length > 1 &&
                     [9, 32].contains(source.character(at: extent.location + 1)))
                if start == 9 || start == 32 || start == 62 || possibleList {
                    let block = MarkdownBlock(source.substring(with: extent),
                                              indentedListText: indentedListText.contains(extent.location))
                    if block.isIndentedCode { skipUntil = lineEnd }
                    else if block.isCallout || block.hasCustomBox { skipUntil = extent.location + block.prefix.utf16.count }
                }
            }
            if at >= skipUntil { line.append(match.range) }
        }
        finishLine()
        return (spans, unpairedTicks)
    }

    private static func parse(_ tokens: [NSRange], in text: NSString, unpairedTicks: inout Bool) -> [Self] {
        var nextTick = [Int: Int]()
        var matching = [Int: Int]()
        for index in tokens.indices.reversed() where text.character(at: tokens[index].location) == 96 {
            matching[index] = nextTick.updateValue(index, forKey: tokens[index].length)
        }
        var result = [Self]()
        var pending: [(mark: unichar, opening: NSRange)] = []
        var highlight: (opening: NSRange, depth: Int)?
        func whitespace(_ index: Int) -> Bool {
            guard index >= 0, index < text.length else { return true }
            guard let scalar = Unicode.Scalar(text.character(at: index)) else { return false }
            return scalar.properties.isWhitespace
        }
        var index = 0
        while index < tokens.count {
            var run = tokens[index]
            let mark = text.character(at: run.location)
            defer { index += 1 }
            if mark == 96 {
                guard let end = matching[index] else {
                    unpairedTicks = true
                    continue
                }
                var closing = tokens[end]
                let start = NSMaxRange(run)
                if closing.location > start + 2, text.character(at: start) == 32,
                   text.character(at: closing.location - 1) == 32,
                   !text.substring(with: NSRange(location: start, length: closing.location - start))
                       .allSatisfy(\.isWhitespace) {
                    run.length += 1
                    closing.location -= 1
                    closing.length += 1
                }
                result.append(Self(command: .code, opening: run, closing: closing))
                index = end
                continue
            }
            guard run.length <= 3, (mark != 126 && mark != 61) || run.length == 2 else { continue }
            let leftSpace = whitespace(run.location - 1), rightSpace = whitespace(NSMaxRange(run))
            if mark == 61 {
                // A literal comparison must not block other delimiters from
                // closing, as in **a==b**. Only pair at the same nesting depth.
                if !leftSpace, let start = highlight, start.depth == pending.count,
                   acceptsHighlight(in: text, from: start.opening.location, to: NSMaxRange(run)) {
                    result.append(Self(command: .highlight, opening: start.opening, closing: run))
                    highlight = nil
                } else if !rightSpace {
                    highlight = (run, pending.count)
                }
                continue
            }
            if mark == 95, !leftSpace && !rightSpace { continue } // e.g. file_names_here
            if !leftSpace {
                while let last = pending.last, last.mark == mark, run.length > 0,
                      last.opening.length <= run.length || last.opening.length == 3 {
                    // A shared *** opener can start either *outer **inner**…*
                    // or **outer *inner*…**. Its first close decides the order.
                    let length = min(2, last.opening.length, run.length)
                    let opening = NSRange(location: NSMaxRange(last.opening) - length, length: length)
                    let close = NSRange(location: run.location, length: length)
                    let style: MarkdownCommand = mark == 126 ? .strike : length == 2 ? .bold : .italic
                    result.append(Self(command: style, opening: opening, closing: close))
                    pending.removeLast()
                    if last.opening.length > length {
                        pending.append((mark, NSRange(location: last.opening.location, length: last.opening.length - length)))
                    }
                    if let depth = highlight?.depth, depth > pending.count { highlight = nil }
                    run.location += length
                    run.length -= length
                }
            }
            if !rightSpace && run.length > 0 { pending.append((mark, run)) }
        }
        return result
    }
}
