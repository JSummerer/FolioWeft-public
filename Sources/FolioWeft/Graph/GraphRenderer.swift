import FolioWeftCore
import SwiftUI

enum GraphNodeKind: String, CaseIterable {
    case note = "Note"
    case passage = "Passage"
    case source = "PDF"

    init(_ node: IndexedNode) {
        if node.kind == .source { self = .source }
        else { self = node.isPassage ? .passage : .note }
    }

    var color: Color {
        switch self {
        case .note: WorkspaceTheme.periwinkle
        case .passage: WorkspaceTheme.mint
        case .source: WorkspaceTheme.gold
        }
    }

    func glyph(diameter: CGFloat, tint: Color? = nil) -> some View {
        let side = self == .source ? diameter * Self.sourceSideRatio : diameter
        return RoundedRectangle(cornerRadius: self == .source ? side * Self.sourceCornerRatio : side / 2)
            .fill(tint ?? color)
            .frame(width: side, height: side)
            .rotationEffect(.degrees(self == .source ? 45 : 0))
            .frame(width: diameter, height: diameter)
    }
}

extension IndexedEdge.Kind {
    var graphLabel: String {
        switch self {
        case .ordinary: "Link"
        case .citation: "Citation"
        case .supports: "Supports"
        case .contradicts: "Contradicts"
        }
    }

    var graphColor: Color {
        switch self {
        case .ordinary: WorkspaceTheme.muted
        case .citation: WorkspaceTheme.gold
        case .supports: WorkspaceTheme.mint
        case .contradicts: WorkspaceTheme.rose
        }
    }

    var litColor: Color { self == .ordinary ? WorkspaceTheme.accent : graphColor }

    var graphDash: [CGFloat] {
        switch self {
        case .ordinary: []
        case .citation: [4, 4]
        case .supports: [1, 3]
        case .contradicts: [5, 2, 1, 2]
        }
    }
}

/// One canvas for the overview. At detail zoom, the visible nodes and citations are buttons.
struct NativeGraphRenderer: View {
    let frame: GraphFrame
    let motion: GraphMotion
    let reading: GraphReading
    @Binding var found: VaultPath?
    let stage: GraphStage
    let colors: GraphPalette
    let mesh: GraphMeshCache
    let trace: (GraphTrail.Action) -> Void
    let choosingExplanationNote: Bool
    let canActivate: (IndexedNode) -> Bool
    let openLocal: (IndexedNode) -> Void
    let openUses: (IndexedNode, Int?) -> Void
    let activate: (IndexedNode, Int?) -> Void

    private var scene: GraphScene { frame.scene }
    private var activeNotePath: VaultPath? { reading.activePath }
    private var maximumZoom: CGFloat { scene.maximumZoom }
    private var appearance: GraphAppearance { frame.appearance }
    private var scan: GraphScan? { frame.scan }
    private var trail: GraphTrail? { frame.trail }

    @State private var pointer = GraphHit.background
    @State private var pressing = false
    @State private var cardSource = GraphCardDock.Source.canvas
    @State private var selectionCard: CGRect?
    @State private var hintSize = CGSize.zero
    @FocusState private var focused: Bool
    @Environment(\.self) private var environment
    @Environment(\.noteManagement) private var manage
    private func node(under hit: GraphHit) -> VaultPath? {
        if let preview = stage.picture?.preview.path { return preview }
        switch hit {
        case .node(let index), .connection(let index, _): return scene.nodes[index].id
        default: return found
        }
    }

    /// Begin the fade in the same event that updates the target. Otherwise
    /// SwiftUI lays out the old labels again before it starts the new fade.
    private func point(to hit: GraphHit) {
        guard hit != pointer else { return }
        pointer = hit
        highlight(under: hit)
    }

    private func highlight(under hit: GraphHit) {
        let path = node(under: hit)
        let preview = stage.picture?.preview
        let mode: GraphHighlight.TextMode
        if pressing || !environment.isEnabled {
            mode = .hidden
        } else if (preview?.hovered == nil && preview?.keyboard != nil) || (path != nil && path == found) {
            mode = .selection
        } else {
            mode = .hover
        }
        if let preview, preview.path != nil { cardSource = preview.source }
        else if let path { cardSource = path == found ? .find : .canvas }
        stage.highlight.show(path, animate: steering.animates, text: mode, keeping: found)
    }

    /// What the drawing emphasizes. It lags behind the pointer while it fades.
    private var lit: VaultPath? { stage.highlight.path }
    private var steering: GraphSteering { stage.steering }
    private var hoveredEdge: Int? {
        if let row = stage.picture?.preview.hovered { return row.edge }
        switch pointer {
        case .citation(let id): return id
        case .connection(_, let edge): return edge
        default: return nil
        }
    }
    private var foundTarget: IndexedNode? {
        guard environment.isEnabled, focused, let found, let node = scene.node(at: found),
              canActivate(node) else { return nil }
        return node
    }

    private func graphKey(_ key: KeyEquivalent, shift: Bool, repeated: Bool) -> KeyPress.Result {
        guard !pressing, environment.isEnabled else { return .ignored }
        let step: CGFloat = shift ? 96 : 32
        switch key {
        case .return:
            // A held Return from the Find field must not open the result.
            guard !repeated, let node = foundTarget, let index = scene.index(of: node.path) else { return .ignored }
            click(.node(index))
        case .escape:
            if found != nil { found = nil }
            else if let trail, trail.choices == nil { trace(.end) }
            else if stage.highlight.inspected != nil {
                pointer = .background
                stage.highlight.show(nil, animate: steering.animates, text: .hidden)
            } else { return .ignored }
        case .delete, "\u{7f}":
            guard !repeated, trail?.tip != nil, trail?.choices == nil else { return .ignored }
            trace(.back)
        case .leftArrow: steering.travel(over: 0.16) { $0.offset.width += step }
        case .rightArrow: steering.travel(over: 0.16) { $0.offset.width -= step }
        case .upArrow: steering.travel(over: 0.16) { $0.offset.height += step }
        case .downArrow: steering.travel(over: 0.16) { $0.offset.height -= step }
        case "+", "=": steering.travel(over: 0.2) { $0.zoom(by: 1.2, maximum: maximumZoom) }
        case "-": steering.travel(over: 0.2) { $0.zoom(by: 1 / 1.2, maximum: maximumZoom) }
        default: return .ignored
        }
        point(to: .background)
        return .handled
    }

    private struct Framing: Equatable {
        let size: CGSize
        let match: CGSize?
    }

    private func returnHint(for path: VaultPath) -> String? {
        guard let node = foundTarget, node.path == path else { return nil }
        if let trail, let index = scene.index(of: path) {
            return (trail.accepts(index) ? "Return · " : "") + trail.hint(for: index, in: scene)
        }
        if choosingExplanationNote { return "Return to explain this connection" }
        return node.kind == .source ? "Return to open PDF" : "Return to open note"
    }

    var body: some View {
        let viewport = frame.viewport
        let size = viewport.size
        let camera = steering.camera
        // Where the camera has to be for the found file, at the zoom it is heading for.
        let match = found.flatMap(scene.index).map { index in
            let end = scene.viewport(size: size, bounds: motion.bounds, camera: steering.destination)
            return end.centering(motion.centers[index], at: end.scale)
        }
        let inspected = pressing ? nil : stage.highlight.inspected
        let focus = trail?.tip ?? lit.flatMap(scene.index)
        let showsHint = trail != nil || scan?.hub != nil || (!frame.detail && choosingExplanationNote)
        // Keep this space reserved through hover. Otherwise a readable label
        // could move under the hint as the inspection card fades away.
        let hint = showsHint ? CGRect(x: 0, y: size.height - hintSize.height,
                                      width: hintSize.width, height: hintSize.height) : nil
        let annotations = GraphAnnotations(frame: frame, active: activeNotePath, found: found, hovered: lit,
                                           revealNeighbors: inspected != nil && inspected == lit,
                                           revealedInteractive: stage.highlight.textOpacity >= 0.5,
                                           avoiding: hint, selectionCard: found == nil ? nil : selectionCard,
                                           movingNode: motion.movingNode, after: stage.placement)
        let _ = stage.placement = annotations.placement
        let marks = GraphMarks(annotations, in: frame, active: activeNotePath, hovered: lit,
                               previous: stage.highlight.previous, choosing: choosingExplanationNote)
        return ZStack(alignment: .topLeading) {
            RadialGradient(colors: [WorkspaceTheme.canvas, WorkspaceTheme.rail],
                           center: .center, startRadius: 0,
                           endRadius: max(size.width, size.height) * 0.76)
            if !frame.detail {
                GraphOverviewSurface(frame: frame, colors: colors, highlight: stage.highlight, cache: mesh)
            }
            if frame.detail || !annotations.badges.isEmpty {
                curves(frame, badges: annotations.badges)
            }

            if !marks.plain.isEmpty {
                GraphMarkLayer(items: marks.plain, frame: frame, colors: colors, focus: focus)
                    .accessibilityChildren {
                        ZStack(alignment: .topLeading) {
                            ForEach(marks.plain) { item in
                                fileControl(item) {
                                    Color.clear
                                        .frame(width: item.markerWidth, height: item.markerHeight)
                                        .accessibilityElement()
                                        .accessibilityAddTraits(.isButton)
                                        .accessibilityAction { click(.node(item.index)) }
                                }
                                .opacity(frame.presence(item.index))
                                .offset(x: item.markerFrame.minX, y: item.markerFrame.minY)
                            }
                        }
                        .frame(width: size.width, height: size.height, alignment: .topLeading)
                    }
            }
            ForEach(marks.controls) { annotation in
                let index = annotation.index
                let neighbor = frame.trace.contains(index) || focus.map { scene.neighbors[index].contains($0) } == true
                let presence = frame.presence(index)
                nodeButton(annotation, index: index, detail: frame.detail)
                    .opacity(presence)
                    .offset(x: annotation.markerFrame.minX, y: annotation.markerFrame.minY)
                    .zIndex(Double((trail?.visited[index] ?? -1) + 1))
                if annotation.showsLabel {
                    let rect = annotation.labelFrame
                    nodeLabel(annotation, isNeighbor: neighbor)
                        .opacity(presence * (annotation.revealed ? stage.highlight.textOpacity : 1))
                        .offset(x: rect.minX, y: rect.minY)
                }
            }

            ForEach(annotations.pages) { link in
                if let page = link.index.page,
                   let note = scene.node(at: link.index.from), let source = scene.node(at: link.index.to),
                   let badge = annotations.badges[link.id] {
                    citation(link, note: note, source: source, page: page, scale: viewport.scale,
                             traced: frame.traces(link))
                        .opacity(frame.presence(link))
                        .frame(width: badge.width, height: badge.height)
                        .offset(x: badge.minX, y: badge.minY)
                }
            }

            GraphInputSurface(frame: frame, stage: stage, maximumZoom: maximumZoom, motion: motion,
                              annotations: annotations, reading: reading.id, pressing: $pressing,
                              hover: point(to:),
                              canClick: canClick, actions: menuActions, click: click,
                              focus: { found = nil }, keyDown: graphKey)
                .frame(width: size.width, height: size.height)
                // Numbered steps stack above the other glyphs. Keep pointer
                // tracking, dragging and context menus above every step.
                .zIndex(Double((trail?.steps.count ?? 0) + 1))
                .accessibilityHidden(true)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Graph canvas")
        .accessibilityIdentifier("graph-canvas")
        .focusable(true, interactions: .edit)
        .focused($focused)
        .focusEffectDisabled()
        .onChange(of: found, initial: true) { previous, found in
            selectionCard = nil
            if previous != nil, found == nil {
                // Escape and Clear Highlight dismiss the selection even
                // when the pointer has not left the selected file.
                pointer = .background
                stage.highlight.show(nil, animate: steering.animates, text: .hidden)
                return
            }
            guard let found, let index = scene.index(of: found) else { return highlight(under: pointer) }
            pointer = .background
            highlight(under: .background)
            focused = true
            var next = steering.destination
            let current = scene.viewport(size: size, bounds: motion.bounds, camera: next)
            next.center(on: frame.centers[index], in: current, maximum: maximumZoom)
            steering.travel(to: next, over: 0.42)
        }
        .onChange(of: Framing(size: size, match: match)) { previous, current in
            if previous.size != current.size && scene.usesOverviewLayout && scene.anchorIndex == nil {
                let old = scene.viewport(size: previous.size, bounds: motion.bounds, camera: camera)
                steering.resize(from: old, to: viewport)
            } else {
                steering.followMatch(from: previous.match, to: current.match)
            }
        }
        .onChange(of: trail?.id) {
            point(to: .background)
            guard let tip = trail?.tip else { return }
            focused = true
            // A step chosen from the list can be offscreen. Stay at this
            // zoom, and leave the map still when the file is in view.
            let end = steering.destination
            let target = scene.viewport(size: size, bounds: motion.bounds, camera: end)
            let center = frame.centers[tip]
            if !CGRect(origin: .zero, size: size).insetBy(dx: 14, dy: 14).contains(target.point(center)) {
                steering.travel(over: 0.3) { $0.offset = target.centering(center, at: target.scale) }
            }
        }
        .onKeyPress { key in
            guard key.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
            return graphKey(key.key, shift: key.modifiers.contains(.shift), repeated: key.phase != .down)
        }
        .onChange(of: camera.zoom) { point(to: .background) }
        .onChange(of: pressing) { highlight(under: pointer) }
        .onChange(of: stage.picture?.preview.hovered) {
            pointer = .background
            highlight(under: .background)
        }
        .onChange(of: stage.picture?.preview.keyboard) {
            // A popover can close without sending the canvas a mouse-exit.
            pointer = .background
            highlight(under: .background)
        }
        .onChange(of: environment.isEnabled) {
            pressing = false
            pointer = .background
            highlight(under: .background)
        }
        .overlay(alignment: .top) {
            if trail?.missed == true {
                Label("No direct link. Pick a neighbor or go back.", systemImage: "link.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.gold)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(WorkspaceTheme.panel, in: Capsule())
                    .padding(10)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("graph-trace-missed")
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let inspected, let index = scene.index(of: inspected) {
                inspection(of: inspected, at: index, in: annotations)
            } else if showsHint {
                Label(overviewHint, systemImage: scan?.hub != nil ? "point.3.connected.trianglepath.dotted" : "hand.draw")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 4))
                    .padding(8)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { hintSize = $0 }
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(overviewHint)
                    .accessibilityIdentifier("graph-overview-hint")
            }
        }
        .coordinateSpace(name: scene.id)
    }

    private func inspection(of path: VaultPath, at index: Int, in annotations: GraphAnnotations) -> some View {
        let canvas = scene.id
        let selected = path == found && stage.picture?.preview.path == nil
        let item = annotations.nodes.first { $0.index == index }
        let marker = item?.markerFrame ?? CGRect(origin: frame.points[index], size: .zero)
        let target = item.flatMap { $0.showsLabel && !selected ? marker.union($0.labelFrame) : nil } ?? marker
        let labels = annotations.nodes.compactMap { item in
            item.showsLabel && !item.revealed ? item.labelFrame : nil
        }
        // A selection reserves space for its lifetime. A passing hover
        // must never reflow the text or take a click intended for the map.
        return GraphCardDock(target: target.insetBy(dx: -6, dy: -6), source: selected ? .find : cardSource,
                             labels: labels, pages: selected ? [] : Array(annotations.badges.values)) {
            GraphNodeCard(node: scene.nodes[index].index, neighbors: scene.neighbors[index].count, reading: reading,
                          active: path == activeNotePath, route: reading.local?.indirectRoute(from: path) ?? [],
                          returnHint: returnHint(for: path), clearSelection: selected ? { found = nil } : nil,
                          preview: trail.map { TracePreview(trail: $0, scene: scene, index: index, pointer: pointer,
                                                            choice: stage.picture?.preview.hovered?.edge) },
                          hub: hubName(index), tint: colors[index] ?? scene.hubColor(index, appearance: appearance))
                .onGeometryChange(for: CGRect?.self) { geometry in
                    selected ? geometry.frame(in: .named(canvas)) : nil
                } action: { area in
                    if let area { selectionCard = area }
                }
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
        }
        .opacity(stage.highlight.textOpacity)
        .allowsHitTesting(selected)
    }

    private var overviewHint: String {
        if let comparison = scan?.hint(in: scene) { return comparison }
        if let trail {
            if trail.tip == nil { return "Start anywhere. Each step follows a real link in either direction." }
            if trail.branches.isEmpty { return "Go back to try another branch. Esc ends the trace." }
            return "Click a connected node or line. Click an earlier step to go back."
        }
        return appearance.showArrows ? "Zoom in for labels and arrows." : "Zoom in for note labels."
    }

    private func hubName(_ index: Int) -> String? {
        guard colors[index] == nil, scene.hubColor(index, appearance: appearance) != nil,
              let hub = scene.hubs.neighborhoods[index] else { return nil }
        return index == hub ? "Hub" : "Near \(scene.nodes[hub].index.graphLabel)"
    }

    private func canClick(_ hit: GraphHit) -> Bool {
        switch hit {
        case .node(let index):
            return trail?.accepts(index) ?? canActivate(scene.nodes[index].index)
        case .connection: return trail != nil
        case .citation(let id):
            if let trail { return trail.destination(via: id, in: scene) != nil }
            return scene.node(at: scene.edges[id].to).map(canActivate) == true
        case .background: return false
        }
    }

    private func click(_ hit: GraphHit) {
        switch hit {
        case .node(let index):
            if trail != nil { trace(.follow(index)); return }
            let node = scene.nodes[index].index
            if canActivate(node) { activate(node, reading.pages[node.path]) }
        case .connection(let index, let offset):
            trace(.follow(index, via: offset))
        case .citation(let id):
            if let trail {
                if let next = trail.destination(via: id, in: scene) { trace(.follow(next, via: id)) }
            } else {
                let edge = scene.edges[id]
                if let node = scene.node(at: edge.to), canActivate(node) { activate(node, edge.page) }
            }
        case .background: break
        }
    }

    private func menuActions(for index: Int) -> [GraphInputSurface.Action] {
        let node = scene.nodes[index].index
        var items: [GraphInputSurface.Action] = []
        if canActivate(node) {
            let page = destinationPage(index)
            if choosingExplanationNote {
                items.append(.init("Explain Connection…", "text.bubble") { activate(node, nil) })
            } else if node.kind == .note {
                items.append(.init("Open Note", "doc.text") { activate(node, nil) })
                items.append(.init("Open Local Graph", "point.3.connected.trianglepath.dotted") { openLocal(node) })
            } else {
                if trail?.arrival(at: index, in: scene)?.incompletePage != true {
                    let title = page.map { "Open PDF at Page \($0)" } ?? "Open PDF"
                    items.append(.init(title, "doc.richtext") { activate(node, page) })
                    items.append(.init("Show Uses in Notes", "text.book.closed") { openUses(node, page) })
                }
                // Every cited page remains reachable even where badges collide at fit.
                let pages = Set(scene.edges.compactMap { edge in
                    edge.kind == .citation && edge.to == node.path ? edge.page : nil
                })
                for other in pages.sorted() where other != page {
                    items.append(.init("Open Page \(other)", "bookmark") { activate(node, other) })
                }
            }
        }
        items.append(.init("Center on Node", "scope") { found = node.path })
        if scene.anchorIndex == nil && !choosingExplanationNote {
            items.append(.init("Trace from Here", "point.topleft.down.to.point.bottomright.curvepath") { trace(.start(index)) })
        }
        if node.kind == .note, !choosingExplanationNote, let manage {
            // The picture can be older than the vault. Then the file isn't the one shown, and nothing happens to it.
            let note = ChosenNote(path: node.path, revision: node.revision)
            items.append(.init("Rename…", "pencil") { manage.rename(note) })
            items.append(.init("Move to Trash…", "trash") { manage.trash(note) })
        }
        return items
    }

    private func destinationPage(_ index: Int) -> Int? {
        let preferred = reading.pages[scene.nodes[index].id]
        guard let trail else { return preferred }
        return trail.page(at: index, in: scene, fallback: preferred)
    }

    private func curves(_ frame: GraphFrame, badges: [Int: CGRect]) -> some View {
        let transition = frame.detail && frame.detailAmount < 1
            ? GraphPaint(frame, colors: colors, environment: environment) : nil
        return Canvas { context, _ in
            for link in frame.links where trail?.edges.contains(link.id) != true {
                var faded = context
                faded.opacity = frame.presence(link)
                draw(link, traced: frame.traces(link), transition: transition, in: frame.viewport, into: faded)
            }
            if let trail {
                for link in frame.links where trail.edges.contains(link.id) {
                    stroke(link, color: WorkspaceTheme.rail, opacity: 1, width: 5.2, in: frame.viewport, into: context)
                    stroke(link, color: link.index.kind.litColor, opacity: 1, width: 2.6, in: frame.viewport, into: context)
                }
            }
            for link in frame.citations {
                guard let badge = badges[link.id] else { continue }
                let midpoint = link.point(at: 0.5)
                if !badge.contains(midpoint) {
                    var leader = Path()
                    leader.move(to: midpoint)
                    leader.addLine(to: CGPoint(x: badge.midX, y: badge.midY))
                    context.stroke(leader, with: .color(WorkspaceTheme.gold.opacity(0.65 * frame.presence(link))),
                                   lineWidth: 0.7)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func nodeLabel(_ annotation: GraphAnnotations.NodeAnnotation, isNeighbor: Bool) -> some View {
        let graphLabel = annotation.node.index.graphLabel
        let isEmphasized = annotation.id == activeNotePath || annotation.id == lit || isNeighbor || annotation.landmark
        return VStack(spacing: 1) {
            Text(graphLabel)
                .font(.system(size: annotation.fontSize, weight: annotation.landmark ? .bold : .medium))
                .foregroundStyle(isEmphasized ? WorkspaceTheme.text : WorkspaceTheme.muted)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if let subtitle = annotation.subtitle {
                Text(subtitle)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 4)
                .fill(WorkspaceTheme.rail.opacity(annotation.landmark || isEmphasized ? 0.90 : 0.76))
                .padding(.horizontal, -4).padding(.vertical, -2)
        }
        .frame(width: annotation.labelWidth, height: annotation.labelHeight,
               alignment: annotation.alignment)
        .opacity(annotation.labelOpacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func nodeButton(_ annotation: GraphAnnotations.NodeAnnotation, index: Int, detail: Bool) -> some View {
        let node = annotation.node.index
        let kind = GraphNodeKind(node)
        let isActive = node.path == activeNotePath
        let isHovered = node.path == lit
        let fading = node.path == stage.highlight.previous
        let tint = colors[index] ?? scene.hubColor(index, appearance: appearance) ?? kind.color
        let intensity = isHovered ? stage.highlight.strength : (fading ? stage.highlight.residual : 0)
        let button = Button {
            click(.node(index))
        } label: {
            ZStack {
                if annotation.landmark || isActive || isHovered || fading {
                    Circle()
                        .fill(RadialGradient(colors: [tint.opacity(0.38 + intensity * 0.24), tint.opacity(0)],
                                             center: .center, startRadius: 0, endRadius: annotation.halo * 1.15))
                        .frame(width: annotation.halo * 2.3, height: annotation.halo * 2.3)
                        .opacity(annotation.landmark || isActive ? 1 : intensity)
                }
                if isActive || isHovered || fading {
                    Circle()
                        .strokeBorder(WorkspaceTheme.rail, lineWidth: 3)
                        .frame(width: annotation.halo - 2, height: annotation.halo - 2)
                        .opacity(isActive ? 1 : intensity)
                    Circle()
                        .strokeBorder(isActive ? WorkspaceTheme.accent : WorkspaceTheme.text,
                                      style: StrokeStyle(lineWidth: 1.5, dash: isActive ? [] : [3, 2]))
                        .frame(width: annotation.halo, height: annotation.halo)
                        .opacity(isActive ? 1 : intensity)
                }
                if !detail && annotation.landmark {
                    kind.glyph(diameter: max(6, annotation.diameter), tint: tint)
                        .background(Circle().fill(WorkspaceTheme.rail).padding(-1.5))
                }
                if detail {
                    kind.glyph(diameter: annotation.diameter, tint: tint)
                    if scan?.indices.contains(index) == true {
                        Circle()
                            .stroke(WorkspaceTheme.text, lineWidth: 1.4)
                            .frame(width: annotation.diameter + 6, height: annotation.diameter + 6)
                    }
                }
                if let number = trail?.visited[index] {
                    let current = trail?.tip == index
                    Text("\(number + 1)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(current ? WorkspaceTheme.canvas : WorkspaceTheme.text)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(current ? WorkspaceTheme.text : WorkspaceTheme.rail, in: Capsule())
                        .overlay { Capsule().strokeBorder(WorkspaceTheme.accent, lineWidth: 1.5) }
                        .shadow(color: WorkspaceTheme.canvas, radius: 2)
                }
            }
            .frame(width: annotation.markerWidth, height: annotation.markerHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(choosingExplanationNote && !canActivate(node) ? 0.30 : 1)
        return fileControl(annotation) { button }
    }

    private func fileControl(_ item: GraphMarks.Item, content: () -> some View) -> some View {
        let index = item.index, node = item.node.index
        let page = destinationPage(index)
        let label = node.graphLabel
        let description = item.fileTitle.map { "\($0)\n\(label)" } ?? label
        let selected = node.path == activeNotePath || trail?.tip == index || scan?.indices.contains(index) == true
        let value = trail?.hint(for: index, in: scene) ?? page.map { "PDF, page \($0)" } ?? GraphNodeKind(node).rawValue
        return content()
            .disabled(!canActivate(node))
            .accessibilityLabel(scene.qualifiers[node.path] != nil ? "\(description), \(node.path.value)" : description)
            .accessibilityValue(value)
            .accessibilityIdentifier("graph-node-\(node.path.value)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityActions {
                if !choosingExplanationNote && node.kind == .note {
                    Button("Open Local Graph") { openLocal(node) }
                } else if !choosingExplanationNote && trail?.arrival(at: index, in: scene)?.incompletePage != true {
                    Button("Show Uses in Notes") { openUses(node, page) }
                }
            }
    }

    private func citation(_ link: GraphScene.Link, note: IndexedNode, source: IndexedNode,
                          page: Int, scale: CGFloat, traced: Bool) -> some View {
        let isHovered = hoveredEdge == link.id
        return Button {
            click(.citation(link.id))
        } label: {
            Text("p. \(page)")
                .font(.system(size: min(max(10 * scale, 9.5), 12), weight: .semibold).monospacedDigit())
                .foregroundStyle(WorkspaceTheme.gold)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(isHovered || traced ? WorkspaceTheme.raised : WorkspaceTheme.panel, in: Capsule())
                .overlay { Capsule().strokeBorder(WorkspaceTheme.gold.opacity(isHovered || traced ? 0.92 : 0.32), lineWidth: 1) }
                .padding(3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(choosingExplanationNote && !canActivate(source) ? 0.25 : 1)
        .disabled(!canClick(.citation(link.id)))
        .help(trail == nil ? "Open \(source.title), page \(page)" : "Citation to \(source.title), page \(page)")
        .accessibilityLabel("Citation from \(note.title) to \(source.title), page \(page)")
        .accessibilityIdentifier("graph-citation-\(link.index.from.value)-\(link.index.to.value)-page-\(page)-\(link.id)")
    }

    private func draw(_ link: GraphScene.Link, traced: Bool, transition: GraphPaint?,
                      in viewport: GraphViewport, into context: GraphicsContext) {
        let kind = link.index.kind
        let plain = (kind == .ordinary ? 0.49 : 0.76) + (touches(link, node: activeNotePath) ? 0.16 : 0)
        let next = trail?.tip != nil && canFollow(link)
        let allowed = trail?.tip == nil || next
        let inspecting = hoveredEdge == nil ? touches(link, node: lit) : hoveredEdge == link.id
        let entering = allowed && (traced || inspecting)
            ? stage.highlight.strength * frame.emphasis(at: lit.flatMap(scene.index)) : 0
        let leaving = allowed && touches(link, node: stage.highlight.previous)
            ? stage.highlight.residual * frame.emphasis(at: stage.highlight.previous.flatMap(scene.index)) : 0
        var amount = allowed && hoveredEdge == link.id ? 1 : min(1, entering + leaving + (next ? frame.branchEmphasis : 0))
        if let overlap = scan?.overlap, let a = scene.index(of: link.index.from), let b = scene.index(of: link.index.to),
           overlap.connects(a, b) { amount = max(amount, overlap.shared.count <= 8 ? 1 : 0.78) }
        if let transition {
            let ink = transition.emerging(scene.routes[link.id], in: frame, opacity: plain, emphasis: amount)
            stroke(link, color: ink.color, opacity: 1, width: CGFloat(ink.style.y) / appearance.lineWidth,
                   in: viewport, into: context)
        } else {
            stroke(link, color: kind.graphColor, opacity: plain, width: 0.96, in: viewport, into: context)
        }
        if amount > 0 {
            stroke(link, color: kind.litColor, opacity: 0.96 * amount * frame.detailAmount,
                   width: 0.96 + (traced ? 1.15 : 0.76) * amount,
                   in: viewport, into: context)
        }
    }

    private func canFollow(_ link: GraphScene.Link) -> Bool {
        guard let trail, let a = scene.index(of: link.index.from), let b = scene.index(of: link.index.to) else { return false }
        return trail.offers(a, b)
    }

    private func stroke(_ link: GraphScene.Link, color: Color, opacity: Double, width: CGFloat,
                        in viewport: GraphViewport, into context: GraphicsContext) {
        let end = link.end
        let control = link.secondControl
        let color = color.opacity(opacity)
        context.stroke(link.path, with: .color(color),
                       style: StrokeStyle(lineWidth: width * appearance.lineWidth, lineCap: .round, dash: link.index.kind.graphDash))

        let dx = end.x - control.x
        let dy = end.y - control.y
        let length = hypot(dx, dy)
        guard appearance.showArrows, length > 0, frame.detailAmount > 0 else { return }
        let size = min(viewport.arrowLength * sqrt(frame.detailAmount), length * 1.5) / length
        let x = dx * size
        let y = dy * size
        var arrow = Path()
        arrow.move(to: end)
        arrow.addLine(to: CGPoint(x: end.x - x - y / 2, y: end.y - y + x / 2))
        arrow.addLine(to: CGPoint(x: end.x - x + y / 2, y: end.y - y - x / 2))
        arrow.closeSubpath()
        context.fill(arrow, with: .color(color.opacity(frame.detailAmount)))
    }

    private func touches(_ link: GraphScene.Link, node: VaultPath?) -> Bool {
        guard let node else { return false }
        return link.index.from == node || link.index.to == node
    }
}
