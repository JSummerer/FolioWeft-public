import Foundation

/// A visit is just a location and a camera. History never retains pictures,
/// traversals or arrays of per-file positions.
struct GraphDepthNavigation {
    struct Location: Equatable {
        var anchor: Int
        var selected: Int
        var query = GraphDepthQuery()
        var camera = GraphDepthCamera()
        var scope: GraphCloudScope?
        var list = false
        var contentsOf: Int?
        var search = ""

        var axis: GraphDepthAxis { query.axis }
        var comparing: Bool {
            if case .compare = query.content { return true }
            return false
        }
    }

    var current: Location
    private(set) var departure: GraphDepthCamera?
    var exploring: Bool { departure != nil }
    struct Destination: Equatable {
        let camera: GraphDepthCamera
        let exploring: Bool
        let scope: GraphCloudScope?
    }
    var destination: Destination {
        Destination(camera: current.camera, exploring: exploring, scope: current.scope)
    }
    private var past = [Location]()
    private var future = [Location]()
    var canGoBack: Bool { !past.isEmpty }
    var canGoForward: Bool { !future.isEmpty }
    var previous: Location? { past.last }

    var previousCloudItem: Int? {
        guard current.camera.viewpoint == .cloud, !current.list, let previous,
              previous.camera.viewpoint == .cloud, !previous.list, previous.axis == current.axis,
              previous.selected != current.selected else { return nil }
        return previous.selected
    }

    init(start: Int, files: Int, cloud: Bool = false) {
        // A small graph can still span several pages in a narrow window.
        // Open on the active file's page. Large graphs start at the vault.
        let showFile = files > 0 && files <= GraphDepthSlice.smallGraphLimit
        current = Location(anchor: start, selected: showFile ? start : files)
        if showFile { current.query.target = start }
        else if cloud {
            current.query.content = .overview
            current.camera = .init(.cloud)
        }
    }

    /// A hundred manual adjustments are one excursion. A visit from it
    /// keeps the original view as the destination of Back.
    mutating func beginExploring() {
        guard !exploring, current.camera.viewpoint == .cloud, !current.list else { return }
        departure = current.camera
    }

    mutating func returnFromExploring() {
        guard let departure else { return }
        current.camera = departure
        self.departure = nil
    }

    mutating func resetCamera() {
        departure = nil
        current.camera.reset()
        current.scope = nil
    }

    mutating func isolate(_ scope: GraphCloudScope?, in display: GraphDepthDisplay, size: CGSize) {
        guard current.camera.viewpoint == .cloud, let cloud = display.slice.cloud else { return }
        var next = current
        if let scope {
            let members = scope.files(in: cloud, scene: display.map.scene)
            guard members.contains(current.selected) else { return }
            next.camera = cloud.framing(members, from: current.camera, size: size, radius: display.map.radius)
        }
        next.scope = scope
        visit(next)
    }

    private mutating func visit(_ next: Location) {
        returnFromExploring()
        guard next != current else { return }
        past.append(current)
        if past.count > 48 { past.removeFirst() }
        future.removeAll(keepingCapacity: true)
        current = next
    }

    mutating func back() {
        guard let last = past.popLast() else { return }
        returnFromExploring()
        future.append(current)
        current = last
    }

    mutating func forward() {
        guard let next = future.popLast() else { return }
        returnFromExploring()
        past.append(current)
        current = next
    }

    mutating func enter(_ folder: Int, selecting id: Int? = nil) {
        var next = Location(anchor: current.anchor, selected: id ?? folder)
        next.query.folder = folder
        next.query.target = id
        visit(next)
    }

    mutating func showHubs(in display: GraphDepthDisplay) {
        var next = Location(anchor: current.anchor, selected: display.map.root)
        next.query.content = .overview
        next.camera = GraphDepthCamera(current.camera.viewpoint)
        visit(next)
    }

    mutating func pin(_ id: Int) {
        var next = Location(anchor: id, selected: id)
        next.query.axis = .links
        visit(next)
    }

    mutating func compare() {
        guard !current.comparing else { return back() }
        var next = Location(anchor: current.anchor, selected: current.selected)
        next.query.content = .compare(current.selected)
        visit(next)
    }

    mutating func changeAxis(_ axis: GraphDepthAxis, in display: GraphDepthDisplay) {
        guard current.axis != axis || current.comparing else { return }
        let map = display.map
        let id = map.isFolder(current.selected) ? current.anchor : current.selected
        var next = Location(anchor: current.anchor, selected: id)
        next.list = current.list
        next.query = display.query(revealing: id, on: axis)
        visit(next)
    }

    mutating func changeLevel(_ level: Int, in display: GraphDepthDisplay, continuingDrag: Bool = false) {
        let map = display.map, tree = current.axis == .tree
        let folder = display.slice.folder
        let minimum = tree ? map.levels[folder] + 1 : 0
        let maximum = tree ? map.items[folder].deepest : display.links.rows.count - 1
        let limit = min(maximum, max(minimum, level))
        guard limit != current.query.through else { return }
        var next = current
        next.query.through = limit
        next.camera = GraphDepthCamera()
        if tree {
            next.selected = map.ancestor(current.selected, through: limit)
        } else if let file = display.links.rows[limit].first {
            next.selected = file
        }
        next.query.target = next.selected
        // Scrubbing a slider should be one return trip.
        if continuingDrag { current = next; future.removeAll() }
        else { visit(next) }
    }

    mutating func page(to id: Int, in slice: GraphDepthSlice) {
        var next = current
        // When an automatic fold expanded to reveal a deep result, the
        // next page may start with a shallower sibling. Keep the same set.
        next.query.through = slice.maximum
        next.query.target = id
        next.selected = id
        next.camera = GraphDepthCamera()
        visit(next)
    }

    mutating func browseLayer(_ level: Int, in display: GraphDepthDisplay) {
        let slice = display.slice
        let id = slice.axis == .tree ? display.map.levels.firstIndex(of: level) : display.links.rows[level].first
        guard let id else { return }
        var next = Location(anchor: current.anchor, selected: id)
        next.query = GraphDepthQuery(axis: slice.axis, through: level, target: id)
        visit(next)
    }

    /// A width change can happen on a different history entry or in 2D.
    /// Try the saved location first so that selecting a parent on page 2
    /// doesn't jump to page 1. Retarget only when its child is now hidden.
    mutating func retainSelection(on display: GraphDepthDisplay) {
        guard current.query.content == .browse, !display.slice.includes(current.selected) else { return }
        current.query.target = current.selected
        if current.axis == .links { current.query.through = display.links.levels[current.selected] }
    }

    mutating func showList(in folder: Int? = nil) {
        var next = current
        next.scope = nil
        if next.comparing { next.query = GraphDepthQuery(target: next.selected) }
        next.list = true
        next.contentsOf = folder
        next.search = ""
        visit(next)
    }

    mutating func closeList() {
        var next = current
        next.list = false
        visit(next)
    }

    mutating func select(_ id: Int, in display: GraphDepthDisplay, reveal: Bool) {
        let slice = display.slice
        guard current.selected != id || reveal else { return }
        var next = current
        next.selected = id
        if let subset = display.subset, !subset.contains(id) { next.scope = nil }
        if reveal { next.list = false }
        if current.comparing || !slice.includes(id) {
            next.camera = GraphDepthCamera()
            next.query = display.query(revealing: id, on: current.axis)
            if next.query.axis == .tree, next.query.folder == nil {
                next.query.through = max(1, display.map.levels[id])
            }
        } else if reveal && !display.map.isFolder(id) && next.camera.viewpoint.isOverview {
            let close = next.camera.viewpoint == .cloud ? slice.cloud?.detailZoom(id, scene: display.map.scene) : nil
            next.camera.focus(on: id, files: display.map.root, detailZoom: close)
        } else if reveal && !slice.overview && current.axis == .links && id == current.anchor {
            next.query = GraphDepthQuery(axis: .links)
            next.camera = GraphDepthCamera()
        } else if reveal && !slice.overview {
            next.camera = GraphDepthCamera()
        }
        if reveal || current.list || (slice.overview && current.selected == display.map.root) { visit(next) }
        else { current = next; future.removeAll() }
    }

    mutating func view(_ view: GraphDepthCamera.Viewpoint, in display: GraphDepthDisplay) {
        returnFromExploring()
        var next = current
        next.scope = nil
        next.list = false
        next.camera = GraphDepthCamera(view)
        if view.isOverview {
            next.query.content = .overview
        } else if display.slice.overview || display.slice.needsRouteReader {
            next.query = display.query(revealing: current.selected, on: current.axis)
        }
        if next.query != current.query || current.list { visit(next) }
        else { current = next }
    }
}

/// A history is valid only for the same graph identity and identical scope,
/// filter and depth. Do not retain the old vault after an index replacement.
@MainActor final class GraphDepthBookmarks {
    private struct Key: Equatable {
        let identity: UUID
        let anchor: String?
        let depth: Int

        init(_ request: GraphLayout.Request) {
            identity = request.graph.identity
            anchor = request.anchor?.value
            depth = request.depth
        }
    }

    private var saved = [GraphScope: (Key, GraphDepthNavigation)]()

    func set(_ history: GraphDepthNavigation, for request: GraphLayout.Request) {
        guard request.filter == GraphFilter() else { return }
        saved = saved.filter { $0.value.0.identity == request.graph.identity }
        saved[request.anchor == nil ? .global : .local] = (Key(request), history)
    }

    func get(_ request: GraphLayout.Request) -> GraphDepthNavigation? {
        guard request.filter == GraphFilter() else { return nil }
        let entry = saved[request.anchor == nil ? .global : .local]
        return entry?.0 == Key(request) ? entry?.1 : nil
    }
}
