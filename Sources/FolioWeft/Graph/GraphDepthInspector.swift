import FolioWeftCore
import SwiftUI

struct GraphDepthHelp: View {
    let scene: GraphScene

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Tree depth", systemImage: "folder").foregroundStyle(WorkspaceTheme.mint).bold()
            Text("Each level counts one step from the vault. Mint branches show what’s inside. Double-click a folder to go in. Select a folder to inspect the files behind its arrows.")
            Label("Link steps", systemImage: "link").foregroundStyle(WorkspaceTheme.accent).bold()
            Text("Start at 0 and count links in either direction. A dash means no path through the visible files. Choose a file, use it as the start, then select another to compare both paths.")
            ForEach(IndexedEdge.Kind.allCases.filter { scene.edgeKinds.contains($0) }, id: \.self) { kind in
                HStack {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 5))
                        p.addLine(to: CGPoint(x: 26, y: 5))
                    }
                    .stroke(kind.litColor, style: StrokeStyle(lineWidth: 2, dash: kind.graphDash))
                    .frame(width: 26, height: 10)
                    Text(kind.graphLabel)
                }
            }
            Divider()
            Label("Move through Cloud", systemImage: "move.3d").bold()
            Text("Click the canvas. Right-drag or Control-drag to look around. W/S move forward and back, A/D move sideways, Q/E move down and up. Hold Shift to speed up. Esc returns to where you started.")
            Text("Click a file to center it. Under Show only, choose its cluster or its direct links. Show all keeps your camera position. Double-click a file to open it.")
            Text("Drag or use arrows to orbit. Add Shift to pan. Scroll, pinch or press + or − to zoom. Press 0 to fit all. Use [ and ] for history, Return to open, Delete to go up and ⌥⌘F to find a file.")
            Text("Orbit and Side show levels. Cloud groups files around hubs. Map shows the 2D positions. List searches paths.")
                .foregroundStyle(WorkspaceTheme.muted)
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 334, alignment: .leading)
        .padding(16)
        .accessibilityIdentifier("graph-3d-guide")
    }
}

struct GraphDepthInspector: View {
    let map: GraphDepthMap
    let links: GraphDepthLinks
    let selected: Int
    let reading: GraphReading
    let appearance: GraphAppearance
    let colors: GraphPalette
    let preview: GraphMenuPreview
    let focus: Int?
    let cloud: Bool
    let subset: GraphCloudSubset?
    let isolate: (GraphCloudScope) -> Void
    let hubs: () -> Void
    let slice: GraphDepthSlice
    let choosingExplanationNote: Bool
    let compare: () -> Void
    let list: () -> Void
    let showParent: () -> Void
    let choose: (Int) -> Void
    let pin: () -> Void
    let open: (Int, IndexedEdge?) -> Void
    @Environment(VaultSession.self) private var session: VaultSession?
    @FocusState private var activeRow: Int?
    @State private var showCrossings = false
    @State private var crossings: [GraphDepthMap.Crossing]?
    @State private var crossingLimit = 32
    @State private var outgoingLimit = 24
    @State private var incomingLimit = 24
    private var comparing: Bool { slice.comparing }

    private var item: GraphDepthMap.Item { map.items[selected] }
    private var folder: Bool { map.isFolder(selected) }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if selected == map.root, let hubs = slice.cloud?.hubs, !hubs.isEmpty {
                        directory(hubs)
                    } else {
                        details
                    }
                }
                .padding(16).id("top")
            }
            .onChange(of: selected) {
                activeRow = nil
                preview.keyboardConnection = nil
                outgoingLimit = 24
                incomingLimit = 24
                reader.scrollTo("top", anchor: .top)
            }
        }
        .background(WorkspaceTheme.panel)
        .font(.system(size: 12))
        .foregroundStyle(WorkspaceTheme.text)
        .accessibilityIdentifier("graph-3d-inspector")
        .onChange(of: activeRow) {
            guard slice.overview else { return }
            preview.keyboardConnection = activeRow.flatMap { edge in
                guard let route = map.route(edge) else { return nil }
                let other = route.from == selected ? route.to : route.from
                return GraphMenuPreview.Row(file: map.scene.nodes[other].id, edge: edge)
            }
        }
        .onDisappear {
            if activeRow == preview.keyboardConnection?.edge { preview.keyboardConnection = nil }
        }
    }

    @ViewBuilder private var details: some View {
        HStack(spacing: 5) {
            if slice.axis == .tree && slice.cloud?.hubs.isEmpty == false {
                Button(action: hubs) { Label("All hubs", systemImage: "chevron.left") }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("graph-3d-all-hubs")
                Spacer(minLength: 2)
            }
            if folder { Image(systemName: "folder").foregroundStyle(WorkspaceTheme.mint) }
            else { GraphNodeKind(map.scene.nodes[selected].index).glyph(diameter: 8) }
            Text(selected == map.root ? "Overview" : folder ? "Folder" : GraphNodeKind(map.scene.nodes[selected].index).rawValue)
            Text("·  Tree level \(item.level)")
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(WorkspaceTheme.muted)
        Text(verbatim: item.name)
            .font(.system(size: 17, weight: .semibold)).lineLimit(4)
            .accessibilityIdentifier("graph-3d-selection")
        if !item.path.isEmpty {
            Text(verbatim: item.path)
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("graph-3d-path")
        }
        if folder {
            branch
        } else {
            file(map.scene.nodes[selected].index)
        }
    }

    @ViewBuilder private func directory(_ hubs: [Int]) -> some View {
        HStack {
            Text("Hubs").font(.system(size: 17, weight: .semibold))
                .accessibilityIdentifier("graph-3d-selection")
            Spacer()
            Button { open(map.root, nil) } label: {
                Label("Browse folders", systemImage: "folder")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("graph-3d-unfold")
        }
        HStack {
            Text("Go to a file")
            Spacer()
            Text("Neighbors")
        }
        .foregroundStyle(WorkspaceTheme.muted)
        .font(.system(size: 11, weight: .medium))
        Divider()
        ForEach(hubs, id: \.self) { id in
            let count = map.scene.neighbors[id].count
            let tint = colors[id] ?? map.scene.hubColor(id, appearance: appearance)
            Button { choose(id) } label: {
                HStack(spacing: 8) {
                    map.scene.markers[id].kind.glyph(diameter: 8, tint: tint)
                    Text(verbatim: map.graphTitle(id)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 3)
                    Text(count.formatted()).foregroundStyle(WorkspaceTheme.muted).monospacedDigit()
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 25).contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
            .previewOnMap(map.scene.nodes[id].id, in: preview, waitForMovement: true)
            .help("Zoom to \(map.items[id].path) · \(count.formatted()) connected files")
            .accessibilityLabel("Zoom to \(map.items[id].path), \(count) connected files")
            .accessibilityIdentifier("graph-3d-hub-" + map.items[id].path)
        }
    }

    @ViewBuilder private var branch: some View {
        let focused = selected == slice.folder && !slice.overview
        Text("\(item.fileCount) in this branch")
            .foregroundStyle(WorkspaceTheme.muted)
        if !focused {
            Button { open(selected, nil) } label: {
                Label(selected == map.root ? "Browse vault" : "Explore folder", systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("graph-3d-unfold")
        } else if selected == map.root {
            Text("Double-click a folder to go inside, or choose one below.")
                .foregroundStyle(WorkspaceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if selected != map.root {
            Button {
                showCrossings.toggle()
            } label: {
                Label("Links across this folder", systemImage: showCrossings ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("graph-3d-crossings")
            if showCrossings {
                if let crossings {
                    if crossings.isEmpty {
                        Text("No links cross this folder.").foregroundStyle(WorkspaceTheme.muted)
                    } else {
                        Text("\(crossings.count) \(crossings.count == 1 ? "link" : "links"). Choose a row to reveal the file inside this folder.")
                            .foregroundStyle(WorkspaceTheme.muted)
                        ForEach(crossings.prefix(crossingLimit)) { crossing in crossingRow(crossing) }
                        if crossingLimit < crossings.count {
                            Button("Show more links") { crossingLimit += 64 }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small).task {
                        let found = await GraphLayoutWorker.shared.depthCrossings(map, folder: selected)
                        if !Task.isCancelled { crossings = found }
                    }
                }
            }
        }
        Divider()
        Text("Contents · \(item.children.count)").fontWeight(.semibold)
        ForEach(item.children.prefix(12), id: \.self) { id in
            let child = map.items[id]
            Button {
                if map.isFolder(id) { open(id, nil) }
                else { choose(id) }
            } label: {
                HStack(spacing: 8) {
                    if map.isFolder(id) { Image(systemName: "folder.fill").foregroundStyle(WorkspaceTheme.mint) }
                    else { GraphNodeKind(map.scene.nodes[id].index).glyph(diameter: 8) }
                    Text(verbatim: child.displayName)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if map.isFolder(id) {
                        Text(child.files.formatted()).foregroundStyle(WorkspaceTheme.muted).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(WorkspaceTheme.muted)
                    }
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 26).contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
            .help(child.path)
            .accessibilityIdentifier("graph-3d-child-" + child.path)
        }
        if item.children.count > 12 {
            Button("Browse all \(item.children.count) items", action: list)
                .accessibilityIdentifier("graph-3d-all-children")
        }
    }

    private func crossingRow(_ crossing: GraphDepthMap.Crossing) -> some View {
        let edge = map.scene.edges[crossing.edge]
        let file = map.items[crossing.inside]
        let other = map.scene.nodes[crossing.outside].id
        let judged = edge.kind == .supports || edge.kind == .contradicts
            let label = edge.traceLabel(toward: other, status: judged ? session?.judgmentStatus(edge) : nil)
        return Button { choose(crossing.inside) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: file.path).fontWeight(.medium)
                Text(verbatim: label).foregroundStyle(edge.kind.litColor)
                Text(verbatim: other.value).foregroundStyle(WorkspaceTheme.muted)
            }
            .font(.system(size: 11)).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Reveal \(file.path)")
        .accessibilityLabel("\(file.path) · \(label) · \(other.value)")
        .accessibilityIdentifier("graph-3d-" + crossing.id)
    }

    @ViewBuilder private func file(_ node: IndexedNode) -> some View {
        if node.graphLabel != item.name && node.graphLabel != node.path.name {
            Text(verbatim: node.graphLabel)
                .lineLimit(4).foregroundStyle(WorkspaceTheme.muted)
        }
        let page = reading.pages[node.path]
        let canChoose = node.kind == .note && node.path != reading.activePath
        let title = choosingExplanationNote ? (canChoose ? "Choose this note" : "Choose another note")
            : node.kind == .note ? "Open note" : page.map { "Open PDF · p. \($0)" } ?? "Open PDF"
        Button { open(selected, nil) } label: {
            Label(title, systemImage: node.kind == .note ? "doc.text" : "book")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(choosingExplanationNote && !canChoose)
        .accessibilityIdentifier("graph-3d-open")
        if cloud && !choosingExplanationNote { isolationControls }
        if slice.overview && focus != selected {
            Button { choose(selected) } label: {
                Label("Zoom here", systemImage: "plus.magnifyingglass")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("graph-3d-focus")
        }
        if slice.overview || slice.axis == .links ||
            (map.root > GraphDepthSlice.smallGraphLimit && item.parent != slice.folder && !comparing) {
            Button(action: showParent) {
                Label("Show in folder", systemImage: "folder")
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("graph-3d-show-parent")
        }
        Divider()
        comparison
        Divider()
        let connections = map.connections(at: selected)
        if connections.outgoing.isEmpty && connections.incoming.isEmpty {
            Text("No links in this view.").foregroundStyle(WorkspaceTheme.muted)
        } else if slice.overview {
            let outside = subset.map { group in
                group.scope != .direct(selected) && map.scene.neighbors[selected].contains { !group.contains($0) }
            } ?? false
            Text(outside ? "Following an outside link shows all files." : "Hover to trace · Click to follow")
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
        }
        section("Outgoing", edges: connections.outgoing, limit: $outgoingLimit, file: node.path)
        section("Incoming", edges: connections.incoming, limit: $incomingLimit, file: node.path)
    }

    @ViewBuilder private var isolationControls: some View {
        let cluster = GraphCloudScope.cluster(of: selected, in: map.scene)
        let count = map.scene.neighbors[selected].count
        if count > 0 || cluster != nil {
            HStack(spacing: 6) {
                Text("Show only").foregroundStyle(WorkspaceTheme.muted)
                if let cluster, let files = slice.cloud?.clusters[cluster.origin] {
                    isolationButton(cluster, files: files.count)
                        .help("Show the \(files.count) files grouped around \(map.graphTitle(cluster.origin))")
                        .accessibilityIdentifier("graph-3d-isolate-cluster")
                }
                if count > 0 {
                    isolationButton(.direct(selected), files: count + 1)
                        .help("Show this file and its \(count) directly linked files in either direction")
                        .accessibilityIdentifier("graph-3d-isolate-direct")
                }
            }
            .lineLimit(1)
        }
    }

    private func isolationButton(_ scope: GraphCloudScope, files: Int) -> some View {
        let active = subset?.scope == scope
        return Button { isolate(scope) } label: {
            VStack(spacing: 1) {
                Text(scope.title).fontWeight(.medium)
                Text("\(files) \(files == 1 ? "file" : "files")")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(WorkspaceTheme.muted)
            }
            .padding(.horizontal, 4).frame(maxWidth: .infinity, minHeight: 38)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: active))
        .background(WorkspaceTheme.raised, in: PixelPlate())
        .accessibilityLabel("Isolate \(scope.title.lowercased()) around \(map.graphTitle(scope.origin)), \(files) files")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private func section(_ title: String, edges: [Int], limit: Binding<Int>, file: VaultPath) -> some View {
        if !edges.isEmpty {
            Text("\(title) · \(edges.count)").fontWeight(.semibold)
                .accessibilityIdentifier("graph-3d-" + title.lowercased())
            // Retain visible buttons across visits. Keyboard focus, click
            // actions and accessibility still identify the actual edge.
            ForEach(0..<min(edges.count, limit.wrappedValue), id: \.self) { slot in
                let offset = edges[slot]
                connection(map.scene.edges[offset], from: file, offset: offset)
            }
            if edges.count > limit.wrappedValue {
                Button("Show more \(title.lowercased()) links") { limit.wrappedValue += 48 }
            }
        }
    }

    @ViewBuilder private var comparison: some View {
        let start = map.items[links.anchor]
        if selected == links.anchor {
            Label("Starting file", systemImage: "scope").fontWeight(.semibold)
            if slice.axis == .tree {
                Button("Explore linked files", action: pin).buttonStyle(.link)
                    .accessibilityIdentifier("graph-3d-start-links")
            }
            Text("Select another file to compare its folder path and link distance from here.")
                .foregroundStyle(WorkspaceTheme.muted)
        } else {
            let tree = map.treePath(from: links.anchor, to: selected)
            let steps = links.steps[selected]
            Text("Distance from \(start.title)").lineLimit(2).fontWeight(.semibold)
                .help(start.path)
            HStack(spacing: 8) {
                metric("\(tree.count - 1) tree steps", color: WorkspaceTheme.mint, id: "tree")
                metric(steps.map { "\($0) \($0 == 1 ? "link" : "links")" } ?? "No path",
                       color: WorkspaceTheme.gold, id: "links")
            }
            if !comparing {
                Button("Compare both paths", action: compare)
                    .accessibilityIdentifier("graph-3d-compare")
            }
            if comparing && !slice.needsRouteReader {
                path(tree, color: WorkspaceTheme.mint)
                if steps != nil {
                    path(slice.linkPath, color: WorkspaceTheme.gold)
                    Text("Links count in either direction. Arrows retain their written direction.")
                        .foregroundStyle(WorkspaceTheme.muted)
                } else {
                    Text("No link path in the current graph.").foregroundStyle(WorkspaceTheme.muted)
                }
            }
            Button("Use as starting file", action: pin)
                .buttonStyle(.link)
                .accessibilityIdentifier("graph-3d-pin")
        }
    }

    private func metric(_ value: String, color: Color, id: String) -> some View {
        Text(verbatim: value)
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityIdentifier("graph-3d-distance-" + id)
    }

    private func path(_ route: [Int], color: Color) -> some View {
        Text(verbatim: route.map(map.routeTitle).joined(separator: "  ›  "))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func connection(_ edge: IndexedEdge, from path: VaultPath, offset: Int) -> some View {
        let forward = edge.from == path
        let other = forward ? edge.to : edge.from
        if let id = map.scene.index(of: other), let target = map.scene.index(of: edge.to) {
            let outside = subset?.contains(id) == false
            let label = edge.traceLabel(toward: other, status: session?.judgmentStatus(edge))
            HStack(spacing: 6) {
                let simple = slice.overview && edge.kind == .ordinary && edge.origin == .wikilink
                    && edge.fragment == nil && edge.page == nil && !edge.incompletePage
                let arrow = forward ? "arrow.up.right" : "arrow.down.left"
                let row = Button { choose(id) } label: {
                    HStack(spacing: 6) {
                        if simple {
                            Image(systemName: arrow).foregroundStyle(WorkspaceTheme.accent)
                            Text(verbatim: map.graphTitle(id)).lineLimit(2)
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(label, systemImage: arrow)
                                    .font(.system(size: 11)).foregroundStyle(edge.kind.litColor)
                                Text(verbatim: map.items[id].title).lineLimit(3)
                            }
                        }
                        Spacer(minLength: 0)
                        if slice.overview {
                            Image(systemName: outside ? "arrow.up.right.square" : "chevron.right")
                                .foregroundStyle(WorkspaceTheme.muted)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, slice.overview ? 4 : 0)
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Follow \(label) · \(other.value)")
                .accessibilityLabel(label + " · " + other.value)
                .accessibilityHint(outside ? "Show all files and follow this link" : "Follow this link in the graph")
                .accessibilityIdentifier("graph-3d-neighbor-\(offset)")
                if slice.overview {
                    row.previewOnMap(other, in: preview, edge: offset, waitForMovement: true)
                        .focusable(true, interactions: .edit)
                        .focused($activeRow, equals: offset)
                        .onKeyPress(.return) { choose(id); return .handled }
                } else {
                    row
                }
                if !choosingExplanationNote, let page = edge.pdfDestinationPage {
                    Button("p. \(page)") { open(target, edge) }
                        .help("Open \(edge.to.name) at page \(page)")
                        .accessibilityIdentifier("graph-3d-page-\(page)-\(offset)")
                } else if !choosingExplanationNote, let heading = edge.noteAnchor {
                    Button { open(target, edge) } label: { Image(systemName: "number") }
                        .help("Open \(edge.to.name) at \(heading)")
                        .accessibilityLabel("Open heading \(heading)")
                        .accessibilityIdentifier("graph-3d-heading-\(offset)")
                }
            }
        }
    }
}
