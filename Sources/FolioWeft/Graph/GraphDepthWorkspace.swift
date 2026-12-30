import FolioWeftCore
import SwiftUI

/// The graph tab owns scope and filtering. The depth browser owns only
/// transient navigation through the exact picture supplied by that tab.
struct GraphDepthWorkspace: View {
    let picture: GraphStage.Picture
    let bookmarks: GraphDepthBookmarks
    @Binding var found: VaultPath?
    private let graphAppearance: GraphAppearance
    private var preferences = GraphCloudPreferences()
    private var appearance: GraphAppearance {
        var result = graphAppearance
        result.cloud = preferences.controls
        return result
    }
    let choosingExplanationNote: Bool
    let activate: (IndexedNode, Int?, String?) -> Void

    @State private var display: GraphDepthDisplay?
    @State private var navigation: GraphDepthNavigation
    @State private var showInspector = false
    @State private var motion = GraphCloudMotion()
    @State private var canvasSize = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(picture: GraphStage.Picture, bookmarks: GraphDepthBookmarks, found: Binding<VaultPath?>,
         appearance: GraphAppearance, choosingExplanationNote: Bool,
         activate: @escaping (IndexedNode, Int?, String?) -> Void) {
        self.picture = picture
        self.bookmarks = bookmarks
        _found = found
        graphAppearance = appearance
        self.choosingExplanationNote = choosingExplanationNote
        self.activate = activate
        let start = picture.scene.anchorIndex ?? picture.reading.activePath.flatMap(picture.scene.index) ?? 0
        let scene = picture.scene
        let initial = bookmarks.get(picture.layout.request)
            ?? GraphDepthNavigation(start: start, files: scene.nodes.count,
                                    cloud: scene.usesOverviewLayout && !scene.hubs.landmarks.isEmpty)
        _navigation = State(initialValue: initial)
    }

    private var state: GraphDepthNavigation.Location { navigation.current }
    private var ready: Bool {
        display?.request.query == state.query && display?.request.anchor == state.anchor && display?.request.scope == state.scope
    }

    var body: some View {
        GeometryReader { proxy in
            let rail = proxy.size.width >= 810 ? min(302, proxy.size.width * 0.29) : 0
            let capacity = GraphDepthSlice.capacity(width: proxy.size.width - rail - 1)
            let wanted = GraphDepthDisplay.Request(query: state.query, anchor: state.anchor, capacity: capacity,
                                                   scope: state.scope)
            Group {
                if let display {
                    let selected = display.visibleSelection(state.selected)
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            GraphDepthToolbar(display: display, navigation: $navigation, reveal: show, up: up,
                                              back: back, forward: forward, clearFind: clearFind)
                                .disabled(display.request != wanted)
                            content(display, selected: selected)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .disabled(display.request != wanted)
                            if rail == 0 { compactInspector(display, selected: selected) }
                            GraphDepthFooter(display: display, navigation: $navigation, motion: motion) { level, continuingDrag in
                                clearFind()
                                navigation.changeLevel(level, in: display, continuingDrag: continuingDrag)
                            }
                        }
                        if rail > 0 {
                            WorkspaceTheme.line.frame(width: 1)
                            inspector(display, selected: selected)
                                .frame(width: rail)
                                .disabled(display.request != wanted)
                        }
                    }
                } else {
                    ProgressView("Mapping depth").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: wanted) { await prepare(wanted) }
            .onChange(of: rail > 0) { showInspector = false }
        }
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.canvas)
        .onChange(of: found) { locateFound() }
        .onDisappear { bookmarks.set(navigation, for: picture.layout.request) }
    }

    private func prepare(_ wanted: GraphDepthDisplay.Request) async {
        guard let next = await picture.depth.display(wanted, layout: picture.layout, centers: picture.motion.arrangement),
              !Task.isCancelled, state.query == wanted.query, state.anchor == wanted.anchor,
              state.scope == wanted.scope else { return }
        navigation.retainSelection(on: next)
        if state.query != wanted.query { return }
        let first = display == nil
        display = next
        // Find can finish before the folder map does. The result may be
        // on this page already but still needs to become the selection.
        if let found, let id = picture.scene.index(of: found),
           first || state.list || id != state.selected || !next.slice.includes(id) {
            locateFound()
        } else {
            navigation.current.selected = next.visibleSelection(state.selected)
        }
    }

    private func locateFound() {
        guard ready, let found, let id = picture.scene.index(of: found) else { return }
        show(id)
    }

    private func clearFind() {
        found = nil
    }

    private func back() {
        clearFind()
        navigation.back()
    }

    private func forward() {
        clearFind()
        navigation.forward()
    }

    private func up() {
        guard ready, let display, let parent = display.map.items[display.slice.folder].parent,
              display.slice.axis == .tree, !display.slice.overview, !display.slice.comparing else { return }
        clearFind()
        navigation.enter(parent, selecting: display.slice.folder)
    }

    private func choose(_ id: Int, revealInGraph: Bool = false) {
        guard ready, let display else { return }
        let file = !display.map.isFolder(id)
        if choosingExplanationNote, file, !revealInGraph,
           picture.scene.nodes[id].index.kind == .note, picture.scene.nodes[id].id != picture.reading.activePath {
            activate(picture.scene.nodes[id].index, nil, nil)
            return
        }
        if !file || picture.scene.nodes[id].id != found { found = nil }
        navigation.select(id, in: display, reveal: revealInGraph)
    }

    private func open(_ id: Int, edge: IndexedEdge? = nil) {
        guard ready, let display else { return }
        showInspector = false
        if display.map.isFolder(id) {
            clearFind()
            navigation.enter(id)
            return
        }
        let node = picture.scene.nodes[id].index
        guard edge == nil || edge?.to == node.path && edge?.incompletePage == false else { return }
        activate(node, edge?.pdfDestinationPage ?? picture.reading.pages[node.path], edge?.noteAnchor)
    }

    private func show(_ id: Int) {
        guard let display else { return }
        if display.map.isFolder(id) { return open(id) }
        choose(id, revealInGraph: true)
    }

    private func inspector(_ display: GraphDepthDisplay, selected: Int) -> some View {
        GraphDepthInspector(map: display.map, links: display.links, selected: selected, reading: picture.reading,
                            appearance: appearance, colors: picture.colors, preview: picture.preview,
                            focus: navigation.exploring ? nil : state.camera.focus,
                            cloud: !state.list && state.camera.viewpoint == .cloud,
                            subset: display.subset, isolate: { scope in
            clearFind()
            navigation.isolate(scope, in: display, size: canvasSize)
            showInspector = false
        }, hubs: {
            clearFind()
            navigation.showHubs(in: display)
            showInspector = false
        }, slice: display.slice, choosingExplanationNote: choosingExplanationNote, compare: {
            clearFind()
            navigation.compare()
            showInspector = false
        }, list: {
            clearFind()
            navigation.showList(in: selected)
            showInspector = false
        }, showParent: {
            guard let parent = display.map.items[selected].parent else { return }
            clearFind()
            navigation.enter(parent, selecting: selected)
            showInspector = false
        }, choose: show, pin: {
            clearFind()
            navigation.pin(selected)
            showInspector = false
        }, open: { open($0, edge: $1) })
        // A folder has its own expansion and crossing state. Successive
        // file visits can retain the scroll view and its native controls.
        .id(display.map.isFolder(selected) ? selected : -1)
    }

    private func compactInspector(_ display: GraphDepthDisplay, selected: Int) -> some View {
        Button { showInspector.toggle() } label: {
            HStack {
                Text(verbatim: display.map.items[selected].title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Label("Inspect", systemImage: "info.circle")
            }
            .padding(6).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
        .padding(.horizontal, 10)
        .accessibilityIdentifier("graph-3d-inspect")
        .popover(isPresented: $showInspector) {
            inspector(display, selected: selected).frame(width: 300, height: 360).disabled(!ready)
        }
    }

    @ViewBuilder private func content(_ display: GraphDepthDisplay, selected: Int) -> some View {
        if state.list {
            GraphDepthList(display: display, selected: selected, folder: state.contentsOf,
                           query: $navigation.current.search, select: { choose($0) }, show: show,
                           clearFolder: { navigation.showList() }, close: { navigation.closeList() })
                // Match the IDs in the rendered rows, including the short
                // interval while the requested axis is still being prepared.
                .id(display.slice.axis)
        } else if display.slice.needsRouteReader {
            GraphDepthRouteReader(slice: display.slice, map: display.map, show: show)
        } else {
            let cloud = display.slice.overview && state.camera.viewpoint == .cloud
            let animate = cloud && appearance.animateCamera && !reduceMotion
            GeometryReader { proxy in
                let traveling = cloud && motion.camera?.viewpoint == .cloud
                let camera = traveling ? motion.camera ?? state.camera : state.camera
                let frame = GraphDepthFrame(map: display.map, slice: display.slice, camera: camera, size: proxy.size,
                                            appearance: appearance, selected: selected, step: traveling ? motion.step : nil,
                                            arrivedFrom: navigation.previousCloudItem, subset: display.subset,
                                            moving: cloud && !motion.titles.visible,
                                            exploring: navigation.exploring || motion.departing)
                GraphDepthCanvas(frame: frame, colors: picture.colors, mesh: picture.mesh, reading: picture.reading.id,
                                 navigation: $navigation, motion: motion, animateCloud: animate, selected: selected,
                                 anchor: display.links.anchor, request: display.request,
                                 back: back, forward: forward, up: up, preview: picture.preview,
                                 select: { choose($0, revealInGraph: cloud && !choosingExplanationNote) },
                                 open: { open($0) })
                    .onChange(of: proxy.size, initial: true) { canvasSize = proxy.size }
            }
            .onAppear { motion.move(to: state.camera) }
            .onChange(of: navigation.destination) { old, new in
                let returning = old.exploring && !new.exploring || old.scope != new.scope
                motion.show(new.camera, in: display.slice.cloud, animate: animate && display.slice.overview,
                            returning: returning)
            }
            .onChange(of: animate) { motion.move(to: state.camera) }
            .onDisappear { motion.move(to: state.camera) }
        }
    }
}
