import Foundation

/// One undo group in canonical Markdown coordinates. Most groups keep only
/// displaced text, independent of note length. Property transactions and
/// unreported AppKit replacements can still supply an exact full snapshot.
@MainActor
final class MarkdownRevision {
    struct Replacement {
        var range: NSRange
        let text: String
    }

    let selections: [NSRange]
    private let snapshot: String?
    private(set) var changes: [Replacement] = []

    init(selections: [NSRange], snapshot: String? = nil) {
        self.selections = selections
        self.snapshot = snapshot
    }

    /// The actual size delta also accounts for the separator AppKit may need
    /// after hidden front matter at the very end of a new note.
    func record(_ range: NSRange, before: String, after: String) {
        let length = range.length + after.utf16.count - before.utf16.count
        if let last = changes.last, last.text.isEmpty, range.length == 0,
           NSMaxRange(last.range) == range.location {
            changes[changes.count - 1].range.length += length
        } else {
            let displaced = range.length == 0 ? "" : (before as NSString).substring(with: range)
            changes.append(Replacement(range: NSRange(location: range.location, length: length), text: displaced))
        }
    }

    /// Apply from newest to oldest and collect the exact opposite edits for
    /// Redo. Never publish partially restored bytes if a range is invalid.
    func restoring(_ current: String, selections: [NSRange]) -> (String, MarkdownRevision)? {
        if let snapshot { return (snapshot, MarkdownRevision(selections: selections, snapshot: current)) }
        let text = NSMutableString(string: current)
        let inverse = MarkdownRevision(selections: selections)
        for change in changes.reversed() {
            let range = change.range
            guard range.location >= 0, range.location <= text.length,
                  range.length >= 0, range.length <= text.length - range.location else { return nil }
            let replaced = text.substring(with: range)
            text.replaceCharacters(in: range, with: change.text)
            inverse.changes.append(Replacement(range: NSRange(location: range.location, length: change.text.utf16.count),
                                               text: replaced))
        }
        return (text as String, inverse)
    }
}
