import CoreGraphics
import simd

/// Place each connected component using its topology, then pack the components around the largest.
struct OrganicGraphLayout {
    typealias Point = SIMD2<Double>

    let centers: [CGPoint]
    let degrees: [Int]
    let neighbors: [[Int]]
    let roots: [Int]
    let largestNetwork: [Int]

    init(nodeCount: Int, springs: [(Int, Int)], anchor: Int?, spacing: CGFloat) {
        var neighbors = Array(repeating: [Int](), count: nodeCount)
        for (first, second) in springs {
            neighbors[first].append(second)
            neighbors[second].append(first)
        }
        let degrees = neighbors.map(\.count)
        self.neighbors = neighbors
        self.degrees = degrees

        var position = Array(repeating: Point.zero, count: nodeCount)
        var components: [Component] = []
        // A high-degree root puts broad neighborhoods in separate sectors. A local anchor takes precedence.
        let roots = neighbors.indices.sorted {
            if $0 == anchor { return $1 != anchor }
            if $1 == anchor { return false }
            return degrees[$0] == degrees[$1] ? $0 < $1 : degrees[$0] > degrees[$1]
        }
        self.roots = roots
        var assigned = Array(repeating: false, count: nodeCount)
        var localIndex = Array(repeating: 0, count: nodeCount)
        let activeNodes = degrees.reduce(into: 0) { count, degree in
            if degree > 0 { count += 1 }
        }
        // A lone dot needs no clearance for spokes. In mostly unlinked
        // vaults give more of Fit to the files with links.
        let isolatedRadius = activeNodes > 256 && activeNodes < nodeCount / 2 ? 0.32 : 0.50
        // Spring accumulation is cheaper than traversing the repulsion tree.
        // Larger scenes can still afford a few coarse rounds before first draw.
        let work = max(1, activeNodes + springs.count / 5)
        let detailedRounds = min(58, 150_000 / work)
        let coarseRounds = min(7, 620_000 / work)
        let rounds = max(detailedRounds, coarseRounds)

        for root in roots where !assigned[root] {
            var members = [root]
            var parents = [-1]
            var depths = [0]
            assigned[root] = true
            localIndex[root] = 0
            var cursor = 0
            while cursor < members.count {
                for neighbor in neighbors[members[cursor]] where !assigned[neighbor] {
                    assigned[neighbor] = true
                    localIndex[neighbor] = members.count
                    members.append(neighbor)
                    parents.append(cursor)
                    depths.append(depths[cursor] + 1)
                }
                cursor += 1
            }
            if members.count == 1 {
                components.append(Component(members: members, radius: isolatedRadius))
                continue
            }

            let componentDegrees = members.map { degrees[$0] }
            let meanDegree = Double(componentDegrees.reduce(0, +)) / Double(members.count)
            // Dense neighborhoods have fewer hops to spread across. Start closer so
            // their many springs can settle inside the same bounded number of rounds.
            let seedScale = min(1, max(0.60, sqrt(7 / meanDegree)))
            let longPath = (depths.last ?? 0) > 24 && componentDegrees.allSatisfy { $0 <= 2 }
            var points = Self.radialSeed(parents: parents, depths: depths, scale: seedScale, coiled: longPath)
            if rounds == coarseRounds {
                Self.seedHubs(&points, parents: parents, degrees: componentDegrees)
            }
            if rounds >= 4 {
                var links: [(Int, Int)] = []
                for (first, member) in members.enumerated() {
                    for neighbor in neighbors[member] where localIndex[neighbor] > first {
                        links.append((first, localIndex[neighbor]))
                    }
                }
                Self.relax(&points, springs: links, rounds: rounds, fixedRoot: root == anchor)
            }
            if rounds == coarseRounds { Self.reduceCrowding(&points) }

            let center = root == anchor ? points[0] : points.reduce(.zero, +) / Double(points.count)
            var radius = 0.0
            for (index, point) in zip(members, points) {
                let relative = point - center
                position[index] = relative
                radius = max(radius, simd_length(relative))
            }
            components.append(Component(members: members, radius: radius + 0.42))
        }

        // The largest radius isn't necessarily the biggest connected set.
        // Reuse the walk we already did to give the camera an exact target.
        largestNetwork = components.max { $0.members.count < $1.members.count }?.members ?? []
        Self.pack(components, positions: &position)
        let origin = anchor.map { position[$0] } ?? .zero
        centers = position.map { point in
            CGPoint(x: (point.x - origin.x) * spacing, y: (point.y - origin.y) * spacing)
        }
    }

    private struct Component {
        let members: [Int]
        let radius: Double

        func place(at distance: Double, angle: Double, in positions: inout [Point]) {
            let direction = Point(cos(angle), sin(angle))
            let perpendicular = Point(-direction.y, direction.x)
            for index in members {
                let p = positions[index]
                positions[index] = direction * (distance + p.x) + perpendicular * p.y
            }
        }
    }

    static let goldenAngle = Double.pi * (3 - sqrt(5))

    /// Allocate each branch a share of the circle proportional to its subtree, and each
    /// hop a share of the disk area proportional to its number of nodes. Spread peers
    /// between the inner and outer edges of their annulus to seed large stars across 2D.
    private static func radialSeed(parents: [Int], depths: [Int], scale: Double, coiled: Bool) -> [Point] {
        var layerSizes = Array(repeating: 0, count: (depths.last ?? 0) + 1)
        var descendants = Array(repeating: 1, count: parents.count)
        for index in parents.indices.dropFirst().reversed() {
            descendants[parents[index]] += descendants[index]
            layerSizes[depths[index]] += 1
        }
        var radii = [0.48]
        for count in layerSizes.dropFirst() {
            let previous = radii[radii.count - 1]
            let radius = sqrt(previous * previous + Double(count) * 0.72)
            let minimumAdvance = coiled ? min(0.22, 0.4 / previous) : 0.22
            radii.append(max(previous + minimumAdvance, radius))
        }

        var starts = Array(repeating: -Double.pi / 2, count: parents.count)
        var widths = Array(repeating: 0.0, count: parents.count)
        widths[0] = 2 * .pi / Double(descendants[0] - 1)
        var points = Array(repeating: Point.zero, count: parents.count)
        for index in parents.indices.dropFirst() {
            let parent = parents[index]
            let span = widths[parent] * Double(descendants[index])
            let sectorCenter = starts[parent] + span / 2
            starts[index] = starts[parent]
            starts[parent] += span
            widths[index] = span / Double(max(1, descendants[index] - 1))

            let inner = radii[depths[index] - 1]
            let outer = radii[depths[index]]
            let fraction = (0.5 + Double(index) * 0.6180339887498949).truncatingRemainder(dividingBy: 1)
            let radius = sqrt(inner * inner + (outer * outer - inner * inner) * (0.12 + 0.76 * fraction))
            // Bend long paths without stretching every hop along a single ray.
            let angle = sectorCenter + (coiled ? 1.35 * radius : 0)
            points[index] = Point(cos(angle), sin(angle)) * (radius * scale)
        }
        return points
    }

    /// One-hop satellites start around their hub instead of on a distant
    /// annulus. Large scenes get this grouping even without relaxation.
    private static func seedHubs(_ points: inout [Point], parents: [Int], degrees: [Int]) {
        // A one-hop neighbor can itself have many children. Reserve
        // space for that next ring before placing the first one.
        var children = Array(repeating: 0, count: parents.count)
        for parent in parents.dropFirst() { children[parent] += 1 }
        var owner = Array(points.indices)
        var regions = [GraphRegion]()
        var start = 1
        while start < parents.count {
            let parent = parents[start]
            var end = start + 1
            while end < parents.count, parents[end] == parent { end += 1 }
            defer { start = end }
            guard end - start >= 6 else { continue }
            // Use the same degree ratio as GraphHubs. A neighboring index
            // of comparable size needs room for its own branches.
            let members = (start..<end).filter { degrees[$0] * 3 < degrees[parent] }
            guard members.count >= 6 else { continue }
            let count = Double(members.count)
            // Keep a branch where its own parent placed it. Moving it
            // halfway back to its original sector flattened broad trees
            // into thin fans separated from the hubs they belonged to.
            if parent != 0 && owner[parent] == parent {
                let centroid = members.reduce(Point.zero) { $0 + points[$1] } / count
                points[parent] = (centroid + points[parent]) / 2
            }
            let center = points[parent]
            let leaves = members.reduce(0) { $0 + children[$1] }
            let extent = max(0.35 * sqrt(count + 2 * Double(leaves)), 0.91 * cbrt(count))
            if owner[parent] == parent {
                regions.append(GraphRegion(id: parent, center: center, radius: extent))
            }
            for (i, member) in members.enumerated() {
                let angle = Double(member) * goldenAngle + 0.12 * sin(2.07 * Double(i))
                // Use a soft outer edge on a second ring so that a broad
                // branch does not look like a solid stamp at Fit.
                let u = (Double(i) + 0.5) / count
                let radius = extent * sqrt(leaves > members.count ? -0.46 * log(1 - 0.98 * u) : u)
                points[member] = center + Point(cos(angle), sin(angle)) * radius
                owner[member] = owner[parent]
            }
        }
        guard regions.count > 1 else { return }
        var shifts = [Int: Point]()
        for region in GraphRegion.spaced(regions) {
            shifts[region.id] = region.center - points[region.id]
        }
        for index in points.indices {
            if let shift = shifts[owner[index]] { points[index] += shift }
        }
    }

    /// Keep a coarse first frame readable even with motion disabled. Sweep
    /// across neighboring rows once, limiting how far a dense row can push a
    /// node from its group. The live solver has no row constraints.
    private static func reduceCrowding(_ points: inout [Point]) {
        let clearance = 0.23
        var rightmost: [Int: Double] = [:]
        for index in points.indices.sorted(by: { points[$0].x < points[$1].x }) {
            let row = Int(floor(points[index].y / clearance))
            let previous = max(rightmost[row - 1] ?? -.infinity,
                               rightmost[row] ?? -.infinity,
                               rightmost[row + 1] ?? -.infinity)
            let x = points[index].x
            points[index].x = min(x + 2, max(x, previous + clearance))
            rightmost[row] = points[index].x
        }
    }

    private static func relax(_ points: inout [Point], springs: [(Int, Int)],
                              rounds: Int, fixedRoot: Bool) {
        var simulation = GraphSimulation(centers: points.map { CGPoint(x: $0.x, y: $0.y) },
                                         springs: springs, anchor: fixedRoot ? 0 : nil, spacing: 1)
        for round in 0..<rounds {
            let heat = min(1, 2 * Double(rounds - round) / Double(rounds))
            simulation.step(forces: .init(), drag: nil, heat: heat)
        }
        points = simulation.centers.map { Point($0.x, $0.y) }
    }

    /// Scatter similarly sized components over an annulus with equal area per
    /// component. Rotating the small diagrams avoids rows of parallel pairs.
    private static func pack(_ components: [Component], positions: inout [Point]) {
        let ordered = components.sorted {
            $0.radius == $1.radius ? $0.members[0] < $1.members[0] : $0.radius > $1.radius
        }
        guard let largest = ordered.first else { return }
        var outer = largest.radius
        var start = 1
        // A handful of different-sized islands can consume a whole annulus
        // each. Share the same inner edge until the circumference is full.
        // Pairs and individual files still scatter over an equal-area spiral.
        while start < ordered.count, ordered[start].members.count > 2 {
            var end = start
            var sweep = 0.0
            while end < ordered.count, ordered[end].members.count > 2 {
                let radius = ordered[end].radius
                let angle = 2 * asin(radius / (outer + radius))
                if sweep + angle > 2 * .pi { break }
                sweep += angle
                end += 1
            }
            let gap = (2 * .pi - sweep) / Double(end - start)
            var angle = Double(start) * goldenAngle
            // Alternating halves of the ring keeps large islands from
            // bunching at the start of the sweep.
            let first = stride(from: start, to: end, by: 2)
            let second = stride(from: start + 1, to: end, by: 2)
            for slot in Array(first) + Array(second) {
                let component = ordered[slot]
                let radius = outer + component.radius
                let arc = asin(component.radius / radius)
                angle += arc
                component.place(at: radius, angle: angle, in: &positions)
                angle += arc + gap
            }
            outer += ordered[start].radius * 2
            start = end
        }
        while start < ordered.count {
            let size = ordered[start].radius
            let inner = outer + size
            // The component radius includes a margin around the outermost glyph.
            // Keeping each size class narrow limits wasted area in sparse vaults.
            let area = 1.5 * size * size
            var end = start
            while end < ordered.count && ordered[end].radius >= size * 0.58 {
                let component = ordered[end]
                let angle = Double(end) * goldenAngle
                let radius = sqrt(inner * inner + Double(end - start) * area)
                component.place(at: radius, angle: angle, in: &positions)
                outer = radius + size
                end += 1
            }
            start = end
        }
    }
}
