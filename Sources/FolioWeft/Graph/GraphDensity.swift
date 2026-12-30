import Foundation

/// A small grid of projected file counts shared by ink and label placement.
/// Bilinear sampling keeps the change gradual when a group spans two cells.
struct GraphDensity: Sendable {
    private static let cell: CGFloat = 14
    private let columns: Int
    private let rows: Int
    private let origin: CGPoint
    private var counts: [Float]

    init?(points: [CGPoint], visible: [Int], viewport: GraphViewport) {
        guard visible.count > 240 else { return nil }
        // Move the grid with the graph so panning doesn't change its light.
        let cell = Self.cell
        let center = viewport.viewCenter
        origin = CGPoint(x: center.x.truncatingRemainder(dividingBy: cell) - cell * 2,
                         y: center.y.truncatingRemainder(dividingBy: cell) - cell * 2)
        columns = max(4, Int(ceil(viewport.size.width / cell)) + 6)
        rows = max(4, Int(ceil(viewport.size.height / cell)) + 6)
        counts = Array(repeating: 0, count: columns * rows)
        for id in visible {
            let p = points[id]
            let x = Int((p.x - origin.x) / cell), y = Int((p.y - origin.y) / cell)
            if x >= 0, x < columns, y >= 0, y < rows { counts[y * columns + x] += 1 }
        }
    }

    /// The cost of obscuring this part of the graph with text.
    func covered(by rect: CGRect) -> Float {
        let left = max(0, Int((rect.minX - origin.x) / Self.cell))
        let top = max(0, Int((rect.minY - origin.y) / Self.cell))
        let right = min(columns, Int((rect.maxX - origin.x) / Self.cell) + 1)
        let bottom = min(rows, Int((rect.maxY - origin.y) / Self.cell) + 1)
        guard left < right, top < bottom else { return 0 }
        var cost: Float = 0
        for y in top..<bottom {
            for x in left..<right { cost += counts[y * columns + x] }
        }
        return cost
    }

    func opacity(at p: CGPoint, degree: Float) -> Float {
        let x = (p.x - origin.x) / Self.cell - 0.5
        let y = (p.y - origin.y) / Self.cell - 0.5
        let i = Int(x), j = Int(y)
        guard i >= 0, j >= 0, i < columns - 1, j < rows - 1 else { return 1 }
        let offset = j * columns + i
        let u = Float(x - CGFloat(i)), v = Float(y - CGFloat(j))
        let upper = counts[offset] * (1 - u) + counts[offset + 1] * u
        let lower = counts[offset + columns] * (1 - u) + counts[offset + columns + 1] * u
        let crowd = max(0, upper * (1 - v) + lower * v - 4)
        // Let the reader see junctions through the much more numerous leaves.
        let junction = min(1, max(0, (degree - 6) / 22))
        return max(0.025, junction, 1 / (1 + crowd / 5))
    }
}
