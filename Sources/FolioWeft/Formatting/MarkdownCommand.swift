import Foundation

enum MarkdownCommand: Hashable {
    case paragraph, heading(Int)
    case bold, italic, strike, highlight, code, link
    case quote, bullet, number, task, toggleTask, callout, indent, outdent
    case fence, divider, clear

    static let styles: [Self] = [.paragraph] + (1...6).map(Self.heading)
    static let inline: [Self] = [.bold, .italic, .strike, .highlight, .code]
    static let groups: [[Self]] = [inline, [.link], [.bullet, .number, .task, .toggleTask], [.quote, .callout], [.outdent, .indent],
                                   [.fence, .divider, .clear]]
    static let all = styles + groups.flatMap { $0 }

    var title: String {
        switch self {
        case .paragraph: "Body Text"
        case .heading(let level): "Heading \(level)"
        case .bold: "Bold"
        case .italic: "Italic"
        case .strike: "Strikethrough"
        case .highlight: "Highlight"
        case .code: "Inline Code"
        case .link: "Insert Link…"
        case .quote: "Block Quote"
        case .bullet: "Bulleted List"
        case .number: "Numbered List"
        case .task: "Task List"
        case .toggleTask: "Toggle Task Completion"
        case .callout: "Note Callout"
        case .indent: "Indent"
        case .outdent: "Outdent"
        case .fence: "Code Block"
        case .divider: "Insert Divider"
        case .clear: "Clear Formatting"
        }
    }

    var kind: MarkdownBlock.Kind? {
        switch self {
        case .paragraph: .paragraph
        case .heading(let level): .heading(level)
        case .bullet: .bullet
        case .number: .number
        case .task: .task
        default: nil
        }
    }
}

enum MarkdownState: Equatable {
    case off, on, mixed, unavailable(String)

    var reason: String? {
        if case .unavailable(let message) = self { return message }
        return nil
    }
    var enabled: Bool { reason == nil }

    init(_ values: [Bool]) {
        self = values.allSatisfy { $0 } ? .on : values.contains(true) ? .mixed : .off
    }
}

/// One replacement in UTF-16 source coordinates, including its post-edit selection.
/// Even a multi-line operation registers a single revision with the tab.
struct MarkdownChange {
    let range: NSRange
    let replacement: String
    let selection: NSRange
    var fenceDelta = 0

    typealias Part = (range: NSRange, text: String)

    static func combining(_ parts: [Part], in source: NSString, selecting selection: NSRange,
                          includeMarkers: Bool = false) -> Self? {
        let changes = parts.sorted { $0.range.location < $1.range.location }
        guard let first = changes.first, let last = changes.last else { return nil }
        var result = ""
        var cursor = first.range.location
        for change in changes {
            guard change.range.location >= cursor, NSMaxRange(change.range) <= source.length else { return nil }
            result += source.substring(with: NSRange(location: cursor, length: change.range.location - cursor))
            result += change.text
            cursor = NSMaxRange(change.range)
        }

        // Prefix edits move a caret with the body. An inserted closing delimiter
        // belongs *after* the selected text. Deleted syntax collapses to its edge.
        func mapped(_ position: Int, end: Bool) -> Int {
            var delta = 0
            for (range, text) in changes {
                if position < range.location || (end != includeMarkers && position == range.location) { break }
                if position < NSMaxRange(range) { return range.location + delta + text.utf16.count }
                delta += text.utf16.count - range.length
            }
            return position + delta
        }
        let start = mapped(selection.location, end: false)
        let end = selection.length == 0 ? start : mapped(NSMaxRange(selection), end: true)
        return Self(range: NSUnionRange(first.range, last.range), replacement: result,
                    selection: NSRange(location: start, length: max(0, end - start)))
    }

    func applied(to text: String) -> String? {
        guard range.valid(in: text) else { return nil }
        let result = (text as NSString).replacingCharacters(in: range, with: replacement)
        guard selection.valid(in: result), !result.utf8.elementsEqual(text.utf8) else { return nil }
        return result
    }
}

extension NSRange {
    func valid(in string: String) -> Bool {
        valid(inUTF16: string as NSString)
    }

    func valid(inUTF16 text: NSString) -> Bool {
        func boundary(_ index: Int) -> Bool {
            index == 0 || index == text.length || text.rangeOfComposedCharacterSequence(at: index).location == index
        }
        return location >= 0 && location <= text.length && length >= 0 && length <= text.length - location
            && boundary(location) && boundary(NSMaxRange(self))
    }

    func encloses(_ other: NSRange) -> Bool {
        location <= other.location && NSMaxRange(other) <= NSMaxRange(self)
    }

    /// The caret immediately before/after syntax is outside it.
    func overlapsInterior(of other: NSRange) -> Bool {
        location < NSMaxRange(other) && other.location < NSMaxRange(self)
    }
}
