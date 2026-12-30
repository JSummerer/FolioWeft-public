import Foundation

/// Nodes and directed links from one read of the vault index.
public struct IndexedGraph: Equatable, Sendable {
    package let identity = UUID()
    public let nodes: [IndexedNode]
    public let edges: [IndexedEdge]
    // Keep offsets into this snapshot. A local view can recover the original
    // directed edges (including distinct pages) without scanning the vault.
    private struct Vertex: Sendable {
        let index: Int
        var incident: [Int] = []
    }
    private let vertices: [VaultPath: Vertex]

    init(nodes: [IndexedNode], edges: [IndexedEdge]) {
        self.nodes = nodes
        self.edges = edges
        var lookup = [VaultPath: Vertex](minimumCapacity: nodes.count)
        for (index, node) in nodes.enumerated() {
            lookup[node.path] = Vertex(index: index)
        }
        for (index, edge) in edges.enumerated() {
            lookup[edge.from]?.incident.append(index)
            if edge.from != edge.to { lookup[edge.to]?.incident.append(index) }
        }
        vertices = lookup
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity || (lhs.nodes == rhs.nodes && lhs.edges == rhs.edges)
    }

    package func node(at path: VaultPath) -> IndexedNode? {
        vertices[path].map { nodes[$0.index] }
    }

    /// The position belongs only to this snapshot.
    package func nodeOffset(at path: VaultPath) -> Int? { vertices[path]?.index }

    /// Positions in this snapshot's edge array, including parallel and incoming links.
    package func incidentOffsets(at path: VaultPath) -> [Int] {
        vertices[path]?.incident ?? []
    }

    /// Full index reads order edges by SQLite's binary origin path, then rowid.
    /// Use the same byte order even when this node previously had no links.
    func updating(_ node: IndexedNode, outgoing: [IndexedEdge]) -> IndexedGraph {
        func precedes(_ path: VaultPath) -> Bool {
            path.value.utf8.lexicographicallyPrecedes(node.path.value.utf8)
        }
        var updatedNodes = nodes
        if let slot = vertices[node.path]?.index {
            updatedNodes[slot] = node
        } else {
            let slot = nodes.firstIndex { !precedes($0.path) } ?? nodes.endIndex
            updatedNodes.insert(node, at: slot)
        }
        let start = edges.firstIndex { !precedes($0.from) } ?? edges.endIndex
        let end = edges[start...].firstIndex { $0.from != node.path } ?? edges.endIndex
        var updatedEdges = edges
        updatedEdges.replaceSubrange(start..<end, with: outgoing)
        return IndexedGraph(nodes: updatedNodes, edges: updatedEdges)
    }

    /// Distinct other nodes connected in either direction. Self-links remain in `edges`.
    public func neighbors(of path: VaultPath) -> Set<VaultPath> {
        var result = Set<VaultPath>()
        for index in vertices[path]?.incident ?? [] {
            let edge = edges[index]
            if edge.from != edge.to { result.insert(edge.from == path ? edge.to : edge.from) }
        }
        return result
    }

    /// Only the written, directed assertions. A backlink, co-citation or
    /// suggestion must never acquire a role by association.
    package func judgments(from path: VaultPath) -> [IndexedEdge] {
        (vertices[path]?.incident ?? []).compactMap { index in
            let edge = edges[index]
            return edge.from == path && edge.to != path && edge.origin == .frontMatter
                && (edge.kind == .supports || edge.kind == .contradicts) ? edge : nil
        }
    }

    package struct PDFReference: Identifiable, Sendable {
        package struct ID: Hashable, Sendable {
            let note: VaultPath
            let source: VaultPath
            let page: Int?
        }

        package let note: IndexedNode
        package let source: VaultPath
        package let page: Int?
        package var id: ID { ID(note: note.path, source: source, page: page) }
        package var isPrimary: Bool { note.source == source && note.page == page && page != nil }
    }

    /// Only the page saved with a passage belongs under Saved passages. Its
    /// other links, including selections, are ordinary references in the reader.
    package func pdfReferences(to source: VaultPath, page: Int? = nil)
        -> (passages: [PDFReference], links: [PDFReference]) {
        guard node(at: source)?.kind == .source else { return ([], []) }
        var seen = Set<PDFReference.ID>()
        var passages = [PDFReference]()
        var links = [PDFReference]()
        for offset in vertices[source]?.incident ?? [] {
            let edge = edges[offset]
            guard edge.to == source, edge.origin == .markdown || edge.origin == .wikilink,
                  let note = node(at: edge.from), note.kind == .note else { continue }
            // A selection remains an ordinary edge in the graph. Use its
            // coordinates only to recognize a valid page in the reader.
            let destination = edge.pdfDestinationPage
            if destination == nil && edge.fragment?.hasPrefix("page=") == true { continue }
            if let page, destination != page { continue }
            let reference = PDFReference(note: note, source: source, page: destination)
            guard seen.insert(reference.id).inserted else { continue }
            if note.isPassage && reference.isPrimary {
                passages.append(reference)
            } else {
                links.append(reference)
            }
        }
        // Incoming offsets are already in note path and document order.
        passages.sort { ($0.note.capturedAt ?? .distantPast) > ($1.note.capturedAt ?? .distantPast) }
        return (passages, links)
    }

    /// The inspector needs each page or fragment, even when thousands refer
    /// to the same neighbor. Preserve the SQL order within each destination
    /// using the incident offsets, already ordered by origin and rowid.
    func directConnections(of path: VaultPath) -> [IndexedConnection] {
        guard let incident = vertices[path]?.incident else { return [] }
        var groups = [VaultPath: [Int]]()
        for index in incident {
            let edge = edges[index]
            if edge.from == edge.to { continue }
            let other = edge.from == path ? edge.to : edge.from
            groups[other, default: []].append(index)
        }
        var rows = [IndexedConnection]()
        rows.reserveCapacity(incident.count)
        for other in groups.keys.sorted(by: { $0.value.utf8.lexicographicallyPrecedes($1.value.utf8) }) {
            guard let node = node(at: other), let offsets = groups[other] else { continue }
            for index in offsets {
                let edge = edges[index]
                rows.append(IndexedConnection(node: node, kind: edge.from == path ? .outgoing : .incoming,
                                              edge: edge, sharedSource: nil))
            }
        }
        return rows
    }

    /// Notes citing any of the same PDFs as `path`, matching SQLite's binary
    /// `(node.path, shared_source)` order without a 3-way SQL self-join.
    func sharedSourceConnections(of path: VaultPath) -> [IndexedConnection] {
        guard let incident = vertices[path]?.incident else { return [] }
        var sources = Set<VaultPath>()
        for index in incident {
            let edge = edges[index]
            if edge.from == path && edge.kind == .citation {
                sources.insert(edge.to)
            }
        }
        guard !sources.isEmpty else { return [] }
        struct Pair: Hashable {
            let other: VaultPath
            let source: VaultPath
        }
        var pairs = Set<Pair>()
        for source in sources {
            for index in vertices[source]?.incident ?? [] {
                let edge = edges[index]
                if edge.to == source && edge.kind == .citation && edge.from != path {
                    pairs.insert(Pair(other: edge.from, source: source))
                }
            }
        }
        let sorted = pairs.sorted { lhs, rhs in
            if lhs.other == rhs.other {
                return lhs.source.value.utf8.lexicographicallyPrecedes(rhs.source.value.utf8)
            }
            return lhs.other.value.utf8.lexicographicallyPrecedes(rhs.other.value.utf8)
        }
        return sorted.compactMap { pair in
            guard let node = node(at: pair.other) else { return nil }
            return IndexedConnection(node: node, kind: .sharedSource, edge: nil, sharedSource: pair.source)
        }
    }

    /// Keep the selected nodes and every directed edge between them.
    public func inducedSubgraph(where includesPath: (VaultPath) -> Bool) -> IndexedGraph {
        IndexedGraph(
            nodes: nodes.filter { includesPath($0.path) },
            edges: edges.filter { includesPath($0.from) && includesPath($0.to) }
        )
    }

    /// Links can be followed in either direction. The returned edges retain their recorded direction.
    public func neighborhood(of anchor: VaultPath, depth: Int = 2) -> IndexedGraph {
        localView(of: anchor, depth: depth).graph
    }

    /// Keep a local view's distances with the graph they describe. The same
    /// traversal selects its nodes, nearest cited pages and steps back to the anchor.
    package struct LocalView: Sendable {
        package let graph: IndexedGraph
        let anchor: VaultPath
        let distances: [VaultPath: Int]

        package var citedPages: [VaultPath: Int] {
            graph.citedPages(preferredNote: anchor, distance: distances)
        }

        /// Direct links already have their own inspection rows.
        package func indirectRoute(from path: VaultPath) -> [VaultPath] {
            guard let hops = distances[path], hops > 1 else { return [] }
            return Traversal(graph: graph, anchor: anchor, distances: distances).route(from: path)
        }
    }

    /// Keep a full-vault walk on the existing index. Computing distances
    /// alone doesn't require rebuilding a graph of every reachable file.
    package func traversal(from anchor: VaultPath) -> Traversal {
        Traversal(graph: self, anchor: anchor, distances: distances(from: anchor))
    }

    package struct Traversal: Sendable {
        fileprivate let graph: IndexedGraph
        fileprivate let anchor: VaultPath
        package let distances: [VaultPath: Int]

        package func route(from path: VaultPath) -> [VaultPath] {
            guard distances[path] != nil else { return [] }
            var route = [path]
            var current = path
            while current != anchor {
                guard let next = towardAnchor(from: current) else { return [] }
                route.append(next)
                current = next
            }
            return route
        }

        /// A depth window can stop after a few steps without walking a long
        /// chain to the start. Use the same tie-break as the full route.
        package func towardAnchor(from path: VaultPath) -> VaultPath? {
            guard let hops = distances[path], hops > 0 else { return nil }
            if hops == 1 { return anchor }
            let closer = graph.neighbors(of: path).lazy.filter { distances[$0] == hops - 1 }
            return closer.min { $0.value < $1.value }
        }
    }

    package func localView(of anchor: VaultPath, depth: Int, including accepts: (IndexedNode) -> Bool = { _ in true }) -> LocalView {
        let hops = distances(from: anchor, upTo: depth, including: accepts)
        let visible: IndexedGraph
        if hops.count == nodes.count {
            visible = self
        } else if hops.count > nodes.count / 2 {
            // A broad view is cheaper to stream in order than to collect and sort.
            visible = inducedSubgraph { hops[$0] != nil }
        } else {
            var selectedNodes: [Int] = []
            var selectedEdges: [Int] = []
            for path in hops.keys {
                guard let vertex = vertices[path] else { continue }
                selectedNodes.append(vertex.index)
                for index in vertex.incident {
                    let edge = edges[index]
                    if edge.from == path, hops[edge.to] != nil { selectedEdges.append(index) }
                }
            }
            visible = IndexedGraph(nodes: selectedNodes.sorted().map { nodes[$0] },
                                   edges: selectedEdges.sorted().map { edges[$0] })
        }
        return LocalView(graph: visible, anchor: anchor, distances: hops)
    }

    /// Shortest hop counts from an indexed node, including zero for the node itself.
    public func distances(from anchor: VaultPath, upTo depth: Int = .max) -> [VaultPath: Int] {
        distances(from: anchor, upTo: depth, including: { _ in true })
    }

    private func distances(from anchor: VaultPath, upTo depth: Int, including accepts: (IndexedNode) -> Bool) -> [VaultPath: Int] {
        guard vertices[anchor] != nil else { return [:] }
        var distance = [anchor: 0]
        var excluded = Set<VaultPath>()
        var frontier = [anchor]
        var step = 0
        while !frontier.isEmpty && step < depth {
            step += 1
            var next: [VaultPath] = []
            for path in frontier {
                for index in vertices[path]?.incident ?? [] {
                    let edge = edges[index]
                    let neighbor = edge.from == path ? edge.to : edge.from
                    guard distance[neighbor] == nil, !excluded.contains(neighbor), let node = node(at: neighbor) else { continue }
                    guard accepts(node) else {
                        excluded.insert(neighbor)
                        continue
                    }
                    distance[neighbor] = step
                    next.append(neighbor)
                }
            }
            frontier = next
        }
        return distance
    }

    /// Preferred destinations for all cited PDFs in this graph, with at most one traversal.
    /// Unreachable citations tie at the greatest distance, so their lowest page wins.
    public func citedPages(preferredNote: VaultPath?) -> [VaultPath: Int] {
        guard edges.contains(where: { $0.kind == .citation }) else { return [:] }
        let distance = preferredNote.map { distances(from: $0) } ?? [:]
        return citedPages(preferredNote: preferredNote, distance: distance)
    }

    private func citedPages(preferredNote: VaultPath?, distance: [VaultPath: Int]) -> [VaultPath: Int] {
        var best: [VaultPath: (hops: Int, page: Int)] = [:]
        for edge in edges where edge.kind == .citation {
            guard let page = edge.page else { continue }
            let candidate = (distance[edge.from] ?? Int.max, page)
            if let current = best[edge.to], current <= candidate { continue }
            best[edge.to] = candidate
        }
        var pages = best.mapValues(\.page)
        // A primary citation wins even if this same note also cites an earlier page.
        if let preferredNote, let note = node(at: preferredNote),
           let source = note.source, let page = note.page, pages[source] != nil {
            pages[source] = page
        }
        return pages
    }

    /// Prefer the open note's primary citation, then the lowest cited page among the closest notes.
    public func citedPage(for source: VaultPath, preferredNote: VaultPath?) -> Int? {
        if let preferredNote, let note = node(at: preferredNote),
           note.source == source, let page = note.page {
            return page
        }
        return citedPages(preferredNote: preferredNote)[source]
    }
}

extension IndexedEdge {
    /// Only for a known PDF destination. A selection carries coordinates
    /// as well as a page, and stays an ordinary link in the graph.
    package var pdfDestinationPage: Int? { page ?? NoteLink.selectionPage(in: fragment) }
}

extension IndexedNode {
    public var graphLabel: String {
        guard isPassage else {
            // A heading can start with the filename as a self-link, followed
            // by e.g. a second language. Unwrap only that exact leading link.
            guard kind == .note, title.hasPrefix("[["), let end = title.range(of: "]]") else { return title }
            let target = title[..<end.lowerBound].dropFirst(2)
            guard target == (path.name as NSString).deletingPathExtension else { return title }
            let words = target.split(separator: "_").joined(separator: " ")
            return words.isEmpty ? title : words + title[end.upperBound...]
        }
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty { return reason }
        return quote?.split(whereSeparator: \.isNewline)
            .first(where: { !$0.allSatisfy(\.isWhitespace) })
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? title
    }
}
