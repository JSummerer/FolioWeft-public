import Foundation

extension NoteDocument {
    /// Keep a wikilink's alias independent of resolution. Duplicate and missing
    /// files must have the same editing boundaries as uniquely named files.
    package var editorWikiPreviews: [(range: NSRange, label: String, citation: Bool)] {
        var cursor = UTF16Cursor(markdown)
        return wikilinks.map { span in
            (cursor.nsRange(for: span.markupRange), span.alias(in: markdown) ?? span.name,
             NoteRelationshipResolver.isPDF(span.destination) && span.fragment?.hasPrefix("page=") == true)
        }
    }

    /// Resolve only on an explicit click, against the editor's current files.
    package func editorWikiLink(at offset: Int, files: Set<VaultPath>) -> NoteLink? {
        guard offset >= 0,
              let position = markdown.utf16.index(markdown.startIndex, offsetBy: offset, limitedBy: markdown.endIndex)
        else { return nil }
        var low = 0, high = wikilinks.count
        while low < high {
            let mid = (low + high) / 2
            if wikilinks[mid].markupRange.upperBound <= position { low = mid + 1 }
            else { high = mid }
        }
        guard low < wikilinks.count, wikilinks[low].markupRange.contains(position) else { return nil }
        let span = wikilinks[low]
        let resolver = NoteRelationshipResolver(notePaths: files)
        return resolver.wikiTarget(span.destination, from: path)?.target.map { span.link(to: $0, in: markdown) }
    }
}

extension NoteLink {
    /// The Markdown parser retains the full URL in destination. Wikilinks
    /// keep the fragment separately, with literal percent signs in headings.
    package var editorAnchor: String? {
        guard let fragment, !fragment.isEmpty else { return nil }
        return destination.contains("#") ? fragment.removingPercentEncoding ?? fragment : fragment
    }

    /// Obsidian's PDF selection links include coordinates after the page.
    /// PDFKit opens the page. No conversion or text highlight is implied.
    package var editorPage: Int? {
        if let page = pdfPage { return page }
        guard target.name.lowercased().hasSuffix(".pdf") else { return nil }
        return Self.selectionPage(in: fragment)
    }

    static func selectionPage(in fragment: String?) -> Int? {
        guard let fragment, fragment.hasPrefix("page="),
              let divider = fragment.range(of: "&selection=") else { return nil }
        let digits = fragment[fragment.index(fragment.startIndex, offsetBy: 5)..<divider.lowerBound]
        let selection = fragment[divider.upperBound...].split(separator: ",", omittingEmptySubsequences: false)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let page = Int(digits), page > 0,
              selection.count == 4, selection.allSatisfy({
                  !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
              }) else { return nil }
        return page
    }
}
