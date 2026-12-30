import CoreGraphics
import simd

struct GraphForces: Equatable, Sendable {
    var center = 1.0
    var repel = 1.0
    var link = 1.0
    var distance = 1.0
}

/// A single step works in units of link spacing. The caller owns the clock,
/// cooling schedule and projection of the resulting scene coordinates.
struct GraphSimulation: Sendable {
    typealias Point = SIMD2<Double>

    private let spacing: CGFloat
    private let anchor: Int?
    private let springs: [(Int, Int)]
    private let mobility: [Double]
    private let springScale: [Double]
    private var positions: [Point]
    private var velocities: [Point]
    private var acceleration: [Point]
    private var turn = 0

    private(set) var centers: [CGPoint]

    init(centers: [CGPoint], springs: [(Int, Int)], anchor: Int?, spacing: CGFloat) {
        self.centers = centers
        self.springs = springs
        self.anchor = anchor
        self.spacing = spacing
        positions = centers.map { Point($0.x / spacing, $0.y / spacing) }
        velocities = Array(repeating: .zero, count: centers.count)
        acceleration = velocities
        var degree = Array(repeating: 0, count: centers.count)
        for (first, second) in springs {
            degree[first] += 1
            degree[second] += 1
        }
        // Each node follows its neighbors' average pull. A hub can move its
        // leaves without being flung across the graph by hundreds of springs.
        mobility = degree.map { 1 / Double(max(1, $0)) }
        // Give unusually large stars more room before their spokes pull taut.
        springScale = degree.map { sqrt(128 / Double(max(128, $0))) }
    }

    mutating func step(forces: GraphForces, drag: (index: Int, point: CGPoint)?, heat: Double) {
        guard !positions.isEmpty else { return }
        var tug = Point.zero
        if let drag {
            let target = Point(drag.point.x, drag.point.y) / spacing
            tug = (target - positions[drag.index]) * 0.09
            centers[drag.index] = drag.point
            positions[drag.index] = target
            velocities[drag.index] = .zero
        }
        guard heat > 0 else {
            velocities = Array(repeating: .zero, count: centers.count)
            return
        }

        let tree = GraphRepulsionTree(positions, turn: turn)
        turn += 1
        for index in positions.indices { acceleration[index] = .zero }
        tree.forces(on: positions, into: &acceleration)
        for index in positions.indices {
            acceleration[index] *= 0.062 * forces.repel
            acceleration[index] -= positions[index] * (0.003 * forces.center)
        }
        // Take smaller steps when using the coarser field, but transmit the
        // same pointer movement to immediate neighbors at either scale.
        let rate = tree.groupsPoints ? 0.32 : 1.0
        pullLinks(forces, drag: drag?.index, tug: tug / rate)

        // A dragged local root returns progressively to the origin.
        if let anchor {
            acceleration[anchor] = -positions[anchor] * 0.08
        }

        // Cool both inertia and acceleration so the last frames converge.
        let limit = (tree.groupsPoints ? 1.4 : 6) * heat
        for index in positions.indices where index != drag?.index {
            let velocity = (velocities[index] * 0.58 + acceleration[index] * rate) * heat
            velocities[index] = velocity * min(1, limit / max(0.001, simd_length(velocity)))
            positions[index] += velocities[index]
            let point = positions[index] * spacing
            centers[index] = CGPoint(x: point.x, y: point.y)
        }
    }

    private mutating func pullLinks(_ forces: GraphForces, drag: Int?, tug: Point) {
        let stiffness = forces.link * 0.19
        let rest = forces.distance * 0.94
        for (first, second) in springs {
            let delta = positions[second] - positions[first]
            let distance = max(simd_length(delta), 0.001)
            let strength = stiffness * min(springScale[first], springScale[second])
            let spring = delta * (strength * (1 - rest / distance))
            acceleration[first] += spring * mobility[first]
            acceleration[second] -= spring * mobility[second]
            // A direct neighbor feels the pointer even in a dense cluster,
            // including sideways motion that barely changes the link length.
            if first == drag {
                acceleration[second] += tug - spring * (0.32 * (1 - mobility[second]))
            } else if second == drag {
                acceleration[first] += tug + spring * (0.32 * (1 - mobility[first]))
            }
        }
    }
}

/// A Barnes–Hut quadtree. Distant regions can repel a node as one weighted point.
private struct GraphRepulsionTree {
    typealias Point = GraphSimulation.Point
    private static let maximumBucket = 32
    let groupsPoints: Bool

    private struct Cell {
        let center: Point
        let halfWidth: Double
        var sum = Point.zero
        var count = 0
        var firstChild: Int?
        var firstMember = -1
    }

    private var cells: [Cell]
    private var nextMember: [Int]

    init(_ points: [Point], turn: Int) {
        var minimum = points[0]
        var maximum = minimum
        var sum = Point.zero
        for point in points {
            minimum = simd_min(minimum, point)
            maximum = simd_max(maximum, point)
            sum += point
        }
        let span = maximum - minimum
        let halfWidth = max(span.x, span.y) / 2 + 0.001
        // Above a few thousand points, share one distant-field query across
        // a small bucket. Shift the partition deterministically so two nearby
        // points can't remain on opposite sides of a boundary indefinitely.
        let capacity = max(1, min(Self.maximumBucket, points.count / 2_800))
        groupsPoints = capacity > 1
        let jitter = groupsPoints ? halfWidth * 0.07 : 0
        let angle = Double(turn) * OrganicGraphLayout.goldenAngle
        let offset = Point(cos(angle), sin(angle)) * jitter
        cells = [Cell(center: (minimum + maximum) / 2 + offset, halfWidth: halfWidth + jitter,
                      sum: sum, count: points.count, firstMember: points.count - 1)]
        cells.reserveCapacity(min(16_384, points.count * 4))
        // Each cell owns a linked list of member indices. Split in place,
        // avoiding an allocation for every subdivision on every frame.
        nextMember = points.indices.map { $0 - 1 }
        var cursor = 0
        while cursor < cells.count {
            let cell = cells[cursor]
            defer { cursor += 1 }
            guard cell.count > capacity, cell.halfWidth > 0.005 else { continue }
            let firstChild = cells.count
            cells[cursor].firstChild = firstChild
            let half = cell.halfWidth / 2
            for offset in 0..<4 {
                let x = offset & 1 == 0 ? -half : half
                let y = offset & 2 == 0 ? -half : half
                cells.append(Cell(center: cell.center + Point(x, y), halfWidth: half))
            }
            var member = cell.firstMember
            while member >= 0 {
                let point = points[member]
                let index = firstChild + Self.quadrant(of: point, about: cell.center)
                let next = nextMember[member]
                nextMember[member] = cells[index].firstMember
                cells[index].firstMember = member
                cells[index].count += 1
                cells[index].sum += point
                member = next
            }
        }
    }

    private static func quadrant(of point: Point, about center: Point) -> Int {
        (point.x < center.x ? 0 : 1) + (point.y < center.y ? 0 : 2)
    }

    func forces(on points: [Point], into repulsion: inout [Point]) {
        for cell in cells where cell.firstChild == nil && cell.count > 0 {
            let center = cell.sum / Double(cell.count)
            let distant = force(on: center)
            var member = cell.firstMember
            while member >= 0 {
                var charge = distant
                if cell.count > Self.maximumBucket {
                    // Coincident points can hit the minimum cell size. Split
                    // them deterministically without a quadratic pair scan.
                    charge += Self.direction(member)
                } else {
                    var peer = nextMember[member]
                    while peer >= 0 {
                        var delta = points[member] - points[peer]
                        if delta == .zero { delta = Self.direction(member) * 0.1 }
                        let near = Self.force(delta: delta, count: 1)
                        charge += near
                        repulsion[peer] -= near
                        peer = nextMember[peer]
                    }
                }
                repulsion[member] += charge
                member = nextMember[member]
            }
        }
    }

    private static func direction(_ index: Int) -> Point {
        let angle = Double(index) * OrganicGraphLayout.goldenAngle
        return Point(cos(angle), sin(angle))
    }

    private static func force(delta: Point, count: Int) -> Point {
        let softened = simd_length_squared(delta) + 0.072
        return delta * (Double(count) / (softened * sqrt(softened)))
    }

    private func force(on point: Point, at index: Int = 0) -> Point {
        let cell = cells[index]
        guard cell.count > 0 else { return .zero }
        let delta = point - cell.sum / Double(cell.count)
        let distanceSquared = simd_length_squared(delta)
        if let child = cell.firstChild, distanceSquared < 8 * cell.halfWidth * cell.halfWidth {
            return force(on: point, at: child) + force(on: point, at: child + 1)
                + force(on: point, at: child + 2) + force(on: point, at: child + 3)
        }
        return Self.force(delta: delta, count: cell.count)
    }
}
