import FolioWeftCore
import SwiftUI

struct GraphWorkspace: View {
    let picture: GraphStage.Picture
    let stage: GraphStage
    private var steering: GraphSteering { stage.steering }
    private var scene: GraphScene { picture.scene }
    private var motion: GraphMotion { picture.motion }
    private var reading: GraphReading { picture.reading }
    private var colors: GraphPalette { picture.colors }
    let trailingInset: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var found: VaultPath?
    let appearance: GraphAppearance
    let scan: GraphScan?
    let trail: GraphTrail?
    let trace: (GraphTrail.Action) -> Void
    let choosingExplanationNote: Bool
    let canActivate: (IndexedNode) -> Bool
    let openLocal: (IndexedNode) -> Void
    let openUses: (IndexedNode, Int?) -> Void
    let activate: (IndexedNode, Int?) -> Void

    private var maximumZoom: CGFloat { scene.maximumZoom }
    private var edgeKinds: [IndexedEdge.Kind] {
        IndexedEdge.Kind.allCases.filter { scene.edgeKinds.contains($0) }
    }
    private var nodeKinds: [GraphNodeKind] {
        GraphNodeKind.allCases.filter { count($0) > 0 }
    }

    private func count(_ kind: GraphNodeKind) -> Int {
        switch kind {
        case .note: scene.noteCount - scene.passageCount
        case .passage: scene.passageCount
        case .source: scene.nodes.count - scene.noteCount
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // A new hover changes ink and text. Keep the projected points,
            // visible indices and hit geometry intact until the map moves.
            GeometryReader { proxy in
                let viewport = scene.viewport(size: proxy.size, bounds: motion.bounds, camera: steering.camera)
                let route = reading.local.flatMap { local in stage.highlight.path.map(local.indirectRoute) } ?? []
                let frame = GraphFrame(scene: scene, centers: motion.centers, viewport: viewport,
                                       appearance: appearance, active: reading.activePath, route: route,
                                       growth: motion.growth, trail: trail, scan: scan)
                NativeGraphRenderer(frame: frame, motion: motion, reading: reading, found: $found, stage: stage,
                                    colors: colors, mesh: picture.mesh, trace: trace, choosingExplanationNote: choosingExplanationNote,
                                    canActivate: canActivate, openLocal: openLocal, openUses: openUses, activate: activate)
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { stage.paneSize = $0 }
            .padding(.trailing, trailingInset)
            .background(WorkspaceTheme.canvas)
            Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
            footer
        }
        .onChange(of: GraphMotion.Settings(visible: isEnabled, animate: appearance.allowsMotion(reduceMotion: reduceMotion),
                                           forces: appearance.forces), initial: true) { _, settings in
            motion.configure(scene: scene, settings: settings)
        }
        .onDisappear { motion.stop() }
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                status
                Spacer(minLength: 0)
                instructions
                cameraControls
            }
            VStack(alignment: .trailing, spacing: 4) {
                status.frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    instructions
                    Spacer(minLength: 0)
                    cameraControls
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(WorkspaceTheme.panel)
    }

    /// Keep the standing gestures with the camera controls. Only an explicit
    /// comparison, walk or second-note choice needs instructions on the map.
    @ViewBuilder private var instructions: some View {
        if trail == nil, scan?.hub == nil, !choosingExplanationNote {
            let zoom = appearance.showArrows ? "Zoom in for labels and arrows." : "Zoom in for note labels."
            let moves = appearance.allowsMotion(reduceMotion: reduceMotion)
            let drag = moves ? "Drag to move linked notes. Option-drag to place one node." : "Drag to place a node."
            let help = "Click a node to open it. " + drag + " " + zoom
            ViewThatFits(in: .horizontal) {
                Text(moves ? "Drag to move linked notes · ⌥-drag to place one" : "Drag to place a node").fixedSize()
                Text(moves ? "⌥-drag to place one node" : "Drag a node").fixedSize()
                Image(systemName: "hand.draw")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(WorkspaceTheme.muted)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help)
            .accessibilityIdentifier("graph-overview-hint")
        }
    }

    @ViewBuilder private var status: some View {
        if let trail {
            GraphTrailBar(trail: trail, scene: scene, preview: picture.preview, reading: reading, trace: trace, open: activate) {
                guard stage.picture?.id == picture.id, picture.scene.id == trail.sceneID else { return }
                found = nil
                stage.fit(trail.steps.map(\.node), in: picture)
            }
        } else {
            legend
        }
    }

    private var usesHubColors: Bool { appearance.colorByHub && !scene.hubs.ranked.isEmpty }

    private var legend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                nodeLegend
                if !edgeKinds.isEmpty {
                    WorkspaceTheme.line.frame(width: 1, height: 12)
                    edgeLegend
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                nodeLegend
                if !edgeKinds.isEmpty { edgeLegend }
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(WorkspaceTheme.muted)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Graph legend. " + nodeKinds.map { "\($0.rawValue) \(count($0))" }.joined(separator: ", ") + ". " +
                            edgeKinds.map { $0.graphLabel }.joined(separator: ", ") + "." +
                            (usesHubColors ? " Notes colored by hub." : "") +
                            (colors.isEmpty ? "" : " Group colors.") +
                            (edgeKinds.isEmpty || !scene.isSmall || !appearance.showArrows ? "" : " Arrows show direction."))
        .accessibilityIdentifier("graph-legend")
    }

    private var nodeLegend: some View {
        HStack(spacing: 10) {
            ForEach(nodeKinds, id: \.self) { kind in
                HStack(spacing: 4) {
                    if kind == .note && usesHubColors { HubSwatches() }
                    else { kind.glyph(diameter: 7) }
                    Text("\(kind.rawValue) \(count(kind))")
                }
            }
            if !colors.isEmpty {
                Label("Groups", systemImage: "paintpalette")
                    .help("Color groups override node colors. Inspect the rules in Graph Settings.")
            }
        }
        .fixedSize()
    }

    private var edgeLegend: some View {
        let structural = edgeKinds.filter { $0 == .ordinary || $0 == .citation }
        let reasoning = edgeKinds.filter { $0 == .supports || $0 == .contradicts }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                ForEach(structural, id: \.self) { linkKey($0) }
                if !structural.isEmpty && !reasoning.isEmpty {
                    WorkspaceTheme.line.frame(width: 1, height: 12)
                }
                ForEach(reasoning, id: \.self) { linkKey($0) }
            }
            VStack(alignment: .leading, spacing: 4) {
                if !structural.isEmpty {
                    HStack(spacing: 10) { ForEach(structural, id: \.self) { linkKey($0) } }
                }
                if !reasoning.isEmpty {
                    HStack(spacing: 10) { ForEach(reasoning, id: \.self) { linkKey($0) } }
                }
            }
        }
    }

    private func linkKey(_ kind: IndexedEdge.Kind) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 18, y: 1))
            }
            .stroke(kind.graphColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: kind.graphDash))
            .frame(width: 18, height: 2)
            if kind == .supports || kind == .contradicts {
                Text(kind.graphLabel).help("A statement in a note’s reasoning property. Check its author and status in Connections.")
            } else {
                Text(kind.graphLabel)
            }
        }
        .fixedSize()
    }

    private var cameraControls: some View {
        let zoom = steering.destination.zoom
        let zoomLabel = Double(zoom).formatted(.percent.precision(.fractionLength(0)))
        return HStack(spacing: 1) {
            Button { steering.travel(over: 0.2) { $0.zoom(by: 1 / 1.2, maximum: maximumZoom) } } label: { graphIcon("minus") }
                .disabled(zoom == GraphCamera.minimumZoom)
                .accessibilityLabel("Zoom Out Graph")
                .accessibilityIdentifier("graph-zoom-out")
                .help("Zoom out")
            Text(zoomLabel)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(WorkspaceTheme.muted)
                .frame(width: scene.usesOverviewLayout ? 60 : 42)
                .accessibilityLabel("Graph zoom")
                .accessibilityValue(zoomLabel)
                .accessibilityIdentifier("graph-zoom")
            Button { steering.travel(over: 0.2) { $0.zoom(by: 1.2, maximum: maximumZoom) } } label: { graphIcon("plus") }
                .disabled(zoom == maximumZoom)
                .accessibilityLabel("Zoom In Graph")
                .accessibilityIdentifier("graph-zoom-in")
                .help(scene.usesOverviewLayout ? "Zoom in to explore individual notes and citations" : "Zoom in")
            Rectangle().fill(WorkspaceTheme.line)
                .frame(width: 1, height: 14)
                .accessibilityHidden(true)
            Button {
                found = nil
                motion.fit()
                steering.travel(to: GraphCamera(), over: GraphMotion.Entrance.duration)
            } label: { graphIcon("arrow.up.left.and.down.right.magnifyingglass") }
                .accessibilityLabel("Fit Graph to View")
                .accessibilityIdentifier("graph-fit")
                .help("Fit graph to view")
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.muted))
        .padding(.horizontal, 2)
        .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 5))
        .fixedSize()
    }
}
