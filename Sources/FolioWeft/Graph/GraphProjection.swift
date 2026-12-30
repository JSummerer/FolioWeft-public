import SwiftUI
import FolioWeftCore

extension GraphNodeKind {
    static let sourceSideRatio: CGFloat = 0.83
    static let sourceCornerRatio: CGFloat = 0.18

    /// Distance from the center to the glyph along a unit vector in screen space.
    func boundaryRadius(diameter: CGFloat, direction: CGPoint) -> CGFloat {
        guard self == .source else { return diameter / 2 }

        // Reflect into the first octant. The nearest rounded corner lies on the x axis.
        let x = max(abs(direction.x), abs(direction.y))
        let y = min(abs(direction.x), abs(direction.y))
        let side = diameter * Self.sourceSideRatio
        let diagonal = CGFloat(2).squareRoot()
        let tip = side / diagonal
        if y >= Self.sourceCornerRatio * (x + y) { return tip / (x + y) }

        // Intersect the ray with the corner arc instead of the sharp diamond tip.
        let radius = side * Self.sourceCornerRatio
        let center = tip - radius * diagonal
        let perpendicular = center * y
        return center * x + sqrt(max(0, radius * radius - perpendicular * perpendicular))
    }
}

extension GraphScene {
    /// Metal, detail controls, link endpoints and hit tests all use the same
    /// size as the viewport crosses the detail threshold.
    func diameter(of node: Node, in viewport: GraphViewport, nodeSize: CGFloat) -> CGFloat {
        scaledDiameter(node.diameter, in: viewport, nodeSize: nodeSize)
    }

    func scaledDiameter(_ diameter: CGFloat, in viewport: GraphViewport, nodeSize: CGFloat) -> CGFloat {
        if isSmall { return max(4, diameter * min(2, viewport.scale)) * nodeSize }
        return max(1.1, diameter * viewport.markerScale) * nodeSize
    }
}

extension GraphScene.Link {
    /// Keep hit testing, badges and drawing on the same curve as it appears.
    func emerging(_ progress: CGFloat, from a: CGPoint, to b: CGPoint) -> Self {
        func mix(_ p: CGPoint, _ q: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
        }
        return Self(id: id, index: index, start: mix(a, start, progress),
                    firstControl: mix(mix(a, b, 1 / 3), firstControl, progress),
                    secondControl: mix(mix(a, b, 2 / 3), secondControl, progress), end: mix(b, end, progress))
    }

    /// Detail controls, paths and hit tests all use the same screen-space curve.
    func projected(in viewport: GraphViewport, scene: GraphScene, nodeSize: CGFloat, centers: [CGPoint]? = nil) -> Self {
        let loop = index.from == index.to
        func attachment(_ node: GraphScene.Node, toward control: CGPoint) -> (point: CGPoint, control: CGPoint)? {
            let center = viewport.point(node.center)
            let dx = control.x - center.x, dy = control.y - center.y
            let distance = hypot(dx, dy)
            guard distance > 0 else { return nil }
            let unit = CGPoint(x: dx / distance, y: dy / distance)
            let diameter = scene.diameter(of: node, in: viewport, nodeSize: nodeSize)
            let inset = GraphNodeKind(node.index).boundaryRadius(diameter: diameter, direction: unit) + 2.5
            func alongRay(_ length: CGFloat) -> CGPoint {
                CGPoint(x: center.x + unit.x * length, y: center.y + unit.y * length)
            }
            // A self-link needs room to turn even at the minimum marker size.
            if loop { return (alongRay(inset), alongRay(max(distance, inset + 10))) }
            guard distance > inset else { return nil }
            return (alongRay(inset), control)
        }

        func node(_ path: VaultPath) -> GraphScene.Node? {
            scene.index(of: path).map { scene.node($0, at: centers ?? scene.centers) }
        }
        guard let from = node(index.from), let to = node(index.to),
              let a = attachment(from, toward: viewport.point(firstControl)),
              let b = attachment(to, toward: viewport.point(secondControl)) else {
            // No room for a directed segment. Keep the badge anchor and suppress a reversed arrow.
            let middle = viewport.point(point(at: 0.5))
            return Self(id: id, index: index, start: middle, firstControl: middle, secondControl: middle, end: middle)
        }
        return Self(id: id, index: index, start: a.point, firstControl: a.control, secondControl: b.control, end: b.point)
    }
}

extension GraphScene.Link {
    var path: Path {
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: firstControl, control2: secondControl)
        return path
    }

    /// Crossing citation curves are ambiguous unless they lead to the same page.
    static func citation(at location: CGPoint, among links: [Self]) -> Self? {
        var hit: Self?
        let stroke = StrokeStyle(lineWidth: 10, lineCap: .round)
        for link in links where link.index.kind == .citation && link.index.page != nil {
            guard link.bounds.insetBy(dx: -5, dy: -5).contains(location),
                  link.path.strokedPath(stroke).contains(location) else { continue }
            if let hit, hit.index.page != link.index.page || hit.index.to != link.index.to { return nil }
            hit = link
        }
        return hit
    }
}
