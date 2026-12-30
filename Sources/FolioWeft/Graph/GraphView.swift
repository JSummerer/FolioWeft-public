import FolioWeftCore
import SwiftUI

struct GraphView: View {
    let graph: IndexedGraph
    let memory: GraphMemory?
    let activeNotePath: VaultPath?
    @Binding var scope: GraphScope
    @Binding var dimension: GraphDimension
    let open: (IndexedNode, Int?, String?) -> Void
    let openLocal: (IndexedNode) -> Void
    let openUses: (IndexedNode, Int?) -> Void
    let explain: (VaultPath, VaultPath) -> Void
    @Binding var showingOptions: Bool
    let findRequest: Int
    var inspectorOpen = false
    var toggleInspector: (() -> Void)? = nil
    var expanded = false
    var toggleExpansion: (() -> Void)? = nil

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var depth = 2
    @State private var explanationSeed: VaultPath?
    @State private var stage = GraphStage()
    @State private var depthBookmarks = GraphDepthBookmarks()
    @State private var filter = GraphFilter()
    @State private var appliedQuery = ""
    @State private var appearance = GraphAppearance()
    @State private var showingFinder = false
    @State private var found: VaultPath?
    @State private var scan: GraphScan?
    @State private var trail: GraphTrail?

    private var spatial: Bool { dimension == .spatial }
    private var animates: Bool { appearance.allowsMotion(reduceMotion: reduceMotion) }
    private var maximumDepth: Int { max(2, graph.nodes.count - 1) }
    private var currentExplanationSeed: VaultPath? {
        explanationSeed == activeNotePath ? explanationSeed : nil
    }
    private var layoutRequest: GraphLayout.Request? {
        var display = filter
        display.query = filter.query.isEmpty ? "" : appliedQuery
        return GraphLayout.Request(graph: graph, scope: scope, activeNotePath: activeNotePath,
                                   depth: min(depth, maximumDepth), filter: display)
    }
    /// The last picture stays visible while its replacement is prepared.
    /// Never act on it: its files, links and pages can be out of date.
    private var isCurrent: Bool {
        guard let picture = stage.picture else { return false }
        return picture.layout.matches(layoutRequest) && picture.reading.activePath == activeNotePath
    }
    private var canFind: Bool { isEnabled && isCurrent && stage.picture?.layout.graph.nodes.isEmpty == false }
    private var currentTrail: GraphTrail? {
        scope == .global && trail?.sceneID == stage.picture?.scene.id ? trail : nil
    }
    private var currentScan: GraphScan? { scan?.pictureID == stage.picture?.id ? scan : nil }

    private func showFinder() {
        guard canFind else { return }
        found = nil
        showingFinder = true
    }

    private func trace(_ action: GraphTrail.Action) {
        guard isEnabled, isCurrent, scope == .global, let layout = stage.picture?.layout else { return }
        if case .end = action {
            trail = nil
            return
        }
        var next: GraphTrail
        if case .start = action {
            explanationSeed = nil
            scan = nil
            next = GraphTrail(layout)
        } else if let currentTrail {
            next = currentTrail
        } else { return }
        next.apply(action, in: layout)
        trail = next
        found = nil
    }

    var body: some View {
        let request = layoutRequest
        let prepareOverview = isEnabled && graph.nodes.count > GraphScene.overviewNodeThreshold
        VStack(spacing: 0) {
            controls
            Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
            // Keep the text field mounted while the filtered scene changes.
            GeometryReader { available in
                // In a wide workspace the panel gets its own strip. In narrow
                // windows let it float instead of squeezing the graph to a sliver.
                let rail = GraphOptions.width + 16
                let reserve = showingOptions && available.size.width - rail >= 340 ? rail : 0
                content(trailingInset: reserve)
                    .frame(width: available.size.width, height: available.size.height)
                if showingOptions {
                    let whole = scope == .global && stage.picture?.layout.isComplete == true
                    GraphOptions(filter: $filter, appearance: $appearance, isLocalScope: scope == .local, spatial: spatial,
                                 close: { showingOptions = false }, memory: memory, whole: whole,
                                 motion: isCurrent && (stage.picture?.scene.nodes.count ?? 0) > 1
                                     ? stage.picture?.motion : nil, fit: {
                                    found = nil
                                    stage.steering.travel(to: GraphCamera(), over: GraphMotion.Entrance.duration)
                                 })
                        .padding(.top, 10)
                        .padding(.trailing, 10)
                        .padding(.bottom, 44)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
        }
        .background(WorkspaceTheme.canvas)
        .onChange(of: findRequest) { showFinder() }
        .onChange(of: activeNotePath) {
            explanationSeed = nil
            found = nil
        }
        .onChange(of: request) {
            found = nil
            scan = nil
            explanationSeed = nil
            showingFinder = false
        }
        .onChange(of: stage.picture?.scene.id) {
            if currentTrail == nil { trail = nil }
        }
        .onChange(of: scope) { trail = nil }
        .onChange(of: dimension) {
            showingFinder = false
            found = nil
            scan = nil
            trail = nil
            explanationSeed = nil
            stage.arrive()
        }
        .onChange(of: maximumDepth) { depth = min(depth, maximumDepth) }
        .task(id: filter.query) {
            // Keep the previous graph visible while the user is still typing.
            if !filter.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(130)) }
                catch { return }
            }
            if !Task.isCancelled { appliedQuery = filter.query }
        }
        .task(id: prepareOverview) {
            if prepareOverview { await GraphOverviewSurface.prepare() }
        }
        .task(id: isEnabled ? request : nil) {
            guard isEnabled, !Task.isCancelled else { return }
            await stage.show(request, active: activeNotePath, appearance: appearance, animate: animates && !spatial, memory: memory)
        }
        .onChange(of: isEnabled && animates && !spatial, initial: true) { _, moves in
            stage.steering.animates = moves
            if !moves { stage.arrive() }
        }
        .onDisappear {
            stage.arrive()
            memory?.capture(from: stage)
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                scopeControls
                Spacer(minLength: 0)
                graphActions
            }
            VStack(alignment: .leading, spacing: 6) {
                scopeControls
                graphActions
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 39, alignment: .leading)
        .background(WorkspaceTheme.panel)
    }

    private var graphActions: some View {
        HStack(spacing: 4) {
            if filter != GraphFilter() {
                Button {
                    filter = GraphFilter()
                } label: {
                    Label("Filtered", systemImage: "xmark.circle")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 7)
                        .frame(height: 26)
                }
                .buttonStyle(WorkspaceToolStyle(selected: true))
                .help("Clear graph filters")
                .accessibilityIdentifier("graph-clear-filter")
            }
            if found != nil || currentScan != nil {
                if found == nil, let scan = currentScan, let picture = stage.picture {
                    Button {
                        guard isCurrent, picture.id == stage.picture?.id else { return }
                        stage.fit(scan.indices, in: picture)
                    } label: { graphIcon("viewfinder") }
                        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                        .help("Fit highlighted files to the window")
                        .accessibilityLabel("Fit highlights")
                        .accessibilityIdentifier("graph-scan-fit")
                }
                Button {
                    if found != nil { found = nil } else { scan = nil }
                } label: {
                    if let scan = currentScan, found == nil {
                        HStack(spacing: 5) {
                            if scan.overlap != nil {
                                Text("\(scan.count) shared").monospacedDigit()
                            } else {
                                Text(verbatim: scan.title).lineLimit(1).frame(maxWidth: 96).truncationMode(.middle)
                                Text("\(scan.count)").monospacedDigit()
                            }
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 7).frame(height: 26)
                    } else { graphIcon("xmark.circle.fill") }
                }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Clear Highlight")
                    .accessibilityValue(currentScan.map { "\($0.title), \($0.count)" } ?? "")
                    .accessibilityIdentifier("graph-clear-find")
                    .help(currentScan.map { "Clear \($0.title)" } ?? "Clear highlight")
            }
            if filter != GraphFilter() || found != nil || currentScan != nil {
                WorkspaceTheme.line.frame(width: 1, height: 14).padding(.horizontal, 2)
            }
            Button {
                if showingFinder { showingFinder = false } else { showFinder() }
            } label: {
                if spatial {
                    Label("Find", systemImage: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 7).frame(height: 26)
                } else { graphIcon("magnifyingglass") }
            }
                .buttonStyle(WorkspaceToolStyle(selected: showingFinder))
                .disabled(!canFind)
                .help("Find in Graph (⌥⌘F)")
                .accessibilityLabel("Find in Graph")
                .accessibilityIdentifier("graph-find")
                .popover(isPresented: $showingFinder, arrowEdge: .bottom) {
                    if let picture = stage.picture {
                        GraphFinder(nodes: picture.layout.graph.nodes, preview: picture.preview,
                                    highlight: !spatial && scope == .global && currentTrail == nil ? { matches in
                            guard picture.id == stage.picture?.id, isCurrent else { return }
                            scan = GraphScan(picture: picture, matches: matches)
                            showingFinder = false
                        } : nil) { path in
                            guard picture.id == stage.picture?.id, isCurrent else { return }
                            scan = nil
                            showingFinder = false
                            found = path
                        }
                        .id(picture.id)
                    }
                }
            Button { showingOptions.toggle() } label: { graphIcon("slider.horizontal.3") }
                .buttonStyle(WorkspaceToolStyle(selected: showingOptions))
                .help(spatial ? "Graph filters, color groups and appearance" : "Graph filters, color groups, appearance and forces")
                .accessibilityLabel("Graph Settings")
                .accessibilityIdentifier("graph-settings")
            WorkspaceTheme.line.frame(width: 1, height: 14).padding(.horizontal, 2)
            if !spatial, scope == .global, currentExplanationSeed == nil {
                let tracing = currentTrail != nil
                let scene = stage.picture?.scene
                let origin = found.flatMap { scene?.index(of: $0) } ?? currentScan?.hub
                let start = origin.flatMap { scene?.nodes[$0].index.graphLabel }
                Button { trace(tracing ? .end : .start(origin)) } label: {
                    Label("Trace", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 7).frame(height: 26)
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: tracing))
                .disabled(!canFind)
                .help(tracing ? "End trace (Esc)" : start.map { "Trace from \($0) (experimental)" }
                      ?? "Trace a path through visible links, one step at a time (experimental)")
                .keyboardShortcut(tracing && found == nil && currentTrail?.choices == nil ? .cancelAction : nil)
                .accessibilityLabel(tracing ? "End trace" : start.map { "Trace from \($0)" } ?? "Trace a path")
                .accessibilityIdentifier("graph-trace")
            }
            if currentTrail == nil { explanationControls }
            if let toggleInspector {
                WorkspaceTheme.line.frame(width: 1, height: 14).padding(.horizontal, 2)
                let title = inspectorOpen ? "Hide Connections" : "Show Connections"
                Button(action: toggleInspector) { graphIcon("sidebar.right") }
                    .buttonStyle(WorkspaceToolStyle(selected: inspectorOpen))
                    .help(title)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("graph-toggle-inspector")
            }
            if let toggleExpansion {
                let title = expanded ? "Restore sidebars" : "Expand graph"
                Button(action: toggleExpansion) {
                    graphIcon(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(WorkspaceToolStyle(selected: expanded))
                .help(title)
                .accessibilityLabel(title)
                .accessibilityIdentifier("graph-expand")
            }
        }
        .fixedSize()
    }

    private var scopeControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                graphPickers
                scopeOptions
            }.fixedSize()
            VStack(alignment: .leading, spacing: 5) {
                graphPickers
                scopeOptions
            }
        }
    }

    private var graphPickers: some View {
        HStack(spacing: 10) {
            Picker("Graph scope", selection: $scope) {
                ForEach(GraphScope.allCases, id: \.self) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.regular)
            .accessibilityIdentifier("graph-scope")
            .frame(width: 140)

            HStack(spacing: 1) {
                dimensionButton(.flat, icon: "square", help: "Show the flat graph")
                dimensionButton(.spatial, icon: "cube", help: "Explore tree depth and link steps in 3D (⌥⌘G)")
            }
            .padding(2)
            .background(WorkspaceTheme.rail, in: RoundedRectangle(cornerRadius: 6))
        }
        .fixedSize()
    }

    private func dimensionButton(_ value: GraphDimension, icon: String, help: String) -> some View {
        Button { dimension = value } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(value.rawValue)
            }
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 54, height: 24)
        }
        .buttonStyle(WorkspaceToolStyle(selected: dimension == value))
        .accessibilityLabel(value.rawValue + " Graph")
        .accessibilityAddTraits(dimension == value ? .isSelected : [])
        .accessibilityIdentifier(value == .spatial ? "graph-3d" : "graph-2d")
        .help(help)
    }

    private var scopeOptions: some View {
        HStack(spacing: 10) {
            if !spatial, scope == .global, let picture = stage.picture, picture.scene.canScan, currentTrail == nil {
                GraphScanMenu(picture: picture, appearance: appearance, pinned: currentScan?.hub, scan: { marks in
                    guard picture.id == stage.picture?.id, isCurrent else { return }
                    found = nil
                    scan = marks
                }, fitNetwork: {
                    guard picture.id == stage.picture?.id, isCurrent else { return }
                    found = nil
                    scan = nil
                    stage.fit(picture.scene.largestNetwork, in: picture)
                }, locate: { path in
                    guard picture.id == stage.picture?.id, isCurrent else { return }
                    scan = nil
                    found = path
                })
                .id(picture.id)
                .disabled(!canFind)
            }

            if scope == .local {
                HStack(spacing: 2) {
                    Button { depth = max(1, depth - 1) } label: { graphIcon("minus") }
                        .disabled(depth == 1)
                        .accessibilityLabel("Decrease Graph Depth")
                        .accessibilityIdentifier("graph-depth-decrease")
                        .help("Decrease graph depth")
                    Text(spatial ? "Within \(depth) \(depth == 1 ? "link" : "links")" : "Depth \(depth)")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityIdentifier("graph-depth")
                    Button { depth += 1 } label: { graphIcon("plus") }
                        .disabled(depth >= maximumDepth)
                        .accessibilityLabel("Increase Graph Depth")
                        .accessibilityIdentifier("graph-depth-increase")
                        .help("Increase graph depth")
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.muted))
                if let activeNotePath {
                    HStack(spacing: 5) {
                        PixelGlyph.note.foregroundStyle(WorkspaceTheme.accent).accessibilityHidden(true)
                        Text((activeNotePath.name as NSString).deletingPathExtension)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 190, alignment: .leading)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(WorkspaceTheme.raised, in: PixelPlate())
                    .help("Local graph centered on \(activeNotePath.value)")
                    .accessibilityLabel("Local graph anchor: \((activeNotePath.name as NSString).deletingPathExtension)")
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var explanationControls: some View {
        if let seed = currentExplanationSeed {
            let seedName = (seed.name as NSString).deletingPathExtension
            HStack(spacing: 8) {
                Label("Choose second note for \(seedName)", systemImage: "cursorarrow.click")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .leading)
                    .accessibilityIdentifier("graph-explanation-selection")
                Button {
                    explanationSeed = nil
                } label: {
                    Text("Cancel")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 7)
                        .frame(height: 26)
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
                .keyboardShortcut(found == nil && currentScan == nil ? .cancelAction : nil)
                .accessibilityIdentifier("graph-cancel-explanation")
            }
            .fixedSize()
        } else {
            let helpText = canChooseSecondNote
                ? "Explain a connection to the active note"
                : (activeNotePath == nil
                    ? "Open a note first to explain a connection"
                    : "At least two visible notes are needed to explain a connection")
            Button {
                guard isCurrent else { return }
                explanationSeed = activeNotePath
            } label: {
                Label("Explain", systemImage: "text.bubble")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
            .disabled(!canChooseSecondNote)
            .help(helpText)
            .accessibilityLabel("Explain Connection…")
            .accessibilityIdentifier("graph-explain-connection")
            .fixedSize()
        }
    }

    private var canChooseSecondNote: Bool {
        guard let activeNotePath, let scene = stage.picture?.scene else { return false }
        return scene.noteCount > (scene.node(at: activeNotePath) == nil ? 0 : 1)
    }

    @ViewBuilder private func content(trailingInset: CGFloat) -> some View {
        if scope == .local, activeNotePath == nil {
            ContentUnavailableView {
                Label("Open a note to see its local graph", systemImage: "point.3.connected.trianglepath.dotted")
            } actions: {
                Button("Show Global Graph") { scope = .global }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.trailing, trailingInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let picture = stage.picture {
            if picture.layout.graph.nodes.isEmpty {
                ContentUnavailableView {
                    Label(filter == GraphFilter() ? "No notes or PDFs to show" : "No matches for these graph filters",
                          systemImage: "point.3.connected.trianglepath.dotted")
                } actions: {
                    if filter != GraphFilter() {
                        Button("Clear Filters") { filter = GraphFilter() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.trailing, trailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    if spatial {
                        GraphDepthWorkspace(picture: picture, bookmarks: depthBookmarks, found: $found, appearance: appearance,
                                            choosingExplanationNote: currentExplanationSeed != nil) { node, page, heading in
                            guard isEnabled, spatial, isCurrent, picture.id == stage.picture?.id,
                                  picture.reading.id == stage.picture?.reading.id else { return }
                            activate(node, page: page, heading: heading)
                        }
                        .id(picture.id)
                        .disabled(!isCurrent)
                        .padding(.trailing, trailingInset)
                    } else {
                        flatWorkspace(picture, trailingInset: trailingInset)
                            .id(picture.scene.id)
                    }
                }
                // A background Global tab can outlive several note changes.
                // Resolve its pages again only once it is visible.
                .task(id: ReadingRequest(active: activeNotePath, picture: picture.id, visible: isEnabled)) {
                    if isEnabled { await stage.read(for: activeNotePath) }
                }
                .task(id: appearance.groups) { await recolor() }
            }
        } else {
            ProgressView("Arranging graph")
                .padding(.trailing, trailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("graph-arranging")
        }
    }

    private func flatWorkspace(_ picture: GraphStage.Picture, trailingInset: CGFloat) -> some View {
        let expected = currentTrail?.id
        return GraphWorkspace(picture: picture, stage: stage, trailingInset: trailingInset,
                               found: $found, appearance: appearance, scan: currentScan, trail: currentTrail, trace: { action in
                                   guard picture.scene.id == stage.picture?.scene.id, expected == currentTrail?.id else { return }
                                   trace(action)
                               },
                               choosingExplanationNote: currentExplanationSeed != nil,
                               canActivate: canActivate, openLocal: { node in
                                   guard isCurrent, currentExplanationSeed == nil else { return }
                                   openLocal(node)
                               }, openUses: { node, page in
                                   guard isCurrent, currentExplanationSeed == nil else { return }
                                   openUses(node, page)
                               }) { node, page in
            activate(node, page: page)
        }
    }

    private struct ReadingRequest: Equatable {
        let active: VaultPath?
        let picture: UUID
        let visible: Bool
    }

    private func recolor() async {
        if graph.nodes.count > 1_000 && !appearance.groups.isEmpty {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        await stage.color(appearance)
    }

    private func canActivate(_ node: IndexedNode) -> Bool {
        guard let first = currentExplanationSeed else { return true }
        return node.kind == .note && node.path != first
    }

    private func activate(_ node: IndexedNode, page: Int?, heading: String? = nil) {
        guard isCurrent, canActivate(node) else { return }
        if let first = currentExplanationSeed {
            explanationSeed = nil
            explain(first, node.path)
        } else {
            let link = stage.picture.flatMap { picture in
                picture.scene.index(of: node.path).flatMap { currentTrail?.arrival(at: $0, in: picture.scene) }
            }
            guard page != nil || link?.incompletePage != true else { return }
            open(node, page, heading ?? link?.noteAnchor)
        }
    }
}

func graphIcon(_ name: String) -> some View {
    Image(systemName: name)
        .font(.system(size: 12, weight: .medium))
        .frame(width: 26, height: 26)
}
