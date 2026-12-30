import SwiftUI

struct GraphDepthToolbar: View {
    let display: GraphDepthDisplay
    @Binding var navigation: GraphDepthNavigation
    let reveal: (Int) -> Void
    let up: () -> Void
    let back: () -> Void
    let forward: () -> Void
    let clearFind: () -> Void

    private var state: GraphDepthNavigation.Location { navigation.current }
    private var slice: GraphDepthSlice { display.slice }
    private var map: GraphDepthMap { display.map }

    var body: some View {
        VStack(spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { axes; Spacer(minLength: 0); viewpoints }
                VStack(alignment: .leading, spacing: 5) { axes; viewpoints }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                if slice.comparing {
                    Button(action: back) {
                        Label(returnLabel, systemImage: "chevron.left")
                            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 7).frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle(selected: true))
                    .accessibilityIdentifier("graph-3d-end-comparison")
                } else {
                    Button(action: back) {
                        HStack(spacing: 0) {
                            graphIcon("chevron.left")
                            if let label = cloudReturn {
                                Text(verbatim: label).truncationMode(.middle)
                                    .frame(maxWidth: 142, alignment: .leading).padding(.trailing, 7)
                            }
                        }
                    }
                    .disabled(!navigation.canGoBack)
                    .help((cloudReturn ?? "Back in 3D") + " ([)")
                    .accessibilityLabel(cloudReturn ?? "Go back").accessibilityIdentifier("graph-3d-back")
                    Button(action: forward) { graphIcon("chevron.right") }
                        .disabled(!navigation.canGoForward).help("Forward in 3D (])")
                        .accessibilityLabel("Go forward").accessibilityIdentifier("graph-3d-forward")
                }
                if !state.list && !slice.overview && !slice.comparing && slice.axis == .tree {
                    Button(action: up) { graphIcon("arrow.up") }
                        .disabled(slice.folder == map.root).help("Enclosing folder (Delete)")
                        .accessibilityLabel("Enclosing folder").accessibilityIdentifier("graph-3d-up")
                }
                WorkspaceTheme.line.frame(width: 1, height: 15).padding(.horizontal, 4)
                if let subset = display.subset {
                    Label("\(subset.scope.title) · \(map.graphTitle(subset.scope.origin))", systemImage: "circle.dotted")
                        .truncationMode(.middle).foregroundStyle(WorkspaceTheme.accent)
                        .accessibilityIdentifier("graph-3d-isolation")
                    Button {
                        clearFind()
                        navigation.isolate(nil, in: display, size: .zero)
                    } label: {
                        Label("Show all", systemImage: "xmark.circle")
                            .padding(.horizontal, 7).frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle(selected: true))
                    .accessibilityIdentifier("graph-3d-show-all")
                    .help("Restore the rest of the graph at this camera position")
                    .fixedSize()
                } else {
                    location
                }
                if display.subset == nil && !state.list && state.camera.viewpoint == .cloud && slice.overview {
                    layers
                } else {
                    Spacer(minLength: 0)
                }
                if !state.list, let page = slice.page {
                    if slice.axis == .tree && (page.divided ||
                        (slice.folder != map.root && map.items[slice.folder].files > display.request.capacity)) {
                        Button {
                            clearFind()
                            navigation.showList(in: slice.folder)
                        } label: {
                            Label("Find here", systemImage: "magnifyingglass")
                                .padding(.horizontal, 4).frame(height: 26)
                        }
                        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                        .help("Search inside \(map.items[slice.folder].name)")
                        .accessibilityIdentifier("graph-3d-find-here")
                    }
                    if page.divided { paging(page) }
                }
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
            .lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.top, 9)
    }

    private var cloudReturn: String? {
        guard let id = navigation.previousCloudItem else { return nil }
        if id == map.root { return "Back to overview" }
        return "Back to " + map.graphTitle(id)
    }

    private var returnLabel: String {
        guard let last = navigation.previous else { return "Back" }
        if last.list { return "Back to List" }
        if last.camera.viewpoint.isOverview { return "Back to \(last.camera.viewpoint.rawValue)" }
        if last.axis == .links { return "Back to Link steps" }
        return "Back to \(map.items[last.query.folder ?? map.root].name)"
    }

    @ViewBuilder private var location: some View {
        if state.list {
            Text(state.contentsOf.map { "Inside \(map.items[$0].name)" } ?? "All paths")
                .foregroundStyle(WorkspaceTheme.muted)
        } else if slice.comparing {
            Label("Comparing paths", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                .foregroundStyle(WorkspaceTheme.gold)
                .accessibilityIdentifier("graph-3d-comparing")
            if let end = slice.treePath.last {
                Text(verbatim: "\(map.routeTitle(display.links.anchor))  →  \(map.routeTitle(end))")
                    .truncationMode(.middle).foregroundStyle(WorkspaceTheme.muted)
                    .padding(.leading, 6)
            }
        } else if slice.axis == .links {
            let item = map.items[display.links.anchor]
            Button {
                clearFind()
                reveal(display.links.anchor)
            } label: {
                Label("From \(item.title)", systemImage: "scope")
                    .truncationMode(.middle).padding(.horizontal, 4).frame(height: 25)
            }
            .help("Return to \(item.path)")
            .accessibilityLabel("From \(item.path)")
            .accessibilityIdentifier("graph-3d-from")
            if let level = slice.unreachable {
                Button("\(display.links.rows[level].count) unreachable") {
                    clearFind()
                    if slice.page != nil { navigation.changeLevel(level, in: display) }
                    else if let id = display.links.rows[level].first { reveal(id) }
                }
                .buttonStyle(.link).foregroundStyle(WorkspaceTheme.muted)
                .help("Files unreachable from the starting file")
                .accessibilityIdentifier("graph-3d-disconnected")
            }
        } else if slice.overview {
            Label(state.camera.viewpoint == .map ? "All files · Top down" : "Browse levels", systemImage: "square.stack.3d.up")
                .foregroundStyle(WorkspaceTheme.muted)
                .accessibilityIdentifier("graph-3d-overview")
        } else {
            breadcrumbs
        }
    }

    /// Keep level navigation in reach at every camera angle, even when
    /// most files occupy one level or the current level is very deep.
    private var layers: some View {
        let current = slice.levels[display.visibleSelection(state.selected)]
        return ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 5) {
                    ForEach(slice.population.keys.sorted(), id: \.self) { level in
                        let count = slice.population[level] ?? 0
                        let name = slice.label(level)
                        Button {
                            clearFind()
                            navigation.browseLayer(level, in: display)
                        } label: {
                            HStack(spacing: 6) {
                                Text(verbatim: name).fontWeight(.semibold)
                                let unit = count == 1 ? "file" : "files"
                                let amount = slice.population.count <= 4 ? "\(count.formatted()) \(unit)" : count.formatted()
                                Text(verbatim: amount).foregroundStyle(WorkspaceTheme.muted)
                            }
                            .monospacedDigit().padding(.horizontal, 8).frame(height: 25)
                            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent, selected: current == level))
                        .accessibilityLabel("Browse \(name), \(count) \(count == 1 ? "file" : "files")")
                        .accessibilityIdentifier("graph-3d-layer-\(level)")
                        .help("Browse \(count.formatted()) \(count == 1 ? "file" : "files") at \(name)")
                        .id(level)
                    }
                }
            }
            .frame(height: 27)
            .onChange(of: current, initial: true) {
                if slice.population[current] != nil { reader.scrollTo(current, anchor: .center) }
            }
        }
        .padding(.leading, 5)
    }

    private var breadcrumbs: some View {
        let path = Array(map.lineage(slice.folder).reversed())
        return HStack(spacing: 2) {
            crumb(map.root)
            if path.count > 3 {
                Menu {
                    ForEach(path.dropFirst().dropLast(2), id: \.self) { id in
                        Button("L\(map.levels[id])  \(map.items[id].name)") { enter(id) }
                    }
                } label: { graphIcon("ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Earlier folders")
                .accessibilityIdentifier("graph-3d-ancestors")
            }
            ForEach(path.dropFirst().suffix(2), id: \.self) { id in
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.muted)
                crumb(id)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("graph-3d-location")
    }

    private func crumb(_ id: Int) -> some View {
        let item = map.items[id], here = id == slice.folder
        return Button { enter(id) } label: {
            HStack(spacing: 5) {
                if id == map.root { Image(systemName: "tray.2") }
                Text(verbatim: item.name).truncationMode(.middle)
            }
            .fontWeight(here ? .semibold : .medium)
            .padding(.horizontal, 5).frame(height: 25)
        }
        .buttonStyle(WorkspaceToolStyle(color: here ? WorkspaceTheme.text : WorkspaceTheme.muted))
        .help(here ? "Show this branch from the top" : "Return to \(item.name)")
        .accessibilityIdentifier("graph-3d-crumb-" + (item.path.isEmpty ? "/" : item.path))
        .layoutPriority(here ? 1 : 0)
    }

    private func enter(_ id: Int) {
        clearFind()
        navigation.enter(id)
    }

    private func paging(_ page: GraphDepthSlice.Page) -> some View {
        HStack(spacing: 5) {
            Button {
                if let id = page.previous { clearFind(); navigation.page(to: id, in: slice) }
            } label: { graphIcon("chevron.left") }
            .disabled(page.previous == nil)
            .accessibilityLabel("Previous items").accessibilityIdentifier("graph-3d-previous")
            GraphDepthRangeButton(title: "\((page.start + 1).formatted())–\(page.end.formatted()) of \(page.count.formatted())",
                                  destination: "item", bounds: 1...page.count, identifier: "graph-3d-range") { position in
                clearFind()
                navigation.page(to: page.items[position - 1], in: slice)
            }
            Button {
                if let id = page.next { clearFind(); navigation.page(to: id, in: slice) }
            } label: { graphIcon("chevron.right") }
            .disabled(page.next == nil)
            .accessibilityLabel("Next items").accessibilityIdentifier("graph-3d-next")
        }
        .fixedSize().background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 6))
    }

    private var axes: some View {
        HStack(spacing: 2) {
            ForEach(GraphDepthAxis.allCases, id: \.self) { value in
                Button {
                    clearFind()
                    navigation.changeAxis(value, in: display)
                } label: {
                    Label(value.rawValue, systemImage: value == .tree ? "folder" : "link")
                        .frame(height: 27).padding(.horizontal, 8)
                }
                .buttonStyle(WorkspaceToolStyle(selected: state.axis == value))
                .accessibilityAddTraits(state.axis == value ? .isSelected : [])
                .accessibilityIdentifier(value == .tree ? "graph-3d-tree" : "graph-3d-links")
                .help(value == .tree ? "Count folder steps from the vault, including the file"
                      : "Count visible links from the starting file in either direction")
            }
        }
        .font(.system(size: 12, weight: .semibold)).fixedSize()
        .padding(2).background(WorkspaceTheme.rail, in: RoundedRectangle(cornerRadius: 6))
    }

    private var viewpoints: some View {
        HStack(spacing: 1) {
            ForEach(GraphDepthCamera.Viewpoint.allCases, id: \.self) { view in
                let selected = !state.list && !slice.needsRouteReader && state.camera.viewpoint == view
                Button {
                    clearFind()
                    navigation.view(view, in: display)
                } label: {
                    Text(view.rawValue).padding(.horizontal, 8).frame(height: 26)
                }
                .buttonStyle(WorkspaceToolStyle(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("graph-3d-" + view.rawValue.lowercased())
                .help(view.hint)
            }
            Button {
                clearFind()
                if state.list { navigation.closeList() }
                else { navigation.showList() }
            } label: {
                Label("List", systemImage: "list.bullet").padding(.horizontal, 8).frame(height: 26)
            }
            .buttonStyle(WorkspaceToolStyle(selected: state.list))
            .accessibilityIdentifier("graph-3d-list")
            .help("Search all names and paths in this graph")
        }
        .font(.system(size: 12, weight: .medium)).fixedSize()
    }
}

private extension GraphDepthCamera.Viewpoint {
    var hint: String {
        switch self {
        case .orbit: "Browse a few levels in 3D"
        case .side: "Align the levels from the side"
        case .cloud: "Explore neighborhoods. Right-drag or Control-drag to look, WASD to move."
        case .map: "Look down on all files at their 2D positions"
        }
    }
}
