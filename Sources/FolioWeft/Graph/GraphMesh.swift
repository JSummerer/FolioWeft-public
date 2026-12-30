import FolioWeftCore
import Foundation

/// A scene's connections and colors outlive its camera. An overview frame
/// sends one point per file plus the few lines that need to be on top.
struct GraphDrawing {
    // Match Sample in the Metal shader. Density dims a dot independently
    // of growth, which also fades in its incident links.
    struct Sample {
        let x, y: Float
        let radius: Float
        let presence: Float
        let opacity: Float
    }

    // One immutable projection per GraphFrame. Hover emphasis can change
    // without replacing either the points or their GPU upload.
    final class Projection: Sendable {
        let points: [Sample]
        let order: [UInt32] // Visible Cloud slots, farthest first. 2D draws in file order.
        init(_ points: [Sample], order: [UInt32]) {
            self.points = points
            self.order = order
        }
    }

    final class Emphasis {
        let boost: [Float]          // Extra radius per neighbor.
        let lifted: [UInt32]        // One bit per line drawn above the other lines.

        init(boost: [Float], lifted: [UInt32]) {
            self.boost = boost
            self.lifted = lifted
        }
    }

    struct Map {
        let mesh: GraphMesh
        let perspective: Bool
        let projection: Projection
        let emphasis: Emphasis
        let weights: SIMD4<Float>   // Width, opacity, spacing, density.
        let rings: [GraphInk]       // Drawn above the markers.
    }

    var map: Map?
    let inks: [GraphInk]             // Full drawing on Canvas, emphasis on a retained map.
}

@MainActor
final class GraphMeshCache {
    private var mesh: GraphMesh?
    private var isolated: (subset: GraphCloudSubset, mesh: GraphMesh)?
    private var fan: (mesh: GraphMesh, file: Int, room: Float, routes: [GraphScene.Route], emphasis: GraphDrawing.Emphasis)?

    func matching(_ scene: GraphScene, palette: [SIMD4<Float>], groups: [Int?]) -> GraphMesh? {
        guard let mesh, mesh.sceneID == scene.id, mesh.palette == palette, mesh.groups == groups else { return nil }
        return mesh
    }

    func install(_ mesh: GraphMesh) {
        self.mesh = mesh
        isolated = nil
        fan = nil
    }

    func restricted(_ full: GraphMesh, to subset: GraphCloudSubset) -> GraphMesh {
        if let isolated, isolated.subset === subset { return isolated.mesh }
        let result = GraphMesh(full, restrictedTo: subset)
        isolated = (subset, result)
        fan = nil
        return result
    }

    /// Camera movement changes the endpoints and clipping of the highlighted
    /// lines, but not their membership. Retain one fan, in this mesh's slots.
    func cloudFan(_ file: Int, in mesh: GraphMesh, scene: GraphScene, subset: GraphCloudSubset?,
                  room: Float) -> (routes: [GraphScene.Route], emphasis: GraphDrawing.Emphasis) {
        if let fan, fan.mesh === mesh, fan.file == file, fan.room == room {
            return (fan.routes, fan.emphasis)
        }
        var boost = [Float](repeating: 0, count: mesh.items.count - mesh.lineCount)
        for id in scene.neighbors[file] {
            let slot = subset.map { Int($0.slots[id]) } ?? id
            if slot < boost.count { boost[slot] = room }
        }
        var lifted = [UInt32]()
        var routes = [GraphScene.Route]()
        for id in scene.incidentEdges(at: file) {
            let slot = Int(mesh.lineSlots[id])
            guard slot >= 0 else { continue }
            if lifted.isEmpty { lifted = .init(repeating: 0, count: (mesh.lineCount + 31) / 32) }
            lifted[slot >> 5] |= 1 << (slot & 31)
            routes.append(scene.routes[id])
        }
        let emphasis = GraphDrawing.Emphasis(boost: boost, lifted: lifted)
        fan = (mesh, file, room, routes, emphasis)
        return (routes, emphasis)
    }
}

/// Immutable after construction. One contiguous buffer of lines, then markers.
/// Item's layout is shared with the Metal vertex function.
final class GraphMesh {
    struct Item {
        var nodes: SIMD2<UInt32>
        let fan: Float
        let degree: Float
        let rgba: SIMD4<Float>
        let style: SIMD4<Float> // Line (0), bridge (-1), judgment (-2), hub spoke (-3), circle (1) or diamond (2), width, dash, gap.

        init(_ route: GraphScene.Route, color: SIMD4<Float>, dash: Float, gap: Float, spoke: Bool = false) {
            nodes = SIMD2(UInt32(route.from), UInt32(route.to))
            fan = route.kind == .ordinary && route.fanCount > 96 ? Float(route.fanCount) : 0
            degree = route.kind == .ordinary && !route.joinsHubs && route.smallerDegree > 5 ? route.smallerDegree : 0
            rgba = color
            let relation = route.kind == .supports || route.kind == .contradicts
            style = SIMD4(relation ? -2 : route.joinsHubs ? -1 : spoke ? -3 : 0, route.joinsHubs ? 0.96 : 0.62, dash, gap)
        }

        init(_ index: Int, kind: GraphNodeKind, color: SIMD4<Float>) {
            nodes = SIMD2(repeating: UInt32(index))
            fan = 0
            degree = 0
            rgba = color
            style = SIMD4(kind == .source ? 2 : 1, 0, 0, 0)
        }
    }

    let sceneID: UUID
    let palette: [SIMD4<Float>]
    let groups: [Int?]
    let tints: [SIMD4<Float>]
    let items: [Item]
    let lineCount: Int
    let lineSlots: [Int32]

    /// Remap each retained line once. Hidden endpoints never enter the
    /// draw call, even when the visible markers have nonconsecutive IDs.
    init(_ full: GraphMesh, restrictedTo subset: GraphCloudSubset) {
        sceneID = full.sceneID
        palette = full.palette
        groups = full.groups
        tints = full.tints
        var items = [Item]()
        items.reserveCapacity(subset.routes.count + subset.files.count)
        var slots = [Int32](repeating: -1, count: full.lineSlots.count)
        for route in subset.routes {
            let original = full.lineSlots[route.id]
            guard original >= 0 else { continue }
            var item = full.items[Int(original)]
            item.nodes = SIMD2(subset.slots[route.from], subset.slots[route.to])
            slots[route.id] = Int32(items.count)
            items.append(item)
        }
        lineSlots = slots
        lineCount = items.count
        for id in subset.files {
            var item = full.items[full.lineCount + id]
            item.nodes = SIMD2(repeating: subset.slots[id])
            items.append(item)
        }
        self.items = items
    }

    init(scene: GraphScene, palette: [SIMD4<Float>], groups: [Int?], tints: [SIMD4<Float>],
         line: (GraphScene.Route) -> Item) {
        sceneID = scene.id
        self.palette = palette
        self.groups = groups
        self.tints = tints
        var items: [Item] = []
        items.reserveCapacity(scene.routes.count + scene.markers.count)
        var slots = [Int32](repeating: -1, count: scene.edges.count)
        for route in scene.routes where route.isRepresentative {
            slots[route.id] = Int32(items.count)
            items.append(line(route))
        }
        lineSlots = slots
        lineCount = items.count
        for index in scene.markers.indices {
            items.append(Item(index, kind: scene.markers[index].kind, color: tints[index]))
        }
        self.items = items
    }
}
