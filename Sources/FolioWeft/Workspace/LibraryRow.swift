import FolioWeftCore
import SwiftUI

struct LibraryRow: View {
    let item: LibrarySearch.Item
    let session: VaultSession
    let results: LibrarySearch.Results
    let open: (PassageLocation?) -> Void
    private var match: VaultIndex.LibraryMatch { item.match }
    private var displayed: Int { results.extraHits(for: match) }
    private var terms: Set<String> { results.terms }
    private var selected: Bool { results.cursor == item.id }

    private var node: IndexedNode { match.node }
    private var title: String { node.reason ?? node.title }
    private var snippet: String? {
        guard let text = match.excerpt ?? (node.isTextCapture ? node.body : node.quote) else { return nil }
        let preview = Self.preview(text, showing: terms, pdfTitle: node.kind == .source ? title : nil)
        // A matched Markdown heading often supplied the title itself.
        guard !preview.isEmpty, preview != title else { return nil }
        if preview.hasPrefix("# "), preview.dropFirst(2) == title { return nil }
        // A saved passage lends its quote to the collapsed row. Once the quote
        // itself is visible below, leave the reason on its own paragraph.
        if match.excerpt == nil, node.isPassage, displayed > 0,
           match.hits.dropFirst().prefix(displayed).contains(where: {
               Self.preview($0.excerpt, showing: terms) == "> " + preview
           }) { return nil }
        return preview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if item.id.hit == 0 {
                file
            } else {
                passage(match.hits[item.id.hit], index: item.id.hit)
                if item.id.hit == displayed && match.hits.count > displayed + 1 {
                    Button("Show more matches") { session.librarySearch.showMoreMatches(for: match.path) }
                        .buttonStyle(.link)
                        .padding(.leading, 42)
                        .padding(.vertical, 6)
                }
            }
        }
    }

    private var file: some View {
        let snippet = snippet
        return Button { open(match.location) } label: {
            HStack(alignment: .top, spacing: 12) {
                (node.kind == .source ? PixelGlyph.pdf : .note)
                    .foregroundStyle(node.kind == .source ? WorkspaceTheme.gold :
                                     selected ? WorkspaceTheme.accent : WorkspaceTheme.periwinkle)
                    .frame(width: 16, height: 19)
                VStack(alignment: .leading, spacing: 5) {
                    emphasized(String(title.prefix(400)))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WorkspaceTheme.text)
                        .lineLimit(2)
                        .padding(.trailing, match.hits.count > 1 ? 156 : 0)
                    if let snippet {
                        let quote = node.isPassage && match.excerpt == nil && node.quote != nil
                            && !snippet.hasPrefix("“") && !snippet.hasPrefix("\"")
                        emphasized(quote ? "“\(snippet)”" : snippet)
                            .font(.system(size: 14))
                            .foregroundStyle(WorkspaceTheme.text.opacity(0.88))
                            .lineLimit(2)
                    }
                    details(match.location, showingPath: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? WorkspaceTheme.selection : Color.clear, in: PixelPlate())
            .overlay(alignment: .leading) {
                if selected { WorkspaceTheme.accent.frame(width: 3).padding(.vertical, 9) }
            }
            .contentShape(Rectangle())
        }
        // A resting pointer must leave the keyboard selection unmistakable.
        .buttonStyle(WorkspaceToolStyle(hoverOpacity: 0.07))
        .disabled(unavailable(match.location))
        .help(node.path.value)
        .accessibilityLabel(title)
        .accessibilityValue([snippet, node.path.value, spokenDestination(match.location)]
            .compactMap { $0 }.joined(separator: ". "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("open-\(node.path.value)")
        .overlay(alignment: .topTrailing) {
            if match.hits.count > 1 { morePassages }
        }
    }

    private func unavailable(_ location: PassageLocation?) -> Bool {
        let edits = session.indexingEdits
        return edits.contains(node.path) || node.source.map(edits.contains) == true
            || location?.page.map { edits.contains($0.source) } == true
    }

    private var morePassages: some View {
        let count = match.hits.count - 1
        let label = displayed > 0 ? "Hide matches" : count == 1 ? "1 more match" : "\(count) more matches"
        return Button {
            session.librarySearch.toggleMatches(for: match.path)
        } label: {
            HStack(spacing: 6) {
                Text(label)
                PixelGlyph.chevron.rotationEffect(.degrees(displayed > 0 ? 180 : 0))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 9)
            .frame(height: 27)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
        .help(results.cursor?.path == match.path ? "\(label) (⌘↩)" : label)
        .accessibilityIdentifier("more-passages-\(node.path.value)")
        .padding(.trailing, 7)
        .padding(.top, 6)
    }

    private func passage(_ hit: PassageHit, index: Int) -> some View {
        let text = Self.preview(hit.excerpt, showing: terms, pdfTitle: node.kind == .source ? title : nil)
        let quoted = node.kind == .note && text.hasPrefix("> ")
        return Button { open(hit.location) } label: {
            VStack(alignment: .leading, spacing: 5) {
                emphasized(quoted ? "“\(text.dropFirst(2))”" : text)
                    .font(.system(size: 14))
                    .foregroundStyle(WorkspaceTheme.text.opacity(0.88))
                    .lineLimit(3)
                details(hit.location, showingPath: false)
            }
            .padding(.leading, 20)
            .padding(.trailing, 14)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? WorkspaceTheme.selection : Color.clear, in: PixelPlate())
            .overlay(alignment: .leading) {
                (selected ? WorkspaceTheme.accent : WorkspaceTheme.line)
                    .frame(width: selected ? 3 : 1)
                    .padding(.vertical, selected ? 6 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(hoverOpacity: 0.07))
        .disabled(unavailable(hit.location))
        .accessibilityLabel(hit.excerpt)
        .accessibilityValue(spokenDestination(hit.location))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("open-passage-\(index)-\(node.path.value)")
        .padding(.leading, 22)
    }

    private func spokenDestination(_ location: PassageLocation?) -> String {
        [location?.paragraph.map { "Paragraph \($0)" },
         match.page(at: location).flatMap { _ in (location?.page?.source ?? node.source)?.value },
         match.page(at: location).map { "Opens page \($0)" }, location?.pageIssue?.label]
            .compactMap { $0 }.joined(separator: ". ")
    }

    @ViewBuilder private func details(_ location: PassageLocation?, showingPath: Bool) -> some View {
        let trail = showingPath ? match.displayPath : nil
        let paragraph = match.hits.count > 1 ? location?.paragraph : nil
        if trail != nil || paragraph != nil || location?.pageIssue != nil || match.page(at: location) != nil {
            metadata(trail, paragraph: paragraph, at: location)
        }
    }

    // Keep the passage text and its destination in the same columns across a file.
    private func metadata(_ trail: String?, paragraph: Int?, at location: PassageLocation?) -> some View {
        HStack(spacing: 7) {
            if let trail {
                emphasized(trail)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let number = paragraph {
                if trail != nil { Text("·") }
                Text("Paragraph \(number)").fixedSize()
            }
            Spacer(minLength: 4)
            if let issue = location?.pageIssue {
                Label(issue.label, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize()
                    .help("Check the PDF citations in the note before choosing a page.")
            } else if let page = match.page(at: location) {
                if node.kind == .note, let source = location?.page?.source ?? node.source {
                    PixelGlyph.pdf.foregroundStyle(WorkspaceTheme.gold)
                    emphasized(session.title(for: source))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 300, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(source.value)
                }
                Text("Page \(page)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.gold)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(WorkspaceTheme.gold.opacity(0.12), in: PixelPlate(step: 1))
                    .fixedSize()
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(WorkspaceTheme.muted)
        .monospacedDigit()
    }

    /// Starts just before the first match if two lines would end before it.
    static func preview(_ text: String, showing terms: Set<String>, pdfTitle: String? = nil) -> String {
        var source = text[...]
        // A running PDF header can repeat the title. Keep inline mentions and
        // titles that provide the only text on a matching page.
        if let pdfTitle, let end = source.firstIndex(where: \.isNewline),
           source[..<end].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(pdfTitle) == .orderedSame,
           let next = source[end...].firstIndex(where: { !$0.isWhitespace }) {
            source = source[next...]
        }
        let words = source.prefix(terms.isEmpty ? 280 : 1_200).split(whereSeparator: \.isWhitespace)
        if terms.isEmpty { return words.joined(separator: " ") }
        var length = 0
        for (index, word) in words.enumerated() {
            length += word.count + 1
            guard length > 100 else {
                if contains(word, terms) { break }
                continue
            }
            guard contains(word, terms) else { continue }
            var start = index, lead = 0
            while start > 0, lead + words[start - 1].count < 42 {
                start -= 1
                lead += words[start].count + 1
            }
            let rest = words[start...].joined(separator: " ")
            return (start == 0 || rest.hasPrefix("…") ? rest : "…" + rest).prefix(280).description
        }
        return words.joined(separator: " ").prefix(280).description
    }

    private static func contains(_ word: Substring, _ terms: Set<String>) -> Bool {
        word.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { matches($0, terms) }
    }

    private static func matches(_ word: Substring, _ terms: Set<String>) -> Bool {
        let key = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return terms.contains { key == $0 || ($0.count >= 3 && key.hasPrefix($0)) }
    }

    /// Highlight only visible words from the actual query. The text, including
    /// quotation marks, stays literal in both the editor and VoiceOver.
    private func emphasized(_ text: String) -> Text {
        guard !terms.isEmpty else { return Text(verbatim: text) }
        var result = AttributedString(text)
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            guard Self.matches(word, terms),
                  let range = Range<AttributedString.Index>(word.startIndex..<word.endIndex, in: result) else { continue }
            result[range].foregroundColor = WorkspaceTheme.mint
            result[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(result)
    }
}

extension VaultIndex.LibraryMatch {
    /// Keep a distinct filename for captures and notes titled by a heading.
    /// Help and the accessibility value always carry the exact relative path.
    var displayPath: String? {
        let name = (node.path.name as NSString).deletingPathExtension
        let heading = node.reason ?? node.title
        let folder = node.path.parent?.value.replacingOccurrences(of: "/", with: " / ")
        if name == heading || node.path.name == heading { return folder }
        let file = node.kind == .note ? name : node.path.name
        return folder.map { "\($0) / \(file)" } ?? file
    }

    /// Only metadata-only matches and recents can inherit the file's page.
    /// An uncited paragraph must not advertise another paragraph's citation.
    func page(at location: PassageLocation?) -> Int? {
        location == nil ? node.page : location?.page?.number
    }

    var openHint: String { openHint(at: location) }

    func openHint(at location: PassageLocation?) -> String {
        if node.kind == .source { return "Open PDF" }
        return page(at: location) == nil ? "Open note" : "Open note and PDF"
    }
}

extension PassageLocation.PageIssue {
    var label: String {
        switch self {
        case .unresolved: "Check citation"
        case .multiple: "Multiple pages"
        }
    }
}
