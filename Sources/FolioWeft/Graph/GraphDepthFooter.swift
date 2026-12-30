import SwiftUI

struct GraphDepthFooter: View {
    let display: GraphDepthDisplay
    @Binding var navigation: GraphDepthNavigation
    let motion: GraphCloudMotion
    let level: (Int, Bool) -> Void
    @State private var showHelp = false
    @State private var continuingDrag = false

    private var state: GraphDepthNavigation.Location { navigation.current }
    private var exploring: Bool { navigation.exploring || motion.departing }
    private var slice: GraphDepthSlice { display.slice }

    var body: some View {
        VStack(spacing: 7) {
            if !state.list && !slice.needsRouteReader {
                HStack(spacing: 6) {
                    hint
                    Spacer(minLength: 0)
                    zoom
                }
                .lineLimit(1)
                .foregroundStyle(WorkspaceTheme.muted)
                .font(.system(size: 12))
            }
            WorkspaceTheme.line.frame(height: 1)
            HStack(spacing: 9) {
                if state.list {
                    Text("Return to reveal in 3D").foregroundStyle(WorkspaceTheme.muted)
                } else if slice.comparing {
                    Text("\(slice.treePath.count - 1) tree steps").foregroundStyle(WorkspaceTheme.mint)
                    Text(slice.linkPath.isEmpty ? "No link path" : "\(slice.linkPath.count - 1) \(slice.linkPath.count == 2 ? "link" : "links")")
                        .foregroundStyle(WorkspaceTheme.gold)
                } else if !slice.overview && (slice.axis == .tree || slice.page != nil) {
                    levelControl
                } else if slice.overview {
                    if exploring {
                        let origin = state.selected == display.map.root ? "overview" : display.map.graphTitle(state.selected)
                        Label("Exploring from \(origin)", systemImage: "location.north")
                            .truncationMode(.middle).foregroundStyle(WorkspaceTheme.accent)
                            .accessibilityIdentifier("graph-3d-roaming")
                    } else if let subset = display.subset {
                        let hidden = display.map.root - subset.files.count
                        Text("\(hidden) other \(hidden == 1 ? "file" : "files") hidden")
                            .foregroundStyle(WorkspaceTheme.muted)
                    } else if state.camera.focus != nil, display.map.scene.nodes.indices.contains(state.selected) {
                        let count = display.map.scene.neighbors[state.selected].count
                        Text("\(count) connected \(count == 1 ? "file" : "files") highlighted")
                            .foregroundStyle(WorkspaceTheme.muted)
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: "circle.dashed").foregroundStyle(WorkspaceTheme.accent)
                            Text("Start · \(display.map.graphTitle(display.links.anchor))").truncationMode(.middle)
                        }
                        .foregroundStyle(WorkspaceTheme.muted)
                        .help("The dashed ring marks the starting file for counting links.")
                    }
                } else {
                    Text("Links count in either direction").foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer(minLength: 0)
                let files = display.subset?.files.count ?? display.map.root
                let links = display.subset?.routes.count ?? display.map.scene.routes.count
                Text("\(files) \(files == 1 ? "file" : "files") · \(links) \(links == 1 ? "link" : "links")")
                    .layoutPriority(1)
                    .accessibilityIdentifier("graph-3d-counts")
                    .help(display.subset == nil ? "Totals for this graph with the current filters" : "Files and links inside the isolated group")
                Button { showHelp.toggle() } label: { graphIcon("questionmark.circle") }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.muted))
                    .help("Reading the 3D graph")
                    .accessibilityLabel("How to read the 3D graph")
                    .accessibilityIdentifier("graph-3d-help")
                    .popover(isPresented: $showHelp) { GraphDepthHelp(scene: display.map.scene) }
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .frame(height: 26)
        }
        .padding(.horizontal, 13).padding(.bottom, 8)
    }

    @ViewBuilder private var hint: some View {
        if slice.grouped {
            ViewThatFits(in: .horizontal) {
                Text("Double-click to enter a folder · Select it to see its links")
                Text("Double-click a folder to enter")
                Text("Double-click to enter")
            }
            .help("\(slice.arrows.count) grouped arrows. \(slice.internalLinks) links stay inside groups. Arrows at a folder can belong to different files.")
        } else if state.camera.viewpoint == .map {
            Text("Drag to pan · Scroll to zoom")
        } else if exploring {
            HStack(spacing: 8) {
                Button {
                    if motion.departing { motion.move(to: state.camera) }
                    else { navigation.returnFromExploring() }
                } label: {
                    Label("Esc to return", systemImage: "arrow.uturn.backward")
                        .padding(.horizontal, 6).frame(height: 24)
                }
                .buttonStyle(WorkspaceToolStyle(selected: true))
                .help("Return to the camera position before exploring")
                .accessibilityIdentifier("graph-3d-return")
                .fixedSize()
                ViewThatFits(in: .horizontal) {
                    Text("WASD to move · Q down · E up · Shift for speed · Right-drag or Control-drag to look")
                    Text("WASD · Q down · E up · Right-drag or Control-drag to look")
                    Text("WASD · Right-drag or Control-drag to look")
                    Text("WASD · Q / E down and up")
                    Text("WASD")
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        } else if state.camera.viewpoint == .cloud {
            ViewThatFits(in: .horizontal) {
                Text("Drag to orbit · Right-drag or Control-drag to look · WASD to move · Scroll to zoom · Click to focus")
                Text("Click to focus · Right-drag or Control-drag to look · WASD to move")
                Text("WASD to move · Right-drag or Control-drag to look")
                Text("WASD · Right-drag to look")
                Text("WASD")
            }
            .help("Click the graph to use WASD. Right-drag or Control-drag to look around. Double-click a file to open it.")
        } else if slice.comparing {
            Text("Mint follows folders · Gold follows links")
        } else {
            ViewThatFits(in: .horizontal) {
                Text("Drag to orbit · Shift-drag to pan · Double-click to open")
                Text("Drag to orbit · Shift-drag to pan")
                Text("Drag to orbit")
            }
        }
    }

    private var levelControl: some View {
        let map = display.map, tree = slice.axis == .tree
        let minLevel = tree ? map.levels[slice.folder] + 1 : 0
        let maxLevel = tree ? map.items[slice.folder].deepest : display.links.rows.count - 1
        let limit = min(maxLevel, max(minLevel, state.query.through ?? slice.maximum))
        return HStack(spacing: 5) {
            let name = tree ? "Levels \(min(slice.first, limit))–" : "Step "
            let last = tree ? maxLevel : (slice.unreachable.map { $0 - 1 } ?? maxLevel)
            let title = !tree && limit == slice.unreachable ? "No path" : "\(name)\(limit) / \(last)"
            if last > minLevel {
                GraphDepthRangeButton(title: title, destination: tree ? "level" : "step",
                                      bounds: minLevel...last, identifier: "graph-3d-level") { level($0, false) }
            } else {
                Text(verbatim: title).fixedSize().accessibilityIdentifier("graph-3d-level")
            }
            if maxLevel > minLevel {
                Button { level(limit - 1, false) } label: { graphIcon("minus") }
                    .disabled(limit == minLevel)
                    .accessibilityLabel("Previous level")
                    .accessibilityIdentifier("graph-3d-less")
                // A stepped NSSlider adds a tick for *every* step, which
                // can be thousands of marks on a long link chain.
                Slider(value: Binding(get: { Double(limit) }, set: { value in
                    let position = Int(value.rounded())
                    guard position != limit else { return }
                    level(position, continuingDrag)
                    continuingDrag = true
                }), in: Double(minLevel)...Double(maxLevel),
                       onEditingChanged: { if !$0 { continuingDrag = false } })
                    .frame(minWidth: 42, idealWidth: 130, maxWidth: 180)
                    .accessibilityLabel(tree ? "Show to tree level" : "Show link step")
                    .accessibilityIdentifier("graph-3d-slider")
                Button { level(limit + 1, false) } label: { graphIcon("plus") }
                    .disabled(limit == maxLevel)
                    .accessibilityLabel("Next level")
                    .accessibilityIdentifier("graph-3d-more")
            }
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
    }

    private var zoom: some View {
        HStack(spacing: 2) {
            Button { navigation.current.camera.zoom(by: 1 / 1.2) } label: { graphIcon("minus") }
                .accessibilityLabel("Zoom out").accessibilityIdentifier("graph-3d-zoom-out")
            Text(Double(state.camera.pan.zoom).formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().frame(minWidth: 42)
                .accessibilityIdentifier("graph-3d-zoom")
            Button { navigation.current.camera.zoom(by: 1.2) } label: { graphIcon("plus") }
                .accessibilityLabel("Zoom in").accessibilityIdentifier("graph-3d-zoom-in")
            Button { navigation.resetCamera() } label: {
                HStack(spacing: 1) {
                    graphIcon("arrow.up.left.and.down.right.magnifyingglass")
                    if slice.overview { Text("Fit all").padding(.trailing, 5) }
                }
            }
                .accessibilityLabel("Reset 3D camera").accessibilityIdentifier("graph-3d-fit")
                .help(display.subset == nil ? "Reset camera (0)" : "Show all files and reset the camera (0)")
        }
        .buttonStyle(WorkspaceToolStyle()).fixedSize()
        .padding(.horizontal, 3).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 5))
    }
}
