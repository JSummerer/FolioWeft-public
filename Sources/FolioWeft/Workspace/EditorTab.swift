import FolioWeftCore
import Foundation

extension VaultSession {
    /// One draft is shared by the reader and Quick Edit. The saved spelling
    /// stays byte-exact. String copies can share storage until typing begins.
    struct EditorTab {
        private final class TextBuffer {
            var text: String
            init(_ text: String) { self.text = text }
        }

        let id = UUID()
        var reader: ReaderPlacement?
        private(set) var hasConflict = false
        private(set) var parsed: NoteDocument?
        private(set) var saved: String
        // A Save shortcut during a PDF write belongs to this tab lifetime.
        // Further typing must not change the bytes the owner asked to save.
        var queuedSave: String?
        private(set) var matchesSavedBytes = true
        private(set) var externalRevision = 0
        private var buffer: TextBuffer
        var text: String { buffer.text }

        init(note: NoteDocument) {
            saved = note.markdown
            parsed = note
            buffer = TextBuffer(note.markdown)
        }

        /// Preserve the original save precondition. A later disk edit must
        /// still go through the ordinary Reload or Save as Copy flow.
        init(recovering draft: WorkspaceDrafts.Note, current: NoteDocument?) {
            saved = draft.saved
            buffer = TextBuffer(draft.text)
            matchesSavedBytes = draft.text.sameUTF8(draft.saved)
            hasConflict = current?.markdown.sameUTF8(draft.saved) != true
            parsed = hasConflict ? nil : current
        }

        var expected: Data { Data(saved.utf8) }
        var isDirty: Bool { hasConflict || !matchesSavedBytes || queuedSave != nil }

        /// Update the live editor bytes without mutating the parent dictionary
        /// on every keystroke; returns whether the new bytes match the saved file.
        func updateLiveText(_ value: String) -> Bool {
            buffer.text = value
            return value.sameUTF8(saved)
        }

        mutating func applyMatchesSaved(_ matches: Bool) {
            matchesSavedBytes = matches
        }

        mutating func bumpExternalRevision() {
            externalRevision &+= 1
        }

        mutating func discard() {
            queuedSave = nil
            buffer = TextBuffer(saved)
            matchesSavedBytes = true
            hasConflict = false
        }

        mutating func didSave(_ written: String) {
            queuedSave = nil
            saved = written
            parsed = nil
            matchesSavedBytes = buffer.text.sameUTF8(written)
            hasConflict = false
        }

        mutating func reload(_ note: NoteDocument) {
            queuedSave = nil
            saved = note.markdown
            buffer = TextBuffer(note.markdown)
            parsed = note
            matchesSavedBytes = true
            hasConflict = false
        }

        /// Nil leaves the live tab untouched, including its undo and focus state.
        /// Even after undoing all typing, an outside change still needs a decision.
        func update(from disk: NoteDocument?) -> Self? {
            var next = self
            if let disk, disk.markdown.sameUTF8(saved) {
                guard hasConflict || parsed?.path.value.sameUTF8(disk.path.value) != true else { return nil }
                next.parsed = disk
                next.hasConflict = false
            } else if let disk, !isDirty {
                next.reload(disk)
            } else {
                // A missing file may leave the tab as the only readable copy.
                guard !hasConflict else { return nil }
                next.hasConflict = true
            }
            return next
        }
    }
}

extension String {
    /// Byte-exact UTF-8 equality using CoW storage identity and `memcmp` when available.
    func sameUTF8(_ other: String) -> Bool {
        guard utf8.count == other.utf8.count else { return false }
        if isEmpty { return true }
        if let fast = utf8.withContiguousStorageIfAvailable({ lhs in
            other.utf8.withContiguousStorageIfAvailable { rhs in
                guard let left = lhs.baseAddress, let right = rhs.baseAddress else { return false }
                return left == right || memcmp(left, right, lhs.count) == 0
            }
        }), let matched = fast {
            return matched
        }
        return utf8.elementsEqual(other.utf8)
    }
}
