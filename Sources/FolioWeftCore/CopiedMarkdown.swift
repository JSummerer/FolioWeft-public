import Foundation

/// Markdown copied out of a note. A relative link names a different file from
/// another folder, so remember what each one meant where it was written.
package struct CopiedMarkdown: Sendable {
    package let text: String
    /// The last record in the activity log. The moves behind it happened after the copy.
    private let last: UUID?
    private var links: [(before: String, opening: String, written: String, link: NoteLink)] = []
    private var tail = ""

    /// Takes the links from the whole note. In a selection alone, an example in
    /// a code block could look like a link.
    package init?(_ ranges: [NSRange], of note: NoteDocument, history: VaultMoves.WorkspaceHistory? = nil) {
        last = history?.log.records.last?.id
        let markdown = note.markdown
        let all = note.links.sorted { $0.destinationRange.lowerBound < $1.destinationRange.lowerBound }
        var pieces: [Substring] = []
        for range in ranges {
            guard let range = Range(range, in: markdown) else { return nil }
            if !pieces.isEmpty { tail += "\n" }
            pieces.append(markdown[range])
            var cursor = range.lowerBound
            for link in all where range.lowerBound <= link.markupRange.lowerBound && link.markupRange.upperBound <= range.upperBound {
                // An address inside the note itself means the note it stands in.
                let start = link.markupRange.lowerBound
                guard start >= cursor, !link.destination.hasPrefix("#") else { continue }
                links.append((tail + markdown[cursor..<start], String(markdown[start..<link.destinationRange.lowerBound]),
                              String(markdown[link.destinationRange]), link))
                tail = ""
                cursor = link.destinationRange.upperBound
            }
            tail += markdown[cursor..<range.upperBound]
        }
        text = pieces.joined(separator: "\n")
    }

    /// Empty if sync has put another log in place. Its moves may be from any time.
    private func moves(in history: VaultMoves.WorkspaceHistory?) -> ArraySlice<VaultActivity> {
        let records = history?.log.records ?? []
        guard let last else { return records[...] }
        return records.lastIndex { $0.id == last }.map { records[($0 + 1)...] } ?? []
    }

    /// Where a file is after the moves and renames recorded since the copy.
    private static func follow(_ original: VaultPath, through events: ArraySlice<VaultActivity>,
                               exists: (VaultPath) -> Bool) -> VaultPath {
        var path = original
        for record in events {
            let from: VaultPath, to: VaultPath
            switch record.event {
            case .move(let move), .undo(_, let move): (from, to) = (move.from, move.to)
            case .sourceRenamed(_, let old, let new): (from, to) = (old, new)
            default: continue
            }
            // Most disks take a name in any capitals. On others both files can exist.
            if from == path || from.value.caseInsensitiveCompare(path.value) == .orderedSame && !exists(path) { path = to }
        }
        // Finder can take a rename back without a record.
        return exists(path) || !exists(original) ? path : original
    }

    /// The text to put into another note so that its links lead where they did.
    /// Nil if it can stay as it is. Text that is code there is not a link.
    package func text(replacing selection: NSRange, in source: String, of note: VaultPath,
                      history: VaultMoves.WorkspaceHistory? = nil, exists: (VaultPath) -> Bool) -> String? {
        let events = moves(in: history)
        guard links.contains(where: {
            VaultPath.resolveLink($0.link.destination, from: note)?.path != $0.link.target
                || Self.follow($0.link.target, through: events, exists: exists) != $0.link.target
        }), NSMaxRange(selection) <= source.utf16.count,
              let pasted = try? NoteDocument(path: note, bytes: Data((source as NSString)
                  .replacingCharacters(in: selection, with: text).utf8)) else { return nil }
        let destinations = Set(pasted.editorLinks.map(\.destination.location))
        var result = "", offset = selection.location
        for part in links {
            let link = part.link
            offset += part.before.utf16.count + part.opening.utf16.count
            defer { offset += part.written.utf16.count }
            result += part.before
            guard destinations.contains(offset) else {
                result += part.opening + part.written
                continue
            }
            let literal = VaultPath.resolveLink(link.destination, from: note)?.path
            let target = Self.follow(link.target, through: events, exists: exists)
            result += part.opening
                + (target != literal && exists(target) ? target.relativeLink(from: note, fragment: link.fragment) : part.written)
        }
        result += tail
        return result == text ? nil : result
    }
}
