import FolioWeftCore
import Foundation

/// A foreground write takes priority over our own rebuildable index. Wait for
/// the reader to release the vault lock before committing, then let the same
/// refresh loop pick up all changes. The on-disk lock still guards other apps.
@MainActor
final class WorkspacePublication {
    // Background identity checks share this gate with our own writes.
    // Never hold it across provider calls, PDF extraction or UI work.
    let lock = NSLock()
    private var worker: Task<EditorRefresh, Error>?
    private var reviewWorker: Task<FilingReview?, Error>?

    func write<T>(_ changes: () throws -> T) rethrows -> T {
        worker?.cancel()
        reviewWorker?.cancel()
        return try lock.withLock(changes)
    }

    func importPDF(from url: URL, using writer: VaultWriter) async throws -> (path: VaultPath, input: VaultWriter.PDFImport) {
        let input = try await Task.detached(priority: .userInitiated) {
            try VaultWriter.PDFImport(reading: url)
        }.value
        try Task.checkCancellation()
        worker?.cancel()
        reviewWorker?.cancel()
        // Share the existing serialization with saves and publication. Once
        // the transaction begins, wait for its outcome even on a vault switch.
        let path = try await Task.detached(priority: .userInitiated) { [lock] in
            try lock.withLock { try writer.importPDF(input) }
        }.value
        return (path, input)
    }

    func refresh(_ listing: WorkspaceListing, index: VaultIndex) throws -> WorkspaceListing {
        worker?.cancel()
        reviewWorker?.cancel()
        return try listing.refreshed(index: index, serializingWith: lock)
    }

    /// Checking a passage ID walks the vault. Share the publication lock so
    /// this background read can't make a simultaneous save fail as "busy".
    func review(_ note: NoteDocument, using service: FilingService) async throws -> FilingReview? {
        while true {
            try Task.checkCancellation()
            let task = Task.detached(priority: .userInitiated) { [lock] in
                try lock.withLock {
                    try Task.checkCancellation()
                    return try service.prepare(note.path, expectedMarkdown: note.markdown)
                }
            }
            reviewWorker = task
            let result = await EditorRefresh.result(of: task)
            if reviewWorker == task { reviewWorker = nil }
            // A write interrupts just this scan. Leaving or editing the
            // note also cancels the caller, so it won't start a new scan.
            if !task.isCancelled { return try result.get() }
        }
    }

    /// Nil means a foreground operation superseded this pass, including
    /// when it finished on disk but the main actor hasn't adopted it yet.
    func prepare(_ listing: WorkspaceListing, index: VaultIndex, moves: VaultMoves, root: URL,
                 saved: [VaultPath: Data], active: VaultPath?) async -> Result<EditorRefresh, Error>? {
        let task = Task.detached(priority: .userInitiated) { [lock] in
            let updated = try listing.refreshed(index: index, serializingWith: lock)
            return try EditorRefresh(listing: updated, index: index, moves: moves, root: root, saved: saved, active: active)
        }
        worker = task
        defer { worker = nil }
        let result = await EditorRefresh.result(of: task)
        return task.isCancelled ? nil : result
    }
}

/// Prepare the display after an edit alongside the existing read-only
/// index refresh. No task here can commit a file or update a live draft.
struct EditorRefresh: Sendable {
    /// Keep disk work off the UI actor. Defer reporting a failure until the
    /// caller knows whether this pass was superseded by a more recent edit.
    static func result<Value: Sendable>(of task: Task<Value, Error>) async -> Result<Value, Error> {
        return await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
    }

    struct Superseded: LocalizedError {
        let path: VaultPath
        var errorDescription: String? { "“\(path.name)” changed again during refresh." }
    }

    struct Details: Sendable {
        let path: VaultPath
        let connections: [IndexedConnection]
        let issues: [IndexIssue]

        init(_ path: VaultPath, index: VaultIndex, listing: WorkspaceListing) throws {
            self.path = path
            (connections, issues) = try index.inspection(of: path, using: listing.graph, publication: listing.publicationID)
        }
    }

    let listing: WorkspaceListing
    let notes: [VaultPath: NoteDocument]
    let details: Details?
    let history: VaultMoves.WorkspaceHistory?
    let judgments: OwnerJudgments?

    /// An external editor doesn't change our in-process publication ID. Read
    /// each open file once, validate the revision that produced its links, and
    /// return those same documents for adoption. No live tab changes on failure.
    func checkedNotes(_ paths: [VaultPath], read: (VaultPath, NoteDocument?) -> NoteDocument?) throws
        -> [VaultPath: NoteDocument] {
        var result: [VaultPath: NoteDocument] = [:]
        for path in paths {
            let current = read(path, notes[path])
            let revision = current.map { SourceObservation(path: path, bytes: Data($0.markdown.utf8)).sha256 }
            let indexed = listing.graph.node(at: path)
            // A rename can preserve Swift String equality but change the path
            // bytes. The old spelling is then missing, just as on file read.
            let expected = indexed?.path.value.utf8.elementsEqual(path.value.utf8) == true ? indexed?.revision : nil
            guard revision == expected else { throw Superseded(path: path) }
            result[path] = current
        }
        return result
    }

    init(listing: WorkspaceListing, index: VaultIndex, moves: VaultMoves? = nil, root: URL? = nil,
         saved: [VaultPath: Data], active: VaultPath?) throws {
        self.listing = listing
        var notes = [VaultPath: NoteDocument]()
        for (path, bytes) in saved {
            try Task.checkCancellation()
            notes[path] = try? NoteDocument(path: path, bytes: bytes)
        }
        self.notes = notes
        try Task.checkCancellation()
        history = try moves?.workspaceHistory()
        try Task.checkCancellation()
        judgments = root.flatMap { try? OwnerJudgments(root: $0) }
        // If a file disappeared or selection changed, the regular checked
        // read will handle that case when this result reaches the workspace.
        if let active, listing.graph.node(at: active) != nil {
            details = try Details(active, index: index, listing: listing)
        } else {
            details = nil
        }
    }
}
