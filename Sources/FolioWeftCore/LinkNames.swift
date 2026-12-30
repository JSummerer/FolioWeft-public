import Foundation

/// The search index leaves out the name of a wikilink without a label, so a link alone
/// never makes a paragraph match. A second copy of the paragraph keeps each name between
/// two marks. Only the Search excerpt reads it. Suggestions and model requests must not,
/// because a name can point to a note under a blind filing check.
enum LinkNames {
    /// A Unicode noncharacter. It has no meaning in text and survives normalization.
    private static let mark = Unicode.Scalar(0xFDD0 as UInt32)!
    private static let gap = Array("…".utf8)

    static func marking(_ name: String) -> String { "\(mark)\(name)\(mark)" }

    /// Drops the same lines as the index, but keeps the names from a line of nothing but links.
    /// Returns nil unless the text without the names is exactly what the index holds.
    static func aligned(_ marked: String, with words: String) -> String? {
        var result = "", started = false
        for line in marked.split(whereSeparator: \.isNewline) {
            let parts = parts(of: line)
            let visible = parts.filter { !$0.isName }.map(\.text).joined()
            if visible.isEmpty {
                let names = parts.filter(\.isName).map(\.text).joined()
                result += marking(started ? "\n" + names : names + "\n")
            } else if NoteDocument.standaloneWebAddress(visible[...]) == nil {
                result += (started ? "\n" : "") + line
                started = true
            }
        }
        return parts(of: result[...]).filter { !$0.isName }.map(\.text).joined() == words ? result : nil
    }

    /// Lets SQLite mark the matches in an excerpt, with the same character that marks the names.
    static let matchMark = String(mark)

    static func withoutMatches(_ excerpt: String) -> String { parts(of: excerpt[...]).map(\.text).joined() }

    /// Puts the names back into an excerpt that SQLite cut from the indexed words.
    /// If the same words occur twice, it quotes the first place, with the names from there.
    static func restored(in excerpt: String, from marked: String) -> String {
        let cut = parts(of: excerpt[...]).map { Array($0.text.utf8) }
        let parts = parts(of: marked[...])
        let words = parts.filter { !$0.isName }.flatMap { Array($0.text.utf8) }
        let found = range(of: Array(cut.joined()), in: words)
        // Normalization can join letters across a link. Then show the whole paragraph.
        let shown = found ?? 0..<words.count
        let match = found == nil || cut.count == 1 ? nil
            : shown.lowerBound + cut[0].count - (shown.lowerBound > 0 ? gap.count : 0)
        var result = shown.lowerBound > 0 ? gap : []
        var offset = 0, named = false, lead: Int?
        for part in parts {
            let bytes = Array(part.text.utf8)
            if part.isName {
                // At a cut, the ellipsis already stands for the link.
                let started = offset > shown.lowerBound || shown.lowerBound == 0
                let open = offset < shown.upperBound || shown.upperBound == words.count
                if started && open {
                    result += bytes
                    if lead == nil { named = true }
                }
            } else {
                let visible = shown.clamped(to: offset..<offset + bytes.count)
                if let match, visible.contains(match) { lead = result.count + match - visible.lowerBound }
                result += bytes[visible.lowerBound - offset..<visible.upperBound - offset]
                offset += bytes.count
            }
        }
        if shown.upperBound < words.count { result += gap }
        guard named, let lead else { return String(decoding: result, as: UTF8.self) }
        // The preview has two lines and looks for the query's words. Long names, or a name
        // with such a word in it, must not push the text that really matched out of sight.
        let before = String(decoding: result[..<lead], as: UTF8.self)
        guard before.count > 56 else { return String(decoding: result, as: UTF8.self) }
        let near = before.suffix(56).drop { !$0.isWhitespace }.drop(while: \.isWhitespace)
        return "…" + near + String(decoding: result[lead...], as: UTF8.self)
    }

    private static func range(of excerpt: [UInt8], in words: [UInt8]) -> Range<Int>? {
        if excerpt == words { return 0..<words.count }
        let cutBefore = excerpt.starts(with: gap), cutAfter = excerpt.suffix(gap.count).elementsEqual(gap)
        if cutAfter, words.starts(with: excerpt.dropLast(gap.count)) { return 0..<excerpt.count - gap.count }
        guard cutBefore else { return nil }
        let tail = excerpt.dropFirst(gap.count)
        if words.suffix(tail.count).elementsEqual(tail) { return words.count - tail.count..<words.count }
        return cutAfter ? words.firstRange(of: tail.dropLast(gap.count)) : nil
    }

    private static func parts(of text: Substring) -> [(text: String, isName: Bool)] {
        text.unicodeScalars.split(separator: mark, omittingEmptySubsequences: false).enumerated().map {
            (String($0.element), !$0.offset.isMultiple(of: 2))
        }
    }
}
