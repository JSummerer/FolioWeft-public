import FolioWeftCore
import SwiftUI

/// The walk takes the place of the legend. No change of scale or camera
/// is needed to read the next steps, even on a very crowded map.
struct GraphTrailBar: View {
    let trail: GraphTrail
    let scene: GraphScene
    let preview: GraphMenuPreview
    let reading: GraphReading
    let trace: (GraphTrail.Action) -> Void
    let open: (IndexedNode, Int?) -> Void
    let framePath: () -> Void
    @Environment(VaultSession.self) private var session: VaultSession?

    var body: some View {
        HStack(spacing: 5) {
            if let tip = trail.tip {
                Button { trace(.back) } label: { graphIcon("arrow.uturn.backward") }
                    .help("Back one step (Delete)")
                    .accessibilityLabel("Back one step")
                    .accessibilityIdentifier("graph-trace-back")
                steps
                next
                Button(action: framePath) { graphIcon("viewfinder") }
                    .help("Fit the path to the window")
                    .accessibilityLabel("Fit trace to view")
                    .accessibilityIdentifier("graph-trace-fit")
                let node = scene.nodes[tip].index
                let page = trail.page(at: tip, in: scene, fallback: reading.pages[node.path])
                let invalid = trail.arrival(at: tip, in: scene)?.incompletePage == true
                let title = page.map { "Open \(node.title), page \($0)" } ?? "Open \(node.title)"
                Button { open(node, page) } label: {
                    graphIcon(invalid ? "exclamationmark.triangle" : "arrow.up.right.square")
                }
                    .disabled(invalid)
                    .help(invalid ? "Incomplete page link. Check the original note." : title)
                    .accessibilityLabel(invalid ? "Incomplete page link" : title)
                    .accessibilityIdentifier("graph-trace-open")
            } else {
                if let active = reading.activePath, let index = scene.index(of: active) {
                    Button { trace(.follow(index)) } label: {
                        Text("Start at active note").padding(.horizontal, 7).frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle(selected: true))
                    .accessibilityIdentifier("graph-trace-active")
                }
                Text(reading.activePath.flatMap(scene.index) == nil ? "Pick a note or PDF to begin" : "or pick a starting point")
                    .foregroundStyle(WorkspaceTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("graph-trace-prompt")
            }
            Button { trace(.end) } label: { graphIcon("xmark") }
                .help("End trace (Esc)")
                .accessibilityLabel("End trace")
                .accessibilityIdentifier("graph-trace-end")
        }
        .lineLimit(1)
        .font(.system(size: 12, weight: .medium))
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .frame(minWidth: 306, maxWidth: .infinity)
    }

    private var steps: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 3) {
                    ForEach(trail.steps, id: \.node) { step in
                        let node = scene.nodes[step.node].index
                        let number = (trail.visited[step.node] ?? 0) + 1
                        let selected = step.node == trail.tip
                        HStack(spacing: 3) {
                            if let id = step.edge {
                                let edge = scene.edges[id]
                                connection(edge, id: id, toward: node.path)
                            }
                            Button { trace(.follow(step.node)) } label: {
                                HStack(spacing: 5) {
                                    Text("\(number)")
                                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                                        .foregroundStyle(selected ? WorkspaceTheme.accent : WorkspaceTheme.muted)
                                    Text(verbatim: node.graphLabel)
                                        .frame(maxWidth: 162)
                                        .truncationMode(.middle)
                                }
                                .padding(.horizontal, 6)
                                .frame(height: 26)
                            }
                            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: selected))
                            .help(selected ? node.path.value : "Go back to \(node.path.value)")
                            .accessibilityLabel("Step \(number), \(node.graphLabel)")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("graph-trace-step-\(number)")
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(height: 26)
            .defaultScrollAnchor(.trailing)
            .onChange(of: trail.tip, initial: true) {
                if let tip = trail.tip { reader.scrollTo(tip, anchor: .trailing) }
            }
        }
    }

    @ViewBuilder private func connection(_ edge: IndexedEdge, id: Int, toward path: VaultPath) -> some View {
        let label = edge.traceLabel(toward: path, status: session?.judgmentStatus(edge))
        let arrow = Image(systemName: edge.to == path ? "arrow.right" : "arrow.left")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(edge.kind.graphColor)
        if let page = edge.pdfDestinationPage, let source = scene.node(at: edge.to), source.kind == .source {
            Button { open(source, page) } label: {
                HStack(spacing: 3) {
                    arrow
                    Text("p. \(page)").font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 4).frame(height: 26)
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.gold))
            .help("Open \(source.title), page \(page) · \(label)")
            .accessibilityLabel("Open \(source.title), page \(page)")
            .accessibilityIdentifier("graph-trace-page-\(id)")
        } else {
            arrow.help(label).accessibilityLabel(label)
        }
    }

    private var next: some View {
        let count = trail.branches.count
        let showing = Binding(get: { trail.choices != nil }, set: { if !$0 { trace(.choices(nil)) } })
        return Button { trace(.choices(.all)) } label: {
            HStack(spacing: 4) {
                Text(count == 0 ? "End of path" : "Next \(count)").monospacedDigit()
                if count > 0 { Image(systemName: "chevron.up").font(.caption2.weight(.bold)) }
            }
            .padding(.horizontal, 7).frame(height: 26)
        }
        .fixedSize()
        .buttonStyle(WorkspaceToolStyle(selected: count > 0))
        .disabled(count == 0)
        .help(count > 0 ? "Choose a connected file or click its line on the map" : "No unvisited neighbors. Go back to branch off.")
        .accessibilityIdentifier("graph-trace-next")
        .popover(isPresented: showing, arrowEdge: .top) {
            GraphBranches(scene: scene, preview: preview, trail: trail, trace: trace)
                .id(trail.id)
        }
    }
}

private struct GraphBranches: View {
    let scene: GraphScene
    let preview: GraphMenuPreview
    let trail: GraphTrail
    let trace: (GraphTrail.Action) -> Void
    @Environment(VaultSession.self) private var session: VaultSession?
    @State private var query = ""

    private var destinations: [Int] {
        if case .links(let next) = trail.choices { return [next] }
        let term = GraphNodeText.normalizedQuery(query)
        return trail.branches.keys.filter { index in
            term.isEmpty || GraphNodeText(scene.nodes[index].index).contains(term)
        }.sorted { lhs, rhs in
            let a = scene.neighbors[lhs].count, b = scene.neighbors[rhs].count
            return a == b ? lhs < rhs : a > b
        }
    }

    var body: some View {
        let results = destinations
        VStack(alignment: .leading, spacing: 8) {
            if case .links(let next) = trail.choices {
                Text("Choose a link to \(scene.nodes[next].index.graphLabel)")
                    .accessibilityIdentifier("graph-trace-choose-link")
            } else if let tip = trail.tip {
                Text("Next from \(scene.nodes[tip].index.graphLabel)")
            }
            if trail.branches.count > 6, trail.choices == .all {
                TextField("Find a neighbor", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("graph-trace-query")
            }
            if results.isEmpty {
                Text("No matching neighbor").foregroundStyle(WorkspaceTheme.muted)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(results, id: \.self) { index in
                            ForEach(trail.branches[index] ?? [], id: \.self) { offset in
                                option(index, offset)
                            }
                        }
                    }
                }
                .frame(maxHeight: 325)
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(2)
        .foregroundStyle(WorkspaceTheme.text)
        .padding(12)
        .frame(width: 350)
        .background(WorkspaceTheme.panel)
    }

    private func option(_ index: Int, _ offset: Int) -> some View {
        let node = scene.nodes[index].index
        let edge = scene.edges[offset]
        let label = edge.traceLabel(toward: node.path, status: session?.judgmentStatus(edge))
        return Button { trace(.follow(index, via: offset)) } label: {
            HStack(spacing: 9) {
                Image(systemName: edge.to == node.path ? "arrow.up.right" : "arrow.down.left")
                    .foregroundStyle(edge.kind.litColor)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.graphLabel)
                    if let qualifier = scene.qualifiers[node.path] {
                        Text(verbatim: qualifier).font(.caption).lineLimit(1).truncationMode(.head)
                    }
                    Text(verbatim: label)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .previewOnMap(node.path, in: preview, edge: offset)
        .help(node.path.value + "\n" + label)
        .accessibilityIdentifier("graph-trace-option-\(node.path.value)-\(offset)")
    }
}

extension IndexedEdge {
    func traceLabel(toward path: VaultPath, status: JudgmentStatus? = nil) -> String {
        let forward = to == path
        let title: String = switch kind {
        case .ordinary: forward ? "Link" : "Backlink"
        case .citation: forward ? "Cites" : "Cited by"
        case .supports: forward ? "Supports" : "Supported by"
        case .contradicts: forward ? "Contradicts" : "Contradicted by"
        }
        let detail = page.map { " · p. \($0)" } ?? fragment.map { " · #\($0)" } ?? ""
        let source: String = switch origin {
        case .markdown: "Markdown"
        case .wikilink: "Wikilink"
        case .frontMatter: "Property"
        }
        let warning = incompletePage ? " · Incomplete page link" : ""
        return attributing(title + detail + " · " + source + warning, status: status)
    }
}
