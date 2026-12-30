import Foundation
import FolioWeftCore

/// The dialog edits the label and address explicitly. Titles, original angle
/// brackets and whitespace outside those fields stay byte-for-byte intact.
struct MarkdownLinkDraft {
    enum Style { case markdown, wiki }

    let source: NSString
    let range: NSRange
    let existing: NoteDocument.EditorLink?
    let existingWiki: NSRange?
    let hasColumnSeparator: Bool
    var style: Style
    var label: String
    var destination: String
    var original: NSRange? { existing?.markup ?? existingWiki }
    private var suggestedLabel: String?

    /// A chosen file names the link only while the owner hasn't.
    mutating func suggest(label suggestion: String) {
        guard label.isEmpty || label == suggestedLabel else { return }
        label = suggestion
        suggestedLabel = suggestion
    }

    init(_ selection: MarkdownSelection, existing: NoteDocument.EditorLink?) {
        self.existing = existing
        hasColumnSeparator = selection.hasColumnSeparator
        source = selection.source
        existingWiki = existing == nil ? selection.editableWiki : nil
        style = existingWiki == nil ? .markdown : .wiki
        range = existing?.markup ?? existingWiki ?? selection.range
        if let existing {
            label = Self.plainLabel(selection.source.substring(with: existing.label))
            destination = selection.source.substring(with: existing.destination)
        } else if let wiki = existingWiki {
            let parts = selection.source.substring(with: wiki).dropFirst(2).dropLast(2)
                .split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            destination = String(parts[0])
            label = parts.count == 2 ? String(parts[1]) : ""
        } else {
            label = selection.source.substring(with: selection.range)
            if let address = NoteDocument.standaloneWebAddress(label[...]) {
                label = address
                destination = address
            } else {
                destination = ""
            }
        }
    }

    private static func plainLabel(_ value: String) -> String {
        value.replacingOccurrences(of: #"\\([\\\[\]])"#, with: "$1", options: .regularExpression)
    }

    private static func escapedLabel(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
    }

    func change() -> MarkdownChange? {
        if hasColumnSeparator && (style == .wiki || destination.contains("|") || label.contains("|")) { return nil }
        if style == .wiki { return wikiChange() }
        guard existingWiki == nil else { return nil }
        // Spaces inside an angle-delimited path or fragment can be significant.
        let address = destination
        guard !address.allSatisfy(\.isWhitespace),
              !address.contains(where: { $0 == "<" || $0 == ">" || $0.isNewline }),
              !label.contains(where: \.isNewline) else { return nil }
        let markup: String
        let needsAngles = address.contains { $0.isWhitespace || "()\"'".contains($0) }
        if let existing {
            let raw = source.substring(with: existing.label)
            let prefix = Self.plainLabel(raw).utf8.elementsEqual(label.utf8) ? raw : Self.escapedLabel(label)
            let middle = NSRange(location: NSMaxRange(existing.label),
                                 length: existing.destination.location - NSMaxRange(existing.label))
            let tail = NSRange(location: NSMaxRange(existing.destination),
                               length: NSMaxRange(range) - NSMaxRange(existing.destination))
            let separator = source.substring(with: middle)
            let changed = !address.utf8.elementsEqual(source.substring(with: existing.destination).utf8)
            let value = changed && needsAngles && !separator.hasSuffix("<") ? "<\(address)>" : address
            markup = "[" + prefix + separator + value + source.substring(with: tail)
            guard !markup.utf8.elementsEqual(source.substring(with: range).utf8) else { return nil }
        } else {
            let value = needsAngles ? "<\(address)>" : address
            let title = Self.escapedLabel(label.isEmpty ? address : label)
            markup = "[\(title)](\(value))"
        }
        let after = NSRange(location: range.location + markup.utf16.count, length: 0)
        return MarkdownChange(range: range, replacement: markup, selection: after)
    }

    private func wikiChange() -> MarkdownChange? {
        guard existing == nil, !destination.allSatisfy(\.isWhitespace), !destination.contains("://"),
              !destination.contains(where: { "[]|\\`".contains($0) || $0.isNewline }),
              !label.contains(where: { "[]".contains($0) || $0.isNewline }) else { return nil }
        let old = existingWiki.map { source.substring(with: $0) }
        let separator = label.isEmpty && old?.hasSuffix("|]]") != true ? "" : "|"
        let markup = "[[" + destination + separator + label + "]]"
        guard old?.utf8.elementsEqual(markup.utf8) != true else { return nil }
        return MarkdownChange(range: range, replacement: markup,
                              selection: NSRange(location: range.location + markup.utf16.count, length: 0))
    }
}

extension MarkdownSelection {
    // A generated alias contains a pipe. Do not turn another cell in a
    // table into a new column. Pipes in existing aliases are already owned.
    var hasColumnSeparator: Bool {
        guard lines.count == 1 else { return true }
        let line = lines[0].range
        var start = line.location
        for link in links {
            guard line.encloses(link), link.location >= start else { return true }
            let before = NSRange(location: start, length: link.location - start)
            if source.range(of: "|", range: before).location != NSNotFound { return true }
            start = NSMaxRange(link)
        }
        let rest = NSRange(location: start, length: NSMaxRange(line) - start)
        return source.range(of: "|", range: rest).location != NSNotFound
    }

    func wikiLinkState(for link: MarkdownState) -> MarkdownState {
        if let reason = link.reason { return .unavailable(reason) }
        guard !hasColumnSeparator else { return .unavailable("Use a Markdown link to keep table columns intact.") }
        guard !hasAddress else { return .unavailable("Use Link for a web address.") }
        if link == .on && editableWiki == nil { return .unavailable("Use Link to edit this Markdown address.") }
        return link
    }

    /// Only a literal web URL pasted over plain prose is a link gesture.
    /// A URL at the caret, a code example or a paste with surrounding text
    /// remains an ordinary paste. No title lookup or network request is made.
    func linkForPaste(_ text: String) -> MarkdownLinkDraft? {
        guard range.length > 0, lines.count == 1, !hasAddress, plan(.link).state == .off,
              !text.contains(where: \.isWhitespace), let address = URLComponents(string: text),
              let scheme = address.scheme?.lowercased(), scheme == "http" || scheme == "https",
              address.host?.isEmpty == false, address.user == nil, address.password == nil else { return nil }
        let label = source.substring(with: range)
        guard label.first?.isWhitespace == false, label.last?.isWhitespace == false,
              !label.contains("://"), !label.contains("]"), !label.contains("[") else { return nil }
        var link = MarkdownLinkDraft(self, existing: nil)
        link.destination = text
        return link
    }

    var editableLink: NoteDocument.EditorLink? {
        syntax.links.first { link in
            guard range == link.markup || (range.length == 0 && link.markup.encloses(range)) else { return false }
            return !MarkdownProjection.isImage(link.markup, in: source)
        }
    }

    var editableWiki: NSRange? {
        syntax.wikiLinks.first { range == $0 || (range.length == 0 && $0.encloses(range)) }
    }

    var linkPlan: MarkdownPlan {
        guard lines.count == 1, lines[0].range.encloses(range) else {
            return .unavailable("Select text on a single line.")
        }
        if editableLink != nil || editableWiki != nil { return MarkdownPlan(state: .on) }
        guard range.location >= lines[0].body.location,
              !links.contains(where: { range.overlapsInterior(of: $0) }),
              !marks.contains(where: { $0.range.overlapsInterior(of: range) && ($0.command == .code || !$0.content.encloses(range)) })
        else { return .unavailable("Select plain text or one complete Markdown link.") }
        if range.location > 0 && [33, 92].contains(source.character(at: range.location - 1)) {
            return .unavailable("Insert the link away from an image or escape marker.")
        }
        return MarkdownPlan(state: .off)
    }

    /// Reparse once at the real path before publishing a revision. The same
    /// projection supplies the display, so a failed check leaves no undo entry.
    func applying(_ edit: MarkdownChange, sourceMode: Bool, link: MarkdownLinkDraft? = nil) -> MarkdownProjection? {
        guard let source = edit.applied(to: syntax.document.markdown) else { return nil }
        let result = MarkdownProjection(source, at: syntax.document.path, sourceMode: sourceMode)
        let inserted = link.map { _ in NSRange(location: edit.range.location, length: edit.replacement.utf16.count) }
        guard result.syntax?.preservesContent(of: syntax, change: edit,
                                              editingLink: link?.original, newLink: inserted) == true
        else { return nil }
        return result
    }
}
