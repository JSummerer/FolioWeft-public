import FolioWeftCore
import SwiftUI

/// A fast zoom can reveal a hundred ordinary files in one refresh. Batch
/// their drawing while retaining the same placements and accessible actions.
/// Richer markers keep their native controls, including trace step numbers.
struct GraphMarks {
    typealias Item = GraphAnnotations.NodeAnnotation

    private(set) var plain: [Item] = []
    private(set) var controls: [Item] = []

    init(_ annotations: GraphAnnotations, in frame: GraphFrame, active: VaultPath?,
         hovered: VaultPath?, previous: VaultPath?, choosing: Bool) {
        guard frame.scene.usesOverviewLayout && frame.scene.canScan && !choosing else {
            controls = annotations.nodes
            return
        }
        let pane = CGRect(origin: .zero, size: frame.viewport.size)
        for item in annotations.nodes {
            if item.landmark || item.revealed || item.subtitle != nil || item.node.index.kind == .source
                || item.id == active || item.id == hovered || item.id == previous || frame.trace.contains(item.index) {
                controls.append(item)
            } else if item.markerFrame.intersects(pane) {
                plain.append(item)
            }
        }
        // SwiftUI expands a lone accessibility child to the whole Canvas.
        // A single ordinary file needs no batch and must keep its own hit area.
        if plain.count == 1 { controls.insert(plain.removeLast(), at: 0) }
    }
}

struct GraphMarkLayer: View {
    let items: [GraphMarks.Item]
    let frame: GraphFrame
    let colors: GraphPalette
    let focus: Int?

    var body: some View {
        Canvas { context, _ in
            for item in items {
                var paint = context
                paint.opacity = frame.presence(item.index)
                if frame.detail { marker(item, in: paint) }
                if item.showsLabel { label(item, in: paint) }
            }
        }
        .multilineTextAlignment(.center)
        .lineLimit(2)
        .allowsHitTesting(false)
    }

    private func marker(_ item: GraphMarks.Item, in context: GraphicsContext) {
        let index = item.index
        let color = colors[index] ?? frame.scene.hubColor(index, appearance: frame.appearance)
            ?? frame.scene.markers[index].kind.color
        let radius = item.diameter / 2
        let area = CGRect(x: item.center.x - radius, y: item.center.y - radius,
                          width: item.diameter, height: item.diameter)
        context.fill(Path(ellipseIn: area), with: .color(color))
        if frame.scan?.indices.contains(index) == true {
            context.stroke(Path(ellipseIn: area.insetBy(dx: -3, dy: -3)), with: .color(WorkspaceTheme.text), lineWidth: 1.4)
        }
    }

    private func label(_ item: GraphMarks.Item, in context: GraphicsContext) {
        var ink = context
        ink.opacity *= item.labelOpacity
        let neighbor = focus.map { frame.scene.neighbors[item.index].contains($0) } == true
        let text = Text(verbatim: item.node.index.graphLabel)
            .font(.system(size: item.fontSize, weight: .medium))
            .foregroundStyle(neighbor ? WorkspaceTheme.text : WorkspaceTheme.muted)
        let resolved = ink.resolve(text)
        let rect = item.aligned(resolved.measure(in: item.labelFrame.size))
        let background = Path(roundedRect: rect.insetBy(dx: -4, dy: -2), cornerRadius: 4)
        ink.fill(background, with: .color(WorkspaceTheme.rail.opacity(neighbor ? 0.90 : 0.76)))
        ink.draw(resolved, in: rect)
    }
}
