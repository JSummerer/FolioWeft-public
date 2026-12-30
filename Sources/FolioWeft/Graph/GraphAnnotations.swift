import FolioWeftCore
import SwiftUI

/// Where labels and page badges sat in the last frame. While the graph moves they
/// keep that side as long as there is room, so that they don't flicker.
struct GraphPlacement {
    fileprivate(set) var labels: [VaultPath: GraphAnnotations.NodeAnnotation.Side] = [:]
    /// The position along the link.
    fileprivate(set) var badges: [IndexedEdge: Int] = [:]
    fileprivate var scene: UUID?
    fileprivate var viewport: GraphViewport?
    fileprivate var landmarks: [Int] = []
    fileprivate var held = false
}

struct GraphAnnotations {
    let nodes: [NodeAnnotation]
    let pages: [GraphScene.Link]
    let badges: [Int: CGRect]
    let placement: GraphPlacement
    private let revealedInteractive: Bool

    init(frame: GraphFrame, active: VaultPath?, found: VaultPath?, hovered: VaultPath?,
         revealNeighbors: Bool = true, revealedInteractive: Bool = true,
         avoiding hint: CGRect? = nil, selectionCard: CGRect? = nil,
         movingNode: Bool = false, after last: GraphPlacement = .init()) {
        self.revealedInteractive = revealedInteractive
        let scene = frame.scene
        let pane = CGRect(origin: .zero, size: frame.viewport.size)
        let underPointer = hovered.flatMap(scene.index)
        let inspection = frame.trail?.tip ?? (revealNeighbors ? underPointer : nil)
        let neighbors = !frame.detail ? inspection.map { Self.spokes(around: $0, in: frame) } ?? [] : []
        var priority = [frame.trail?.tip, frame.scan?.anchor, frame.scan?.overlap?.second, found.flatMap(scene.index),
                        active.flatMap(scene.index)].compactMap { $0 }
        if let trail = frame.trail {
            priority += trail.steps.reversed().lazy.map(\.node).filter { pane.contains(frame.points[$0]) }.prefix(12)
        } else if scene.anchorIndex == nil {
            priority += frame.trace.filter { pane.contains(frame.points[$0]) }.sorted().prefix(12)
        }
        if let scan = frame.scan, scan.indices.count <= 8 {
            priority += scan.indices.sorted()
        }
        if frame.trail?.tip != nil { priority += neighbors }
        // A dragged hub crossing a spacing boundary should not exchange
        // names with unrelated hubs every frame. Reconsider them on reframe.
        let hold = (movingNode || last.held) && last.scene == scene.id && last.viewport == frame.viewport
            && frame.appearance.showHubLabels && !last.landmarks.isEmpty
        let hubs = hold ? last.landmarks : Self.landmarks(in: frame, pane: pane)
        priority += hubs
        let fixed = Set(priority)
        // The layout and label budget of a resting map must be independent
        // of a passing pointer. Only add temporary names in the space left.
        let extra = [underPointer].compactMap { $0 } + neighbors
        var indices: [Int]
        var temporary = Set<Int>()
        if frame.detail {
            indices = frame.visible
        } else {
            // Labels are a small overlay, even on a very large graph. Never build
            // an accessibility view for every dot at fit.
            indices = fixed.filter { pane.contains(frame.points[$0]) }.sorted()
            if frame.viewport.scale * GraphScene.overviewSpacing >= 38 * frame.appearance.labelThreshold {
                indices += frame.visible.lazy.filter {
                    !fixed.contains($0) && pane.contains(frame.points[$0]) && frame.labelOpacity($0) > 0
                }.prefix(96)
            }
            let ordinary = Set(indices)
            for index in extra where !ordinary.contains(index) && pane.contains(frame.points[index]) {
                if temporary.insert(index).inserted { indices.append(index) }
            }
        }
        let candidates = indices.map { index in
            let node = scene.nodes[index]
            let normal = fixed.contains(index) ? 1 : (temporary.contains(index) ? 0 : frame.labelOpacity(index))
            let inspecting = revealNeighbors && extra.contains(index)
            let revealed = normal == 0 && inspecting
            var item = NodeAnnotation(index: index, node: node, center: frame.points[index], diameter: frame.radius(index) * 2,
                                      viewport: frame.viewport,
                                      arrowLength: frame.detail && frame.appearance.showArrows ? frame.viewport.arrowLength : 0,
                                      qualifier: scene.qualifiers[node.id], active: node.id == active,
                                      labelOpacity: inspecting ? 1 : normal,
                                      landmark: hubs.contains(index) || frame.scan?.anchor == index || frame.scan?.overlap?.second == index)
            item.revealed = revealed
            return item
        }
        let anchors = frame.detail ? candidates : candidates.filter { fixed.contains($0.index) }
        var markers = anchors.map(\.markerFrame)
        if let selectionCard { markers.append(selectionCard) }
        // A zoom can expose individual dots while there are still too many
        // links for curves. Keep words off those targets, including files
        // without labels. At Fit the landmarks take priority over tiny dots.
        if !frame.detail && frame.visible.count <= 1_024
            && frame.viewport.scale * GraphScene.overviewSpacing >= 38 * frame.appearance.labelThreshold {
            for index in frame.visible where !fixed.contains(index) {
                let point = frame.points[index], r = frame.radius(index) + 2
                markers.append(CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
            }
        }
        let labels = anchors.filter { $0.showsLabel && !$0.revealed }.map(\.labelFrame)
        var placement = GraphPlacement(scene: scene.id, viewport: frame.viewport, landmarks: hubs, held: hold)
        // In Trace a page on the canvas is a possible next step. Pages
        // already taken can be opened from their chips in the footer.
        let citations = frame.citations.filter { link in
            if let trail = frame.trail { return trail.destination(via: link.id, in: scene) != nil }
            // At vault scale a page number without either endpoint has no
            // context. Keep the active and selected sources, then restore
            // other page controls as the map opens up.
            guard scene.canScan, frame.visible.count > 600,
                  frame.viewport.scale * GraphScene.overviewSpacing < 40 else { return true }
            let from = link.index.from, to = link.index.to
            return from == active || to == active || from == found || to == found
                || frame.scan?.anchor == scene.index(of: from) || frame.scan?.anchor == scene.index(of: to)
        }
        let badges = Self.placeBadges(citations, in: frame.viewport, markers: markers + [hint].compactMap { $0 }, labels: labels,
                                      last: last.badges, now: &placement.badges)
        self.badges = badges
        pages = citations.filter { badges[$0.id] != nil }
        nodes = Self.placeLabels(candidates, avoiding: markers + badges.values, hint: hint, frame: frame,
                                 priority: priority, hovered: hovered, last: last.labels)
        for item in nodes where item.showsLabel && !item.revealed { placement.labels[item.id] = item.side }
        self.placement = placement
    }

    /// Keep a few real titles on the map even at Fit. Pick them independently
    /// of the mouse so that crossing a cluster doesn't reshuffle the names.
    private static func landmarks(in frame: GraphFrame, pane: CGRect) -> [Int] {
        guard frame.appearance.showHubLabels, !frame.scene.hubs.landmarks.isEmpty else { return [] }
        let limit = min(22, max(3, Int(pane.width * pane.height / 44_000)))
        var chosen: [Int] = []
        for index in frame.scene.hubs.landmarks {
            let point = frame.points[index]
            guard pane.contains(point), frame.isThere(index) else { continue }
            if chosen.contains(where: {
                let other = frame.points[$0]
                return abs(other.x - point.x) < 118 && abs(other.y - point.y) < 79
            }) { continue }
            chosen.append(index)
            if chosen.count == limit { break }
        }
        return chosen
    }

    /// Name a small fork. Avoid an arbitrary changing sample of names at a
    /// busy hub. A deliberate Trace still gets one choice per direction.
    /// Use the already deduplicated springs, so many citations do not dominate.
    static func spokes(around focus: Int, in frame: GraphFrame, includeBusyHub: Bool = false) -> [Int] {
        let center = frame.points[focus]
        let window = CGRect(origin: .zero, size: frame.viewport.size)
        let neighbors = frame.scene.neighbors[focus]
        if neighbors.count <= 8 {
            return neighbors.filter { frame.subset?.contains($0) != false && window.contains(frame.points[$0]) }
        }
        guard includeBusyHub || frame.trail?.tip == focus else { return [] }
        var directions = Array<(index: Int, weight: CGFloat)?>(repeating: nil, count: 8)
        for other in neighbors where frame.subset?.contains(other) != false {
            let point = frame.points[other]
            guard window.contains(point) else { continue }
            let x = point.x - center.x, y = point.y - center.y
            let distance = hypot(x, y)
            guard distance > 36 else { continue }
            let sector = (Int((atan2(y, x) * 4 / .pi).rounded()) + 8) % 8
            let weight = distance + (GraphNodeKind(frame.scene.nodes[other].index) == .note ? 0 : 48)
            if weight > directions[sector]?.weight ?? 0 { directions[sector] = (other, weight) }
        }
        return directions.compactMap { $0?.index }
    }

    func hit(at point: CGPoint, in frame: GraphFrame, includingCurves: Bool = false) -> GraphHit {
        if let page = pages.first(where: { badges[$0.id]?.contains(point) == true && frame.isThere($0) }) { return .citation(page.id) }
        // Only a step number actually on screen owns the larger target.
        // At vault scale there can be other files just a few points away.
        if let trail = frame.trail {
            var nearest: (step: Int, index: Int)?
            for item in nodes where hypot(item.center.x - point.x, item.center.y - point.y) <= 9 {
                guard let step = trail.visited[item.index], frame.isThere(item.index),
                      step > (nearest?.step ?? -1) else { continue }
                nearest = (step, item.index)
            }
            if let nearest { return .node(nearest.index) }
        }
        // A visible overview label can lie over tiny, unrelated dots. Its
        // actual words, not the reserved rectangle, own that click.
        if frame.detail, let index = frame.nearestNode(to: point) { return .node(index) }
        if let label = nodes.first(where: {
            $0.labelOpacity >= 0.35 && (!$0.revealed || revealedInteractive)
                && $0.labelFrame.contains(point) && $0.textFrame.contains(point)
        }),
           frame.isThere(label.index) { return .node(label.index) }
        if !frame.detail, let hub = nodes.first(where: {
            $0.landmark && frame.isThere($0.index)
                && hypot($0.center.x - point.x, $0.center.y - point.y) <= max(3, $0.diameter / 2)
        }) { return .node(hub.index) }
        if !frame.detail, let index = frame.nearestNode(to: point) {
            // Near a tiny unrelated dot prefer a visibly highlighted line.
            // A direct hit on the glyph itself still belongs to that file.
            if let trail = frame.trail, !trail.accepts(index),
               hypot(point.x - frame.points[index].x, point.y - frame.points[index].y) > frame.radius(index) + 1,
               let link = frame.connection(at: point) { return link }
            return .node(index)
        }
        if frame.trail?.tip != nil { return frame.connection(at: point) ?? .background }
        // Resolve paths only at press time. The layout may move under a stationary pointer.
        if includingCurves, frame.detail, let link = GraphScene.Link.citation(at: point, among: frame.citations.filter(frame.isThere)) {
            return .citation(link.id)
        }
        return .background
    }

    struct NodeAnnotation: Identifiable {
        let index: Int
        let node: GraphScene.Node
        let center: CGPoint
        let diameter: CGFloat
        let landmark: Bool
        var revealed = false
        let fontSize: CGFloat
        let labelWidth: CGFloat
        let labelHeight: CGFloat
        let fileTitle: String?
        let subtitle: String?
        var labelOpacity: Double
        var showsLabel: Bool { labelOpacity > 0 }
        let labelX: CGFloat
        var side = Side.below
        enum Side { case above, below, left, right, aboveLeft, aboveRight, belowLeft, belowRight }
        let arrowLength: CGFloat
        var spacing: CGFloat { max(1, diameter / 2 + 4 + arrowLength - markerHeight / 2) }
        var id: VaultPath { node.id }
        var halo: CGFloat { diameter + 10 }
        var markerWidth: CGFloat { max(26, halo) }
        var markerHeight: CGFloat { max(23, halo) }

        init(index: Int, node: GraphScene.Node, center: CGPoint, diameter: CGFloat, viewport: GraphViewport,
             arrowLength: CGFloat, qualifier: String?, active: Bool, labelOpacity: Double, landmark: Bool = false) {
            self.index = index
            self.node = node
            self.landmark = landmark
            self.center = center
            self.labelOpacity = labelOpacity
            self.arrowLength = arrowLength
            self.diameter = diameter
            let scale = viewport.scale
            fontSize = min(max(12 * scale, landmark ? 12 : 11.5), 14)
            let maximum: CGFloat = 192
            var width = max(GraphScene.labelWidth * scale, landmark ? 132 : 98)
            var height = ceil(fontSize * 2.6)
            // Keep a single word together when it fits within the existing
            // label budget. Use the same width for placement and click targets.
            if width < maximum, labelOpacity > 0, !node.index.isPassage {
                // Long, unbroken URLs do not need measuring past the label.
                let name = node.index.graphLabel.prefix(96)
                let singleWord = !name.contains(where: \.isWhitespace)
                let simpleHub = landmark && qualifier == nil
                if simpleHub || singleWord {
                    let font = NSFont.systemFont(ofSize: fontSize, weight: landmark ? .bold : .medium)
                    let size = (String(name) as NSString).size(withAttributes: [.font: font])
                    if singleWord { width = max(width, ceil(size.width)) }
                    // A short hub title needs just its text, the background
                    // (4 × 2 pt on each side) and a point for rounding.
                    if simpleHub, size.width + 2 <= width, name.count < 96, !name.contains(where: \.isNewline) {
                        width = min(width, ceil(size.width) + 10)
                        height = min(height, ceil(size.height) + 6)
                    }
                }
            }
            labelWidth = min(width, maximum)
            labelX = max(0, min(center.x - labelWidth / 2, viewport.size.width - labelWidth))
            let filename = (node.id.name as NSString).deletingPathExtension
            fileTitle = node.index.isPassage && filename != node.index.graphLabel ? filename : nil
            subtitle = qualifier ?? (active ? fileTitle : nil)
            labelHeight = height + (subtitle == nil ? 0 : 14)
        }

        var markerFrame: CGRect {
            CGRect(x: center.x - markerWidth / 2, y: center.y - markerHeight / 2,
                   width: markerWidth, height: markerHeight)
        }

        var alignment: Alignment {
            switch side {
            case .below: .top
            case .above: .bottom
            case .left: .trailing
            case .right: .leading
            case .aboveLeft: .bottomTrailing
            case .aboveRight: .bottomLeading
            case .belowLeft: .topTrailing
            case .belowRight: .topLeading
            }
        }

        /// The words as drawn. The label keeps room for longer ones, and a link can run through it.
        var textFrame: CGRect {
            func measure(_ text: String, size: CGFloat, weight: NSFont.Weight) -> (width: CGFloat, height: CGFloat, line: CGFloat) {
                let font = NSFont.systemFont(ofSize: size, weight: weight)
                let bounds = (text as NSString).boundingRect(with: CGSize(width: labelWidth, height: .greatestFiniteMagnitude),
                                                             options: .usesLineFragmentOrigin, attributes: [.font: font])
                return (bounds.width, bounds.height, NSLayoutManager().defaultLineHeight(for: font))
            }
            let title = measure(node.index.graphLabel, size: fontSize, weight: landmark ? .bold : .medium)
            var size = CGSize(width: title.width, height: min(title.height, title.line * 2))
            if let subtitle {
                let second = measure(subtitle, size: 10.5, weight: .medium)
                size = CGSize(width: max(size.width, second.height > second.line * 1.5 ? labelWidth : second.width),
                              height: size.height + 1 + second.line)
            }
            return aligned(CGSize(width: size.width + 4, height: size.height + 2))
        }

        /// Both the drawn text and the clickable words use the chosen side.
        func aligned(_ measured: CGSize) -> CGRect {
            let area = labelFrame
            let size = CGSize(width: min(area.width, measured.width), height: min(area.height, measured.height))
            let x: CGFloat = switch side {
            case .above, .below: area.midX - size.width / 2
            case .left, .aboveLeft, .belowLeft: area.maxX - size.width
            case .right, .aboveRight, .belowRight: area.minX
            }
            let y: CGFloat = switch side {
            case .below, .belowLeft, .belowRight: area.minY
            case .above, .aboveLeft, .aboveRight: area.maxY - size.height
            case .left, .right: area.midY - size.height / 2
            }
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }

        var labelFrame: CGRect {
            let vertical = markerHeight / 2 + spacing
            let horizontal = markerWidth / 2 + spacing
            var rect = CGRect(x: labelX, y: center.y + vertical, width: labelWidth, height: labelHeight)
            switch side {
            case .below, .above: break
            case .left, .aboveLeft, .belowLeft: rect.origin.x = center.x - horizontal - labelWidth
            case .right, .aboveRight, .belowRight: rect.origin.x = center.x + horizontal
            }
            switch side {
            case .below, .belowLeft, .belowRight: break
            case .above, .aboveLeft, .aboveRight: rect.origin.y = center.y - vertical - labelHeight
            case .left, .right: rect.origin.y = center.y - labelHeight / 2
            }
            return rect
        }
    }

    private static func placeBadges(_ links: [GraphScene.Link], in viewport: GraphViewport,
                                    markers: [CGRect], labels: [CGRect],
                                    last: [IndexedEdge: Int], now: inout [IndexedEdge: Int]) -> [Int: CGRect] {
        var occupied = markers
        var badges: [Int: CGRect] = [:]
        let viewBounds = CGRect(origin: .zero, size: viewport.size)
        for link in links {
            guard let page = link.index.page else { continue }
            let width = CGFloat(String(page).count * 8 + 34)
            let candidates: [CGFloat] = [0.50, 0.60, 0.40, 0.69, 0.31, 0.76, 0.24]
            var frames = candidates.map { fraction in
                let center = link.point(at: fraction)
                return CGRect(x: center.x - width / 2, y: center.y - 12, width: width, height: 24)
            }
            guard let middle = frames.first, frames.contains(where: { $0.intersects(viewBounds) }) else { continue }
            // Closely spaced page citations need separate hit areas at fit.
            // Keep the leader short and never place a button outside the pane.
            frames += [middle.offsetBy(dx: width, dy: 0), middle.offsetBy(dx: -width, dy: 0),
                       middle.offsetBy(dx: 0, dy: 24), middle.offsetBy(dx: 0, dy: -24)]
            // A badge beside its link always looks for a way back onto it.
            var order = Array(frames.indices)
            if let kept = last[link.index], kept < candidates.count { order.insert(order.remove(at: kept), at: 0) }
            // A label can move above its node if a short edge has no free space below it.
            let clear = order.filter { index in
                viewBounds.contains(frames[index]) && !occupied.contains { $0.intersects(frames[index]) }
            }
            guard let choice = clear.first(where: { index in !labels.contains { $0.intersects(frames[index]) } })
                ?? clear.first else { continue }
            now[link.index] = choice
            badges[link.id] = frames[choice]
            occupied.append(frames[choice])
        }
        return badges
    }

    private static func placeLabels(_ candidates: [NodeAnnotation], avoiding occupied: [CGRect], hint: CGRect?,
                                    frame: GraphFrame, priority: [Int], hovered: VaultPath?,
                                    last: [VaultPath: NodeAnnotation.Side]) -> [NodeAnnotation] {
        var used = occupied
        var result = candidates
        let pane = CGRect(origin: .zero, size: frame.viewport.size)
        var walk = frame.walkedPath
        // Leave the links from the active note or trace endpoint clear even
        // before hover. At a large hub spokes can fill every direction.
        if !frame.detail, let root = priority.first, frame.scene.neighbors[root].count <= 8 {
            for other in frame.scene.neighbors[root] {
                walk.move(to: frame.points[root])
                walk.addLine(to: frame.points[other])
            }
        }
        let walkBounds = walk.boundingRect.insetBy(dx: -2, dy: -2)
        let focus = priority.first.map { frame.points[$0] }
        // Lay out high-priority labels first without changing the order of the buttons.
        // Keep all labels on their side when possible, including during hover.
        let preferred = priority.compactMap { target in candidates.firstIndex { $0.index == target } }
        let others = candidates.indices.filter { !preferred.contains($0) && !candidates[$0].revealed }
        let extra = candidates.indices.filter { candidates[$0].revealed }
        let order = preferred + others.filter { last[candidates[$0].id] != nil }
            + others.filter { last[candidates[$0].id] == nil } + extra
        var placed = Set<Int>()
        for index in order where placed.insert(index).inserted {
            var item = candidates[index]
            // Reserve the pointer's target before laying out its newly revealed
            // neighbors. Existing landmarks were placed first and stay still.
            if item.revealed && item.id == hovered { used.append(item.markerFrame) }
            guard item.showsLabel, pane.contains(item.center) else {
                result[index].labelOpacity = 0
                continue
            }
            // Keep labels clear of converging links. On a small graph an edge
            // node can still be named to its side if both vertical slots are full.
            // Orient landmarks relative to the map's origin. Panning,
            // opening a distant file or expanding Fit shouldn't reverse them.
            let above = item.landmark && !frame.detail && frame.scene.usesOverviewLayout
                ? frame.centers[item.index].y < 0
                : focus.map { item.center.y < $0.y } ?? false
            var sides: [NodeAnnotation.Side] = above ? [.above, .below] : [.below, .above]
            if frame.scene.isSmall || preferred.contains(index) || item.revealed {
                sides += item.center.x < pane.midX ? [.right, .left] : [.left, .right]
            }
            if !frame.detail && (preferred.contains(index) || item.revealed) {
                sides += [.belowRight, .belowLeft, .aboveRight, .aboveLeft]
            }
            if item.landmark, let density = frame.density {
                // A few hundred files can be directly above the landmark.
                // Prefer a quieter side without moving an established label.
                let choices = sides.map { side in
                    var candidate = item
                    candidate.side = side
                    return (side, density.covered(by: candidate.labelFrame))
                }
                sides = choices.sorted { $0.1 < $1.1 }.map { $0.0 }
            }
            if let kept = last[item.id].flatMap(sides.firstIndex) { sides.insert(sides.remove(at: kept), at: 0) }
            var fallback: NodeAnnotation?
            for side in sides {
                item.side = side
                let box = item.labelFrame
                guard pane.contains(box), hint?.intersects(box) != true else { continue }
                if fallback == nil && preferred.first == index { fallback = item }
                guard !used.contains(where: { $0.intersects(box) }) else { continue }
                // lineIntersection can return a nonempty Path wrapper with
                // no elements. A real line has non-null, possibly flat bounds.
                if walkBounds.intersects(box),
                   !walk.lineIntersection(Path(box.insetBy(dx: -2, dy: -2))).boundingRect.isNull {
                    // Keep the walk visible. For a numbered step a readable
                    // name across a line is still better than losing its name.
                    if frame.trace.contains(item.index) || preferred.contains(index) && fallback == nil { fallback = item }
                    continue
                }
                fallback = item
                break
            }
            if let label = fallback {
                result[index] = label
                used.append(label.labelFrame)
            } else {
                result[index].labelOpacity = 0
            }
        }
        return result
    }
}
