import Foundation
import simd

/// A display-only volume. The worker constructs it once for the current
/// axis. No changes to the saved map, file order, links or folder membership.
final class GraphCloud: Sendable {
    typealias Point = SIMD3<Float>
    let points: [Point]
    let fit: CGRect
    let hubs: [Int]
    let clusters: [Int: [Int]]
    let sparse: [Int]
    let sparseLinks: [GraphScene.Route]

    private static func perspective(_ depth: Float) -> Float {
        1 / (1 - depth / GraphCloudLens.distanceAtFit)
    }

    init(map: GraphDepthMap, levels: [Int], population: [Int: Int]) {
        let bands = Self.bands(for: population)

        let scene = map.scene
        let owners = scene.hubs.neighborhoods
        hubs = scene.hubs.ranked.filter { owners[$0] == $0 }
        let files = scene.nodes.indices
        var groups = [Int: [Int]]()
        for id in owners.indices {
            if let hub = owners[id] { groups[hub, default: []].append(id) }
        }
        clusters = groups
        let offsets = files.map { Self.offset(scene.nodes[$0].id.value) }
        var positions = Array(repeating: Point.zero, count: map.items.count)
        for id in files {
            let plane = map.items[id].plane
            positions[id] = Point(Float(plane.x), Float(plane.y), tanh(offsets[id].z * 1.65) * 0.8)
        }
        let branches = owners.isEmpty ? [] : Self.placeNeighborhoods(
            scene, positions: &positions, hubs: hubs, offsets: offsets, levels: levels, groups: groups)
        let smallLevels = population.filter { $0.value <= 6 }
        (sparse, sparseLinks) = Self.spaceSmallLevels(smallLevels, levels: levels, map: map, positions: &positions)
        for id in files {
            if let band = bands[levels[id]] {
                // Fit each file into its level in the opening projection.
                // Otherwise a distant starting file can appear in the middle
                // of a much nearer cluster on a completely different level.
                let lens = Self.perspective(positions[id].z)
                let spread: Float = smallLevels[levels[id]] == nil ? 1 : 0.55
                let vertical = spread * tanh(positions[id].y * lens)
                positions[id].y = (band.center + vertical * band.radius) / lens
            }
        }
        // Calibrate the lens once. Refitting the whole volume after every
        // change of angle would push the camera back as we approach a file.
        var low = SIMD2<Float>(repeating: .infinity), high = -low
        for id in files {
            let p = positions[id]
            let xy = SIMD2(p.x, p.y) * Self.perspective(p.z)
            low = pointwiseMin(low, xy)
            high = pointwiseMax(high, xy)
        }
        let center = files.isEmpty ? .zero : (low + high) / 2
        var half = files.isEmpty ? SIMD2<Float>(repeating: 1) : .zero
        for id in files {
            let delta = center / Self.perspective(positions[id].z)
            positions[id].x -= delta.x
            positions[id].y -= delta.y
            // Apply one transform to the whole neighborhood. Inverting the
            // opening lens separately for every leaf shears it when seen
            // from the back. Only constrain a branch at a level boundary.
            if !branches.isEmpty, let band = bands[levels[id]], smallLevels[levels[id]] == nil {
                let offset = branches[id]
                if offset != .zero {
                    let start = positions[id]
                    let y = (start.y + offset.y) * Self.perspective(start.z + offset.z) + center.y
                    if abs(y - band.center) > band.radius {
                        let limit = band.center + (y < band.center ? -band.radius : band.radius) - center.y
                        let fraction = (limit / Self.perspective(start.z) - start.y)
                            / (offset.y + limit * offset.z / GraphCloudLens.distanceAtFit)
                        positions[id] += max(0, min(1, fraction)) * offset
                    } else {
                        positions[id] += offset
                    }
                }
            }
            let p = positions[id]
            half = pointwiseMax(half, abs(SIMD2(p.x, p.y) * Self.perspective(p.z)))
        }
        let width = CGFloat(half.x + 0.04) * map.radius, height = CGFloat(half.y + 0.04) * map.radius
        fit = CGRect(x: -width, y: -height, width: 2 * width, height: 2 * height)
        // A selected folder is a navigational marker at its files' centroid.
        for folder in (map.root..<map.items.count).reversed() {
            let item = map.items[folder]
            for child in item.children {
                positions[folder] += positions[child] * Float(map.items[child].files)
            }
            positions[folder] /= Float(max(1, item.files))
        }
        points = positions
    }

    private static func bands(for population: [Int: Int]) -> [Int: (center: Float, radius: Float)] {
        // Allocate height by the square root of the population. Reserve
        // enough space to distinguish the smallest levels at Fit without
        // letting a long sequence of them consume the pane.
        let weights = population.mapValues { sqrt(Double($0)) }
        let minimum = weights.values.reduce(0, +) / Double(max(20, 2 * weights.count))
        let heights = weights.mapValues { max(minimum, $0) }.sorted { $0.key < $1.key }
        let total = heights.reduce(0.0) { $0 + $1.value }
        var bands = [Int: (center: Float, radius: Float)]()
        var top = -1.0
        for (level, height) in heights {
            let radius = height / total
            bands[level] = (Float(top + radius), Float(radius))
            top += 2 * radius
        }
        return bands
    }

    /// Keep familiar landmarks in roughly the same places and distribute
    /// branches around them in three dimensions.
    private static func placeNeighborhoods(_ scene: GraphScene, positions: inout [Point], hubs: [Int],
                                           offsets: [Point], levels: [Int], groups: [Int: [Int]]) -> [Point] {
        let files = scene.nodes.indices
        let owners = scene.hubs.neighborhoods
        var radii = [Float](repeating: 0, count: files.count)
        for hub in scene.hubs.landmarks {
            radii[hub] = min(0.35, 0.69 * sqrt(Float(groups[hub]?.count ?? 0) / Float(files.count)))
            let p = positions[hub]
            let scale = 0.92 / sqrt(0.18 + p.x * p.x + p.y * p.y)
            positions[hub] = Point(p.x * scale, p.y * scale, tanh(offsets[hub].z * 1.65) * 0.72)
        }
        // Space the neighborhoods as seen from the opening angle.
        // Invert the lens once so orbiting moves the files as one volume.
        let regions = hubs.map { id in
            let p = positions[id]
            let radius = radii[id] * Self.perspective(p.z) * 1.25
            return GraphRegion(id: id, center: SIMD2(Double(p.x), Double(p.y)), radius: Double(radius))
        }
        for region in GraphRegion.spaced(regions) {
            let lens = Self.perspective(positions[region.id].z)
            positions[region.id].x = 1.32 * Float(region.center.x) / lens
            positions[region.id].y = Float(region.center.y) / lens
        }
        var branches = Array(repeating: Point.zero, count: files.count)
        for id in files {
            guard let hub = owners[id], id != hub else { continue }
            // Follow the best connected neighbor within the same
            // neighborhood. A bridge never drags two hubs together.
            var parent = id
            for other in scene.neighbors[id] where owners[other] == hub {
                if scene.neighbors[other].count > scene.neighbors[parent].count { parent = other }
            }
            var branch = offsets[id]
            if parent != hub && parent != id {
                branch = 0.89 * offsets[parent] + 0.25 * branch
            }
            // Give all three dimensions the same distribution in world
            // space. Keep a file on another level in its own band.
            let offset = radii[hub] * branch
            positions[id] = positions[hub]
            if levels[id] == levels[hub] { branches[id] = offset }
            else { positions[id] += offset }
        }
        return branches
    }

    /// Keep a handful of files on a thin level clickable, preserving
    /// left-to-right order. Bound the overlays independently of vault size.
    private static func spaceSmallLevels(_ smallLevels: [Int: Int], levels: [Int], map: GraphDepthMap,
                                         positions: inout [Point]) -> ([Int], [GraphScene.Route]) {
        let scene = map.scene
        guard scene.usesOverviewLayout, !smallLevels.isEmpty, smallLevels.values.reduce(0, +) <= 16
        else { return ([], []) }
        let files = scene.nodes.indices
        func x(_ id: Int) -> Float { positions[id].x * Self.perspective(positions[id].z) }
        let ids = files.filter { smallLevels[levels[$0]] != nil }.sorted { x($0) < x($1) }
        var links = Set<Int>()
        for (i, id) in ids.enumerated() {
            let fraction = (Float(i) + 0.5) / Float(ids.count) - 0.5
            positions[id].x = 0.60 * positions[id].x + 0.8 * fraction / Self.perspective(positions[id].z)
            let edges = scene.incidentEdges(at: id)
            if edges.count <= 6 { links.formUnion(edges) }
        }
        return (ids, links.sorted().compactMap(map.route))
    }

    /// Stable directions across launches and index reordering. Three sums
    /// of uniform samples give a softer edge than a ring or a hard sphere.
    private static func offset(_ path: String) -> Point {
        var seed = path.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        func sample() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(seed >> 40) / 16777216 - 0.5
        }
        func component() -> Float { sample() + sample() + sample() }
        return Point(component(), component(), component())
    }

    /// A note inside a tight branch needs a closer view than the index
    /// above it. Use the actual spacing of its immediate neighbors, with
    /// a bounded step even for coincident files or one very long bridge.
    func detailZoom(_ id: Int, scene: GraphScene) -> CGFloat? {
        let neighbors = scene.neighbors[id]
        guard scene.nodes.count > 120, (1...24).contains(neighbors.count) else { return nil }
        let lengths = neighbors.map { simd_distance(points[id], points[$0]) }.sorted()
        let span = max(0.01, lengths[(lengths.count - 1) / 2])
        return CGFloat(0.65 / span)
    }

    func target(for camera: GraphDepthCamera) -> Point {
        if let position = camera.lookAt { return position }
        if let id = camera.focus, points.indices.contains(id) { return points[id] }
        return .zero
    }
}
