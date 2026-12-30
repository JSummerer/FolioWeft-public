import FolioWeftCore
import Foundation

/// Where each file of a new picture comes from in the picture on screen.
struct GraphOrigins: Sendable {
    /// The file's own index there. Nil for a new one.
    let kept: [Int?]
    /// The file to start from: itself, or the nearest linked one that was on
    /// screen. Nil without any link to the previous picture.
    let sources: [Int?]
    /// See `GraphGrowth.start`.
    private let growth: [SIMD2<Double>]

    init(of scene: GraphScene, in previous: GraphArrangement?, vault: IndexedGraph) {
        let screen = previous?.scene
        let kept = Self.indices(of: scene, in: previous, vault: vault)
        self.kept = kept
        growth = zip(scene.nodes, kept).map { node, old in
            old.flatMap { screen?.nodes[$0] }.map { SIMD2($0.diameter / node.diameter, 1) } ?? .zero
        }

        // At first open there is no previous file to start from. A fully
        // retained picture also needs no search through the spring network.
        guard kept.contains(where: { $0 != nil }), kept.contains(nil) else {
            sources = kept
            return
        }

        // Outward from the files that stay, so that a whole branch unfolds from its first link.
        var sources = kept
        var links: [Int: [Int]] = [:]
        for (first, second) in scene.springs where kept[first] == nil || kept[second] == nil {
            links[first, default: []].append(second)
            links[second, default: []].append(first)
        }
        var queue = links.keys.filter { kept[$0] != nil }.sorted()
        var next = 0
        while next < queue.count {
            for other in links[queue[next]] ?? [] where sources[other] == nil {
                sources[other] = sources[queue[next]]
                queue.append(other)
            }
            next += 1
        }
        self.sources = sources
    }

    /// A file that had not fully arrived in the previous picture goes on from there.
    func growth(after seen: GraphGrowth) -> [SIMD2<Double>] {
        let start = zip(growth, kept).map { share, old in old.map { share * seen.share($0) } ?? share }
        return start.allSatisfy { $0 == .one } ? [] : start
    }

    /// - Parameter vault: Every file now, whatever a filter hides.
    static func indices(of scene: GraphScene, in previous: GraphArrangement?, vault: IndexedGraph) -> [Int?] {
        guard let previous else { return scene.nodes.map { _ in nil } }
        let screen = previous.scene
        if scene.id == screen.id { return scene.nodes.indices.map { $0 } }
        let ids = GraphFileIDs(before: previous.vault.nodes.lazy.map(\.documentID), now: vault.nodes)
        var kept: [Int?] = scene.nodes.map { node in
            let path = ids.prior(node.index.documentID).map { previous.vault.nodes[$0].path } ?? node.id
            guard let index = screen.index(of: path) else { return nil }
            let old = screen.nodes[index].index
            guard old.kind == node.index.kind, old.documentID == nil || old.documentID == node.index.documentID
            else { return nil }
            return index
        }

        // An ordinary note only gets its ID with the first rename. Infer that
        // one change during a live refresh, never across sessions or a filter.
        let added = kept.indices.filter {
            let node = scene.nodes[$0]
            return kept[$0] == nil && ids.isNew(node.index.documentID) && previous.vault.node(at: node.id) == nil
        }
        guard added.count == 1 else { return kept }
        let gone = previous.vault.nodes.filter {
            $0.kind == .note && $0.documentID == nil && vault.node(at: $0.path) == nil
        }
        if gone.count == 1 { kept[added[0]] = screen.index(of: gone[0].path) }
        return kept
    }
}

/// A copied ID is ambiguous even if a filter hides one of the files.
struct GraphFileIDs {
    private let old: [UUID: Int]
    private let new: [UUID: Int]

    init(before: some Sequence<UUID?>, now: [IndexedNode]) {
        old = Self.index(before)
        new = Self.index(now.lazy.map(\.documentID))
    }

    private static func index(_ ids: some Sequence<UUID?>) -> [UUID: Int] {
        var table = [UUID: Int]()
        for (index, id) in ids.enumerated() {
            if let id { table[id] = table[id] == nil ? index : -1 }
        }
        return table
    }

    func prior(_ id: UUID?) -> Int? {
        guard let id, let index = old[id], index >= 0, (new[id] ?? -1) >= 0 else { return nil }
        return index
    }

    func current(_ id: UUID?) -> Int? {
        guard let id, prior(id) != nil else { return nil }
        return new[id]
    }

    func isNew(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return old[id] == nil && (new[id] ?? -1) >= 0
    }
}
