import Foundation

/// Translates sorted `String.Index` and UTF-16 `NSRange` coordinates in O(N)
/// total time across a document, avoiding O(N²) scans on non-ASCII Markdown.
struct UTF16Cursor {
    private let text: String
    private var position: String.Index
    private var offset: Int

    init(_ text: String) {
        self.text = text
        position = text.startIndex
        offset = 0
    }

    mutating func utf16Offset(of target: String.Index) -> Int {
        if target >= position {
            offset += text.utf16.distance(from: position, to: target)
        } else {
            offset -= text.utf16.distance(from: target, to: position)
        }
        position = target
        return offset
    }

    mutating func nsRange(for range: Range<String.Index>) -> NSRange {
        let start = utf16Offset(of: range.lowerBound)
        let end = utf16Offset(of: range.upperBound)
        return NSRange(location: start, length: end - start)
    }

    mutating func index(atUTF16 target: Int) -> String.Index? {
        guard target >= 0 else { return nil }
        let delta = target - offset
        let next = delta >= 0
            ? text.utf16.index(position, offsetBy: delta, limitedBy: text.endIndex)
            : text.utf16.index(position, offsetBy: delta, limitedBy: text.startIndex)
        guard let next else { return nil }
        position = next
        offset = target
        return next
    }

    mutating func range(for nsRange: NSRange) -> Range<String.Index>? {
        guard nsRange.location != NSNotFound, nsRange.length >= 0,
              let start = index(atUTF16: nsRange.location),
              let end = index(atUTF16: NSMaxRange(nsRange)),
              start.samePosition(in: text.unicodeScalars) != nil,
              end.samePosition(in: text.unicodeScalars) != nil else { return nil }
        return start..<end
    }
}

struct WikiLinkSpan: Sendable {
    let destination: String
    let fragment: String?
    let destinationRange: Range<String.Index>
    let markupRange: Range<String.Index>
    let labelRange: Range<String.Index>?

    /// The owner's label, unless it is missing or blank.
    func alias(in markdown: String) -> String? {
        labelRange.flatMap { markdown[$0].allSatisfy(\.isWhitespace) ? nil : String(markdown[$0]) }
    }

    /// What a link without an alias shows.
    var name: String {
        guard let fragment, !fragment.isEmpty else { return destination }
        return destination.isEmpty ? fragment : destination + "#" + fragment
    }

    func link(to target: VaultPath, in markdown: String) -> NoteLink {
        NoteLink(label: labelRange.map { String(markdown[$0]) } ?? destination,
                 target: target, fragment: fragment, destination: destination,
                 markupRange: markupRange, destinationRange: destinationRange)
    }

    private static let links = try! NSRegularExpression(
        pattern: #"(?<![!\[])\[\[([^\[\]|\\\r\n]+)(?:\|([^\[\]\r\n]*))?\]\](?!\])"#
    )
    private static let backticks = try! NSRegularExpression(pattern: "`+")

    static func parse(in markdown: String, paragraph range: NSRange, cursor: inout UTF16Cursor) -> [Self] {
        let matches = links.matches(in: markdown, range: range)
        guard !matches.isEmpty else { return [] }
        let code = codeSpans(in: markdown, paragraph: range, cursor: &cursor)
        var codeIndex = 0
        return matches.compactMap { match in
            while codeIndex < code.count, NSMaxRange(code[codeIndex]) <= match.range.location { codeIndex += 1 }
            guard codeIndex == code.count || code[codeIndex].location >= NSMaxRange(match.range),
                  let markup = cursor.range(for: match.range),
                  !escaped(markup.lowerBound, in: markdown),
                  let address = cursor.range(for: match.range(at: 1)) else { return nil }
            let raw = markdown[address]
            let anchor = raw.firstIndex(of: "#") ?? raw.endIndex
            let fragment = anchor == raw.endIndex ? nil : String(raw[raw.index(after: anchor)...])
            let path = raw[..<anchor].drop(while: { $0.isWhitespace })
            let end = path.lastIndex(where: { !$0.isWhitespace }).map { path.index(after: $0) } ?? path.endIndex
            let destinationRange = path.startIndex..<end
            let destination = String(markdown[destinationRange])
            guard !destination.isEmpty || fragment?.isEmpty == false else { return nil }
            return Self(
                destination: destination, fragment: fragment, destinationRange: destinationRange,
                markupRange: markup, labelRange: cursor.range(for: match.range(at: 2))
            )
        }
    }

    static func canRepresent(_ destination: String) -> Bool {
        destination.first?.isWhitespace == false && destination.last?.isWhitespace == false
            && !destination.contains { "#|[]\\`".contains($0) || $0.isNewline }
    }

    static func codeSpans(in markdown: String, paragraph: NSRange) -> [NSRange] {
        var cursor = UTF16Cursor(markdown)
        return codeSpans(in: markdown, paragraph: paragraph, cursor: &cursor)
    }

    static func codeSpans(in markdown: String, paragraph: NSRange, cursor: inout UTF16Cursor) -> [NSRange] {
        let runs = backticks.matches(in: markdown, range: paragraph).map(\.range)
        var next = Array<Int?>(repeating: nil, count: runs.count)
        var sameLength: [Int: Int] = [:]
        for index in runs.indices.reversed() {
            next[index] = sameLength.updateValue(index, forKey: runs[index].length)
        }
        var result: [NSRange] = []
        var index = 0
        while index < runs.count {
            let opener = runs[index]
            if let end = next[index], let start = cursor.range(for: opener)?.lowerBound,
               !escaped(start, in: markdown) {
                result.append(NSRange(location: opener.location, length: NSMaxRange(runs[end]) - opener.location))
                index = end + 1
            } else {
                index += 1
            }
        }
        return result
    }

    static func escaped(_ start: String.Index, in markdown: String) -> Bool {
        var index = start
        var odd = false
        while index > markdown.startIndex {
            index = markdown.index(before: index)
            guard markdown[index] == "\\" else { break }
            odd.toggle()
        }
        return odd
    }
}
