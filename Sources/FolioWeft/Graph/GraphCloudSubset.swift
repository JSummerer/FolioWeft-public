import Foundation
import simd

/// Read by scene file ID, store only projected members. The full view
/// indexes the array directly. Off-group files never get a drawable slot.
struct GraphFileValues<Value: Sendable>: Sendable, Sequence {
    let values: [Value]
    let subset: GraphCloudSubset?
    let hidden: Value

    init(_ values: [Value], subset: GraphCloudSubset? = nil, hidden: Value) {
        self.values = values
        self.subset = subset
        self.hidden = hidden
    }

    var isEmpty: Bool { values.isEmpty }
    var count: Int { values.count }
    func makeIterator() -> Array<Value>.Iterator { values.makeIterator() }
    func hasFile(_ id: Int) -> Bool { subset?.contains(id) ?? values.indices.contains(id) }

    subscript(_ id: Int) -> Value {
        guard let subset else { return values[id] }
        guard subset.slots.indices.contains(id) else { return hidden }
        let slot = subset.slots[id]
        return slot == .max ? hidden : values[Int(slot)]
    }
}

/// History stores just the choice. The layout worker prepares the active
/// membership and its induced links once, in the scene's original order.
enum GraphCloudScope: Equatable, Sendable {
    case cluster(Int)
    case direct(Int)

    var origin: Int {
        switch self {
        case .cluster(let id), .direct(let id): id
        }
    }

    var title: String {
        switch self {
        case .cluster: "Cluster"
        case .direct: "Direct links"
        }
    }

    static func cluster(of id: Int, in scene: GraphScene) -> Self? {
        let owners = scene.hubs.neighborhoods
        guard owners.indices.contains(id), let hub = owners[id] else { return nil }
        return .cluster(hub)
    }

    func files(in cloud: GraphCloud, scene: GraphScene) -> [Int] {
        switch self {
        case .cluster(let hub): cloud.clusters[hub] ?? []
        case .direct(let id): [id] + scene.neighbors[id]
        }
    }
}

final class GraphCloudSubset: Sendable {
    let scope: GraphCloudScope
    let files: [Int]
    let routes: [GraphScene.Route]
    // Keep scene IDs for picking and history. Share one dense order
    // between CPU projection, the fallback drawing and GPU uploads.
    let slots: [UInt32]

    init(_ scope: GraphCloudScope, cloud: GraphCloud, scene: GraphScene) {
        self.scope = scope
        files = scope.files(in: cloud, scene: scene).sorted()
        var slots = Array(repeating: UInt32.max, count: scene.nodes.count)
        for (index, id) in files.enumerated() { slots[id] = UInt32(index) }
        self.slots = slots
        routes = scene.routes.filter { slots[$0.from] != .max && slots[$0.to] != .max }
    }

    func contains(_ id: Int) -> Bool { slots.indices.contains(id) && slots[id] != .max }
}

extension GraphCloud {
    /// Keep the same world coordinates and viewing direction. Fit the
    /// chosen files in camera space, including those closer than the center.
    func framing(_ ids: [Int], from camera: GraphDepthCamera, size: CGSize, radius: CGFloat) -> GraphDepthCamera {
        guard !ids.isEmpty, size.width > 0, size.height > 0 else { return camera }
        let lens = GraphCloudLens(self, camera: camera, size: size, radius: radius)
        let axes = lens.axes
        let focal = Float(radius * lens.viewport.scale) * lens.distance
        let fx = focal / max(1, Float(size.width) / 2 - 36)
        let fy = focal / max(1, Float(size.height) / 2 - 36)
        // Each file bounds the position of the eye on both sides of
        // both axes. Balance opposing limits to make use of the pane.
        // Simply centering the world box wastes space when a nearby file
        // projects much farther out than a distant one on the other side.
        var limits = SIMD4<Float>(repeating: -.infinity)
        var nearest = -Float.infinity, farthest = Float.infinity
        for id in ids {
            let p = points[id]
            let x = fx * simd_dot(axes.right, p), y = fy * simd_dot(axes.down, p)
            let z = simd_dot(axes.toward, p)
            limits = pointwiseMax(limits, SIMD4(z + x, z - x, z + y, z - y))
            nearest = max(nearest, z)
            farthest = min(farthest, z)
        }
        let depth = (nearest + farthest) / 2
        let horizontal = (limits.x - limits.y) / (2 * fx)
        let vertical = (limits.z - limits.w) / (2 * fy)
        let center = axes.right * horizontal + axes.down * vertical + axes.toward * depth
        let fit = max(limits.x + limits.y, limits.z + limits.w) / 2 - depth
        let distance = max(0.045, fit, (nearest - depth) / 0.72)
        var result = camera
        result.frame(at: center, zoom: CGFloat(GraphCloudLens.distanceAtFit / distance))
        return result
    }
}
