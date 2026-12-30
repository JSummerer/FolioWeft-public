@testable import FolioWeft
import Foundation
import Testing

struct GraphSimulationTests {
    @Test
    func draggingPinsOnlyTheSelectedNodeAndReleaseCoolsToRest() {
        let points = [CGPoint(x: -160, y: 0), .zero, CGPoint(x: 160, y: 0)]
        var simulation = GraphSimulation(centers: points, springs: [(0, 1), (1, 2)], anchor: nil, spacing: 145)
        let target = CGPoint(x: 12.345, y: 357.89)
        simulation.step(forces: .init(), drag: (1, target), heat: 1)
        #expect(simulation.centers[1] == target)
        for neighbor in [0, 2] {
            #expect(simulation.centers[neighbor].y > 0)
            #expect(simulation.centers[neighbor].y < target.y)
        }

        simulation.step(forces: .init(), drag: nil, heat: 1)
        #expect(simulation.centers[1].y < target.y)
        for frame in (1...60).reversed() {
            simulation.step(forces: .init(), drag: nil, heat: Double(frame) / 60)
        }
        let settled = simulation.centers
        simulation.step(forces: .init(), drag: nil, heat: 0)
        #expect(simulation.centers == settled)
    }

    @Test
    func aLocalRootCanBeDraggedAndReturnsGradually() {
        var simulation = GraphSimulation(centers: [.zero, CGPoint(x: 180, y: 0)],
                                         springs: [(0, 1)], anchor: 0, spacing: 145)
        simulation.step(forces: .init(), drag: (1, CGPoint(x: 300, y: 100)), heat: 1)
        #expect(simulation.centers[0] == .zero)

        let target = CGPoint(x: 0, y: 285)
        simulation.step(forces: .init(), drag: (0, target), heat: 1)
        #expect(simulation.centers[0] == target)
        simulation.step(forces: .init(), drag: nil, heat: 1)
        #expect(simulation.centers[0].y > 0)
        #expect(simulation.centers[0].y < target.y)
        for frame in (1...80).reversed() {
            simulation.step(forces: .init(), drag: nil, heat: Double(frame) / 80)
        }
        #expect(abs(simulation.centers[0].y) < 1)
    }

    @Test
    func eachForceMovesAStretchedLinkInTheExpectedDirection() {
        let pair = [CGPoint(x: -150, y: 0), CGPoint(x: 150, y: 0)]
        func separation(_ forces: GraphForces) -> CGFloat {
            var simulation = GraphSimulation(centers: pair, springs: [(0, 1)], anchor: nil, spacing: 100)
            simulation.step(forces: forces, drag: nil, heat: 1)
            return simulation.centers[1].x - simulation.centers[0].x
        }
        #expect(separation(.init(center: 2)) < separation(.init(center: 0.25)))
        #expect(separation(.init(repel: 2)) > separation(.init(repel: 0.25)))
        #expect(separation(.init(link: 2)) < separation(.init(link: 0.25)))
        #expect(separation(.init(distance: 2)) > separation(.init(distance: 0.25)))
    }

    @Test
    func coincidentPointsSeparateAndRemainFinite() {
        for count in [0, 1, 2, 64] {
            var simulation = GraphSimulation(centers: Array(repeating: .zero, count: count),
                                             springs: [], anchor: nil, spacing: 145)
            for _ in 0..<4 { simulation.step(forces: .init(), drag: nil, heat: 1) }
            #expect(simulation.centers.count == count)
            #expect(simulation.centers.allSatisfy { $0.x.isFinite && $0.y.isFinite })
            if count > 1 { #expect(simulation.centers[0] != simulation.centers[1]) }
        }
    }

    @Test
    func aChainOfHubsKeepsTheSpokesNearTheirOwnHub() {
        let groups = 12, size = 32
        func index(_ n: Int) -> Int { (n * 83) % (groups * size) }
        let hubs = (0..<groups).map { index($0 * size) }
        var springs: [(Int, Int)] = []
        for group in hubs.indices {
            if group > 0 { springs.append((hubs[group - 1], hubs[group])) }
            for leaf in 1..<size { springs.append((hubs[group], index(group * size + leaf))) }
        }
        let layout = OrganicGraphLayout(nodeCount: groups * size, springs: springs, anchor: nil, spacing: 145)
        var closestToOwnHub = 0
        for group in hubs.indices {
            for leaf in 1..<size {
                let point = layout.centers[index(group * size + leaf)]
                func distance(to hub: Int) -> CGFloat {
                    let center = layout.centers[hub]
                    return hypot(center.x - point.x, center.y - point.y)
                }
                let own = distance(to: hubs[group])
                if hubs.allSatisfy({ own <= distance(to: $0) }) { closestToOwnHub += 1 }
            }
        }
        #expect(Double(closestToOwnHub) / Double(groups * (size - 1)) > 0.9)
    }

    @Test
    func aLargeGraphStillUpdatesBothEndsOfTheNodeListDuringDrag() {
        let count = 6_000
        let points = (0..<count).map { i in
            CGPoint(x: (i % 100 - 50) * 145, y: (i / 100 - 30) * 145)
        }
        let springs = (1..<count).map { (0, $0) }
        let target = CGPoint(x: -6_000, y: -3_000)
        var simulation = GraphSimulation(centers: points, springs: springs, anchor: nil, spacing: 145)
        var untouched = simulation
        simulation.step(forces: .init(), drag: (0, target), heat: 1)
        untouched.step(forces: .init(), drag: nil, heat: 1)
        #expect(simulation.centers.count == count)
        #expect(simulation.centers[0] == target)
        #expect(simulation.centers[1].x > untouched.centers[1].x)
        #expect(simulation.centers[count - 1].x > untouched.centers[count - 1].x)
    }

    @Test
    func nearbyHubsLeaveRoomForTheirOwnBranchesAtFit() {
        // A broad parent and a second index with under half its degree.
        // The latter must not be seated as one of the parent's spokes.
        let branches = [190, 84, 175, 80, 163, 76, 158, 72, 152, 70]
        var links = branches.indices.dropFirst().map { (($0 - 1) / 2, $0) }
        var next = branches.count
        for (hub, count) in branches.enumerated() {
            for _ in 0..<count {
                let branch = next
                links.append((hub, branch))
                next += 1
                for _ in 0..<16 {
                    links.append((branch, next))
                    next += 1
                }
            }
        }
        let layout = OrganicGraphLayout(nodeCount: next, springs: links, anchor: nil, spacing: 1)
        let hubs = branches.indices
        for hub in hubs {
            let p = layout.centers[hub]
            let own = layout.neighbors[hub].map { i in hypot(p.x - layout.centers[i].x, p.y - layout.centers[i].y) }.sorted()
            for other in hubs where hub < other {
                let q = layout.centers[other]
                #expect(hypot(q.x - p.x, q.y - p.y) > own[own.count / 2])
            }
        }
    }

    @Test
    func coincidentNeighborhoodsSeparateWithoutMovingDistantOnes() {
        let start = [GraphRegion(id: 1, center: .zero, radius: 2),
                     GraphRegion(id: 2, center: .zero, radius: 1),
                     GraphRegion(id: 3, center: SIMD2(10, 0), radius: 0.5)]
        let result = GraphRegion.spaced(start)
        #expect(abs(result[1].center.x - result[0].center.x) > 2.99)
        #expect(result[2].center == start[2].center)
    }
}
