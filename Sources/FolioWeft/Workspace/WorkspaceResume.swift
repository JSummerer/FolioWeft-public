import FolioWeftCore
import Foundation

/// Only references and view state live past a normal close. Never serialize
/// the session, its undo stack, the navigation trail or a model response.
struct WorkspaceRecord: Codable, Sendable {
    var rememberTabs = true
    var keepDrafts = false
    var layout: WorkspaceLayout?
    var pdfCheckpoint: String?
}

struct WorkspaceLayout: Codable, Sendable {
    struct Tab: Codable, Sendable {
        let path: VaultPath
        let noteID: UUID?
        let position: EditorReadingPosition?
        var reader: ReaderPlacement?
    }

    var tabs: [Tab]
    let selected: VaultPath?
    var standaloneReader: ReaderPlacement?
    let graph: GraphTabState
    let scope: GraphScope
    let dimension: GraphDimension?
    var expandedGraph: Bool?

    @MainActor
    init(session: VaultSession, editors: [VaultPath: VaultSession.EditorTab], reader: ReaderPlacement?) {
        selected = session.activeTabPath
        standaloneReader = session.activeTabPath == nil ? reader : nil
        graph = session.graphTab
        expandedGraph = graph != .closed && session.workspace?.graphExpanded == true
        scope = session.graphScope
        dimension = graph == .closed ? nil : session.graphDimension
        tabs = session.tabPaths.compactMap { path in
            guard let tab = editors[path] else { return nil }
            return Tab(path: path, noteID: tab.parsed?.metadata.id,
                       position: tab.isDirty ? nil : session.workspace?.writing?.readingPosition(for: tab.id),
                       reader: path == session.activeTabPath ? reader : tab.reader)
        }
    }

    mutating func validateReaders(files: VaultTransaction, graph: IndexedGraph) {
        guard standaloneReader != nil || tabs.contains(where: { $0.reader != nil }) else { return }
        let catalog = try? WorkspaceReader.catalog(in: files)
        func valid(_ page: ReaderPlacement?) -> ReaderPlacement? {
            guard let page, page.location.page > 0 else { return nil }
            let path: VaultPath
            if let id = page.location.sourceID {
                guard let source = catalog?.sources.first(where: { $0.id == id }) else { return nil }
                path = source.path
            } else {
                path = page.location.path
            }
            guard let node = graph.node(at: path), node.kind == .source,
                  node.path.value.utf8.elementsEqual(path.value.utf8) else { return nil }
            return page
        }
        standaloneReader = valid(standaloneReader)
        for i in tabs.indices { tabs[i].reader = valid(tabs[i].reader) }
    }
}

/// Kept separately, only with permission. The saved spelling is required
/// for conflict checks and for preserving a managed capture's identity.
struct WorkspaceDrafts: Codable, Sendable {
    struct Note: Codable, Sendable {
        let path: VaultPath
        let saved: String
        let text: String
    }

    struct Capture: Codable, Sendable {
        let id: UUID
        let text: String
        let context: VaultPath?
        let revision: String?
    }

    var notes: [Note] = []
    var selected: VaultPath?
    var capture: Capture?
    var count: Int { notes.count + (capture == nil ? 0 : 1) }
}

/// Prepare existing notes alongside the initial index, before presenting
/// the reader. A bad local state file must never prevent opening the vault.
struct WorkspaceResume: Sendable {
    var store: WorkspaceStore?
    var record = WorkspaceRecord()
    var documents: [VaultPath: NoteDocument] = [:]
    var drafts = WorkspaceDrafts()
    var warning: String?

    /// Recreate the tab order without selecting each note in turn. A draft can
    /// outlive a closed or deleted note, including when tab restoration is off.
    @MainActor
    func editors() -> [(VaultPath, VaultSession.EditorTab, EditorReadingPosition?)] {
        var draftsByPath = Dictionary(uniqueKeysWithValues: drafts.notes.map { ($0.path, $0) })
        var seen = Set<VaultPath>()
        var result: [(VaultPath, VaultSession.EditorTab, EditorReadingPosition?)] = []
        for entry in record.layout?.tabs ?? [] where seen.insert(entry.path).inserted {
            let note = documents[entry.path]
            if let draft = draftsByPath.removeValue(forKey: entry.path) {
                var tab = VaultSession.EditorTab(recovering: draft, current: note)
                if !tab.hasConflict { tab.reader = entry.reader }
                result.append((entry.path, tab, nil))
            } else if let note, entry.noteID == nil || entry.noteID == note.metadata.id {
                var tab = VaultSession.EditorTab(note: note)
                tab.reader = entry.reader
                result.append((entry.path, tab, entry.position))
            }
        }
        for draft in drafts.notes where draftsByPath[draft.path] != nil {
            result.append((draft.path, .init(recovering: draft, current: documents[draft.path]), nil))
        }
        return result
    }

    static func load(root: URL, directory: URL?) -> Self {
        guard let directory else { return Self() }
        do {
            let store = try WorkspaceStore(root: root, directory: directory)
            var result = Self(store: store)
            let record = try store.read(WorkspaceRecord.self, from: .workspace)
            result.record = record ?? WorkspaceRecord()
            if !result.record.rememberTabs { result.record.layout = nil }
            if result.record.keepDrafts {
                result.drafts = try store.read(WorkspaceDrafts.self, from: .drafts) ?? WorkspaceDrafts()
            } else if record != nil {
                do { try store.removeDrafts() }
                catch { result.warning = WorkspaceStore.cleanupWarning }
            }
            var seen = Set<VaultPath>()
            for draft in result.drafts.notes {
                guard draft.path.name.lowercased().hasSuffix(".md"),
                      draft.path.value.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }),
                      seen.insert(draft.path).inserted else { throw WorkspaceStore.Failure.unavailable }
            }
            return result
        } catch WorkspaceStore.Failure.inUse {
            return Self(warning: "Another window has this vault’s workspace open. Only that window can keep tabs and recovery drafts.")
        } catch {
            return Self(warning: "Saved tabs and draft recovery are unavailable for this vault. Your notes can still be opened.")
        }
    }

    /// The catalog must not move ahead of links that only exist in a draft.
    /// Apply the same protection used for a refresh in an open editor.
    var deferredRepair: VaultPath?
    var deferredWarning: String?

    mutating func reconcileSources(using moves: VaultMoves) throws -> [SourceQuestion] {
        let changes = Dictionary(uniqueKeysWithValues: drafts.notes.map { ($0.path, $0.text) })
        do { return try moves.protecting(changes).reconcileSources() }
        catch VaultMovesError.unsavedLink(let path) {
            deferredRepair = path
            return []
        } catch let error as VaultTransactionError {
            guard case .hardLinked = error else { throw error }
            deferredWarning = error.localizedDescription
            return []
        } catch let error as VaultMovesError {
            switch error {
            case .atRiskReferences, .unrepresentableWikiTarget: break
            default: throw error
            }
            deferredWarning = error.localizedDescription
            return []
        }
    }

    mutating func prepare(root: URL, graph: IndexedGraph) throws {
        guard record.layout != nil || drafts.count > 0 else { return }
        let files = try VaultTransaction(root: root)
        record.layout?.validateReaders(files: files, graph: graph)
        let paths = (record.layout?.tabs.map(\.path) ?? []) + drafts.notes.map(\.path)
        for path in Set(paths) {
            guard let node = graph.node(at: path), node.kind == .note,
                  node.path.value.utf8.elementsEqual(path.value.utf8),
                  let (actual, data) = try? files.readEntry(at: path), let data,
                  actual.value.utf8.elementsEqual(path.value.utf8),
                  SourceObservation(path: path, bytes: data).sha256 == node.revision
            else { continue }
            documents[path] = try? NoteDocument(path: path, bytes: data)
        }
    }

    mutating func pruneSavedDrafts(noteIDs: Set<UUID>) {
        guard drafts.count > 0 else { return }
        // Journal recovery can have committed a Save just before the app quit.
        let prior = drafts.count
        let current = documents
        drafts.notes.removeAll { current[$0.path]?.markdown.utf8.elementsEqual($0.text.utf8) == true }
        if let capture = drafts.capture, noteIDs.contains(capture.id) { drafts.capture = nil }
        guard prior != drafts.count else { return }
        do {
            if drafts.count == 0 { try store?.removeDrafts() }
            else { try store?.write(drafts, to: .drafts) }
        } catch {
            warning = WorkspaceStore.cleanupWarning
        }
    }
}
