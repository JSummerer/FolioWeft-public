import Foundation
import FolioWeftCore

struct MarkdownPlan {
    let state: MarkdownState
    var change: MarkdownChange?

    static func unavailable(_ reason: String) -> Self { Self(state: .unavailable(reason)) }
}

/// All toolbar, menu and keyboard operations start at the *displayed* selection.
/// Intersected lines exclude a next line touched only at its first character.
struct MarkdownSelection {
    struct Line {
        let range: NSRange
        let newline: String
        let block: MarkdownBlock
        var prefix: NSRange { NSRange(location: range.location, length: block.prefix.utf16.count) }
        var body: NSRange {
            NSRange(location: NSMaxRange(prefix), length: range.length - prefix.length - block.blockIDLength)
        }
    }

    let syntax: MarkdownSyntax
    let range: NSRange
    let source: NSString
    let lines: [Line]
    let links: [NSRange]
    let marks: [InlineSpan]
    let restriction: String?
    let structuralRestriction: String?
    let tableCell: PreviewTable.Cell?
    let hasAddress: Bool
    var newline: String {
        if let local = lines.first?.newline, !local.isEmpty { return local }
        return syntax.document.markdown.first(where: \.isNewline).map(String.init) ?? "\n"
    }

    var nextContent: NSRange? {
        guard let last = lines.last else { return nil }
        let start = NSMaxRange(last.range) + last.newline.utf16.count
        let tail = NSRange(location: start, length: source.length - start)
        let next = source.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: [], range: tail)
        return next.location == NSNotFound ? nil : next
    }

    init?(projection: MarkdownProjection, visible: NSRange, completingWikiLink: Bool = false) {
        guard let syntax = projection.syntax, visible.valid(in: projection.visible),
              projection.expandingLinkSelection(visible) == visible else { return nil }
        let range = projection.sourceRange(for: visible)
        guard range.valid(in: projection.source) else { return nil }
        self.syntax = syntax
        self.range = range
        let source = projection.source as NSString
        self.source = source
        var start = 0, end = 0, contentEnd = 0
        var position = range.location
        var touched = [Line]()
        repeat {
            source.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: position, length: 0))
            let line = NSRange(location: start, length: contentEnd - start)
            let ending = source.substring(with: NSRange(location: contentEnd, length: end - contentEnd))
            let block = MarkdownBlock(source.substring(with: line), indentedListText: syntax.indentedListText.contains(start))
            touched.append(Line(range: line, newline: ending, block: block))
            position = end
        } while position < NSMaxRange(range)
        lines = touched
        let table = touched.first(where: { $0.block.isTableRow })
        if table != nil {
            structuralRestriction = "Keep table rows intact. Select text within one cell."
        } else if touched.contains(where: { $0.block.blockIDLength > 0 }) {
            structuralRestriction = "Keep the block ID at the end of its paragraph."
        } else if touched.contains(where: { $0.block.hasCustomBox }) {
            structuralRestriction = "Edit custom task markers in Source."
        } else if touched.contains(where: { $0.block.isCallout }) ||
                    Self.insideCallout(touched[0], in: source, bodyStart: syntax.bodyStart) {
            structuralRestriction = "Keep the callout together. Edit its structure in Source."
        } else {
            structuralRestriction = nil
        }
        hasAddress = touched.contains { line in
            NoteDocument.standaloneWebAddress(source.substring(with: line.range)[...]) != nil
        }
        let extent = NSUnionRange(touched[0].range, touched.last!.range)
        let extentEnd = NSMaxRange(extent)
        links = Self.overlapping(syntax.protectedLinks, with: extent) { $0 }
        marks = Self.overlapping(syntax.inline, with: extent) { $0.range }

        if extent.location < syntax.bodyStart {
            restriction = "Format the note body below Properties."
        } else if let last = syntax.passageEnd, extent.location < last {
            restriction = "This is a saved passage. Format your notes below its citation."
        } else if Self.containsStandalonePageCitation(in: projection.links, extent: extent, extentEnd: extentEnd, source: source) {
            restriction = "Keep a page citation on its own line."
        } else if syntax.multilineCode.intersects(integersIn: extent.location..<NSMaxRange(extent)) {
            restriction = "This line contains inline code spanning multiple lines. Edit it in Source."
        } else if let table, touched.count > 1 || !table.range.encloses(range)
                    || range.location <= table.body.location || range.location >= NSMaxRange(table.range)
                    || source.range(of: "|", range: range).location != NSNotFound
                    || table.block.isTableSeparator {
            restriction = "Select text inside one table cell. The separators are part of the table."
        } else if lines.contains(where: { $0.block.isIndentedCode }) {
            restriction = "Indented code is literal text."
        } else if Self.hasUnparsedLink(in: extent, syntax: syntax, links: links, marks: marks,
                                       completingAt: completingWikiLink ? range.location : nil) {
            restriction = "This line contains link syntax the editor cannot safely change. Edit it in Source."
        } else {
            restriction = nil
        }
        if table != nil, restriction == nil, let grid = PreviewTable(projection, at: visible.location) {
            tableCell = grid.cell(at: visible, in: projection.visible as NSString)
        } else {
            tableCell = nil
        }
    }

    static func overlapping<T>(_ items: [T], with extent: NSRange, range: (T) -> NSRange) -> [T] {
        guard !items.isEmpty else { return [] }
        var low = 0, high = items.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(range(items[mid])) <= extent.location { low = mid + 1 }
            else { high = mid }
        }
        let end = NSMaxRange(extent)
        var result = [T]()
        var index = low
        while index < items.count {
            let item = items[index]
            let span = range(item)
            if span.location >= end { break }
            if extent.overlapsInterior(of: span) { result.append(item) }
            index += 1
        }
        return result
    }

    private static func containsStandalonePageCitation(
        in links: [MarkdownProjection.Link], extent: NSRange, extentEnd: Int, source: NSString
    ) -> Bool {
        guard !links.isEmpty else { return false }
        var low = 0, high = links.count
        while low < high {
            let mid = (low + high) / 2
            if links[mid].sourceRange.location < extent.location { low = mid + 1 }
            else { high = mid }
        }
        var index = low
        while index < links.count {
            let span = links[index]
            if span.sourceRange.location >= extentEnd { break }
            if span.reference.isPageCitation && extent.encloses(span.sourceRange) {
                let line = source.lineRange(for: span.sourceRange)
                if source.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
                    == source.substring(with: span.sourceRange) {
                    return true
                }
            }
            index += 1
        }
        return false
    }

    // The vault parser deliberately ignores deeply indented lines and some
    // destination syntaxes. Decline those lines instead of treating a path as prose.
    private static let linkPunctuation = try! NSRegularExpression(pattern: #"(?<!\\)(?:\]\(|\[\[)"#)

    private static func hasUnparsedLink(in range: NSRange, syntax: MarkdownSyntax,
                                        links: [NSRange], marks: [InlineSpan], completingAt: Int?) -> Bool {
        let matches = linkPunctuation.matches(in: syntax.document.markdown, range: range)
        var index = 0
        var code = 0
        for match in matches {
            let at = match.range.location
            // Only the literal opener just typed is allowed to be incomplete.
            if at == completingAt { continue }
            while index < links.count, NSMaxRange(links[index]) <= at { index += 1 }
            if index < links.count && links[index].encloses(match.range) { continue }
            if syntax.fences.contains(at) { continue }
            while code < marks.count, marks[code].command != .code || NSMaxRange(marks[code].range) <= at { code += 1 }
            if code < marks.count && marks[code].content.encloses(match.range) { continue }
            return true
        }
        return false
    }

    func plan(_ command: MarkdownCommand, kind: CalloutKind = .note) -> MarkdownPlan {
        if let restriction { return .unavailable(restriction) }
        if lines.contains(where: { syntax.fences.contains($0.range.location) }) {
            if command == .fence, let change = removeFence() { return MarkdownPlan(state: .on, change: change) }
            return .unavailable("Code blocks are literal. Select the contents of a plain block to remove its fences.")
        }
        if hasAddress && !(command == .link && lines.count == 1 && range == lines[0].range) {
            return .unavailable("Keep the address intact. Select the whole URL to insert a link.")
        }
        if command == .link {
            if let structuralRestriction, lines[0].block.blockIDLength > 0,
               lines[0].body.length == 0 || !lines[0].body.encloses(range) {
                return .unavailable(structuralRestriction)
            }
            return linkPlan
        }
        if links.contains(where: { range.overlapsInterior(of: $0) && !range.encloses($0) }) {
            return .unavailable("Select the whole link or edit the link in Source.")
        }
        switch command {
        case .bold, .italic, .strike, .highlight, .code: return inlinePlan(command)
        case .toggleTask: return toggleTask()
        case .clear: return clearFormatting()
        case .callout: return calloutPlan(kind)
        default: break
        }
        if let structuralRestriction { return .unavailable(structuralRestriction) }
        switch command {
        case .fence: return insertFence()
        case .divider: return divider()
        default: return blockPlan(command)
        }
    }

    func changes(_ parts: [MarkdownChange.Part], state: MarkdownState = .off) -> MarkdownPlan {
        guard let change = MarkdownChange.combining(parts, in: source, selecting: range) else {
            return .unavailable("No supported formatting here.")
        }
        return MarkdownPlan(state: state, change: change)
    }

    private func blockPlan(_ command: MarkdownCommand) -> MarkdownPlan {
        let affected = lines.filter { !$0.block.isBlank || lines.count == 1 }
        guard !affected.isEmpty else { return .unavailable("Select a line of text.") }
        let state: MarkdownState
        if let kind = command.kind {
            state = MarkdownState(affected.map { $0.block.kind == kind })
        } else if command == .quote {
            state = MarkdownState(affected.map(\.block.quoted))
        } else {
            state = .off
        }
        let remove = state == .on && command != .paragraph
        var parts = [MarkdownChange.Part]()
        for (index, line) in affected.enumerated() {
            let block = line.block
            let prefix: String?
            switch command {
            case .quote: prefix = block.settingQuote(!remove)
            case .indent, .outdent:
                if command == .outdent && !block.canOutdent { continue }
                prefix = block.indenting(command == .indent)
            default:
                guard let kind = command.kind else { return .unavailable("Unsupported style.") }
                prefix = block.setting(remove ? .paragraph : kind, number: index + 1)
            }
            guard let prefix else { return .unavailable("This line needs a manual edit in Source.") }
            if prefix != block.prefix { parts.append((line.prefix, prefix)) }
        }
        if command == .paragraph && parts.isEmpty { return MarkdownPlan(state: .on) }
        return changes(parts, state: state)
    }

    private func toggleTask() -> MarkdownPlan {
        let tasks = lines.compactMap { line -> (range: NSRange, checked: Bool)? in
            guard let status = line.block.taskStatus else { return nil }
            return (NSRange(location: line.range.location + status.offset, length: 1), status.checked)
        }
        guard !tasks.isEmpty else { return .unavailable("Select a task with [ ] or [x].") }
        let state = MarkdownState(tasks.map { $0.checked })
        let complete = state != .on
        let parts = tasks.filter { $0.checked != complete }.map { ($0.range, complete ? "x" : " ") }
        guard let edit = MarkdownChange.combining(parts, in: source, selecting: range) else {
            return .unavailable("Select a task with [ ] or [x].")
        }
        // The one-character substitutions leave even a caret in the box in place.
        return MarkdownPlan(state: state, change: MarkdownChange(
            range: edit.range, replacement: edit.replacement, selection: range))
    }

    /// Return is special only in a genuine item. Shift-Return and a selection
    /// take the ordinary text system path.
    func continuation() -> MarkdownChange? {
        guard restriction == nil, range.length == 0, let line = lines.first,
              !syntax.fences.contains(range.location), range.location >= line.body.location,
              !links.contains(where: { range.overlapsInterior(of: $0) }) else { return nil }
        // Typing after Bold leaves the caret *inside* the closing marks. At
        // the end of the item, Return must leave them with the finished line.
        var at = range.location
        for mark in marks.sorted(by: { $0.closing.location < $1.closing.location })
            where mark.closing.location == at {
            at = NSMaxRange(mark.closing)
        }
        // The block ID belongs to the text before it. The preview hides it.
        if at == NSMaxRange(line.body) { at += line.block.blockIDLength }
        let next = line.block.continuation()
        guard next != nil || at > range.location else { return nil }
        // A split at the start of formatted text belongs before its openers.
        for mark in marks.sorted(by: { $0.opening.location > $1.opening.location })
            where mark.content.location == at {
            at = mark.opening.location
        }
        if line.prefix == line.range && !line.block.isCallout {
            let base = line.block.kind == .paragraph ? line.block.cleared :
                line.block.setting(.paragraph, number: 1) ?? ""
            return MarkdownChange(range: line.prefix, replacement: base,
                                  selection: NSRange(location: line.range.location + base.utf16.count, length: 0))
        }
        if at == line.body.location, let above = line.block.taskAbove {
            let replacement = above.open + newline + above.moved
            return MarkdownChange(range: line.prefix, replacement: replacement,
                                  selection: NSRange(location: line.range.location + replacement.utf16.count, length: 0))
        }
        var insertion = newline + (next ?? "")
        var split = NSRange(location: at, length: 0)
        let surrounding = marks.filter { $0.content.location < at && at < NSMaxRange($0.content) }
            .sorted { $0.opening.location < $1.opening.location }
        if let inner = surrounding.last {
            // Spaces next to the break belong outside the two balanced spans.
            // Keep them verbatim, including an intentional extra space or tab.
            var left = at, right = at
            while left > inner.content.location && [9, 32].contains(source.character(at: left - 1)) { left -= 1 }
            while right < NSMaxRange(inner.content) && [9, 32].contains(source.character(at: right)) { right += 1 }
            let before = source.substring(with: NSRange(location: left, length: at - left))
            let after = source.substring(with: NSRange(location: at, length: right - at))
            split = NSRange(location: left, length: right - left)
            let close = surrounding.reversed().map { source.substring(with: $0.closing) }.joined()
            let open = surrounding.map { source.substring(with: $0.opening) }.joined()
            insertion = close + before + insertion + after + open
        }
        return MarkdownChange(range: split, replacement: insertion,
                              selection: NSRange(location: split.location + insertion.utf16.count, length: 0))
    }

    private func insertFence() -> MarkdownPlan {
        guard links.isEmpty else { return .unavailable("A code block would turn a link into literal text.") }
        let whole = NSUnionRange(lines[0].range, lines.last!.range)
        let content = source.substring(with: whole)
        let chunks: [Substring] = content.split(whereSeparator: \.isNewline)
        let ticks = chunks.map { $0.drop(while: \.isWhitespace).prefix(while: { $0 == "`" }).count }.max() ?? 0
        let fence = String(repeating: "`", count: max(3, ticks + 1))
        let open = fence + newline
        let selection = NSRange(location: range.location + open.utf16.count,
                                length: min(range.length, NSMaxRange(whole) - range.location))
        return MarkdownPlan(state: .off, change: MarkdownChange(
            range: whole, replacement: open + content + newline + fence, selection: selection, fenceDelta: 1))
    }

    private func removeFence() -> MarkdownChange? {
        let content = NSUnionRange(lines[0].range, lines.last!.range)
        guard content.location > syntax.bodyStart, NSMaxRange(content) < source.length else { return nil }
        let previous = source.lineRange(for: NSRange(location: content.location - 1, length: 0))
        let nextStart = NSMaxRange(content) + lines.last!.newline.utf16.count
        let next = source.lineRange(for: NSRange(location: nextStart, length: 0))
        let fence = source.substring(with: previous).trimmingCharacters(in: .newlines)
        guard fence.count >= 3, fence.allSatisfy({ $0 == "`" }) || fence.allSatisfy({ $0 == "~" }),
              source.substring(with: next).trimmingCharacters(in: .newlines) == fence,
              syntax.blocks.contains(where: {
                  $0.closed && $0.opening.location == previous.location && $0.end.location == next.location
              }) else { return nil }
        var edit = MarkdownChange.combining([(previous, ""),
            (NSRange(location: NSMaxRange(content), length: nextStart - NSMaxRange(content) + fence.utf16.count), "")],
            in: source, selecting: range)
        edit?.fenceDelta = -1
        return edit
    }

    private func divider() -> MarkdownPlan {
        guard range.length == 0, let line = lines.first else { return .unavailable("Place the caret on one line.") }
        let lineEnd = NSMaxRange(line.range)
        let text = (line.block.isBlank ? "" : newline + newline) + "***" + newline + newline
        return MarkdownPlan(state: .off, change: MarkdownChange(
            range: NSRange(location: lineEnd, length: 0), replacement: text,
            selection: NSRange(location: lineEnd + text.utf16.count, length: 0)))
    }
}
