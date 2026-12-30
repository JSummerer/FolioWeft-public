import FolioWeftCore
import SwiftUI

/// Plates and stems denote position and containment. The arrows show
/// indexed relationships, including those emphasized in the overview.
struct GraphDepthDrawing {
    let frame: GraphDepthFrame
    let colors: GraphPalette
    let selected: Int
    let hovered: Int?
    let focus: Int
    let anchor: Int
    let routing: GraphDepthRouting
    private var map: GraphDepthMap { frame.map }
    private var slice: GraphDepthSlice { frame.slice }
    private var projection: GraphDepthProjection { frame.projection }

    func floors(_ context: GraphicsContext) {
        guard !slice.overview else { return }
        let marked = slice.levels[focus]
        let levels = Set(slice.visible.map { slice.levels[$0] }).sorted()
        let corners = [CGPoint(x: -1, y: -1), CGPoint(x: 1, y: -1), CGPoint(x: 1, y: 1), CGPoint(x: -1, y: 1)]
        for level in levels.reversed() {
            let lit = marked == level
            let pts = corners.map { projection.point($0, level: level) }
            let tint = level == slice.unreachable ? WorkspaceTheme.muted : WorkspaceTheme.accent
            var plate = Path()
            plate.addLines(pts)
            plate.closeSubpath()
            let front = (pts[2].y + pts[3].y) / 2
            let back = (pts[0].y + pts[1].y) / 2
            if abs(front - back) > 2 {
                let fade = Gradient(colors: [tint.opacity(lit ? 0.035 : 0.014), tint.opacity(lit ? 0.12 : 0.055)])
                context.fill(plate, with: .linearGradient(fade, startPoint: pts[0], endPoint: pts[3]))
                context.stroke(plate, with: .color(tint.opacity(lit ? 0.25 : 0.13)), lineWidth: 0.9)
                var rim = Path()
                rim.move(to: pts[3])
                rim.addLine(to: pts[2])
                context.stroke(rim, with: .color(tint.opacity(lit ? 0.52 : 0.25)), lineWidth: 1.25)
            } else {
                context.stroke(plate, with: .color(tint.opacity(lit ? 0.35 : 0.19)), lineWidth: 1)
            }
            // Label the middle of each layer at the near-left edge. The
            // original back corner could align with the following level.
            let side = projection.point(CGPoint(x: -1, y: 0), level: level)
            let edge = projection.point(CGPoint(x: 1, y: 0), level: level)
            let left = side.x < edge.x ? side : edge
            guard left.y > 8, left.y < projection.size.height - 8 else { continue }
            let at = CGPoint(x: 23, y: left.y)
            let ink = lit ? tint : WorkspaceTheme.muted
            let title = level == slice.unreachable ? "—" : slice.label(level)
            if left.x > 40 {
                context.stroke(Path { path in
                    path.move(to: CGPoint(x: 39, y: left.y))
                    path.addLine(to: left)
                }, with: .color(ink.opacity(0.52)), lineWidth: 1)
            }
            let box = CGRect(x: 6, y: at.y - 11, width: 34, height: 22)
            context.fill(Path(roundedRect: box, cornerRadius: 6), with: .color(WorkspaceTheme.canvas))
            if lit {
                context.fill(Path(roundedRect: box, cornerRadius: 6), with: .color(tint.opacity(0.14)))
            }
            context.draw(Text(title).font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(ink), at: at)
        }
    }

    func lines(_ context: GraphicsContext) {
        guard frame.overview == nil else { return }
        if slice.overview {
            for edge in map.scene.routes where frame.inFront(edge.from) && frame.inFront(edge.to) {
                arrow(context, edge.from, edge.to, edge.kind, bend: edge.bend)
            }
            return
        }
        if slice.axis == .tree {
            let available = Set(slice.comparing ? slice.treePath : slice.visible)
            let path = slice.comparing ? available : Set(map.lineage(focus))
            var stems = Path(), active = Path()
            for id in available {
                guard let parent = map.items[id].parent, available.contains(parent) else { continue }
                let a = frame.points[parent], b = frame.points[id]
                let line = routing.stem(from: a, to: b, level: slice.levels[id]).path
                if path.contains(id) && path.contains(parent) { active.addPath(line) }
                else { stems.addPath(line) }
            }
            context.stroke(stems, with: .color(WorkspaceTheme.mint.opacity(hovered == nil ? 0.45 : 0.25)), lineWidth: 1.4)
            context.stroke(active, with: .color(WorkspaceTheme.mint.opacity(0.96)), lineWidth: 2.45)
        }
        for edge in slice.arrows {
            let focused = edge.from == focus || edge.to == focus
            if !slice.comparing && !focused {
                if slice.axis == .tree && (hovered != nil || slice.grouped || slice.arrows.count > 6) { continue }
                if slice.axis == .links && slice.levels[edge.from] == slice.levels[edge.to] { continue }
            }
            arrow(context, edge.from, edge.to, edge.kind, bend: edge.bend)
        }
    }

    private func arrow(_ context: GraphicsContext, _ from: Int, _ to: Int, _ kind: IndexedEdge.Kind, bend: CGFloat) {
        let a = frame.points[from], b = frame.points[to]
        let lit = slice.comparing || from == focus || to == focus
        let color = slice.comparing ? WorkspaceTheme.gold : kind.litColor
        let backlink = slice.axis == .links && to == anchor && focus == anchor && slice.arrows.count > 5
        let weight = frame.appearance.lineWidth * (slice.comparing ? 2.9 : lit && !backlink ? 2.2 : 1.5)
        let ink = GraphicsContext.Shading.color(color.opacity(backlink ? 0.62 : lit ? 1 : slice.arrows.count > 12 ? 0.44 : 0.77))
        let style = StrokeStyle(lineWidth: weight, lineCap: .round, dash: kind.graphDash)
        if from == to {
            let r = frame.radius(from) + 10
            let top = routing.boxes[from]?.minY ?? a.y
            context.stroke(Path(ellipseIn: CGRect(x: a.x - r, y: top - r * 1.55, width: 2 * r, height: 2 * r)),
                           with: ink, style: style)
            return
        }
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 3 else { return }
        let sameLevel = slice.levels[from] == slice.levels[to]
        if slice.axis == .links && !slice.overview && !sameLevel && kind == .ordinary {
            // Give each step a stable lane. Place arrowheads on the fan
            // where the curves separate, away from a busy receiving file.
            let down = slice.levels[from] < slice.levels[to]
            let stem = routing.stem(from: down ? a : b, to: down ? b : a, level: max(slice.levels[from], slice.levels[to]))
            context.stroke(stem.path, with: ink, style: style)
            guard frame.appearance.showArrows else { return }
            let t: CGFloat = down ? 0.73 : 0.45
            arrowhead(context, tip: stem.point(t), tail: stem.point(t + (down ? -0.02 : 0.02)), ink: ink, lit: lit)
            return
        }
        let arc = routing.arc(from: from, to: to, a: a, b: b, bend: bend, sameShelf: sameLevel && !slice.overview)
        var path = Path()
        path.move(to: a)
        path.addQuadCurve(to: b, control: arc.control)
        context.stroke(path, with: ink, style: style)
        guard frame.appearance.showArrows, len > frame.radius(to) + 15 else { return }
        // Intersect the actual curve with the receiving label. A fixed
        // radius would put the direction marker behind the filename.
        let r = frame.radius(to) + 3
        let end = routing.boxes[to]?.insetBy(dx: -3, dy: -3) ?? CGRect(x: b.x - r, y: b.y - r, width: r * 2, height: r * 2)
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<12 {
            let t = (high + low) / 2
            if end.contains(arc.point(t)) { high = t } else { low = t }
        }
        arrowhead(context, tip: arc.point(low), tail: arc.point(max(0, low - 0.02)), ink: ink, lit: lit)
    }

    private func arrowhead(_ context: GraphicsContext, tip: CGPoint, tail: CGPoint,
                           ink: GraphicsContext.Shading, lit: Bool) {
        let d = hypot(tip.x - tail.x, tip.y - tail.y)
        guard d > 0 else { return }
        let x = (tip.x - tail.x) / d, y = (tip.y - tail.y) / d
        let size: CGFloat = lit ? 8 : 7
        var head = Path()
        head.move(to: tip)
        head.addLine(to: CGPoint(x: tip.x - size * (x + 0.48 * y), y: tip.y - size * (y - 0.48 * x)))
        head.addLine(to: CGPoint(x: tip.x - size * (x - 0.48 * y), y: tip.y - size * (y + 0.48 * x)))
        head.closeSubpath()
        context.fill(head, with: ink)
    }

    func markers(_ context: GraphicsContext, overlays: [Int]) {
        if !frame.moving, frame.camera.viewpoint == .cloud, selected == map.root, hovered == nil, let cloud = slice.cloud {
            var faint = context
            faint.opacity = 0.32
            for edge in cloud.sparseLinks {
                let link = GraphDepthLink(frame: frame, edge: edge)
                guard let segment = link.segment else { continue }
                // Don't emphasize a line that appears to stop at a third
                // file. The inspector can isolate that connection instead.
                let blocked = cloud.sparse.contains { id in
                    guard id != edge.from, id != edge.to, frame.inFront(id) else { return false }
                    let p = frame.points[id]
                    let box = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
                    return GraphDepthLink.Segment(from: segment.start, to: segment.end, in: box) != nil
                }
                if !blocked { link.draw(segment, in: faint, style: .context) }
            }
        }
        if let arrival = frame.arrival {
            let link = GraphDepthLink(frame: frame, edge: arrival)
            var quiet = context
            quiet.opacity = 0.62
            if let segment = link.segment { link.draw(segment, in: quiet, style: .context) }
        }
        for edge in frame.outgoing {
            let link = GraphDepthLink(frame: frame, edge: edge)
            if let segment = link.segment { link.draw(segment, in: context) }
        }
        if frame.overview == nil {
            for id in frame.indices where routing.boxes[id] == nil { marker(id, in: context) }
        } else {
            for id in overlays.reversed() { marker(id, in: context) }
        }
    }

    func marker(_ id: Int, in context: GraphicsContext) {
        guard frame.inFront(id), !slice.overview || id != map.root else { return }
        var context = context
        context.opacity *= frame.nearFade(id)
        let detail = frame.overview == nil
        let folder = map.isFolder(id)
        let lit = id == selected || id == hovered
        let p = frame.points[id], r = max(detail ? 0 : 2.6, frame.radius(id))
        // A landmark near the eye can project tens of thousands of points
        // away. Do not let its glow expand the visible canvas backing layer.
        let reach = max(10, r * 4.3)
        let bounds = CGRect(origin: .zero, size: projection.size)
        guard bounds.insetBy(dx: -reach, dy: -reach).contains(p) else { return }
        let color: Color = folder ? WorkspaceTheme.mint :
            colors[id] ?? map.scene.hubColor(id, appearance: frame.appearance) ?? map.scene.markers[id].kind.color
        func disc(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        }
        if lit || !detail {
            let glow = r * (lit ? 4.3 : 3.2)
            let light: Double = lit ? 0.36 : 0.22
            context.fill(disc(glow), with: .radialGradient(Gradient(colors: [color.opacity(light), .clear]),
                                                        center: p, startRadius: r, endRadius: glow))
        }
        if lit || id == anchor {
            let stroke = StrokeStyle(lineWidth: 1.45, dash: id == selected ? [] : [3, 3])
            context.stroke(disc(r + 4.5), with: .color(id == selected ? WorkspaceTheme.text : color), style: stroke)
        }
        // The Cloud mesh already drew each file at its actual depth. Only
        // annotations may float above it, never a second solid copy of a hub.
        if frame.lens != nil, !detail, !folder { return }
        var marker = disc(r)
        if folder {
            marker = Path(roundedRect: CGRect(x: p.x - r, y: p.y - r * 0.7, width: 2 * r, height: 1.4 * r), cornerRadius: 2)
        } else if map.scene.markers[id].kind == .source {
            marker = Path()
            marker.addLines([CGPoint(x: p.x, y: p.y - r * 1.25), CGPoint(x: p.x + r * 1.25, y: p.y),
                             CGPoint(x: p.x, y: p.y + r * 1.25), CGPoint(x: p.x - r * 1.25, y: p.y)])
            marker.closeSubpath()
        }
        if frame.lens != nil, !folder, map.scene.markers[id].kind != .source {
            GraphSphere.fill(marker, center: p, radius: r, tint: color, in: context)
        } else {
            context.fill(marker, with: .color(color))
        }
        context.stroke(marker, with: .color(WorkspaceTheme.canvas), lineWidth: 1.25)
    }
}
