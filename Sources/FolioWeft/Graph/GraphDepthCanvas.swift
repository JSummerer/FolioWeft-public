import FolioWeftCore
import SwiftUI

/// Keep the last visible hover and inspector link while input clears the
/// pointer. File and edge indices belong to just one scene and selection.
struct GraphDepthHighlight: Equatable {
    private let scene: UUID
    private let scope: GraphCloudScope?
    private let selected: Int
    let hovered: Int?
    let edge: Int?
    var focus: Int { hovered ?? selected }

    init(frame: GraphDepthFrame, selected: Int, hovered: Int?, edge: Int?,
         pendingFlight: Bool = false, settled: Self?) {
        scene = frame.map.scene.id
        scope = frame.subset?.scope
        self.selected = selected
        if frame.moving || pendingFlight, let settled, settled.scene == scene, settled.scope == scope,
           settled.selected == selected {
            self.hovered = settled.hovered
            self.edge = settled.edge
        } else {
            self.hovered = hovered
            self.edge = edge
        }
    }
}

struct GraphDepthCanvas: View {
    let frame: GraphDepthFrame
    let colors: GraphPalette
    let mesh: GraphMeshCache
    let reading: UUID
    @Binding var navigation: GraphDepthNavigation
    let motion: GraphCloudMotion
    let animateCloud: Bool
    let selected: Int
    let anchor: Int
    let request: GraphDepthDisplay.Request
    let back: () -> Void
    let forward: () -> Void
    let up: () -> Void
    let preview: GraphMenuPreview
    let select: (Int) -> Void
    let open: (Int) -> Void
    @State private var pointer: Int?
    @State private var settled: GraphDepthHighlight?
    @Environment(\.isEnabled) private var isEnabled

    private var map: GraphDepthMap { frame.map }

    private func point(at id: Int?) {
        motion.titles.deferredHover = nil
        if pointer != id { pointer = id }
    }

    private var tracedEdge: GraphScene.Route? {
        guard isEnabled, frame.step == nil, frame.slice.overview, let edge = preview.row?.edge, let route = map.route(edge),
              frame.includes(route.from), frame.includes(route.to),
              route.from == selected || route.to == selected else { return nil }
        return route
    }

    private var hovered: Int? {
        guard isEnabled, frame.step == nil else { return nil }
        if let path = preview.path, let id = map.scene.index(of: path) {
            let item = frame.slice.axis == .links ? id : map.ancestor(id, through: frame.slice.maximum)
            return frame.slice.includes(item) && frame.includes(item) ? item : nil
        }
        guard let pointer, frame.slice.includes(pointer), frame.includes(pointer) else { return nil }
        return pointer
    }

    var body: some View {
        let cloud = frame.lens != nil
        let showTitles = !cloud || motion.titles.visible
        let hovered = showTitles ? self.hovered : nil
        // A keyboard choice is deliberate. A pointer can cross many
        // dots, hub rows or link rows on its way to the intended one.
        let keyboardPreview = preview.hovered == nil && preview.path != nil
        let deliberate = !cloud || keyboardPreview || motion.titles.inspected == hovered
        let read = deliberate ? hovered : nil
        let tracedEdge = !cloud || read != nil ? self.tracedEdge : nil
        let route = Set(frame.slice.linkPath)
        // The same list owns drawing, accessibility and pointer hits.
        // Don't lay out or hit invisible names while the camera is moving.
        let labels = showTitles ? frame.labels(selected: selected, hovered: read, anchor: anchor) : []
        let boxes = frame.slice.overview ? [:] : Dictionary(uniqueKeysWithValues:
            labels.filter { !$0.leader }.map { ($0.id, $0.rect) })
        // Keyboard zoom can clear the pointer one update before the
        // destination's onChange starts presenting the flight.
        let pendingFlight = animateCloud && navigation.current.camera != frame.camera
        let highlight = GraphDepthHighlight(frame: frame, selected: selected, hovered: hovered,
                                            edge: tracedEdge?.id, pendingFlight: pendingFlight,
                                            settled: isEnabled ? settled : nil)
        // The zoom ring follows the cursor ray. It needn't change which
        // connections were being read when movement began.
        let marked = showTitles ? hovered : motion.titles.aimed ?? highlight.hovered
        let overlays = frame.overlayTargets(selected: selected, hovered: marked, anchor: anchor)
        let ink = GraphDepthDrawing(frame: frame, colors: colors, selected: selected, hovered: marked,
                                   focus: highlight.focus, anchor: anchor,
                                   routing: GraphDepthRouting(boxes: boxes, levels: frame.slice.levels))
        let trace = tracedEdge.map { edge in
            GraphDepthLinkPreview(ink: ink, edge: edge, selection: labels.first { $0.id == selected })
        }
        let focused = map.isFolder(highlight.focus) ? nil : highlight.focus
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                ink.floors(context)
                ink.lines(context)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(!showTitles ? "Moving through Cloud" : cloud ?
                "3D graph. WASD to move, right-drag or Control-drag to look. Drag to orbit, Shift-drag to pan." :
                "3D graph. Drag to orbit, Shift-drag to pan. Use List to browse every item.")
            .accessibilityIdentifier("graph-3d-canvas")
            if let overview = frame.overview {
                GraphOverviewSurface(frame: overview, colors: colors, focus: focused, cache: mesh,
                                     steering: frame.exploring && frame.moving,
                                     timing: GraphFrameTiming(frame, selected: selected))
            }
            GraphDepthLight()
            Canvas { context, size in
                // Keep the annotation layer anchored to the entire pane. Tight
                // ink bounds change during orbit as markers cross the edges.
                let pane = Path(CGRect(origin: .zero, size: size))
                context.clip(to: pane)
                var leaders = Path()
                for label in labels where label.leader {
                    let point = label.exit?.end ?? frame.points[label.id]
                    let x = min(label.rect.maxX, max(label.rect.minX, point.x))
                    let y = min(label.rect.maxY, max(label.rect.minY, point.y))
                    leaders.move(to: point)
                    leaders.addLine(to: CGPoint(x: x, y: y))
                }
                context.stroke(leaders, with: .color(WorkspaceTheme.muted.opacity(0.7)), lineWidth: 0.9)
                ink.markers(context, overlays: overlays)
                if !showTitles, let edge = highlight.edge.flatMap(map.route) {
                    let link = GraphDepthLink(frame: frame, edge: edge)
                    if let segment = link.segment { link.draw(segment, in: context, style: .traced) }
                }
            }
            .accessibilityHidden(true)
            if frame.exploring && frame.moving { GraphCloudSight() }
            if let trace { trace.allowsHitTesting(false) }
            ZStack(alignment: .topLeading) {
                ForEach(labels) { label in
                    name(label, hovered: hovered, traced: route.contains(label.id))
                        .opacity(trace == nil || (trace?.keepsSelection == true && label.id == selected) ? 1 : 0)
                        .transition(.identity)
                }
            }
            .frame(width: frame.projection.size.width, height: frame.projection.size.height, alignment: .topLeading)
            .opacity(showTitles ? 1 : 0)
            .animation(animateCloud && showTitles
                       ? .easeInOut(duration: GraphCloudTitles.fade) : nil, value: showTitles)
            GraphDepthInput(reading: reading, request: request, navigation: $navigation, motion: motion,
                            animateCloud: animateCloud, frame: frame,
                            hit: { frame.hit($0, labels: labels, overlays: overlays) },
                            hover: point, select: select, open: open, selected: selected,
                            back: back, forward: forward, up: up)
                .frame(width: frame.projection.size.width, height: frame.projection.size.height)
                .accessibilityHidden(true)
            if frame.exploring, showTitles, let lens = frame.lens, let cloud = frame.slice.cloud,
               !frame.hasVisibleFile {
                let origin = selected
                VStack(spacing: 9) {
                    Text("No files in view").font(.callout).foregroundStyle(WorkspaceTheme.muted)
                    Button {
                        navigation.current.camera.face(cloud.points[origin], in: lens)
                    } label: {
                        Label(origin == map.root ? "Face graph" : "Face selection", systemImage: "location.north")
                    }
                    .help("Turn toward the files without changing your position")
                    .accessibilityIdentifier("graph-3d-face")
                }
                .position(x: frame.projection.center.x, y: frame.projection.center.y)
            }
            if trace == nil, showTitles, let read {
                let item = map.items[read]
                Text(verbatim: item.path.isEmpty ? "Vault" : item.path)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(WorkspaceTheme.panel.opacity(0.94), in: RoundedRectangle(cornerRadius: 5))
                    .padding(8)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("graph-3d-hover")
            }
        }
        .frame(width: frame.projection.size.width, height: frame.projection.size.height, alignment: .topLeading)
        .clipped()
        .onChange(of: highlight, initial: true) {
            if showTitles { settled = highlight }
        }
        .onChange(of: hovered, initial: true) {
            if cloud { motion.titles.hover(hovered) }
        }
        .onChange(of: showTitles) {
            guard cloud, showTitles, isEnabled, let location = motion.titles.deferredHover else { return }
            let item = frame.hit(location, labels: labels, overlays: overlays)
            point(at: item?.id)
            if item != nil { NSCursor.pointingHand.set() }
        }
        .onChange(of: navigation.current.camera) { point(at: nil) }
        .onChange(of: request) { point(at: nil) }
        .onChange(of: frame.projection.size) { point(at: nil) }
        .onChange(of: anchor) { point(at: nil) }
        .onChange(of: isEnabled) { point(at: nil) }
    }

    private func name(_ label: GraphDepthFrame.Label, hovered: Int?, traced: Bool) -> some View {
        let item = map.items[label.id]
        let active = label.id == selected || label.id == hovered
        let folder = map.isFolder(label.id)
        let color = folder ? WorkspaceTheme.mint : (traced ? WorkspaceTheme.gold : WorkspaceTheme.text)
        let box = RoundedRectangle(cornerRadius: frame.slice.overview ? 5 : 10, style: .continuous)
        return Button { select(label.id) } label: {
            Group {
                if let exit = label.exit {
                    HStack(spacing: 5) {
                        Image(systemName: exit.incoming ? "arrow.down.left" : "link")
                            .foregroundStyle(WorkspaceTheme.accent)
                        Text(verbatim: label.text).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 6)
                    .help(exit.incoming ? "Visit the file that links here" : "Follow the outgoing link")
                    .foregroundStyle(exit.incoming ? WorkspaceTheme.muted : WorkspaceTheme.text)
                } else if frame.slice.overview {
                    Text(verbatim: label.text)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(color).lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
                } else {
                    node(label, folder: folder, traced: traced)
                }
            }
            .frame(width: label.rect.width, height: label.rect.height)
            .background(frame.slice.overview ? WorkspaceTheme.canvas.opacity(0.84) : WorkspaceTheme.panel, in: box)
            .background {
                if !frame.slice.overview {
                    box.fill(WorkspaceTheme.line).offset(y: 2)
                        .shadow(color: .black.opacity(0.13), radius: 5, y: 3)
                }
            }
            .overlay {
                let tint = folder ? WorkspaceTheme.mint : (traced ? WorkspaceTheme.gold : WorkspaceTheme.accent)
                if active || !frame.slice.overview || label.exit != nil {
                    box.fill(tint.opacity(active ? 0.13 : 0.03))
                    box.strokeBorder(tint.opacity(active ? 0.95 : 0.37), lineWidth: active ? 1.65 : 0.9)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.path.isEmpty ? "Vault" : item.path)
        .accessibilityValue(label.exit?.incoming == true ? "Incoming link outside the view" :
            label.exit != nil ? "Outgoing link outside the view" :
            folder ? item.fileCount : map.scene.markers[label.id].kind.rawValue)
        .accessibilityHint(folder ? "Enter the folder with Return or a double click." : "Open with Return or a double click.")
        .accessibilityAction(named: Text(folder ? "Explore folder" : "Open file")) { open(label.id) }
        .accessibilityIdentifier("graph-3d-item-" + (item.path.isEmpty ? "/" : item.path))
        .accessibilityAddTraits(label.id == selected ? .isSelected : [])
        .position(x: label.rect.midX, y: label.rect.midY)
    }

    private func node(_ label: GraphDepthFrame.Label, folder: Bool, traced: Bool) -> some View {
        let id = label.id, item = map.items[id]
        let details = folder && label.rect.height >= 44
        return HStack(spacing: 7) {
            if folder {
                Image(systemName: id == map.root ? "tray.2.fill" : "folder.fill")
                    .font(.system(size: details ? 16 : 13)).foregroundStyle(WorkspaceTheme.mint)
            } else {
                let tint = colors[id] ?? map.scene.hubColor(id, appearance: frame.appearance)
                map.scene.markers[id].kind.glyph(diameter: 9 * min(1.4, frame.appearance.nodeSize), tint: tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: label.text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(traced ? WorkspaceTheme.gold : WorkspaceTheme.text)
                    .lineLimit(!folder && label.rect.height >= 36 ? 2 : 1)
                    .truncationMode(.middle).multilineTextAlignment(.leading)
                if details {
                    Text(verbatim: item.fileCount)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(WorkspaceTheme.muted)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.trailing, label.disclosure ? GraphDepthFrame.Label.disclosureWidth - 6 : 0)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .trailing) {
            if label.disclosure {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(WorkspaceTheme.mint)
                    .frame(width: GraphDepthFrame.Label.disclosureWidth)
            }
        }
    }
}

// Neither the pane lighting nor the sight follows the camera. Keep their
// drawing independent of the changing marker positions.
private struct GraphDepthLight: View {
    var body: some View {
        Canvas { context, size in
            let pane = Path(CGRect(origin: .zero, size: size))
            let light = Gradient(colors: [WorkspaceTheme.accent.opacity(0.055), .clear])
            context.fill(pane, with: .radialGradient(light, center: CGPoint(x: size.width / 2, y: size.height / 2),
                                                     startRadius: 20, endRadius: max(30, size.width * 0.6)))
        }
        .accessibilityHidden(true)
    }
}

private struct GraphCloudSight: View {
    var body: some View {
        Canvas { context, size in
            // A fixed sight line while steering, distinct from a file.
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            var guide = Path()
            for side: CGFloat in [-1, 1] {
                guide.move(to: CGPoint(x: center.x + 3 * side, y: center.y))
                guide.addLine(to: CGPoint(x: center.x + 7 * side, y: center.y))
                guide.move(to: CGPoint(x: center.x, y: center.y + 3 * side))
                guide.addLine(to: CGPoint(x: center.x, y: center.y + 7 * side))
            }
            context.stroke(guide, with: .color(WorkspaceTheme.canvas.opacity(0.7)), lineWidth: 3)
            context.stroke(guide, with: .color(WorkspaceTheme.text.opacity(0.8)), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}
