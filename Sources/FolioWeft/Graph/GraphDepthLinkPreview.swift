import SwiftUI

/// Clip a projected segment to the pane, retaining its written direction
/// even on an incoming row. The focused graph and inspector use one path.
struct GraphDepthLink {
    let frame: GraphDepthFrame
    let edge: GraphScene.Route

    var segment: Segment? {
        let pane = CGRect(origin: .zero, size: frame.projection.size).insetBy(dx: 14, dy: 14)
        let a = edge.from, b = edge.to
        // A hidden endpoint isn't a file behind the near plane. It must
        // never turn into a clickable arrow at the edge of this selection.
        guard frame.includes(a), frame.includes(b) else { return nil }
        let first = frame.inFront(a), last = frame.inFront(b)
        guard first || last else { return nil }
        if first && last { return Segment(from: frame.points[a], to: frame.points[b], in: pane) }
        // Clip the actual spatial edge before projecting it. A connection
        // behind the eye can otherwise point across the pane in reverse.
        guard let lens = frame.lens, let cloud = frame.slice.cloud else { return nil }
        let start = cloud.points[a], end = cloud.points[b]
        let z0 = lens.project(start).depth, z1 = lens.project(end).depth
        let t = (GraphCloudLens.near - z0) / (z1 - z0)
        let hit = lens.viewport.point(lens.project(start + t * (end - start)).center)
        return Segment(from: first ? frame.points[a] : hit, to: last ? frame.points[b] : hit,
                       in: pane, clippedStart: !first, clippedEnd: !last)
    }

    struct Segment {
        let start: CGPoint
        let end: CGPoint
        let startOutside: Bool
        let endOutside: Bool

        init?(from a: CGPoint, to b: CGPoint, in pane: CGRect, clippedStart: Bool = false, clippedEnd: Bool = false) {
            var low: CGFloat = 0, high: CGFloat = 1
            func limit(_ a: CGFloat, _ b: CGFloat, _ minValue: CGFloat, _ maxValue: CGFloat) -> Bool {
                if a == b { return a >= minValue && a <= maxValue }
                let near = (minValue - a) / (b - a)
                let far = (maxValue - a) / (b - a)
                low = max(low, min(near, far))
                high = min(high, max(near, far))
                return low <= high
            }
            guard !pane.isEmpty, limit(a.x, b.x, pane.minX, pane.maxX),
                  limit(a.y, b.y, pane.minY, pane.maxY) else { return nil }
            func along(_ t: CGFloat) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            start = along(low)
            end = along(high)
            startOutside = clippedStart || low > 0
            endOutside = clippedEnd || high < 1
        }

        /// Both titles must clear the line and one another. A short link
        /// at a corner can leave room for only a single combined caption.
        func captions(in pane: CGRect, first: CGRect? = nil, last: CGRect? = nil) -> (first: CGRect, last: CGRect)? {
            let area = pane.insetBy(dx: 6, dy: 6)
            let w = min(210, area.width * 0.44), h: CGFloat = 40
            guard w > 0, area.height >= h else { return nil }
            func choices(at p: CGPoint, above: Bool, keeping original: CGRect?) -> [CGRect] {
                let x = min(area.maxX - w, max(area.minX, p.x - w / 2))
                let y = min(area.maxY - h, max(area.minY, p.y - h / 2))
                let top = CGRect(x: x, y: p.y - 12 - h, width: w, height: h)
                let bottom = CGRect(x: x, y: p.y + 12, width: w, height: h)
                let left = CGRect(x: p.x - 12 - w, y: y, width: w, height: h).intersection(area)
                let right = CGRect(x: p.x + 12, y: y, width: w, height: h).intersection(area)
                var choices = [above ? top : bottom, left, right, above ? bottom : top,
                               top.offsetBy(dx: 0, dy: -h), bottom.offsetBy(dx: 0, dy: h),
                               left.offsetBy(dx: -1.5 * h, dy: 0).intersection(area),
                               right.offsetBy(dx: 1.5 * h, dy: 0).intersection(area)].filter {
                    $0.width >= 92 && area.contains($0)
                        && Segment(from: start, to: end, in: $0.insetBy(dx: -4, dy: -4)) == nil
                }
                if let original, pane.contains(original),
                   Segment(from: start, to: end, in: original.insetBy(dx: -1, dy: -1)) == nil {
                    choices.insert(original, at: 0)
                }
                return choices
            }
            let above = start.y < end.y
            let ends = choices(at: end, above: !above, keeping: last)
            for first in choices(at: start, above: above, keeping: first) {
                if let last = ends.first(where: { !$0.intersects(first.insetBy(dx: -4, dy: -4)) }) {
                    return (first, last)
                }
            }
            return nil
        }
    }

    /// A named exit stays next to a real outgoing link or the last
    /// incoming connection, even if its other endpoint is behind us.
    @MainActor
    func exitLabel(incoming: Bool, in area: CGRect, font: NSFont, avoiding labels: [GraphDepthFrame.Label],
                   dots: [CGRect]) -> GraphDepthFrame.Label? {
        let current = incoming ? edge.to : edge.from
        let other = incoming ? edge.from : edge.to
        guard current != other, area.contains(frame.points[current]), let line = segment,
              incoming ? line.startOutside : line.endOutside else { return nil }
        let p = incoming ? line.start : line.end
        let title = frame.map.graphTitle(other)
        let measured = (String(title.prefix(96)) as NSString).size(withAttributes: [.font: font])
        let w = min(210, area.width * 0.39, ceil(measured.width) + 35), h: CGFloat = 26
        guard w > 44, area.height > h else { return nil }
        let x = min(area.maxX - w, max(area.minX, p.x - w / 2))
        let y = min(area.maxY - h, max(area.minY, p.y - h / 2))
        let side = min(abs(p.x - area.minX), abs(p.x - area.maxX)) < 12
        // At a corner a diagonal arrow can cut both adjacent captions.
        // Slide along the boundary and tether the label to the clipped tip.
        let options = [CGFloat(10), 30, 56, 84].flatMap { gap in
            let horizontal = [CGRect(x: p.x + gap, y: y, width: w, height: h),
                              CGRect(x: p.x - w - gap, y: y, width: w, height: h)]
            let vertical = [CGRect(x: x, y: p.y + gap, width: w, height: h),
                            CGRect(x: x, y: p.y - gap - h, width: w, height: h)]
            return side ? vertical + horizontal : horizontal + vertical
        }
        for (index, rect) in options.enumerated() {
            let padded = rect.insetBy(dx: -4, dy: -3)
            guard area.contains(rect), !labels.contains(where: { padded.intersects($0.rect) }),
                  !dots.contains(where: padded.intersects),
                  Segment(from: line.start, to: line.end, in: padded) == nil else { continue }
            let dx = line.end.x - line.start.x, dy = line.end.y - line.start.y
            let length = hypot(dx, dy)
            let inset: CGFloat = frame.appearance.showArrows && !incoming && length > 18 ? 12 / length : 0
            let point = CGPoint(x: p.x - inset * dx, y: p.y - inset * dy)
            return GraphDepthFrame.Label(id: other, text: title, rect: rect, leader: index >= 4,
                                         exit: .init(incoming: incoming, end: p, point: point))
        }
        return nil
    }

    enum Style { case context, focused, traced }

    func draw(_ line: Segment, in context: GraphicsContext, style: Style = .focused) {
        let a = line.start, b = line.end
        let ink = GraphicsContext.Shading.color(edge.kind.litColor)
        let width: CGFloat = switch style {
        case .context: 1.2
        case .focused: 1.8
        case .traced: 2.4
        }
        let stroke = StrokeStyle(lineWidth: width * frame.appearance.lineWidth, lineCap: .round, dash: edge.kind.graphDash)
        let length = hypot(b.x - a.x, b.y - a.y)
        if edge.from == edge.to {
            context.stroke(Path(ellipseIn: CGRect(x: a.x - 12, y: a.y - 24, width: 24, height: 24)), with: ink, style: stroke)
        } else {
            context.stroke(Path { $0.move(to: a); $0.addLine(to: b) }, with: ink, style: stroke)
            if length > 18 && frame.appearance.showArrows {
                let x = (b.x - a.x) / length, y = (b.y - a.y) / length
                let gap = line.endOutside ? 7 : min(length / 2, max(7, frame.radius(edge.to) + 5))
                let tip = CGPoint(x: b.x - x * gap, y: b.y - y * gap)
                var head = Path()
                let size: CGFloat = style == .context ? 7 : 10
                head.addLines([tip, CGPoint(x: tip.x - size * (x - y / 2), y: tip.y - size * (y + x / 2)),
                               CGPoint(x: tip.x - size * (x + y / 2), y: tip.y - size * (y - x / 2))])
                head.closeSubpath()
                context.fill(head, with: ink)
            }
        }
        guard style == .traced else { return }
        for p in [a, b] {
            let mark = Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            context.fill(mark, with: .color(WorkspaceTheme.rail))
            context.stroke(mark, with: ink, lineWidth: 2.5)
        }
    }
}

struct GraphDepthLinkPreview: View {
    let ink: GraphDepthDrawing
    let link: GraphDepthLink
    let segment: GraphDepthLink.Segment?
    let rects: (first: CGRect, last: CGRect)?
    let keepsSelection: Bool

    init(ink: GraphDepthDrawing, edge: GraphScene.Route, selection: GraphDepthFrame.Label?) {
        self.ink = ink
        link = GraphDepthLink(frame: ink.frame, edge: edge)
        segment = link.segment
        let pane = CGRect(origin: .zero, size: ink.frame.projection.size)
        let source = edge.from == ink.selected
        let original = selection?.rect
        rects = segment?.captions(in: pane, first: source ? original : nil, last: source ? nil : original)
        keepsSelection = original != nil && original == (source ? rects?.first : rects?.last)
    }

    var body: some View {
        let edge = link.edge
        let pane = CGRect(origin: .zero, size: ink.frame.projection.size)
        let from = ink.frame.map.graphTitle(edge.from), to = ink.frame.map.graphTitle(edge.to)
        ZStack(alignment: .topLeading) {
            WorkspaceTheme.canvas.opacity(0.53)
            if let segment {
                Canvas { context, _ in
                    link.draw(segment, in: context, style: .traced)
                    ink.marker(ink.selected, in: context)
                }
                if let rects {
                    if !keepsSelection || ink.selected != edge.from {
                        name(from, at: segment.start, in: rects.first, outside: segment.startOutside)
                    }
                    if edge.from != edge.to && (!keepsSelection || ink.selected != edge.to) {
                        name(to, at: segment.end, in: rects.last, outside: segment.endOutside)
                    }
                } else {
                    let outside = segment.startOutside || segment.endOutside
                    let edge = segment.start.y < pane.midY ? Alignment.bottom : .top
                    caption("\(from) → \(to)", outside: outside)
                        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
                }
            } else {
                caption("\(from) → \(to)", outside: true).padding(10)
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(WorkspaceTheme.text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(from) → \(to)")
        .accessibilityIdentifier("graph-3d-edge-preview")
    }

    private func name(_ title: String, at point: CGPoint, in rect: CGRect, outside: Bool) -> some View {
        let alignment: Alignment = point.x > rect.maxX ? .trailing : point.x < rect.minX ? .leading : .center
        return caption(title, outside: outside)
            .frame(width: rect.width, alignment: alignment)
            .position(x: rect.midX, y: rect.midY)
    }

    private func caption(_ title: String, outside: Bool) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            if outside {
                Text("Outside view").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(WorkspaceTheme.rail, in: RoundedRectangle(cornerRadius: 6))
    }
}
