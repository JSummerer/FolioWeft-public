import FolioWeftCore
import SwiftUI

extension IndexedEdge {
    /// An imported assertion has an observable source, but no verified author.
    func attributing(_ description: String, status: JudgmentStatus? = nil) -> String {
        guard kind == .supports || kind == .contradicts else { return description }
        if let status { return description + " · " + status.label }
        switch origin {
        case .frontMatter: return description + " · Note property"
        case .markdown, .wikilink: return description + " · Note text"
        }
    }
}

/// The displayed graph is the only input. Reuse these answers across pan, zoom and hover.
struct GraphReading {
    let id = UUID()
    let activePath: VaultPath?
    let activeTitle: String?
    let pages: [VaultPath: Int]
    let connections: [VaultPath: [IndexedEdge]]
    let local: IndexedGraph.LocalView?

    init(layout: GraphLayout, active: VaultPath?) {
        let graph = layout.graph
        local = layout.local
        activePath = active
        activeTitle = active.flatMap { layout.scene.node(at: $0)?.title }
        pages = local?.citedPages ?? graph.citedPages(preferredNote: active)
        var rows: [VaultPath: [IndexedEdge]] = [:]
        if let active {
            for offset in graph.incidentOffsets(at: active) {
                let edge = graph.edges[offset]
                let other = edge.from == active ? edge.to : edge.from
                rows[other, default: []].append(edge)
            }
        }
        connections = rows
    }

    static func detail(_ edge: IndexedEdge, inspecting path: VaultPath, status: JudgmentStatus? = nil) -> String {
        if edge.from == edge.to { return "Self-link" }
        let pointsToActive = edge.from == path
        switch edge.kind {
        case .ordinary:
            let fragment = edge.fragment.map { " · #\($0)" } ?? ""
            return (pointsToActive ? "Links to active note" : "Linked from active note") + fragment
        case .citation:
            return "Cited by active note" + (edge.page.map { " · p. \($0)" } ?? "")
        case .supports:
            return edge.attributing(pointsToActive ? "Supports active note" : "Active note supports this", status: status)
        case .contradicts:
            return edge.attributing(pointsToActive ? "Contradicts active note" : "Active note contradicts this", status: status)
        }
    }
}

/// Prefer a clear top corner so titles stay on the same baseline when
/// one file has more information than the next. Score the same space
/// for every ordinary preview, independent of temporary labels.
struct GraphCardDock: Layout {
    enum Source { case canvas, find, scan, trace }
    let target: CGRect
    let source: Source
    var labels: [CGRect] = []
    var pages: [CGRect] = []

    func origin(in pane: CGRect, card: CGSize) -> CGPoint {
        let left = pane.minX, right = max(left, pane.maxX - card.width)
        let top = pane.minY, bottom = max(top, pane.maxY - card.height)
        let preferred = source == .scan ? right : left, other = source == .scan ? left : right
        let choices = [CGPoint(x: preferred, y: top), CGPoint(x: other, y: top),
                       CGPoint(x: preferred, y: bottom), CGPoint(x: other, y: bottom)]
        var best = choices[0], cost = (Int.max, Int.max, Int.max)
        for origin in choices {
            // Annotations and the pointer use canvas coordinates.
            let area = CGRect(origin: origin, size: card).offsetBy(dx: -left, dy: -top)
            guard !area.intersects(target) else { continue }
            let reserved = area.union(CGRect(x: area.minX, y: origin.y == top ? 0 : pane.height - 184,
                                             width: card.width, height: 184))
            // Scan opens at the left, Find at the right and Next at the
            // bottom. A moving Find camera mustn't keep relocating the card.
            let behindMenu = switch source {
            case .scan, .find: origin.x != preferred
            case .trace: origin.y != top
            case .canvas: false
            }
            let covered = source == .canvas ? labels.filter { reserved.intersects($0) }.count : 0
            let score = (behindMenu ? 1 : 0, pages.contains(where: reserved.intersects) ? 1 : 0,
                         covered + (origin.y == top ? 0 : 1))
            if score < cost { best = origin; cost = score }
        }
        return best
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first else { return }
        // On a split or compact map, leave room for the first column
        // of labels while keeping file paths and page details readable.
        let width = min(bounds.width, max(288, bounds.width / 3 + 24))
        let size = card.sizeThatFits(ProposedViewSize(width: width, height: bounds.height))
        card.place(at: origin(in: bounds, card: size), anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}

struct GraphNodeCard: View {
    @Environment(VaultSession.self) private var session: VaultSession?
    let node: IndexedNode
    let neighbors: Int
    let reading: GraphReading
    let active: Bool
    let route: [VaultPath]
    let returnHint: String?
    let clearSelection: (() -> Void)?
    let preview: TracePreview?
    let hub: String?
    let tint: Color?

    var body: some View {
        let edges = preview == nil ? reading.connections[node.path] ?? [] : []
        let kind = GraphNodeKind(node)
        let page = preview == nil ? reading.pages[node.path] : nil
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                kind.glyph(diameter: 8, tint: tint)
                Text(kind.rawValue)
                if active { Text("· Active") }
                if let page { Text("· Opens p. \(page)") }
                Spacer()
                Text("\(neighbors) \(neighbors == 1 ? "neighbor" : "neighbors") in graph")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(WorkspaceTheme.muted)
            Text(verbatim: node.graphLabel)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(4)
                .accessibilityIdentifier("graph-hover-label")
            Text(verbatim: node.path.value)
                .font(.system(size: 11))
                .foregroundStyle(WorkspaceTheme.muted)
                .lineLimit(2)
                .truncationMode(.middle)
            if let hub {
                Label(hub, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tint ?? WorkspaceTheme.muted)
                    .lineLimit(1)
            }
            if let preview {
                if let title = preview.from, !preview.links.isEmpty {
                    Divider()
                    Text("From \(title)").font(.caption).lineLimit(1).foregroundStyle(WorkspaceTheme.muted)
                    ForEach(preview.links, id: \.self) { edge in
                        let label = edge.traceLabel(toward: node.path, status: session?.judgmentStatus(edge))
                        Label(label, systemImage: edge.to == node.path ? "arrow.up.right" : "arrow.down.left")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(edge.kind.litColor)
                            .lineLimit(2)
                    }
                }
                if returnHint == nil {
                    Label(preview.hint, systemImage: "cursorarrow.click")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.accent)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(preview.hint)
                        .accessibilityIdentifier(preview.onLine ? "graph-trace-line" : "graph-trace-hint")
                }
            }
            if let title = reading.activeTitle, let via = route.dropFirst().first {
                Divider()
                Label("\(route.count - 1) links from \(title)", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .lineLimit(2)
                Text("Via \(via.value)")
                    .truncationMode(.middle)
                    .lineLimit(2)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.muted)
            }
            if !edges.isEmpty {
                Divider()
                if !active, let title = reading.activeTitle {
                    Text("Active note · \(title)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.muted)
                        .lineLimit(1)
                }
                ForEach(Array(edges.prefix(3).enumerated()), id: \.offset) { _, edge in
                    HStack(spacing: 6) {
                        Image(systemName: edge.from == node.path ? "arrow.up.right" : "arrow.down.left")
                            .foregroundStyle(edge.kind.graphColor)
                        Text(GraphReading.detail(edge, inspecting: node.path, status: session?.judgmentStatus(edge)))
                            .lineLimit(2)
                    }
                    .font(.system(size: 11))
                }
                if edges.count > 3 { Text("+ \(edges.count - 3) more").font(.caption) }
            }
            if let clearSelection {
                HStack {
                    if let returnHint {
                        Label(returnHint, systemImage: "return")
                            .foregroundStyle(WorkspaceTheme.accent)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(returnHint)
                            .accessibilityIdentifier("graph-found-action")
                    }
                    Spacer(minLength: 4)
                    Button(action: clearSelection) {
                        Label("Clear (Esc)", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .fixedSize()
                    .help("Clear this result and keep the current zoom")
                    .accessibilityIdentifier("graph-card-clear")
                }
                .font(.system(size: 11, weight: .medium))
            }
        }
        .foregroundStyle(WorkspaceTheme.text)
        .padding(12)
        .frame(maxWidth: 322, alignment: .leading)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(WorkspaceTheme.line) }
        .shadow(color: .black.opacity(0.17), radius: 8, y: 3)
        .padding(12)
        .allowsHitTesting(clearSelection != nil)
    }
}

/// On a separated curve the exact citation is known. A bundled line
/// advertises the same choice that clicking its destination would offer.
struct TracePreview {
    let from: String?
    let links: [IndexedEdge]
    let hint: String
    let onLine: Bool

    init(trail: GraphTrail, scene: GraphScene, index: Int, pointer: GraphHit, choice: Int? = nil) {
        from = trail.tip.map { scene.nodes[$0].index.graphLabel }
        let options = trail.branches[index] ?? []
        var selected = choice
        if case .connection(let destination, let chosen) = pointer, destination == index, choice == nil {
            onLine = true
            selected = chosen
        } else {
            onLine = false
        }
        if let selected, options.contains(selected) {
            let edge = scene.edges[selected]
            links = [edge]
            hint = edge.to == scene.nodes[index].id ? "Follow link" : "Follow backlink"
            return
        }
        links = options.prefix(3).map { scene.edges[$0] }
        hint = trail.hint(for: index, in: scene)
    }
}

/// The chosen result in Find. A large graph takes a moment to search, and
/// keys pressed in the meantime count once its matches are there.
struct GraphFindCursor {
    private(set) var matches = GraphMatches.empty
    private(set) var selected = 0
    private var waiting: (term: String, steps: Int, submits: Bool)?

    mutating func begin(_ term: String) {
        if waiting?.term != term { waiting = nil }
    }

    mutating func move(_ step: Int, in term: String) {
        guard !term.isEmpty else { return }
        if term == matches.term { select(selected + step) } else { wait(for: term) { $0.steps = max(0, $0.steps + step) } }
    }

    /// The node to go to, unless its matches are still on the way.
    mutating func submit(_ term: String) -> Int? {
        guard !term.isEmpty else { return nil }
        if term == matches.term { return choice }
        wait(for: term) { $0.submits = true }
        return nil
    }

    mutating func finish(_ result: GraphMatches) -> Int? {
        let keys = waiting?.term == result.term ? waiting : nil
        waiting = nil
        matches = result
        select(keys?.steps ?? 0)
        return keys?.submits == true ? choice : nil
    }

    private var choice: Int? { matches.rows.indices.contains(selected) ? matches.rows[selected] : nil }

    private mutating func select(_ row: Int) {
        let count = matches.rows.count
        selected = count == 0 ? 0 : (row % count + count) % count
    }

    private mutating func wait(for term: String, _ key: (inout (term: String, steps: Int, submits: Bool)) -> Void) {
        var next = (term: term, steps: 0, submits: false)
        if let waiting, waiting.term == term { next = waiting }
        // Return ends the choice, as it would with the matches on screen.
        if !next.submits { key(&next) }
        waiting = next
    }
}

/// Owned by one picture. Looking down a list can inspect files without
/// changing a pinned scan, a path, the keyboard target or the camera.
@Observable
final class GraphMenuPreview {
    struct Row: Equatable {
        let file: VaultPath
        var edge: Int?
        var fromScan = false
    }

    var hovered: Row?
    var keyboard: VaultPath?
    var keyboardConnection: Row?
    var row: Row? { hovered ?? keyboardConnection }
    var path: VaultPath? { row?.file ?? keyboard }
    var source: GraphCardDock.Source {
        if hovered?.fromScan == true { return .scan }
        if hovered?.edge != nil { return .trace }
        return path == nil ? .canvas : .find
    }

    func leave(_ row: Row) {
        if hovered == row { hovered = nil }
    }
}

extension View {
    func previewOnMap(_ file: VaultPath, in preview: GraphMenuPreview, edge: Int? = nil, fromScan: Bool = false,
                      waitForMovement: Bool = false) -> some View {
        let row = GraphMenuPreview.Row(file: file, edge: edge, fromScan: fromScan)
        return background {
            if preview.hovered == row {
                RoundedRectangle(cornerRadius: 5).fill(WorkspaceTheme.accent.opacity(0.12))
            }
            GraphRowTracking(target: waitForMovement ? row : nil) { inside in
                if inside, preview.hovered != row { preview.hovered = row }
                if !inside { preview.leave(row) }
            }
        }
        .onChange(of: row) { previous, _ in preview.leave(previous) }
        .onDisappear { preview.leave(row) }
    }
}

/// Find keeps the surrounding nodes and links intact. Filtering changes membership.
struct GraphFinder: View {
    let nodes: [IndexedNode]
    let preview: GraphMenuPreview
    var highlight: ((GraphMatches) -> Void)? = nil
    let locate: (VaultPath) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    @State private var focused = false
    @State private var cursor = GraphFindCursor()

    private var term: String { GraphNodeText.normalizedQuery(query) }
    private var completed: GraphMatches { cursor.matches }
    private var matches: [Int] { completed.rows }
    private var selected: Int { cursor.selected }
    private var choice: VaultPath? {
        guard term == completed.term, matches.indices.contains(selected) else { return nil }
        return nodes[matches[selected]].path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted).accessibilityHidden(true)
                WorkspaceSearchField(text: $query, prompt: "Find by label or path", identifier: "graph-find-query",
                                     editing: { focused = $0 }, move: { cursor.move($0, in: term) },
                                     submit: { if let index = cursor.submit(term) { locate(nodes[index].path) } },
                                     cancel: { dismiss() })
                if term == completed.term && !matches.isEmpty {
                    Text("\(selected + 1) of \(matches.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(WorkspaceTheme.muted)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 31)
            .workspaceField(focused: focused)
            if !term.isEmpty && term != completed.term {
                ProgressView().controlSize(.small)
            } else if term.isEmpty || matches.isEmpty {
                Text(term.isEmpty ? "Center a node without hiding its neighbors." : "No match in the current graph.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("graph-find-message")
            } else {
                let results = matches
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(results.indices, id: \.self) { row in
                                result(nodes[results[row]], selected: row == selected)
                            }
                        }
                    }
                    .onAppear { reader.scrollTo(selected) }
                    .onChange(of: selected) { reader.scrollTo(selected) }
                    .onChange(of: completed.term) { reader.scrollTo(selected) }
                }
                .frame(height: min(250, CGFloat(matches.count) * 52))
                if matches.count > 1, let highlight {
                    Divider()
                    Button { highlight(completed) } label: {
                        Label("Highlight all \(matches.count) on the map", systemImage: "circle.dotted")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 7)
                            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .accessibilityIdentifier("graph-find-all")
                }
            }
        }
        .padding(12)
        .frame(width: 336)
        .background(WorkspaceTheme.panel)
        .onChange(of: choice) {
            preview.hovered = nil
            preview.keyboard = choice
        }
        .onDisappear { preview.keyboard = nil }
        .task(id: term) { [term] in
            cursor.begin(term)
            if !term.isEmpty && nodes.count > 1_000 {
                do { try await Task.sleep(for: .milliseconds(90)) }
                catch { return }
            }
            let result = term.isEmpty ? GraphMatches.empty : await GraphLayoutWorker.shared.matches(term, in: nodes, refining: completed)
            guard !Task.isCancelled else { return }
            if let index = cursor.finish(result) { locate(nodes[index].path) }
        }
    }

    private func result(_ node: IndexedNode, selected: Bool) -> some View {
        Button { locate(node.path) } label: {
            HStack(spacing: 8) {
                GraphNodeKind(node).glyph(diameter: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.graphLabel).foregroundStyle(WorkspaceTheme.text).lineLimit(2)
                    Text(verbatim: node.path.value)
                        .foregroundStyle(WorkspaceTheme.muted).font(.caption)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "return").font(.caption).accessibilityHidden(true) }
            }
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: selected))
        .previewOnMap(node.path, in: preview)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("graph-find-result-\(node.path.value)")
    }
}
