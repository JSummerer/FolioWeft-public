import CoreGraphics
import simd

/// A disturbance of a settled map. Propagate it over the graph's real, distinct
/// links without reheating the layout of every other neighborhood.
struct GraphPull {
    private typealias Vector = SIMD2<Double>

    /// A critically damped spring per hop. The first ring follows the hand,
    /// the second follows the first and so on. Integrate in seconds so the
    /// same pull works on both 60 and 120 Hz displays.
    private struct Spring {
        var offset = Vector.zero
        var velocity = Vector.zero

        mutating func follow(_ target: Vector, rate: Double, elapsed: Double) -> Bool {
            let delta = offset - target
            let change = velocity + delta * rate
            let decay = exp(-rate * elapsed)
            offset = target + (delta + change * elapsed) * decay
            velocity = (velocity - change * (rate * elapsed)) * decay
            if simd_length_squared(offset - target) < 0.0004 && simd_length_squared(velocity) < 0.01 {
                offset = target
                velocity = .zero
                return false
            }
            return true
        }
    }

    private struct Follower {
        let index: Int
        let strength: Double
        let axis: Vector

        func move(_ centers: inout [CGPoint], by travel: Vector) {
            // A taut spoke transmits more of a pull along its axis than across it.
            let movement = (travel * 0.7 + axis * (0.3 * simd_dot(travel, axis))) * strength
            centers[index].x += movement.x
            centers[index].y += movement.y
        }
    }

    let index: Int
    let origin: CGPoint
    private(set) var point: CGPoint
    private(set) var released = false
    private var rings: [[Follower]] = []
    private var springs = [Spring()]
    private var last: CFTimeInterval?
    private var rest = Vector.zero

    init(index: Int, centers: [CGPoint], scene: GraphScene, link: Double, follows: Bool) {
        self.index = index
        point = centers[index]
        origin = centers[index]
        guard follows, link > 0, !scene.neighbors[index].isEmpty else { return }

        // A branch mostly follows its parent. A second hub, held by its own
        // many links, gives much less. Use the strongest incoming path at
        // the same depth so file order never decides which branch moves.
        let support = sqrt(Double(scene.neighbors[index].count))
        var strength = Array(repeating: 0.0, count: centers.count)
        var seen = Array(repeating: false, count: centers.count)
        strength[index] = 1
        seen[index] = true
        var frontier = [index]
        while !frontier.isEmpty {
            var next: [Int] = []
            for source in frontier {
                for other in scene.neighbors[source] where !seen[other] {
                    if strength[other] == 0 { next.append(other) }
                    strength[other] = max(strength[other], strength[source])
                }
            }
            frontier.removeAll(keepingCapacity: true)
            let depth = Double(rings.count + 1)
            var ring: [Follower] = []
            for other in next {
                seen[other] = true
                let load = Double(scene.neighbors[other].count - 1) / support
                strength[other] *= link / (link + 0.2 * depth + 0.32 * load)
                // Never lose a direct link. Stop spreading an imperceptible
                // pull across a bridge into another part of the vault.
                if strength[other] >= 0.09 { frontier.append(other) }
                if !rings.isEmpty && strength[other] < 0.045 { continue }
                let delta = Vector(centers[other].x - origin.x, centers[other].y - origin.y)
                let axis = delta / max(0.001, simd_length(delta))
                let gain = rings.isEmpty ? max(0.12, strength[other]) : strength[other]
                ring.append(Follower(index: other, strength: gain, axis: axis))
            }
            if !ring.isEmpty {
                rings.append(ring)
                springs.append(Spring())
            }
        }
    }

    mutating func drag(to point: CGPoint) {
        self.point = point
        springs[0].offset = Vector(point.x - origin.x, point.y - origin.y)
    }

    /// Commit the equilibrium once. A quit, filter or second grab during the
    /// return must never save a half-finished wave or an intermediate import.
    mutating func release(into centers: inout [CGPoint]) {
        guard !released else { return }
        released = true
        // A held hand can sit still for seconds with the clock stopped.
        last = nil
        guard let direct = rings.first else {
            centers[index] = point
            rest = springs[0].offset
            return
        }
        let mobility = direct.reduce(0.0) { $0 + $1.strength } / Double(direct.count)
        rest = springs[0].offset * (0.24 + 0.56 * mobility)
        centers[index] = CGPoint(x: origin.x + rest.x, y: origin.y + rest.y)
        for ring in rings {
            for member in ring { member.move(&centers, by: rest) }
        }
    }

    mutating func advance(at time: CFTimeInterval) -> Bool {
        let elapsed = min(1.0 / 30, max(0, time - (last ?? time - 1.0 / 120)))
        last = time
        var moving = released && springs[0].follow(rest, rate: 21, elapsed: elapsed)
        for layer in rings.indices {
            let ahead = springs[layer].offset
            if springs[layer + 1].follow(ahead, rate: 35, elapsed: elapsed) { moving = true }
        }
        if !moving { last = nil }
        return moving
    }

    func draw(into centers: inout [CGPoint], arrived: CGFloat) {
        let root = springs[0].offset
        centers[index] = released ? CGPoint(x: origin.x + root.x, y: origin.y + root.y) : point
        for layer in rings.indices {
            // A second grab can happen while the previous wave is settling.
            // Subtract only the fraction of this drop already in the frame.
            let travel = springs[layer + 1].offset - rest * arrived
            for member in rings[layer] { member.move(&centers, by: travel) }
        }
    }
}
