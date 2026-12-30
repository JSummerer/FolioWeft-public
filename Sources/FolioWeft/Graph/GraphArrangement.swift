import FolioWeftCore
import Foundation

/// A tab keeps the complete arrangement while the reader inspects a subset.
/// Only the full Global map can supply positions for a later visit.
struct GraphArrangement: Sendable {
    let scene: GraphScene
    let vault: IndexedGraph
    let centers: [CGPoint]
    let bounds: CGRect

    /// A narrow filter or a different Local neighborhood can use its own
    /// arrangement. Importing files into the whole vault never triggers this.
    func placing(_ next: GraphScene, origins: [Int?], wholeVault: Bool,
                 under current: (arrangement: Self, origins: [Int?])? = nil) -> [CGPoint]? {
        guard next.anchorPath == scene.anchorPath else { return nil }
        var placed = origins.map { $0.map { centers[$0] } }
        if let current, current.arrangement.scene.anchorPath == next.anchorPath {
            var changed = [CGPoint]()
            for (index, origin) in current.origins.enumerated() {
                guard let origin else { continue }
                let point = current.arrangement.centers[origin]
                if placed[index] != point {
                    changed.append(point)
                    placed[index] = point
                }
            }
            // Only a new or dragged marker can take a hidden file's spot.
            // Keep close neighbors that already coexisted before the filter.
            if !changed.isEmpty {
                let taken = FreeSpots(points: changed)
                for index in placed.indices where current.origins[index] == nil {
                    if let point = placed[index], !taken.hasRoom(at: point) { placed[index] = nil }
                }
            }
        }
        if !wholeVault {
            let added = placed.count(where: { $0 == nil })
            let kept = placed.count - added
            guard kept * 2 >= centers.count, added <= min(64, kept) else { return nil }
        }
        return Self.complete(placed, in: next)
    }

    /// The same placement rule applies to live imports and reopening a map.
    /// Walk out from known positions once. A queue avoids rescanning a long
    /// chain or all the remaining disconnected files at each step.
    static func complete(_ saved: [CGPoint?], in next: GraphScene) -> [CGPoint]? {
        guard saved.count == next.nodes.count else { return nil }
        let retained = saved.compactMap { $0 }
        guard !retained.isEmpty else { return nil }
        if retained.count == saved.count { return retained }
        var placed = saved
        var spots = FreeSpots(points: retained)
        var waiting = saved.map { $0 == nil }
        var queue: [Int] = []
        func enqueue(_ index: Int) {
            waiting[index] = false
            queue.append(index)
        }
        for index in saved.indices where waiting[index] {
            if next.neighbors[index].contains(where: { saved[$0] != nil }) { enqueue(index) }
        }
        var head = 0
        func drain() {
            while head < queue.count {
                let index = queue[head]
                head += 1
                let linked = next.neighbors[index]
                let known = linked.compactMap { placed[$0] }
                placed[index] = known.isEmpty ? spots.takeOutside(branches: linked.count)
                    : spots.take(beside: known, seed: index)
                for other in linked where waiting[other] { enqueue(other) }
            }
        }
        drain()
        // Start disconnected components at their best connected file.
        for index in next.placementOrder where waiting[index] {
            enqueue(index)
            drain()
        }
        let result = placed.compactMap { $0 }
        return result.count == saved.count ? result : nil
    }
}

/// A spatial grid and a cursor on each busy spiral. Hundreds of new spokes
/// at the same hub shouldn't all try the same occupied places first.
private struct FreeSpots {
    private static let spacing = GraphScene.overviewSpacing
    private typealias Cell = SIMD2<Int>
    private var cells: [Cell: [CGPoint]] = [:]
    private var cursors: [Cell: Int] = [:]
    private let middle: CGPoint
    private let extent: CGRect
    private var outer: Int

    init(points: [CGPoint]) {
        let bounds = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        extent = bounds
        middle = points.isEmpty ? .zero : CGPoint(x: bounds.midX, y: bounds.midY)
        // Fill holes around the outer part of the existing map before
        // enlarging it. Each extra orbit offers proportionally more room.
        let radius = points.isEmpty ? 0 : min(bounds.width, bounds.height) * 0.41 / Self.spacing
        outer = Int(min(1e12, pow(radius / 0.44, 2)))
        for point in points { insert(point) }
    }

    private func cell(_ point: CGPoint) -> Cell {
        Cell(Int((point.x / Self.spacing).rounded(.down)), Int((point.y / Self.spacing).rounded(.down)))
    }

    private mutating func insert(_ point: CGPoint) {
        cells[cell(point), default: []].append(point)
    }

    func hasRoom(at point: CGPoint, fraction: CGFloat = 0.3) -> Bool {
        let home = cell(point)
        let clearance = fraction * Self.spacing
        let reach = Int(ceil(fraction))
        for x in -reach...reach {
            for y in -reach...reach {
                guard let group = cells[home &+ Cell(x, y)] else { continue }
                for other in group {
                    let dx = other.x - point.x, dy = other.y - point.y
                    if dx * dx + dy * dy < clearance * clearance { return false }
                }
            }
        }
        return true
    }

    mutating func take(beside neighbors: [CGPoint], seed: Int) -> CGPoint {
        let count = CGFloat(neighbors.count)
        let origin = CGPoint(x: neighbors.reduce(0) { $0 + $1.x } / count, y: neighbors.reduce(0) { $0 + $1.y } / count)
        let home = cell(origin)
        var turn = cursors[home] ?? 0
        // Vary the starting direction. Repeating the same angle extends
        // a chain in a straight line until the rest of the map disappears.
        let start = seed % 9_973
        let inside = extent.contains(origin)
        for attempt in 0..<128 {
            let candidate = Self.point(from: origin, angle: start + turn,
                                       radius: turn + (count == 1 ? 4 : 0))
            turn += 1
            // A chain reaching the edge should try turning inward before
            // expanding Fit for everyone else. Allow expansion in a full area.
            if inside && attempt < 24 && !extent.contains(candidate) { continue }
            let room: CGFloat = attempt < 8 ? 0.68 : (attempt < 24 ? 0.5 : 0.32)
            guard hasRoom(at: candidate, fraction: room) else { continue }
            cursors[home] = turn
            insert(candidate)
            return candidate
        }
        cursors[home] = turn
        return takeOutside()
    }

    mutating func takeOutside(branches: Int = 0) -> CGPoint {
        // A new component needs space for more than its first file. Try the
        // open corners of a round map before putting it amid existing hubs.
        if branches >= 6 {
            let room = min(12, 1 + 0.6 * sqrt(CGFloat(branches)))
            let inset = room * Self.spacing
            if min(extent.width, extent.height) > 2 * inset {
                for x in [extent.minX + inset, extent.maxX - inset] {
                    for y in [extent.minY + inset, extent.maxY - inset] {
                        let point = CGPoint(x: x, y: y)
                        if hasRoom(at: point, fraction: room * 0.65) {
                            insert(point)
                            return point
                        }
                    }
                }
            }
        }
        while true {
            outer += 1
            let candidate = Self.point(from: middle, angle: outer, radius: outer + 3)
            guard hasRoom(at: candidate, fraction: 0.54) else { continue }
            insert(candidate)
            return candidate
        }
    }

    private static func point(from origin: CGPoint, angle: Int, radius: Int) -> CGPoint {
        let theta = Double(angle) * OrganicGraphLayout.goldenAngle
        let distance = 0.44 * spacing * sqrt(CGFloat(radius))
        return CGPoint(x: origin.x + cos(theta) * distance, y: origin.y + sin(theta) * distance)
    }
}
