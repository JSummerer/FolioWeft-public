import FolioWeftCore
import Foundation

/// A request is independent of gesture state. Only a change to the part of
/// the graph being read should cause the worker to prepare another page.
struct GraphDepthQuery: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case browse
        case overview
        case compare(Int)
    }

    var axis = GraphDepthAxis.tree
    var folder: Int?
    var through: Int?
    /// A real child or descendant, so resizing keeps the same place.
    var target: Int?
    var content = Content.browse
}

struct GraphDepthSlice: Sendable {
    struct Page: Sendable {
        let start: Int
        let end: Int
        let items: [Int]
        let previous: Int?
        let next: Int?
        var count: Int { items.count }
        var divided: Bool { previous != nil || next != nil }

        init(_ ids: [Int], around index: Int, capacity: Int) {
            let start = min(index, max(0, ids.count - 1)) / capacity * capacity
            let end = min(ids.count, start + capacity)
            self.start = start
            self.end = end
            items = ids
            previous = start > 0 ? ids[start - capacity] : nil
            next = end < ids.count ? ids[end] : nil
        }
    }

    struct Arrow: Hashable, Sendable {
        let from: Int
        let to: Int
        let kind: IndexedEdge.Kind

        var bend: CGFloat {
            switch kind {
            case .ordinary: 0
            case .citation: 12
            case .supports: 24
            case .contradicts: 34
            }
        }
    }

    let query: GraphDepthQuery
    let folder: Int
    let levels: [Int]
    let unreachable: Int?
    let maximum: Int
    let first: Int
    let visible: [Int]
    let page: Page?
    let treePath: [Int]
    let linkPath: [Int]
    private(set) var needsRouteReader = false
    private(set) var arrows = [Arrow]()
    private(set) var internalLinks = 0
    private(set) var population = [Int: Int]()
    private(set) var cloud: GraphCloud?
    var axis: GraphDepthAxis { query.axis }
    var overview: Bool { query.content == .overview }
    var comparing: Bool { !treePath.isEmpty }
    private(set) var grouped = false

    static let smallGraphLimit = 22

    static func capacity(width: CGFloat) -> Int {
        // A band has two rows in depth. Keep filenames readable in either.
        max(4, min(12, Int((width - 54) / 160) * 2))
    }

    init(map: GraphDepthMap, links: GraphDepthLinks, query: GraphDepthQuery, capacity: Int) {
        self.query = query
        folder = query.folder ?? map.root
        let tree = query.axis == .tree
        levels = tree ? map.levels : links.levels
        unreachable = tree ? nil : links.unreachable
        switch query.content {
        case .overview:
            maximum = tree ? map.maximum : links.rows.count - 1
            visible = Array(map.scene.nodes.indices)
            for id in visible { population[levels[id], default: 0] += 1 }
            first = population.keys.min() ?? 0
            cloud = GraphCloud(map: map, levels: levels, population: population)
            page = nil
            treePath = []
            linkPath = []
            return
        case .compare(let end):
            treePath = map.treePath(from: links.anchor, to: end)
            linkPath = links.path(to: end, in: map)
            // Only the endpoints are files on the tree path. When there
            // is a link path it already contains both, in traversal order.
            visible = linkPath.isEmpty ? treePath : treePath.filter(map.isFolder) + linkPath
            maximum = visible.lazy.map { map.levels[$0] }.max() ?? 0
            first = visible.lazy.map { map.levels[$0] }.min() ?? 0
            page = nil
            // A short, flat walk can exhaust a single level on a narrow
            // screen even when both paths fit vertically.
            needsRouteReader = maximum - first > 4 || visible.count > 16 ||
                Dictionary(grouping: visible) { map.levels[$0] }.values.contains { $0.count > capacity }
            if !needsRouteReader { arrows = Self.distinct(map.routes(along: linkPath)) }
        case .browse:
            treePath = []
            linkPath = []
            let window = tree
                ? Self.tree(map, folder: folder, query: query, capacity: capacity)
                : Self.links(map, links, query: query, capacity: capacity)
            maximum = window.maximum
            visible = window.visible
            let heights = tree ? map.levels : links.levels
            first = window.visible.lazy.map { heights[$0] }.min() ?? 0
            page = window.page
            makeArrows(map)
        }
    }

    func label(_ level: Int) -> String {
        if level == unreachable { return "No path" }
        return axis == .tree ? "L\(level)" : "\(level)"
    }

    func includes(_ id: Int) -> Bool {
        overview ? levels.indices.contains(id) : visible.contains(id)
    }

    private typealias Window = (maximum: Int, visible: [Int], page: Page?)

    /// Prefer complete levels. On an explicitly deeper level, page only
    /// the tips of the tree and carry their real ancestors along with them.
    private static func tree(_ map: GraphDepthMap, folder: Int, query: GraphDepthQuery,
                             capacity: Int) -> Window {
        let root = map.items[folder]
        var limit = root.level + 1
        var tips = root.children
        if query.through == nil {
            var total = 1 + tips.count
            while limit < min(root.deepest, root.level + 3), tips.count <= capacity {
                let added = tips.reduce(0) { $0 + map.items[$1].children.count }
                let width = added + tips.count { !map.isFolder($0) }
                guard width <= capacity, total + added <= smallGraphLimit else { break }
                tips = tips.flatMap { map.isFolder($0) ? map.items[$0].children : [$0] }
                total += added
                limit += 1
            }
        }
        let requested = query.through ?? query.target.map { map.levels[$0] } ?? limit
        if requested > limit {
            limit = min(root.deepest, requested)
            tips = tipsAtLevel(limit, in: root, map: map)
        }
        let index = query.target.flatMap { target in
            tips.count > capacity ? tips.firstIndex { map.contains(target, in: $0) || map.contains($0, in: target) } : nil
        } ?? 0
        let page = Page(tips, around: index, capacity: capacity)
        let first = max(root.level, limit - 3)
        var visible = [Int](), seen = Set<Int>()
        for tip in tips[page.start..<page.end] {
            var current: Int? = tip
            while let id = current, map.levels[id] >= first, seen.insert(id).inserted {
                visible.append(id)
                current = map.items[id].parent
            }
        }
        return (limit, visible, page)
    }

    /// Once the subtree is taller than the window, skip branches which
    /// never reach the requested level. Avoid recursion on deep paths.
    private static func tipsAtLevel(_ level: Int, in root: GraphDepthMap.Item, map: GraphDepthMap) -> [Int] {
        let includeEarlyFiles = level - root.level <= 3
        var stack = Array(root.children.reversed()), tips = [Int]()
        while let id = stack.popLast() {
            let item = map.items[id]
            if item.level == level || (includeEarlyFiles && !map.isFolder(id)) {
                tips.append(id)
            } else if includeEarlyFiles || item.deepest >= level {
                stack.append(contentsOf: item.children.reversed())
            }
        }
        return tips
    }

    /// Show a small connected component in full. At scale, page by real
    /// distance and retain up to three preceding steps for orientation.
    private static func links(_ map: GraphDepthMap, _ links: GraphDepthLinks, query: GraphDepthQuery,
                              capacity: Int) -> Window {
        let rows = links.rows
        let last = rows.count - 1
        if map.root <= smallGraphLimit, last <= 5, rows.allSatisfy({ $0.count <= (last > 3 ? capacity / 2 : capacity) }) {
            return (last, rows.flatMap { $0 }, nil)
        }
        // A disconnected shelf is available on request. It must not look
        // like the immediate neighborhood of an isolated starting file.
        let initial = last > 0 && links.unreachable != 1 ? 1 : 0
        let limit = min(last, max(0, query.through ?? initial))
        let row = rows[limit]
        let index = query.target.flatMap { row.firstIndex(of: $0) } ?? 0
        let page = Page(row, around: index, capacity: capacity)
        var visible = [Int](), seen = Set<Int>()
        if limit == links.unreachable { visible.append(links.anchor) }
        for tip in row[page.start..<page.end] {
            var current: Int? = tip
            for _ in 0...3 {
                guard let id = current, seen.insert(id).inserted else { break }
                visible.append(id)
                current = links.predecessor(of: id, in: map)
            }
        }
        return (limit, visible, page)
    }

    private static func distinct(_ routes: [GraphScene.Route]) -> [Arrow] {
        var seen = Set<Arrow>()
        return routes.compactMap { route in
            let arrow = Arrow(from: route.from, to: route.to, kind: route.kind)
            return seen.insert(arrow).inserted ? arrow : nil
        }
    }

    /// A collapsed folder is a drawing endpoint only. Direction and kind
    /// survive bundling. All the underlying citations stay in the inspector.
    private mutating func makeArrows(_ map: GraphDepthMap) {
        let files = Set(visible.filter { !map.isFolder($0) })
        let folds = visible.filter { map.isFolder($0) && levels[$0] == maximum }
        guard !folds.isEmpty else {
            // Count each route at its source. For a popular index file,
            // sort just this page's connections, never all its backlinks.
            var edges = [GraphScene.Route]()
            for id in files {
                for offset in map.scene.incidentEdges(at: id) {
                    guard let edge = map.route(offset), edge.from == id, files.contains(edge.to) else { continue }
                    edges.append(edge)
                }
            }
            arrows = Self.distinct(edges.sorted { $0.id < $1.id })
            return
        }
        grouped = true
        var groups = [Int](repeating: -1, count: map.root)
        for id in folds {
            for index in map.items[id].range { groups[index] = id }
        }
        for id in files { groups[map.items[id].ordinal] = id }
        var seen = Set<Arrow>()
        for edge in map.scene.routes {
            let a = groups[map.items[edge.from].ordinal], b = groups[map.items[edge.to].ordinal]
            guard a >= 0, b >= 0 else { continue }
            if a == b && map.isFolder(a) { internalLinks += 1; continue }
            let arrow = Arrow(from: a, to: b, kind: edge.kind)
            if seen.insert(arrow).inserted { arrows.append(arrow) }
        }
    }
}
