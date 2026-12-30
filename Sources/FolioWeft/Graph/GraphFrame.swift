import FolioWeftCore
import SwiftUI

/// An immutable snapshot in screen coordinates, shared by drawing, hit
/// testing and accessibility. Identity avoids comparing whole point arrays.
final class GraphFrame: Sendable {
    let scene: GraphScene
    let centers: GraphFileValues<CGPoint>
    let viewport: GraphViewport
    let points: GraphFileValues<CGPoint>
    let visible: [Int]
    let visibleRings: [Int]
    let detail: Bool
    /// Blend center-to-center strokes into directed curves as room opens up.
    let detailAmount: CGFloat
    let links: [GraphScene.Link]
    let citations: [GraphScene.Link]
    let appearance: GraphAppearance
    let density: GraphDensity?
    let subset: GraphCloudSubset?
    private let depth: GraphFileValues<Float>
    private let minimumCloudRadius: CGFloat
    var perspective: Bool { !depth.isEmpty }
    private let focus: Int?
    private let focusStrength: Float
    private let lighting: [Float]
    let trace: Set<Int>
    let trail: GraphTrail?
    let scan: GraphScan?
    private let growth: GraphGrowth
    var growing: Bool { !growth.start.isEmpty }
    let retainHoverDrawing: Bool
    @MainActor var background: Background?
    @MainActor private(set) lazy var markerOrder = GraphCloudLens.backToFront(visible, depths: depth)
    @MainActor private(set) lazy var projection = GraphDrawing.Projection(
        makeSamples(), order: perspective ? markerOrder.map { subset?.slots[$0] ?? UInt32($0) } : [])
    @MainActor var markerPoints: [GraphDrawing.Sample] { projection.points }

    private func makeSamples() -> [GraphDrawing.Sample] {
        // Walk contiguous storage in file order. Draw order is independent.
        let coordinates = points.values, heights = depth.values
        func sample(_ slot: Int, id: Int) -> GraphDrawing.Sample {
            let point = coordinates[slot], z = heights.isEmpty ? nil : heights[slot]
            return .init(x: Float(point.x), y: Float(point.y), radius: Float(radius(id, z: z)),
                         presence: light(id, z: z), opacity: markerOpacity(id, at: point, z: z))
        }
        if let subset {
            return coordinates.indices.map { sample($0, id: subset.files[$0]) }
        }
        guard perspective, visible.count < coordinates.count else {
            return coordinates.indices.map { sample($0, id: $0) }
        }
        // Keep endpoints and light for lines that cross the window even
        // when neither marker is visible. Skip their size and density work.
        var shown = visible.makeIterator()
        var next = shown.next()
        return coordinates.indices.map { id in
            if id == next {
                next = shown.next()
                return sample(id, id: id)
            }
            let point = coordinates[id]
            return .init(x: Float(point.x), y: Float(point.y), radius: 0,
                         presence: light(id, z: heights[id]), opacity: 0)
        }
    }

    init(scene: GraphScene, centers: [CGPoint], viewport: GraphViewport, appearance: GraphAppearance,
         active: VaultPath?, route: [VaultPath] = [], growth: GraphGrowth = .init(), trail: GraphTrail? = nil,
         scan: GraphScan? = nil, depth: [Float] = [], focus: Int? = nil, focusStrength: Float = 1,
         subset: GraphCloudSubset? = nil, retainHoverDrawing: Bool = true) {
        self.subset = subset
        self.retainHoverDrawing = retainHoverDrawing
        self.depth = GraphFileValues(depth, subset: subset, hidden: GraphCloudLens.near)
        minimumCloudRadius = depth.isEmpty ? 0 : min(2, 0.55 * sqrt(viewport.zoom)) * appearance.nodeSize
        self.focus = focus
        self.focusStrength = focusStrength
        if let focus, subset == nil {
            var lighting = [Float](repeating: 1 - 0.82 * focusStrength, count: centers.count)
            for neighbor in scene.neighbors[focus] { lighting[neighbor] = 1 - 0.2 * focusStrength }
            lighting[focus] = 1
            self.lighting = lighting
        } else {
            lighting = []
        }
        self.growth = growth
        self.scene = scene
        self.centers = GraphFileValues(centers, subset: subset, hidden: .zero)
        self.viewport = viewport
        self.appearance = appearance
        self.scan = scan
        let current = trail?.sceneID == scene.id ? trail : nil
        self.trail = current
        trace = current.map { Set($0.visited.keys) } ?? Set(route.compactMap(scene.index))
        let small = scene.isSmall
        let window = CGRect(origin: .zero, size: viewport.size)
        let spacing = viewport.scale * GraphScene.overviewSpacing
        let roomForLabels = spacing >= 40
        let glyphMargin = depth.isEmpty ? 28 : max(28, 15 * appearance.nodeSize + 2)
        let margin: CGFloat = roomForLabels ? 110 : glyphMargin
        let padded = window.insetBy(dx: -margin, dy: -margin)
        let right = viewport.size.width + margin, bottom = viewport.size.height + margin
        // Keep endpoints for links crossing the pane, but collect the
        // drawable slots as we project them instead of scanning twice.
        var points = [CGPoint](), slots = [Int]()
        points.reserveCapacity(centers.count)
        slots.reserveCapacity(centers.count)
        for id in centers.indices {
            let p = viewport.point(centers[id])
            points.append(p)
            guard depth.isEmpty || depth[id] < GraphCloudLens.near else { continue }
            if small || (p.x >= -margin && p.x < right && p.y >= -margin && p.y < bottom) {
                slots.append(id)
            }
        }
        self.points = GraphFileValues(points, subset: subset, hidden: .zero)
        let visible = subset.map { group in slots.map { group.files[$0] } } ?? slots
        self.visible = visible
        density = !roomForLabels || !depth.isEmpty
            ? GraphDensity(points: points, visible: slots, viewport: viewport) : nil
        // A comparison can mark just three of 50,000 files. Test the
        // smaller set once per projection and reuse it through pointer fades.
        if let scan {
            visibleRings = scan.indices.count < visible.count
                ? scan.indices.filter { small || padded.contains(points[$0]) }
                : visible.filter { scan.indices.contains($0) }
        } else {
            visibleRings = []
        }

        // Never create a button or a path per edge for a dense viewport. At high zoom,
        // cull before building Beziers, including lines crossing from outside the pane.
        var candidates = [GraphScene.Route]()
        // Cloud keeps a static link mesh at every distance. Its focused
        // arrows and citations are projected by GraphDepthLink.
        var detail = depth.isEmpty && (small || (roomForLabels && visible.count <= 160))
        if detail {
            for route in scene.routes {
                if !small {
                    // Bound parallel curves and loops conservatively. Most links are straight.
                    let bend = abs(route.bend) + (route.from == route.to ? 32 : 0)
                    let reach = bend * viewport.horizontalScale
                    let area = reach == 0 ? padded : padded.insetBy(dx: -reach, dy: -reach)
                    guard Self.intersects(area, points[route.from], points[route.to]) else { continue }
                }
                if candidates.count == 640 {
                    detail = false
                    candidates.removeAll()
                    break
                }
                candidates.append(route)
            }
        }
        self.detail = detail
        let amount: CGFloat
        if detail && scene.usesOverviewLayout && scene.anchorIndex == nil && scene.routes.count == scene.edges.count {
            let t = min(1, (spacing - 40) / 22, CGFloat(161 - visible.count) / 48, CGFloat(641 - candidates.count) / 160)
            amount = t * t * (3 - 2 * t)
        } else {
            amount = detail ? 1 : 0
        }
        detailAmount = amount
        let projected = candidates.map { route in
            let link = scene.link(route, at: centers).projected(in: viewport, scene: scene,
                                                              nodeSize: appearance.nodeSize, centers: centers)
            return amount == 1 ? link : link.emerging(amount, from: points[route.from], to: points[route.to])
        }
        links = projected
        if !depth.isEmpty {
            citations = []
        } else if detail {
            citations = projected.filter { $0.index.kind == .citation }
        } else {
            var sparse: [GraphScene.Link] = []
            var related: [GraphScene.Link] = []
            let selected = active.flatMap(scene.index)
            for index in scene.citationRoutes {
                let route = scene.routes[index]
                let relevant = route.from == selected || route.to == selected
                if sparse.count > 12 && (!relevant || related.count == 12) { continue }
                let a = points[route.from], b = points[route.to]
                guard Self.intersects(padded, a, b) else { continue }
                // Overview strokes are straight. Keep a page's badge on that same stroke.
                let link = GraphScene.Link(id: route.id, index: scene.edges[route.id],
                                           start: a, firstControl: a, secondControl: b, end: b)
                if sparse.count <= 12 { sparse.append(link) }
                if relevant && related.count < 12 { related.append(link) }
            }
            citations = sparse.count > 12 ? related : sparse
        }
    }

    // Two distinct vertices on a shortest path can only share an edge if
    // consecutive. Keep every parallel page and the recorded directions.
    func traces(_ link: GraphScene.Link) -> Bool {
        if let trail { return trail.edges.contains(link.id) }
        guard !trace.isEmpty, let a = scene.index(of: link.index.from), let b = scene.index(of: link.index.to)
        else { return false }
        return traces(a, b)
    }

    func traces(_ a: Int, _ b: Int) -> Bool {
        !trace.isEmpty && a != b && trace.contains(a) && trace.contains(b)
    }

    /// The geometry labels should leave clear, including the exact curve
    /// followed when two citations to the same file are both visible.
    var walkedPath: Path {
        var path = Path()
        if let pair = scan?.overlap, pair.shared.count <= 8 {
            for other in pair.shared {
                path.move(to: points[pair.first])
                path.addLine(to: points[other])
                path.addLine(to: points[pair.second])
            }
        }
        guard let trail, trail.steps.count > 1 else { return path }
        if detail {
            for link in links where trail.edges.contains(link.id) { path.addPath(link.path) }
        } else {
            for (a, b) in zip(trail.steps, trail.steps.dropFirst()) {
                path.move(to: points[a.node])
                path.addLine(to: points[b.node])
            }
        }
        return path
    }

    /// Only outgoing choices from the end of the walk can take a line click.
    /// Several rows to one destination are disambiguated in the chooser.
    /// At a crossing between different destinations leave the click undecided.
    func connection(at point: CGPoint) -> GraphHit? {
        guard let trail, let tip = trail.tip else { return nil }
        let center = points[tip]
        var target: Int?
        var edge: Int?
        if detail {
            let stroke = StrokeStyle(lineWidth: 9, lineCap: .round)
            for link in links where isThere(link) && link.bounds.insetBy(dx: -5, dy: -5).contains(point) {
                let path = scene.nodes[tip].id
                guard link.index.from == path || link.index.to == path,
                      let other = scene.index(of: link.index.from == path ? link.index.to : link.index.from),
                      let choices = trail.branches[other], choices.contains(link.id),
                      link.path.strokedPath(stroke).contains(point) else { continue }
                if let target, target != other { return nil }
                edge = target == nil ? link.id : nil
                target = other
            }
        } else {
            for other in scene.neighbors[tip] where trail.branches[other] != nil && isThere(other) {
                let dx = points[other].x - center.x, dy = points[other].y - center.y
                let length = dx * dx + dy * dy
                guard length > 0 else { continue }
                let x = point.x - center.x, y = point.y - center.y
                let fraction = (x * dx + y * dy) / length
                guard (0...1).contains(fraction), hypot(x - dx * fraction, y - dy * fraction) <= 4 else { continue }
                if target != nil { return nil }
                target = other
            }
        }
        return target.map { .connection($0, edge) }
    }

    static func crosses(_ rect: CGRect, _ a: CGPoint, _ b: CGPoint) -> Bool {
        max(a.x, b.x) >= rect.minX && min(a.x, b.x) <= rect.maxX
            && max(a.y, b.y) >= rect.minY && min(a.y, b.y) <= rect.maxY
    }

    /// In addition to the rectangle's axes, test the normal of the segment.
    /// A long diagonal's bounding box can cover a whole pane that the line misses.
    private static func intersects(_ rect: CGRect, _ a: CGPoint, _ b: CGPoint) -> Bool {
        guard crosses(rect, a, b) else { return false }
        let dx = b.x - a.x, dy = b.y - a.y
        let distance = abs(dx * (a.y - rect.midY) - dy * (a.x - rect.midX))
        return distance * 2 <= abs(dx) * rect.height + abs(dy) * rect.width
    }

    func radius(_ index: Int) -> CGFloat {
        radius(index, z: depth.isEmpty ? nil : depth[index])
    }

    private func radius(_ index: Int, z: Float?) -> CGFloat {
        let base = scene.scaledDiameter(scene.markers[index].diameter, in: viewport, nodeSize: appearance.nodeSize) / 2
        guard density != nil || z != nil else { return base * growth.size(index) }
        let degree = CGFloat(scene.markers[index].degree)
        let floor = min(3.4, max(0.55, degree * 0.045)) * appearance.nodeSize
        let size = max(base, floor) * growth.size(index)
        guard let z else { return size }
        let relief = CGFloat(GraphCloudLens.relief(z))
        let projected = max(0.45, min(15 * appearance.nodeSize, max(size, minimumCloudRadius) * relief))
        guard index == focus else { return projected }
        let emphasized = min(8.5, 3.2 * sqrt(viewport.zoom)) * appearance.nodeSize
        return projected + max(0, emphasized - projected) * CGFloat(focusStrength)
    }

    func markerOpacity(_ index: Int) -> Float {
        markerOpacity(index, at: points[index], z: perspective ? depth[index] : nil)
    }

    private func markerOpacity(_ index: Int, at point: CGPoint, z: Float?) -> Float {
        guard let density, scene.markers[index].kind == .note else { return 1 }
        let floor = z.map(GraphCloudLens.foreground) ?? 0
        if floor == 1 { return 1 }
        return max(floor, density.opacity(at: point, degree: scene.markers[index].degree))
    }

    /// A zoomed neighborhood retains faint context. Dimming a file
    /// should never disable its hit target or imply that it is absent.
    func light(_ index: Int) -> Float {
        light(index, z: depth.isEmpty ? nil : depth[index])
    }

    private func light(_ index: Int, z: Float?) -> Float {
        let context = lighting.isEmpty ? 1 : lighting[index]
        if let z {
            let exposure = GraphCloudLens.exposure(z, fadeNearby: appearance.cloud.fadeNearby)
            return max(context, GraphCloudLens.foreground(z)) * exposure
        }
        return growing ? context * Float(presence(index)) : context
    }

    /// A file that just joined fades in together with its links and labels.
    func presence(_ index: Int) -> CGFloat { growth.opacity(index) }

    func presence(_ link: GraphScene.Link) -> CGFloat {
        guard !growth.start.isEmpty,
              let from = scene.index(of: link.index.from), let to = scene.index(of: link.index.to) else { return 1 }
        return min(presence(from), presence(to))
    }

    /// A file that has only begun to appear can't take a click from one that is there.
    func isThere(_ index: Int) -> Bool { presence(index) >= 0.5 }
    func isThere(_ link: GraphScene.Link) -> Bool { presence(link) >= 0.5 }

    /// During a walk, pointing to another hub singles out just the link
    /// from this step. That hub's other neighbors are not choices yet.
    func highlightedNeighborCount(at index: Int) -> Int {
        if let trail, let tip = trail.tip {
            return tip == index ? trail.branches.count : 1
        }
        return scene.neighbors[index].count
    }

    /// Hundreds of bright spokes can bury the lines running across them.
    /// Share the extra light across a busy hub. A leaf still brings its
    /// own connection all the way up, as does a specifically chosen edge.
    func emphasis(at index: Int?) -> CGFloat {
        guard scene.canScan, let index else { return 1 }
        let count = highlightedNeighborCount(at: index)
        if focus == index && count > 12 { return max(0.07, sqrt(8 / CGFloat(count))) }
        return count <= 32 ? 1 : max(0.18, sqrt(32 / CGFloat(count)))
    }

    var branchEmphasis: CGFloat {
        guard let tip = trail?.tip else { return 0 }
        return 0.41 * emphasis(at: tip)
    }

    func nearestNode(to point: CGPoint) -> Int? {
        guard let marker = scene.largestMarker else { return nil }
        // Most pointer events miss. Test squared distance against the largest
        // possible hit target before reading each node's size.
        let hitMinimum: CGFloat = 5 + 6 * detailAmount
        let largest = growth.start.isEmpty ? max(radius(marker), density == nil ? 0 : 4.36 * appearance.nodeSize)
            : visible.lazy.map(radius).max() ?? 0
        let limit = max(hitMinimum, largest + 1)
        var best = (limit * limit).nextUp
        var target: Int?
        for index in visible {
            let center = points[index]
            let dx = center.x - point.x, dy = center.y - point.y
            let distance = dx * dx + dy * dy
            guard distance < best, isThere(index) else { continue }
            let hit = max(hitMinimum, radius(index) + 1)
            if distance <= hit * hit {
                best = distance
                target = index
            }
        }
        return target
    }

    /// Keep a quiet overview, with an earlier threshold for widely spaced hubs.
    func labelOpacity(_ index: Int) -> Double {
        guard !scene.isSmall else { return 1 }
        let spacing = viewport.scale * GraphScene.overviewSpacing / appearance.labelThreshold
        let prominence = min(1, max(0, (scene.nodes[index].diameter - 18) / 28))
        return min(1, max(0, (spacing - 68 + 30 * prominence) / 20))
    }
}
