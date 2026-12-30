import SwiftUI

/// A path is always addressable, even when it has no visible label in a
/// rotated view. Search includes folder names and parent paths.
struct GraphDepthList: View {
    let display: GraphDepthDisplay
    let selected: Int
    let folder: Int?
    @Binding var query: String
    let select: (Int) -> Void
    let show: (Int) -> Void
    let clearFolder: () -> Void
    let close: () -> Void
    @State private var matches = [Int]()
    @State private var cursor = 0
    private struct Search: Hashable {
        let query: String
        let folder: Int?
        let axis: GraphDepthAxis
    }

    @State private var completed: Search?
    @State private var submitted: Search?
    @State private var focused = false

    private var map: GraphDepthMap { display.map }
    private var slice: GraphDepthSlice { display.slice }
    private var search: Search { Search(query: query, folder: folder, axis: slice.axis) }
    private var current: Int? { completed == search && matches.indices.contains(cursor) ? matches[cursor] : nil }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted)
                WorkspaceSearchField(text: $query, prompt: folder.map { "Search in \(map.items[$0].name)" } ?? "Find a name or path",
                                     identifier: "graph-3d-list-query", editing: { focused = $0 },
                                     move: { cursor = min(max(0, cursor + $0), max(0, matches.count - 1)) },
                                     submit: {
                                         if let current { show(current) }
                                         else if completed != search { submitted = search }
                                     }, cancel: {
                                         submitted = nil
                                         if query.isEmpty { close() }
                                         else { query = "" }
                                     })
                if folder != nil { Button("All paths", action: clearFolder).buttonStyle(.link) }
                if completed == search {
                    Text("\(matches.count) \(matches.count == 1 ? "result" : "results")").foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityIdentifier("graph-3d-results")
                } else { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .workspaceField(focused: focused)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches, id: \.self) { id in
                            if slice.levels.indices.contains(id) { row(id) }
                        }
                    }
                }
                .disabled(completed != search)
                .overlay {
                    if completed == search && matches.isEmpty {
                        ContentUnavailableView("No matching paths", systemImage: "magnifyingglass",
                                               description: Text("Try part of a name or folder path."))
                    }
                }
                .onChange(of: current, initial: true) {
                    if let current { reader.scrollTo(current, anchor: cursor == 0 ? .top : .center) }
                }
                .onChange(of: selected) {
                    if let index = matches.firstIndex(of: selected) { cursor = index }
                }
            }
            // Filtering a list scrolled far down can leave the entire new
            // result set above the viewport. Reset only the scroll position
            // when results arrive, preserving focus in the search field.
            .id(completed)
        }
        .padding(12)
        .onChange(of: search) { if submitted != search { submitted = nil } }
        .task(id: search) { [search] in
            if !search.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            }
            let ids = await GraphLayoutWorker.shared.depthMatches(map, axis: search.axis, folder: search.folder,
                                                                   query: search.query)
            guard !Task.isCancelled, self.search == search else { return }
            matches = ids
            cursor = ids.firstIndex(of: selected) ?? 0
            completed = search
            // Return can arrive during the debounce for the last keystroke.
            if submitted == search, let current { show(current) }
            submitted = nil
        }
        .id(folder)
    }

    private func row(_ id: Int) -> some View {
        let item = map.items[id]
        let folder = map.isFolder(id)
        return HStack(spacing: 4) {
            Button { select(id) } label: {
                HStack(spacing: 10) {
                    Text(slice.label(slice.levels[id]))
                        .font(WorkspaceTheme.metadata).foregroundStyle(WorkspaceTheme.muted)
                        .frame(width: 54, alignment: .leading)
                    if folder { Image(systemName: "folder.fill").foregroundStyle(WorkspaceTheme.mint) }
                    else { GraphNodeKind(map.scene.nodes[id].index).glyph(diameter: 9) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: folder ? item.name : map.scene.nodes[id].id.name)
                            .fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                        if let parent = item.parent, parent != map.root, parent != self.folder {
                            Text(verbatim: map.items[parent].path)
                                .font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(WorkspaceTheme.muted)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if folder { Text(item.files.formatted()).foregroundStyle(WorkspaceTheme.muted) }
                }
                .padding(8).contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: selected == id))
            .accessibilityLabel(item.path.isEmpty ? "Vault" : item.path)
            .help(item.path.isEmpty ? "Vault" : item.path)
            .accessibilityIdentifier("graph-3d-row-" + item.path)
            Button { show(id) } label: { graphIcon(folder ? "chevron.right" : "viewfinder") }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                .accessibilityIdentifier("graph-3d-locate-" + item.path)
                .help(folder ? "Explore folder" : "Show in graph")
        }
        .font(.system(size: 12))
        .overlay {
            if focused && current == id {
                RoundedRectangle(cornerRadius: 6).strokeBorder(WorkspaceTheme.accent.opacity(0.7)).allowsHitTesting(false)
            }
        }
        .id(id)
    }
}

/// A long route needs more height than the canvas can give every label.
/// Keep both walks complete, ordered and keyboard accessible.
struct GraphDepthRouteReader: View {
    let slice: GraphDepthSlice
    let map: GraphDepthMap
    let show: (Int) -> Void
    @Environment(VaultSession.self) private var session: VaultSession?

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            column(slice.treePath, tree: true)
            WorkspaceTheme.line.frame(width: 1)
            column(slice.linkPath, tree: false)
        }
        .padding(16)
        .accessibilityIdentifier("graph-3d-route-reader")
    }

    private func column(_ ids: [Int], tree: Bool) -> some View {
        let tint = tree ? WorkspaceTheme.mint : WorkspaceTheme.gold
        return VStack(alignment: .leading, spacing: 10) {
            if ids.isEmpty {
                Label("No link path", systemImage: "link").foregroundStyle(WorkspaceTheme.muted)
                Spacer()
            } else {
                Label(tree ? "\(ids.count - 1) tree steps" : "\(ids.count - 1) \(ids.count == 2 ? "link" : "links")",
                      systemImage: tree ? "folder" : "link")
                    .fontWeight(.semibold).foregroundStyle(tint)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(ids.indices, id: \.self) { offset in
                            let id = ids[offset]
                            let item = map.items[id]
                            if !tree && offset > 0 {
                                let from = ids[offset - 1]
                                ForEach(map.routes(along: [from, id]), id: \.id) { route in
                                    let edge = map.scene.edges[route.id]
                                    let title = edge.traceLabel(toward: map.scene.nodes[id].id,
                                                                status: session?.judgmentStatus(edge))
                                    Label(title, systemImage: route.from == from ? "arrow.down" : "arrow.up")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(edge.kind.litColor)
                                        .padding(.leading, 14)
                                        .accessibilityIdentifier("graph-3d-step-\(route.id)")
                                }
                            }
                            Button { show(id) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(offset.formatted()).font(WorkspaceTheme.metadata).foregroundStyle(tint)
                                    Text(verbatim: map.routeTitle(id))
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
                            }
                            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
                            .help(item.path)
                            .accessibilityIdentifier("graph-3d-route-\(tree ? "tree" : "link")-\(offset)")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
