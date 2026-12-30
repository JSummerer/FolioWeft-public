import AppKit
import FolioWeftCore
import SwiftUI

/// A branch projects only its page. Only Cloud and Map need a dense array
/// in file order for the shared Metal renderer.
final class GraphDepthFrame: Sendable {
    struct Positions {
        var files = GraphFileValues<CGPoint>([], hidden: .zero)
        var items: [Int: CGPoint] = [:]
        subscript(_ id: Int) -> CGPoint {
            files.hasFile(id) ? files[id] : items[id] ?? .zero
        }
    }

    struct Label: Identifiable {
        let id: Int
        let text: String
        let rect: CGRect
        let leader: Bool
        var disclosure = false
        struct Exit {
            let incoming: Bool
            let end: CGPoint
            let point: CGPoint
        }
        var exit: Exit?
        static let disclosureWidth: CGFloat = 24
    }

    struct Hit: Equatable {
        let id: Int
        var disclosure = false
    }

    let map: GraphDepthMap
    let slice: GraphDepthSlice
    let projectionStart = GraphFrameTiming.now
    let projection: GraphDepthProjection
    let points: Positions
    let indices: [Int]
    let overview: GraphFrame?
    let lens: GraphCloudLens?
    let subset: GraphCloudSubset?
    let moving: Bool
    let exploring: Bool
    private let depths: GraphFileValues<Float>
    let landmarks: [Int]
    let outgoing: [GraphScene.Route]
    let arrival: GraphScene.Route?
    private let namesConnections: Bool
    let camera: GraphDepthCamera
    let step: GraphCloudMotion.Step?
    let appearance: GraphAppearance
    private let window: CGRect
    private let seats: [Int: Seat]

    init(map: GraphDepthMap, slice: GraphDepthSlice, camera: GraphDepthCamera, size: CGSize,
         appearance: GraphAppearance, selected: Int? = nil, step: GraphCloudMotion.Step? = nil,
         arrivedFrom: Int? = nil, subset: GraphCloudSubset? = nil, moving: Bool = false,
         exploring: Bool = false) {
        // The new viewpoint can arrive just before its matching request.
        // Never apply old Cloud slots to the full Map during that update.
        let subset = camera.viewpoint == .cloud ? subset : nil
        self.subset = subset
        self.moving = moving
        self.exploring = exploring
        self.step = step
        self.map = map
        self.slice = slice
        self.camera = camera
        self.appearance = appearance
        let window = CGRect(origin: .zero, size: size)
        self.window = window
        let origin = camera.viewpoint == .map ? camera.focus.map { map.items[$0].plane } ?? .zero : .zero
        let projection = GraphDepthProjection(camera: camera, size: size, maximum: slice.maximum,
                                              first: slice.first, origin: origin)
        self.projection = projection
        let bounds = window.insetBy(dx: -16, dy: -16)
        var points = Positions()
        var indices = [Int]()
        let focus: Int?
        if exploring { focus = nil }
        else if let step { focus = step.focus }
        else if let selected, !map.isFolder(selected),
                camera.focus != nil || subset?.scope == .direct(selected) { focus = selected }
        else { focus = camera.focus }
        // Roaming releases the camera pivot, not the selection. Keep the
        // arrows without dimming the world or adding new exit labels.
        namesConnections = focus != nil
        let linked: Int?
        if camera.viewpoint == .cloud, let selected, !map.isFolder(selected) {
            linked = selected
        } else { linked = focus }
        if let step, let from = step.from, let to = step.to, from != to {
            // Only draw an unambiguous indexed connection during travel.
            // Following an incoming link still shows its written direction.
            let edges = map.routes(along: [from, to])
            outgoing = edges.count == 1 ? edges : []
            arrival = nil
        } else if let linked {
            // Reserve arrows for a small, legible set of written links.
            // A larger fan is explored one row at a time in the inspector.
            let written = map.connections(at: linked).outgoing
            outgoing = written.count > 6 ? [] : written.compactMap(map.route)
            if let prior = arrivedFrom, prior != linked, !map.isFolder(prior) {
                let links = map.routes(along: [prior, linked])
                arrival = links.count == 1 && links.first?.from == prior ? links.first : nil
            } else { arrival = nil }
        } else {
            outgoing = []
            arrival = nil
        }
        if slice.overview {
            seats = [:]
            let cloud = camera.viewpoint == .cloud
                ? slice.cloud?.project(camera, size: size, map: map, selected: selected, subset: subset) : nil
            lens = cloud?.lens
            let fileDepths = GraphFileValues(cloud?.depth ?? [], subset: subset, hidden: GraphCloudLens.near)
            depths = fileDepths
            // Above the individual arrow budget, use the shared renderer.
            // It can keep every link at Fit even before the 2D layout
            // itself switches to its largest-vault strategy.
            if map.root > 80 {
                let viewport: GraphViewport
                let centers: [CGPoint]
                if let cloud {
                    viewport = cloud.lens.viewport
                    centers = cloud.centers
                } else {
                    let span = max(1, map.radius)
                    let area = CGRect(x: (origin.x - 1) * span, y: (origin.y - 1) * span,
                                      width: 2 * span, height: 2 * span)
                    let fit = GraphViewport(size: size, bounds: area, zoom: 1, offset: .zero)
                    let zoom = projection.scale / (span * fit.scale)
                    viewport = GraphViewport(size: size, bounds: area, zoom: zoom, offset: camera.pan.offset)
                    centers = map.items.prefix(map.root).map { CGPoint(x: $0.plane.x * span, y: $0.plane.y * span) }
                }
                let frame = GraphFrame(scene: map.scene, centers: centers, viewport: viewport, appearance: appearance,
                                       active: nil, depth: cloud?.depth ?? [], focus: focus,
                                       focusStrength: Float(step?.emphasis ?? 1), subset: subset,
                                       retainHoverDrawing: !moving)
                overview = frame
                points.files = frame.points
                indices = frame.visible
            } else {
                overview = nil
                let files = cloud.map { $0.centers.map($0.lens.viewport.point) } ?? map.scene.nodes.indices.map {
                    projection.point(map.items[$0].plane, level: slice.levels[$0])
                }
                points.files = GraphFileValues(files, subset: subset, hidden: .zero)
                func onScreen(_ id: Int) -> Bool {
                    bounds.contains(points.files[id]) && (fileDepths.isEmpty || fileDepths[id] < GraphCloudLens.near)
                }
                indices = subset?.files.filter(onScreen) ?? files.indices.filter(onScreen)
                // Small clouds paint the files directly on Canvas.
                indices = GraphCloudLens.backToFront(indices, depths: fileDepths)
            }
            if let selected, map.isFolder(selected), selected != map.root {
                if let point = cloud == nil ? projection.point(map.items[selected].plane, level: map.levels[selected]) : cloud?.folder {
                    points.items[selected] = point
                    if bounds.contains(point) { indices.append(selected) }
                }
            }
        } else {
            overview = nil
            lens = nil
            depths = GraphFileValues([], hidden: GraphCloudLens.near)
            let seats = Self.layout(map, slice, projection: projection)
            self.seats = seats
            for id in slice.visible {
                guard let seat = seats[id] else { continue }
                let point = projection.point(seat.plane, level: slice.levels[id])
                points.items[id] = point
                if bounds.contains(point) { indices.append(id) }
            }
        }
        self.points = points
        self.indices = indices
        if let overview {
            var named = [Int]()
            if let step {
                named = step.endpoints
            } else if let focus, !moving {
                named.append(focus)
                if let arrival { named.append(arrival.from) }
                for target in outgoing.map(\.to) + GraphAnnotations.spokes(around: focus, in: overview, includeBusyHub: true)
                    where !named.contains(target) {
                    named.append(target)
                }
            } else if focus == nil && !moving {
                // While steering, the base mesh already draws these hubs.
                // Reserve the extra glows and enlarged hits for reading.
                if let subset { named.append(subset.scope.origin) }
                named += map.scene.hubs.landmarks.prefix(64).filter { $0 != subset?.scope.origin }
                if camera.viewpoint == .cloud, let cloud = slice.cloud {
                    named += cloud.sparse.filter { !named.contains($0) }
                }
            }
            let visibleDepths = depths
            landmarks = named.filter { (visibleDepths.isEmpty ? 0 : visibleDepths[$0]) < GraphCloudLens.near }
        } else {
            landmarks = []
        }
    }

    /// The tips of each branch stay together in reading order. Give a parent
    /// the mean of its children, then separate neighboring names on its level.
    private struct Seat {
        let plane: CGPoint
        let width: CGFloat
        let crowded: Bool
    }

    private static func layout(_ map: GraphDepthMap, _ slice: GraphDepthSlice, projection: GraphDepthProjection) -> [Int: Seat] {
        let width = projection.size.width
        let columns = GraphDepthSlice.capacity(width: width) / 2
        let tree = slice.axis == .tree
        let rows = Dictionary(grouping: slice.visible) { slice.levels[$0] }
        let children = Dictionary(grouping: slice.visible) { map.items[$0].parent }
        var seats = [Int: Seat]()
        for level in rows.keys.sorted(by: >) {
            let ids = rows[level] ?? []
            // Within a comparison, read consecutive steps left to right
            // even if the linked files are in reverse alphabetical order.
            var ordered = tree && !slice.comparing ? ids.sorted { map.items[$0].ordinal < map.items[$1].ordinal } : ids
            let n = CGFloat(ordered.count)
            let crowded = ordered.count > columns
            if crowded && !slice.comparing && (!tree || Set(ids.map { map.items[$0].parent }).count == 1) {
                // Read a shelf from left to right, then the next shelf.
                let top = (ordered.count + 1) / 2
                ordered = ordered.indices.map { ordered[$0 / 2 + ($0.isMultiple(of: 2) ? 0 : top)] }
            }
            let slots = crowded ? ceil(n / 2) : n
            let inset = min(0.36, 1 / slots)
            let gap = min(0.64, 2 * (1 - inset) / max(1, n - 1))
            let span = crowded ? gap : 1 / slots
            let width = max(72, min(226, (width - 112) * span - (crowded ? 17 : 12)))
            var left = -1 + inset
            for (index, id) in ordered.enumerated() {
                let right = 1 - inset - gap * CGFloat(ordered.count - 1 - index)
                var x = (CGFloat(index) - (n - 1) / 2) * gap
                if tree, let kids = children[id], ordered.count > 1 {
                    let xs = kids.compactMap { seats[$0]?.plane.x }
                    if !xs.isEmpty { x = xs.reduce(0, +) / CGFloat(xs.count) }
                }
                x = min(right, max(left, x))
                left = x + gap
                let z: CGFloat
                if crowded { z = index.isMultiple(of: 2) ? -0.8 : 0.8 }
                else if n == 1 { z = level == slice.first ? -0.48 : 0.14 }
                else { z = 0.3 - abs(x) * 0.74 }
                let plane = crowded ? projection.staggered(x: x, z: z) : CGPoint(x: x, y: z)
                seats[id] = Seat(plane: plane, width: width, crowded: crowded)
            }
        }
        return seats
    }

    func inFront(_ id: Int) -> Bool {
        guard lens != nil else { return true }
        return depths.hasFile(id) ? depths[id] < GraphCloudLens.near : points.items[id] != nil
    }

    var hasVisibleFile: Bool {
        indices.contains { !map.isFolder($0) && window.contains(points[$0]) }
    }

    func includes(_ id: Int) -> Bool { subset?.contains(id) ?? true }

    /// Sample visible depth once per walking tick. A single file crossing
    /// the eye should never brake the whole trip. Avoid a full depth sort.
    var neighborhoodScale: Float {
        guard lens != nil, indices.count >= 6 else { return 1 }
        let center = window.insetBy(dx: window.width * 0.18, dy: window.height * 0.18)
        var distances = [Float]()
        for i in stride(from: 0, to: indices.count, by: max(1, (indices.count + 127) / 128)) {
            let id = indices[i]
            if depths.hasFile(id), center.contains(points[id]) { distances.append(1 - depths[id]) }
        }
        guard distances.count >= 4 else { return 1 }
        distances.sort()
        return min(1.5, max(0.12, distances[distances.count / 4]))
    }

    func nearFade(_ id: Int) -> Double {
        depths.hasFile(id) ? Double(GraphCloudLens.nearFade(depths[id], enabled: appearance.cloud.fadeNearby)) : 1
    }

    func radius(_ id: Int) -> CGFloat {
        if map.isFolder(id) { return 7 }
        if let overview { return overview.radius(id) }
        let normal: CGFloat = slice.visible.count < 90 ? 5.8 : 3.2
        let relief = depths.isEmpty ? 1 : CGFloat(GraphCloudLens.relief(depths[id]))
        return min(15, normal * min(1.7, sqrt(camera.pan.zoom)) * relief) * appearance.nodeSize
    }

    // Pointer movement across a settled projection changes the ring much
    // more often than it changes the deliberate title. Keep one resting set.
    @MainActor private var restingLabels: (selected: Int, anchor: Int, labels: [Label])?
    @MainActor private lazy var representativeFiles = representatives()

    @MainActor
    func labels(selected: Int, hovered: Int?, anchor: Int) -> [Label] {
        guard !moving, step == nil else { return [] }
        if slice.overview {
            if hovered == nil, let saved = restingLabels, saved.selected == selected, saved.anchor == anchor {
                return saved.labels
            }
            let labels = overviewLabels(selected: selected, hovered: hovered, anchor: anchor)
            if hovered == nil { restingLabels = (selected, anchor, labels) }
            return labels
        }
        let bounds = window.insetBy(dx: 6, dy: 5)
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        var labels = [Label]()
        // Never reorder the click targets on hover or selection. At an
        // oblique angle a short leader connects an offset name to its node.
        for id in indices {
            guard let seat = seats[id] else { continue }
            let point = points[id]
            let item = map.items[id]
            let name = item.title
            let measured = (name as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
            let folder = map.isFolder(id)
            let countWidth = folder ? (item.fileCount as NSString).size(withAttributes: [.font: font]).width : 0
            let desired = max(measured, countWidth) + (folder ? 74 : 47)
            let width = min(window.width * 0.65, seat.width, max(92, desired))
            let room = projection.band > 112
            let twoLines = !folder && desired > width
            let height: CGFloat = folder && room ? 48 : twoLines ? (projection.band < 102 ? 36 : 40) : 32
            let x = min(bounds.maxX - width, max(bounds.minX, point.x - width / 2))
            let y = min(bounds.maxY - height, max(bounds.minY, point.y - height / 2))
            let base = CGRect(x: x, y: y, width: width, height: height)
            let offsets: [CGFloat] = seat.crowded && camera.viewpoint == .side
                ? [seat.plane.y < 0 ? -height / 2 - 8 : height / 2 + 8, 0] : [0]
            var options = offsets.map { base.offsetBy(dx: 0, dy: $0) }
            for sign: CGFloat in [-1, 1] {
                options.append(base.offsetBy(dx: 0, dy: sign * (height + 7)))
                options.append(base.offsetBy(dx: sign * (width / 2 + 14), dy: 0))
            }
            if let box = options.first(where: { rect in
                bounds.contains(rect) && !labels.contains { $0.rect.insetBy(dx: -5, dy: -4).intersects(rect) }
                    && !indices.contains { $0 != id && rect.insetBy(dx: -2, dy: -2).contains(points[$0]) }
            }) {
                let enter = folder && id != slice.folder && !slice.comparing
                labels.append(Label(id: id, text: name, rect: box, leader: !box.contains(point), disclosure: enter))
            }
        }
        return labels
    }

    @MainActor
    private func overviewLabels(selected: Int, hovered: Int?, anchor: Int) -> [Label] {
        let maximum = min(24, max(6, Int(window.width * window.height / 42_000)))
        let small = indices.count <= min(maximum, 30)
        var candidates = small ? indices : [anchor]
        if !small && appearance.showHubLabels { candidates += landmarks }
        candidates.append(selected)
        if !small && indices.count <= 120 {
            candidates += indices
        } else if (exploring || camera.focus == nil) && (camera.pan.zoom > 2 * appearance.labelThreshold
                   || ((exploring || subset != nil || landmarks.isEmpty) && appearance.showHubLabels)) {
            candidates += representativeFiles
        }
        if let hovered { candidates.append(hovered) }
        let bounds = window.insetBy(dx: 5, dy: 5)
        var seen = Set<Int>(), labels = [Label]()
        let protected = indices.count <= 240 ? indices : ([anchor] + landmarks).filter(inFront)
        let dots = protected.map { id in
            let r = radius(id) + 4
            return CGRect(x: points[id].x - r, y: points[id].y - r, width: 2 * r, height: 2 * r)
        }
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let links = namesConnections ? outgoing + [arrival].compactMap { $0 } : []
        let lines = links.compactMap { GraphDepthLink(frame: self, edge: $0).segment }
        if lens != nil {
            for edge in links {
                let incoming = edge.id == arrival?.id
                guard !seen.contains(incoming ? edge.from : edge.to),
                      let exit = GraphDepthLink(frame: self, edge: edge)
                    .exitLabel(incoming: incoming, in: bounds, font: font, avoiding: labels, dots: dots) else { continue }
                seen.insert(exit.id)
                labels.append(exit)
            }
        }
        for id in candidates where seen.insert(id).inserted {
            guard id != map.root, inFront(id), labels.count < maximum || id == selected || id == hovered else { continue }
            let point = points[id]
            guard bounds.contains(point) else { continue }
            let name = map.graphTitle(id)
            let measured = (String(name.prefix(96)) as NSString).size(withAttributes: [.font: font])
            let width = min(205, window.width * 0.48, ceil(measured.width) + 15)
            let gap = max(10, radius(id) + 6)
            let x = point.x, y = point.y
            let above = CGRect(x: x - width / 2, y: y - gap - 22, width: width, height: 22)
            let below = CGRect(x: x - width / 2, y: y + gap, width: width, height: 22)
            let left = CGRect(x: x - gap - width, y: y - 11, width: width, height: 22)
            let right = CGRect(x: x + gap, y: y - 11, width: width, height: 22)
            var options = x < bounds.midX ? [left, right, below, above] : [right, left, below, above]
            let pinned = lens != nil && camera.focus == id
            if pinned { options = [below, above, left, right] }
            if small || id == selected || (namesConnections && outgoing.contains(where: { $0.to == id })) {
                for offset: CGFloat in [26, -26, 50, -50] {
                    options.append(left.offsetBy(dx: 0, dy: offset))
                    options.append(right.offsetBy(dx: 0, dy: offset))
                }
            }
            func available(_ box: CGRect) -> Bool {
                bounds.contains(box) && !labels.contains { $0.rect.insetBy(dx: -4, dy: -3).intersects(box) }
            }
            let clear = options.indices.filter { index in
                let box = options[index]
                guard available(box), !dots.contains(where: box.intersects) else { return false }
                return !lines.contains { line in
                    GraphDepthLink.Segment(from: line.start, to: line.end, in: box) != nil
                }
            }
            // Selection may add fallbacks, but must not move a label
            // under the pointer between the first and second clicks.
            let best = clear.prefix(while: { $0 < 4 }).min { a, b in
                guard !pinned, let density = overview?.density else { return false }
                return density.covered(by: options[a]) < density.covered(by: options[b])
            } ?? clear.first
            if let index = best ?? (id == selected ? options.firstIndex(where: available) : nil) {
                labels.append(Label(id: id, text: name, rect: options[index], leader: index >= 4))
            }
        }
        return labels
    }

    /// On a manual zoom spread the new labels across the visible area.
    /// Taking the first few files in index order named only one branch.
    private func representatives() -> [Int] {
        let columns = max(1, Int((window.width / 230).rounded()))
        let rows = max(1, Int((window.height / 172).rounded()))
        var best = Array<Int?>(repeating: nil, count: columns * rows)
        for id in indices where !map.isFolder(id) && window.contains(points[id]) {
            let p = points[id]
            let i = min(columns - 1, Int(p.x * CGFloat(columns) / window.width))
            let j = min(rows - 1, Int(p.y * CGFloat(rows) / window.height))
            let slot = i + columns * j
            if let previous = best[slot], map.scene.neighbors[previous].count >= map.scene.neighbors[id].count { continue }
            best[slot] = id
        }
        // Give the middle of the visible neighborhood a name before
        // spending the rest of the label budget along the margins.
        func distance(_ id: Int) -> CGFloat {
            let p = points[id]
            return hypot((p.x - window.midX) / window.width, (p.y - window.midY) / window.height)
        }
        return best.compactMap { $0 }.sorted { distance($0) < distance($1) }
    }

    /// Annotation precedence. In Cloud the solid glyphs have their own depth order.
    func overlayTargets(selected: Int, hovered: Int?, anchor: Int) -> [Int] {
        guard overview != nil else { return [] }
        var front = [Int]()
        for id in [hovered, selected, anchor].compactMap({ $0 })
            where id != map.root && inFront(id) && !front.contains(id) {
            front.append(id)
        }
        return front + landmarks.filter { !front.contains($0) }
    }

    func hit(_ point: CGPoint, labels: [Label], overlays: [Int]? = nil) -> Hit? {
        if let label = labels.first(where: { $0.rect.contains(point) }) {
            let enter = label.disclosure && point.x >= label.rect.maxX - Label.disclosureWidth
            return Hit(id: label.id, disclosure: enter)
        }
        let overlay = (overlays ?? landmarks).first { id in
            hypot(points[id].x - point.x, points[id].y - point.y) <= max(3, radius(id))
        }
        if let overlay, lens == nil || map.isFolder(overlay) { return Hit(id: overlay) }
        // The clipped end of a named link is the same target as its title.
        for label in labels {
            if let end = label.exit?.point, hypot(point.x - end.x, point.y - end.y) < 11 {
                return Hit(id: label.id)
            }
        }
        // Empty space is the common case when orbiting. Reject points
        // outside even the largest Cloud glyph before computing its radius.
        let reach = max(11, 15 * appearance.nodeSize + 3)
        var best: CGFloat = lens == nil ? .infinity : (reach * reach).nextUp
        var match: Int?
        var front: Int?
        var frontDepth = -Float.infinity
        for id in indices {
            let dx = points[id].x - point.x, dy = points[id].y - point.y
            let distance = dx * dx + dy * dy
            guard distance < best || (lens != nil && distance <= reach * reach) else { continue }
            let r = radius(id)
            // A covered pixel belongs to the nearest file, even if a more
            // distant hub has its center closer to the pointer. Use the
            // generous click margin only when no marker covers the pixel.
            if lens != nil, depths.hasFile(id), depths[id] >= frontDepth {
                let diamond = map.scene.markers[id].kind == .source
                if diamond ? abs(dx) + abs(dy) <= r * (overview == nil ? 1.25 : 1) : distance <= r * r {
                    front = id
                    frontDepth = depths[id]
                }
            }
            let target = max(indices.count > 250 ? 5 : 11, r + 3)
            if distance < best && distance <= target * target { best = distance; match = id }
        }
        return (front ?? overlay ?? match).map { Hit(id: $0) }
    }
}
