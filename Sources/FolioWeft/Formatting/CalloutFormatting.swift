import Foundation

/// Only offer types that have an unambiguous portable spelling. A vault
/// can define others. Leave their headers, metadata and fold flags alone.
enum CalloutKind: String, CaseIterable {
    case note, tip, important, warning, question, example, success

    var title: String { rawValue.capitalized }
    var marker: String { "> [!\(rawValue)] " }
    var symbol: String {
        switch self {
        case .note: "note.text"
        case .tip: "lightbulb"
        case .important: "exclamationmark.circle"
        case .warning: "exclamationmark.triangle"
        case .question: "questionmark.circle"
        case .example: "list.bullet.rectangle"
        case .success: "checkmark.circle"
        }
    }

    /// The range identifies only the type. The rest of the marker stays
    /// unchanged, including optional +/- and whitespace before the title.
    init?(prefix: String) {
        guard prefix.hasPrefix("> [!"), let end = prefix.firstIndex(of: "]") else { return nil }
        self.init(rawValue: String(prefix[..<end].dropFirst(4)).lowercased())
    }
}

extension MarkdownSelection {
    // A selection may begin in a quoted body several lines below its header.
    // Only look back through that contiguous quote, never through ordinary text.
    static func insideCallout(_ line: Line, in source: NSString, bodyStart: Int) -> Bool {
        guard line.block.quoted else { return false }
        var start = line.range.location
        while start > bodyStart {
            let previous = source.lineRange(for: NSRange(location: start - 1, length: 0))
            let block = MarkdownBlock(source.substring(with: previous))
            if !block.quoted { break }
            if block.isCallout { return true }
            start = previous.location
        }
        return false
    }

    /// Changing the type is narrower than removing a callout. Select its
    /// header or a range starting there, never infer a header from body text.
    var calloutKind: CalloutKind? {
        guard restriction == nil, !hasAddress, let line = lines.first, line.block.isCallout,
              lines.allSatisfy({ $0.block.quoted && !syntax.fences.contains($0.range.location) }),
              !lines.dropFirst().contains(where: { $0.block.isCallout }) else { return nil }
        return CalloutKind(prefix: line.block.prefix)
    }

    func chooseCallout(_ kind: CalloutKind) -> MarkdownPlan {
        if let current = calloutKind {
            if current == kind { return MarkdownPlan(state: .on) }
            let name = NSRange(location: lines[0].range.location + 4, length: current.rawValue.utf16.count)
            return changes([(name, kind.rawValue)])
        }
        // Run the same protection checks as Note Callout before inserting
        // another type. Never reclassify a custom or partial callout.
        return plan(.callout, kind: kind)
    }

    func calloutPlan(_ kind: CalloutKind) -> MarkdownPlan {
        let header = kind.marker
        let first = lines[0]
        let last = lines[lines.count - 1]
        let after = NSMaxRange(last.range) + last.newline.utf16.count
        func quoted(at offset: Int) -> Bool {
            guard offset >= syntax.bodyStart, offset < source.length else { return false }
            let adjacent = source.lineRange(for: NSRange(location: offset, length: 0))
            return MarkdownBlock(source.substring(with: adjacent)).quoted
        }
        guard !quoted(at: first.range.location - 1), !quoted(at: after) else {
            return .unavailable("Select the entire callout or a paragraph separate from other quotes.")
        }
        if first.block.isCallout {
            // Only reverse the simple form this command produces. Preserve
            // custom types, collapse flags, nested containers and spacing.
            var parts = [MarkdownChange.Part]()
            for (index, line) in lines.enumerated() {
                let marker = index == 0 ? header : "> "
                let text = source.substring(with: line.range)
                guard text.hasPrefix(marker), index == 0 || !line.block.isCallout,
                      MarkdownBlock(String(text.dropFirst(marker.count))).canBecomeCallout else {
                    return .unavailable("Edit custom or nested callouts in Source.")
                }
                parts.append((NSRange(location: line.range.location, length: marker.utf16.count), ""))
            }
            return changes(parts, state: .on)
        }

        guard lines.allSatisfy({ $0.block.canBecomeCallout }) else {
            return .unavailable("Select ordinary paragraphs for a callout.")
        }
        if first.block.isBlank && lines.count == 1 && range.length == 0 {
            if let next = nextContent, source.character(at: next.location) == 94 {
                return .unavailable("Keep the block ID with the preceding paragraph.")
            }
            let title = "Title"
            let start = first.range.location
            return MarkdownPlan(state: .off, change: MarkdownChange(
                range: NSRange(location: start, length: 0), replacement: header + title,
                selection: NSRange(location: start + header.utf16.count, length: title.utf16.count)))
        }
        guard !first.block.isBlank else { return .unavailable("Start with a title line.") }
        var parts = [MarkdownChange.Part]()
        for (index, line) in lines.enumerated() {
            if index > 0, source.substring(with: line.body).hasPrefix("[!") {
                return .unavailable("Edit nested callouts in Source.")
            }
            parts.append((NSRange(location: line.range.location, length: 0), index == 0 ? header : "> "))
        }
        return changes(parts)
    }
}
