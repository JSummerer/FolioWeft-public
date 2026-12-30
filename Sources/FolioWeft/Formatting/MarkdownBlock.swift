import Foundation

/// The editable prefix of one Markdown source line, excluding its line ending.
/// A quote can contain an indented list or heading. Keep the original separators
/// so changing one part of a prefix doesn't normalize the other parts.
struct MarkdownBlock {
    enum Kind: Equatable { case paragraph, heading(Int), bullet, number, task }

    let kind: Kind
    let quoted: Bool
    let isBlank: Bool
    let isIndentedCode: Bool
    let blockIDLength: Int
    let hasCustomBox: Bool
    let isTableRow: Bool
    let isTableSeparator: Bool

    private let quotes: String
    private let indent: String
    private let unquotedIndent: String
    private let marker: String
    private let box: String
    private let callout: String
    private let startsWithStandardBox: Bool
    private let supported: Bool

    var prefix: String { quotes + indent + marker + box + callout }
    var isCallout: Bool { !callout.isEmpty }
    var canBecomeCallout: Bool {
        supported && !quoted && kind == .paragraph && blockIDLength == 0 && Self.proseIndent(indent) == indent
    }
    var taskStatus: (offset: Int, checked: Bool)? {
        guard kind == .task, supported else { return nil }
        return ((quotes + indent + marker).utf16.count + 1, !box.hasPrefix("[ ]"))
    }
    var taskMarker: NSRange? {
        guard let task = taskStatus else { return nil }
        let length = ["- ", "* ", "+ "].contains(marker) ? 5 : 3
        return NSRange(location: task.offset + 2 - length, length: length)
    }
    var canOutdent: Bool { supported && (!indent.isEmpty || quotes.first == " ") }
    var cleared: String { supported ? Self.proseIndent(unquotedIndent) : prefix }

    init(_ line: String, indentedListText: Bool = false) {
        var rest = line[...]
        while rest.last?.isNewline == true { rest = rest.dropLast() }
        isBlank = rest.allSatisfy(\.isWhitespace)
        var padding = ""
        while rest.first == ">" || rest.first == " " {
            var index = rest.startIndex
            var leading = 0
            while index < rest.endIndex, rest[index] == " ", leading < 3 {
                leading += 1
                index = rest.index(after: index)
            }
            guard index < rest.endIndex, rest[index] == ">" else { break }
            padding += rest[..<index]
            index = rest.index(after: index)
            if index < rest.endIndex, rest[index] == " " || rest[index] == "\t" {
                index = rest.index(after: index)
            }
            rest = rest[index...]
        }
        quotes = String(line[..<rest.startIndex])
        quoted = !quotes.isEmpty
        let spaces = rest.prefix { $0 == " " || $0 == "\t" }
        indent = String(spaces)
        unquotedIndent = padding + indent

        let content = rest[spaces.endIndex...]
        isTableRow = content.first == "|" && content.dropFirst().last(where: { !$0.isWhitespace }) == "|"
        isTableSeparator = isTableRow && content.contains("-") && content.allSatisfy { "|:- \t".contains($0) }
        let divider = Self.isDivider(content)
        let token = divider ? content.prefix(0) : Self.marker(in: content)
        let list = !token.isEmpty && token.first != "#"
        isIndentedCode = !isBlank && !list && !indentedListText && Self.proseIndent(indent) != indent
        marker = isIndentedCode ? "" : String(token)
        let afterMarker = content[token.endIndex...]
        let checkbox = afterMarker.first == "[" ? Self.checkboxMatch(in: afterMarker) : nil
        startsWithStandardBox = checkbox.map { $0.mark == " " || $0.mark == "x" || $0.mark == "X" } ?? false
        box = list ? String(checkbox.map { afterMarker[$0.range] } ?? afterMarker.prefix(0)) : ""
        // Other task states may belong to a vault plugin. Keep the whole box
        // outside inline edits, without converting it to an ordinary task.
        hasCustomBox = list && checkbox != nil && !startsWithStandardBox
        // A quoted [!note](Notes.md) is a link. Its displayed label can
        // be shorter than the source prefix of a real callout.
        let header = quoted ? Self.calloutPrefix(in: content) : nil
        callout = String(header ?? content.prefix(0))
        if !box.isEmpty { kind = .task }
        else if marker.first == "#" { kind = .heading(marker.prefix { $0 == "#" }.count) }
        else if marker.first?.isNumber == true { kind = .number }
        else { kind = list ? .bullet : .paragraph }

        // A second container on the same line needs more than a single prefix
        // replacement. More than four spaces after a list marker can start code.
        let body = content.dropFirst((marker + box + callout).count)
        blockIDLength = Self.blockIDSuffix(in: body)
        let stacked = list && (body.first == ">" || !Self.marker(in: body).isEmpty)
        let wideGap = list && token.reversed().prefix { $0.isWhitespace }.count > 4
        supported = !isIndentedCode && !divider && !stacked && !wideGap && !hasCustomBox && header == nil && !isTableRow
    }

    func setting(_ kind: Kind, number: Int) -> String? {
        guard supported else { return nil }
        if self.kind == kind { return prefix }
        let base = quotes + indent
        switch kind {
        case .paragraph:
            return quotes + Self.proseIndent(indent)
        case .heading(let level):
            guard (1...6).contains(level) else { return nil }
            return quotes + Self.proseIndent(indent) + String(repeating: "#", count: level) + " "
        case .bullet:
            return base + (marker.first.map { "-+*".contains($0) } == true ? marker : "- ")
        case .number:
            if marker.first?.isNumber == true { return base + marker }
            guard (0...999_999_999).contains(number) else { return nil }
            return base + "\(number). "
        case .task:
            let item = self.kind == .bullet || self.kind == .number ? marker : "- "
            return base + item + (startsWithStandardBox ? "" : "[ ] ")
        }
    }

    func settingQuote(_ enabled: Bool) -> String? {
        guard supported else { return nil }
        if enabled == quoted { return prefix }
        if enabled { return "> " + prefix }
        return (isList ? unquotedIndent : Self.proseIndent(unquotedIndent)) + marker + box
    }

    func indenting(_ increase: Bool) -> String? {
        guard supported else { return nil }
        if increase {
            let deeper = indent + "  "
            guard isList || Self.proseIndent(deeper) == deeper else { return nil }
            return quotes + (quotes.last == ">" ? " " : "") + deeper + marker + box
        }
        guard canOutdent else { return nil }
        if indent.isEmpty { return String(prefix.dropFirst(prefix.hasPrefix("  ") ? 2 : 1)) }
        return quotes + String(indent.dropLast(indent.hasSuffix("  ") ? 2 : 1)) + marker + box
    }

    /// A new task is open. Pass this line's own box to move the task down.
    func continuation(box status: String = "[ ] ") -> String? {
        if isCallout { return quotes + indent }
        guard supported else { return nil }
        guard isList else { return quoted ? quotes + indent : nil }
        var next = marker
        let digits = marker.prefix(while: \.isNumber)
        if let ordinal = Int(digits) {
            guard ordinal < 999_999_999 else { return nil }
            let increment = String(ordinal + 1)
            let zeros = String(repeating: "0", count: max(0, digits.count - increment.count))
            next = zeros + increment + String(marker[digits.endIndex...])
        }
        return quotes + indent + next + (box.isEmpty ? "" : status)
    }

    /// An open task above this finished one, and the prefix this one gets below it.
    var taskAbove: (open: String, moved: String)? {
        guard taskStatus?.checked == true, let moved = continuation(box: box) else { return nil }
        return (quotes + indent + marker + "[ ] ", moved)
    }

    var isList: Bool { kind == .bullet || kind == .number || kind == .task }

    /// Keep the separating whitespace with a trailing Obsidian block ID.
    private static func blockIDSuffix(in body: Substring) -> Int {
        guard body.utf8.contains(94), var start = body.lastIndex(of: "^"),
              Self.isBlockIDToken(body[start...]) else { return 0 }
        let caret = start
        while start > body.startIndex {
            let previous = body.index(before: start)
            guard body[previous] == " " || body[previous] == "\t" else { break }
            start = previous
        }
        guard start != caret || start == body.startIndex else { return 0 }
        return body[start...].utf16.count
    }

    private static func isBlockIDToken(_ slice: Substring) -> Bool {
        guard slice.first == "^" else { return false }
        var index = slice.index(after: slice.startIndex)
        let idStart = index
        while index < slice.endIndex {
            let ch = slice[index]
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") {
                index = slice.index(after: index)
            } else {
                break
            }
        }
        guard index > idStart else { return false }
        while index < slice.endIndex, slice[index] == " " || slice[index] == "\t" {
            index = slice.index(after: index)
        }
        return index == slice.endIndex
    }

    private static func checkboxMatch(in text: Substring) -> (range: Range<Substring.Index>, mark: Character)? {
        guard text.first == "[" else { return nil }
        let charIndex = text.index(after: text.startIndex)
        guard charIndex < text.endIndex else { return nil }
        let mark = text[charIndex]
        guard mark != "[", mark != "]", !mark.isNewline else { return nil }
        let closeIndex = text.index(after: charIndex)
        guard closeIndex < text.endIndex, text[closeIndex] == "]" else { return nil }
        var end = text.index(after: closeIndex)
        let afterClose = end
        while end < text.endIndex, text[end] == " " || text[end] == "\t" {
            end = text.index(after: end)
        }
        guard end > afterClose || end == text.endIndex else { return nil }
        return (text.startIndex..<end, mark)
    }

    private static func calloutPrefix(in text: Substring) -> Substring? {
        guard text.hasPrefix("[!") else { return nil }
        var index = text.index(text.startIndex, offsetBy: 2)
        let bodyStart = index
        while index < text.endIndex {
            let ch = text[index]
            if ch == "]" { break }
            if ch == "[" || ch.isNewline { return nil }
            index = text.index(after: index)
        }
        guard index > bodyStart, index < text.endIndex, text[index] == "]" else { return nil }
        index = text.index(after: index)
        if index < text.endIndex, text[index] == "(" || text[index] == "[" { return nil }
        if index < text.endIndex, text[index] == "+" || text[index] == "-" { index = text.index(after: index) }
        while index < text.endIndex, text[index] == " " || text[index] == "\t" { index = text.index(after: index) }
        return text[..<index]
    }

    // Avoid turning text into a code block when removing a nested list marker.
    private static func proseIndent(_ indent: String) -> String {
        indent.contains("\t") || indent.count >= 4 ? "" : indent
    }

    private static func marker(in text: Substring) -> Substring {
        guard let first = text.first else { return text.prefix(0) }
        var index = text.startIndex
        if first == "#" {
            var count = 0
            while index < text.endIndex, text[index] == "#" {
                count += 1
                index = text.index(after: index)
                if count > 6 { return text.prefix(0) }
            }
        } else if first == "-" || first == "+" || first == "*" {
            index = text.index(after: index)
        } else if first.isASCII, first.isNumber {
            var digits = 0
            while index < text.endIndex, text[index].isASCII, text[index].isNumber {
                digits += 1
                index = text.index(after: index)
                if digits > 9 { return text.prefix(0) }
            }
            guard index < text.endIndex, text[index] == "." || text[index] == ")" else { return text.prefix(0) }
            index = text.index(after: index)
        } else {
            return text.prefix(0)
        }
        let spaceStart = index
        while index < text.endIndex, text[index] == " " || text[index] == "\t" {
            index = text.index(after: index)
        }
        guard index > spaceStart else { return text.prefix(0) }
        return text[..<index]
    }

    private static func isDivider(_ text: Substring) -> Bool {
        guard let mark = text.first, "-*_".contains(mark) else { return false }
        var count = 0
        for character in text {
            if character == mark { count += 1 }
            else if character != " " && character != "\t" { return false }
        }
        return count >= 3
    }
}
