import FolioWeftCore
import SwiftUI

// Screen-space drawing shared by the Metal surface and Canvas fallback.
// The projection and hit testing live in GraphFrame.
@MainActor
extension GraphFrame {
    // Draw the visible lines first, followed by markers and any scan rings.
    // Keep that one drawing with the projection that owns its coordinates.
    // A zoom, resize, drag or layout tick gets a different GraphFrame.
    struct Background {
        let inks: [GraphInk]
        let firstMarker: Int
        let lineSlots: [Int]
        let tints: [SIMD4<Float>]
        let palette: [SIMD4<Float>]
        let groups: [Int?]
    }

    private func changes(hovered: Int?, previous: Int?) -> [GraphScene.Route] {
        // A walk offers only direct continuations at its tip. Its earlier
        // steps can include a single chosen edge of several parallel links.
        // In both cases keep the original drawing order, including crossings.
        if let trail, let tip = trail.tip {
            return trail.edges.union(scene.incidentEdges(at: tip)).sorted().map { scene.routes[$0] }
        }
        let overlap = scan?.overlap
        let roots = [hovered, previous, overlap?.first, overlap?.second].compactMap { $0 }
        guard let first = roots.first else { return [] }
        let fan = scene.incidentEdges(at: first)
        if roots.count == 1 { return fan.map { scene.routes[$0] } }
        var ids = Set(fan)
        for root in roots.dropFirst() { ids.formUnion(scene.incidentEdges(at: root)) }
        return ids.sorted().map { scene.routes[$0] }
    }

    /// - Parameter strength: How far the emphasis around `hovered` has faded in.
    func ink(hovered: Int?, strength: CGFloat = 1, previous: Int? = nil, residual: CGFloat = 0,
             colors: GraphPalette, environment: EnvironmentValues) -> [GraphInk] {
        drawing(hovered: hovered, strength: strength, previous: previous, residual: residual,
                colors: colors, environment: environment, cache: nil).inks
    }

    func drawing(hovered: Int?, strength: CGFloat, previous: Int?, residual: CGFloat,
                 colors: GraphPalette, environment: EnvironmentValues, cache: GraphMeshCache?) -> GraphDrawing {
        let strength = Float(strength), residual = Float(residual)
        let paint = GraphPaint(self, colors: colors, environment: environment)
        let palette = paint.palette
        func tint(_ index: Int) -> SIMD4<Float> { paint.tint(index, in: scene) }
        if let background, background.palette != palette || background.groups != colors.matches {
            self.background = nil
        }
        // Only a complete, ID-ordered route array can be indexed by edge ID.
        let indexed = scene.canScan && !detail && scene.routes.count == scene.edges.count
        let reusable = indexed && trail == nil && scan?.overlap == nil && trace.isEmpty && !growing
        let cache = indexed && scene.usesOverviewLayout && (trail != nil || trace.isEmpty) ? cache : nil
        var mesh = cache?.matching(scene, palette: palette, groups: colors.matches)
        let base = cache == nil ? background : nil
        if let base, hovered == nil && previous == nil { return GraphDrawing(inks: base.inks) }
        let plain = reusable && base == nil && hovered == nil && previous == nil
        let tints = mesh?.tints ?? base?.tints ?? ((paint.shaded && subset == nil) || cache != nil ? scene.markers.indices.map(tint) : [])
        let spacing = paint.weights.z
        let window = CGRect(origin: .zero, size: viewport.size).insetBy(dx: -3, dy: -3)
        var strokes: [GraphInk] = []
        if cache == nil {
            strokes.reserveCapacity(base?.inks.count ?? (visible.count + visibleRings.count + min(scene.routes.count, visible.count * 5)))
        }
        let active = hovered ?? -1, fading = previous ?? -1
        let incomingLight = strength * Float(self.emphasis(at: hovered))
        let outgoingLight = residual * Float(self.emphasis(at: previous))
        func smallFan(_ index: Int?) -> Int {
            guard let index, highlightedNeighborCount(at: index) <= 16 else { return -1 }
            return index
        }
        let specific = smallFan(hovered), outgoing = smallFan(previous)

        func material(_ route: GraphScene.Route) -> GraphMesh.Item {
            paint.material(route, in: scene, tints: tints)
        }

        if let cache, mesh == nil {
            let built = GraphMesh(scene: scene, palette: palette, groups: colors.matches, tints: tints, line: material)
            cache.install(built)
            mesh = built
        }
        if let cache, let full = mesh, let subset { mesh = cache.restricted(full, to: subset) }

        @inline(__always)
        func marker(_ index: Int, radius: Float, color: SIMD4<Float>) -> GraphInk {
            let point = points[index]
            var color = color
            color.w *= markerOpacity(index) * light(index)
            let shape: Float = scene.markers[index].kind == .source ? 2 : perspective ? 4 : 1
            return GraphInk(ends: SIMD4(Float(point.x), Float(point.y), 0, 0), rgba: color,
                            style: SIMD4(shape, radius, 0, 0))
        }

        func appendRings(to strokes: inout [GraphInk]) {
            guard let scan else { return }
            // In a dense set, draw lighter rings until zoom gives them room.
            let count = Float(max(1, scan.indices.count))
            let scale = min(1, max(0.33, max(spacing / 16, sqrt(90 / count))))
            for index in visibleRings {
                let point = points[index]
                let location = SIMD4<Float>(Float(point.x), Float(point.y), 0, 0)
                var border = paint.text
                let color = paint.shaded ? tints[index] : tint(index)
                border.w *= color.w * (growing ? Float(presence(index)) : 1) * scale
                let size = max(4.5 * scale, Float(radius(index)) + 3 * scale)
                strokes.append(GraphInk(ends: location, rgba: border, style: SIMD4(3, size, 0.6 + 0.8 * scale, 0)))
            }
        }

        if plain && cache == nil {
            // Moving the camera usually needs only this pass. Skip all
            // trail, highlight and growth work for those frames.
            // A moving projection won't receive another hover update.
            var slots = retainHoverDrawing ? Array(repeating: -1, count: scene.edges.count) : nil
            for route in subset?.routes ?? scene.routes where route.isRepresentative {
                let a = points[route.from], b = points[route.to]
                guard Self.crosses(window, a, b) else { continue }
                let brightness = min(light(route.from), light(route.to))
                guard brightness > 0 else { continue }
                slots?[route.id] = strokes.count
                var ink = paint.stroke(material(route), kind: route.kind, from: a, to: b)
                ink.rgba.w *= brightness
                strokes.append(ink)
            }
            let firstMarker = strokes.count
            for index in markerOrder {
                strokes.append(marker(index, radius: Float(radius(index)), color: tints.isEmpty ? tint(index) : tints[index]))
            }
            appendRings(to: &strokes)
            if let slots {
                background = Background(inks: strokes, firstMarker: firstMarker, lineSlots: slots,
                                        tints: tints, palette: palette, groups: colors.matches)
            }
            return GraphDrawing(inks: strokes)
        }

        var emphasis: [GraphInk] = []
        let tip = trail?.tip
        let offer = Float(branchEmphasis)
        let overlap = scan?.overlap
        let sharedCount = Float(overlap?.shared.count ?? 0)
        // Two fans to hundreds of the same files can fill the space between
        // them. Emphasize the set lightly until zoom gives each arm room.
        let comparison = min(0.78, max(4 / sqrt(max(1, sharedCount)), (spacing - 26) / 58))
        let hasRoute = !trace.isEmpty && trail == nil
        func roomForNeighbors(_ index: Int) -> Float {
            let count = scene.neighbors[index].count
            // At Fit a hub can have a thousand tightly packed neighbors.
            // Let the spokes carry the emphasis until there is room for dots
            // to grow without obscuring one another.
            return count > 96 ? min(1, max(0.06, spacing * 14 / Float(count))) : 1
        }
        let fan: (routes: [GraphScene.Route], emphasis: GraphDrawing.Emphasis)?
        if perspective, reusable, let cache, let mesh, let hovered, previous == nil, strength == 1 {
            fan = cache.cloudFan(hovered, in: mesh, scene: scene, subset: subset, room: roomForNeighbors(hovered))
        } else { fan = nil }
        // Write just the few affected neighbors. Two lookups in a hash
        // table per visible marker are expensive in a whole-vault view.
        let hasBoost = fan == nil && (hovered != nil || previous != nil || tip != nil)
        var boost = [Float](repeating: 0, count: hasBoost ? points.count : 0)
        func slot(_ id: Int) -> Int { subset.map { Int($0.slots[id]) } ?? id }
        func emphasizeNeighbors(of index: Int, by amount: Float) {
            let room = roomForNeighbors(index)
            for other in scene.neighbors[index] {
                let i = slot(other)
                if i < boost.count { boost[i] = min(1, boost[i] + amount * room) }
            }
        }
        if let tip {
            emphasizeNeighbors(of: tip, by: 1)
            for index in trace { boost[slot(index)] = 1 }
        } else if hasBoost {
            if let hovered {
                emphasizeNeighbors(of: hovered, by: strength)
                for index in trace { boost[slot(index)] = strength }
            }
            if let previous { emphasizeNeighbors(of: previous, by: residual) }
        }
        var walked: [GraphInk] = []
        var copied = 0
        // Allocate the mask only when a stroke actually gets a replacement.
        var lifted = [UInt32]()
        let routes: [GraphScene.Route]
        if let fan { routes = fan.routes }
        else if base != nil || mesh != nil { routes = changes(hovered: hovered, previous: previous) }
        else { routes = subset?.routes ?? scene.routes }
        for route in routes {
            if let subset, !subset.contains(route.from) || !subset.contains(route.to) { continue }
            let taken = tip != nil && trail?.edges.contains(route.id) == true
            guard route.isRepresentative || taken else { continue }
            let a = points[route.from], b = points[route.to]
            let traced = hasRoute && traces(route.from, route.to)
            guard Self.crosses(window, a, b) else { continue }
            if perspective, min(light(route.from), light(route.to)) == 0 { continue }
            let next = (route.from == tip || route.to == tip) && trail?.offers(route.from, route.to) == true
            var weight: Float = taken ? 1 : (next ? offer : 0)
            let shared = overlap?.connects(route.from, route.to) == true
            let sparsePair = shared && sharedCount <= 8
            if shared { weight = sparsePair ? 1 : comparison }
            if tip == nil || next {
                if active == route.from || active == route.to || traced { weight += incomingLight }
                if fading == route.from || fading == route.to { weight += outgoingLight }
                weight = min(weight, 1)
            }
            if let base {
                guard weight > 0 else { continue }
                // Copy through to this line. Its replacement will appear in
                // the emphasis pass, above every unchanged line as usual.
                let slot = base.lineSlots[route.id]
                guard slot >= 0 else { continue }
                strokes.append(contentsOf: base.inks[copied..<slot])
                copied = slot + 1
            }

            if let mesh, fan == nil {
                guard weight > 0 else { continue }
                let slot = Int(mesh.lineSlots[route.id])
                if slot >= 0 {
                    if lifted.isEmpty { lifted = .init(repeating: 0, count: (mesh.lineCount + 31) / 32) }
                    lifted[slot >> 5] |= 1 << (slot & 31)
                }
            }
            let entering = specific == route.from || specific == route.to ? strength : 0
            let leaving = outgoing == route.from || outgoing == route.to ? residual : 0
            var ink = paint.stroke(material(route), kind: route.kind, from: a, to: b,
                                   weight: weight, inspecting: min(1, entering + leaving),
                                   taken: taken, traced: traced, sparsePair: sparsePair)
            ink.rgba.w *= min(light(route.from), light(route.to))
            if taken || sparsePair {
                // A contrasting underlay keeps the walk readable over a busy hub.
                var halo = ink
                halo.rgba = paint.rail
                halo.style.y += 3
                walked.append(halo)
                walked.append(ink)
            } else if weight > 0 { emphasis.append(ink) }
            else { strokes.append(ink) }
        }
        if let mesh {
            var borders: [GraphInk] = []
            borders.reserveCapacity(visibleRings.count)
            appendRings(to: &borders)
            emphasis.append(contentsOf: walked)
            let masks = fan?.emphasis ?? GraphDrawing.Emphasis(boost: boost, lifted: lifted)
            let map = GraphDrawing.Map(mesh: mesh, perspective: perspective, projection: projection,
                                       emphasis: masks, weights: paint.weights, rings: borders)
            return GraphDrawing(map: map, inks: emphasis)
        }
        if let base {
            let firstMarker = base.firstMarker
            strokes.append(contentsOf: base.inks[copied..<firstMarker])
            strokes.append(contentsOf: emphasis)
            strokes.append(contentsOf: base.inks[firstMarker...])
            for (position, index) in markerOrder.enumerated() where hasBoost && boost[slot(index)] > 0 {
                let marker = firstMarker + position
                let radius = strokes[marker].style.y
                strokes[marker].style.y += max(0, min(1.7, 4 - radius)) * boost[slot(index)]
            }
            return GraphDrawing(inks: strokes)
        }
        strokes.append(contentsOf: emphasis)
        strokes.append(contentsOf: walked)
        for index in markerOrder {
            let color = tints.isEmpty ? tint(index) : tints[index]
            let radius = Float(radius(index))
            let extra = hasBoost ? max(0, min(1.7, 4 - radius)) * boost[slot(index)] : 0
            strokes.append(marker(index, radius: radius + extra, color: color))
        }
        appendRings(to: &strokes)
        return GraphDrawing(inks: strokes)
    }
}
