import Foundation

extension MarkdownSelection {
    /// Inspect position without building a table while the caret moves.
    var tableState: MarkdownState {
        if let reason = restriction ?? structuralRestriction { return .unavailable(reason) }
        let prompt = "Place the caret on a blank line or the last line of an ordinary paragraph."
        guard range.length == 0, let line = lines.first else { return .unavailable(prompt) }
        let block = line.block
        guard !syntax.fences.contains(line.range.location), !hasAddress, links.isEmpty,
              block.isBlank || (block.kind == .paragraph && block.prefix.isEmpty &&
                  block.setting(.paragraph, number: 1) != nil &&
                  source.rangeOfCharacter(from: CharacterSet(charactersIn: "|[]"), options: [], range: line.range)
                    .location == NSNotFound)
        else { return .unavailable(prompt) }

        if let next = nextContent {
            // A blank line can still belong to a loose list, indented code,
            // or the space between a block and its standalone ^id.
            let extent = source.lineRange(for: next)
            let text = source.substring(with: extent).trimmingCharacters(in: .newlines)
            let following = MarkdownBlock(text)
            guard extent.location == next.location, !following.isList, !following.quoted, !text.hasPrefix("^")
            else { return .unavailable("Insert the table away from lists, quotes, indented text and block IDs.") }
            if !block.isBlank && extent.location == NSMaxRange(line.range) + line.newline.utf16.count {
                return .unavailable(prompt)
            }
        }
        return .off
    }

    /// Rows count the blank body rows. Leave the first heading selected for typing.
    func tablePlan(columns: Int, rows: Int) -> MarkdownPlan {
        guard (1...8).contains(columns), (1...8).contains(rows) else {
            return .unavailable("Choose 1 to 8 columns and 1 to 8 rows.")
        }
        if let reason = tableState.reason { return .unavailable(reason) }
        let line = lines[0], block = line.block
        let end = NSMaxRange(line.range)
        let separator = newline
        let suffix = nextContent?.location == end + line.newline.utf16.count ? separator : ""
        var prefix = separator + separator
        if block.isBlank {
            let alreadySeparated = line.range.location == syntax.bodyStart ||
                source.substring(with: source.lineRange(for: NSRange(location: line.range.location - 1, length: 0)))
                    .allSatisfy(\.isWhitespace)
            prefix = line.range.length == 0 && alreadySeparated ? "" : separator
        }
        let headings = (1...columns).map { "Column \($0)" }
        let header = "| " + headings.joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: " --- |", count: columns)
        let row = "|" + String(repeating: "   |", count: columns)
        let table = header + separator + rule + String(repeating: separator + row, count: rows)
        let selection = NSRange(location: end + prefix.utf16.count + 2, length: headings[0].utf16.count)
        return MarkdownPlan(state: .off, change: MarkdownChange(
            range: NSRange(location: end, length: 0), replacement: prefix + table + suffix, selection: selection))
    }
}
