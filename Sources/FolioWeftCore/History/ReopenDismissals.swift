import CryptoKit
import Foundation

/// Private workspace state, independent of consent to record suggestion
/// history. Only an explicit dismissal contributes an entry, never a view.
package struct ReopenDismissals: Codable, Sendable {
    private let seed: Data
    private var entries = Set<Data>()

    package init() {
        seed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    package func contains(_ passage: ReopenPassage) -> Bool {
        entries.contains(token(for: passage))
    }

    package mutating func dismiss(_ passage: ReopenPassage) {
        entries.insert(token(for: passage))
    }

    package mutating func undo(_ passage: ReopenPassage) {
        entries.remove(token(for: passage))
    }

    private func token(for passage: ReopenPassage) -> Data {
        // The query rejects duplicate IDs. Otherwise use the path when no
        // portable ID exists. A changed PDF can warrant a new review even
        // when neither Markdown file has been edited.
        let fields = [
            passage.anchorID?.uuidString ?? passage.anchor.value, passage.anchorRevision,
            passage.noteID?.uuidString ?? passage.note.value, passage.revision,
            passage.reason.rawValue, passage.pdfDigest, String(passage.page),
        ]
        return HistoryKey(seed).digest("reopen", fields.joined(separator: "\0"))
    }
}
