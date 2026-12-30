import FolioWeftCore
import Foundation

/// Display-only hierarchy. File offsets stay identical to GraphScene. Folders
/// follow the files and never become index vertices or evidence for a link.
struct GraphDepthMap: Sendable {
    struct Item: Sendable {
        let path: String
        let name: String
        let parent: Int?
        let level: Int
        var plane: CGPoint
        var files: Int
        var children: [Int] = []
        var deepest = 0
        var ordinal = 0
        var outlineIndex = 0
        var isFolderNote = false
        var range: Range<Int> { ordinal..<(ordinal + files) }
        var qualifier: String?
        // Distinguish an index note from its folder before qualifying
        // repeated names. Both the diagram and route reader use this label.
        var displayName: String { isFolderNote ? (path as NSString).lastPathComponent : name }
        var title: String { qualifier.map { "\(displayName) · \($0)" } ?? displayName }
        var fileCount: String { "\(files.formatted()) \(files == 1 ? "file" : "files")" }
    }

    let scene: GraphScene
    let graph: IndexedGraph
    let items: [Item]
    let maximum: Int
    let levels: [Int]
    let order: [Int]
    private let routeOffsets: [Int: Int]
    private var busyConnections = [Int: Connections]()
    /// Radius of the normalized map in the original layout's units.
    let radius: CGFloat
    var root: Int { scene.nodes.count }
    func isFolder(_ id: Int) -> Bool { id >= root }

    init(layout: GraphLayout, centers: [CGPoint]) {
        let scene = layout.scene
        self.scene = scene
        graph = layout.graph
        routeOffsets = scene.routes.count == scene.edges.count ? [:]
            : Dictionary(uniqueKeysWithValues: scene.routes.enumerated().map { ($1.id, $0) })
        let points = centers.count == scene.nodes.count ? centers : scene.centers
        var bounds = CGRect.null
        for point in points { bounds = bounds.union(CGRect(origin: point, size: .zero)) }
        let radius = max(1, max(bounds.width, bounds.height) * 0.54)
        self.radius = radius
        let root = scene.nodes.count
        let vault = Item(path: "", name: "Vault", parent: nil, level: 0, plane: .zero, files: 0)
        var items = Array(repeating: vault, count: root + 1)
        var folders = [String: Int]()
        for (index, node) in scene.nodes.enumerated() {
            let point = points[index]
            let plane = CGPoint(x: (point.x - bounds.midX) / radius, y: (point.y - bounds.midY) / radius)
            let parts = node.id.value.split(separator: "/")
            var parent = root
            var prefix = ""
            for name in parts.dropLast() {
                if !prefix.isEmpty { prefix += "/" }
                prefix += name
                if let folder = folders[prefix] {
                    parent = folder
                } else {
                    let id = items.count
                    folders[prefix] = id
                    items.append(Item(path: prefix, name: String(name), parent: parent,
                                      level: items[parent].level + 1, plane: .zero, files: 0))
                    items[parent].children.append(id)
                    parent = id
                }
            }
            let name = node.index.kind == .source ? node.id.name : (node.id.name as NSString).deletingPathExtension
            items[index] = Item(path: node.id.value, name: name, parent: parent, level: parts.count,
                                plane: plane, files: 1)
            items[index].isFolderNote = parent != root && node.index.kind == .note && name == items[parent].name
            items[parent].children.append(index)
        }
        // Parents always precede child folders. Count and sum each subtree once.
        for folder in (root..<items.count).reversed() {
            // Stable pages share the same order as the inspector and List.
            let children = items[folder].children.sorted { a, b in
                if (a >= root) != (b >= root) { return a >= root }
                // Field methods.md should be easy to find even when it
                // shares a folder with thousands of Field methods · n files.
                if items[a].isFolderNote != items[b].isFolderNote { return items[a].isFolderNote }
                return items[a].path < items[b].path
            }
            items[folder].children = children
            var deepest = 0
            var sum = CGPoint.zero
            var count = 0
            for child in children {
                let item = items[child]
                deepest = max(deepest, item.deepest, item.level)
                count += item.files
                sum.x += item.plane.x * CGFloat(item.files)
                sum.y += item.plane.y * CGFloat(item.files)
            }
            items[folder].deepest = deepest
            items[folder].files = count
            items[folder].plane = CGPoint(x: sum.x / CGFloat(max(1, count)), y: sum.y / CGFloat(max(1, count)))
        }
        items[root].plane = CGPoint(x: 0, y: -0.78)
        // An index note and its folder share the same context. For
        // North/Station/Station.md, "North" distinguishes the station.
        for range in [0..<root, root..<items.count] {
            let names = Dictionary(grouping: range) { items[$0].displayName }
            for ids in names.values where ids.count > 1 {
                let contexts = ids.map { id in
                    let parent = items[id].parent ?? root
                    return items[id].isFolderNote ? items[parent].parent ?? root : parent
                }
                let unique = Set(contexts.map { items[$0].name }).count == ids.count
                for (id, context) in zip(ids, contexts) {
                    let name = unique ? items[context].name : items[context].path
                    items[id].qualifier = name.isEmpty ? "/" : name
                }
            }
        }
        // Each subtree owns a contiguous interval of files. A boundary
        // check never needs path prefixes or walks from every file to root.
        var order = [Int](), stack = [root]
        var ordinal = 0
        while let id = stack.popLast() {
            items[id].outlineIndex = order.count
            order.append(id)
            items[id].ordinal = ordinal
            if id < root { ordinal += 1 }
            else { stack.append(contentsOf: items[id].children.reversed()) }
        }
        self.order = order
        self.items = items
        levels = items.map(\.level)
        maximum = max(1, items[root].deepest)

        // Prepare the largest fans once on the layout worker. The inspector
        // and arrows can then appear in the same frame without a second
        // layout pass or a full scan of a very busy file on the UI thread.
        for file in scene.nodes.indices where scene.incidentEdges(at: file).count > 256 {
            let partition = connections(at: file)
            busyConnections[file] = partition
        }
    }

    func contains(_ id: Int, in folder: Int) -> Bool {
        items[id].level >= items[folder].level && items[folder].range.contains(items[id].ordinal)
    }

    func crossings(of folder: Int) -> [Crossing] {
        let span = items[folder].range
        return scene.routes.compactMap { edge in
            let a = span.contains(items[edge.from].ordinal)
            let b = span.contains(items[edge.to].ordinal)
            guard a != b else { return nil }
            return Crossing(edge: edge.id, inside: a ? edge.from : edge.to, outside: a ? edge.to : edge.from)
        }
    }

    struct Crossing: Identifiable, Sendable {
        let edge: Int
        let inside: Int
        let outside: Int
        var id: String { "crossing-\(edge)" }
    }

    func ancestor(_ index: Int, through level: Int) -> Int {
        var current = index
        while items[current].level > level, let parent = items[current].parent { current = parent }
        return current
    }

    func lineage(_ id: Int) -> [Int] {
        var path = [id]
        while let current = path.last, let parent = items[current].parent { path.append(parent) }
        return path
    }

    func treePath(from start: Int, to end: Int) -> [Int] {
        var a = lineage(start), b = lineage(end)
        while a.count > 1, b.count > 1, a[a.count - 2] == b[b.count - 2] {
            a.removeLast()
            b.removeLast()
        }
        return a + b.dropLast().reversed()
    }

    /// A partially resolved index can omit an earlier route.
    func route(_ id: Int) -> GraphScene.Route? {
        guard scene.edges.indices.contains(id) else { return nil }
        if scene.routes.count == scene.edges.count { return scene.routes[id] }
        return routeOffsets[id].map { scene.routes[$0] }
    }

    /// Keep every written direction and page between consecutive files. A
    /// link can be followed backwards without reversing its drawn arrow.
    func routes(along path: [Int]) -> [GraphScene.Route] {
        var result: [GraphScene.Route] = []
        for (a, b) in zip(path, path.dropFirst()) {
            // Both endpoints index the same edge IDs. A walk out of a hub
            // can usually be read from its much smaller neighbor.
            let left = scene.incidentEdges(at: a), right = scene.incidentEdges(at: b)
            for id in left.count <= right.count ? left : right {
                guard let route = route(id) else { continue }
                if route.from == a && route.to == b || route.from == b && route.to == a {
                    result.append(route)
                }
            }
        }
        return result
    }

    struct Connections: Sendable {
        var outgoing = [Int]()
        var incoming = [Int]()
    }

    func connections(at file: Int) -> Connections {
        if let partition = busyConnections[file] { return partition }
        var edges = Connections()
        for id in scene.incidentEdges(at: file) {
            guard let route = route(id) else { continue }
            if route.from == file { edges.outgoing.append(id) }
            else { edges.incoming.append(id) }
        }
        return edges
    }

    /// Overviews name real files just as Global does. Folder notes only
    /// need their extension in the tree where the folder is also present.
    func graphTitle(_ id: Int) -> String {
        if isFolder(id) { return items[id].title }
        let node = scene.nodes[id]
        let label = node.index.graphLabel
        return scene.qualifiers[node.id].map { "\(label) · \($0)" } ?? label
    }

    func routeTitle(_ id: Int) -> String {
        items[id].title + (isFolder(id) && id != root ? "/" : "")
    }
}

/// Use the same shortest walk and tie-break as Local, across only the files
/// visible in this scope and filter. A folded folder is never a shortcut.
struct GraphDepthLinks: Sendable {
    let anchor: Int
    let steps: [Int?]
    let levels: [Int]
    let rows: [[Int]]
    let unreachable: Int?
    private let traversal: IndexedGraph.Traversal

    init(map: GraphDepthMap, anchor: Int) {
        self.anchor = anchor
        let traversal = map.graph.traversal(from: map.scene.nodes[anchor].id)
        self.traversal = traversal
        let steps = map.scene.nodes.map { traversal.distances[$0.id] }
        let last = steps.compactMap { $0 }.max() ?? 0
        let levels = steps.map { $0 ?? last + 1 }
        unreachable = steps.contains(nil) ? last + 1 : nil
        var rows = [[Int]](repeating: [], count: (unreachable ?? last) + 1)
        for id in map.order where !map.isFolder(id) { rows[levels[id]].append(id) }
        // A popular file can have thousands of backlinks. Its own written
        // links should still be reachable on the first page.
        if last >= 1 {
            let outgoing = Set(map.connections(at: anchor).outgoing.compactMap { map.route($0)?.to })
            rows[1] = rows[1].filter(outgoing.contains) + rows[1].filter { !outgoing.contains($0) }
        }
        self.steps = steps
        self.levels = levels
        self.rows = rows
    }

    func predecessor(of id: Int, in map: GraphDepthMap) -> Int? {
        traversal.towardAnchor(from: map.scene.nodes[id].id).flatMap(map.scene.index)
    }

    func path(to end: Int, in map: GraphDepthMap) -> [Int] {
        guard steps.indices.contains(end) else { return [] }
        return traversal.route(from: map.scene.nodes[end].id).reversed().compactMap(map.scene.index)
    }
}

enum GraphDepthAxis: String, CaseIterable {
    case tree = "Tree depth"
    case links = "Link steps"
}
