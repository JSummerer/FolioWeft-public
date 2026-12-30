import Foundation
import FolioWeftCore

/// Both ranges are UTF-16 offsets in the saved Markdown. The link can be
/// smaller than its context, so repeated links in one block remain distinct.
struct SavedPlace: Sendable {
    let block: NSRange
    var link: NSRange?

    enum Changed: LocalizedError {
        case draft
        var errorDescription: String? {
            "The saved passage no longer has a unique match in this draft. Save or review the draft before jumping."
        }
    }

    @MainActor func position(saved: String, tab: VaultSession.EditorTab?, path: VaultPath) throws -> NSRange {
        guard block.length > 0, Range(block, in: saved) != nil,
              link.map({ NSIntersectionRange(block, $0) == $0 && $0.length > 0 }) ?? true
        else { throw EvidenceError.stale }
        let target = link ?? block
        guard let tab, tab.isDirty else { return target }
        guard !tab.hasConflict, tab.saved.utf8.elementsEqual(saved.utf8) else { throw Changed.draft }

        // Do not guess by closest line or take the first identical phrase.
        // A pasted code fence can also turn an unchanged link into plain text.
        let original = saved as NSString
        let excerpt = original.substring(with: block)
        func unique(_ text: NSString) -> NSRange? {
            let first = text.range(of: excerpt, options: .literal)
            guard first.location != NSNotFound, first == text.range(of: excerpt, options: [.literal, .backwards])
            else { return nil }
            return first
        }
        guard unique(original) == block, let found = unique(tab.text as NSString) else { throw Changed.draft }
        let range = NSRange(location: found.location + (target.location - block.location), length: target.length)
        guard Range(range, in: tab.text) != nil else { throw Changed.draft }
        if link != nil {
            let parsed = try NoteDocument(path: path, bytes: Data(tab.text.utf8))
            guard parsed.linkSpans.contains(where: { $0.range == range }) || parsed.editorWikiLinks.contains(range)
            else { throw Changed.draft }
        }
        return range
    }
}
