import FolioWeftCore
import SwiftUI

/// A shared file has a direct link to each hub in either direction. Count
/// files once, regardless of parallel links, page anchors or reciprocity.
struct GraphOverlap: Sendable {
    let first: Int
    let second: Int
    let shared: Set<Int>

    init(_ first: Int, _ second: Int, in scene: GraphScene) {
        self.first = first
        self.second = second
        shared = Set(scene.neighbors[first]).intersection(scene.neighbors[second])
    }

    func connects(_ a: Int, _ b: Int) -> Bool {
        if a == first || a == second { return shared.contains(b) }
        if b == first || b == second { return shared.contains(a) }
        return false
    }

    struct Match: Identifiable {
        let id: Int
        let count: Int
    }

    /// Walk out two links from the selected hub once, on request. The
    /// existing hub order breaks ties between equally large intersections.
    static func matches(for hub: Int, in scene: GraphScene) -> [Match] {
        var counts = [Int](repeating: 0, count: scene.nodes.count)
        for file in scene.neighbors[hub] {
            for other in scene.neighbors[file] { counts[other] += 1 }
        }
        counts[hub] = 0
        return scene.hubs.ranked.compactMap { counts[$0] > 0 ? Match(id: $0, count: counts[$0]) : nil }
            .sorted { $0.count > $1.count }
    }
}

/// Temporary marks on the same map. Find can mark a whole set of files.
struct GraphScan {
    let pictureID: UUID
    let title: String
    let indices: Set<Int>
    /// Only a hub the reader explicitly chose can start a walk. A best
    /// match can still show its title among hundreds of rings.
    private(set) var hub: Int?
    private(set) var overlap: GraphOverlap?
    private var bestMatch: Int?
    var anchor: Int? { hub ?? bestMatch }
    var count: Int { overlap?.shared.count ?? indices.count }

    enum Degree: Int, CaseIterable {
        case isolated = 0, single = 1

        var title: String { self == .isolated ? "No neighbors" : "One neighbor" }
        var symbol: String { self == .isolated ? "circle.dotted" : "point.topleft.down.to.point.bottomright.curvepath" }

        func indices(in scene: GraphScene) -> Set<Int> {
            Set(scene.neighbors.indices.lazy.filter { scene.neighbors[$0].count == rawValue })
        }
    }

    init(picture: GraphStage.Picture, degree: Degree) {
        pictureID = picture.id
        title = degree.title
        indices = degree.indices(in: picture.scene)
    }

    init(picture: GraphStage.Picture, matches: GraphMatches) {
        pictureID = picture.id
        title = matches.exactTitle.map { picture.scene.nodes[$0].index.graphLabel } ?? matches.term
        bestMatch = matches.exactTitle ?? matches.indices.first
        indices = Set(matches.indices)
    }

    init(picture: GraphStage.Picture, hub: Int, comparing other: Int? = nil) {
        pictureID = picture.id
        self.hub = hub
        let scene = picture.scene
        let name = scene.nodes[hub].index.graphLabel
        if let other {
            let pair = GraphOverlap(hub, other, in: scene)
            overlap = pair
            title = "\(name) ∩ \(scene.nodes[other].index.graphLabel)"
            indices = pair.shared.union([hub, other])
        } else {
            title = name
            indices = Set(scene.neighbors[hub]).union([hub])
        }
    }

    func hint(in scene: GraphScene) -> String? {
        guard let hub else { return nil }
        let name = scene.nodes[hub].index.graphLabel
        guard let overlap else { return "Open Scan again to find shared neighbors with \(name)." }
        let other = scene.nodes[overlap.second].index.graphLabel
        return "\(name) and \(other) · \(count) shared \(count == 1 ? "neighbor" : "neighbors")"
    }
}

/// A directory of hubs, including those with overlapping neighborhoods.
/// Highlighting leaves the surrounding map intact.
struct GraphScanMenu: View {
    let picture: GraphStage.Picture
    private var scene: GraphScene { picture.scene }
    let appearance: GraphAppearance
    let pinned: Int?
    let scan: (GraphScan) -> Void
    let fitNetwork: () -> Void
    let locate: (VaultPath) -> Void
    @State private var showing = false
    @State private var matches: [GraphOverlap.Match]?
    @State private var query = ""
    @State private var results = GraphMatches.empty

    var body: some View {
        Button {
            matches = nil
            query = ""
            results = .empty
            showing.toggle()
        } label: {
            HStack(spacing: 5) {
                if appearance.colorByHub && !scene.hubs.ranked.isEmpty {
                    HubSwatches()
                } else {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                }
                Text("Scan")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .frame(height: 26).padding(.horizontal, 7)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: showing))
        .help("Explore hubs, loosely connected files and the largest network")
        .accessibilityLabel("Scan graph")
        .accessibilityIdentifier("graph-scan")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Scan \(scene.nodes.count) files").font(.headline)
                VStack(spacing: 2) {
                    if scene.largestNetwork.count > 1 && scene.largestNetwork.count < scene.nodes.count {
                        shortcut("Fit largest network", symbol: "viewfinder", count: scene.largestNetwork.count) {
                            fitNetwork()
                        }
                        .help("Zoom to the largest set of files reachable from one another. Fit Graph returns to all files.")
                        .accessibilityIdentifier("graph-scan-network")
                    }
                    ForEach(GraphScan.Degree.allCases, id: \.self) { degree in
                        let count = scene.neighbors.count { $0.count == degree.rawValue }
                        shortcut(degree.title, symbol: degree.symbol, count: count) {
                            scan(GraphScan(picture: picture, degree: degree))
                        }
                        .help("Mark files connected to \(degree.rawValue) other files in this view. Self-links don’t count.")
                        .accessibilityIdentifier("graph-scan-degree-\(degree.rawValue)")
                    }
                }
                if !scene.hubs.ranked.isEmpty {
                    Divider()
                    if let pinned {
                        Picker("Compare hubs", selection: Binding(get: { matches != nil }, set: { enabled in
                            matches = enabled ? GraphOverlap.matches(for: pinned, in: scene) : nil
                        })) {
                            Text("All hubs").tag(false)
                            Text("Shared neighbors").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("graph-scan-shared")
                    } else {
                        Text("Hubs with 3 or more neighbors").font(.headline)
                    }
                    Text(verbatim: instruction)
                        .font(.callout)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    directory
                }
            }
            .padding(12)
            .frame(width: 336)
            .background(WorkspaceTheme.panel)
        }
    }

    @ViewBuilder private var directory: some View {
        let term = GraphNodeText.normalizedQuery(query)
        let ranked = scene.hubs.ranked
        let filtered = term.isEmpty ? ranked : results.indices
        let common = matches.map { rows in
            if term.isEmpty { return rows }
            let included = Set(filtered)
            return rows.filter { included.contains($0.id) }
        }
        if ranked.count > 6 {
            TextField("Filter hubs by name or path", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("graph-scan-query")
                .task(id: term) {
                    if term.isEmpty { results = .empty; return }
                    let found = await GraphLayoutWorker.shared.matches(term, in: picture.layout.graph.nodes,
                                                                       refining: results, within: ranked)
                    if !Task.isCancelled { results = found }
                }
        }
        if !term.isEmpty && term != results.term {
            ProgressView().controlSize(.small)
        } else if (common?.count ?? filtered.count) == 0 {
            if !term.isEmpty { Text("No matching hub").foregroundStyle(WorkspaceTheme.muted) }
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let common {
                        ForEach(common) { row($0.id, shared: $0.count) }
                    } else {
                        ForEach(filtered, id: \.self) { index in row(index) }
                    }
                }
            }
            // Both lists use the same file IDs. A retained lazy row can
            // otherwise keep its old count and its one-hub click action.
            .id(matches != nil)
            .frame(height: min(252, CGFloat(common?.count ?? filtered.count) * 42))
        }
    }

    private var instruction: String {
        if let pinned, let matches {
            let name = scene.nodes[pinned].index.graphLabel
            return matches.isEmpty ? "No other hub shares a neighbor with \(name)."
                : "Shared with \(name). Choose a hub to mark both and the files they share."
        }
        return "Hover to preview. Click to mark a hub and its neighbors." + (appearance.colorByHub ? " Colors can repeat." : "")
    }

    private func shortcut(_ title: String, symbol: String, count: Int, action: @escaping () -> Void) -> some View {
        Button {
            showing = false
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 14).foregroundStyle(WorkspaceTheme.muted)
                Text(verbatim: title)
                Spacer()
                Text("\(count)").monospacedDigit().foregroundStyle(WorkspaceTheme.muted)
            }
            .padding(.horizontal, 7).frame(height: 27)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .disabled(count == 0)
    }

    private func row(_ index: Int, shared: Int? = nil) -> some View {
        let node = scene.nodes[index].index
        let count = shared ?? scene.neighbors[index].count
        let label = shared == nil ? "\(count) neighbors" : "\(count) shared \(count == 1 ? "neighbor" : "neighbors")"
        let kind = GraphNodeKind(node)
        return HStack(spacing: 4) {
            Button {
                showing = false
                if let pinned, shared != nil {
                    scan(GraphScan(picture: picture, hub: pinned, comparing: index))
                } else {
                    scan(GraphScan(picture: picture, hub: index))
                }
            } label: {
                HStack(spacing: 9) {
                    kind.glyph(diameter: 10, tint: picture.colors[index] ?? scene.hubColor(index, appearance: appearance))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: node.graphLabel).font(.system(size: 12, weight: .medium))
                        if let qualifier = scene.qualifiers[node.path] {
                            Text(verbatim: qualifier).font(.caption).foregroundStyle(WorkspaceTheme.muted)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text("\(count)").monospacedDigit().foregroundStyle(WorkspaceTheme.muted)
                }
                .padding(.horizontal, 7).frame(height: 40)
            }
            .help("Highlight \(node.path.value) and \(label)")
            .accessibilityLabel("\(node.graphLabel), \(label)")
            .accessibilityIdentifier("graph-hub-\(node.path.value)")
            Button {
                showing = false
                locate(node.path)
            } label: { graphIcon("scope") }
                .help("Center on \(node.path.value)")
                .accessibilityLabel("Center on \(node.graphLabel)")
                .accessibilityIdentifier("graph-hub-center-\(node.path.value)")
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .previewOnMap(node.path, in: picture.preview, fromScan: true)
    }
}

struct HubSwatches: View {
    var body: some View {
        HStack(spacing: -2) {
            ForEach([2, 1, 3], id: \.self) { swatch in
                Circle().fill(GraphHubs.colors[swatch]).frame(width: 7, height: 7)
            }
        }
        .accessibilityHidden(true)
    }
}
