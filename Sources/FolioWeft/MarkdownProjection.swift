import FolioWeftCore
import Foundation

/// Maps editor ranges to the exact Markdown they represent. A rendered link
/// occupies one indivisible source range, even when its visible label is shorter.
struct MarkdownProjection {
    enum Reference {
        case file(NoteLink)
        case wiki(label: String, citation: Bool)

        var isPageCitation: Bool {
            switch self {
            case .file(let link): link.editorPage != nil
            case .wiki(_, let citation): citation
            }
        }
    }

    struct Link {
        let reference: Reference
        let sourceRange: NSRange
        let visibleRange: NSRange
        let isRendered: Bool
    }

    struct Edit {
        let range: NSRange
        let replacement: String
    }

    let source: String
    /// Nil only while AppKit is completing a native edit, before reprojection.
    let syntax: MarkdownSyntax?
    let visible: String
    let visibleBodyStart: Int
    let links: [Link]

    let hiddenPrefix: Int
    private let bodySeparator: String
    private var renderedLinks: [Link] { links.first?.isRendered == true ? links : [] }

    init(_ source: String, at path: VaultPath, sourceMode: Bool) {
        let document = try? NoteDocument(path: path, bytes: Data(source.utf8))
        self.init(source, syntax: document.map(MarkdownSyntax.init), sourceMode: sourceMode)
    }

    /// The other view of the same revision needs new coordinates but the
    /// parser's source ranges, including aliases and fences, stay valid.
    init(_ syntax: MarkdownSyntax, sourceMode: Bool) {
        self.init(syntax.document.markdown, syntax: syntax, sourceMode: sourceMode)
    }

    private init(_ source: String, syntax: MarkdownSyntax?, sourceMode: Bool) {
        self.syntax = syntax
        let document = syntax?.document
        let sourceText = source as NSString
        let bodyStart = syntax?.bodyStart ?? 0
        hiddenPrefix = sourceMode ? 0 : bodyStart
        visibleBodyStart = sourceMode ? bodyStart : 0
        if hiddenPrefix > 0, hiddenPrefix == sourceText.length, source.last?.isNewline == false {
            // A header ending at EOF needs its closing delimiter on a line of its own.
            bodySeparator = source.first(where: \.isNewline).map(String.init) ?? "\n"
        } else {
            bodySeparator = ""
        }

        var cursor = hiddenPrefix
        var position = 0
        var visible = ""
        var links: [Link] = []
        var spans: [(NSRange, Reference)] = (document?.linkSpans ?? []).compactMap { link, range in
            let fileExtension = (link.target.name as NSString).pathExtension.lowercased()
            guard fileExtension == "md" || fileExtension == "pdf", !Self.isImage(range, in: sourceText) else { return nil }
            return (range, .file(link))
        }
        if let wiki = document?.editorWikiPreviews, !wiki.isEmpty {
            spans += wiki.map { ($0.range, .wiki(label: $0.label, citation: $0.citation)) }
            spans.sort { $0.0.location < $1.0.location }
        }
        links.reserveCapacity(spans.count)
        if !sourceMode, !spans.isEmpty {
            visible.reserveCapacity(max(0, source.utf8.count - hiddenPrefix))
        }
        for (range, reference) in spans {
            guard range.location >= cursor else { continue }
            let rendered = !sourceMode
            var visibleRange = range
            if rendered {
                let prefix = sourceText.substring(with: NSRange(location: cursor, length: range.location - cursor))
                let text = switch reference {
                case .file(let link): Self.label(for: link)
                case .wiki(let label, _): label
                }
                position += range.location - cursor
                visibleRange = NSRange(location: position, length: text.utf16.count)
                visible += prefix
                visible += text
                position += visibleRange.length
                cursor = NSMaxRange(range)
            }
            links.append(Link(reference: reference, sourceRange: range, visibleRange: visibleRange, isRendered: rendered))
        }

        self.source = source
        self.visible = cursor == 0 ? source : visible + sourceText.substring(from: cursor)
        self.links = links
    }

    private init(
        source: String, visible: String, visibleBodyStart: Int, links: [Link],
        hiddenPrefix: Int, bodySeparator: String
    ) {
        self.source = source
        self.visible = visible
        syntax = nil
        self.visibleBodyStart = visibleBodyStart
        self.links = links
        self.hiddenPrefix = hiddenPrefix
        self.bodySeparator = bodySeparator
    }

    func sourceRange(for range: NSRange) -> NSRange {
        translate(range, from: \.visibleRange, to: \.sourceRange, prefixDelta: hiddenPrefix)
    }

    func visibleRange(for range: NSRange) -> NSRange {
        translate(range, from: \.sourceRange, to: \.visibleRange, prefixDelta: -hiddenPrefix)
    }

    // Replacement and copy can intentionally cover an entire alias. Simply
    // switching modes must never turn a partial selection into that permission.
    func sourceSelection(for visible: NSRange) -> NSRange {
        let mapped = sourceRange(for: visible)
        if visible.length == 0 || visibleRange(for: mapped) == visible { return mapped }
        return sourceRange(for: NSRange(location: NSMaxRange(visible), length: 0))
    }

    func visibleSelection(for source: NSRange) -> NSRange {
        let mapped = visibleRange(for: source)
        if source.length == 0 || sourceRange(for: mapped) == source { return mapped }
        return visibleRange(for: NSRange(location: NSMaxRange(source), length: 0))
    }

    func expandingLinkSelection(_ range: NSRange) -> NSRange {
        guard !renderedLinks.isEmpty else { return range }
        // The inverse of the rounded source mapping expands only partial aliases.
        return visibleRange(for: sourceRange(for: range))
    }

    func sourceText(for selection: NSRange) -> String {
        (source as NSString).substring(with: sourceRange(for: expandingLinkSelection(selection)))
    }

    func includesRenderedLink(_ range: NSRange) -> Bool {
        let spans = renderedLinks
        guard !spans.isEmpty, range.length > 0 else { return false }
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(spans[mid].visibleRange) <= range.location { low = mid + 1 }
            else { high = mid }
        }
        return low < spans.count && spans[low].visibleRange.location < NSMaxRange(range)
    }

    /// Keep surviving link coordinates while AppKit handles a native edit. This also
    /// maps its selection before a subsequent parse changes the rendered text.
    func applying(_ edits: [Edit]) -> MarkdownProjection? {
        let ordered = edits.sorted { $0.range.location < $1.range.location }
        let text = visible as NSString
        var end = 0
        for edit in ordered {
            guard edit.range.location >= end, edit.range.valid(inUTF16: text),
                  expandingLinkSelection(edit.range) == edit.range else { return nil }
            end = NSMaxRange(edit.range)
        }

        let sourceEdits = ordered.map { edit in
            let range = sourceRange(for: edit.range)
            let separator = edit.replacement.isEmpty || range.location != hiddenPrefix ? "" : bodySeparator
            return Edit(range: range, replacement: separator + edit.replacement)
        }
        let addedSeparator = (sourceEdits.first?.replacement.utf16.count ?? 0)
            - (ordered.first?.replacement.utf16.count ?? 0)
        let updatedSource = Self.replacing(source, with: sourceEdits)
        var surviving = links
        if let first = ordered.first, let last = links.last, first.range.location < NSMaxRange(last.visibleRange) {
            if ordered.count == 1, let visibleEdit = ordered.first, let sourceEdit = sourceEdits.first {
                let visibleEnd = NSMaxRange(visibleEdit.range)
                let visibleDelta = visibleEdit.replacement.utf16.count - visibleEdit.range.length
                let sourceEnd = NSMaxRange(sourceEdit.range)
                let sourceDelta = sourceEdit.replacement.utf16.count - sourceEdit.range.length
                // Binary search to the first link at or after the edit. Earlier links are unchanged.
                var low = 0, high = links.count
                while low < high {
                    let mid = (low + high) / 2
                    if NSMaxRange(links[mid].visibleRange) <= visibleEdit.range.location { low = mid + 1 }
                    else { high = mid }
                }
                var updated = [Link]()
                updated.reserveCapacity(links.count)
                if low > 0 { updated.append(contentsOf: links[..<low]) }
                for index in low..<links.count {
                    let link = links[index]
                    if link.visibleRange.location >= visibleEnd && link.sourceRange.location >= sourceEnd {
                        let shiftedVisible = NSRange(location: link.visibleRange.location + visibleDelta,
                                                     length: link.visibleRange.length)
                        let shiftedSource = NSRange(location: link.sourceRange.location + sourceDelta,
                                                    length: link.sourceRange.length)
                        updated.append(Link(reference: link.reference, sourceRange: shiftedSource,
                                            visibleRange: shiftedVisible, isRendered: link.isRendered))
                    }
                    // Links overlapping the edit are dropped.
                }
                surviving = updated
            } else {
                surviving = links.compactMap { link -> Link? in
                    guard let visibleRange = Self.shift(link.visibleRange, past: ordered),
                          let sourceRange = Self.shift(link.sourceRange, past: sourceEdits) else { return nil }
                    return Link(reference: link.reference, sourceRange: sourceRange, visibleRange: visibleRange,
                                isRendered: link.isRendered)
                }
            }
        }
        return MarkdownProjection(
            source: updatedSource,
            visible: renderedLinks.isEmpty && hiddenPrefix == 0 ? updatedSource : Self.replacing(visible, with: ordered),
            visibleBodyStart: visibleBodyStart,
            links: surviving,
            hiddenPrefix: hiddenPrefix + addedSeparator,
            bodySeparator: addedSeparator > 0 ? "" : bodySeparator
        )
    }

    /// Some accessibility and input methods change the text storage directly. In
    /// that case keep every rendered link outside the possible replacement ranges.
    func acceptingUnreportedChange(to text: String) -> MarkdownProjection? {
        let old = Array(visible.unicodeScalars)
        let new = Array(text.unicodeScalars)
        if old == new { return self }
        let prefix = zip(old, new).prefix { $0.0 == $0.1 }.count
        let sharedTail = zip(old.reversed(), new.reversed()).prefix { $0.0 == $0.1 }.count
        let unchangedCount = min(old.count, new.count, prefix + sharedTail)
        let suffix = unchangedCount - prefix
        let earliestStart = unchangedCount - sharedTail
        let firstPossibleOffset = old.prefix(earliestStart).reduce(0) { $0 + $1.utf16.count }
        let lastPossibleEnd = old.dropLast(suffix).reduce(0) { $0 + $1.utf16.count }
        let affected = NSRange(location: firstPossibleOffset, length: lastPossibleEnd - firstPossibleOffset)
        guard !includesRenderedLink(affected) else { return nil }
        let start = old.prefix(prefix).reduce(0) { $0 + $1.utf16.count }
        let range = NSRange(location: start, length: lastPossibleEnd - start)
        let replacement = String(String.UnicodeScalarView(new[prefix..<(new.count - suffix)]))
        return applying([Edit(range: range, replacement: replacement)])
    }

    private func translate(
        _ range: NSRange, from startKey: KeyPath<Link, NSRange>, to endKey: KeyPath<Link, NSRange>, prefixDelta: Int
    ) -> NSRange {
        func offset(_ location: Int, trailing: Bool?) -> Int {
            // Only the last preceding link determines the accumulated delta.
            let spans = renderedLinks
            var low = 0, high = spans.count
            while low < high {
                let middle = (low + high) / 2
                if spans[middle][keyPath: startKey].location < location { low = middle + 1 }
                else { high = middle }
            }
            guard low > 0 else { return max(0, location + prefixDelta) }
            let from = spans[low - 1][keyPath: startKey], to = spans[low - 1][keyPath: endKey]
            if location >= NSMaxRange(from) { return location - NSMaxRange(from) + NSMaxRange(to) }
            let nearestTrailing = location - from.location > NSMaxRange(from) - location
            return (trailing ?? nearestTrailing) ? NSMaxRange(to) : to.location
        }
        let start = offset(range.location, trailing: range.length == 0 ? nil : false)
        let end = offset(NSMaxRange(range), trailing: range.length == 0 ? nil : true)
        return NSRange(location: start, length: end - start)
    }

    private static func shift(_ range: NSRange, past edits: [Edit]) -> NSRange? {
        var offset = 0
        for edit in edits {
            if NSMaxRange(edit.range) <= range.location {
                offset += edit.replacement.utf16.count - edit.range.length
            } else if edit.range.location < NSMaxRange(range) {
                return nil
            } else {
                break
            }
        }
        return NSRange(location: range.location + offset, length: range.length)
    }

    private static func replacing(_ text: String, with edits: [Edit]) -> String {
        // Keep ordinary typing in the string's native representation. Bridging
        // a long Unicode document through NSMutableString twice per keystroke
        // costs more than the edit. Disjoint edits still use fixed UTF-16 offsets.
        if edits.count == 1, let edit = edits.first, let range = Range(edit.range, in: text) {
            var result = text
            result.replaceSubrange(range, with: edit.replacement)
            return result
        }
        let result = NSMutableString(string: text)
        for edit in edits.reversed() {
            result.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return result as String
    }

    private static func label(for link: NoteLink) -> String {
        let label = link.label.utf8.contains(92) ? link.label.replacingOccurrences(
            of: #"\\([[:punct:]])"#, with: "$1", options: .regularExpression
        ) : link.label
        guard label.allSatisfy(\.isWhitespace) else { return label }
        let title = (link.target.name as NSString).deletingPathExtension
        return link.pdfPage.map { "\(title), p. \($0)" } ?? title
    }

    static func isImage(_ range: NSRange, in source: NSString) -> Bool {
        guard range.location > 0, source.character(at: range.location - 1) == 33 else { return false }
        var escapes = 0
        var index = range.location - 1
        while index > 0, source.character(at: index - 1) == 92 {
            escapes += 1
            index -= 1
        }
        return escapes % 2 == 0
    }
}
