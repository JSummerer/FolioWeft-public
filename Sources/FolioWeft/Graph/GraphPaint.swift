import FolioWeftCore
import SwiftUI

/// The same palette and line treatment travel from the overview into
/// individual curves. Resolve SwiftUI colors once per drawing, never per file.
struct GraphPaint {
    typealias Ink = SIMD4<Float>

    let note: Ink
    let line: Ink
    let text: Ink
    let accent: Ink
    let passage: Ink
    let contradiction: Ink
    let pdf: Ink
    let rail: Ink
    let hubs: [Ink]
    let overrides: [Ink]
    let groups: [Int?]
    let weights: Ink
    var palette: [Ink] { [note, line, text, accent, passage, contradiction, pdf, rail] + hubs + overrides }
    var shaded: Bool { !hubs.isEmpty || !overrides.isEmpty }

    @MainActor
    init(_ frame: GraphFrame, colors: GraphPalette, environment: EnvironmentValues) {
        func resolved(_ color: Color) -> Ink {
            let value = color.resolve(in: environment)
            return Ink(value.red, value.green, value.blue, value.opacity)
        }
        note = resolved(WorkspaceTheme.periwinkle)
        line = resolved(WorkspaceTheme.muted)
        text = resolved(WorkspaceTheme.text)
        accent = resolved(WorkspaceTheme.accent)
        passage = resolved(WorkspaceTheme.mint)
        contradiction = resolved(WorkspaceTheme.rose)
        pdf = resolved(WorkspaceTheme.gold)
        rail = resolved(WorkspaceTheme.rail)
        hubs = frame.appearance.colorByHub && !frame.scene.hubs.swatches.isEmpty ? GraphHubs.colors.map(resolved) : []
        overrides = colors.swatches.map(resolved)
        groups = colors.matches
        let spacing = Float(frame.viewport.scale * GraphScene.overviewSpacing)
        let density = min(1, spacing / 7)
        let lineOpacity: Float = frame.scene.nodes.count < 600 ? 0.44 : 0.32 * density * max(0.28, density)
        weights = Ink(Float(frame.appearance.lineWidth), lineOpacity, spacing, density)
    }

    func tint(_ index: Int, in scene: GraphScene) -> Ink {
        if !groups.isEmpty, let group = groups[index] { return overrides[group] }
        switch scene.markers[index].kind {
        case .source: return pdf
        case .passage: return passage
        case .note:
            if !hubs.isEmpty, let swatch = scene.hubs.swatches[index] { return hubs[swatch] }
            return note
        }
    }

    /// Begin with the exact overview color and weight at this zoom, even
    /// for long bridges. Extra directions become visible as the curves split.
    func emerging(_ route: GraphScene.Route, in frame: GraphFrame, opacity: Double, emphasis: CGFloat) -> GraphInk {
        let item = material(route, in: frame.scene)
        var ink = stroke(item, kind: route.kind, from: frame.points[route.from], to: frame.points[route.to],
                         weight: Float(emphasis))
        var color = switch route.kind {
        case .ordinary: line
        case .citation: pdf
        case .supports: passage
        case .contradicts: contradiction
        }
        color.w *= Float(opacity)
        let progress = Float(frame.detailAmount)
        ink.rgba += (color - ink.rgba) * progress
        if !route.isRepresentative { ink.rgba.w *= progress }
        ink.style.y += (0.96 * weights.x - ink.style.y) * progress
        return ink
    }

    /// The mesh resolves all tints once. A few detail curves need just their two endpoints.
    @inline(__always)
    func material(_ route: GraphScene.Route, in scene: GraphScene, tints: [Ink] = []) -> GraphMesh.Item {
        switch route.kind {
        case .ordinary:
            var color = line
            if shaded {
                let from = tints.isEmpty ? tint(route.from, in: scene) : tints[route.from]
                let to = tints.isEmpty ? tint(route.to, in: scene) : tints[route.to]
                color = line * 0.4 + (from + to) * 0.3
            }
            let owners = scene.hubs.neighborhoods
            let spoke = route.smallerDegree > 5 && !owners.isEmpty &&
                (owners[route.from] == route.from || owners[route.to] == route.to)
            return GraphMesh.Item(route, color: color, dash: 0, gap: 0, spoke: spoke)
        case .citation:
            return GraphMesh.Item(route, color: line * 0.36 + pdf * 0.64, dash: 2, gap: 1.5)
        case .supports:
            return GraphMesh.Item(route, color: passage, dash: 1, gap: 2)
        case .contradicts:
            return GraphMesh.Item(route, color: contradiction, dash: 5, gap: 3)
        }
    }

    @inline(__always)
    func stroke(_ item: GraphMesh.Item, kind: IndexedEdge.Kind, from a: CGPoint, to b: CGPoint,
                weight: Float = 0, inspecting: Float = 0, taken: Bool = false,
                traced: Bool = false, sparsePair: Bool = false) -> GraphInk {
        var color = item.rgba
        var lit = kind == .ordinary ? accent * 0.4 + text * 0.6 : kind == .citation ? pdf : color
        let dashScale = kind == .citation ? 1 + weight : 1
        // Long, crossing links should not overpower shorter local connections.
        let distance = max(abs(a.x - b.x), abs(a.y - b.y))
        let falloff: Float = distance <= 78 ? 1 : max(0.36, Float(78 / distance))
        color.w *= item.style.x == -2 ? 0.78 :
            max(weights.y * falloff, item.style.x == -1 ? 0.42 * weights.w : 0)
        // Hundreds of short spokes at Fit can fill an entire sector with
        // opaque ink. Restore their weight as the fan opens up on zoom.
        var highlightedWidth: Float = traced ? 1.85 : 1.25
        if !taken && !traced && !sparsePair {
            if item.fan > 0 {
                let spread = min(1, max(0.10, Float(distance) * 3 / item.fan))
                color.w *= spread
                let focus = spread + (1 - spread) * inspecting
                lit.w *= 0.10 + 0.90 * focus
                highlightedWidth = 0.88 + 0.37 * focus
            }
            if item.degree > 0 { color.w *= min(1, max(0.16, weights.z / item.degree)) }
        }
        // A genuine bridge should remain legible across the smaller
        // branches. Limit the light from very large fans at the hub.
        if item.style.x == -1 { color.w = max(color.w, 0.28 * min(1, 200 / max(1, item.fan))) }
        if item.style.x == -3 { color.w = max(color.w, 0.125 * min(1, 140 / max(1, item.fan))) }
        // Hover adds light. An unrelated connection keeps its exact ink.
        if weight > 0 { color += (lit - color) * weight }
        let baseWidth = item.style.y
        let thickness = taken ? 2.6 : (sparsePair ? 2 : baseWidth + (highlightedWidth - baseWidth) * weight)
        let style = Ink(0, thickness * weights.x, item.style.z * dashScale, item.style.w * dashScale)
        return GraphInk(ends: Ink(Float(a.x), Float(a.y), Float(b.x), Float(b.y)), rgba: color, style: style)
    }
}
