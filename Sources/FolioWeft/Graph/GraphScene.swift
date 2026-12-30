import Foundation
import FolioWeftCore

/// Graph geometry is independent of the window, camera, and view that draws it.
struct GraphScene: Sendable {
    struct Node: Sendable {
        let index: IndexedNode
        let center: CGPoint
        let diameter: CGFloat
        var id: VaultPath { index.path }
    }

    struct Link: Identifiable, Sendable {
        let id: Int
        let index: IndexedEdge
        let start: CGPoint
        let firstControl: CGPoint
        let secondControl: CGPoint
        let end: CGPoint

        var bounds: CGRect {
            let left = min(start.x, firstControl.x, secondControl.x, end.x)
            let right = max(start.x, firstControl.x, secondControl.x, end.x)
            let top = min(start.y, firstControl.y, secondControl.y, end.y)
            let bottom = max(start.y, firstControl.y, secondControl.y, end.y)
            // A straight horizontal or vertical link still occupies the viewport.
            return CGRect(x: left, y: top, width: right - left, height: bottom - top).insetBy(dx: -1, dy: -1)
        }

        func point(at fraction: CGFloat) -> CGPoint {
            let remaining = 1 - fraction
            let startWeight = remaining * remaining * remaining
            let firstWeight = 3 * remaining * remaining * fraction
            let secondWeight = 3 * remaining * fraction * fraction
            let endWeight = fraction * fraction * fraction
            return start * startWeight + firstControl * firstWeight
                + secondControl * secondWeight + end * endWeight
        }
    }

    static let labelWidth: CGFloat = 152
    static let overviewSpacing: CGFloat = 145
    var isSmall: Bool { nodes.count <= 30 }
    var maximumZoom: CGFloat { usesOverviewLayout ? 128 : (isSmall ? 2.5 : 16) }
    static let overviewNodeThreshold = 256
    private static let landmarkThreshold = 30
    var canScan: Bool { anchorIndex == nil && nodes.count > Self.landmarkThreshold }

    /// Integer endpoints keep path hashing, sorting and duplicate detection out of the display loop.
    struct Route: Sendable {
        let id: Int
        let from: Int
        let to: Int
        let bend: CGFloat
        let fanCount: Int
        let smallerDegree: Float
        let kind: IndexedEdge.Kind
        let isRepresentative: Bool
        let joinsHubs: Bool
    }

    /// Compact drawing data in node order. The hot overview loop can touch
    /// both ends of a hundred thousand lines without loading note contents.
    struct Marker: Sendable {
        let diameter: CGFloat
        let kind: GraphNodeKind
        // Drawing needs a numeric weight, without following a pointer to
        // each node's list of neighbors twice per frame.
        let degree: Float
    }

    /// Node and route indices are only valid within one identity.
    let id: UUID
    let nodes: [Node]
    let markers: [Marker]
    let largestMarker: Int?
    let centers: [CGPoint]
    let routes: [Route]
    let citationRoutes: [Int]
    let springs: [(Int, Int)]
    let neighbors: [[Int]]
    let placementOrder: [Int]
    let largestNetwork: [Int]
    let hubs: GraphHubs
    let anchorIndex: Int?
    private let graph: IndexedGraph
    var edges: [IndexedEdge] { graph.edges }
    var links: [Link] { routes.map { link($0, at: centers) } }
    let bounds: CGRect
    let usesOverviewLayout: Bool
    let qualifiers: [VaultPath: String]
    let noteCount: Int
    let passageCount: Int
    let edgeKinds: Set<IndexedEdge.Kind>

    /// - Parameter previous: Reused, identity included, when only the text of its files changed.
    init(graph: IndexedGraph, anchor: VaultPath?, continuing prior: GraphScene? = nil,
         landmarks: [Int: GraphHubs.Landmark] = [:]) {
        let previous = prior?.hasShape(of: graph, anchor: anchor) == true ? prior : nil
        self.graph = graph
        noteCount = graph.nodes.count { $0.kind == .note }
        passageCount = graph.nodes.count { $0.isPassage }
        qualifiers = Self.qualifiers(for: graph.nodes)
        edgeKinds = Set(graph.edges.map(\.kind))
        usesOverviewLayout = graph.nodes.count > Self.overviewNodeThreshold
        if let previous {
            id = previous.id
            nodes = zip(graph.nodes, previous.nodes).map {
                Node(index: $0, center: $1.center, diameter: $1.diameter)
            }
            largestMarker = previous.largestMarker
            markers = previous.markers
            centers = previous.centers
            routes = previous.routes
            citationRoutes = previous.citationRoutes
            springs = previous.springs
            neighbors = previous.neighbors
            placementOrder = previous.placementOrder
            largestNetwork = previous.largestNetwork
            hubs = previous.hubs
            anchorIndex = previous.anchorIndex
            bounds = previous.bounds
            return
        }
        id = UUID()
        var bundles: [Endpoints: [Int]] = [:]
        for (index, edge) in graph.edges.enumerated() {
            guard let from = graph.nodeOffset(at: edge.from), let to = graph.nodeOffset(at: edge.to) else { continue }
            bundles[Endpoints(from, to), default: []].append(index)
        }
        let endpoints = bundles.keys.sorted()
        let springs = endpoints.compactMap { pair -> (Int, Int)? in
            pair.first == pair.second ? nil : (pair.first, pair.second)
        }
        self.springs = springs
        let fixed = anchor.flatMap(graph.nodeOffset)
        anchorIndex = fixed
        let placement = OrganicGraphLayout(nodeCount: graph.nodes.count, springs: springs,
                                           anchor: fixed, spacing: Self.overviewSpacing)
        let centers = placement.centers
        self.centers = centers
        let positioned = graph.nodes.enumerated().map { offset, index in
            let baseline: CGFloat = index.kind == .source ? 11 : 9
            let growth = min(40, sqrt(CGFloat(placement.degrees[offset])) * 4.5)
            return Node(index: index, center: centers[offset], diameter: baseline + growth)
        }
        nodes = positioned
        markers = positioned.enumerated().map { index, node in
            Marker(diameter: node.diameter, kind: GraphNodeKind(node.index), degree: Float(placement.degrees[index]))
        }
        neighbors = placement.neighbors
        placementOrder = placement.roots
        largestNetwork = placement.largestNetwork
        if anchor == nil && positioned.count > Self.landmarkThreshold {
            var remembered = landmarks
            if remembered.isEmpty, let prior, !prior.hubs.landmarks.isEmpty {
                let ids = GraphFileIDs(before: prior.graph.nodes.lazy.map(\.documentID), now: graph.nodes)
                for (rank, index) in prior.hubs.landmarks.enumerated() {
                    let old = prior.nodes[index].index
                    if let new = ids.current(old.documentID) ?? graph.nodeOffset(at: old.path),
                       old.kind == graph.nodes[new].kind,
                       old.documentID == nil || old.documentID == graph.nodes[new].documentID,
                       let hue = prior.hubs.swatches[index] {
                        remembered[new] = .init(rank: rank, hue: hue)
                    }
                }
            }
            hubs = GraphHubs.locate(in: positioned, neighbors: placement.neighbors, ranked: placement.roots,
                                    remembered: remembered)
        } else {
            hubs = .empty
        }
        largestMarker = positioned.indices.max { positioned[$0].diameter < positioned[$1].diameter }
        // A pair shares one spring. Draw one line per relation kind at fit,
        // keeping every direction, page and fragment for inspection and detail.
        var routes: [Route] = []
        routes.reserveCapacity(graph.edges.count)
        for pair in endpoints {
            let bundle = bundles[pair, default: []]
            var seen = Set<IndexedEdge.Kind>()
            let gap = min(38, 190 / CGFloat(max(1, bundle.count - 1)))
            let first = placement.degrees[pair.first], second = placement.degrees[pair.second]
            // Many neighbors on both ends can mean a dense patch inside
            // one neighborhood. Only emphasize bridges between separate ones.
            let bridge = min(first, second) > 5 && !hubs.neighborhoods.isEmpty
                && hubs.neighborhoods[pair.first] != hubs.neighborhoods[pair.second]
            for (offset, id) in bundle.enumerated() {
                let edge = graph.edges[id]
                let forward = graph.nodes[pair.first].path == edge.from
                let separation = CGFloat(offset) - CGFloat(bundle.count - 1) / 2
                let bend = pair.first == pair.second
                    ? CGFloat(offset) * min(12, 72 / CGFloat(bundle.count)) + 44
                    : separation * (forward ? gap : -gap)
                routes.append(Route(id: id, from: forward ? pair.first : pair.second,
                                    to: forward ? pair.second : pair.first, bend: bend,
                                    fanCount: max(first, second), smallerDegree: Float(min(first, second)),
                                    kind: edge.kind, isRepresentative: seen.insert(edge.kind).inserted, joinsHubs: bridge))
            }
        }
        routes.sort { $0.id < $1.id }
        self.routes = routes
        citationRoutes = routes.indices.filter { routes[$0].kind == .citation }
        bounds = Self.fittedBounds(centers, routes: routes)
    }

    var anchorPath: VaultPath? { anchorIndex.map { nodes[$0].id } }

    /// The same files and links in the same order. Titles and text may differ.
    private func hasShape(of graph: IndexedGraph, anchor: VaultPath?) -> Bool {
        anchorPath == anchor && nodes.count == graph.nodes.count && edges == graph.edges
            && zip(nodes, graph.nodes).allSatisfy {
                $0.index.path == $1.path && $0.index.kind == $1.kind && $0.index.isPassage == $1.isPassage
                    && $0.index.documentID == $1.documentID
            }
    }

    static func margin(around point: CGPoint) -> CGRect {
        CGRect(x: point.x - labelWidth / 2, y: point.y - 32, width: labelWidth, height: 92)
    }

    /// The camera stays put while dragging. Refit only on request or after changing forces.
    func fittedBounds(_ centers: [CGPoint]) -> CGRect {
        Self.fittedBounds(centers, routes: routes)
    }

    private static func fittedBounds(_ centers: [CGPoint], routes: [Route]) -> CGRect {
        guard let first = centers.first else { return .zero }
        var left = first.x, right = first.x, top = first.y, bottom = first.y
        for point in centers {
            left = min(left, point.x)
            right = max(right, point.x)
            top = min(top, point.y)
            bottom = max(bottom, point.y)
        }
        // Leave extra space for self-links and the outermost parallel curves in a small scene.
        let margin = labelWidth / 2
        var frame = CGRect(x: left - margin, y: top - 32,
                           width: right - left + 2 * margin, height: bottom - top + 92)
        if centers.count <= 160 {
            for route in routes where abs(route.bend) > 24 {
                let center = centers[route.from]
                if route.from == route.to {
                    frame = frame.union(CGRect(x: center.x - 36, y: center.y - route.bend - 12,
                                              width: 72, height: route.bend + 12))
                } else {
                    let middle = (center + centers[route.to]) * 0.5
                    let radius = abs(route.bend) + 12
                    frame = frame.union(CGRect(x: middle.x - radius, y: middle.y - radius,
                                              width: radius * 2, height: radius * 2))
                }
            }
        }
        return frame
    }

    /// Several directed rows may refer to a single file. Only distinct paths need disambiguation.
    static func qualifiers(for nodes: [IndexedNode]) -> [VaultPath: String] {
        var result: [VaultPath: String] = [:]
        let groups = Dictionary(grouping: nodes.indices) { nodes[$0].graphLabel }
        for group in groups.values where group.count > 1 {
            let paths = Set(group.map { nodes[$0].path })
            guard paths.count > 1 else { continue }
            let distinctFolders = Set(paths.map { $0.parent?.name ?? "/" }).count == paths.count
            let distinctNames = Set(paths.map(\.name)).count == paths.count
            for path in paths {
                if distinctFolders { result[path] = path.parent?.name ?? "/" }
                else { result[path] = distinctNames ? path.name : path.value }
            }
        }
        return result
    }

    func positionedNode(at path: VaultPath) -> Node? {
        index(of: path).map { nodes[$0] }
    }

    func node(at path: VaultPath) -> IndexedNode? {
        positionedNode(at: path)?.index
    }

    func index(of path: VaultPath) -> Int? { graph.nodeOffset(at: path) }

    func incidentEdges(at index: Int) -> [Int] {
        graph.incidentOffsets(at: nodes[index].id)
    }

    private struct Endpoints: Hashable, Comparable {
        let first: Int
        let second: Int

        init(_ from: Int, _ to: Int) {
            first = min(from, to)
            second = max(from, to)
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.first == rhs.first ? lhs.second < rhs.second : lhs.first < rhs.first
        }
    }

    func node(_ index: Int, at centers: [CGPoint]) -> Node {
        let node = nodes[index]
        return Node(index: node.index, center: centers[index], diameter: node.diameter)
    }

    func link(_ route: Route, at centers: [CGPoint]) -> Link {
        let id = route.id, edge = edges[id]
        let from = node(route.from, at: centers), to = node(route.to, at: centers)
        let fromRadius = from.diameter / 2 + 3
        let toRadius = to.diameter / 2 + 4
        if route.from == route.to {
            let rise = route.bend
            return Link(id: id, index: edge,
                        start: from.center + CGPoint(x: -7, y: -fromRadius),
                        firstControl: from.center + CGPoint(x: -36, y: -rise),
                        secondControl: from.center + CGPoint(x: 36, y: -rise),
                        end: from.center + CGPoint(x: 7, y: -toRadius))
        }
        let delta = to.center - from.center
        let unit = delta * (1 / max(delta.length, 1))
        let start = from.center + unit * fromRadius
        let end = to.center - unit * toRadius
        let normal = CGPoint(x: -unit.y, y: unit.x)
        let bend = normal * route.bend
        return Link(id: id, index: edge, start: start,
                    firstControl: start + (end - start) * (1 / 3) + bend,
                    secondControl: start + (end - start) * (2 / 3) + bend, end: end)
    }
}

private extension CGPoint {
    var length: CGFloat { hypot(x, y) }

    static func + (left: Self, right: Self) -> Self {
        Self(x: left.x + right.x, y: left.y + right.y)
    }

    static func - (left: Self, right: Self) -> Self {
        Self(x: left.x - right.x, y: left.y - right.y)
    }

    static func * (left: Self, scale: CGFloat) -> Self {
        Self(x: left.x * scale, y: left.y * scale)
    }
}
