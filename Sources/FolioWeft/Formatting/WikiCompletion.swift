import FolioWeftCore
import Foundation

/// A typed [[ is a request for suggestions, not permission to change the note.
/// Validate the whole unfinished address in the same source coordinates as
/// the link sheet. Existing links and references on that line stay opaque.
struct WikiCompletion {
    let selection: MarkdownSelection
    let query: String

    init?(projection: MarkdownProjection, start: Int, caret: NSRange) {
        guard caret.length == 0, start >= 0, caret.location <= projection.visible.utf16.count,
              caret.location - start >= 2 else { return nil }
        let visible = NSRange(location: start, length: caret.location - start)
        guard let item = MarkdownSelection(projection: projection, visible: visible, completingWikiLink: true),
              item.lines.count == 1, item.range.length == visible.length,
              item.plan(.link).state == .off,
              !item.hasColumnSeparator,
              item.syntax.document.editorAllowsWikiLink(at: item.range.location) else { return nil }
        let typed = item.source.substring(with: item.range)
        guard typed.hasPrefix("[["), item.range.location == 0 || item.source.character(at: item.range.location - 1) != 91,
              NSMaxRange(item.range) == item.source.length || item.source.character(at: NSMaxRange(item.range)) != 93 else {
            return nil
        }
        let name = typed.dropFirst(2)
        guard !name.contains(where: { "[]|\\`".contains($0) || $0.isNewline }),
              !name.dropFirst().contains("#") else { return nil }
        selection = item
        query = String(name)
    }

    var wantsHeadings: Bool { query.hasPrefix("#") }

    /// Build folded search keys once for this opening of the picker. Insert
    /// and display the original spelling, including combining characters.
    struct Choice {
        let target: MarkdownLinkTarget
        let key: String
        let label: Substring

        init(_ target: MarkdownLinkTarget) {
            self.target = target
            switch target {
            case .file(let path):
                let path = Self.fold(path.value)
                key = path
                let start = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
                label = path[start...].dropLast(3)
            default:
                key = Self.fold(target.label)
                label = key[...]
            }
        }

        static func fold(_ text: String) -> String {
            text.utf8.allSatisfy { $0 < 128 } ? text.lowercased() :
                text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
    }

    static func noteChoices(from files: Set<VaultPath>, excluding source: VaultPath) -> [Choice] {
        files.filter {
            $0 != source && !$0.isMetadata && $0.value.suffix(3).lowercased() == ".md"
                && MarkdownLinkTarget.file($0).address(.wiki, from: source) != nil
        }.sorted().map { Choice(.file($0)) }
    }

    func matches(in choices: [Choice], limit: Int) -> [MarkdownLinkTarget] {
        guard limit > 0 else { return [] }
        let term = Choice.fold((wantsHeadings ? String(query.dropFirst()) : query).trimmingCharacters(in: .whitespaces))
        if term.isEmpty { return choices.prefix(limit).map(\.target) }
        // Keep full paths available for disambiguation. Prefer a title match
        // over a folder name and avoid sorting the vault for each keystroke.
        var exact = [MarkdownLinkTarget](), prefixes = [MarkdownLinkTarget](), rest = [MarkdownLinkTarget]()
        let path = term.contains("/") && !wantsHeadings
        for choice in choices {
            if Task.isCancelled { return [] }
            if choice.label == term || choice.key == term || (path && choice.key.dropLast(3) == term) {
                exact.append(choice.target)
                if exact.count == limit { break }
            } else if prefixes.count < limit, choice.label.hasPrefix(term) {
                prefixes.append(choice.target)
            } else if rest.count < limit, choice.key.contains(term) {
                rest.append(choice.target)
            }
        }
        return Array((exact + prefixes + rest).prefix(limit))
    }

    func draft(for target: MarkdownLinkTarget) -> MarkdownLinkDraft? {
        guard let address = target.address(.wiki, from: selection.syntax.document.path) else { return nil }
        var link = MarkdownLinkDraft(selection, existing: nil)
        link.style = .wiki
        link.label = wantsHeadings ? "" : target.label
        link.destination = address
        return link
    }
}

/// One short-lived inventory per typed opener. A slow inventory build can
/// serve the next keystroke without blocking the main thread or being repeated.
actor WikiChoices {
    private let files: Set<VaultPath>
    private var notes: [WikiCompletion.Choice]?
    private var headings: [WikiCompletion.Choice]?

    init(files: Set<VaultPath>) { self.files = files }

    func matches(in projection: MarkdownProjection, start: Int, caret: NSRange) -> [MarkdownLinkTarget]? {
        guard !Task.isCancelled, let item = WikiCompletion(projection: projection, start: start, caret: caret),
              !Task.isCancelled else { return nil }
        let syntax = item.selection.syntax
        if item.wantsHeadings {
            if headings == nil {
                headings = NoteNavigation.linkableHeadings(in: syntax).map { WikiCompletion.Choice(.heading($0)) }
            }
            return item.matches(in: headings ?? [], limit: 5)
        }
        if notes == nil { notes = WikiCompletion.noteChoices(from: files, excluding: syntax.document.path) }
        return item.matches(in: notes ?? [], limit: 5)
    }
}
