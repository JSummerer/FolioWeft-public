import Foundation

/// A snapshot for one page. Camera and hover changes only affect its projection.
struct GraphDepthDisplay: Sendable {
    struct Request: Equatable, Sendable {
        let query: GraphDepthQuery
        let anchor: Int
        let capacity: Int
        var scope: GraphCloudScope? = nil
    }
    let request: Request
    let map: GraphDepthMap
    let links: GraphDepthLinks
    let slice: GraphDepthSlice
    var subset: GraphCloudSubset? = nil

    func query(revealing id: Int, on axis: GraphDepthAxis) -> GraphDepthQuery {
        if axis == .links && !map.isFolder(id) {
            let step = id == links.anchor ? nil : links.levels[id]
            return GraphDepthQuery(axis: .links, through: step, target: id)
        }
        let local = map.root > GraphDepthSlice.smallGraphLimit || map.levels[id] > 3
        return GraphDepthQuery(folder: local ? map.items[id].parent : nil, target: id)
    }

    func visibleSelection(_ selected: Int) -> Int {
        if slice.includes(selected) { return selected }
        if slice.axis == .tree {
            let ancestor = map.ancestor(selected, through: slice.maximum)
            if slice.includes(ancestor) { return ancestor }
        } else if slice.includes(links.anchor) { return links.anchor }
        return slice.visible.first ?? map.root
    }
}

/// Owned by one graph picture, so leaving 3D can release its view without
/// losing the hierarchy. History never retains per-visit maps or volumes.
actor GraphDepthLoader {
    private var prepared: (centers: [CGPoint], map: GraphDepthMap, links: GraphDepthLinks)?
    private var overview: GraphDepthSlice?
    private var lastSubset: GraphCloudSubset?

    func display(_ request: GraphDepthDisplay.Request, layout: GraphLayout,
                 centers: [CGPoint]) -> GraphDepthDisplay? {
        guard !Task.isCancelled, layout.scene.nodes.indices.contains(request.anchor) else { return nil }
        // A 2D drag, undo or simulation can change the arrangement without
        // changing graph identity. Compare the actual positions off the UI thread.
        let points = centers.count == layout.scene.nodes.count ? centers : layout.scene.centers
        let sameMap = prepared?.map.scene.id == layout.scene.id
            && prepared?.map.graph.identity == layout.graph.identity && prepared?.centers == points
        let prior = sameMap ? prepared : nil
        let map = prior?.map ?? GraphDepthMap(layout: layout, centers: points)
        guard !Task.isCancelled else { return nil }
        let links: GraphDepthLinks
        if let prior, prior.links.anchor == request.anchor { links = prior.links }
        else { links = GraphDepthLinks(map: map, anchor: request.anchor) }
        guard !Task.isCancelled else { return nil }

        // Keep only one overview while browsing pages. Resizing changes
        // page capacity, and a new link anchor changes the link-step volume.
        let retained = sameMap && (overview?.axis == .tree || prior?.links.anchor == request.anchor)
            ? overview : nil
        let slice: GraphDepthSlice
        if let retained, retained.query == request.query { slice = retained }
        else { slice = GraphDepthSlice(map: map, links: links, query: request.query, capacity: request.capacity) }
        guard !Task.isCancelled else { return nil }
        // A trip to an outside link and Back can reuse the same membership
        // and its mesh. Keep at most one group, tied to this layout.
        if !sameMap { lastSubset = nil }
        var subset: GraphCloudSubset?
        if let scope = request.scope, let cloud = slice.cloud {
            if lastSubset?.scope != scope {
                lastSubset = GraphCloudSubset(scope, cloud: cloud, scene: map.scene)
            }
            subset = lastSubset
        }
        prepared = (points, map, links)
        overview = slice.overview ? slice : retained
        return GraphDepthDisplay(request: request, map: map, links: links, slice: slice, subset: subset)
    }
}

extension GraphLayoutWorker {
    func depthMatches(_ map: GraphDepthMap, axis: GraphDepthAxis, folder: Int?, query: String) -> [Int] {
        if query.isEmpty && axis == .tree { return folder.map { map.items[$0].children } ?? map.order }
        // The outline is in preorder. Find here visits just that branch.
        let start = folder.map { map.items[$0].outlineIndex + 1 } ?? 0
        var result = [Int]()
        for id in map.order[start...] {
            if Task.isCancelled { return [] }
            if let folder, !map.contains(id, in: folder) { break }
            if axis == .links && map.isFolder(id) { continue }
            if query.isEmpty || map.items[id].path.localizedCaseInsensitiveContains(query) { result.append(id) }
        }
        return result
    }

    func depthCrossings(_ map: GraphDepthMap, folder: Int) -> [GraphDepthMap.Crossing] {
        map.crossings(of: folder)
    }
}
