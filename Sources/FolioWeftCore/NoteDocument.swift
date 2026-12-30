import CryptoKit
import Foundation

public struct NoteMetadata: Equatable, Sendable {
    public enum ReasoningKind: String, Sendable {
        case supports
        case contradicts
    }

    public struct ReasoningLink: Equatable, Sendable {
        public let kind: ReasoningKind
        public let target: VaultPath
    }

    public let id: UUID?
    public let capturedAt: Date?
    public let isTextCapture: Bool
    /// A derived draft has its own identity. Its permission depends on its
    /// copy receipt, even when the activity log is missing or rolled back.
    let requiresCopyRecord: Bool
    /// The vault-relative path at capture time. This is provenance, not a graph link.
    public let capturedWith: VaultPath?
    /// The ID of that note. It still tells which one was open when the name has changed or belongs to another note.
    public let capturedWithID: UUID?
    public let reasoning: [ReasoningLink]

    public var isCapture: Bool { capturedAt != nil || isTextCapture }
    public var isPassage: Bool { capturedAt != nil && !isTextCapture }
}

public struct NoteLink: Equatable, Sendable {
    public let label: String
    public let target: VaultPath
    public let fragment: String?
    let destination: String
    let markupRange: Range<String.Index>
    let destinationRange: Range<String.Index>

    public var pdfPage: Int? {
        guard NoteRelationshipResolver.isPDF(target.name) else { return nil }
        return Self.pageNumber(in: fragment)
    }

    static func pageNumber(in fragment: String?) -> Int? {
        guard let fragment, fragment.hasPrefix("page=") else { return nil }
        let digits = fragment.dropFirst(5)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let page = Int(digits), page > 0 else { return nil }
        return page
    }
}

/// A read-only view of the current UTF-8 bytes of a Markdown note.
public struct NoteDocument: Sendable {
    public let path: VaultPath
    public let markdown: String
    public let metadata: NoteMetadata
    /// The original contents between the front matter delimiters, including unrecognized fields.
    public let frontMatter: Substring?
    public let body: Substring

    public let links: [NoteLink]
    private let inline: [InlineLink]
    let wikilinks: [WikiLinkSpan]
    let reasoningSpans: [NoteReasoningSpan]
    /// Cached during `init` whenever link scanning already walked the body; `nil` otherwise.
    private let parsedBlocks: EditorBlocks?

    /// Source locations for presentation in a plain-text editor.
    public var linkSpans: [(link: NoteLink, range: NSRange)] {
        var cursor = UTF16Cursor(markdown)
        return links.map { ($0, cursor.nsRange(for: $0.markupRange)) }
    }

    /// The editor must also protect destinations that aren't resolved vault paths.
    package struct EditorLink {
        package let markup: NSRange
        package let label: NSRange
        package let destination: NSRange
    }

    package var editorLinks: [EditorLink] {
        var cursor = UTF16Cursor(markdown)
        return inline.map {
            EditorLink(markup: cursor.nsRange(for: $0.markupRange),
                       label: cursor.nsRange(for: $0.labelRange),
                       destination: cursor.nsRange(for: $0.destinationRange))
        }
    }

    package var editorWikiLinks: [NSRange] {
        var cursor = UTF16Cursor(markdown)
        return wikilinks.map { cursor.nsRange(for: $0.markupRange) }
    }

    /// An unfinished opener has no WikiLinkSpan yet. Honour the parser's
    /// indentation rule and inline code that crosses a soft line break.
    /// The editor has already ruled out fences, properties and active links.
    package func editorAllowsWikiLink(at offset: Int) -> Bool {
        guard let start = Range(NSRange(location: offset, length: 2), in: markdown),
              start.lowerBound >= body.startIndex, markdown[start] == "[[" else { return false }
        let line = markdown.lineRange(for: start)
        let block = Self.blockLine(markdown[line])
        if block.indented || Self.listMarkerEnd(in: block.content) != nil {
            var linkable = false
            visitLinkableLines { if $0.contains(start.lowerBound) { linkable = true } }
            guard linkable else { return false }
        }
        guard body.utf8.contains(UInt8(ascii: "`")) else { return true }
        // Most notes with code have none near the caret. A soft-wrapped
        // span needs backticks on both sides before a paragraph break.
        func hasDelimiter(_ characters: some Sequence<Character>) -> Bool {
            var newline = false
            for character in characters {
                if character == "`" { return true }
                if character.isNewline && newline { return false }
                newline = character.isNewline
            }
            return false
        }
        guard hasDelimiter(body[..<start.lowerBound].reversed()), hasDelimiter(body[start.upperBound...]) else {
            return true
        }
        var allowed = false
        Self.forEachWikiParagraph(in: markdown, body: body) { [markdown] paragraph in
            guard paragraph.contains(start.lowerBound) else { return }
            let code = WikiLinkSpan.codeSpans(in: markdown, paragraph: NSRange(paragraph, in: markdown))
            allowed = !code.contains { NSLocationInRange(offset, $0) }
        }
        return allowed
    }

    /// Share paragraph boundaries across formatting, inline links and wikilinks.
    package var editorMultilineCode: [NSRange] {
        Self.multilineCode(in: markdown, body: body)
    }

    private static func multilineCode(in markdown: String, body: Substring) -> [NSRange] {
        var ranges: [NSRange] = []
        var cursor = UTF16Cursor(markdown)
        forEachWikiParagraph(in: markdown, body: body, containing: "`") { paragraph in
            guard markdown[paragraph].contains(where: \.isNewline) else { return }
            let paragraphNS = cursor.nsRange(for: paragraph)
            for span in WikiLinkSpan.codeSpans(in: markdown, paragraph: paragraphNS, cursor: &cursor) {
                if let range = cursor.range(for: span), markdown[range].contains(where: \.isNewline) {
                    ranges.append(span)
                }
            }
        }
        return ranges
    }

    /// A passage is followed by ordinary, editable commentary. Keep the saved
    /// portion intact even when several standalone citations disagree.
    package var passageEnd: Int? {
        guard metadata.isPassage else { return nil }
        let quotes = Self.captureQuoteLines(in: body)
        let citations = Self.captureCitations(in: body, quote: quotes, links: links)
        let end = citations.last?.markupRange.upperBound ?? quotes.last?.endIndex ?? reasonLine?.endIndex
        return end?.utf16Offset(in: markdown)
    }

    /// Only the reason and quoted lines immediately preceding a structural
    /// citation can share its page. Later additions are ordinary commentary.
    func captureScope(for primary: NoteLink?) -> NSRange? {
        guard metadata.isPassage, let primary, let end = passageEnd else { return nil }
        let quote = Self.captureQuoteLines(in: body)
        var start = quote.first?.startIndex ?? primary.markupRange.lowerBound
        if let reason = reasonLine, reason.endIndex <= start,
           markdown[reason.endIndex..<start].allSatisfy(\.isWhitespace) {
            start = reason.startIndex
        }
        let offset = start.utf16Offset(in: markdown)
        return NSRange(location: offset, length: end - offset)
    }

    /// Scope the display around a link without assigning an interpretation to
    /// sentence boundaries. Fences and indented code break a block, as do
    /// changes of quote depth. A wiki alias separator isn't a table column.
    private var referenceBlocks: [Range<String.Index>] {
        guard !links.isEmpty || !wikilinks.isEmpty else { return [] }
        var result: [Range<String.Index>] = []
        var block: Range<String.Index>?
        var depth = 0
        var wiki = wikilinks[...]
        func finish() {
            if let block { result.append(block) }
            block = nil
        }
        Self.forEachLinkableLine(in: markdown, body: body) { [self] range, quoteDepth, _ in
            let content = Self.blockLine(markdown[range]).content
            guard !content.isEmpty else { finish(); return }
            let hashes = content.prefix { $0 == "#" }
            let heading = (1...6).contains(hashes.count)
                && (hashes.endIndex == content.endIndex || content[hashes.endIndex].isWhitespace)
            let row = content.utf8.contains(UInt8(ascii: "|")) && content.indices.contains { i in
                guard content[i] == "|" else { return false }
                while let first = wiki.first, first.markupRange.upperBound <= i { wiki.removeFirst() }
                return wiki.first?.markupRange.contains(i) != true && !WikiLinkSpan.escaped(i, in: markdown)
            }
            let startsItem = Self.afterListMarkers(in: content).startIndex != content.startIndex
                || (content.hasPrefix("[^") && content.contains("]:"))
            if let prior = block, heading || row || startsItem || depth != quoteDepth
                || markdown.index(after: prior.upperBound) != range.lowerBound {
                finish()
            }
            block = (block?.lowerBound ?? range.lowerBound)..<range.upperBound
            depth = quoteDepth
            if heading || row { finish() }
        }
        finish()
        return result
    }

    package struct EditorFence {
        package let opening: NSRange
        package var end: NSRange
        package var closed = false
    }

    private enum FencePart { case opening, literal, closing }

    func visitLinkableLines(_ visit: @escaping (Range<String.Index>) -> Void) {
        Self.forEachLinkableLine(in: markdown, body: body) { range, _, _ in visit(range) }
    }

    package struct EditorBlocks: Sendable {
        package var fences: [EditorFence] = []
        package var indentedListText = IndexSet()
    }

    package var editorBlocks: EditorBlocks {
        if let parsedBlocks { return parsedBlocks }
        guard body.contains("```") || body.contains("~~~") || body.contains("    ") || body.contains("\t")
        else { return EditorBlocks() }
        return Self.scanBlocks(in: markdown, body: body) { _, _, _ in }
    }

    private static func scanBlocks(
        in markdown: String, body: Substring,
        visit: (Range<String.Index>, Int, Bool) -> Void
    ) -> EditorBlocks {
        var cursor = UTF16Cursor(markdown)
        var blocks = EditorBlocks()
        forEachLinkableLine(in: markdown, body: body, fencedLine: { line, part in
            let range = cursor.nsRange(for: line)
            if part == .opening {
                blocks.fences.append(EditorFence(opening: range, end: range))
            } else {
                let last = blocks.fences.count - 1
                blocks.fences[last].end = range
                blocks.fences[last].closed = part == .closing
            }
        }, indentedText: { start in
            blocks.indentedListText.insert(cursor.utf16Offset(of: start))
        }, visit)
        return blocks
    }

    public init(path: VaultPath, bytes: Data) throws {
        let markdown = String(decoding: bytes, as: UTF8.self)
        guard markdown.utf8.elementsEqual(bytes) else {
            throw VaultConventionError.invalidUTF8(path)
        }
        self.path = path
        self.markdown = markdown
        let sections = Self.sections(in: markdown)
        let reasoning = NoteReasoningSpan.parse(sections.frontMatterLines)
        let parsed = Self.parseBody(in: markdown, body: sections.body)
        self.inline = parsed.inline
        self.wikilinks = parsed.wikilinks
        self.parsedBlocks = parsed.blocks
        self.reasoningSpans = reasoning
        self.metadata = Self.metadata(in: sections.frontMatterLines, reasoning: reasoning)
        self.frontMatter = sections.frontMatter.startIndex == markdown.startIndex ? nil : sections.frontMatter
        self.body = sections.body
        self.links = parsed.inline.compactMap { Self.resolvedLink($0, in: markdown, from: path) }
    }

    /// The first nonempty paragraph of a passage is the reason unless it begins with the quote.
    public var reason: String? {
        reasonLine.map(Self.unescapeMarkdown)
    }

    public func replacingReason(with reason: String) throws -> Data {
        guard metadata.isPassage, !reason.contains(where: \.isNewline) else {
            throw VaultConventionError.invalidPassage
        }
        let prior = reasonLine
        let value: String
        if reason.allSatisfy(\.isWhitespace) {
            value = ""
        } else if let prior {
            value = Self.escapeReasonEdit(reason, preserving: prior)
        } else {
            value = PassageNote.escapeMarkdown(reason, protectLeadingMarker: true)
        }
        var updated = markdown
        if let prior {
            var end = prior.endIndex
            if value.isEmpty {
                for _ in 0..<2 where end < body.endIndex && markdown[end].isNewline {
                    end = markdown.index(after: end)
                }
            }
            updated.replaceSubrange(prior.startIndex..<end, with: value)
        } else if !value.isEmpty {
            let insertion = firstBodyLine?.startIndex ?? body.endIndex
            let newline = markdown.first(where: \.isNewline).map(String.init) ?? "\n"
            let separator = body.isEmpty && markdown.last?.isNewline == false ? newline + newline : ""
            updated.insert(contentsOf: separator + value + newline + newline, at: insertion)
        }
        return Data(updated.utf8)
    }

    /// The editor shows unescaped text. Reuse its original Markdown for unchanged
    /// scalars, and apply the literal-input rules only to newly entered text.
    private static func escapeReasonEdit(_ reason: String, preserving prior: Substring) -> String {
        let raw = prior.unicodeScalars
        let original = reasonScalars(in: raw)
        let edited = Array(reason.unicodeScalars)
        let changes = edited.difference(from: original.map(\.value))
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        for change in changes {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }

        let leading = edited.firstIndex { !$0.properties.isWhitespace }
        let leadingFence = leading.map { edited[$0...].prefix(while: { $0 == "`" }).count >= 3 } ?? false
        var previousIndex = 0
        var markdown = ""
        for (index, scalar) in edited.enumerated() {
            if inserted.contains(index) {
                markdown += PassageNote.escapeMarkdown(String(scalar), protectLeadingMarker: index == leading)
                continue
            }

            while removed.contains(previousIndex) { previousIndex += 1 }
            let unchanged = raw[original[previousIndex].rawRange]
            // Removing earlier text can expose a quote or fence marker at the start of the reason.
            if index == leading, unchanged.first != "\\", scalar == ">" || scalar == "~" || leadingFence {
                markdown.append("\\")
            }
            markdown.unicodeScalars.append(contentsOf: unchanged)
            previousIndex += 1
        }
        return markdown
    }

    private static func reasonScalars(in raw: Substring.UnicodeScalarView)
        -> [(value: Unicode.Scalar, rawRange: Range<String.Index>)]
    {
        var result: [(value: Unicode.Scalar, rawRange: Range<String.Index>)] = []
        var start = raw.startIndex
        while start < raw.endIndex {
            let next = raw.index(after: start)
            if raw[start] == "\\", next < raw.endIndex, "\\[]`>~".unicodeScalars.contains(raw[next]) {
                let end = raw.index(after: next)
                result.append((raw[next], start..<end))
                start = end
            } else {
                result.append((raw[start], start..<next))
                start = next
            }
        }
        return result
    }

    private var firstBodyLine: Substring? {
        body.split(whereSeparator: \.isNewline).first(where: { !$0.allSatisfy(\.isWhitespace) })
    }

    private var reasonLine: Substring? {
        guard metadata.isPassage else { return nil }
        guard let first = firstBodyLine,
              !first.hasPrefix(">"),
              !links.contains(where: { link in
                  guard link.pdfPage != nil, first.indices.contains(link.markupRange.lowerBound),
                        link.markupRange.upperBound <= first.endIndex else { return false }
                  return first == markdown[link.markupRange]
              }) else { return nil }
        return first
    }

    public var quote: String? {
        guard metadata.isPassage else { return nil }
        return Self.captureQuote(in: body)
    }

    static func captureQuote(in body: Substring) -> String? {
        let quoted = Self.captureQuoteLines(in: body)
        guard !quoted.isEmpty else { return nil }
        return quoted.map { line in
            let content = line.dropFirst()
            return Self.unescapeMarkdown(content.first == " " ? content.dropFirst() : content)
        }.joined(separator: "\n")
    }

    /// Passages open at their standalone citation. Other notes retain their first PDF page link.
    public var primaryCitation: NoteLink? { primaryCitation(where: { _ in true }) }

    public func primaryCitation(where isAvailable: (VaultPath) -> Bool) -> NoteLink? {
        guard metadata.isPassage else {
            return links.first { $0.pdfPage != nil && isAvailable($0.target) }
        }
        let citations = Self.captureCitations(in: body, quote: Self.captureQuoteLines(in: body), links: links)
        guard let first = citations.first, isAvailable(first.target),
              citations.allSatisfy({ $0.target == first.target && $0.pdfPage == first.pdfPage })
        else { return nil }
        return first
    }

    struct SearchText {
        let words: String
        var addresses = ""
        var webAddressKeys: Set<Data> = []
        var paragraphs: [Paragraph] = []
        var blocks: [NSRange] = []

        struct Paragraph {
            let range: NSRange
            let words: String
            /// `words` with the names of unlabelled wikilinks, only for the Search excerpt. See `LinkNames`.
            var linked: String?
        }
    }

    /// The owner can search for an address. Words within one should neither
    /// trigger a suggestion nor appear in another note's discovery excerpt.
    var searchText: SearchText {
        let changes = searchSubstitutions
        let visible = changes.isEmpty ? String(body) : Self.substituting(changes, in: body)
        let boundaries = referenceBlocks
        let paragraphs = searchParagraphs(changes, boundaries: boundaries)
        var blockCursor = UTF16Cursor(markdown)
        let blocks = boundaries.map { blockCursor.nsRange(for: $0) }
        guard body.utf8.contains(UInt8(ascii: ":")), body.contains("://") else {
            return SearchText(words: visible, paragraphs: paragraphs, blocks: blocks)
        }
        var words = [Substring]()
        var addresses = [String]()
        for line in visible.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let address = Self.standaloneWebAddress(line) { addresses.append(address) }
            else { words.append(line) }
        }
        return SearchText(words: addresses.isEmpty ? visible : words.joined(separator: "\n"),
                          addresses: addresses.joined(separator: "\n"), webAddressKeys: webAddressKeys,
                          paragraphs: paragraphs, blocks: blocks)
    }

    /// One key per literal HTTP(S) destination. Never follow, rewrite or infer a domain match.
    private var webAddressKeys: Set<Data> {
        var keys: Set<Data> = []
        func include(_ address: String) {
            guard let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, !address.contains(where: \.isWhitespace) else { return }
            keys.insert(Data(SHA256.hash(data: Data(address.utf8))))
        }
        for link in inline {
            let destination = markdown[link.destinationRange]
            if destination.contains("://") { include(String(destination)) }
        }
        Self.forEachLinkableLine(in: markdown, body: body) { range, _, _ in
            if let address = Self.standaloneWebAddress(markdown[range]) { include(address) }
        }
        return keys
    }

    /// Keep a bare address out of word discovery, even when it contains credentials.
    package static func standaloneWebAddress(_ line: Substring) -> String? {
        guard line.utf8.contains(UInt8(ascii: ":")), line.contains("://") else { return nil }
        var value = line.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("<"), value.hasSuffix(">") { value = String(value.dropFirst().dropLast()) }
        let start = value.prefix(8).lowercased()
        guard start.hasPrefix("http://") || start.hasPrefix("https://"),
              !value.contains(where: \.isWhitespace) else { return nil }
        return value
    }

    /// Reuse the parser's ranges. File paths and generated citation labels are
    /// poor lexical evidence that the author meant to connect two ideas.
    private var searchSubstitutions: [(range: Range<String.Index>, text: String)] {
        if inline.isEmpty && wikilinks.isEmpty { return [] }
        let citations = metadata.isPassage ? Self.captureCitations(
            in: body, quote: Self.captureQuoteLines(in: body), links: links)
            : []
        let standalone = Set(citations.map(\.markupRange))
        var changes = inline.map { link in
            (range: link.markupRange, text: standalone.contains(link.markupRange) ? "" : String(markdown[link.labelRange]))
        }
        changes += wikilinks.map { link in
            (range: link.markupRange, text: link.labelRange.map { String(markdown[$0]) } ?? "")
        }
        return changes.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Keep the editor's original UTF-16 coordinates even when a link is
    /// projected to just its label, a CRLF is used, or prose contains emoji.
    private func searchParagraphs(
        _ changes: [(range: Range<String.Index>, text: String)], boundaries: [Range<String.Index>]
    ) -> [SearchText.Paragraph] {
        var result: [SearchText.Paragraph] = []
        var cursor = UTF16Cursor(markdown)
        var span: Range<String.Index>?
        var remaining = changes[...]
        let names = Dictionary(uniqueKeysWithValues: wikilinks.lazy.filter { $0.alias(in: markdown) == nil }
            .map { ($0.markupRange.lowerBound, $0.name) })
        func finish() {
            guard let range = span else { return }
            span = nil
            let replacements = remaining.prefix { $0.range.lowerBound < range.upperBound }
            remaining = remaining.dropFirst(replacements.count)
            // A link may never bridge two paragraphs. Fail closed if a
            // future Markdown parser introduces a multi-block construct.
            guard replacements.allSatisfy({ range.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= range.upperBound })
            else { return }
            let visible = Self.substituting(Array(replacements), in: markdown[range])
            let words = visible.split(whereSeparator: \.isNewline).filter {
                Self.standaloneWebAddress($0) == nil
            }.joined(separator: "\n")
            guard words.contains(where: { !$0.isWhitespace }) else { return }
            var linked: String?
            if replacements.contains(where: { names[$0.range.lowerBound] != nil }) {
                let marked = replacements.map { change in
                    (range: change.range, text: (names[change.range.lowerBound].map(LinkNames.marking) ?? "") + change.text)
                }
                linked = LinkNames.aligned(Self.substituting(marked, in: markdown[range]), with: words)
            }
            result.append(.init(range: cursor.nsRange(for: range), words: words, linked: linked))
        }
        // A hit in an adjacent item must not inherit the previous item's
        // citation. Keep searchable code between linkable blocks separate.
        var blocks = boundaries[...]
        for line in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            while let block = blocks.first, block.upperBound < line.startIndex { blocks.removeFirst() }
            if line.startIndex == blocks.first?.lowerBound { finish() }
            if line.allSatisfy(\.isWhitespace) {
                finish()
            } else {
                span = (span?.lowerBound ?? line.startIndex)..<line.endIndex
            }
            if line.endIndex == blocks.first?.upperBound { finish() }
        }
        finish()
        return result
    }

    /// Filing has no access to other notes. Project from the reviewed bytes alone so a frozen
    /// check never needs today's graph, even if a link is now missing, ambiguous or protected.
    var filingText: (body: String, omittedNoteLinks: Int) {
        // Hold the passage when we can't reliably remove the entire link and label.
        if hasHTMLNoteReference { return ("", 1) }
        let local = links.filter { NoteRelationshipResolver.hasMarkdownExtension($0.target.name) }
        let ranges = local.map(\.markupRange) + wikilinks.map(\.markupRange)
        let known = ranges.isEmpty ? String(body) : Self.substituting(ranges.map { ($0, " ") }, in: body)
        // Embeds, definitions and addresses that FolioWeft can't follow name other notes as well.
        let rest = Self.otherNoteReferences(in: known)
        guard !rest.isEmpty else { return (known, ranges.count) }
        let text = NSMutableString(string: known)
        for range in rest.reversed() { text.replaceCharacters(in: range, with: " ") }
        return (text as String, ranges.count + rest.count)
    }

    // Possessive, so an unfinished link in a long note costs one pass.
    private static let embed = try! NSRegularExpression(pattern: #"!?\[\[([^\[\]\r\n]++)\]\]"#)
    private static let addressed = try! NSRegularExpression(pattern: #"!?\[[^\[\]]*+\]\(((?:[^()]++|\([^()]*+\))*+)\)"#)
    /// Only the address and an optional title. A footnote or a remark behind the name is the owner's text.
    private static let definition = try! NSRegularExpression(
        pattern: #"^[ >]*+\[([^\[\]^][^\[\]]*+)\]:[ \t]*+(<[^<>\r\n]++>|[^\s<]\S*+)[ \t]*+(?:"[^"\r\n]*+"|'[^'\r\n]*+')?[ \t]*+$"#,
        options: .anchorsMatchLines)

    /// References to notes outside code that are not among the links FolioWeft follows.
    private static func otherNoteReferences(in text: String) -> [NSRange] {
        guard text.contains("[") else { return [] }
        let source = text as NSString
        var cursor = UTF16Cursor(text), paragraphs: [(range: NSRange, code: [NSRange])] = []
        forEachWikiParagraph(in: text, body: text[...], containing: "[") { range in
            let paragraph = cursor.nsRange(for: range)
            paragraphs.append((paragraph, WikiLinkSpan.codeSpans(in: text, paragraph: paragraph, cursor: &cursor)))
        }
        func matches(_ pattern: NSRegularExpression) -> [NSTextCheckingResult] {
            paragraphs.flatMap { paragraph in
                pattern.matches(in: text, range: paragraph.range).filter { match in
                    !paragraph.code.contains { NSLocationInRange(match.range.location, $0) }
                        && !isEscaped(match.range.location, in: source)
                }
            }
        }
        func namesNote(_ address: String) -> Bool {
            var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            if let title = address.range(of: #"\s["'][^"']*["']$"#, options: .regularExpression) { address.removeSubrange(title) }
            address = address.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            guard !address.contains("://") else { return false }
            let path = address.prefix { $0 != "#" && $0 != "?" }
            let name = (path.removingPercentEncoding ?? String(path)).lowercased()
            return name.hasSuffix(".md") || name.hasSuffix(".markdown")
        }

        var found: [NSRange] = []
        for match in matches(embed) {
            // An embedded picture isn't a note. A name without an extension is one.
            let target = source.substring(with: match.range(at: 1)).prefix { $0 != "|" && $0 != "#" }
            if (target as NSString).pathExtension.isEmpty || namesNote(String(target)) { found.append(match.range) }
        }
        found += matches(addressed).filter { namesNote(source.substring(with: $0.range(at: 1))) }.map(\.range)
        let definitions = matches(definition).filter { namesNote(source.substring(with: $0.range(at: 2))) }
        found += definitions.map(\.range)
        if !definitions.isEmpty {
            let labels = Set(definitions.map { NSRegularExpression.escapedPattern(for: source.substring(with: $0.range(at: 1))) })
            let any = labels.sorted().joined(separator: "|")
            let use = try! NSRegularExpression(pattern: #"!?(?:\[[^\[\]]*+\]\[(?:\#(any))\]|\[(?:\#(any))\](?:\[\])?(?![(\[]))"#, options: .caseInsensitive)
            found += matches(use).map(\.range)
        }
        // One reference can match twice, such as a label within its own definition.
        var result: [NSRange] = []
        for range in found.sorted(by: { ($0.location, -$0.length) < ($1.location, -$1.length) })
        where result.last.map({ NSMaxRange($0) <= range.location }) ?? true { result.append(range) }
        return result
    }

    private static func isEscaped(_ location: Int, in source: NSString) -> Bool {
        var start = location
        while start > 0, source.character(at: start - 1) == 0x5C { start -= 1 }
        return (location - start) % 2 == 1
    }

    /// Both explanation variants get the same prose and a separate captured quote.
    /// Link destinations and standalone page-citation labels belong to the relationship data.
    static func explanationBody(_ body: String, path: VaultPath, isCapture: Bool) -> String {
        let parsed = parseBody(in: body, body: body[...])
        let quote = isCapture ? captureQuoteLines(in: body[...]) : []
        let quoteRange = quote.first.flatMap { first in quote.last.map { first.startIndex..<$0.endIndex } }
        let captureCitationRanges: Set<Range<String.Index>>
        if isCapture {
            let links = parsed.inline.compactMap { resolvedLink($0, in: body, from: path) }
            captureCitationRanges = Set(captureCitations(in: body[...], quote: quote, links: links).map(\.markupRange))
        } else {
            captureCitationRanges = []
        }
        var substitutions: [(range: Range<String.Index>, text: String)] = []
        if let quoteRange { substitutions.append((quoteRange, "")) }
        for link in parsed.inline {
            guard quoteRange?.overlaps(link.markupRange) != true else { continue }
            let text = captureCitationRanges.contains(link.markupRange) ? "" : unescapeMarkdown(body[link.labelRange])
            substitutions.append((link.markupRange, text))
        }
        for link in parsed.wikilinks {
            guard quoteRange?.overlaps(link.markupRange) != true else { continue }
            substitutions.append((link.markupRange, link.labelRange.map { unescapeMarkdown(body[$0]) } ?? ""))
        }
        return substituting(substitutions, in: body[...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Honor links deliberately added to a capture quote while keeping its escaped original text literal.
    static func explanationQuote(_ body: String) -> String? {
        let quote = captureQuoteLines(in: body[...])
        guard let first = quote.first, let last = quote.last else { return nil }
        let raw = body[first.startIndex..<last.endIndex]
        let parsed = parseBody(in: body, body: raw)
        var substitutions = parsed.inline.map { (range: $0.markupRange, text: String(body[$0.labelRange])) }
        substitutions += parsed.wikilinks.map {
            (range: $0.markupRange, text: $0.labelRange.map { String(body[$0]) } ?? "")
        }
        let cleaned = substituting(substitutions, in: raw)
        return cleaned.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let content = line.dropFirst()
            return unescapeMarkdown(content.first == " " ? content.dropFirst() : content)
        }.joined(separator: "\n")
    }

    private static func substituting(
        _ substitutions: [(range: Range<String.Index>, text: String)], in original: Substring
    ) -> String {
        var result = ""
        var cursor = original.startIndex
        for substitution in substitutions.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += original[cursor..<substitution.range.lowerBound]
            result += substitution.text
            cursor = substitution.range.upperBound
        }
        result += original[cursor...]
        return result
    }

    static func isStandalonePageCitation(_ line: String, path: VaultPath) -> Bool {
        let inline = parseBody(in: line, body: line[...]).inline
        let links = inline.compactMap { resolvedLink($0, in: line, from: path) }
        return !captureCitations(in: line[...], quote: [], links: links).isEmpty
    }

    private static func captureCitations(
        in body: Substring, quote: ArraySlice<Substring>, links: [NoteLink]
    ) -> [NoteLink] {
        let byRange = Dictionary(uniqueKeysWithValues: links.filter { $0.pdfPage != nil }.map { ($0.markupRange, $0) })
        guard !byRange.isEmpty else { return [] }

        func standaloneCitation(on line: Substring) -> NoteLink? {
            guard let start = line.firstIndex(where: { !$0.isWhitespace }),
                  let end = line.lastIndex(where: { !$0.isWhitespace }) else { return nil }
            return byRange[start..<line.index(after: end)]
        }

        let lines = body.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
        let afterCapture: ArraySlice<Substring>
        if let end = quote.last?.endIndex {
            afterCapture = lines.drop(while: { $0.endIndex <= end })
        } else if let first = lines.first, standaloneCitation(on: first) == nil {
            // A capture of a textless page can start with one reason line.
            afterCapture = lines.dropFirst()
        } else {
            afterCapture = lines[...]
        }

        var candidates: [NoteLink] = []
        for line in afterCapture {
            guard let citation = standaloneCitation(on: line) else { break }
            candidates.append(citation)
        }
        return candidates
    }

    private static func captureQuoteLines(in body: Substring) -> ArraySlice<Substring> {
        let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let quote = lines.drop(while: { !$0.hasPrefix(">") }).prefix(while: { $0.hasPrefix(">") })
        // A page without text has no quote, only its citation. A quotation further down is commentary,
        // unless a citation follows that can belong to it.
        guard !quote.isEmpty, lines[..<quote.startIndex].contains(where: { citesPage($0, alone: true) }),
              !lines[quote.endIndex...].contains(where: { citesPage($0, alone: false) }) else { return quote }
        return []
    }

    private static func citesPage(_ line: Substring, alone: Bool) -> Bool {
        guard line.contains("#page=") else { return false }
        let text = line.trimmingCharacters(in: .whitespaces)
        return parseBody(in: text, body: text[...]).inline.contains { link in
            (!alone || link.markupRange == text.startIndex..<text.endIndex) && text[link.destinationRange].range(of: #"^(?!.*://).*\.pdf#page=\d"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private static func unescapeMarkdown(_ text: Substring) -> String {
        text.replacingOccurrences(of: #"\\([\\\[\]`>~])"#, with: "$1", options: .regularExpression)
    }

    private static func sections(in markdown: String)
        -> (frontMatter: Substring, frontMatterLines: ArraySlice<Substring>, body: Substring)
    {
        guard markdown.hasPrefix("---") || markdown.hasPrefix("\u{FEFF}---") else {
            return (markdown.prefix(0), [], markdown[...])
        }
        // Stop at the closing delimiter. A multi-megabyte body does not
        // need to be split into lines to inspect a small header.
        let first = markdown.prefix(while: { !$0.isNewline })
        guard first.endIndex < markdown.endIndex, first == "---" || first == "\u{FEFF}---" else {
            return (markdown.prefix(0), [], markdown[...])
        }
        let start = markdown.index(after: first.endIndex)
        var rest = markdown[start...]
        var lines: [Substring] = []
        while !rest.isEmpty {
            let line = rest.prefix(while: { !$0.isNewline })
            rest = rest[line.endIndex...].dropFirst()
            if line == "---" {
                return (markdown[start..<line.startIndex], lines[...], rest)
            }
            lines.append(line)
        }
        return (markdown.prefix(0), [], markdown[...])
    }

    private static func metadata(in lines: ArraySlice<Substring>, reasoning: [NoteReasoningSpan]) -> NoteMetadata {
        var attributes: [String: String] = [:]
        for line in lines where line.first?.isWhitespace == false {
            guard let pair = scalarPair(line) else { continue }
            attributes[pair.key] = pair.value
        }

        let draftCopy = attributes["capture_kind"] == "draft_copy"
        let capturedWith = attributes["captured_with"].flatMap(VaultPath.init)
        return NoteMetadata(
            id: attributes["id"].flatMap(UUID.init(uuidString:))
                ?? attributes["folioweft_id"].flatMap(UUID.init(uuidString:)),
            capturedAt: draftCopy ? nil : attributes["captured_at"].flatMap(Self.parseCaptureTime),
            isTextCapture: attributes["capture_kind"] == "text",
            requiresCopyRecord: draftCopy,
            capturedWith: capturedWith,
            capturedWithID: capturedWith == nil ? nil : attributes["captured_with_id"].flatMap(UUID.init(uuidString:)),
            reasoning: reasoning.compactMap { span in
                guard let target = VaultPath(span.destination), !target.isMetadata else { return nil }
                return .init(kind: span.kind, target: target)
            }
        )
    }

    static func captureMetadata(in markdown: String) -> NoteMetadata {
        guard markdown.hasPrefix("---") || markdown.hasPrefix("\u{FEFF}---") else {
            return metadata(in: [], reasoning: [])
        }
        return metadata(in: sections(in: markdown).frontMatterLines, reasoning: [])
    }

    /// Moves and protected draft copies need a stable note identity across renames.
    func assigningID(_ id: UUID, draftCopy: Bool = false) throws -> Data {
        let sections = Self.sections(in: markdown)
        let newline = markdown.first(where: \.isNewline).map(String.init) ?? "\n"
        let value = id.uuidString.lowercased()
        let origin = draftCopy ? "capture_kind: draft_copy\(newline)" : ""
        if sections.frontMatter.startIndex != markdown.startIndex {
            let keys = sections.frontMatterLines
                .filter { $0.first?.isWhitespace == false }
                .compactMap { Self.scalarPair($0)?.key }
            let key = keys.contains("id") ? "folioweft_id" : "id"
            guard !keys.contains(key) else { throw VaultMovesError.unusableNoteID(path) }
            let offset = sections.frontMatter.startIndex
            return Data((markdown[..<offset] + "\(key): \(value)\(newline)" + origin + markdown[offset...]).utf8)
        }

        let start = markdown.first == "\u{FEFF}" ? markdown.index(after: markdown.startIndex) : markdown.startIndex
        let header = ["---", "id: \(value)", origin + "---", "", ""].joined(separator: newline)
        return Data((markdown[..<start] + header + markdown[start...]).utf8)
    }

    /// A draft copy keeps authored front matter and body while giving it an independent identity.
    func withoutManagedIdentity() -> Data {
        let lines = Self.sections(in: markdown).frontMatterLines
        var updated = markdown
        let fields = Set(["id", "folioweft_id", "captured_at", "captured_with", "captured_with_id", "capture_kind"])
        for line in lines.reversed() {
            guard line.first?.isWhitespace == false, let (key, value) = Self.scalarPair(line),
                  fields.contains(key), key != "id" || UUID(uuidString: value) != nil else { continue }
            updated.removeSubrange(line.startIndex..<markdown.index(after: line.endIndex))
        }
        return Data(updated.utf8)
    }

    private static func scalarPair(_ line: Substring) -> (key: String, value: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, unquoteFrontMatterScalar(value))
    }

    /// Decode JSON-compatible double quotes and YAML single quotes.
    public static func unquoteFrontMatterScalar(_ value: String) -> String {
        if value.hasPrefix("\""), let decoded = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) {
            return decoded
        }
        if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
            return value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        return value
    }

    static func quoteFrontMatterScalar(_ value: String, formatting: JSONEncoder.OutputFormatting = []) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = formatting
        let quoted = String(decoding: try encoder.encode(value), as: UTF8.self)
        // JSON permits literal Unicode line separators. The Markdown parser treats them as line breaks.
        return quoted.replacingOccurrences(of: "\u{2028}", with: #"\u2028"#)
            .replacingOccurrences(of: "\u{2029}", with: #"\u2029"#)
    }

    static func canonicalCaptureTime(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.string(from: date)
    }

    static func captureHeader(
        id: UUID, timestamp: String, capturedWith: VaultPath?, capturedWithID: UUID? = nil, isTextCapture: Bool = false
    ) throws -> String {
        var lines = ["---", "id: \(id.uuidString.lowercased())", "captured_at: \(timestamp)"]
        if isTextCapture { lines.append("capture_kind: text") }
        if let capturedWith {
            lines.append("captured_with: \(try quoteFrontMatterScalar(capturedWith.value))")
            if let capturedWithID { lines.append("captured_with_id: \(capturedWithID.uuidString.lowercased())") }
        }
        lines += ["---", ""]
        return lines.joined(separator: "\n")
    }

    private static func parseCaptureTime(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    /// A destination may hold balanced parentheses, as in "Smith%20(2019).pdf".
    /// Then it holds no brackets, so that it can't swallow another link.
    private static let inlinePattern = try! NSRegularExpression(
        pattern: #"(?<!\\)(`+).*?\1|(?<!\\)\[((?:\\.|[^\[\]\\])*)\]\(\s*(?:<([^<>\r\n]+)>|("#
            + #"(?:[^\s()<>\"'\\\[\]]++|\((?:[^\s()<>\"'\\\[\]]++|\([^\s()<>\"'\\\[\]]*+\))*+\))++|[^\s()<>\"']+"#
            + #"))(?:[ \t]+(?:\"[^\"]*\"|'[^']*'|\([^)]*\)))?[ \t]*\)"#
    )

    private struct InlineLink {
        let markupRange: Range<String.Index>
        let labelRange: Range<String.Index>
        let destinationRange: Range<String.Index>
    }

    private static func resolvedLink(_ link: InlineLink, in markdown: String, from path: VaultPath) -> NoteLink? {
        let destination = String(markdown[link.destinationRange])
        guard let target = VaultPath.resolveLink(destination, from: path) else { return nil }
        return NoteLink(
            label: String(markdown[link.labelRange]), target: target.path, fragment: target.fragment,
            destination: destination, markupRange: link.markupRange, destinationRange: link.destinationRange
        )
    }

    /// Single-pass body scanner that collects inline links, wikilinks, and code
    /// fences together while filtering inline links inside multiline backtick spans.
    private static func parseBody(
        in markdown: String, body: Substring
    ) -> (inline: [InlineLink], wikilinks: [WikiLinkSpan], blocks: EditorBlocks?) {
        let hasInline = body.contains("](")
        let hasWiki = body.contains("[[")
        guard hasInline || hasWiki else { return ([], [], nil) }
        let hasBackticks = hasInline && body.utf8.contains(UInt8(ascii: "`"))

        var inlineLinks: [InlineLink] = []
        var wikiLinks: [WikiLinkSpan] = []
        var inlineCursor = UTF16Cursor(markdown)
        var paragraphCursor = UTF16Cursor(markdown)

        var paragraph: Range<String.Index>?
        var depth: Int?
        var paragraphInlineStart = 0

        func finishParagraph() {
            guard let range = paragraph else { return }
            paragraph = nil
            let slice = markdown[range]
            let needsCodeFilter = hasBackticks && paragraphInlineStart < inlineLinks.count
                && slice.utf8.contains(UInt8(ascii: "`")) && slice.contains(where: \.isNewline)
            let needsWiki = hasWiki && slice.contains("[[")
            guard needsCodeFilter || needsWiki else { return }

            let paragraphNS = paragraphCursor.nsRange(for: range)
            if needsCodeFilter {
                var multiline = IndexSet()
                for span in WikiLinkSpan.codeSpans(in: markdown, paragraph: paragraphNS, cursor: &paragraphCursor) {
                    if let spanRange = paragraphCursor.range(for: span),
                       markdown[spanRange].contains(where: \.isNewline) {
                        multiline.insert(integersIn: span.location..<NSMaxRange(span))
                    }
                }
                if !multiline.isEmpty {
                    var write = paragraphInlineStart
                    for read in paragraphInlineStart..<inlineLinks.count {
                        let candidate = inlineLinks[read]
                        if !multiline.contains(paragraphCursor.utf16Offset(of: candidate.markupRange.lowerBound)) {
                            if write != read { inlineLinks[write] = candidate }
                            write += 1
                        }
                    }
                    if write < inlineLinks.count {
                        inlineLinks.removeSubrange(write..<inlineLinks.count)
                    }
                }
            }
            if needsWiki {
                wikiLinks += WikiLinkSpan.parse(in: markdown, paragraph: paragraphNS, cursor: &paragraphCursor)
            }
        }

        let blocks = scanBlocks(in: markdown, body: body) { range, quoteDepth, continues in
            if markdown[range].allSatisfy(\.isWhitespace) {
                finishParagraph()
                return
            }
            if continues, let previous = paragraph, previous.upperBound < markdown.endIndex,
               markdown.index(after: previous.upperBound) == range.lowerBound, depth == quoteDepth {
                paragraph = previous.lowerBound..<range.upperBound
            } else {
                finishParagraph()
                paragraph = range
                depth = quoteDepth
                paragraphInlineStart = inlineLinks.count
            }
            guard hasInline, markdown[range].contains("](") else { return }
            let lineNS = inlineCursor.nsRange(for: range)
            for match in inlinePattern.matches(in: markdown, range: lineNS) {
                guard let markupRange = inlineCursor.range(for: match.range),
                      let labelRange = inlineCursor.range(for: match.range(at: 2)),
                      let destinationRange = inlineCursor.range(for: match.range(at: 3))
                        ?? inlineCursor.range(for: match.range(at: 4)) else { continue }
                inlineLinks.append(.init(
                    markupRange: markupRange, labelRange: labelRange, destinationRange: destinationRange
                ))
            }
        }
        finishParagraph()

        if !wikiLinks.isEmpty && !inlineLinks.isEmpty {
            var index = 0
            wikiLinks = wikiLinks.filter { link in
                while index < inlineLinks.count, inlineLinks[index].markupRange.upperBound <= link.markupRange.lowerBound {
                    index += 1
                }
                return index == inlineLinks.count || !inlineLinks[index].markupRange.overlaps(link.markupRange)
            }
        }
        return (inlineLinks, wikiLinks, blocks)
    }

    private static func forEachWikiParagraph(
        in markdown: String, body: Substring, containing token: String = "[[",
        visit: (Range<String.Index>) -> Void
    ) {
        var paragraph: Range<String.Index>?
        var depth: Int?
        func finishParagraph() {
            if let paragraph, markdown[paragraph].contains(token) {
                visit(paragraph)
            }
            paragraph = nil
        }
        forEachLinkableLine(in: markdown, body: body) { range, quoteDepth, continues in
            if markdown[range].allSatisfy(\.isWhitespace) {
                finishParagraph()
                return
            }
            if continues, let previous = paragraph, previous.upperBound < markdown.endIndex,
               markdown.index(after: previous.upperBound) == range.lowerBound, depth == quoteDepth {
                paragraph = previous.lowerBound..<range.upperBound
            } else {
                finishParagraph()
                paragraph = range
                depth = quoteDepth
            }
        }
        finishParagraph()
    }

    private static func forEachLinkableLine(
        in markdown: String, body: Substring,
        fencedLine: ((Range<String.Index>, FencePart) -> Void)? = nil,
        indentedText: ((String.Index) -> Void)? = nil,
        _ visit: (_ line: Range<String.Index>, _ quoteDepth: Int, _ continuesParagraph: Bool) -> Void
    ) {
        var fence: (marker: Character, length: Int, quoteDepth: Int, listIndent: Int?)?
        var items = OpenItems()
        forEachLine(in: markdown, body: body) { range in
            // Inside a fence, a deeper quote marker is literal text. Only strip
            // the quote container that was already present when the fence opened.
            var block = blockLine(markdown[range], throughQuoteDepth: fence?.quoteDepth)
            if let open = fence {
                let inList = open.listIndent.map { block.column >= $0 || block.content.isEmpty } ?? true
                if block.quoteDepth >= open.quoteDepth, inList {
                    let canClose = open.listIndent.map { block.column <= $0 + 3 } ?? !block.indented
                    if block.quoteDepth == open.quoteDepth, canClose, block.content.first == open.marker {
                        let run = block.content.prefix(while: { $0 == open.marker }).count
                        if run >= open.length, block.content.dropFirst(run).allSatisfy(\.isWhitespace) {
                            fence = nil
                        }
                    }
                    fencedLine?(range, fence == nil ? .closing : .literal)
                    return
                }
                fence = nil
                block = blockLine(markdown[range])
            }
            let content = afterListMarkers(in: block.content)
            let line = items.read(block.content, text: content, column: block.column, quoteDepth: block.quoteDepth)
            guard !line.isCode else { return }
            if line.startsBlock, let marker = content.first, marker == "`" || marker == "~" {
                let run = content.prefix(while: { $0 == marker }).count
                if run >= 3 {
                    fencedLine?(range, .opening)
                    let listIndent = block.indented || content.startIndex != block.content.startIndex ? items.columns.last : nil
                    fence = (marker, run, block.quoteDepth, listIndent)
                    return
                }
            }
            if block.indented { indentedText?(range.lowerBound) }
            visit(range, block.quoteDepth, line.continues)
        }
    }

    private static func forEachLine(
        in markdown: String, body: Substring, _ visit: (Range<String.Index>) -> Void
    ) {
        let utf8 = markdown.utf8
        var lineStart = body.startIndex
        var index = lineStart
        let end = body.endIndex
        while index < end {
            let byte = utf8[index]
            if byte == 0x0A {
                visit(lineStart..<index)
                index = utf8.index(after: index)
                lineStart = index
            } else if byte == 0x0D {
                visit(lineStart..<index)
                index = utf8.index(after: index)
                if index < end, utf8[index] == 0x0A {
                    index = utf8.index(after: index)
                }
                lineStart = index
            } else if byte == 0xC2 {
                let next = utf8.index(after: index)
                if next < end, utf8[next] == 0x85 {
                    visit(lineStart..<index)
                    index = utf8.index(after: next)
                    lineStart = index
                } else {
                    index = next
                }
            } else if byte == 0xE2 {
                let b1 = utf8.index(after: index)
                if b1 < end, utf8[b1] == 0x80 {
                    let b2 = utf8.index(after: b1)
                    if b2 < end, utf8[b2] == 0xA8 || utf8[b2] == 0xA9 {
                        visit(lineStart..<index)
                        index = utf8.index(after: b2)
                        lineStart = index
                        continue
                    }
                }
                index = b1
            } else {
                index = utf8.index(after: index)
            }
        }
        if lineStart < end {
            visit(lineStart..<end)
        }
    }

    /// The list items open around a line. Deep indentation is code on its own,
    /// but inside a list it can be a nested item or more of its text.
    private struct OpenItems {
        /// Columns where the text of each item starts, outermost first.
        private(set) var columns: [Int] = []
        private var quoteDepth = 0
        private var inParagraph = false

        /// Whether the line reads as code, whether a block can start on it
        /// and whether it goes on with the paragraph above. Anything unclear is left
        /// as code: a link in it is not followed or rewritten.
        mutating func read(
            _ line: Substring, text: Substring, column: Int, quoteDepth depth: Int
        ) -> (isCode: Bool, startsBlock: Bool, continues: Bool) {
            if depth != quoteDepth || line.isEmpty { inParagraph = false }
            if depth != quoteDepth { columns = [] }
            quoteDepth = depth
            guard !line.isEmpty else { return (column >= 4, false, false) }
            let wasInParagraph = inParagraph

            let open = columns.prefix { $0 <= column }
            guard column - (open.last ?? 0) < 4 else {
                // Text can go on at any depth. After a break it is a code block.
                if !inParagraph { columns = Array(open) }
                return (!inParagraph || columns.isEmpty, false, inParagraph)
            }
            // A line of === makes the paragraph above a heading.
            let inside = open.count == columns.count
            let divider = isDivider(line) || inParagraph && inside && line.first == "=" && line.allSatisfy { $0 == "=" || $0 == " " }
            let opaque = line.first == ">" || line.hasPrefix("<!--")
            let breaks = divider || opaque || isHeading(text) || text.hasPrefix("```") || text.hasPrefix("~~~")
            // Within a paragraph a number starts a list only if it is 1. "See page\n10. …" goes on.
            let goesOn = inParagraph && inside && line.first?.isNumber == true
                && !line.hasPrefix("1.") && !line.hasPrefix("1)")
            let item = !divider && !goesOn && NoteDocument.listMarkerEnd(in: line) != nil
            // Plain text right below a paragraph belongs to it, however little it is indented.
            if item || breaks || !inParagraph { columns = Array(open) }
            if item {
                var rest = line, at = column
                while let end = NoteDocument.listMarkerEnd(in: rest) {
                    let next = rest[end...].drop(while: { $0 == " " || $0 == "\t" })
                    let marker = NoteDocument.columns(rest[..<end], from: at)
                    at = NoteDocument.columns(rest[end..<next.startIndex], from: marker)
                    guard !next.isEmpty, at <= marker + 4 else {
                        // Empty items and items starting with code both use one column of padding.
                        columns.append(marker + 1)
                        inParagraph = false
                        return (!next.isEmpty, false, false)
                    }
                    columns.append(at)
                    rest = next
                }
            }
            inParagraph = !breaks
            return (column >= 4 && (opaque || columns.isEmpty), true, wasInParagraph && !item && !breaks)
        }

        private func isHeading(_ text: Substring) -> Bool {
            let rest = text.drop(while: { $0 == "#" })
            return (1...6).contains(text.distance(from: text.startIndex, to: rest.startIndex)) && rest.first?.isWhitespace != false
        }

        private func isDivider(_ line: Substring) -> Bool {
            guard let mark = line.first, "-*_".contains(mark) else { return false }
            return line.allSatisfy { $0 == mark || $0 == " " || $0 == "\t" } && line.filter { $0 == mark }.count >= 3
        }
    }

    /// Where text after this prefix starts. A tab reaches the next multiple of four.
    private static func columns(_ prefix: Substring, from start: Int = 0) -> Int {
        prefix.reduce(start) { $1 == "\t" ? ($0 / 4 + 1) * 4 : $0 + 1 }
    }

    private static func afterListMarkers(in line: Substring) -> Substring {
        var content = line
        while let next = afterListMarker(in: content) { content = next }
        return content
    }

    private static func afterListMarker(in content: Substring) -> Substring? {
        guard let markerEnd = listMarkerEnd(in: content) else { return nil }
        let next = content[markerEnd...].drop(while: { " \t".contains($0) })
        return content.distance(from: markerEnd, to: next.startIndex) <= 4 ? next : nil
    }

    private static func listMarkerEnd(in content: Substring) -> String.Index? {
        guard let first = content.first else { return nil }
        let markerEnd: String.Index
        if "-+*".contains(first) {
            markerEnd = content.index(after: content.startIndex)
        } else {
            let number = content.prefix { $0.isASCII && $0.isNumber }
            guard (1...9).contains(number.count), let delimiter = content[number.endIndex...].first,
                  ".)".contains(delimiter) else { return nil }
            markerEnd = content.index(after: number.endIndex)
        }
        guard markerEnd < content.endIndex, " \t".contains(content[markerEnd]) else { return nil }
        return markerEnd
    }

    private static func blockLine(
        _ line: Substring, throughQuoteDepth limit: Int? = nil
    ) -> (content: Substring, quoteDepth: Int, indented: Bool, column: Int) {
        var remainder = line
        var depth = 0
        while true {
            let indentation = remainder.prefix(while: { $0 == " " || $0 == "\t" })
            let content = remainder.dropFirst(indentation.count)
            let isIndented = indentation.count >= 4 || indentation.contains("\t")
            guard depth != limit, !isIndented, content.first == ">" else {
                return (content, depth, isIndented, columns(indentation))
            }
            depth += 1
            remainder = content.dropFirst()
            if remainder.first == " " || remainder.first == "\t" { remainder = remainder.dropFirst() }
        }
    }
}

public struct PassageNote: Sendable {
    public let id: UUID
    public let capturedAt: Date
    public let capturedWith: VaultPath?
    public let capturedWithID: UUID?
    public let reason: String
    public let quote: String
    public let source: VaultPath
    public let page: Int

    public init(
        id: UUID, capturedAt: Date, capturedWith: VaultPath?, capturedWithID: UUID? = nil, reason: String, quote: String,
        source: VaultPath, page: Int
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.capturedWith = capturedWith
        self.capturedWithID = capturedWithID
        self.reason = reason
        self.quote = quote
        self.source = source
        self.page = page
    }

    public func render(at path: VaultPath) throws -> Data {
        guard page > 0, path.name.lowercased().hasSuffix(".md"), !path.isMetadata,
              source.name.lowercased().hasSuffix(".pdf"), !source.isMetadata,
              !reason.contains(where: \.isNewline), capturedWith?.isMetadata != true else {
            throw VaultConventionError.invalidPassage
        }

        let header = try NoteDocument.captureHeader(
            id: id, timestamp: NoteDocument.canonicalCaptureTime(capturedAt), capturedWith: capturedWith,
            capturedWithID: capturedWithID
        )

        let quoted = quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" :
            quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { "> " + Self.escapeMarkdown(String($0)) }
                .joined(separator: "\n")
        let citation = source.markdownLink(from: path, page: page)
        let body = [Self.escapeMarkdown(reason, protectLeadingMarker: true), quoted, citation]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        return Data((header + "\n" + body + "\n").utf8)
    }

    fileprivate static func escapeMarkdown(_ value: String, protectLeadingMarker: Bool = false) -> String {
        var escaped = ""
        let start = protectLeadingMarker ? value.firstIndex(where: { !$0.isWhitespace }) : nil
        for index in value.indices {
            let character = value[index]
            if "\\[]`".contains(character) || (start == index && (character == ">" || character == "~")) {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return escaped
    }
}

extension VaultPath {
    func markdownLink(from note: VaultPath, page: Int? = nil) -> String {
        let title = (name as NSString).deletingPathExtension
        let line = title.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ")
        let label = PassageNote.escapeMarkdown(line) + (page.map { ", p. \($0)" } ?? "")
        let address = relativeLink(from: note, fragment: page.map { "page=\($0)" })
        return "[\(label)](\(address))"
    }
}
