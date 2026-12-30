import Foundation
import FolioWeftCore

/// A display-only projection. It can be prepared off the UI thread after publication.
/// Folder-only changes need a new tree even when the indexed notes did not change.
struct WorkspaceListing: Sendable {
    let publicationID: UUID?
    let graph: IndexedGraph
    let skippedNotes: [VaultPath]
    let fileTree: VaultFileTree

    init(index: VaultIndex, folders: [VaultPath]) throws {
        try self.init(index: index, folders: folders, id: index.publicationID, previous: nil)
    }

    private init(index: VaultIndex, folders: [VaultPath], id: UUID?, previous: WorkspaceListing?) throws {
        publicationID = id
        if let previous, let priorID = previous.publicationID, let id, id == priorID {
            graph = previous.graph
            skippedNotes = previous.skippedNotes
        } else if let previous, let priorID = previous.publicationID, let id,
                  let update = try index.updatingDisplayGraph(previous.graph, from: priorID, to: id) {
            graph = update.graph
            skippedNotes = previous.skippedNotes
            if previous.fileTree.hasFolders(folders) {
                var tree = previous.fileTree
                if let path = update.inserted { tree.insertFile(path) }
                fileTree = tree
                return
            }
        } else {
            graph = try index.graph(includingBodies: false)
            skippedNotes = try index.skippedNotes()
        }
        fileTree = VaultFileTree(folders: folders, nodes: graph.nodes)
    }

    func refreshed(index: VaultIndex, serializingWith lock: NSLock? = nil) throws -> WorkspaceListing {
        // Pair the inventory with the publication it produced. A subsequent
        // Save can commit while the graph is read and the tree is sorted.
        let (folders, id): ([VaultPath], UUID?) = try {
            lock?.lock()
            defer { lock?.unlock() }
            return (try index.refreshNotes(), index.publicationID)
        }()
        try Task.checkCancellation()
        if let id, id == publicationID, fileTree.hasFolders(folders) { return self }
        return try WorkspaceListing(index: index, folders: folders, id: id, previous: self)
    }

    var firstNote: IndexedNode? {
        // Keep the original preference and Swift path ordering without a full sort.
        func priority(_ node: IndexedNode) -> (Int, VaultPath) {
            let nested = node.path.value.utf8.contains(UInt8(ascii: "/"))
            return (node.isCapture ? 2 : nested ? 1 : 0, node.path)
        }
        return graph.nodes.lazy.filter { $0.kind == .note }.min { priority($0) < priority($1) }
    }
}

struct VaultFileTree: Sendable {
    enum Entry {
        case folder(VaultPath)
        case file(VaultPath)

        var path: VaultPath {
            switch self {
            case .folder(let path): path
            case .file(let path): path
            }
        }

        static func sortedBefore(_ first: Self, _ second: Self) -> Bool {
            switch (first, second) {
            case (.folder, .file): return true
            case (.file, .folder): return false
            default:
                let order = first.path.name.localizedStandardCompare(second.path.name)
                return order == .orderedSame ? first.path < second.path : order == .orderedAscending
            }
        }
    }

    struct Row: Identifiable {
        let entry: Entry
        let depth: Int
        var id: VaultPath { entry.path }

        /// The level of the guide that runs down from `folder`, if this row is inside it.
        func guide(from folder: VaultPath?) -> Int? {
            guard let folder else { return nil }
            var level = depth - 1, above = entry.path.parent
            while let parent = above {
                if parent == folder { return level }
                level -= 1
                above = parent.parent
            }
            return nil
        }
    }

    let folders: [VaultPath]
    private var entriesByParent: [VaultPath?: [Entry]]
    private var fileCounts: [VaultPath: Int] = [:]

    init(folders: [VaultPath] = [], nodes: [IndexedNode] = []) {
        self.folders = folders
        let entries = folders.map(Entry.folder) + nodes.map { Entry.file($0.path) }
        entriesByParent = Dictionary(grouping: entries, by: { $0.path.parent })
            .mapValues { $0.sorted(by: Entry.sortedBefore) }
        for (parent, files) in Dictionary(grouping: nodes, by: { $0.path.parent }) {
            count(files.count, in: parent)
        }
    }

    func hasFolders(_ paths: [VaultPath]) -> Bool {
        folders.elementsEqual(paths, by: { $0.value.utf8.elementsEqual($1.value.utf8) })
    }

    mutating func insertFile(_ path: VaultPath) {
        let entry = Entry.file(path)
        let parent = path.parent
        let siblings = entriesByParent[parent] ?? []
        let slot = siblings.firstIndex { Entry.sortedBefore(entry, $0) } ?? siblings.endIndex
        entriesByParent[parent, default: []].insert(entry, at: slot)
        count(1, in: parent)
    }

    /// Files also count in every folder further up.
    private mutating func count(_ files: Int, in folder: VaultPath?) {
        var above = folder
        while let parent = above {
            fileCounts[parent, default: 0] += files
            above = parent.parent
        }
    }

    func isEmpty(_ folder: VaultPath) -> Bool {
        entriesByParent[folder] == nil
    }

    /// Notes and PDFs at any depth. A file can be indexed before its folder is
    /// listed, and a folder that shows no entries must not count it.
    func fileCount(in folder: VaultPath) -> Int {
        isEmpty(folder) ? 0 : fileCounts[folder] ?? 0
    }

    func folders(inside folder: VaultPath) -> [VaultPath] {
        var inside: [VaultPath] = []
        for entry in entriesByParent[folder] ?? [] {
            // Folders sort before files.
            guard case .folder(let path) = entry else { break }
            inside.append(path)
            inside += folders(inside: path)
        }
        return inside
    }

    /// Whether expanding or collapsing all folders inside would visibly change anything.
    /// Expanding also opens the folder itself, collapsing leaves it as it is.
    func changes(inside folder: VaultPath, expanded: Set<VaultPath>) -> (expand: Bool, collapse: Bool) {
        let inside = folders(inside: folder), open = expanded.contains(folder)
        guard !inside.isEmpty else { return (false, false) }
        return (!open || !expanded.isSuperset(of: inside), open && !expanded.isDisjoint(with: inside))
    }

    func visibleRows(expanded: Set<VaultPath>) -> [Row] {
        var rows: [Row] = []
        func appendChildren(of parent: VaultPath?, depth: Int) {
            for entry in entriesByParent[parent] ?? [] {
                rows.append(Row(entry: entry, depth: depth))
                if case .folder(let path) = entry, expanded.contains(path) {
                    appendChildren(of: path, depth: depth + 1)
                }
            }
        }
        appendChildren(of: nil, depth: 0)
        return rows
    }
}
