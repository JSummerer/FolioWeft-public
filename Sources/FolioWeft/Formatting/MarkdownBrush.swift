import Foundation

/// A brush carries only formatting. The destination supplies all text and links.
struct MarkdownBrush: Equatable, Sendable {
    private let styles: [MarkdownCommand]
    var title: String { styles.map(\.title).joined(separator: " + ") }

    init?(sampling selection: MarkdownSelection) {
        guard selection.lines.count == 1, selection.structuralRestriction == nil,
              let inline = Self.uniformStyles(in: selection) else { return nil }
        let line = selection.lines[0]
        if inline.isEmpty {
            guard case .heading(let level) = line.block.kind, line.body.length > 0,
                  line.range.encloses(selection.range) else { return nil }
            styles = [.heading(level)]
        } else {
            guard line.body.encloses(selection.range) else { return nil }
            styles = inline
        }
        guard styles.allSatisfy({ selection.plan($0).state == .on }) else { return nil }
    }

    /// Peel exact wrappers in outside-in order. Every span touching the sample
    /// must cover the entire remaining phrase, including for a nested caret.
    private static func uniformStyles(in selection: MarkdownSelection) -> [MarkdownCommand]? {
        var inner = selection.range
        for mark in selection.marks.reversed() where mark.range == inner { inner = mark.content }
        var active = Set<MarkdownCommand>()
        for mark in selection.marks where mark.range.overlapsInterior(of: selection.range) {
            guard mark.content.encloses(inner), active.insert(mark.command).inserted else { return nil }
        }
        guard active.count <= 1 || active == [.bold, .italic] else { return nil }
        return MarkdownCommand.inline.filter(active.contains)
    }

    func plan(for selection: MarkdownSelection) -> MarkdownPlan {
        if let reason = selection.restriction ?? selection.structuralRestriction { return .unavailable(reason) }
        let target = selection.range
        guard target.length > 0, selection.lines.count == 1, selection.lines[0].body.encloses(target),
              !selection.source.substring(with: target).allSatisfy(\.isWhitespace) else {
            return .unavailable("Select a phrase on one line to apply \(title).")
        }
        guard let current = Self.uniformStyles(in: selection) else {
            return .unavailable("Select text with one consistent style.")
        }
        if case .heading(let level) = styles[0] {
            let block = selection.lines[0].block
            guard block.kind != .heading(level) else { return .unavailable("This line is already \(title).") }
            guard block.kind == .paragraph else { return .unavailable("Select text in an ordinary paragraph.") }
            return selection.plan(.heading(level))
        }

        let missing = styles.filter { !current.contains($0) }
        guard !missing.isEmpty else { return .unavailable("This text already has \(title).") }
        guard current.isEmpty || (!current.contains(.code) && !missing.contains(.code)) else {
            return .unavailable("Keep inline code separate from other formatting.")
        }

        // Ask the regular commands for their delimiters, including code padding.
        // Accept only pure wrappers, never a toggle or mixed-style normalization.
        let phrase = selection.source.substring(with: target)
        var replacement = phrase
        var selected = target
        for style in missing {
            let plan = selection.plan(style)
            if let reason = plan.state.reason { return .unavailable(reason) }
            guard plan.state == .off, let edit = plan.change, edit.range == target,
                  edit.selection.length == target.length else {
                return .unavailable("Select just the text inside the formatting marks.")
            }
            let offset = edit.selection.location - target.location
            let inner = NSRange(location: offset, length: target.length)
            guard inner.valid(in: edit.replacement),
                  (edit.replacement as NSString).substring(with: inner).utf8.elementsEqual(phrase.utf8) else {
                return .unavailable("Choose text that can keep its original spelling and spacing.")
            }
            replacement = (edit.replacement as NSString).replacingCharacters(in: inner, with: replacement)
            selected.location += offset
        }
        let change = MarkdownChange(range: target, replacement: replacement, selection: selected)

        // Adjacent delimiters can join and change which words are styled. Check
        // that line here. The editor still validates the entire note on commit.
        let line = selection.lines[0].range
        let before = selection.source.substring(with: line) as NSString
        let local = NSRange(location: target.location - line.location, length: target.length)
        let text = before.replacingCharacters(in: local, with: replacement)
        let preview = MarkdownProjection(text, at: selection.syntax.document.path, sourceMode: true)
        selected.location -= line.location
        guard let after = MarkdownSelection(projection: preview, visible: selected),
              after.marks.count == selection.marks.count + missing.count,
              let result = Self.uniformStyles(in: after), Set(result) == Set(current + missing) else {
            return .unavailable("Select text away from conflicting formatting marks.")
        }
        // A delimiter can pair with a more distant unmatched run. The new
        // marks must wrap exactly the intended phrase, not just include it.
        // In ***text*** the parser can swap the nesting order of bold and
        // italic. Compare their combined extent when they share the phrase.
        func wrapped(_ range: NSRange, by marks: [InlineSpan]) -> NSRange {
            marks.reduce(range) { inner, mark in mark.content == inner ? mark.range : inner }
        }
        let original = wrapped(target, by: selection.marks)
        let resultRange = wrapped(selected, by: after.marks)
        guard resultRange.location == original.location - line.location,
              resultRange.length == original.length + replacement.utf16.count - target.length else {
            return .unavailable("This style would extend past the selection.")
        }
        return MarkdownPlan(state: .off, change: change)
    }
}
