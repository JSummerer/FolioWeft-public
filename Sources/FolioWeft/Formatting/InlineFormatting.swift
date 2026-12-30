import Foundation
import FolioWeftCore

extension MarkdownSelection {
    private static let ambiguous = MarkdownPlan.unavailable("Select complete formatting marks or just the text inside them.")

    func inlinePlan(_ command: MarkdownCommand) -> MarkdownPlan {
        let marker: String
        switch command {
        case .bold: marker = "**"
        case .italic: marker = "*"
        case .strike: marker = "~~"
        case .highlight: marker = "=="
        case .code: marker = "`"
        default: return Self.ambiguous
        }
        if let empty = emptyPair(marker) { return empty }
        if range.length == 0, (emptyPair("**") ?? emptyPair("*") ?? emptyPair("`")) != nil {
            return .unavailable("Type between the empty marks first.")
        }
        if range.length == 0, !lines[0].body.encloses(range) ||
            (lines[0].body.length == 0 && lines[0].block.blockIDLength > 0) {
            return .unavailable("Place the caret in the line text.")
        }

        // Treat each nonempty line independently. For a mixed selection fill in
        // the missing style, leaving already formatted lines alone.
        var additions = [MarkdownChange.Part]()
        var removals = [MarkdownChange.Part]()
        var active = [Bool]()
        var includeMarkers = lines.count > 1
        var joined: NSRange?
        var markEnd = 0, linkIndex = 0
        for line in lines {
            guard let target = inlineTarget(on: line, trim: command != .code) else { continue }
            // The scanner emits complete lines in order, even when nested
            // spans close inside out. Visit each line's spans only once.
            let markStart = markEnd
            while markEnd < marks.count, marks[markEnd].closing.location < NSMaxRange(line.range) { markEnd += 1 }
            let touching = marks[markStart..<markEnd].filter { $0.range.overlapsInterior(of: target) }
            if touching.contains(where: {
                !$0.content.encloses(target) && !target.encloses($0.range)
            }) { return Self.ambiguous }
            // A selection may include every delimiter of a nested span, e.g.
            // ***word***. Peel only wrappers that exactly cover that selection.
            var inner = target
            while let wrapper = touching.first(where: { $0.range == inner }) { inner = wrapper.content }
            if let same = touching.first(where: { $0.command == command && $0.content.encloses(inner) }) {
                active.append(true)
                removals += removing(same, from: target, among: touching, on: line)
                continue
            }
            if touching.contains(where: { $0.command == .code && $0.range.encloses(target) }) {
                return .unavailable("Inline code is literal text.")
            }
            if target.length == 0 && !touching.isEmpty {
                return .unavailable("Select the text to combine styles.")
            }
            if command == .code {
                while linkIndex < links.count, NSMaxRange(links[linkIndex]) <= target.location { linkIndex += 1 }
                if linkIndex < links.count && links[linkIndex].overlapsInterior(of: target) {
                    return .unavailable("Code would hide the link.")
                }
            }
            guard !escaped(target.location), !escaped(NSMaxRange(target)) else {
                return .unavailable("Include the escape character or move the selection.")
            }
            let inside = touching.filter { $0.command == command && target.encloses($0.range) }
            let hasOpening = inside.contains { $0.range.location == target.location }
            let hasClosing = inside.contains { NSMaxRange($0.range) == NSMaxRange(target) }
            // Two pairs in a row would read as literal marks. Join the neighbor instead.
            let (opening, closing) = command == .code ? codeMarkers(for: target) : (marker, marker)
            let neighbors = lines.count > 1 ? [] : marks[markStart..<markEnd].filter { $0.command == command && source.substring(with: $0.opening) == opening }
            let before = neighbors.first { NSMaxRange($0.range) == target.location }
            let after = neighbors.first { $0.range.location == NSMaxRange(target) }
            if before != nil || after != nil {
                // One mark of the pair is far away now. Select the text alone.
                let start = inside.first { $0.range.location == target.location }.map { NSMaxRange($0.opening) } ?? target.location
                let end = inside.first { NSMaxRange($0.range) == NSMaxRange(target) }?.closing.location ?? NSMaxRange(target)
                joined = NSRange(location: start, length: max(0, end - start))
            }
            if command == .highlight {
                let end = NSMaxRange(target)
                guard InlineSpan.acceptsHighlight(in: source, from: before?.range.location ?? target.location,
                                                  to: after.map { NSMaxRange($0.range) } ?? end),
                      target.length == 0 || hasOpening || source.character(at: target.location) != 61,
                      target.length == 0 || hasClosing || source.character(at: end - 1) != 61,
                      !containsLiteralEquals(in: target, excluding: inside) else {
                    return .unavailable("Highlight whole words away from literal equals signs.")
                }
            }
            if !inside.isEmpty {
                // Normalize both sides together, even for an original underscore pair.
                guard command != .code, touching.allSatisfy({ $0.command == command }) else { return Self.ambiguous }
                for span in inside {
                    additions.append((span.opening, span.range.location == target.location ? marker : ""))
                    additions.append((span.closing, NSMaxRange(span.range) == NSMaxRange(target) ? marker : ""))
                }
            }
            if inner != target || !inside.isEmpty || target != range { includeMarkers = true }
            active.append(false)
            if command == .code && opening.hasPrefix("```") && target.location == line.body.location {
                return .unavailable("These backticks could open a code block. Use Code Block or edit in Source.")
            }
            if target.length == 0 {
                // Avoid a tilde fence or a line of equals under a heading.
                let space = command == .strike || command == .highlight ? " " : ""
                let inner = NSRange(location: target.location + opening.utf16.count, length: space.utf16.count)
                return MarkdownPlan(state: .off, change: MarkdownChange(
                    range: target, replacement: opening + space + closing, selection: inner))
            }
            if !hasOpening {
                additions.append(before.map { ($0.closing, "") } ?? (NSRange(location: target.location, length: 0), opening))
            }
            if !hasClosing {
                additions.append(after.map { ($0.opening, "") } ?? (NSRange(location: NSMaxRange(target), length: 0), closing))
            }
            if !inside.isEmpty { active.append(true) }
        }
        guard !active.isEmpty else { return .unavailable("Select some text.") }
        let state = MarkdownState(active)
        if state == .on { return changes(removals, state: state) }
        guard let change = MarkdownChange.combining(additions, in: source, selecting: joined ?? range,
                                                    includeMarkers: joined == nil && includeMarkers)
        else { return Self.ambiguous }
        return MarkdownPlan(state: state, change: change)
    }

    /// Take a style off the selected words and leave it on the rest. Without a selection,
    /// or if a mark next to the words would not work there, take it off altogether.
    private func removing(_ span: InlineSpan, from target: NSRange, among touching: [InlineSpan],
                          on line: Line) -> [MarkdownChange.Part] {
        let whole: [MarkdownChange.Part] = [(span.opening, ""), (span.closing, "")]
        var part = target
        // The preview shows a word without the marks of its other styles.
        while let wrapper = touching.first(where: { $0.content == part && span.content.encloses($0.range) }) { part = wrapper.range }
        guard part.length > 0, span.content.encloses(part),
              touching.allSatisfy({ $0.range == span.range || part.encloses($0.range) || $0.content.encloses(span.range) })
        else { return whole }
        let content = source.substring(with: span.content) as NSString
        let word = CharacterSet.whitespaces.inverted
        let before = content.rangeOfCharacter(from: word, options: .backwards,
                                              range: NSRange(location: 0, length: part.location - span.content.location))
        let rest = NSMaxRange(part) - span.content.location
        let after = content.rangeOfCharacter(from: word, range: NSRange(location: rest, length: content.length - rest))
        let opening = source.substring(with: span.opening), closing = source.substring(with: span.closing)
        var parts = whole
        if before.location != NSNotFound {
            let end = span.content.location + NSMaxRange(before)
            guard accepts(closing, inside: end - 1, outside: end) else { return whole }
            parts[0] = (NSRange(location: end, length: 0), closing)
        }
        if after.location != NSNotFound {
            let start = span.content.location + after.location
            guard accepts(opening, inside: start, outside: start - 1) else { return whole }
            parts[1] = (NSRange(location: start, length: 0), opening)
        }
        let kept = [before.location, after.location].filter { $0 != NSNotFound }.count
        return reads(parts, on: line, as: span.command, pieces: kept) ? parts : whole
    }

    /// Reads the changed line again. One span has to become its remaining pieces, the others have to stay.
    private func reads(_ parts: [MarkdownChange.Part], on line: Line, as command: MarkdownCommand, pieces: Int) -> Bool {
        func count(_ text: String) -> [MarkdownCommand: Int]? {
            guard let document = try? NoteDocument(path: syntax.document.path, bytes: Data(text.utf8)) else { return nil }
            return Dictionary(grouping: MarkdownSyntax(document).inline, by: \.command).mapValues(\.count)
        }
        let original = source.substring(with: line.range)
        let local = parts.map { (NSRange(location: $0.range.location - line.range.location, length: $0.range.length), $0.text) }
        guard var expected = count(original), expected[command] != nil,
              let changed = MarkdownChange.combining(local, in: original as NSString, selecting: NSRange())?.applied(to: original)
        else { return false }
        expected[command]! += pieces - 1
        return count(changed) == expected.filter { $0.value > 0 }
    }

    /// Other Markdown apps read a mark between inner punctuation and an outer letter as text.
    private func accepts(_ mark: String, inside: Int, outside: Int) -> Bool {
        func kind(at index: Int) -> Int {
            guard index >= 0, index < source.length, let unit = Unicode.Scalar(source.character(at: index)) else { return 2 }
            if CharacterSet.whitespacesAndNewlines.contains(unit) { return 0 }
            return CharacterSet.punctuationCharacters.union(.symbols).contains(unit) ? 1 : 2
        }
        if mark.hasPrefix("`") { return mark == "`" }
        return kind(at: outside) != 2 || (kind(at: inside) == 2 && mark.first != "_" && mark.first != "=")
    }

    private func inlineTarget(on line: Line, trim: Bool) -> NSRange? {
        if range.length == 0 { return range }
        let part = NSIntersectionRange(range, line.body)
        guard part.length > 0 else { return nil }
        if !trim { return part }
        let text = source.substring(with: part)
        let leading = text.prefix(while: \.isWhitespace).utf16.count
        if leading == part.length { return nil }
        let trailing = text.reversed().prefix(while: \.isWhitespace).reduce(0) { $0 + $1.utf16.count }
        return NSRange(location: part.location + leading, length: part.length - leading - trailing)
    }

    private func escaped(_ location: Int) -> Bool {
        var index = location
        while index > 0 && source.character(at: index - 1) == 92 { index -= 1 }
        return (location - index) % 2 == 1
    }

    // Wrapping a==b in more equals can turn the comparison into a closing
    // delimiter. For mixed selections only reuse known highlight pairs.
    private func containsLiteralEquals(in target: NSRange, excluding highlights: [InlineSpan]) -> Bool {
        var start = target.location
        func containsPair(upTo end: Int) -> Bool {
            end - start >= 2 && source.range(of: "==", options: .literal,
                                             range: NSRange(location: start, length: end - start)).location != NSNotFound
        }
        for span in highlights {
            if containsPair(upTo: span.range.location) { return true }
            start = NSMaxRange(span.range)
        }
        return containsPair(upTo: NSMaxRange(target))
    }

    private func emptyPair(_ marker: String) -> MarkdownPlan? {
        let padded = marker == "~~" || marker == "=="
        guard range.length == (padded ? 1 : 0), range.location >= marker.utf16.count else { return nil }
        let pair = NSRange(location: range.location - marker.utf16.count,
                           length: 2 * marker.utf16.count + range.length)
        guard lines[0].body.encloses(pair), !escaped(pair.location),
              pair.location == 0 || source.character(at: pair.location - 1) != marker.utf16.first,
              NSMaxRange(pair) == source.length || source.character(at: NSMaxRange(pair)) != marker.utf16.first,
              source.substring(with: pair) == marker + (padded ? " " : "") + marker,
              !marks.contains(where: { $0.range.overlapsInterior(of: pair) }) else { return nil }
        return MarkdownPlan(state: .on, change: MarkdownChange(
            range: pair, replacement: "", selection: NSRange(location: pair.location, length: 0)))
    }

    private func codeMarkers(for target: NSRange) -> (String, String) {
        let text = source.substring(with: target)
        var maximum = 0, current = 0
        for char in text {
            current = char == "`" ? current + 1 : 0
            maximum = max(maximum, current)
        }
        let ticks = String(repeating: "`", count: maximum + 1)
        let pad = text.first == "`" || text.last == "`" ||
            (text.first == " " && text.last == " " && !text.allSatisfy(\.isWhitespace))
        return pad ? (ticks + " ", " " + ticks) : (ticks, ticks)
    }

    func clearFormatting() -> MarkdownPlan {
        if let empty = emptyPair("==") { return MarkdownPlan(state: .off, change: empty.change) }
        var parts = [MarkdownChange.Part]()
        for span in marks where span.range.overlapsInterior(of: range) {
            guard range.encloses(span.range) || span.content.encloses(range) else { return Self.ambiguous }
            parts += [(span.opening, ""), (span.closing, "")]
        }
        if structuralRestriction == nil {
            for line in lines where range.length == 0 || range.encloses(line.body) {
                if line.block.prefix != line.block.cleared { parts.append((line.prefix, line.block.cleared)) }
            }
        }
        return changes(parts)
    }
}
